//
//  ServerConfigurationStoreTests.swift
//  osaurusTests
//

import Foundation
import Testing

@testable import OsaurusCore

struct ServerConfigurationStoreTests {

    @Test func codableRoundTrip_usesDefaultsForMissing() async throws {
        let partial: [String: Any] = [
            "port": 1234,
            "exposeToNetwork": true,
        ]
        let data = try JSONSerialization.data(withJSONObject: partial)
        let decoded = try JSONDecoder().decode(ServerConfiguration.self, from: data)

        #expect(decoded.port == 1234)
        #expect(decoded.exposeToNetwork == true)
        let defaults = ServerConfiguration.default
        #expect(decoded.numberOfThreads == defaults.numberOfThreads)
        #expect(decoded.backlog == defaults.backlog)
        #expect(decoded.genTopP == defaults.genTopP)
        #expect(decoded.globalProxyURL == nil)
        #expect(decoded.modelIdleResidencyPolicy == defaults.modelIdleResidencyPolicy)
        #expect(decoded.modelLoadRAMSoftThreshold == defaults.modelLoadRAMSoftThreshold)
        #expect(decoded.modelLoadRAMHardThreshold == defaults.modelLoadRAMHardThreshold)
        #expect(decoded.networkInterface == nil)
        #expect(decoded.bindToNetworkInterface == false)
    }

    @Test func networkAdapterFieldsRoundTripAndBlankMeansAutomatic() throws {
        var config = ServerConfiguration.default
        config.exposeToNetwork = true
        config.networkInterface = "utun4"
        config.bindToNetworkInterface = true
        let decoded = try JSONDecoder().decode(ServerConfiguration.self, from: JSONEncoder().encode(config))
        #expect(decoded == config)
        #expect(decoded.restrictsToNetworkInterface)

        let blank = try JSONSerialization.data(withJSONObject: ["networkInterface": "  ", "bindToNetworkInterface": true])
        let automatic = try JSONDecoder().decode(ServerConfiguration.self, from: blank)
        #expect(automatic.networkInterface == nil)
        #expect(!automatic.restrictsToNetworkInterface)
    }

    @Test func runtimeSettingsProjectionKeepsNetworkAdapter() {
        var base = ServerConfiguration.default
        base.networkInterface = "en1"
        base.bindToNetworkInterface = true
        var settings = ServerRuntimeSettingsStore.resetDefaults(serverConfiguration: base)
        settings.network.host = "0.0.0.0"
        settings.network.port = 4242
        let projected = ServerRuntimeSettingsStore.projectIntoLegacy(settings, base: base)
        #expect(projected.port == 4242)
        #expect(projected.exposeToNetwork)
        #expect(projected.networkInterface == "en1")
        #expect(projected.bindToNetworkInterface)
    }

    @Test @MainActor func storeRoundTrip_readsWhatWasWritten() async throws {
        // Isolate store to a temp directory
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = base.appendingPathComponent(
            "osaurus-config-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ServerConfigurationStore.overrideDirectory = dir
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }

        var config = ServerConfiguration.default
        config.port = 5555
        config.exposeToNetwork = true
        config.genTopP = 0.7
        config.globalProxyURL = "http://proxy.example.com:8080"
        config.modelLoadRAMSoftThreshold = 0.62
        config.modelLoadRAMHardThreshold = 0.82

        ServerConfigurationStore.save(config)
        let loaded = ServerConfigurationStore.load()

        #expect(loaded != nil)
        #expect(loaded == config)
    }

    @Test @MainActor func updateAppearanceMode_preservesOtherServerSettings() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = base.appendingPathComponent(
            "osaurus-config-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ServerConfigurationStore.overrideDirectory = dir
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }

        var config = ServerConfiguration.default
        config.port = 5555
        config.exposeToNetwork = true
        config.appearanceMode = .dark
        ServerConfigurationStore.save(config)

        ServerConfigurationStore.updateAppearanceMode(.system)
        let loaded = try #require(ServerConfigurationStore.load())

