//
//  InstanceRegistry.swift
//  osaurus
//
//  Instances are named, isolated Osaurus environments. The Default Instance
//  is `~/.osaurus`; every other Instance keeps its data, parked preferences,
//  and (in OsaurusCore) its own Keychain entries under
//  `~/.osaurus-instances/<id>/`, or `~/.osaurus-spaces/<id>/` on a Mac that
//  made them before they were called Instances. This file is the shared,
//  Foundation-only half: the registry document and the active-root
//  resolution that both the app and the CLI use. The registry keeps the key
//  names it was first written with.
//

import Foundation

public struct OsaurusInstance: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var createdAt: Date

    public init(id: String, name: String, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
    }
}

/// Work the next launch of a bundle applies before any app code runs, so
/// nothing destructive races live services.
public struct OsaurusInstancePendingOperation: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case reset
        case delete
    }

    public var kind: Kind
    public var instanceId: String

    enum CodingKeys: String, CodingKey {
        case kind
        case instanceId = "spaceId"
    }

    public init(kind: Kind, instanceId: String) {
        self.kind = kind
        self.instanceId = instanceId
    }
}

/// A preferences swap that started but has not been recorded as finished.
public struct OsaurusInstanceSwap: Codable, Equatable, Sendable {
    public var from: String
    public var to: String

    public init(from: String, to: String) {
        self.from = from
        self.to = to
    }
}

public struct OsaurusInstanceRegistryDocument: Codable, Equatable, Sendable {
    public var version: Int
    public var instances: [OsaurusInstance]
    /// Bundle id -> active Instance id. Keyed per bundle so a dev or proof
    /// build switching Instances never changes which Instance the installed app
    /// opens.
    public var active: [String: String]
    /// Bundle id -> Instance whose preferences currently sit in that bundle's
    /// live `UserDefaults` domain.
    public var defaultsOwner: [String: String]
    public var pending: [String: [OsaurusInstancePendingOperation]]
    public var swapInProgress: [String: OsaurusInstanceSwap]

    enum CodingKeys: String, CodingKey {
        case version, active, defaultsOwner, pending, swapInProgress
        case instances = "spaces"
    }

    public init(
        version: Int = 1,
        instances: [OsaurusInstance] = [],
        active: [String: String] = [:],
        defaultsOwner: [String: String] = [:],
        pending: [String: [OsaurusInstancePendingOperation]] = [:],
        swapInProgress: [String: OsaurusInstanceSwap] = [:]
    ) {
        self.version = version
        self.instances = instances
        self.active = active
        self.defaultsOwner = defaultsOwner
        self.pending = pending
        self.swapInProgress = swapInProgress
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        instances = try c.decodeIfPresent([OsaurusInstance].self, forKey: .instances) ?? []
        active = try c.decodeIfPresent([String: String].self, forKey: .active) ?? [:]
        defaultsOwner = try c.decodeIfPresent([String: String].self, forKey: .defaultsOwner) ?? [:]
        pending = try c.decodeIfPresent([String: [OsaurusInstancePendingOperation]].self, forKey: .pending) ?? [:]
        swapInProgress = try c.decodeIfPresent([String: OsaurusInstanceSwap].self, forKey: .swapInProgress) ?? [:]
    }

    public func instance(id: String) -> OsaurusInstance? {
        instances.first { $0.id == id }
    }

    /// The bundle's active Instance, falling back to Default when the recorded
    /// id no longer names a known Instance.
    public func activeInstanceId(bundleId: String) -> String {
        guard let id = active[bundleId], id != InstanceRegistry.defaultInstanceId, instance(id: id) != nil else {
            return InstanceRegistry.defaultInstanceId
        }
        return id
    }

    public func defaultsOwnerId(bundleId: String) -> String {
        defaultsOwner[bundleId] ?? InstanceRegistry.defaultInstanceId
    }

    /// Bundles other than `bundleId` whose active Instance is `instanceId`.
    public func otherBundlesUsing(instanceId: String, excluding bundleId: String) -> [String] {
        active.compactMap { key, value in
            key != bundleId && value == instanceId ? key : nil
        }.sorted()
    }
}

public enum InstanceRegistry {
    public static let defaultInstanceId = "default"
    public static let fallbackBundleId = "com.dinoki.osaurus"
    /// Inherited by child processes (plugins, harnesses, the bundled CLI) so
    /// they resolve the same root as the app that spawned them.
    public static let activeInstanceEnvironmentKey = "OSAURUS_INSTANCE_ID"
    /// The name builds before the rename read and set. Still read, and still
    /// set beside the new one so a child built before it lands in the same
    /// Instance.
    public static let legacyActiveInstanceEnvironmentKey = "OSAURUS_SPACE_ID"

    /// Test-only registry directory override.
    public nonisolated(unsafe) static var overrideDirectory: URL?

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cachedActiveInstanceId: String?

    // MARK: - Paths

    /// `~/.osaurus-instances/`, deliberately outside `~/.osaurus` so a Default
    /// factory reset never deletes other Instances.
    public static func directory() -> URL {
        if let overrideDirectory { return overrideDirectory }
        return directory(home: FileManager.default.homeDirectoryForCurrentUser)
    }

