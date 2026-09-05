//
//  Notifier.swift
//  MeetMe
//
//  Sends a native macOS notification when NameMatcher finds your name in the
//  transcript, with a cooldown so five mentions in one sentence don't turn
//  into five separate banners stealing your focus right back.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  WHY THIS TYPE IS *NOT* MARKED `nonisolated` LIKE THE OTHERS
//  ─────────────────────────────────────────────────────────────────────────────
//  This project defaults every type to the main actor unless it opts out — and
//  you've seen several files opt out (AudioCapture, Transcriber, NameMatcher)
//  because they do slow or background-queue work. Notifier is the opposite
//  case: posting a notification is fast, local, and network-free, so there's no
//  benefit to running it off the main thread. Staying on the main actor also
//  means the cooldown check-then-update below can never race with itself —
//  MeetingCoordinator (also main-actor) is the only thing that ever calls this,
//  one match at a time.
//

import Foundation
import OSLog
import UserNotifications

/// What happened when we tried to notify about a match. A plain Bool would
/// blur together "cooldown skipped it" and "permission was denied" — worth
/// telling apart in the log while tuning `notificationCooldownSeconds`.
enum NotificationOutcome: Equatable {
    case sent
    case skippedCooldown(secondsRemaining: TimeInterval)
    case permissionDenied
    case failed(String)
}

final class Notifier {

    private let log = Logger(subsystem: "com.karthik.MeetMe", category: "Notifier")

    /// A `var`, not a `let` — Stage 5's Settings screen lets you edit this
    /// while the app is running, and MeetingCoordinator just writes the new
    /// value straight in here (see its Config `didSet`). No reload needed:
    /// the very next `notify` call reads whatever this currently holds.
    var cooldownSeconds: TimeInterval

    /// When the last notification actually went out. `nil` until the first one
    /// does, so the very first match is never held back by a cooldown that
    /// hasn't started yet.
    private var lastNotificationDate: Date?

    private(set) var hasPermission = false

    init(cooldownSeconds: TimeInterval) {
        self.cooldownSeconds = cooldownSeconds
    }

    // MARK: - Permission

    /// Asks for notification permission, showing the system prompt the first
    /// time this runs. Like Screen Recording, this is a one-time grant — call
    /// it once at app startup so it's already resolved by the time a real
    /// match happens.
    @discardableResult
    func requestPermission() async -> Bool {
        do {
            hasPermission = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound])
        } catch {
            log.error("Notification permission request failed: \(error.localizedDescription)")
            hasPermission = false
        }
        return hasPermission
    }

    /// Re-checks the current permission state without prompting — for noticing
    /// that the user flipped it on/off in System Settings after launch.
    func refreshPermissionStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        hasPermission = settings.authorizationStatus == .authorized
    }

    // MARK: - Notifying

    /// Attempts to notify about `match`. Always returns what actually
    /// happened, so the caller can log something more useful than a bare
    /// "didn't send" — that's the whole point of tuning
    /// `notificationCooldownSeconds` against what you see in the log.
    @discardableResult
    func notify(match: NameMatch) async -> NotificationOutcome {
        guard hasPermission else { return .permissionDenied }

        if let remaining = Self.cooldownRemaining(cooldown: cooldownSeconds,
                                                   lastNotificationDate: lastNotificationDate,
                                                   now: Date()) {
            return .skippedCooldown(secondsRemaining: remaining)
        }

        let content = UNMutableNotificationContent()
        content.title = "Your name was mentioned!"
        content.body = match.snippet
        content.sound = .default

        // `trigger: nil` means "post immediately" — there's nothing to schedule
        // here, this is a live alert about speech that just happened.
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
            lastNotificationDate = Date()
            return .sent
        } catch {
            log.error("Failed to post notification: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }

    /// The cooldown decision, pulled out as a pure function (no `self`, no I/O,
    /// `now` passed in rather than read from the clock internally) specifically
    /// so it can be unit tested — see NotifierTests.swift — without touching
    /// the real notification system or waiting on real wall-clock time.
    ///
    /// Returns how many seconds are left on the cooldown, or `nil` if a
    /// notification is allowed right now.
    static func cooldownRemaining(cooldown: TimeInterval, lastNotificationDate: Date?, now: Date) -> TimeInterval? {
        guard let lastNotificationDate else { return nil }   // never notified before — nothing to wait on
        let elapsed = now.timeIntervalSince(lastNotificationDate)
        let remaining = cooldown - elapsed
        return remaining > 0 ? remaining : nil
    }
}
