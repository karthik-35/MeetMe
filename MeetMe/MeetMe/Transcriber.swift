//
//  Transcriber.swift
//  MeetMe
//
//  Wraps whisper.cpp's C API so the rest of the app can say "here's some audio,
//  give me text" without knowing any C.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  HOW WE'RE CALLING WHISPER.CPP FROM SWIFT
//  ─────────────────────────────────────────────────────────────────────────────
//  whisper.cpp is a C++ library, but its public API (`whisper.h`) is written as
//  plain C (functions like `whisper_full`, structs like `whisper_full_params`).
//  That means we don't need Swift's more awkward C++ interop at all — we used a
//  "bridging header" (see MeetMe-Bridging-Header.h) to hand Swift that C header,
//  and every function in it becomes directly callable, as if it were Swift.
//
//  The actual compiled code — five static libraries under ThirdParty/whisper/lib —
//  is built from a pinned source archive by `scripts/setup_whisper.sh`. Xcode
//  links them via LIBRARY_SEARCH_PATHS + OTHER_LDFLAGS
//  build settings; there is no Swift source involved on that side at all.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  WHY AN `actor` (CONCURRENCY, EXPLAINED PLAINLY)
//  ─────────────────────────────────────────────────────────────────────────────
//  whisper.cpp's own docs say: don't call into the same context from more than
//  one thread at a time. Swift's `actor` type is designed for exactly this: an
//  actor guarantees only one piece of code touches its internal state at a time,
//  automatically, without us writing any locks.
//
//  It also solves our other requirement for free: "transcription must not block
//  the UI". `MeetingCoordinator` (which owns the UI state) is `@MainActor`. Every
//  time it calls a method on this actor with `await`, Swift hands the work to a
//  background thread from its own cooperative thread pool and returns control to
//  the main thread until the result is ready — that handoff is *automatic* the
//  moment you cross from one actor to another, whether or not the callee happens
//  to contain more `await`s internally.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  WHY CHUNKED TRANSCRIPTION, NOT ONE CONTINUOUS STREAM
//  ─────────────────────────────────────────────────────────────────────────────
//  whisper.cpp (like the original Whisper model) was designed to transcribe a
//  bounded piece of audio at once, using the whole clip as context. Feeding it a
//  never-ending stream isn't really an option — you'd have to wait for the
//  meeting to *end* before getting any text, which defeats the entire point of
//  this app (catching your name *during* the meeting).
//
//  So instead we hand it small, fixed-length chunks (Config.chunkDurationSeconds,
//  default 4s) as they fill up. This trades a little accuracy for latency:
//    • Smaller chunks → you find out sooner, but whisper has less surrounding
//      context per call, so it's more likely to mis-hear a word or split one
//      awkwardly across a chunk boundary.
//    • Larger chunks → more accurate per call, but you wait longer to be told
//      your name came up, and each call takes proportionally longer to run.
//  4 seconds is a reasonable middle ground for a name-alert use case; it's a
//  Config value specifically so you can tune it once you see real results.
//

import Foundation
import OSLog

/// What came back from transcribing one chunk. A plain optional `String?` would
/// blur together "chunk was silent" and "something went wrong" — worth telling
/// apart while we're still tuning this in Stage 3/4.
enum TranscriptionResult {
    case text(String)
    case noSpeechDetected
    case failed(String)
}

enum TranscriberError: LocalizedError {
    case modelFileNotFound(expectedPath: String, downloadURLString: String)
    case couldNotLoadModel

    var errorDescription: String? {
        switch self {
        case .modelFileNotFound(let path, let url):
            return """
            Couldn't find the whisper model file at:
            \(path)

            Download it and place it at that exact path:
            \(url)

            (Model files are large — 75 MB to 466 MB depending on size — so they
            aren't bundled with the app. They live in MeetMe's own Application \
            Support folder instead.)
            """
        case .couldNotLoadModel:
            return "whisper.cpp could not load the model file — it may be corrupted. Try re-downloading it."
        }
    }
}

