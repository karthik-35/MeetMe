//
//  ContentView.swift
//  MeetMe
//
//  As of Stage 4, this shows the whole pipeline: permission banners for both
//  Screen Recording and Notifications, a start/stop button, a status light,
//  and a live log covering every stage from raw audio to a sent notification.
//

import SwiftUI

struct ContentView: View {
    @Environment(MeetingCoordinator.self) private var coordinator

    /// The standard SwiftUI action for opening whatever window the app's
    /// `Settings` scene declares (see MeetMeApp.swift) — this is what the gear
    /// button below calls. It's an environment value because "how a Settings
    /// window opens" is a platform detail SwiftUI handles for you.
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if !coordinator.hasScreenRecordingPermission {
                permissionCard
            }
            if case .failed(let reason) = coordinator.transcriberState {
                modelMissingCard(reason: reason)
            }
            if coordinator.notificationPermissionState == .denied {
                notificationPermissionCard
            }
            controls
            transcriberStatusLine
            notificationStatusLine
            Divider()
            logView
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 480)
        // Re-check permission whenever the window becomes active again — the user
        // may have just flipped the switch in System Settings.
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didBecomeActiveNotification)) { _ in
            coordinator.refreshPermissionStatus()
        }
    }

    // MARK: - Sections

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("MeetMe")
                    .font(.largeTitle.bold())
                Text("Listens to your meeting audio and tells you when your name comes up.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")
        }
    }

    /// Shown only while permission is missing. Explains *why* we need something as
    /// alarming-sounding as screen recording.
    private var permissionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Screen Recording permission needed", systemImage: "lock.shield")
                .font(.headline)

            Text("""
            macOS bundles system-audio capture into the Screen Recording permission — \
            there's no separate "system audio" toggle. MeetMe only reads the audio; \
            it never records, stores, or transmits your screen.

            Press Start below to get the prompt, or grant it directly in System \
            Settings, then quit and relaunch MeetMe.
            """)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Button("Open System Settings") {
                openScreenRecordingSettings()
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    /// A quiet one-line status while the model is loading or once it's ready —
    /// separate from `modelMissingCard`, which only appears on real failure.
    private var transcriberStatusLine: some View {
        HStack(spacing: 6) {
            switch coordinator.transcriberState {
            case .loading:
                ProgressView().controlSize(.mini)
                Text("Loading whisper model…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ready:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Whisper model ready (\(coordinator.config.whisperModelSize.rawValue))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed:
                EmptyView()   // the card above already explains the problem
            }
        }
    }

    /// A quiet one-line status once notification permission is resolved.
    /// Nothing shows while it's still `.notRequested` (the brief moment right
    /// after launch) or `.denied` (the card above already covers that case).
    private var notificationStatusLine: some View {
        HStack(spacing: 6) {
            if coordinator.notificationPermissionState == .granted {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Notifications enabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Shown only if the model file itself is missing or failed to load — a
    /// separate, more serious card than the quiet status line above, since
    /// nothing will transcribe at all until this is fixed.
    private func modelMissingCard(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Whisper model not loaded", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)

            Text(reason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            Button("Open Models Folder") {
                NSWorkspace.shared.activateFileViewerSelecting([Transcriber.modelsDirectory])
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    /// Shown only if notification permission was actually asked for and
    /// refused. Matches are still found and logged either way — this only
    /// affects whether Stage 4's actual alert banner can appear.
    private var notificationPermissionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notifications are turned off", systemImage: "bell.slash.fill")
                .font(.headline)

            Text("""
            MeetMe can still detect your name and log it below, but without \
            notification permission it can't show you an alert when it happens.
            """)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            Button("Open Notification Settings") {
                openNotificationSettings()
            }
            .controlSize(.small)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controls: some View {
        HStack(spacing: 16) {
            Button(coordinator.isRunning ? "Stop" : "Start Listening") {
                Task {
                    if coordinator.isRunning {
                        await coordinator.stop()
                    } else {
                        await coordinator.start()
                    }
                }
            }
            .disabled(coordinator.status == .starting || coordinator.status == .stopping)
            .keyboardShortcut(.defaultAction)
            .controlSize(.large)

            statusIndicator

            Spacer()

            levelMeter
        }
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(coordinator.status.color)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 0) {
                Text(coordinator.status.label)
                    .font(.callout.weight(.medium))
                if case .failed(let reason) = coordinator.status {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// A crude bar showing the last chunk's peak level. If audio is playing and
    /// this bar stays empty, capture isn't actually picking anything up.
    private var levelMeter: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text("Level")
                .font(.caption2)
                .foregroundStyle(.secondary)
            ProgressView(value: Double(min(coordinator.lastChunkLevel, 1)))
                .frame(width: 90)
        }
    }

    private var logView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Activity")
                    .font(.headline)
                Spacer()
                Text("\(coordinator.chunkCount) chunks · \(String(format: "%.1f", coordinator.totalSecondsCaptured))s")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("Clear") { coordinator.clearLog() }
                    .controlSize(.small)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(coordinator.logEntries) { entry in
                            logRow(entry).id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(Color(nsColor: .textBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 6))
                // Keep the newest line visible as it streams in.
                .onChange(of: coordinator.logEntries.last?.id) { _, newID in
                    guard let newID else { return }
                    withAnimation { proxy.scrollTo(newID, anchor: .bottom) }
                }
            }
        }
    }

    private func logRow(_ entry: LogEntry) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: entry.kind.symbolName)
                .foregroundStyle(entry.kind.color)
                .font(.caption)
                .frame(width: 14)
            Text(entry.formattedTime)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.tertiary)
            Text(entry.message)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Actions

    private func openScreenRecordingSettings() {
        // Deep link straight to the right pane of System Settings.
        let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        NSWorkspace.shared.open(url)
    }

    private func openNotificationSettings() {
        let url = URL(string:
            "x-apple.systempreferences:com.apple.preference.notifications")!
        NSWorkspace.shared.open(url)
    }
}

#Preview {
    ContentView()
        .environment(MeetingCoordinator())
}
