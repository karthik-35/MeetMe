//
//  NameMatcher.swift
//  MeetMe
//
//  Pure, dependency-free fuzzy string matching: given a piece of transcribed
//  text, decide whether it likely contains your name. Deliberately independent
//  of AudioCapture, Transcriber, and the UI — it just takes a String in and
//  gives an answer back, which is what makes it easy to unit test (see
//  MeetMeTests/NameMatcherTests.swift) and to tune in isolation from everything
//  else in the pipeline.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  WHY FUZZY MATCHING, NOT EXACT STRING MATCHING
//  ─────────────────────────────────────────────────────────────────────────────
//  Whisper doesn't transcribe your name — it transcribes what it *heard*, spelled
//  however its language model thinks that sound is most likely spelled. Real
//  Stage 2 testing turned "Karthik" and "Kar-teek" into "Cartik" — a real word
//  Swift's `==` would never connect to "Karthik". Exact matching would miss it.
//
//  Two mechanisms work together here, and it matters which one is doing which
//  job when you're tuning this later:
//
//    1. `Config.nameVariants` is the primary defense — every *distinct spelling*
//       whisper is known to produce for your name goes in that list verbatim
//       ("cartik", "karthick", ...). A wildly different-looking spelling of the
//       same sound (Karthik → Cartik) is not something string similarity can
//       discover on its own — you have to have heard it once and added it.
//    2. Fuzzy matching (this file) is the secondary safety net *around* each of
//       those known spellings — it catches small noise on top of a spelling you
//       already listed: a dropped letter, a doubled letter, a trailing "s", a
//       stray hyphen. It is not a substitute for adding a new variant when you
//       hear a genuinely new mishearing; it's what stops threshold-tuning from
//       having to be pixel-perfect around every variant you do list.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  WHICH FUZZY-MATCHING ALGORITHM, AND WHY
//  ─────────────────────────────────────────────────────────────────────────────
//  Python's rapidfuzz has no direct Swift equivalent, so this implements the
//  same underlying idea by hand, using Levenshtein edit distance — the minimum
//  number of single-character insertions, deletions, or substitutions needed to
//  turn one string into another — turned into a 0-100 "similarity score" by
//  comparing that distance to the length of the longer string:
//
//      similarity = 100 × (1 − editDistance / longerLength)
//
//  Identical strings score 100; a string needing edits equal to its own length
//  scores 0. This is simpler than rapidfuzz's default algorithm (which uses a
//  slightly different alignment, tuned for longer multi-word text) but for
//  comparing single short words or names — all this app needs — it produces
//  very similar, easy-to-reason-about results, and the whole implementation is
//  about 15 lines anyone can read.
//

import Foundation

/// One confirmed (above-threshold) match of your name in a piece of text.
///
/// `nonisolated` + `Sendable`: this project defaults every type to the main
/// actor, but NameMatcher does pure, fast, synchronous string work with no
/// shared mutable state — there's no reason to force it (or its test suite)
/// onto the main thread specifically.
nonisolated struct NameMatch: Equatable, Sendable {
    /// Which entry in Config (myName or one of nameVariants) matched, in the
    /// spelling you configured it with.
    let matchedVariant: String
    /// The literal word(s) from the transcript that triggered the match.
    let matchedText: String
    /// 0-100. Higher means closer to an exact match.
    let confidence: Double
    /// A few words of surrounding context, for a human reading the log or
    /// notification to see what was actually said.
    let snippet: String
}

