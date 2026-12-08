//
//  AudioCapture.swift
//  MeetMe
//
//  Wraps ScreenCaptureKit so the rest of the app can just say "start" / "stop"
//  and receive fixed-length chunks of audio in exactly the format whisper.cpp wants.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  HOW SCREENCAPTUREKIT AUDIO WORKS (read this once, then the code is easy)
//  ─────────────────────────────────────────────────────────────────────────────
//
//  ScreenCaptureKit (macOS 13+) is Apple's framework for capturing what's on your
//  screen. Since macOS 13 it can *also* hand you a copy of the system's audio
//  output — the same sound going to your speakers — with no virtual audio driver
//  and no re-routing of your audio devices. Your meeting audio keeps playing
//  normally; we just get a duplicate stream.
//
//  PERMISSION: There's no "system audio" permission on macOS. Audio capture rides
//  along on the *Screen Recording* permission (in newer macOS it's labelled
//  "Screen & System Audio Recording"). Consequences worth knowing:
//
//    • The permission is granted per-application, by the user, in
//      System Settings › Privacy & Security › Screen & System Audio Recording.
//    • You cannot grant it programmatically. The best any app can do is *trigger*
//      the system prompt once, and afterwards send the user to Settings.
//    • macOS ties the permission to the app's code signature and location. When you
//      run from Xcode the binary lives in DerivedData, so the first launch after
//      certain rebuilds can look like the permission was forgotten. If that happens,
//      remove "MeetMe" from that Settings list and re-run.
//    • Newly granted screen-recording permission usually does NOT apply to the
//      already-running process. Expect to quit and re-run once after granting.
//
//  SHAPE OF THE STREAM: ScreenCaptureKit is fundamentally a *screen* capture API,
//  so even for audio-only work you must give it a display to capture. We do, but we
//  configure the video side to be as close to free as possible (a 2×2 pixel frame,
//  one frame per second) and we simply never register a handler for video frames.
//
//  AUDIO FORMAT: SCK delivers `CMSampleBuffer`s containing 32-bit floating point
//  PCM, non-interleaved (each channel in its own buffer), at the sample rate and
//  channel count we request — we ask for the native 48 kHz stereo, because asking
//  for other rates is not reliably honoured across macOS versions.
//
//  whisper.cpp, meanwhile, requires exactly one format: 16 kHz, mono, 32-bit float.
//  So this file does two conversions before handing anything on:
//      48 kHz → 16 kHz   (resampling)
//      stereo → mono     (downmix)
//  Both are done by `AVAudioConverter`, which is Apple's built-in, well-tested
//  audio format converter — writing a resampler by hand is a genuinely hard job
//  and there is no reason to.
//
//  THREADING: ScreenCaptureKit calls us back on a dispatch queue *we* provide. We
//  give it a private serial queue (`sampleQueue`). "Serial" means only one callback
//  runs at a time, which is why the buffer-accumulating code below needs no locks.
//  Audio callbacks are frequent and time-sensitive: never do slow work or touch
//  SwiftUI state on this queue. Everything that reaches the UI is hopped over to
//  the main actor by the caller (see MeetingCoordinator).
//

import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit

// MARK: - Errors

/// Failures we can explain to a human, rather than dumping an OSStatus at them.
enum AudioCaptureError: LocalizedError {
    case permissionDenied
    case noDisplayFound
    case streamStartFailed(Error)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return """
            MeetMe needs Screen Recording permission to hear your meeting audio.

            Open System Settings › Privacy & Security › Screen & System Audio \
            Recording, switch MeetMe on, then quit and relaunch the app.

            (macOS bundles system-audio capture into the Screen Recording \
            permission. MeetMe never records or saves your screen.)
            """
        case .noDisplayFound:
            return "No display was available to attach the audio capture to."
        case .streamStartFailed(let underlying):
            return "Could not start capturing audio: \(underlying.localizedDescription)"
        }
    }
}

// MARK: - AudioCapture

