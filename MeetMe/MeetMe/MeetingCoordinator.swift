//
//  MeetingCoordinator.swift
//  MeetMe
//
//  The object that owns the pipeline and the state the UI draws.
//
//  As of Stage 4, the full pipeline is live:
//      AudioCapture → Transcriber → NameMatcher → Notifier
//  Every stage still logs what it's doing, so the Activity log doubles as a
//  window into the pipeline for tuning Config values against real meetings.
//
//  Stage 5 adds SettingsView, which edits `config` directly (it's a `var` you
//  can bind SwiftUI controls to). Config's `didSet` below is what makes those
//  edits "just take effect" without a rebuild: it persists the new value to
//  UserDefaults and pokes whichever dependent object needs to know (Notifier's
//  cooldown, or a reloaded Transcriber if the model size changed). One knob is
//  deliberately *not* editable from Settings: `chunkDurationSeconds`. AudioCapture
//  bakes that number into its internal buffer sizing at construction time, and
//  there's no clean way to resize an in-progress buffer mid-recording — changing
//  it would mean tearing down and rebuilding AudioCapture while it might be
//  actively capturing, which is more risk than this knob is worth for a personal
//  tool. It's still in Config and still safe to change in code + rebuild.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  THREADING, PLAINLY
//  ─────────────────────────────────────────────────────────────────────────────
//  Three different kinds of work want three different places to run:
//
//    1. Audio capture — must be fast and must never block. Runs on AudioCapture's
//       private serial queue, managed entirely inside AudioCapture.
//    2. Transcription (Stage 2) — slow, CPU-heavy. `Transcriber` is an `actor`,
//       which gives it its own background execution context automatically —
//       see the big comment at the top of Transcriber.swift for why.
//    3. Notifications — main-actor cooldown state, local submission, and optional
//       asynchronous network delivery; see Notifier.swift.
//    4. UI updates — SwiftUI requires these on the main thread, always.
//
//  This class inherits the project's `MainActor` default, so every method and
//  property here runs on the main thread. That makes UI updates automatically
//  safe. The price is that anything arriving from a background queue must hop
//  onto the main actor first — that's what the `Task { @MainActor in ... }` in
//  `handleCapturedChunk` is doing.
//

import Foundation
import Observation
import SwiftUI

// MARK: - Log entries

/// One line in the on-screen activity log.
struct LogEntry: Identifiable {
    enum Kind {
        case info       // ordinary progress
        case audio      // "captured N seconds"
        case transcript // text whisper actually heard
        case quiet      // chunk had no detectable speech
        case match      // NameMatcher found your name above threshold
        case notification // an actual alert was sent (or why it wasn't)
        case warning    // something the user should notice
        case error      // something broke

        var symbolName: String {
            switch self {
            case .info:         return "info.circle"
            case .audio:        return "waveform"
            case .transcript:   return "text.bubble"
            case .quiet:        return "moon.zzz"
            case .match:        return "person.wave.2.fill"
            case .notification: return "bell.badge.fill"
            case .warning:      return "exclamationmark.triangle"
            case .error:        return "xmark.octagon"
            }
        }

        var color: Color {
            switch self {
            case .info:         return .secondary
            case .audio:        return .accentColor
            case .transcript:   return .primary
            case .quiet:        return .secondary
            case .match:        return .green
            case .notification: return .blue
            case .warning:      return .orange
            case .error:        return .red
            }
        }
    }

    let id = UUID()
    let timestamp = Date()
    let kind: Kind
    let message: String

