//
//  ServerConfigurationStore.swift
//  osaurus
//
//  Persistence for ServerConfiguration
//

import Foundation

@MainActor
enum ServerConfigurationStore {
    /// When set, configuration reads/writes use this directory instead of the default path.
    /// Tests write config files directly after pointing this at a fixture
    /// directory, so changing it drops the in-memory cache.
    static var overrideDirectory: URL? {
        didSet { cachedLoadResult = nil }
    }

    /// Memoized result of the last disk load. `load()` is called from hot
    /// main-actor paths (theme resolution, `ModelRuntime` feasibility checks,
    /// view bodies), and the uncached version re-read and re-decoded the JSON
    /// file every call — under disk pressure that is a user-visible hang.
    /// Double-optional: `.some(nil)` caches "no file on disk".
    private static var cachedLoadResult: ServerConfiguration??

    /// Save provenance belongs in the same atomic JSON write as the policy.
    /// Otherwise a first explicit `immediately` choice looks like the legacy
    /// default on the next launch when no migration sidecar exists yet.
    private struct SavedConfiguration: Encodable {
        let configuration: ServerConfiguration

        func encode(to encoder: Encoder) throws {
            try configuration.encode(to: encoder)
            var metadata = encoder.container(keyedBy: SaveMetadata.CodingKeys.self)
            try metadata.encode(ServerConfigurationStore.idleResidencyPolicyVersion, forKey: .idleResidencyPolicyVersion)
        }
    }

    nonisolated static let idleResidencyPolicyVersion = 3

    private struct SaveMetadata: Decodable {
        let idleResidencyPolicyVersion: Int?

        enum CodingKeys: String, CodingKey {
            case idleResidencyPolicyVersion = "_modelIdleResidencyPolicyVersion"
        }
    }

    static func load() -> ServerConfiguration? {
        if let cached = cachedLoadResult { return cached }
        let loaded = loadFromDisk()
        cachedLoadResult = .some(loaded)
        return loaded
    }

    private static func loadFromDisk() -> ServerConfiguration? {
        let url = configurationFileURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            var configuration = try decoder.decode(ServerConfiguration.self, from: data)
            let metadata = try decoder.decode(SaveMetadata.self, from: data)
            let version = metadata.idleResidencyPolicyVersion ?? 0
            let previousPolicy = configuration.modelIdleResidencyPolicy
            var migrated = false
            // Version 1 saved the former 15-minute default without recording
            // whether that duration was user-selected. Migrate that value once;
            // explicit Never, Immediate and other custom durations stay intact.
            if version < 2, configuration.modelIdleResidencyPolicy == .afterSeconds(900) {
                configuration.modelIdleResidencyPolicy = .standard
                migrated = true
            }
            if version < 1, migrateLegacyImmediateIdleResidencyIfNeeded(&configuration) {
                migrated = true
            }
            // Version 2 saved the former 30-second default the same way.
            if version < 3, configuration.modelIdleResidencyPolicy == .afterSeconds(30) {
                configuration.modelIdleResidencyPolicy = .standard
                migrated = true
            }
            if migrated {
                if previousPolicy != configuration.modelIdleResidencyPolicy {
                    writeResidencyDefaultChangedNotice(previous: previousPolicy)
                }
                save(configuration)
            }
            return configuration
        } catch {
            print("[Osaurus] Failed to load ServerConfiguration: \(error)")
            return nil
        }
    }

    static func save(_ configuration: ServerConfiguration) {
        cachedLoadResult = .some(configuration)
        let url = configurationFileURL()
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(SavedConfiguration(configuration: configuration))
            // Persist off the main thread. Tests (override directory / root)
            // read the file back immediately, so they write synchronously.
            ConfigDiskWriter.write(
                data,
                to: url,
                synchronous: overrideDirectory != nil || OsaurusPaths.overrideRoot != nil,
                onError: { print("[Osaurus] Failed to save ServerConfiguration: \($0)") }
            )
        } catch {
            print("[Osaurus] Failed to save ServerConfiguration: \(error)")
        }
    }

    static func updateAppearanceMode(_ mode: AppearanceMode) {
        var configuration = load() ?? ServerConfiguration.default
        configuration.appearanceMode = mode
        save(configuration)
    }

    static func updateActiveThemeId(_ id: UUID?) {
        var configuration = load() ?? ServerConfiguration.default
        configuration.activeThemeId = id
        save(configuration)
    }

    static func updateFontSizeMultiplier(_ multiplier: Double) {
        var configuration = load() ?? ServerConfiguration.default
        configuration.fontSizeMultiplier = ServerConfiguration.clampedFontSizeMultiplier(multiplier)
        save(configuration)
    }

    private static func configurationFileURL() -> URL {
        if let dir = overrideDirectory {
            return dir.appendingPathComponent("server.json")
        }
        return OsaurusPaths.resolvePath(new: OsaurusPaths.serverConfigFile(), legacy: "ServerConfiguration.json")
    }

    private static func migrateLegacyImmediateIdleResidencyIfNeeded(
        _ configuration: inout ServerConfiguration
    ) -> Bool {
        let markerURL = idleResidencyWarmDefaultMigrationMarkerURL()
        guard configuration.modelIdleResidencyPolicy == .immediately,
            !FileManager.default.fileExists(atPath: markerURL.path)
        else {
            return false
        }

        configuration.modelIdleResidencyPolicy = .standard
        OsaurusPaths.ensureExistsSilent(markerURL.deletingLastPathComponent())
        try? Data().write(to: markerURL, options: [.atomic])
        return true
    }

    private static func idleResidencyWarmDefaultMigrationMarkerURL() -> URL {
        configurationFileURL()
            .deletingLastPathComponent()
            .appendingPathComponent(".model-idle-residency-warm-default-migrated")
    }

    // MARK: - Residency default notice

    /// The policy a one-time migration replaced, while the Settings notice
    /// that offers it back has not been dismissed.
    static func residencyDefaultChangedNotice() -> ModelIdleResidencyPolicy? {
        guard let data = try? Data(contentsOf: residencyDefaultChangedNoticeURL()) else { return nil }
        return try? JSONDecoder().decode(ModelIdleResidencyPolicy.self, from: data)
    }

    static func dismissResidencyDefaultChangedNotice() {
        try? FileManager.default.removeItem(at: residencyDefaultChangedNoticeURL())
    }

    private static func writeResidencyDefaultChangedNotice(previous: ModelIdleResidencyPolicy) {
        let url = residencyDefaultChangedNoticeURL()
        guard let data = try? JSONEncoder().encode(previous) else { return }
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? data.write(to: url, options: [.atomic])
    }

    private static func residencyDefaultChangedNoticeURL() -> URL {
        configurationFileURL()
            .deletingLastPathComponent()
            .appendingPathComponent(".model-residency-default-changed-notice")
    }
}