/// Captures system audio and emits fixed-length chunks of 16 kHz mono float samples.
///
/// `NSObject` is required because ScreenCaptureKit's delegate protocols are
/// Objective-C protocols.
// `nonisolated` opts this whole type out of the project-wide "everything is on the
// main actor" default. That is essential here: ScreenCaptureKit calls us back on a
// background queue, and audio work must never be forced onto the main thread.
nonisolated final class AudioCapture: NSObject, @unchecked Sendable {
    // `@unchecked Sendable` = "I promise this is safe to use from several threads,
    // and I'm taking responsibility for it rather than having the compiler prove it."
    // Conversion and sample state are confined to sampleQueue; stream lifecycle
    // is main-actor isolated. Callbacks are configured once before capture starts.

    // MARK: Constants

    /// The one and only sample rate whisper.cpp accepts.
    static let whisperSampleRate: Double = 16_000

    /// What we ask ScreenCaptureKit for. 48 kHz stereo is the Mac's native output
    /// format, so requesting it means macOS does no conversion of its own.
    private static let captureSampleRate = 48_000
    private static let captureChannelCount = 2

    // MARK: Callbacks

    /// Called once per completed chunk, **on a background queue**.
    /// The array holds `chunkDurationSeconds * 16000` float samples in -1...1.
    var onChunk: (([Float]) -> Void)?

    /// Called if the stream dies on its own (display disconnected, permission
    /// revoked mid-run, etc). Also on a background queue.
    var onStreamStopped: ((Error) -> Void)?

    // MARK: Private state

    private let log = Logger(subsystem: "com.karthik.MeetMe", category: "AudioCapture")

    /// Serial queue that ScreenCaptureKit delivers sample buffers on.
    /// Serial == one callback at a time == the state below needs no locking.
    private let sampleQueue = DispatchQueue(label: "com.karthik.MeetMe.audio", qos: .userInitiated)

    @MainActor private var stream: SCStream?

    /// Samples collected so far but not yet long enough to make a full chunk.
    /// Only ever touched from `sampleQueue`.
    private var pendingSamples: [Float] = []

    private let samplesPerChunk: Int

    /// whisper.cpp's required format: 16 kHz, 1 channel, float32.
    private let whisperFormat: AVAudioFormat

    /// Created lazily the first time we see audio, then reused. Reuse matters:
    /// a resampler carries internal state between buffers, and throwing it away
    /// each callback would put a tiny click at every buffer boundary.
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?

    // MARK: Init

    /// - Parameter chunkDurationSeconds: how much audio to gather per chunk.
    init(chunkDurationSeconds: Double) {
        self.samplesPerChunk = Int(Self.whisperSampleRate * chunkDurationSeconds)
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Self.whisperSampleRate,
                                         channels: 1,
                                         interleaved: false) else {
            // This can only fail on nonsense parameters, which are hard-coded above.
            fatalError("Could not build the 16 kHz mono float format for whisper.")
        }
        self.whisperFormat = format
        super.init()
    }

    // MARK: - Permission

    /// Checks the Screen Recording permission *without* showing any UI.
    /// Safe to call as often as you like (e.g. to drive a status label).
    static func hasPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Asks for Screen Recording permission, showing the system prompt if this is
    /// the first time. Returns `true` if we're allowed to capture right now.
    ///
    /// Note the two-step check. `CGRequestScreenCaptureAccess()` shows the prompt,
    /// but on a first run it returns `false` immediately — the user hasn't clicked
    /// anything yet. So afterwards we ask ScreenCaptureKit itself for the list of
    /// shareable content: that call succeeds only if we genuinely have access, which
    /// makes it the authoritative answer.
    static func requestPermission() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }

        _ = CGRequestScreenCaptureAccess()

        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false,
                                                                    onScreenWindowsOnly: true)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Start / stop

    /// Begins capturing system audio. Throws an `AudioCaptureError` you can show
    /// to the user directly.
    @MainActor func start() async throws {
        guard stream == nil else { return }   // already running — nothing to do

        // 1. Ask macOS what we're allowed to capture. This throws if the Screen
        //    Recording permission is missing, which is our permission check.
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false)
        } catch {
            log.error("SCShareableContent failed: \(error.localizedDescription)")
            throw AudioCaptureError.permissionDenied
        }

        guard let display = content.displays.first else {
            throw AudioCaptureError.noDisplayFound
        }

        // 2. Describe *what* to capture. We must name a display even though we only
        //    want sound; audio in ScreenCaptureKit is a property of a screen capture.
        let filter = SCContentFilter(display: display,
                                     excludingApplications: [],
                                     exceptingWindows: [])

        // 3. Describe *how* to capture it.
        let configuration = SCStreamConfiguration()
        configuration.capturesAudio = true
        configuration.sampleRate = Self.captureSampleRate
        configuration.channelCount = Self.captureChannelCount

        // Without this, any sound MeetMe itself makes would be captured and fed back
        // into the transcriber. Off by default is not what we want.
        configuration.excludesCurrentProcessAudio = true

        // We can't turn video off, so we make it as cheap as macOS will allow:
        // a 2×2 pixel frame, at most one per second. We never read these frames —
        // note that below we only register an output handler for `.audio`.
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.showsCursor = false

        // 4. Build and start the stream.
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: sampleQueue)
            try await stream.startCapture()
        } catch {
            log.error("startCapture failed: \(error.localizedDescription)")
            throw AudioCaptureError.streamStartFailed(error)
        }

        self.stream = stream
        log.info("Audio capture started.")
    }

    /// Stops capturing and releases everything. Safe to call when not running.
    @MainActor func stop() async {
        guard let stream else { return }
        self.stream = nil

        try? await stream.stopCapture()

        await resetAudioState()

        log.info("Audio capture stopped.")
    }

    private func resetAudioState() async {
        await withCheckedContinuation { continuation in
            sampleQueue.async { [self] in
                pendingSamples.removeAll()
                converter = nil
                converterInputFormat = nil
                continuation.resume()
            }
        }
    }
}

