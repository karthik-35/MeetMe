import Testing
@testable import MeetMe

@Suite("Activity privacy")
struct ActivityPrivacyTests {
    private let privateText = "PRIVATE_MEETING_CONTENT"
    private var match: NameMatch {
        NameMatch(matchedVariant: "PRIVATE_NAME", matchedText: "PRIVATE_NAME",
                  confidence: 90, snippet: privateText)
    }

    @Test("Transcripts are hidden without session diagnostic consent")
    func transcriptHidden() {
        let message = ActivityMessages.transcript(privateText, chunk: 1)
        #expect(!message.contains(privateText))
        #expect(message.contains("text hidden"))
    }

    @Test("Match activity contains similarity but no name or surrounding speech by default")
    func matchHidden() {
        let message = ActivityMessages.match(match)
        #expect(!message.contains(privateText))
        #expect(!message.contains(match.matchedText))
        #expect(message.contains("90"))
    }

    @Test("Explicit diagnostic consent reveals text only in the Activity message")
    func diagnosticOptIn() {
        #expect(ActivityMessages.transcript(privateText, chunk: 1, includeText: true).contains(privateText))
        #expect(ActivityMessages.match(match, includeText: true).contains(privateText))
    }
}
