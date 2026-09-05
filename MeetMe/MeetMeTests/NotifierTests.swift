//
//  NotifierTests.swift
//  MeetMeTests
//
//  Notifier's actual `notify(match:)` calls the real UNUserNotificationCenter,
//  which needs live system permission — not something to trigger from an
//  automated test. Its cooldown *decision*, though, is a pure function
//  (`Notifier.cooldownRemaining`) with no I/O, specifically so the timing math
//  can be tested directly, with fake dates, no waiting around required.
//

import Testing
@testable import MeetMe
import Foundation

@Suite("Notifier cooldown")
struct NotifierTests {

    @Test("No previous notification means no cooldown")
    func firstNotificationIsNeverBlocked() {
        let remaining = Notifier.cooldownRemaining(cooldown: 30, lastNotificationDate: nil, now: Date())
        #expect(remaining == nil)
    }

    @Test("A notification just sent blocks a new one")
    func recentNotificationBlocksNewOne() {
        let now = Date()
        let justSent = now.addingTimeInterval(-5)   // 5 seconds ago
        let remaining = Notifier.cooldownRemaining(cooldown: 30, lastNotificationDate: justSent, now: now)
        #expect(remaining != nil)
        #expect(remaining! > 24 && remaining! < 26)   // ~25s left on a 30s cooldown
    }

    @Test("A notification from long ago does not block a new one")
    func oldNotificationDoesNotBlock() {
        let now = Date()
        let longAgo = now.addingTimeInterval(-60)   // a full minute ago
        let remaining = Notifier.cooldownRemaining(cooldown: 30, lastNotificationDate: longAgo, now: now)
        #expect(remaining == nil)
    }

    @Test("The moment a cooldown expires, a new notification is allowed")
    func cooldownBoundaryIsInclusive() {
        let now = Date()
        let exactlyCooldownAgo = now.addingTimeInterval(-30)
        let remaining = Notifier.cooldownRemaining(cooldown: 30, lastNotificationDate: exactlyCooldownAgo, now: now)
        #expect(remaining == nil)
    }
}