// MARK: - SCStreamOutput (the audio arrives here)

nonisolated extension AudioCapture: SCStreamOutput {

    /// Called by ScreenCaptureKit on `sampleQueue` every time a slice of audio is
    /// ready — typically every few milliseconds, so keep this fast.
    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of outputType: SCStreamOutputType) {

        guard outputType == .audio,
              sampleBuffer.isValid,
              sampleBuffer.numSamples > 0 else { return }

        guard let monoSamples = convertToWhisperFormat(sampleBuffer) else { return }

        pendingSamples.append(contentsOf: monoSamples)

        // Emit as many complete chunks as we now have. Normally that's zero or one,
        // but a `while` keeps us correct if a big buffer ever arrives at once.
        while pendingSamples.count >= samplesPerChunk {
            let chunk = Array(pendingSamples.prefix(samplesPerChunk))
            pendingSamples.removeFirst(samplesPerChunk)
            onChunk?(chunk)
        }
    }

    /// Converts one ScreenCaptureKit buffer (48 kHz, stereo, float32, planar) into
    /// whisper's format (16 kHz, mono, float32) and returns the samples as an array.
    ///
    /// Returns `nil` rather than throwing: a single dropped buffer out of hundreds
    /// per second is not worth interrupting the pipeline over.
    func convertToWhisperFormat(_ sampleBuffer: CMSampleBuffer) -> [Float]? {
        // The buffer describes its own format; we read it rather than assuming,
        // because macOS is free to hand us something other than what we asked for.
        guard var asbd = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              let inputFormat = AVAudioFormat(streamDescription: &asbd) else {
            return nil
        }

        // Build the converter once, and rebuild only if the format ever changes
        // (which can happen if you switch output device mid-meeting).
        if converter == nil || converterInputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: whisperFormat)
            converterInputFormat = inputFormat
            log.info("Audio converter: \(inputFormat) -> \(self.whisperFormat)")
        }
        guard let converter else { return nil }

        var result: [Float]?

        // `withAudioBufferList` lends us the raw audio for the duration of the
        // closure only — hence copying the samples out before returning.
        try? sampleBuffer.withAudioBufferList { audioBufferList, _ in
            guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                                     bufferListNoCopy: audioBufferList.unsafePointer)
            else { return }

            // 16 kHz out of 48 kHz in means ~1/3 as many frames. The +64 is slack so
            // the resampler's internal filter never runs out of room to write.
            let ratio = whisperFormat.sampleRate / inputFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 64

            guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: whisperFormat,
                                                      frameCapacity: capacity) else { return }

            // AVAudioConverter pulls input via this callback rather than taking it
            // directly, because a resampler may need more or less than you hand it.
            // We have exactly one buffer, so: give it once, then report "no more".
            var hasSuppliedInput = false
            var conversionError: NSError?

            // `nonisolated(unsafe)` tells the compiler "trust me" about passing this
            // buffer into the callback below. It's safe because that callback runs
            // synchronously on this very thread, before `convert` returns.
            nonisolated(unsafe) let bufferForConverter = inputBuffer
            var converted: [Float] = []
            while true {
                let status = converter.convert(to: outputBuffer, error: &conversionError) { _, statusOut in
                    if hasSuppliedInput {
                        statusOut.pointee = .noDataNow
                        return nil
                    }
                    hasSuppliedInput = true
                    statusOut.pointee = .haveData
                    return bufferForConverter
                }

                guard status != .error, let channels = outputBuffer.floatChannelData else {
                    if let conversionError {
                        log.error("Conversion failed: \(conversionError.localizedDescription)")
                    }
                    return
                }
                converted.append(contentsOf: UnsafeBufferPointer(start: channels[0],
                                                                  count: Int(outputBuffer.frameLength)))
                // A full output buffer may leave converted audio inside the
                // converter. Drain it before accepting the next capture buffer.
                guard status == .haveData, outputBuffer.frameLength > 0 else { break }
            }
            result = converted
        }

        return result
    }
}

// MARK: - SCStreamDelegate (the stream telling us it died)

nonisolated extension AudioCapture: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log.error("Stream stopped unexpectedly: \(error.localizedDescription)")
        Task { @MainActor [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            await self.resetAudioState()
            self.onStreamStopped?(error)
        }
    }
}
