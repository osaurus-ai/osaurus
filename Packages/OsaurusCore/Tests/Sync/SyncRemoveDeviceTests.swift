//
//  SyncRemoveDeviceTests.swift
//  OsaurusCoreTests
//
//  Remove Device by account version, against real cores over loopback. On
//  version 2 removal revokes the grant and rotates the conversations' keys,
//  and the user key, the phrase and the wallet link stay; an admin's added
//  devices go only when ticked; a removed device reads as wiped only once
//  its receipt arrives. On version 1 the old dialog and its rotation stay.
//

import AppKit
import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncRemoveDeviceTests {
    private static let rootEntropy = Data((0..<32).map { UInt8(200 - $0) })

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CoreEvent] = []
        func append(_ event: CoreEvent) { lock.withLock { items.append(event) } }
        var all: [CoreEvent] { lock.withLock { items } }
    }

    /// Another device of the account, in its own data directory under the test root.
    @MainActor
    private final class Peer {
        let name: String
        let platform: Platform
        let directory: URL
        let events = Events()
        var core: SyncCore

        init(_ name: String, platform: Platform) throws {
            self.name = name
            self.platform = platform
            directory = OsaurusPaths.root().appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent("sync", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            core = try Self.open(name, platform: platform, directory: directory)
            core.setListener { [events] in events.append($0) }
        }

        private static func open(_ name: String, platform: Platform, directory: URL) throws -> SyncCore {
            var network = localNetworkConfig()
            network.enabled = true
            return try SyncCore.open(
                dataDirectory: directory,
                deviceName: name,
                platform: platform,
                network: network,
                keyStore: SyncKeyStores.make(dataDirectory: directory)
            )
        }

        /// Closes and opens the core again, as the app does after a wipe or a relaunch.
        func restart() async throws {
            try await core.close()
            core = try Self.open(name, platform: platform, directory: directory)
            core.setListener { [events] in events.append($0) }
        }

        var wiped: Bool {
            events.all.contains { if case .wiped = $0 { return true } else { return false } }
        }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 30, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while (try? condition()) != true {
            if Date() > deadline {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Whether `condition` holds within `timeout`, for waits that have a fallback.
    private func settles(within timeout: TimeInterval, _ condition: () throws -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while (try? condition()) != true {
            if Date() > deadline { return false }
            try await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    private func link(_ cores: [SyncCore]) throws {
        for a in cores {
            for b in cores where a !== b {
                if let address = b.localAddress() { try a.addPeerAddress(address: address) }
            }
        }
    }

    /// `joiner` joins `host`'s account: the QR code and the number on version 1, the typed code
    /// and the host's approval on version 2.
    private func pair(_ joiner: SyncCore, into host: SyncCore) async throws {
        try link([host, joiner])
        try await SyncTestPairing.pair(joiner, into: host)
        try await waitUntil("\(joiner.deviceKey().prefix(8)) paired") { try joiner.userKey() == host.userKey() }
    }

    /// Moves `mac`'s account to version 2 and waits until every peer took the new root. A peer whose
    /// first session after pairing stayed on osaurus/sync/1 blocks the upgrade until it reconnects,
    /// and a restarted core dials only the devices of its conversations, so each peer shares one
    /// with the Mac first.
    private func upgrade(_ mac: SyncCore, peers: [Peer]) async throws {
        let all = { [mac] + peers.map(\.core) }
        try link(all())
        let fromMac = try mac.createConversation(title: "Before the upgrade", replication: .synced)
        for peer in peers {
            let fromPeer = try peer.core.createConversation(title: "From \(peer.name)", replication: .synced)
            try await waitUntil("\(peer.name) and the Mac share conversations") {
                try peer.core.conversations().contains { $0.scope == fromMac }
                    && mac.conversations().contains { $0.scope == fromPeer }
            }
        }
        var attempt = 0
        while !(try await settles(within: 15) { try mac.upgradeBlockers().isEmpty }) {
            attempt += 1
            if attempt > 3 {
                Issue.record("still blocked after restarting the peers: \(try mac.upgradeBlockers().map(\.name))")
                return
            }
            for peer in peers { try await peer.restart() }
            try link(all())
            for core in all() { core.syncNow() }
        }
        _ = try mac.upgradeAccount(rootEntropy: Self.rootEntropy)
        #expect(try mac.accountVersion() == 2)
        for peer in peers {
            if !(try await settles(within: 20) { try peer.core.accountVersion() == 2 }) {
                try await peer.restart()
                try link(all())
                for core in all() { core.syncNow() }
                try await waitUntil("\(peer.name) on version 2 after reconnecting") { try peer.core.accountVersion() == 2 }
            }
        }
    }

    private func device(_ core: SyncCore, on mac: SyncCore) throws -> Device {
        let key = core.deviceKey()
        return try #require(try mac.devices().first { $0.id == key })
    }

    /// Key epochs `core` holds for `scope`, and whether it counts `device` as revoked there. The
    /// diagnostics text has no fixed format; these two parts are what this test reads from it.
    private func access(_ core: SyncCore, scope: String, device: String) throws -> (epochs: Int, revoked: Bool) {
        let text = try core.describeAccess(scope: scope, device: device)
        let held = text.firstMatch(of: /keys held \[([^\]]*)\]/).map { String($0.1) } ?? ""
        let epochs = held.split(separator: ",").count
        let revoked = text.firstMatch(of: /; device: [^;]*revoked true/) != nil
        return (epochs, revoked)
    }

    private func stubDevice(_ name: String, platform: String = "iOS", wipe: WipeStatus = .notRemoved, pending: Bool = false, addedMs: UInt64? = nil) -> Device {
        Device(
            id: name, user: "u", name: name, platform: platform, lastSeenMs: nil, revoked: wipe != .notRemoved,
            isSelf: false, role: .member, addedBy: nil, addedMs: addedMs, wipe: wipe, pending: pending)
    }

    // MARK: - Dialogs

    @Test
    func theDialogFollowsTheAccountVersion() {
        #expect(SyncAccountActions.RemovalDialog(accountVersion: 1) == .rotation)
        #expect(SyncAccountActions.RemovalDialog(accountVersion: 2) == .grant)
    }

    @Test
    func versionTwoIsAPlainConfirmWithoutThePhrase() {
        let phone = stubDevice("Kitchen iPad")
        let alert = SyncAccountActions.grantAlert(for: phone, checklist: SyncRemovalChecklist(devices: []))
        #expect(alert.messageText == "Remove Kitchen iPad?")
        #expect(alert.informativeText == "It stops receiving your chats and erases its copy the next time it connects.")
        #expect(alert.buttons.map(\.title) == ["Remove", "Cancel"])
        #expect(alert.buttons[0].hasDestructiveAction)
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "\u{1b}"])
        #expect(alert.accessoryView == nil)
        #expect(!alert.informativeText.localizedCaseInsensitiveContains("recovery phrase"))
    }

    @Test
    func anAdminsAddedDevicesAreListedUntickedWithTheExtraLine() {
        let pc = Device(
            id: "pc", user: "u", name: "Studio PC", platform: "Windows", lastSeenMs: nil, revoked: false, isSelf: false,
            role: .admin, addedBy: nil, addedMs: nil, wipe: .notRemoved, pending: false)
        let newer = stubDevice("Phone B", addedMs: 1_765_000_000_000)
        let older = stubDevice("Phone A", addedMs: 1_764_000_000_000)
        let checklist = SyncRemovalChecklist(devices: [newer, older])
        let alert = SyncAccountActions.grantAlert(for: pc, checklist: checklist)
        #expect(alert.informativeText.hasSuffix("If you no longer control this device, also remove anything it added that you don't recognise."))
        #expect(alert.accessoryView != nil)
        #expect(checklist.ticked.isEmpty)
        #expect(checklist.removing(pc).map(\.id) == ["pc"])
        #expect(SyncRemovalChecklist.detail(for: newer).hasPrefix("iPhone · Added "))

        checklist.setTicked(true, older)
        #expect(checklist.removing(pc).map(\.id) == ["pc", "Phone A"])
        checklist.setTicked(true, newer)
        #expect(checklist.removing(pc).map(\.id) == ["pc", "Phone B", "Phone A"])
        checklist.setTicked(false, newer)
        #expect(checklist.removing(pc).map(\.id) == ["pc", "Phone A"])
    }

    @Test
    func versionOneKeepsBothButtons() {
        let alert = SyncAccountActions.rotationAlert(for: stubDevice("Old iPad"), walletLinked: false)
        #expect(alert.messageText == "Remove Old iPad?")
        #expect(alert.buttons.map(\.title) == ["Remove and Change Phrase", "Cancel", "Remove Only"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["", "\u{1b}", ""])
    }

    @Test
    func theDevicesPageShowsTheWipeStatusAndPendingDevices() {
        #expect(DevicesPage.grantDetail(for: stubDevice("A")) == nil)
        #expect(DevicesPage.grantDetail(for: stubDevice("A", wipe: .unconfirmed)) == "iPhone · Removed, wipe not confirmed")
        #expect(DevicesPage.grantDetail(for: stubDevice("A", wipe: .confirmed(atMs: 1))) == "iPhone · Removed, wipe confirmed")
        #expect(DevicesPage.grantDetail(for: stubDevice("A", pending: true)) == "iPhone · Waiting for approval")
    }

    @Test
    func versionTwoRowsSayTheRole() {
        let model = SyncStatusModel.shared
        #expect(DevicesPage.detail(for: stubDevice("A"), model: model, showsRole: true).hasPrefix("iPhone · Member · "))
        #expect(DevicesPage.detail(for: stubDevice("A"), model: model).hasPrefix("iPhone · Not seen yet"))
    }

    // MARK: - Real cores

    @Test
    func versionTwoRemovalRevokesAndRotatesButKeepsTheIdentityAndTheWalletLink() async throws {
        try await ChatHistoryTestStorage.run {
            SyncWalletLink._resetForTesting()
            SyncWalletLink.start()
            defer { SyncWalletLink._resetForTesting() }
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Peer("pc", platform: .windows)
            try await pair(pc.core, into: mac)
            try await upgrade(mac, peers: [pc])

            let scope = try mac.createConversation(title: "Trip", replication: .synced)
            try await waitUntil("the conversation on the PC") { try pc.core.conversations().contains { $0.scope == scope } }

            let userKey = try mac.userKey()
            let phrase = try mac.recoveryPhrase()
            var configuration = SyncConfigurationStore.load()
            configuration.walletLinked = true
            configuration.walletUserKey = userKey
            SyncConfigurationStore.save(configuration)
            let pcKey = pc.core.deviceKey()
            let before = try access(mac, scope: scope, device: pcKey)
            #expect(!before.revoked)

            let model = SyncStatusModel.shared
            #expect(SyncAccountActions.RemovalDialog(accountVersion: try await model.accountVersion()) == .grant)
            try await model.remove([device(pc.core, on: mac)])

            let removed = try device(pc.core, on: mac)
            #expect(removed.revoked)
            #expect(removed.wipe != .notRemoved)
            let after = try access(mac, scope: scope, device: pcKey)
            #expect(after.revoked)
            #expect(after.epochs == before.epochs + 1)
            #expect(try mac.userKey() == userKey)
            #expect(try mac.recoveryPhrase() == phrase)
            #expect(try mac.accountVersion() == 2)

            SyncWalletLink.identityReplaced()
            try await Task.sleep(for: .milliseconds(300))
            let kept = SyncConfigurationStore.load()
            #expect(kept.walletLinked)
            #expect(kept.walletUserKey == userKey)
            #expect(throws: (any Error).self) { _ = try mac.revokeAndRotate(devices: [pcKey]) }
            try await pc.core.close()
        }
    }

    @Test
    func removingAnAdminTakesOnlyTheTickedDeviceItAdded() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Peer("pc", platform: .windows)
            try await pair(pc.core, into: mac)
            try await upgrade(mac, peers: [pc])

            let phoneA = try Peer("phone-a", platform: .ios)
            let phoneB = try Peer("phone-b", platform: .ios)
            try await pair(phoneA.core, into: pc.core)
            try await Task.sleep(for: .milliseconds(20))
            try await pair(phoneB.core, into: pc.core)
            try link([mac, pc.core, phoneA.core, phoneB.core])
            let pcKey = pc.core.deviceKey()
            let (aKey, bKey) = (phoneA.core.deviceKey(), phoneB.core.deviceKey())
            try await waitUntil("the Mac lists the phones the PC added") {
                try mac.devicesAddedBy(admin: pcKey).map(\.id) == [bKey, aKey]
            }
            let pcDevice = try device(pc.core, on: mac)
            #expect(pcDevice.role == .admin)
            #expect(try device(phoneA.core, on: mac).addedBy == pcKey)

            let model = SyncStatusModel.shared
            let checklist = SyncRemovalChecklist(devices: try await model.devicesAdded(by: pcDevice))
            #expect(checklist.devices.map(\.id) == [bKey, aKey])
            #expect(checklist.devices.allSatisfy { $0.addedMs != nil })
            let phoneBDevice = try #require(checklist.devices.first { $0.id == bKey })
            checklist.setTicked(true, phoneBDevice)
            try await model.remove(checklist.removing(pcDevice))

            let devices = try mac.devices()
            let revoked = Set(devices.filter(\.revoked).map(\.id))
            #expect(revoked == [pcKey, bKey])
            let kept = try #require(devices.first { $0.id == aKey })
            #expect(!kept.revoked)
            #expect(kept.addedBy == mac.deviceKey())
            #expect(try mac.devicesAddedBy(admin: pcKey).isEmpty)
            // Re-granted, so the Devices page has nothing to warn about.
            #expect(SyncVersion2.notRegranted(devices).isEmpty)
            for peer in [pc, phoneA, phoneB] { try await peer.core.close() }
        }
    }

    @Test
    func theWipeReadsConfirmedOnlyOnceTheRemovedDevicesReceiptArrives() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Peer("pc", platform: .windows)
            try await pair(pc.core, into: mac)
            try await upgrade(mac, peers: [pc])
            let pcKey = pc.core.deviceKey()

            try await pc.core.suspend()
            try await SyncStatusModel.shared.remove([device(pc.core, on: mac)])
            let unconfirmed = try device(pc.core, on: mac)
            #expect(unconfirmed.wipe == .unconfirmed)
            #expect(DevicesPage.grantDetail(for: unconfirmed) == "Windows PC · Removed, wipe not confirmed")
            try await Task.sleep(for: .seconds(2))
            #expect(try device(pc.core, on: mac).wipe == .unconfirmed)

            try await pc.core.resume()
            try link([mac, pc.core])
            pc.core.syncNow()
            try await waitUntil("the PC wipes itself", timeout: 60) { pc.wiped }
            #expect(pc.wiped)
            try await pc.restart()
            try link([mac, pc.core])
            pc.core.syncNow()
            try await waitUntil("the Mac takes the PC's receipt", timeout: 60) {
                let wipe = try mac.devices().first { $0.id == pcKey }?.wipe
                if case .confirmed = wipe { return true }
                return false
            }
            let confirmed = try #require(try mac.devices().first { $0.id == pcKey })
            #expect(DevicesPage.grantDetail(for: confirmed) == "Windows PC · Removed, wipe confirmed")
            try await pc.core.close()
        }
    }

    @Test
    func versionOneStillRotatesTheIdentity() async throws {
        try await ChatHistoryTestStorage.run {
            SyncWalletLink._resetForTesting()
            defer { SyncWalletLink._resetForTesting() }
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Peer("pc", platform: .windows)
            try await pair(pc.core, into: mac)
            #expect(try mac.accountVersion() == 1)

            let model = SyncStatusModel.shared
            #expect(SyncAccountActions.RemovalDialog(accountVersion: try await model.accountVersion()) == .rotation)
            let pcKey = pc.core.deviceKey()
            try await waitUntil("the Mac lists the PC") { try mac.devices().contains { $0.id == pcKey } }
            let pcDevice = try device(pc.core, on: mac)
            await #expect(throws: (any Error).self) { try await model.remove([pcDevice]) }
            #expect(try !device(pc.core, on: mac).revoked)

            let userKey = try mac.userKey()
            let phrase = try mac.recoveryPhrase()
            var configuration = SyncConfigurationStore.load()
            configuration.walletLinked = true
            configuration.walletUserKey = userKey
            SyncConfigurationStore.save(configuration)
            let words = try await model.revokeAndRotate(pcDevice)
            #expect(!words.isEmpty)
            #expect(words != phrase)
            #expect(try mac.userKey() != userKey)
            #expect(!SyncWalletLink.isLinked)
            #expect(try mac.devices().allSatisfy { $0.id != pcKey || $0.revoked })
            try await pc.core.close()
        }
    }
}
