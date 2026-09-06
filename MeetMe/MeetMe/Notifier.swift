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

    /// Your ntfy.sh topic. Same "just write the new value in" pattern as
    /// `cooldownSeconds` above — MeetingCoordinator pushes Config edits here.
    var ntfyTopic: String

    /// When the last notification actually went out. `nil` until the first one
    /// does, so the very first match is never held back by a cooldown that
    /// hasn't started yet.
    private var lastNotificationDate: Date?

    private(set) var hasPermission = false

    init(cooldownSeconds: TimeInterval, ntfyTopic: String) {
        self.cooldownSeconds = cooldownSeconds
        self.ntfyTopic = ntfyTopic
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

    /// Posts to ntfy.sh (https://ntfy.sh/docs/publish/) so the alert reaches
    /// a subscribed phone, not just this Mac. Heavily logged with `print` —
    /// temporary, deliberately loud diagnostics for confirming this actually
    /// fires end to end; fine to dial back to `log.debug` once confirmed working.
    private func sendNtfyNotification(match: NameMatch) async {
        let topic = ntfyTopic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !topic.isEmpty else {
            print("[ntfy] Skipped: no topic configured (Config.ntfyTopic is blank).")
            return
        }

        guard let url = URL(string: "https://ntfy.sh/\(topic)") else {
            print("[ntfy] Skipped: '\(topic)' did not form a valid URL.")
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(match.snippet.utf8)
        request.setValue("Your name was mentioned!", forHTTPHeaderField: "Title")
        request.setValue("default", forHTTPHeaderField: "Priority")
        request.setValue("loudspeaker", forHTTPHeaderField: "Tags")

        print("[ntfy] POST \(url.absoluteString)  topic='\(topic)'  body='\(match.snippet)'")

        do {
            let (responseData, response) = try await URLSession.shared.data(for: request)
            let responseText = String(data: responseData, encoding: .utf8) ?? "<non-UTF8 body, \(responseData.count) bytes>"
            if let httpResponse = response as? HTTPURLResponse {
                print("[ntfy] Response: HTTP \(httpResponse.statusCode) — \(responseText)")
                if !(200...299).contains(httpResponse.statusCode) {
                    log.error("ntfy.sh returned HTTP \(httpResponse.statusCode): \(responseText)")
                }
            } else {
                print("[ntfy] Response was not HTTP: \(response) — body: \(responseText)")
            }
        } catch {
            // A sandboxed app missing com.apple.security.network.client fails
            // right here, typically with a "not permitted" / "not connected"
            // NSURLError before any packet leaves the machine — that failure
            // looks identical to a real offline network, which is why this is
            // printed rather than silently caught.
            print("[ntfy] Request failed: \(error)")
            log.error("ntfy.sh request failed: \(error.localizedDescription)")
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
