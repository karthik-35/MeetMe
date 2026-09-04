//
//  MeetingCoordinator.swift
//  MeetMe
//
//  The object that owns the pipeline and the state the UI draws.
//
//  As of Stage 2, the pipeline is:
//      AudioCapture → Transcriber → log it
//  Stages 3–4 will extend the end:
//      AudioCapture → Transcriber → NameMatcher → Notifier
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
//    3. UI updates — SwiftUI requires these on the main thread, always.
//
//  This whole class is marked `@MainActor`, which tells Swift "every method and
//  property here runs on the main thread". That makes UI updates automatically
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
        case warning    // something the user should notice
        case error      // something broke

        var symbolName: String {
            switch self {
            case .info:       return "info.circle"
            case .audio:      return "waveform"
            case .transcript: return "text.bubble"
            case .quiet:      return "moon.zzz"
            case .warning:    return "exclamationmark.triangle"
            case .error:      return "xmark.octagon"
            }
        }

        var color: Color {
            switch self {
            case .info:       return .secondary
            case .audio:      return .accentColor
            case .transcript: return .primary
            case .quiet:      return .secondary
            case .warning:    return .orange
            case .error:      return .red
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
        case failed(String)

        var label: String {
            switch self {
            case .idle:      return "Idle"
            case .starting:  return "Starting…"
            case .listening: return "Listening"
            case .failed:    return "Problem"
            }
        }

        var color: Color {
            switch self {
            case .idle:      return .secondary
            case .starting:  return .orange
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

    // MARK: Published state (the UI reads these)

    private(set) var status: Status = .idle
    private(set) var logEntries: [LogEntry] = []
    private(set) var chunkCount: Int = 0
    private(set) var totalSecondsCaptured: Double = 0
    private(set) var hasScreenRecordingPermission: Bool = AudioCapture.hasPermission()

    /// The most recent chunk's loudness, 0...1. Purely a Stage 1 sanity check:
    /// if this stays at zero while a meeting is playing, we're capturing silence
    /// and something is wrong before transcription is even in the picture.
    private(set) var lastChunkLevel: Float = 0

    private(set) var transcriberState: TranscriberState = .loading

    var isRunning: Bool { status == .listening || status == .starting }

    // MARK: Dependencies

    private let config: Config
    private let capture: AudioCapture

    /// `nil` until `loadTranscriber()` finishes. Optional (rather than
    /// force-unwrapped) because there's a real window — the second or so after
    /// launch — where the model genuinely isn't loaded yet.
    private var transcriber: Transcriber?

    /// Keep the log from growing without bound during a two-hour meeting.
    private let maxLogEntries = 200

    init(config: Config = .default) {
        self.config = config
        self.capture = AudioCapture(chunkDurationSeconds: config.chunkDurationSeconds)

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

        // Load the whisper model now, as soon as the app launches, rather than
        // waiting for the user to press Start. Model loading takes on the order
        // of a second — doing it here means it's already warm by the time a
        // meeting starts, so the very first chunk isn't stuck behind it.
        Task {
            await loadTranscriber()
        }
    }

    /// Loads the configured whisper model once. `Transcriber.load` does the
    /// actual blocking work on a background thread (see its doc comment); this
    /// function's job is just to reflect the outcome into `transcriberState` for
    /// the UI.
    private func loadTranscriber() async {
        transcriberState = .loading
        do {
            transcriber = try await Transcriber.load(modelSize: config.whisperModelSize)
            transcriberState = .ready
            appendLog(.info, "Loaded whisper model (\(config.whisperModelSize.rawValue)).")
        } catch {
            transcriberState = .failed(error.localizedDescription)
            appendLog(.error, "Could not load whisper model: \(error.localizedDescription)")
        }
    }

    // MARK: - Start / stop

    func start() async {
        guard !isRunning else { return }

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
        await capture.stop()
        status = .idle
        appendLog(.info, "Stopped. Captured \(format(totalSecondsCaptured))s in total this session.")
    }

    /// Called when the window closes / app quits so we don't leave a stream running.
    func shutdown() async {
        guard isRunning else { return }
        await capture.stop()
        status = .idle
    }

    func refreshPermissionStatus() {
        hasScreenRecordingPermission = AudioCapture.hasPermission()
    }

    // MARK: - Pipeline

    /// One completed chunk of 16 kHz mono audio has arrived. Runs on the main
    /// actor (that's what makes it safe to update `@Observable` properties here).
    private func handleCapturedChunk(_ samples: [Float]) {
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

        // `Task { await ... }` starts the transcription and returns immediately;
        // `handleCapturedChunk` itself does not wait for it, so audio capture is
        // never blocked by a slow transcription. Because `Transcriber` is an
        // actor, this call runs on a background thread, and because this whole
        // class is main-actor-isolated, execution automatically hops back to the
        // main thread after `await` completes — which is why it's safe to touch
        // `appendLog` (a main-actor property) again right after it.
        Task {
            let result = await transcriber.transcribe(samples)
            handleTranscriptionResult(result, chunkNumber: thisChunkNumber)
        }
    }

    /// Reflects one chunk's transcription outcome into the log. Runs on the main
    /// actor (see the comment in `handleCapturedChunk` above for why that's safe).
    private func handleTranscriptionResult(_ result: TranscriptionResult, chunkNumber: Int) {
        switch result {
        case .text(let text):
            appendLog(.transcript, "Chunk #\(chunkNumber): \"\(text)\"")
        case .noSpeechDetected:
            appendLog(.quiet, "Chunk #\(chunkNumber): (no speech detected)")
        case .failed(let reason):
            appendLog(.error, "Chunk #\(chunkNumber) transcription failed: \(reason)")
        }
    }

    private func handleStreamStopped(_ error: Error) {
        status = .failed("Audio stream stopped")
        appendLog(.error, "The audio stream stopped: \(error.localizedDescription)")
    }

    // MARK: - Helpers

    /// Loudest sample in the chunk. Near 0 means silence; a normal meeting voice
    /// lands somewhere around 0.05–0.5.
    private static func peakLevel(of samples: [Float]) -> Float {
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