/// Scans transcribed text for your name using fuzzy string matching.
///
/// This is a `struct`, not a class — it holds no mutable state after `init`,
/// so a single instance is safe to reuse (and to share across threads) for as
/// long as the app runs. `MeetingCoordinator` builds one from `Config` once.
nonisolated struct NameMatcher: Sendable {

    /// Every configured name/variant, canonicalized (see `canonicalize` below),
    /// paired with its original spelling for display purposes.
    private let candidates: [(canonical: String, display: String)]

    private let threshold: Double

    /// The widest transcript window (in words) we'll ever check.
    ///
    /// It's tempting to compute this from the configured variants themselves
    /// (e.g. "car tick" is 2 words, so check windows up to 2). That's actually
    /// wrong: a *hyphenated* variant like "car-teek" is a single token with no
    /// space in it — counting spaces would say it needs only a 1-word window —
    /// but whisper has no reason to ever transcribe a hyphen; it's overwhelmingly
    /// likely to come out as two separate words ("car teek"), which needs a
    /// 2-word window to catch. So instead of inferring this from punctuation
    /// that speech-to-text won't reproduce anyway, we just use a fixed cap: no
    /// real name needs more than a few spoken syllables, and checking a couple
    /// of extra window sizes is essentially free at this scale.
    private static let maxWindowSize = 3

    init(config: Config) {
        self.threshold = config.fuzzyMatchThreshold

        var allNames = config.nameVariants
        allNames.append(config.myName)

        var candidates: [(canonical: String, display: String)] = []
        for name in allNames {
            let canonical = Self.canonicalize(name)
            guard !canonical.isEmpty else { continue }   // ignore blank entries
            candidates.append((canonical, name))
        }
        self.candidates = candidates
    }

    /// Scans `text` for the single best above-threshold match against any
    /// configured name/variant. Returns `nil` if nothing scored high enough —
    /// callers should treat that as "no match", not log it, and move on.
    func findMatch(in text: String) -> NameMatch? {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return nil }

        var best: (score: Double, display: String, range: Range<Int>)?

        // Slide windows of 1 word, then 2 words, etc., up to the longest
        // configured variant. This is what lets a two-word variant like
        // "car tick" match two separate transcript words, while a one-word
        // variant like "cartik" still matches a single word.
        let maxWindow = min(Self.maxWindowSize, words.count)
        for windowSize in 1...maxWindow {
            for start in 0...(words.count - windowSize) {
                let range = start..<(start + windowSize)
                let window = Self.canonicalize(words[range].joined(separator: " "))
                guard !window.isEmpty else { continue }

                for candidate in candidates {
                    let score = Self.similarity(window, candidate.canonical)
                    if score >= threshold, best == nil || score > best!.score {
                        best = (score, candidate.display, range)
                    }
                }
            }
        }

        guard let best else { return nil }

        // Trim stray leading/trailing punctuation ("Karthik," → "Karthik") so the
        // displayed match reads cleanly — matching itself already ignored
        // punctuation via `canonicalize`, this only affects what's shown.
        let displayText = words[best.range]
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet.alphanumerics.inverted)

        return NameMatch(matchedVariant: best.display,
                          matchedText: displayText,
                          confidence: best.score,
                          snippet: Self.snippet(words: words, matchedRange: best.range))
    }

    // MARK: - Text normalization

    /// Lowercases and strips everything but letters and digits, so "Kar-Teek",
    /// "kar teek", and "karteek" all compare equal. This single canonical form
    /// is what lets hyphenated, spaced, and squashed-together variants (all of
    /// which appear in Config.nameVariants) share the same matching code path,
    /// instead of needing special-case handling for each punctuation style.
    private static func canonicalize(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: - Similarity scoring

    private static func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let distance = levenshteinDistance(a, b)
        let longerLength = max(a.count, b.count)
        return 100.0 * (1.0 - Double(distance) / Double(longerLength))
    }

    /// Classic dynamic-programming edit distance, computed with two rows
    /// instead of a full grid (we only ever need the previous row to compute
    /// the next one). `a` and `b` are always short — single words or short
    /// phrases — so this is plenty fast without any further optimization.
    private static func levenshteinDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }

        var previousRow = Array(0...b.count)
        var currentRow = [Int](repeating: 0, count: b.count + 1)

        for i in 1...a.count {
            currentRow[0] = i
            for j in 1...b.count {
                if a[i - 1] == b[j - 1] {
                    currentRow[j] = previousRow[j - 1]   // characters match, no edit needed
                } else {
                    let substitution = previousRow[j - 1] + 1
                    let deletion = previousRow[j] + 1
                    let insertion = currentRow[j - 1] + 1
                    currentRow[j] = min(substitution, deletion, insertion)
                }
            }
            previousRow = currentRow
        }
        return previousRow[b.count]
    }

    // MARK: - Snippet

    /// A few words before and after the match, so the log/notification shows a
    /// human-readable amount of context rather than just the matched word(s).
    private static func snippet(words: [String], matchedRange: Range<Int>, contextWords: Int = 4) -> String {
        let start = max(0, matchedRange.lowerBound - contextWords)
        let end = min(words.count, matchedRange.upperBound + contextWords)
        return words[start..<end].joined(separator: " ")
    }
}
