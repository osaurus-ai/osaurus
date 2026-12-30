//
//  SyncConfiguration.swift
//  osaurus
//
//  User settings for Osaurus Sync, persisted to `config/sync.json`.
//

import Foundation

public struct SyncConfiguration: Codable, Equatable, Sendable {
    /// Which servers devices use to find each other beyond the local network.
    public enum NetworkMode: String, Codable, CaseIterable, Sendable {
        /// mDNS only: devices sync while they share a network.
        case localNetworkOnly
        /// Also relay and discovery servers, from `SyncNetworkDirectory`, so
        /// devices on other networks find each other. Shown as Anywhere (Beta).
        case anywhere = "developmentServers"
    }

    /// Bring the sync network up. Off keeps every conversation on this Mac.
    public var networkEnabled: Bool
    /// Anywhere unless the user picks Same Network: it needs no macOS permission, and it reaches
    /// a device on cellular. Same Network relies on Local Network access, which macOS can deny.
    public var networkMode: NetworkMode
    /// The user picked `networkMode` (Find Devices, or a Use Anywhere button), rather than
    /// keeping the default. A settings file without it predates the Anywhere default
    /// (`SyncConfigurationStore.migrated`).
    public var networkModeChosen: Bool
    /// Let the user's other devices chat with this Mac's agents, which run here.
    public var hostAgentsForOtherDevices: Bool
    /// The sync identity is the one the Osaurus wallet derives
    /// (`SyncWalletLink`), so the wallet's recovery phrase restores sync.
    public var walletLinked: Bool
    /// The user key the link adopted, to tell a later identity change apart.
    public var walletUserKey: String?
    /// Developer Tools → Sync → Account Version 2: whether this Mac offers the
    /// upgrade to device grants. Nil is the default, off (`SyncVersion2.isOffered`).
    public var offersAccountVersion2: Bool?

    public init(
        networkEnabled: Bool = true,
        networkMode: NetworkMode = .anywhere,
        networkModeChosen: Bool = false,
        hostAgentsForOtherDevices: Bool = true,
        walletLinked: Bool = false,
        walletUserKey: String? = nil,
        offersAccountVersion2: Bool? = nil
    ) {
        self.networkEnabled = networkEnabled
        self.networkMode = networkMode
        self.networkModeChosen = networkModeChosen
        self.hostAgentsForOtherDevices = hostAgentsForOtherDevices
        self.walletLinked = walletLinked
        self.walletUserKey = walletUserKey
        self.offersAccountVersion2 = offersAccountVersion2
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        networkEnabled = try container.decodeIfPresent(Bool.self, forKey: .networkEnabled) ?? true
        networkMode =
            (try? container.decodeIfPresent(NetworkMode.self, forKey: .networkMode)) ?? .anywhere
        networkModeChosen = try container.decodeIfPresent(Bool.self, forKey: .networkModeChosen) ?? false
        hostAgentsForOtherDevices =
            try container.decodeIfPresent(Bool.self, forKey: .hostAgentsForOtherDevices) ?? true
        walletLinked = try container.decodeIfPresent(Bool.self, forKey: .walletLinked) ?? false
        walletUserKey = try container.decodeIfPresent(String.self, forKey: .walletUserKey)
        offersAccountVersion2 = try container.decodeIfPresent(Bool.self, forKey: .offersAccountVersion2)
    }

    private enum CodingKeys: String, CodingKey {
        case networkEnabled, networkMode, networkModeChosen, hostAgentsForOtherDevices, walletLinked, walletUserKey
        case offersAccountVersion2
    }
}

/// Whether a settings file says if its `networkMode` was picked: absent in files from before the
/// Anywhere default.
private struct NetworkModeChoiceMarker: Decodable {
    var networkModeChosen: Bool?
}

public enum SyncConfigurationStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: SyncConfiguration?

    public static func load() -> SyncConfiguration {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let url = OsaurusPaths.syncConfigFile()
        let data = try? Data(contentsOf: url)
        let decoded = data.flatMap { try? JSONDecoder().decode(SyncConfiguration.self, from: $0) }
        var loaded = decoded ?? SyncConfiguration()
        if let data, let decoded, let marker = try? JSONDecoder().decode(NetworkModeChoiceMarker.self, from: data),
            marker.networkModeChosen == nil
        {
            loaded = migrated(
                decoded, promptAnswered: UserDefaults.standard.bool(forKey: anywherePromptAnsweredKey))
            write(loaded)
        }
        cached = loaded
        return loaded
    }

    /// Set once the retired "Reach this Mac from anywhere?" prompt was shown. A Mac still on Same
    /// Network after it answered Not Now.
    static let anywherePromptAnsweredKey = "syncAnywherePromptAsked"

    /// A settings file from before the Anywhere default, brought forward once. Same Network was
    /// the default then, so it moves to Anywhere unless the user turned down the prompt to switch.
    /// Anywhere was always picked.
    static func migrated(_ configuration: SyncConfiguration, promptAnswered: Bool) -> SyncConfiguration {
        var next = configuration
        switch configuration.networkMode {
        case .anywhere:
            next.networkModeChosen = true
        case .localNetworkOnly where promptAnswered:
            next.networkModeChosen = true
        case .localNetworkOnly:
            next.networkMode = .anywhere
            next.networkModeChosen = false
        }
        return next
    }

    public static func save(_ configuration: SyncConfiguration) {
        write(configuration)
        lock.lock()
        cached = configuration
        lock.unlock()
    }

    private static func write(_ configuration: SyncConfiguration) {
        let url = OsaurusPaths.syncConfigFile()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(configuration).write(to: url, options: .atomic)
        } catch {
            print("[SyncConfigurationStore] Failed to save sync settings: \(error)")
        }
    }

    static func resetCacheForTests() {
        lock.lock()
        cached = nil
        lock.unlock()
    }
}
