//
//  SyncAccountBed.swift
//  OsaurusCoreTests
//
//  Version 2 accounts of real cores over loopback, in temporary folders, for
//  the tests of the account's flows: the app's own core as the Mac, and
//  others as the devices around it. Use inside `ChatHistoryTestStorage.run`.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@MainActor
enum SyncAccountBed {
    final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CoreEvent] = []
        func append(_ event: CoreEvent) { lock.withLock { items.append(event) } }
        var all: [CoreEvent] { lock.withLock { items } }
    }

    /// Another device: its own folder, keys and name. Never the app's shared core.
    @MainActor
    final class Peer {
        let name: String
        let platform: Platform
        let events = Events()
        private let directory: URL
        private(set) var core: SyncCore

        init(_ name: String, platform: Platform = .windows) throws {
            self.name = name
            self.platform = platform
            directory = OsaurusPaths.root().appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("sync", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            core = try Self.open(name, platform: platform, directory: directory, online: true)
            core.setListener { [events] in events.append($0) }
        }

        var key: String { core.deviceKey() }

        /// The core again from the same folder, as after `signOut`, `moveToNewAccount` or a relaunch. `online` false
        /// is a device nobody reaches.
        func reopen(online: Bool = true) throws {
            core = try Self.open(name, platform: platform, directory: directory, online: online)
            core.setListener { [events] in events.append($0) }
        }

        private static func open(_ name: String, platform: Platform, directory: URL, online: Bool) throws -> SyncCore {
            var network = localNetworkConfig()
            network.enabled = online
            return try SyncCore.open(
                dataDirectory: directory, deviceName: name, platform: platform, network: network,
                allowVersion2: true, keyStore: SyncKeyStores.make(dataDirectory: directory))
        }
    }

    static func waitUntil(
        _ what: String, timeout: TimeInterval = 60, sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while (try? condition()) != true {
            guard Date() < deadline else {
                Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func link(_ cores: SyncCore...) throws {
        for a in cores {
            for b in cores where a !== b {
                if let address = b.localAddress() { try a.addPeerAddress(address: address) }
            }
        }
    }

    /// This Mac's core with version 2 turned on, as Developer Tools → Sync does.
    static func open() throws -> SyncCore {
        var configuration = SyncConfigurationStore.load()
        configuration.offersAccountVersion2 = true
        SyncConfigurationStore.save(configuration)
        return try SyncService.shared.open()
    }

    /// The app's core, resumed, with the account model watching it.
    static func mac() async throws -> SyncCore {
        let mac = try open()
        try await mac.resume()
        SyncAccountModel.shared.start()
        SyncAccountModel.shared.refresh()
        return mac
    }

    /// Upgrades `core`'s account from a root of its own, and gives its phrase.
    @discardableResult
    static func upgrade(_ core: SyncCore, seed: UInt8) throws -> String {
        _ = try core.upgradeAccount(rootEntropy: Data((0..<32).map { seed &+ $0 }), devices: [])
        let phrase = try core.recoveryPhrase().joined(separator: " ")
        try core.confirmPhraseSaved()
        return phrase
    }

    /// Adds `joiner` as the app adds every device, and waits until both list it.
    static func add(_ joiner: SyncCore, to main: SyncCore) async throws {
        try link(joiner, main)
        try await SyncTestPairing.pair(joiner, into: main, role: .member)
        let key = joiner.deviceKey()
        try await waitUntil("the new device joined") {
            try joiner.userKey() == main.userKey() && joiner.accountStatus().standing == .active
                && main.accountStatus().members.contains { $0.device == key && $0.standing == .active }
        }
    }

    static func chat(_ title: String, in core: SyncCore, message: String = "Hello") throws -> String {
        let scope = try core.createConversation(title: title, replication: .synced)
        _ = try send(message, in: scope, by: core)
        return scope
    }

    @discardableResult
    static func send(_ text: String, in scope: String, by core: SyncCore) throws -> String {
        try core.sendMessage(
            scope: scope,
            message: OutgoingMessage(
                role: .user, content: text, attachments: [], replyTo: nil, asAgent: nil, toolCallId: nil, toolName: nil,
                appData: []))
    }

    static func arrives(_ scope: String, at core: SyncCore, from other: SyncCore) async throws {
        other.syncNow()
        try await waitUntil("the chat arrives") { try core.conversation(scope: scope)?.messageCount ?? 0 > 0 }
    }
}