    var formattedTime: String {
        LogEntry.timeFormatter.string(from: timestamp)
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - Coordinator

/// `@Observable` is the modern SwiftUI way to make a class the UI can watch:
/// SwiftUI automatically redraws any view that reads a property that changed.
/// (It replaces the older `ObservableObject` + `@Published` pair.)
///
/// This project compiles with "main actor by default", so every method below
/// already runs on the main thread — which is exactly what SwiftUI requires.
@Observable
final class MeetingCoordinator {

    /// What the status indicator should say.
    enum Status: Equatable {
        case idle
        case starting
        case listening
        case stopping
        case failed(String)

        var label: String {
            switch self {
            case .idle:      return "Idle"
            case .starting:  return "Starting…"
            case .listening: return "Listening"
            case .stopping:  return "Stopping…"
            case .failed:    return "Problem"
            }
        }

        var color: Color {
            switch self {
            case .idle:      return .secondary
            case .starting, .stopping: return .orange
            case .listening: return .green
            case .failed:    return .red
            }
        }
    }

    /// Where we are in loading the whisper model. The model loads once, at app
    /// launch, independently of whether audio capture is running — see `init`.
    enum TranscriberState: Equatable {
        case loading
        case ready
        case failed(String)
    }

    /// Whether we've been granted permission to post notifications. Distinct
    /// from a plain Bool so the UI can tell "haven't asked yet" (the brief
    /// window right after launch) apart from "asked and was refused" — only
    /// the latter is worth showing the user a warning about.
    enum NotificationPermissionState: Equatable {
        case notRequested
        case granted
        case denied
    }

    // MARK: Published state (the UI reads these)

    private(set) var status: Status = .idle
    private(set) var logEntries: [LogEntry] = []
    /// Session-only diagnostic opt-in. Never persisted or written to OS logs.
    var showTranscriptText = false {
        didSet {
            if !showTranscriptText {
                logEntries.removeAll { entry in
                    switch entry.kind {
                    case .transcript, .match: return true
                    default: return false
                    }
                }
            }
        }
    }
    private(set) var chunkCount: Int = 0
    private(set) var totalSecondsCaptured: Double = 0
    private(set) var hasScreenRecordingPermission: Bool = AudioCapture.hasPermission()

    /// The most recent chunk's loudness, 0...1. Purely a Stage 1 sanity check:
    /// if this stays at zero while a meeting is playing, we're capturing silence
    /// and something is wrong before transcription is even in the picture.
    private(set) var lastChunkLevel: Float = 0

    private(set) var transcriberState: TranscriberState = .loading
    private(set) var notificationPermissionState: NotificationPermissionState = .notRequested

    var isRunning: Bool { status == .listening || status == .starting || status == .stopping }

    /// The live, editable configuration. SettingsView binds directly to this
    /// (e.g. `$coordinator.config.myName`), and every edit runs through
    /// `didSet` below — that's the one place that makes a Settings change
    /// actually take effect, instead of just sitting in memory unused.
    var config: Config {
        didSet {
            persistConfig()

            // Notifier holds its own mutable copies of these rather than
            // reading Config each time, so a change here has to be pushed in.
            notifier.cooldownSeconds = config.notificationCooldownSeconds
            notifier.ntfyTopic = config.ntfyTopic
            notifier.ntfyEnabled = config.ntfyEnabled

            // Reloading the whisper model takes real time (reading a large file
            // off disk) and briefly stops transcription, so only do it when the
            // model size actually changed — not on every unrelated edit, like
            // typing a new name variant, which would otherwise re-trigger this
            // on every keystroke.
            if oldValue.whisperModelSize != config.whisperModelSize {
                Task { await loadTranscriber() }
            }
        }
    }

    // MARK: Dependencies

    private let capture: AudioCapture

    /// `nil` until `loadTranscriber()` finishes. Optional (rather than
    /// force-unwrapped) because there's a real window — the second or so after
    /// launch — where the model genuinely isn't loaded yet.
    private var transcriber: Transcriber?
    private var transcriptionGate = TranscriptionGate()
    private var modelLoadGeneration = 0

    /// Rebuilt from the current `config` on every access rather than cached,
    /// so a Settings edit to `myName`, `nameVariants`, or `fuzzyMatchThreshold`
    /// is reflected on the very next chunk with no extra plumbing. This is
    /// cheap enough to not matter: NameMatcher's `init` just lowercases and
    /// stores a dozen short strings, once every few seconds.
    private var nameMatcher: NameMatcher { NameMatcher(config: config) }

    /// Owns its own cooldown state — see Notifier.swift.
    private let notifier: Notifier

    /// Keep the log from growing without bound during a two-hour meeting.
    private let maxLogEntries = 200

    /// Where Config is saved between launches, so Settings edits survive a
    /// quit/relaunch instead of resetting to defaults every time.
    ///
    /// Not `private` — MeetMeTests reads this (via `@testable import`) to test
    /// persistence directly against the real UserDefaults key, without needing
    /// to spin up a whole MeetingCoordinator (which would also try to load the
    /// whisper model and prompt for notification permission — unnecessary
    /// overhead for what's really just testing a save/load round-trip).
    static let configDefaultsKey = "com.karthik.MeetMe.config"

    init(config: Config = MeetingCoordinator.loadPersistedConfig()) {
        self.config = config
        self.capture = AudioCapture(chunkDurationSeconds: config.chunkDurationSeconds)
        self.notifier = Notifier(cooldownSeconds: config.notificationCooldownSeconds,
                                  ntfyTopic: config.ntfyTopic, ntfyEnabled: config.ntfyEnabled)

        // These closures fire on AudioCapture's background queue. `[weak self]`
        // avoids a retain cycle (capture holds the closure, the closure holds self,
        // self holds capture).
        capture.onChunk = { [weak self] samples in
            Task { @MainActor in
                self?.handleCapturedChunk(samples)
            }
        }

        capture.onStreamStopped = { [weak self] error in
            Task { @MainActor in
                self?.handleStreamStopped(error)
            }
        }

        // Model loading reports missing weights without capturing audio or
        // requesting system permission. Permission prompts wait for Start.
        Task { await loadTranscriber() }
    }

    /// Requests notification permission after the user starts listening. `Notifier` shows the
    /// system permission prompt the first time this runs; if the user already
    /// answered it in a previous launch, this just reflects that answer back.
    private func requestNotificationPermission() async {
        let granted = await notifier.requestPermission()
        notificationPermissionState = granted ? .granted : .denied
        if !granted {
            appendLog(.warning, "Notification permission not granted — matches will be logged but no alert will be shown.")
        }
    }

    /// Loads the configured whisper model once. `Transcriber.load` does the
    /// actual blocking work on a background thread (see its doc comment); this
    /// function's job is just to reflect the outcome into `transcriberState` for
    /// the UI.
    private func loadTranscriber() async {
        modelLoadGeneration += 1
        let generation = modelLoadGeneration
        let modelSize = config.whisperModelSize
        transcriptionGate.invalidate()
        transcriber = nil
        transcriberState = .loading
        do {
            let loaded = try await Transcriber.load(modelSize: modelSize)
            guard generation == modelLoadGeneration else { return }
            transcriber = loaded
            transcriberState = .ready
            appendLog(.info, "Loaded whisper model (\(modelSize.rawValue)).")
        } catch {
            guard generation == modelLoadGeneration else { return }
            transcriberState = .failed(error.localizedDescription)
            appendLog(.error, "Could not load whisper model: \(error.localizedDescription)")
        }
    }

    // MARK: - Start / stop

    func start() async {
        guard !isRunning else { return }

        transcriptionGate.invalidate()
        status = .starting
        appendLog(.info, "Requesting Screen Recording permission if needed…")

        let granted = await AudioCapture.requestPermission()
        hasScreenRecordingPermission = granted

        guard granted else {
            let message = AudioCaptureError.permissionDenied.localizedDescription
            status = .failed("Screen Recording permission not granted")
            appendLog(.error, message)
            return
        }

        await requestNotificationPermission()
        do {
            try await capture.start()
            status = .listening
            appendLog(.info, "Listening to system audio in \(format(config.chunkDurationSeconds))s chunks.")
            appendLog(.info, "Play some meeting audio — you should see chunks appear below.")
        } catch {
            status = .failed("Could not start capture")
            appendLog(.error, error.localizedDescription)
        }
    }

    func stop() async {
        guard status == .listening else { return }
        status = .stopping
        transcriptionGate.invalidate()
        await capture.stop()
        status = .idle
        appendLog(.info, "Stopped. Captured \(format(totalSecondsCaptured))s in total this session.")
    }

    /// Called when the window closes / app quits so we don't leave a stream running.
    func shutdown() async {
        await stop()
    }

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = AudioCapture.hasPermission()
        Task {
            await notifier.refreshPermissionStatus()
            notificationPermissionState = notifier.hasPermission ? .granted : .denied
        }
    }

    // MARK: - Settings persistence

    /// Restores whatever was last saved from Settings, or `Config.default` if
    /// this is the first launch ever (nothing saved yet) or the saved data
    /// can't be decoded (e.g. after a Config field changes shape in a future
    /// version — silently falling back beats crashing on launch).
    ///
    /// This is a `static func`, not an instance method, because it needs to
    /// run *before* there's a `self` to call it on — it's used as `init`'s
    /// default argument value, so the app can just say `MeetingCoordinator()`
    /// and automatically get whatever was saved last time.
    static func loadPersistedConfig(defaults: UserDefaults = .standard) -> Config {
        guard let data = defaults.data(forKey: configDefaultsKey),
              let decoded = try? JSONDecoder().decode(Config.self, from: data) else {
            return .default
        }
        return decoded
    }

    private func persistConfig() {
        guard let data = try? JSONEncoder().encode(config) else { return }
        UserDefaults.standard.set(data, forKey: Self.configDefaultsKey)
    }

    /// Wired to Settings' "Reset to Defaults" button. Goes through the same
    /// `config` setter as any other edit, so it persists and reloads the
    /// model/cooldown exactly like a manual change would.
    func resetConfigToDefaults() {
        config = .default
        appendLog(.info, "Settings reset to defaults.")
    }

    // MARK: - Pipeline

    /// One completed chunk of 16 kHz mono audio has arrived. Runs on the main
    /// actor (that's what makes it safe to update `@Observable` properties here).
    private func handleCapturedChunk(_ samples: [Float]) {
        guard status == .listening else { return }
        let seconds = Double(samples.count) / AudioCapture.whisperSampleRate

        chunkCount += 1
        totalSecondsCaptured += seconds
        lastChunkLevel = Self.peakLevel(of: samples)

        let thisChunkNumber = chunkCount
        appendLog(.audio,
                  "Captured \(format(seconds))s of audio "
                  + "(chunk #\(thisChunkNumber), peak \(String(format: "%.3f", lastChunkLevel)))")

        guard let transcriber else {
            // The model hasn't finished loading yet (only possible in the first
            // second or so after launch) — nothing to transcribe this chunk with.
            appendLog(.warning, "Skipped transcription for chunk #\(thisChunkNumber) — model still loading.")
            return
        }

        guard let ticket = transcriptionGate.begin() else {
            appendLog(.warning, "Skipped chunk #\(thisChunkNumber) — transcription still busy.")
            return
        }

        // `Task { await ... }` starts the transcription and returns immediately;
        // `handleCapturedChunk` itself does not wait for it, so audio capture is
        // never blocked by a slow transcription. Because `Transcriber` is an
        // actor, this call runs on a background thread, and because this whole
        // class is main-actor-isolated, execution automatically hops back to the
        // main thread after `await` completes — which is why it's safe to touch
        // `appendLog` (a main-actor property) again right after it.
        let handoffTime = ContinuousClock.now
        Task {
            let result = await transcriber.transcribe(samples)
            guard transcriptionGate.finish(ticket), status == .listening else { return }
            let elapsed = handoffTime.duration(to: .now).components
            let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            appendLog(.info, "Chunk #\(thisChunkNumber): handoff → result \(Int(milliseconds.rounded())) ms (excludes audio collection).")
            handleTranscriptionResult(result, chunkNumber: thisChunkNumber)
        }
    }

    /// Reflects one chunk's transcription outcome into the log. Runs on the main
    /// actor (see the comment in `handleCapturedChunk` above for why that's safe).
    private func handleTranscriptionResult(_ result: TranscriptionResult, chunkNumber: Int) {
        switch result {
        case .text(let text):
            appendLog(.transcript, ActivityMessages.transcript(text, chunk: chunkNumber,
                                                               includeText: showTranscriptText))
            checkForNameMatch(in: text)
        case .noSpeechDetected:
            appendLog(.quiet, "Chunk #\(chunkNumber): (no speech detected)")
        case .failed(let reason):
            appendLog(.error, "Chunk #\(chunkNumber) transcription failed: \(reason)")
        }
    }

    /// Runs the transcribed text through NameMatcher and, if it finds your
    /// name, asks Notifier to alert about it.
    ///
    /// Non-matches are intentionally not logged at all — with a chunk arriving
    /// every few seconds, logging every "no match" would drown out the signal
    /// you actually care about.
    private func checkForNameMatch(in text: String) {
        guard let match = nameMatcher.findMatch(in: text) else { return }

        appendLog(.match, ActivityMessages.match(match, includeText: showTranscriptText))

        // Notifier itself decides whether this actually goes out (permission,
        // cooldown) — our job here is just to reflect whatever it decided into
        // the log, so cooldown/threshold tuning has something to look at.
        let revision = transcriptionGate.revision
        Task {
            guard revision == transcriptionGate.revision, status == .listening else { return }
            let outcome = await notifier.notify(match: match)
            handleNotificationOutcome(outcome)
        }
    }

    private func handleNotificationOutcome(_ outcome: NotificationOutcome) {
        switch outcome {
        case .sent:
            appendLog(.notification, "Notification sent.")
        case .skippedCooldown(let secondsRemaining):
            appendLog(.info, "Notification skipped — cooldown active (\(Int(secondsRemaining.rounded()))s remaining).")
        case .permissionDenied:
            appendLog(.warning, "Notification skipped — permission not granted. Enable it in System Settings › Notifications › MeetMe.")
        case .failed(let reason):
            appendLog(.error, "Failed to send notification: \(reason)")
        }
    }

    private func handleStreamStopped(_ error: Error) {
        transcriptionGate.invalidate()
        status = .failed("Audio stream stopped")
        appendLog(.error, "The audio stream stopped: \(error.localizedDescription)")
    }

    // MARK: - Helpers

    /// Loudest sample in the chunk. Near 0 means silence; a normal meeting voice
    /// lands somewhere around 0.05–0.5.
    static func peakLevel(of samples: [Float]) -> Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    private func appendLog(_ kind: LogEntry.Kind, _ message: String) {
        logEntries.append(LogEntry(kind: kind, message: message))
        if logEntries.count > maxLogEntries {
            logEntries.removeFirst(logEntries.count - maxLogEntries)
        }
    }

    func clearLog() {
        logEntries.removeAll()
    }

    private func format(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
}
