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
//  case: local notification submission and async network I/O do not need a separate
//  worker actor. Staying on the main actor also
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

    /// Your ntfy.sh topic. Same "just write the new value in" pattern as
    /// `cooldownSeconds` above — MeetingCoordinator pushes Config edits here.
    var ntfyEnabled: Bool
    var ntfyTopic: String

    /// When the last notification attempt began. `nil` until the first one
    /// does, so the very first match is never held back by a cooldown that
    /// hasn't started yet.
    private var lastNotificationDate: Date?

    private(set) var hasPermission = false

    init(cooldownSeconds: TimeInterval, ntfyTopic: String, ntfyEnabled: Bool) {
        self.cooldownSeconds = cooldownSeconds
        self.ntfyTopic = ntfyTopic
        self.ntfyEnabled = ntfyEnabled
    }

    // MARK: - Permission

    /// Asks for notification permission, showing the system prompt the first
    /// time this runs. Like Screen Recording, this is a one-time grant — call
    /// it when the user starts listening, before a real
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

    /// Attempts to notify about `match` on both channels: a local macOS
    /// notification, and a push via ntfy.sh so it also reaches your phone.
    /// Always returns what happened to the *local* notification specifically,
    /// so the caller can log something more useful than a bare "didn't send"
    /// — that's the whole point of tuning `notificationCooldownSeconds`
    /// against what you see in the log. The ntfy.sh attempt logs its own
    /// outcome directly to the console (see `sendNtfyNotification` below)
    /// rather than folding into this return value, since it's a second,
    /// independent channel with its own failure modes (network, topic typo,
    /// missing sandbox entitlement) that aren't about local permission/cooldown.
    ///
    /// ntfy deliberately does NOT require `hasPermission` — that flag is
    /// about the macOS notification banner specifically. If you've denied
    /// local notifications but ntfy.sh is configured, your phone should
    /// still get the alert.
    @discardableResult
    func notify(match: NameMatch) async -> NotificationOutcome {
        if let remaining = Self.cooldownRemaining(cooldown: cooldownSeconds,
                                                   lastNotificationDate: lastNotificationDate,
                                                   now: Date()) {
            return .skippedCooldown(secondsRemaining: remaining)
        }

        // Mark the attempt now, before either channel runs, so the cooldown
        // measures "since we last tried to alert you" rather than "since the
        // local banner specifically succeeded" — otherwise a denied local
        // permission would mean the cooldown never engages at all.
        lastNotificationDate = Date()

        async let ntfySend: Void = sendNtfyNotification(match: match)

        let localOutcome: NotificationOutcome
        if hasPermission {
            let content = UNMutableNotificationContent()
            content.title = "Your name was mentioned!"
            content.body = match.snippet
            content.sound = .default

            // `trigger: nil` means "post immediately" — there's nothing to
            // schedule here, this is a live alert about speech that just happened.
            let request = UNNotificationRequest(identifier: UUID().uuidString,
                                                content: content,
                                                trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
                localOutcome = .sent
            } catch {
                log.error("Failed to post local notification: \(error.localizedDescription)")
                localOutcome = .failed(error.localizedDescription)
            }
        } else {
            localOutcome = .permissionDenied
        }

        await ntfySend
        return localOutcome
    }

    /// Optional external delivery. Never log topics, snippets or response bodies.
    private func sendNtfyNotification(match: NameMatch) async {
        guard let request = Self.ntfyRequest(topic: ntfyTopic, snippet: match.snippet, enabled: ntfyEnabled) else { return }
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            if let response = response as? HTTPURLResponse,
               !(200...299).contains(response.statusCode) {
                log.error("ntfy.sh returned HTTP \(response.statusCode)")
            }
        } catch {
            log.error("ntfy.sh delivery failed (details omitted for privacy).")
        }
    }

    /// Restrict topics to one path segment; reject queries, fragments and URLs.
    /// A configured topic sends the surrounding transcript snippet to ntfy.sh.
    static func ntfyRequest(topic: String, snippet: String, enabled: Bool = false) -> URLRequest? {
        guard enabled else { return nil }
        let topic = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !topic.isEmpty, topic.count <= 64, topic.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let url = URL(string: "https://ntfy.sh/\(topic)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.httpBody = Data(snippet.utf8)
        request.setValue("Your name was mentioned!", forHTTPHeaderField: "Title")
        request.setValue("default", forHTTPHeaderField: "Priority")
        request.setValue("loudspeaker", forHTTPHeaderField: "Tags")
        return request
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