        #expect(loaded.appearanceMode == .system)
        #expect(loaded.port == 5555)
        #expect(loaded.exposeToNetwork == true)
    }

    /// Decoding pre-migration JSON files that contained now-removed cache*
    /// and gen* fields should succeed silently — unknown keys are ignored
    /// by the decoder. This test simulates that migration by feeding JSON
    /// with fields the schema no longer knows about.
    @Test func decode_ignoresRemovedCacheFields() async throws {
        let json = """
            {
                "port": 1234,
                "cacheEnabled": false,
                "cacheDiskEnabled": false,
                "cacheDiskMaxGB": 8.0,
                "cacheMaxBlocks": 500,
                "genKVBits": 8,
                "genKVGroupSize": 64,
                "genQuantizedKVStart": 512,
                "genPrefillStepSize": 1024,
                "genTurboQuant": true,
                "genMaxKVSize": 8192
            }
            """
        let decoded = try JSONDecoder().decode(
            ServerConfiguration.self,
            from: Data(json.utf8)
        )
        #expect(decoded.port == 1234)
    }

    @Test func modelIdleResidencyPolicy_decodesStableJSON() async throws {
        let json = """
            {
                "port": 1337,
                "modelIdleResidencyPolicy": {
                    "mode": "after_seconds",
                    "seconds": 900
                }
            }
            """
        let decoded = try JSONDecoder().decode(ServerConfiguration.self, from: Data(json.utf8))

        #expect(decoded.modelIdleResidencyPolicy == .afterSeconds(900))
    }

    @Test func modelIdleResidencyPolicy_defaultsToAutomatic() async throws {
        #expect(ServerConfiguration.default.modelIdleResidencyPolicy == .automatic)
        #expect(ModelIdleResidencyPolicy.standard == .automatic)
        #expect(ModelIdleResidencyPolicy.presets.first == .automatic)
        #expect(ModelIdleResidencyPolicy.presets.contains(.afterSeconds(30)))
        #expect(ModelIdleResidencyPolicy.presets.contains(.immediately))
        #expect(ModelIdleResidencyPolicy.presets.contains(.never))
        #expect(ModelIdleResidencyPolicy.automatic.seconds == nil)
        #expect(ServerConfiguration.default.modelAutomaticIdleLimitSeconds == 3_600)
        #expect(ServerConfiguration.default.loadModelWhileTyping)
    }

    @Test func automaticPolicyRoundTrips() throws {
        let saved = try JSONEncoder().encode(ModelIdleResidencyPolicy.automatic)
        let object = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(object["mode"] as? String == "automatic")
        #expect(try JSONDecoder().decode(ModelIdleResidencyPolicy.self, from: saved) == .automatic)
    }

    @Test func idleLimitAndTypingToggleRoundTrip() throws {
        func decode(_ body: String) throws -> ServerConfiguration {
            try JSONDecoder().decode(ServerConfiguration.self, from: Data("{\(body)}".utf8))
        }
        #expect(try decode(#""port": 1337"#).modelAutomaticIdleLimitSeconds == 3_600)
        #expect(try decode(#""port": 1337"#).loadModelWhileTyping)
        #expect(try decode(#""modelAutomaticIdleLimitSeconds": null"#).modelAutomaticIdleLimitSeconds == nil)
        #expect(try decode(#""modelAutomaticIdleLimitSeconds": "soon""#).modelAutomaticIdleLimitSeconds == 3_600)
        #expect(try decode(#""modelAutomaticIdleLimitSeconds": 5"#).modelAutomaticIdleLimitSeconds == 60)
        #expect(try decode(#""modelAutomaticIdleLimitSeconds": 999999"#).modelAutomaticIdleLimitSeconds == 86_400)
        #expect(try decode(#""loadModelWhileTyping": false"#).loadModelWhileTyping == false)

        for limit in ServerConfiguration.automaticIdleLimitPresets {
            var config = ServerConfiguration.default
            config.modelAutomaticIdleLimitSeconds = limit
            config.loadModelWhileTyping = false
            let restored = try JSONDecoder().decode(ServerConfiguration.self, from: JSONEncoder().encode(config))
            #expect(restored.modelAutomaticIdleLimitSeconds == limit)
            #expect(restored.loadModelWhileTyping == false)
        }
    }

    @Test @MainActor func thirtySecondDefaultMigratesToAutomaticWithOneTimeNotice() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idle-migration-v3-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }
        func write(_ policy: ModelIdleResidencyPolicy, version: Int?) throws {
            var config = ServerConfiguration.default
            config.modelIdleResidencyPolicy = policy
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
            json["_modelIdleResidencyPolicyVersion"] = version
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("server.json"))
            ServerConfigurationStore.overrideDirectory = dir
        }

        try write(.afterSeconds(30), version: 2)
        #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == .automatic)
        #expect(ServerConfigurationStore.residencyDefaultChangedNotice() == .afterSeconds(30))
        // The migration saved, so the next read is stamped and leaves it alone.
        ServerConfigurationStore.overrideDirectory = dir
        #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == .automatic)
        ServerConfigurationStore.dismissResidencyDefaultChangedNotice()
        #expect(ServerConfigurationStore.residencyDefaultChangedNotice() == nil)

        // Already on version 3: an explicit 30 s survives with no notice.
        try write(.afterSeconds(30), version: 3)
        #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == .afterSeconds(30))
        #expect(ServerConfigurationStore.residencyDefaultChangedNotice() == nil)

        // Other explicit choices in an old file survive with no notice.
        for policy in [ModelIdleResidencyPolicy.afterSeconds(300), .never] {
            try write(policy, version: 2)
            #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == policy)
            #expect(ServerConfigurationStore.residencyDefaultChangedNotice() == nil)
        }

        // A legacy unversioned Immediately migrates to Automatic and says so.
        try write(.immediately, version: nil)
        #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == .automatic)
        #expect(ServerConfigurationStore.residencyDefaultChangedNotice() == .immediately)
        ServerConfigurationStore.dismissResidencyDefaultChangedNotice()

        // Saving stamps the current version.
        let disk = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("server.json")))
                as? [String: Any])
        #expect(disk["_modelIdleResidencyPolicyVersion"] as? Int == ServerConfigurationStore.idleResidencyPolicyVersion)
    }

    @Test @MainActor func oldFifteenMinuteDefaultMigratesOnceButExplicitPoliciesSurvive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("idle-migration-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }
        for policy in [ModelIdleResidencyPolicy.afterSeconds(900), .never, .immediately, .afterSeconds(77)] {
            var config = ServerConfiguration.default
            config.modelIdleResidencyPolicy = policy
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
            json["_modelIdleResidencyPolicyVersion"] = 1
            try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("server.json"))
            ServerConfigurationStore.overrideDirectory = dir
            #expect(
                ServerConfigurationStore.load()?.modelIdleResidencyPolicy
                    == (policy == .afterSeconds(900) ? .automatic : policy)
            )
        }
        var explicit = ServerConfiguration.default
        explicit.modelIdleResidencyPolicy = .afterSeconds(900)
        ServerConfigurationStore.save(explicit)
        ServerConfigurationStore.overrideDirectory = dir
        #expect(ServerConfigurationStore.load()?.modelIdleResidencyPolicy == .afterSeconds(900))
    }

    @Test @MainActor func modelIdleResidencyPolicy_migratesLegacyImmediateOnce() async throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = base.appendingPathComponent(
            "osaurus-config-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ServerConfigurationStore.overrideDirectory = dir
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }

        let legacyJSON = """
            {
                "port": 1337,
                "modelIdleResidencyPolicy": {
                    "mode": "immediately"
                }
            }
            """
        try Data(legacyJSON.utf8).write(to: dir.appendingPathComponent("server.json"))

        let migrated = try #require(ServerConfigurationStore.load())
        #expect(migrated.modelIdleResidencyPolicy == .automatic)

        var explicitImmediate = migrated
        explicitImmediate.modelIdleResidencyPolicy = .immediately
        ServerConfigurationStore.save(explicitImmediate)

        // A second read must hit disk, not the store's cached save value.
        ServerConfigurationStore.overrideDirectory = dir
        let reloaded = try #require(ServerConfigurationStore.load())
        #expect(reloaded.modelIdleResidencyPolicy == .immediately)
    }

    @Test @MainActor func modelIdleResidencyPolicy_preservesFirstExplicitImmediateAcrossReload() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-explicit-idle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ServerConfigurationStore.overrideDirectory = dir
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }

        #expect(ServerConfigurationStore.load() == nil)
        var explicit = ServerConfiguration.default
        explicit.modelIdleResidencyPolicy = .immediately
        ServerConfigurationStore.save(explicit)

        ServerConfigurationStore.overrideDirectory = dir
        #expect(try #require(ServerConfigurationStore.load()).modelIdleResidencyPolicy == .immediately)
        let disk = try JSONDecoder().decode(
            ServerConfiguration.self,
            from: Data(contentsOf: dir.appendingPathComponent("server.json"))
        )
        #expect(disk.modelIdleResidencyPolicy == .immediately)
    }

    @Test @MainActor func modelIdleResidencyPolicy_preservesExplicitImmediateAfterWarmInstall() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-warm-idle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        ServerConfigurationStore.overrideDirectory = dir
        defer {
            ServerConfigurationStore.overrideDirectory = nil
            try? FileManager.default.removeItem(at: dir)
        }

        // Matches the live before-control: an existing warm configuration,
        // but no legacy-immediate migration has ever been needed.
        try JSONEncoder().encode(ServerConfiguration.default)
            .write(to: dir.appendingPathComponent("server.json"), options: .atomic)
        var explicit = try #require(ServerConfigurationStore.load())
        explicit.modelIdleResidencyPolicy = .immediately
        ServerConfigurationStore.save(explicit)

        ServerConfigurationStore.overrideDirectory = dir
        #expect(try #require(ServerConfigurationStore.load()).modelIdleResidencyPolicy == .immediately)
    }

    @Test func modelIdleResidencyPolicy_defaultsWhenMalformed() async throws {
        let json = """
            {
                "port": 1337,
                "modelIdleResidencyPolicy": {
                    "mode": "after_seconds",
                    "seconds": "soon"
                }
            }
            """
        let decoded = try JSONDecoder().decode(ServerConfiguration.self, from: Data(json.utf8))

        #expect(decoded.modelIdleResidencyPolicy == ServerConfiguration.default.modelIdleResidencyPolicy)
    }

    @Test func modelIdleResidencyPolicy_clampsPersistedSeconds() async throws {
        let lowJSON = """
            {
                "modelIdleResidencyPolicy": {
                    "mode": "after_seconds",
                    "seconds": 1
                }
            }
            """
        let highJSON = """
            {
                "modelIdleResidencyPolicy": {
                    "mode": "after_seconds",
                    "seconds": 999999
                }
            }
            """

        let low = try JSONDecoder().decode(ServerConfiguration.self, from: Data(lowJSON.utf8))
        let high = try JSONDecoder().decode(ServerConfiguration.self, from: Data(highJSON.utf8))

        #expect(low.modelIdleResidencyPolicy == .afterSeconds(30))
        #expect(high.modelIdleResidencyPolicy == .afterSeconds(86_400))
    }

    @Test func modelLoadRAMThresholds_decodeClampAndSort() async throws {
        let json = """
            {
                "modelLoadRAMSoftThreshold": 1.25,
                "modelLoadRAMHardThreshold": 0.40
            }
            """
        let decoded = try JSONDecoder().decode(ServerConfiguration.self, from: Data(json.utf8))

        #expect(decoded.modelLoadRAMSoftThreshold == 0.40)
        #expect(decoded.modelLoadRAMHardThreshold == 1.0)
    }

    @Test func modelLoadRAMThresholds_repairsPersistedLegacySoftDefault() async throws {
        // Saves persist the resolved soft threshold, so upgraded installs
        // carry the old 0.70 default on disk; decode repairs it to the
        // current default while leaving deliberate custom values alone.
        let legacyJSON = """
            {
                "modelLoadRAMSoftThreshold": 0.70,
                "modelLoadRAMHardThreshold": 0.90
            }
            """
        let legacy = try JSONDecoder().decode(ServerConfiguration.self, from: Data(legacyJSON.utf8))
        #expect(
            legacy.modelLoadRAMSoftThreshold
                == ServerConfiguration.defaultModelLoadRAMSoftThreshold
        )

        let customJSON = """
            {
                "modelLoadRAMSoftThreshold": 0.65,
                "modelLoadRAMHardThreshold": 0.90
            }
            """
        let custom = try JSONDecoder().decode(ServerConfiguration.self, from: Data(customJSON.utf8))
        #expect(custom.modelLoadRAMSoftThreshold == 0.65)
    }

    @Test func modelIdleResidencyPolicy_encodesStableJSON() async throws {
        let data = try JSONEncoder().encode(ModelIdleResidencyPolicy.afterSeconds(12))
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )

        #expect(object["mode"] as? String == "after_seconds")
        #expect(object["seconds"] as? Int == 30)
    }
}
