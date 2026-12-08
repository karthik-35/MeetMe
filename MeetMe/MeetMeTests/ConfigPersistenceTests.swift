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
//  Each test uses a unique UserDefaults suite; parallel tests never modify
//  application settings or race over the same persistent key.
//

import Testing
@testable import MeetMe
import Foundation

@Suite("Config persistence")
struct ConfigPersistenceTests {

    private var key: String { MeetingCoordinator.configDefaultsKey }

    @Test("Nothing saved yet falls back to Config.default")
    func fallsBackToDefaultWhenNothingSaved() {
        let suite = "MeetMeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.removeObject(forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig(defaults: defaults)
        #expect(loaded.myName == Config.default.myName)
        #expect(loaded.nameVariants == Config.default.nameVariants)
        #expect(loaded.fuzzyMatchThreshold == Config.default.fuzzyMatchThreshold)
    }

    @Test("A saved config round-trips through encode and decode")
    func roundTripsASavedConfig() {
        let suite = "MeetMeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var edited = Config.default
        edited.myName = "Test Name"
        edited.nameVariants = ["testvariant"]
        edited.fuzzyMatchThreshold = 55
        edited.notificationCooldownSeconds = 42
        edited.whisperModelSize = .small
        edited.ntfyTopic = "test-topic"
        edited.ntfyEnabled = true

        defaults.set(try! JSONEncoder().encode(edited), forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig(defaults: defaults)
        #expect(loaded.myName == "Test Name")
        #expect(loaded.nameVariants == ["testvariant"])
        #expect(loaded.fuzzyMatchThreshold == 55)
        #expect(loaded.notificationCooldownSeconds == 42)
        #expect(loaded.whisperModelSize == .small)
        #expect(loaded.ntfyTopic == "test-topic")
        #expect(loaded.ntfyEnabled)
    }

    @Test("Corrupted saved data falls back to defaults instead of crashing")
    func corruptedDataFallsBackToDefaults() {
        let suite = "MeetMeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("this is not JSON".data(using: .utf8), forKey: key)

        let loaded = MeetingCoordinator.loadPersistedConfig(defaults: defaults)
        #expect(loaded.myName == Config.default.myName)
    }
    @Test("Old settings preserve recognition settings but discard unconsented phone delivery")
    func migrateLegacyPhoneSettings() throws {
        var config = Config.default
        config.myName = "Alex"
        config.nameVariants = ["alec"]
        config.ntfyTopic = "legacy-topic"
        config.fuzzyMatchThreshold = 90
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        json.removeValue(forKey: "ntfyEnabled")
        let migrated = try JSONDecoder().decode(Config.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(migrated.myName == "Alex")
        #expect(migrated.nameVariants == ["alec"])
        #expect(migrated.fuzzyMatchThreshold == 90)
        #expect(!migrated.ntfyEnabled)
        #expect(migrated.ntfyTopic.isEmpty)
    }

}
