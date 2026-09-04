//
//  Config.swift
//  MeetMe
//
//  All the tunable knobs for the app live here, in one place.
//
//  For now this is a plain `struct` with default values. In Stage 5 we'll turn it
//  into something the Settings screen can edit at runtime; keeping every knob in
//  one type from the start means that change stays small.
//

import Foundation

/// Which whisper.cpp model to load. Bigger = more accurate but slower.
/// (Only used from Stage 2 onward — listed here so all config lives in one place.)
// `nonisolated` because Transcriber reads `modelFilename` from a background
// (non-main-actor) context, and this project defaults every declaration to
// the main actor otherwise.
nonisolated enum WhisperModelSize: String, CaseIterable, Identifiable, Codable, Sendable {
    case tiny
    case base
    case small

    var id: String { rawValue }

    /// The filename whisper.cpp uses for the English-only quantised models.
    /// ASSUMPTION: you're only ever spoken about in English meetings. If you need
    /// multilingual, drop the `.en` and use e.g. `ggml-base.bin`.
    var modelFilename: String { "ggml-\(rawValue).en.bin" }

    /// Rough guidance so you can pick sensibly. Measured on Apple Silicon.
    var humanDescription: String {
        switch self {
        case .tiny:  return "Fastest, least accurate (~75 MB)"
        case .base:  return "Good balance for live use (~142 MB)"
        case .small: return "Most accurate, may lag on long chunks (~466 MB)"
        }
    }
}

/// `Sendable` means "safe to hand between threads" — this struct is just values,
/// so it qualifies, which lets the background audio code read it.
struct Config: Sendable {

    // MARK: - Who we're listening for

    /// Your name, as you'd spell it.
    var myName: String = "Karthik"

    /// Common ways speech-to-text mangles the name. Whisper writes down what it
    /// *heard*, so a colleague saying "car-teek" often lands in the transcript as
    /// literally "car teak" or "cartier". Every string here is compared against
    /// the transcript, so add whatever you see go wrong in real meetings.
    ///
    /// Keep these lowercase — the matcher lowercases everything before comparing.
    var nameVariants: [String] = [
        "karthik",
        "kartik",
        "car-teek",
        "kar-tick",
        "kar-theek",
        "kartick",
        "karthick",
        "car tick",
    ]

    // MARK: - Audio capture (Stage 1)

    /// How much audio we collect before handing it to the transcriber.
    ///
    /// This is the main latency dial: a 4-second chunk means you learn your name
    /// was said somewhere between 0 and 4 seconds after it happened, plus however
    /// long transcription takes. Shorter chunks = faster alerts but worse accuracy,
    /// because whisper has less surrounding context to work with and is more likely
    /// to cut a word in half at the boundary.
    var chunkDurationSeconds: Double = 4.0

    // MARK: - Transcription (Stage 2)

    var whisperModelSize: WhisperModelSize = .base

    // MARK: - Name matching (Stage 3)

    /// Similarity score, 0–100, above which we treat a transcript word as your name.
    /// 80 is a reasonable starting point; Stage 3 exists specifically so you can
    /// watch real numbers scroll by and tune this before notifications go live.
    var fuzzyMatchThreshold: Double = 80

    // MARK: - Notifications (Stage 4)

    /// Minimum gap between two notifications, so a meeting where people say your
    /// name five times in a row doesn't turn into five separate banners.
    var notificationCooldownSeconds: TimeInterval = 30

    // MARK: -

    /// The single shared configuration the app runs with.
    // `nonisolated` because this project defaults every declaration to the main actor,
    // and we need to read this default from background code too.
    nonisolated static let `default` = Config()
}
