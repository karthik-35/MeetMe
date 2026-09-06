//
//  Config.swift
//  MeetMe
//
//  All the tunable knobs for the app live here, in one place.
//
//  This is a plain `struct` with default values, and (as of Stage 5) `Codable`
//  so `MeetingCoordinator` can save it to UserDefaults and reload it next
//  launch — that's what lets SettingsView's edits "just work" without a
//  rebuild. Keeping every knob in one type from the start means that change
//  stayed small.
//

import Foundation

/// Which whisper.cpp model to load. Bigger = more accurate but slower.
/// (Only used from Stage 2 onward — listed here so all config lives in one place.)
// `nonisolated` because Transcriber reads `modelFilename` from a background
// (non-main-actor) context, and this project defaults every declaration to
// the main actor otherwise.
//
// `Equatable` is what lets MeetingCoordinator notice "the model size actually
// changed" in Config's `didSet` (see SettingsView.swift) and only reload the
// whisper model then, instead of on every unrelated settings edit.
nonisolated enum WhisperModelSize: String, CaseIterable, Identifiable, Codable, Sendable, Equatable {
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
/// so it qualifies, which lets the background audio code read it. `Codable`
/// lets MeetingCoordinator serialize it to JSON for UserDefaults.
struct Config: Sendable, Codable {

    // MARK: - Who we're listening for

    /// Your name, as you'd spell it.
    var myName: String = "Karthik"

    /// Common ways speech-to-text mangles the name. Whisper writes down what it
    /// *heard*, so a colleague saying "car-teek" often lands in the transcript as
    /// literally "car teak" or "cartier". Every string here is compared against
    /// the transcript, so add whatever you see go wrong in real meetings.
    ///
    /// "cartik" was added after real Stage 2 testing: whisper's base.en model
    /// transcribed both "Karthik" and "Kar-teek" as "Cartik" — a completely
    /// different spelling that NameMatcher's fuzzy scoring alone would never
    /// have connected back to "Karthik" (see NameMatcher.swift for why). The
    /// rest of the new entries are the same mishearing pattern (k → c, dropped
    /// "h") applied preemptively to the other spellings already in this list.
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
        "cartik",
        "kartic",
        "karthic",
        "khartik",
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

    /// Your ntfy.sh topic (see https://ntfy.sh/docs/) — posting to
    /// `https://ntfy.sh/<topic>` pushes an alert to every device subscribed to
    /// that topic, which is how a match reaches your phone rather than just
    /// this Mac's own Notification Center. Leave blank to skip phone alerts
    /// entirely; the local macOS notification still fires either way.
    var ntfyTopic: String = "karthik-meetingping"

    // MARK: -

    /// The single shared configuration the app runs with.
    // `nonisolated` because this project defaults every declaration to the main actor,
    // and we need to read this default from background code too.
    nonisolated static let `default` = Config()
}
