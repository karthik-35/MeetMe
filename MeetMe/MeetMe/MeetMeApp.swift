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
        .commands {
            // Nothing yet; Stage 5 will add a Settings scene here.
        }
    }
}
