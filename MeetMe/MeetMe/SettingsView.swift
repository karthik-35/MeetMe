//
//  SettingsView.swift
//  MeetMe
//
//  Stage 5: a plain SwiftUI window for editing Config without touching code.
//  Opened via the app's standard "Settings…" menu item (⌘,) — SwiftUI wires
//  that up automatically once MeetMeApp declares a `Settings` scene, and also
//  via a gear button in the main window for anyone who doesn't know that
//  shortcut yet.
//
//  ─────────────────────────────────────────────────────────────────────────────
//  HOW EDITS HERE REACH THE RUNNING PIPELINE
//  ─────────────────────────────────────────────────────────────────────────────
//  Every control below binds directly to a field on `coordinator.config`
//  (e.g. `$coordinator.config.myName`). There's no separate "Save" step and no
//  copy of the settings living only in this view — the moment you type a
//  character or drag a slider, `MeetingCoordinator.config`'s `didSet` (see
//  MeetingCoordinator.swift) fires, persists the change, and pokes whatever
//  needs to know about it. That's what "takes effect without rebuilding"
//  means in practice: this window is just a UI for a value that was always
//  live.
//
//  `@Bindable var coordinator = coordinator` below looks a little odd the
//  first time you see it. `coordinator` arrives via `@Environment`, which
//  only lets you *read* its properties. To get a two-way `$`-binding (needed
//  for TextField, Slider, Picker, etc.) you wrap it in `@Bindable` — this line
//  creates a local variable that shadows the environment one, purely so `$`
//  bindings work. This is the standard pattern for editing an `@Observable`
//  object's properties from a view that received it via `@Environment`.
//

import SwiftUI

struct SettingsView: View {
    @Environment(MeetingCoordinator.self) private var coordinator

    /// Text currently typed into the "add a variant" field — this is the one
    /// piece of state that's genuinely local to this view (it isn't a saved
    /// setting until you press Add).
    @State private var newVariantText = ""

    var body: some View {
        @Bindable var coordinator = coordinator

        Form {
            Section("Your Name") {
                TextField("Name", text: $coordinator.config.myName)
                    .textFieldStyle(.roundedBorder)
            }

            Section("Name Variants") {
                Text("""
                Whisper writes down what it *heard*, not what you actually said — \
                add every misspelling you see show up in the Activity log.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)

                ForEach(Array(coordinator.config.nameVariants.enumerated()), id: \.offset) { index, variant in
                    HStack {
                        Text(variant)
                        Spacer()
                        Button {
                            coordinator.config.nameVariants.remove(at: index)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove this variant")
                    }
                }

                HStack {
                    TextField("Add a variant (e.g. \"cartik\")", text: $newVariantText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addVariant)
                    Button("Add", action: addVariant)
                        .disabled(trimmedNewVariant.isEmpty)
                }
            }

            Section("Matching") {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Fuzzy match threshold")
                        Spacer()
                        Text("\(Int(coordinator.config.fuzzyMatchThreshold))")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $coordinator.config.fuzzyMatchThreshold, in: 40...100, step: 1)
                    Text("Higher = fewer false alarms, but easier to miss a real mention.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Notifications") {
                VStack(alignment: .leading) {
                    HStack {
                        Text("Cooldown between alerts")
                        Spacer()
                        Text("\(Int(coordinator.config.notificationCooldownSeconds))s")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $coordinator.config.notificationCooldownSeconds, in: 5...180, step: 5)
                    Text("Repeated mentions of your name within this window won't trigger a second alert.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("Enable phone alerts via ntfy.sh", isOn: $coordinator.config.ntfyEnabled)
                VStack(alignment: .leading) {
                    TextField("ntfy.sh topic", text: $coordinator.config.ntfyTopic)
                        .textFieldStyle(.roundedBorder)
                    Text("Optional: sends the surrounding transcript snippet to ntfy.sh. Public topics can be read by anyone who knows the name. Use up to 64 letters, digits, _ or -. Leave blank for local-only alerts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Activity Privacy") {
                Toggle("Show transcript text in Activity", isOn: $coordinator.showTranscriptText)
                Text("Off by default each launch. Turning it off removes transcript and match entries. Local notifications still contain a snippet; phone alerts send it externally only when enabled.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Whisper Model") {
                Picker("Model size", selection: $coordinator.config.whisperModelSize) {
                    ForEach(WhisperModelSize.allCases) { size in
                        Text(size.humanDescription).tag(size)
                    }
                }
                .pickerStyle(.radioGroup)

                // Live feedback right here, rather than making you switch back
                // to the main window to see whether the new size actually
                // loaded — reads the same `transcriberState` ContentView does.
                transcriberStatusLine
            }

            Section {
                Button("Reset to Defaults", role: .destructive) {
                    coordinator.resetConfigToDefaults()
                }
            }

            aboutSection
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - About / permissions explanation

    /// Requirement #2 for this stage: a plain-language explanation of why
    /// MeetMe needs its two permissions, kept somewhere that's still visible
    /// *after* you've granted them — unlike the ContentView cards, which
    /// disappear once permission is granted and so aren't a lasting reference.
    private var aboutSection: some View {
        Section("About These Permissions") {
            VStack(alignment: .leading, spacing: 10) {
                Label("Screen Recording", systemImage: "rectangle.inset.filled.badge.record")
                    .font(.callout.weight(.semibold))
                Text("""
                Apple bundles "listen to what your computer is playing" into the same \
                permission as screen recording — there's no separate option for just \
                audio. MeetMe never looks at your screen; it only reads the sound.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)

                Label("Notifications", systemImage: "bell.badge")
                    .font(.callout.weight(.semibold))
                Text("""
                Needed to show the banner that tells you your name came up. Without \
                it, MeetMe still detects mentions and logs them — it just can't get \
                your attention when it happens.
                """)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    /// Mirrors ContentView's status line so Settings gives the same at-a-glance
    /// answer to "did my model change actually work?" without switching windows.
    private var transcriberStatusLine: some View {
        HStack(spacing: 6) {
            switch coordinator.transcriberState {
            case .loading:
                ProgressView().controlSize(.mini)
                Text("Loading…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .ready:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
                Text("Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .failed(let reason):
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - Actions

    private var trimmedNewVariant: String {
        newVariantText.trimmingCharacters(in: .whitespaces)
    }

    private func addVariant() {
        // No `@Bindable` needed here, unlike in `body` — this just mutates a
        // property on `coordinator` directly (it's a reference type), rather
        // than handing a `$`-binding to a SwiftUI control.
        let trimmed = trimmedNewVariant.lowercased()
        guard !trimmed.isEmpty, !coordinator.config.nameVariants.contains(trimmed) else { return }
        coordinator.config.nameVariants.append(trimmed)
        newVariantText = ""
    }
}

#Preview {
    SettingsView()
        .environment(MeetingCoordinator())
}
