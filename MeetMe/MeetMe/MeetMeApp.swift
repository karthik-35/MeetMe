//
//  MeetMeApp.swift
//  MeetMe
//

import SwiftUI

@main
struct MeetMeApp: App {

    /// One coordinator for the whole app, created here and shared with every view.
    /// `@State` on an `@Observable` class means SwiftUI creates it exactly once and
    /// keeps it alive for the app's lifetime — not re-created on every redraw.
    @State private var coordinator = MeetingCoordinator()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(coordinator)
        }
        .defaultSize(width: 620, height: 560)

        // A `Settings` scene is SwiftUI's built-in way to add a standard macOS
        // preferences window: it automatically wires up the app menu's
        // "Settings…" item and the ⌘, keyboard shortcut — nothing else needed
        // for those to work. The same `coordinator` instance is handed to it,
        // so edits made here and in the main window stay in sync automatically
        // (there's only ever one MeetingCoordinator).
        Settings {
            SettingsView()
                .environment(coordinator)
        }
    }
}
