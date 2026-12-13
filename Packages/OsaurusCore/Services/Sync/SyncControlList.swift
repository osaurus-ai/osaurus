//
//  SyncControlList.swift
//  osaurus
//
//  Which of the user's devices may steer this Mac: ask it to run an agent,
//  answer its tool approvals and answer its secret prompts. Being in the
//  account only lets a device sync. The list is this Mac's alone, in
//  `config/sync-control.json`, and never syncs.
//

import Foundation
import OsaurusSync
import os

struct SyncControlList: Codable, Equatable, Sendable {
    var v: Int = 1
    /// Device keys, lowercased. This Mac is always allowed and isn't listed.
    private(set) var allowed: Set<String> = []

    init(allowed: some Sequence<String> = []) {
        self.allowed = Set(allowed.map { $0.lowercased() })
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
        allowed = Set((try container.decodeIfPresent([String].self, forKey: .allowed) ?? []).map { $0.lowercased() })
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(v, forKey: .v)
        try container.encode(allowed.sorted(), forKey: .allowed)
    }

    private enum CodingKeys: String, CodingKey {
        case v, allowed
    }

    func contains(_ device: String) -> Bool {
        allowed.contains(device.lowercased())
    }

    /// Whether `device` may steer this Mac, whose key is `me`.
    func allows(_ device: String?, me: String) -> Bool {
        guard let key = device?.lowercased() else { return false }
        return key == me.lowercased() || allowed.contains(key)
    }

    mutating func set(_ device: String, allowed isAllowed: Bool) {
        if isAllowed {
            allowed.insert(device.lowercased())
        } else {
            allowed.remove(device.lowercased())
        }
    }

    /// Where a Mac starts on its first build with the list: every device in the account now, so nothing that
    /// worked stops working.
    static func seeded(from devices: [Device]) -> SyncControlList {
        SyncControlList(allowed: devices.filter { !$0.isSelf && !$0.revoked }.map(\.id))
    }
}

enum SyncControlStore {
    /// Posted on the main queue after the list changed.
    static let didChangeNotification = Notification.Name("SyncControlStore.didChange")

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.control")
    private static let lock = NSLock()
    /// The file the cache was read from: tests move the root between runs.
    nonisolated(unsafe) private static var cachedURL: URL?
    nonisolated(unsafe) private static var cached: SyncControlList?

    /// The saved list; nil until this Mac has one.
    static func load() -> SyncControlList? {
        lock.withLock { loadLocked() }
    }

    /// The list, seeded from `devices` and saved the first time. `devices` is the account's whole list; while it
    /// hasn't loaded (this Mac isn't in it), nothing is saved and nobody else is allowed.
    static func current(seedingFrom devices: [Device]) -> SyncControlList {
        lock.withLock { currentLocked(seedingFrom: devices) }
    }

    /// Allows or stops `device`, seeding the list from `devices` first if this Mac has none yet.
    static func setAllowed(_ isAllowed: Bool, device: String, devices: [Device]) {
        let changed = lock.withLock { () -> Bool in
            var list = currentLocked(seedingFrom: devices)
            guard list.contains(device) != isAllowed else { return false }
            list.set(device, allowed: isAllowed)
            saveLocked(list)
            return true
        }
        guard changed else { return }
        let id = String(device.prefix(8))
        log.notice("\(id, privacy: .public) \(isAllowed ? "allowed" : "stopped", privacy: .public)")
        postChange()
    }

    private static func loadLocked() -> SyncControlList? {
        let url = OsaurusPaths.syncControlFile()
        if cachedURL == url { return cached }
        let loaded = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SyncControlList.self, from: $0) }
        cachedURL = url
        cached = loaded
        return loaded
    }

    private static func currentLocked(seedingFrom devices: [Device]) -> SyncControlList {
        if let list = loadLocked() { return list }
        guard devices.contains(where: \.isSelf) else { return SyncControlList() }
        let seeded = SyncControlList.seeded(from: devices)
        saveLocked(seeded)
        log.notice("seeded with \(seeded.allowed.count, privacy: .public) devices")
        postChange()
        return seeded
    }

    private static func saveLocked(_ list: SyncControlList) {
        let url = OsaurusPaths.syncControlFile()
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(list).write(to: url, options: .atomic)
        } catch {
            log.error("save failed: \(String(describing: error), privacy: .public)")
        }
        cachedURL = url
        cached = list
    }

    private static func postChange() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
    }

    static func resetCacheForTests() {
        lock.withLock {
            cachedURL = nil
            cached = nil
        }
    }
}