/// Loads a whisper.cpp model once and transcribes audio chunks against it.
actor Transcriber {

    private let log = Logger(subsystem: "com.karthik.MeetMe", category: "Transcriber")

    /// The C library's handle to the loaded model + weights. Opaque to Swift —
    /// we only ever pass it back into whisper_* functions, never look inside it.
    private let context: OpaquePointer

    /// Segments whisper is less than this confident actually contain speech get
    /// dropped rather than shown as text. 0.6 is whisper.cpp's own suggested
    /// cutoff for this signal (see whisper_full_get_segment_no_speech_prob).
    private let noSpeechProbabilityThreshold: Float = 0.6

    /// Chunks quieter than this (peak absolute sample value) are skipped before
    /// we even call whisper. This matters because whisper occasionally
    /// "hallucinates" plausible-looking text (e.g. "Thank you.") on pure silence
    /// or faint background hiss — cheaper and more reliable to just not ask it.
    private let minimumPeakToAttemptTranscription: Float = 0.01

    private init(context: OpaquePointer) {
        self.context = context
    }

    deinit {
        // Frees the model weights and any decoder state. Without this we'd leak
        // ~150-500 MB every time a Transcriber was thrown away.
        whisper_free(context)
    }

    // MARK: - Loading

    /// Loads the model named by `modelSize` from MeetMe's Application Support
    /// folder. Call this once when the app starts, not once per chunk — loading
    /// involves reading the whole model file from disk, which takes a
    /// noticeable fraction of a second even for the smallest size.
    ///
    /// This is a `static func`, not an `init`, because — unlike an actor's own
    /// methods — a plain static function is *not* automatically isolated to any
    /// actor's thread. Left alone, calling this from the main thread would block
    /// the UI for as long as the model takes to load. `Task.detached` is what
    /// actually moves that blocking work onto a background thread.
    static func load(modelSize: WhisperModelSize) async throws -> Transcriber {
        let modelPath = try resolvedModelPath(for: modelSize)

        return try await Task.detached(priority: .userInitiated) {
            var contextParams = whisper_context_default_params()
            contextParams.use_gpu = false   // we built whisper.cpp CPU + Accelerate (no Metal) — see scripts/setup_whisper.sh

            guard let context = whisper_init_from_file_with_params(modelPath, contextParams) else {
                throw TranscriberError.couldNotLoadModel
            }
            return Transcriber(context: context)
        }.value
    }

    /// Where MeetMe keeps its model files: `<App Support>/MeetMe/Models/`.
    ///
    /// We use `FileManager`'s `.applicationSupportDirectory` rather than some
    /// hardcoded path because MeetMe is sandboxed (App Sandbox is on): asking
    /// FileManager for this directory automatically returns a path *inside*
    /// MeetMe's private sandbox container, which the app can read and write
    /// without needing any extra permission entitlement.
    static var modelsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory,
                                                   in: .userDomainMask)[0]
        let directory = appSupport.appendingPathComponent("MeetMe/Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func resolvedModelPath(for modelSize: WhisperModelSize) throws -> String {
        let fileURL = modelsDirectory.appendingPathComponent(modelSize.modelFilename)

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let downloadURL = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/\(modelSize.modelFilename)"
            throw TranscriberError.modelFileNotFound(expectedPath: fileURL.path,
                                                     downloadURLString: downloadURL)
        }
        return fileURL.path
    }

    // MARK: - Transcribing

    /// Transcribes one chunk of audio. `samples` must already be 16 kHz, mono,
    /// 32-bit float — exactly what `AudioCapture` hands out. Because this is a
    /// method on an `actor`, calling it with `await` from the (@MainActor)
    /// coordinator automatically runs it on a background thread.
    func transcribe(_ samples: [Float]) -> TranscriptionResult {
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        guard peak >= minimumPeakToAttemptTranscription else {
            return .noSpeechDetected
        }

        // whisper_full_default_params() fills in whisper.cpp's own tuned
        // defaults; we only override the handful of fields that matter for our
        // use case (see the comments below for why each one is set).
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)

        // Use most of the machine's performance cores, but leave a couple free
        // so audio capture and the UI stay responsive while whisper is working.
        let totalCores = ProcessInfo.processInfo.activeProcessorCount
        params.n_threads = Int32(max(1, min(8, totalCores - 2)))

        params.print_realtime   = false  // we read text via the API, not whisper's own console logging
        params.print_progress   = false
        params.print_timestamps = false
        params.print_special    = false
        params.translate        = false  // transcribe in the spoken language, don't translate to English
        params.no_context       = true   // each chunk is independent — don't let it "remember" the previous one
        params.single_segment   = false  // let it split a chunk into multiple segments if it hears pauses

        // `language` must outlive the whisper_full() call below, so the
        // `withCString` closure wraps that call rather than just this line.
        return "en".withCString { languagePointer in
            params.language = languagePointer

            let status = samples.withUnsafeBufferPointer { buffer in
                whisper_full(context, params, buffer.baseAddress, Int32(buffer.count))
            }

            guard status == 0 else {
                return .failed("whisper_full returned error code \(status)")
            }

            return extractText()
        }
    }

    /// Reads whatever segments whisper produced for the last `transcribe` call,
    /// drops any it flagged as probably-not-speech, and joins what's left.
    private func extractText() -> TranscriptionResult {
        let segmentCount = whisper_full_n_segments(context)
        guard segmentCount > 0 else { return .noSpeechDetected }

        var pieces: [String] = []
        for i in 0..<segmentCount {
            let noSpeechProbability = whisper_full_get_segment_no_speech_prob(context, i)
            guard noSpeechProbability < noSpeechProbabilityThreshold else { continue }

            guard let cString = whisper_full_get_segment_text(context, i) else { continue }
            let piece = String(cString: cString).trimmingCharacters(in: .whitespaces)
            if !piece.isEmpty {
                pieces.append(piece)
            }
        }

        let joined = pieces.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        // Whisper occasionally emits a stock placeholder instead of real text
        // when it's fed silence or non-speech audio (music, background hum).
        let knownNonSpeechPlaceholders: Set<String> = [
            "[BLANK_AUDIO]", "(silence)", "[SILENCE]", "[Music]", "[MUSIC]", "♪", "[NOISE]",
        ]
        guard !joined.isEmpty, !knownNonSpeechPlaceholders.contains(joined) else {
            return .noSpeechDetected
        }

        return .text(joined)
    }
}
