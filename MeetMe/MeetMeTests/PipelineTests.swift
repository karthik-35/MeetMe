import Testing
import Foundation
@testable import MeetMe

@Suite("Pipeline safety")
struct PipelineTests {
    @Test("Slow inference cannot create an unbounded backlog")
    func backpressure() {
        var gate = TranscriptionGate()
        let ticket = gate.begin()!
        for _ in 0..<100 { #expect(gate.begin() == nil) }
        let accepted = gate.finish(ticket)
        #expect(accepted)
        #expect(gate.begin() != nil)
    }

    @Test("Stopping or changing models invalidates in-flight results")
    func staleResult() {
        var gate = TranscriptionGate()
        let previous = gate.begin()!
        gate.invalidate()
        #expect(gate.begin() == nil) // C inference must finish before another starts.
        let staleAccepted = gate.finish(previous)
        #expect(!staleAccepted)
        let current = gate.begin()!
        let currentAccepted = gate.finish(current)
        #expect(currentAccepted)
    }

    @Test("Peak audio level handles silence, empty and negative samples")
    @MainActor func peakLevel() {
        #expect(MeetingCoordinator.peakLevel(of: []) == 0)
        #expect(MeetingCoordinator.peakLevel(of: [0, 0]) == 0)
        #expect(MeetingCoordinator.peakLevel(of: [-0.8, 0.2, -0.1]) == 0.8)
    }

    @Test("Fresh installs never send transcript snippets externally")
    @MainActor func localOnlyDefault() {
        #expect(Config.default.ntfyTopic.isEmpty)
        #expect(!Config.default.ntfyEnabled)
        #expect(Notifier.ntfyRequest(topic: Config.default.ntfyTopic, snippet: "private") == nil)
    }

    @Test("Topics cannot inject URL queries, fragments or extra paths")
    @MainActor func invalidTopics() {
        for topic in ["", " ", "topic?x=1", "topic#fragment", "a/b", "https://example.com", "a%2fb", "a\nb", String(repeating: "a", count: 65)] {
            #expect(Notifier.ntfyRequest(topic: topic, snippet: "private", enabled: true) == nil)
        }
    }

    @Test("Opted-in ntfy delivery sends only to a valid topic")
    @MainActor func validTopic() {
        let request = Notifier.ntfyRequest(topic: " test-topic_42 ", snippet: "example snippet", enabled: true)
        #expect(request?.url?.absoluteString == "https://ntfy.sh/test-topic_42")
        #expect(request?.httpMethod == "POST")
        #expect(request?.httpBody == Data("example snippet".utf8))
    }
    @Test("A topic alone cannot opt in to external delivery")
    @MainActor func topicWithoutConsent() {
        #expect(Notifier.ntfyRequest(topic: "configured-topic", snippet: "private") == nil)
        #expect(Notifier.ntfyRequest(topic: "configured-topic", snippet: "private", enabled: false) == nil)
        #expect(Notifier.ntfyRequest(topic: "", snippet: "private", enabled: true) == nil)
    }

}
