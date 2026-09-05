//
//  ConfigPersistenceTests.swift
//  MeetMeTests
//
//  Stage 5's whole "changes take effect without rebuilding" promise rests on
//  Config actually round-tripping through UserDefaults correctly. That's a
//  pure save/load operation — no audio, no whisper, no notification
//  permission — so it's tested directly here instead of by constructing a
//  full MeetingCoordinator (which would also kick off a model load and a
//  real system permission prompt, neither of which this is about).
//
//  Every test saves whatever was already there and restores it afterward
//  (`defer`), so running the suite never overwrites your real saved settings.
//

import Testing
@testable import MeetMe
import Foundation

@Suite("Config persistence")
struct ConfigPersistenceTests {

    private var key: String { MeetingCoordinator.configDefaultsKey }

    @Test("Nothing saved yet falls back to Config.default")
    func fallsBackToDefaultWhenNothingSaved() {
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        UserDefaults.standard.removeObject(forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig()
        #expect(loaded.myName == Config.default.myName)
        #expect(loaded.nameVariants == Config.default.nameVariants)
        #expect(loaded.fuzzyMatchThreshold == Config.default.fuzzyMatchThreshold)
    }

    @Test("A saved config round-trips through encode and decode")
    func roundTripsASavedConfig() {
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        var edited = Config.default
        edited.myName = "Test Name"
        edited.nameVariants = ["testvariant"]
        edited.fuzzyMatchThreshold = 55
        edited.notificationCooldownSeconds = 42
        edited.whisperModelSize = .small

        UserDefaults.standard.set(try! JSONEncoder().encode(edited), forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig()
        #expect(loaded.myName == "Test Name")
        #expect(loaded.nameVariants == ["testvariant"])
        #expect(loaded.fuzzyMatchThreshold == 55)
        #expect(loaded.notificationCooldownSeconds == 42)
        #expect(loaded.whisperModelSize == .small)
    }

    @Test("Corrupted saved data falls back to defaults instead of crashing")
    func corruptedDataFallsBackToDefaults() {
        let previous = UserDefaults.standard.data(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }

        UserDefaults.standard.set("this is not JSON".data(using: .utf8), forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig()
        #expect(loaded.myName == Config.default.myName)
    }
}
