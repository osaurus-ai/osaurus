//
//  InstanceLauncher.swift
//  osaurus
//
//  Applies Instance changes at process start, before any app singleton reads
//  `UserDefaults`, `OsaurusPaths.root()`, or the Keychain. Menu actions only
//  record intent in the registry and relaunch; everything destructive runs
//  here, where no live service can race it.
//

import Foundation
import OsaurusRepository

public enum InstanceLauncher {
    /// Preference keys a new or reset Instance inherits from the domain it
    /// replaces: update settings (Sparkle) and the app language. Everything
    /// else, including onboarding and consent, starts fresh.
    static func isCarriedOverKey(_ key: String) -> Bool {
        key.hasPrefix("SU") || key == "AppleLanguages"
    }

    /// Called from `OsaurusMain.main()` after
    /// `DevelopmentDesignInspector.prepareProcess()`.
    public static func prepareProcess() {
        guard InstanceRegistry.isEnabled, let bundleId = Bundle.main.bundleIdentifier else { return }
        let document: OsaurusInstanceRegistryDocument?
        do {
            document = try InstanceRegistry.load()
        } catch {
            // Never overwrite a registry we could not read; run in Default.
            print("[Instances] Could not read \(InstanceRegistry.registryFile().path): \(error)")
            InstanceRegistry.pinActiveInstance(InstanceRegistry.defaultInstanceId)
            return
        }
        guard var document else { return }
        let active = prepare(&document, bundleId: bundleId, defaults: .standard)
        InstanceRegistry.pinActiveInstance(active)
    }

    /// Applies pending work and the preferences swap for `bundleId`, saving
    /// the registry after each step. Returns the Instance the process runs in.
    @discardableResult
    static func prepare(
        _ document: inout OsaurusInstanceRegistryDocument,
        bundleId: String,
        defaults: UserDefaults,
        fileManager fm: FileManager = .default
    ) -> String {
        var liveDomainIsStale = false

        let operations = document.pending[bundleId] ?? []
        if !operations.isEmpty {
            for operation in operations {
                apply(operation, to: &document, bundleId: bundleId, fileManager: fm)
                if document.defaultsOwnerId(bundleId: bundleId) == operation.instanceId {
                    liveDomainIsStale = true
                }
            }
            document.pending[bundleId] = nil
            persist(document)
        }

        if let swap = document.swapInProgress[bundleId] {
            // A crash after parking but before the swap finished: the parked
            // file is authoritative, so finish loading the target without
            // parking the live domain again.
            let target = loadPreferences(instanceId: swap.to, bundleId: bundleId, seedFrom: defaults)
            defaults.setPersistentDomain(target, forName: bundleId)
            document.defaultsOwner[bundleId] = swap.to
            document.swapInProgress[bundleId] = nil
            liveDomainIsStale = false
            persist(document)
        }

        let target = document.activeInstanceId(bundleId: bundleId)
        let owner = document.defaultsOwnerId(bundleId: bundleId)
        let ownerExists = owner == InstanceRegistry.defaultInstanceId || document.instance(id: owner) != nil

        if owner != target {
            if ownerExists && !liveDomainIsStale {
                let live = defaults.persistentDomain(forName: bundleId) ?? [:]
                do {
                    try writePreferences(live, instanceId: owner, bundleId: bundleId, fileManager: fm)
                } catch {
                    // Without a parked copy the swap would lose the owner's
                    // preferences; stay in the owner's Instance instead.
                    print("[Instances] Could not park preferences for \(owner): \(error)")
                    document.active[bundleId] = owner
                    persist(document)
                    return owner
                }
            }
            document.swapInProgress[bundleId] = OsaurusInstanceSwap(from: owner, to: target)
            persist(document)
            let next = loadPreferences(instanceId: target, bundleId: bundleId, seedFrom: defaults)
            defaults.setPersistentDomain(next, forName: bundleId)
            document.defaultsOwner[bundleId] = target
            document.swapInProgress[bundleId] = nil
            persist(document)
        } else if liveDomainIsStale {
            defaults.setPersistentDomain(seed(from: defaults, bundleId: bundleId), forName: bundleId)
            document.defaultsOwner[bundleId] = target
            persist(document)
        }
        return target
    }

