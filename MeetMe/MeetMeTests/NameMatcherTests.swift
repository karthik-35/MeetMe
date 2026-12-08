//
//  NameMatcherTests.swift
//  MeetMeTests
//
//  NameMatcher is a pure, dependency-free type specifically so it can be tested
//  like this: no audio, no whisper, no UI — just strings in, answers out.
//
//  Run these from Xcode with Cmd+U, or from the command line with:
//      xcodebuild test -project MeetMe.xcodeproj -scheme MeetMe
//

import Testing
@testable import MeetMe

/// A small, fixed config so these tests don't silently change behavior if you
/// later edit Config.default's real name list while tuning the app.
private func testConfig() -> Config {
    var config = Config.default
    config.myName = "Karthik"
    config.nameVariants = ["kartik", "car-teek", "kar-tick", "cartik", "karthick"]
    config.fuzzyMatchThreshold = 80
    return config
}

@Suite("NameMatcher")
struct NameMatcherTests {

    @Test("Exact name match")
    func exactMatch() {
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "let's bring in karthik for this one")
        #expect(result != nil)
        #expect(result?.matchedText == "karthik")
    }

    @Test("Hyphenated two-word variant matches across transcript word boundaries")
    func hyphenatedVariantMatches() {
        // This is the example from the Stage 3 spec: whisper is unlikely to ever
        // produce the literal hyphen "car-teek" — it'll show up as two separate
        // words in the transcript. NameMatcher needs to bridge that gap itself.
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "let's hear from car teek now")
        #expect(result != nil)
        #expect(result?.matchedVariant == "car-teek")
        #expect(result?.matchedText == "car teek")
    }

    @Test("Real-world Stage 2 mishearing matches its own variant exactly")
    func cartikMatchesExactly() {
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "hey quick question for cartik")
        #expect(result != nil)
        #expect(result?.confidence == 100)
    }

    @Test("Unrelated speech does not match")
    func unrelatedSpeechDoesNotMatch() {
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "let's move on to the next agenda item")
        #expect(result == nil)
    }

    @Test("A different but similarly-spelled name does not false-positive")
    func differentNameDoesNotMatch() {
        // Guards against the fuzzy threshold being so loose that any short name
        // matches. "Kevin" and "Karthik" share very little in common.
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "let's check in with kevin about this")
        #expect(result == nil)
    }

    @Test("Snippet includes surrounding words, not just the matched word")
    func snippetIncludesContext() {
        let matcher = NameMatcher(config: testConfig())
        let result = matcher.findMatch(in: "before we start let's hear from karthik about the roadmap next")
        #expect(result != nil)
        #expect(result!.snippet.contains("karthik"))
        #expect(result!.snippet.count > "karthik".count)
    }

    @Test("Confidence score falls as edits from a variant increase")
    func confidenceDecreasesWithMoreEdits() {
        let matcher = NameMatcher(config: testConfig())
        let exact = matcher.findMatch(in: "karthik")!
        let close = matcher.findMatch(in: "karthic")!   // one substitution away
        #expect(exact.confidence > close.confidence)
    }

    @Test("Threshold gates whether a near-miss counts as a match")
    func thresholdGatesNearMisses() {
        var strict = testConfig()
        strict.fuzzyMatchThreshold = 95
        let strictMatcher = NameMatcher(config: strict)
        // "karthek" is a couple of letters off from every configured variant —
        // close enough for a loose threshold, not for a strict one.
        #expect(strictMatcher.findMatch(in: "is karthek on the call") == nil)

        var loose = testConfig()
        loose.fuzzyMatchThreshold = 60
        let looseMatcher = NameMatcher(config: loose)
        #expect(looseMatcher.findMatch(in: "is karthek on the call") != nil)
    }
    @Test("Empty names and punctuation-only transcripts cannot match")
    func emptyInputs() {
        var config = testConfig()
        config.myName = ""
        config.nameVariants = ["", "---"]
        #expect(NameMatcher(config: config).findMatch(in: "karthik") == nil)
        #expect(NameMatcher(config: testConfig()).findMatch(in: "... !!!") == nil)
        #expect(NameMatcher(config: testConfig()).findMatch(in: "") == nil)
    }

    @Test("Case and surrounding punctuation normalize correctly")
    func punctuationAndCase() {
        let result = NameMatcher(config: testConfig()).findMatch(in: "Hello, KARTHIK!")
        #expect(result?.confidence == 100)
        #expect(result?.matchedText == "KARTHIK")
    }

}