    /// A Mac that made Instances while they were called Spaces keeps using
    /// `~/.osaurus-spaces/`; nothing is moved.
    public static func directory(home: URL, fileManager: FileManager = .default) -> URL {
        let legacy = home.appendingPathComponent(".osaurus-spaces", isDirectory: true)
        if fileManager.fileExists(atPath: legacy.path) { return legacy }
        return home.appendingPathComponent(".osaurus-instances", isDirectory: true)
    }

    public static func registryFile() -> URL {
        directory().appendingPathComponent("registry.json")
    }

    /// Per-Instance folder holding `data/` and `preferences/`. Default has one
    /// too, for its parked preferences only; its data stays in `~/.osaurus`.
    public static func instanceDirectory(for instanceId: String) -> URL {
        directory().appendingPathComponent(instanceId, isDirectory: true)
    }

    /// Data root of a non-Default Instance; nil for Default.
    public static func dataRoot(for instanceId: String) -> URL? {
        guard instanceId != defaultInstanceId, isValidInstanceId(instanceId) else { return nil }
        return instanceDirectory(for: instanceId).appendingPathComponent("data", isDirectory: true)
    }

    public static func preferencesFile(instanceId: String, bundleId: String) -> URL {
        instanceDirectory(for: instanceId)
            .appendingPathComponent("preferences", isDirectory: true)
            .appendingPathComponent("\(bundleId).plist")
    }

    /// Ids are lowercase UUIDs, which keeps an id read from the environment
    /// or a hand-edited registry from escaping `directory()`.
    public static func isValidInstanceId(_ id: String) -> Bool {
        guard let uuid = UUID(uuidString: id) else { return false }
        return uuid.uuidString.lowercased() == id
    }

    public static func newInstanceId() -> String {
        UUID().uuidString.lowercased()
    }

    public static var currentBundleId: String {
        Bundle.main.bundleIdentifier ?? fallbackBundleId
    }

    // MARK: - Document IO

    /// The registry, or nil when no Instance was ever created. Throws when the
    /// file exists but cannot be decoded, so callers never overwrite a
    /// registry they could not read.
    public static func load() throws -> OsaurusInstanceRegistryDocument? {
        let url = registryFile()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(OsaurusInstanceRegistryDocument.self, from: data)
    }

    public static func save(_ document: OsaurusInstanceRegistryDocument) throws {
        try FileManager.default.createDirectory(at: directory(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(document).write(to: registryFile(), options: .atomic)
    }

    // MARK: - Active Instance

    /// The Instance this process runs in, resolved once and cached. Test-root
    /// launches always run in Default so they never read or write Instances.
    public static func activeInstanceId() -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cachedActiveInstanceId { return cachedActiveInstanceId }
        let resolved = resolveActiveInstanceId()
        cachedActiveInstanceId = resolved
        return resolved
    }

    /// Data root of the active Instance, or nil when it is Default.
    public static func activeDataRoot() -> URL? {
        dataRoot(for: activeInstanceId())
    }

    public static var isDefaultActive: Bool {
        activeInstanceId() == defaultInstanceId
    }

    /// Fixes the process's Instance after launch preparation and exports it to
    /// child processes.
    public static func pinActiveInstance(_ instanceId: String) {
        let id = (instanceId == defaultInstanceId || isValidInstanceId(instanceId)) ? instanceId : defaultInstanceId
        cacheLock.lock()
        cachedActiveInstanceId = id
        cacheLock.unlock()
        setenv(activeInstanceEnvironmentKey, id, 1)
        setenv(legacyActiveInstanceEnvironmentKey, id, 1)
    }

    public static func _resetCacheForTesting() {
        cacheLock.lock()
        cachedActiveInstanceId = nil
        cacheLock.unlock()
    }

    public static var testRootIsSet: Bool {
        guard let raw = getenv("OSAURUS_TEST_ROOT") else { return false }
        return !String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Test harnesses must never pick up the real registry of the user's app.
    public static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        let name = ProcessInfo.processInfo.processName
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || name == "xctest"
            || name == "swiftpm-testing-helper"
            || Bundle.main.bundlePath.hasSuffix(".xctest")
    }

    /// True when this process may read and change Instances at all.
    public static var isEnabled: Bool {
        overrideDirectory != nil || !(testRootIsSet || isRunningTests)
    }

    private static func resolveActiveInstanceId() -> String {
        guard isEnabled else { return defaultInstanceId }
        return resolveActiveInstanceId(
            inheritedInstanceId: inheritedInstanceId(in: ProcessInfo.processInfo.environment),
            document: (try? load()) ?? nil,
            bundleId: currentBundleId
        )
    }

    public static func inheritedInstanceId(in environment: [String: String]) -> String? {
        environment[activeInstanceEnvironmentKey] ?? environment[legacyActiveInstanceEnvironmentKey]
    }

    /// Resolution rule for an enabled process: an id inherited from the
    /// parent app wins, then the registry's entry for this bundle, then
    /// Default.
    public static func resolveActiveInstanceId(
        inheritedInstanceId: String?,
        document: OsaurusInstanceRegistryDocument?,
        bundleId: String
    ) -> String {
        if let id = inheritedInstanceId, id == defaultInstanceId || isValidInstanceId(id) {
            return id
        }
        return document?.activeInstanceId(bundleId: bundleId) ?? defaultInstanceId
    }
}