    // MARK: - Pending operations

    private static func apply(
        _ operation: OsaurusInstancePendingOperation,
        to document: inout OsaurusInstanceRegistryDocument,
        bundleId: String,
        fileManager fm: FileManager
    ) {
        let id = operation.instanceId
        guard id != InstanceRegistry.defaultInstanceId, InstanceRegistry.isValidInstanceId(id) else { return }
        switch operation.kind {
        case .reset:
            wipeContents(of: id, fileManager: fm)
            print("[Instances] Reset Instance \(id)")
        case .delete:
            removeInstance(id, from: &document, fileManager: fm)
            print("[Instances] Deleted Instance \(id)")
        }
    }

    /// Removes an Instance's data, parked preferences, and Keychain entries,
    /// keeping it registered so it reopens empty.
    static func wipeContents(of instanceId: String, fileManager fm: FileManager = .default) {
        guard instanceId != InstanceRegistry.defaultInstanceId, InstanceRegistry.isValidInstanceId(instanceId) else { return }
        let folder = InstanceRegistry.instanceDirectory(for: instanceId)
        for sub in ["data", "preferences"] {
            removeIfPresent(folder.appendingPathComponent(sub, isDirectory: true), fileManager: fm)
        }
        InstanceKeychainScope.wipe(instanceId: instanceId)
    }

    /// Unregisters an Instance and deletes everything it owns.
    static func removeInstance(
        _ instanceId: String,
        from document: inout OsaurusInstanceRegistryDocument,
        fileManager fm: FileManager = .default
    ) {
        guard instanceId != InstanceRegistry.defaultInstanceId, InstanceRegistry.isValidInstanceId(instanceId) else { return }
        removeIfPresent(InstanceRegistry.instanceDirectory(for: instanceId), fileManager: fm)
        InstanceKeychainScope.wipe(instanceId: instanceId)
        document.instances.removeAll { $0.id == instanceId }
        for (bundle, active) in document.active where active == instanceId {
            document.active[bundle] = InstanceRegistry.defaultInstanceId
        }
    }

    /// Rename-then-delete, like factory reset: the rename is atomic, so a
    /// partial delete never leaves a half-populated folder at the real path.
    private static func removeIfPresent(_ url: URL, fileManager fm: FileManager) {
        guard fm.fileExists(atPath: url.path) else { return }
        let doomed = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).removing-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.moveItem(at: url, to: doomed)
            try fm.removeItem(at: doomed)
        } catch {
            print("[Instances] Failed to remove \(url.path): \(error)")
        }
    }

    // MARK: - Preferences

    private static func loadPreferences(
        instanceId: String,
        bundleId: String,
        seedFrom defaults: UserDefaults
    ) -> [String: Any] {
        let url = InstanceRegistry.preferencesFile(instanceId: instanceId, bundleId: bundleId)
        if let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        {
            return plist
        }
        return seed(from: defaults, bundleId: bundleId)
    }

    static func seed(from defaults: UserDefaults, bundleId: String) -> [String: Any] {
        (defaults.persistentDomain(forName: bundleId) ?? [:]).filter { isCarriedOverKey($0.key) }
    }

    private static func writePreferences(
        _ domain: [String: Any],
        instanceId: String,
        bundleId: String,
        fileManager fm: FileManager
    ) throws {
        let url = InstanceRegistry.preferencesFile(instanceId: instanceId, bundleId: bundleId)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: domain, format: .binary, options: 0)
        try data.write(to: url, options: .atomic)
    }

    private static func persist(_ document: OsaurusInstanceRegistryDocument) {
        do {
            try InstanceRegistry.save(document)
        } catch {
            print("[Instances] Could not save \(InstanceRegistry.registryFile().path): \(error)")
        }
    }
}
