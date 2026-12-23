//
//  SyncVersion2CoreTests.swift
//  OsaurusCoreTests
//
//  Account version 2 against real cores over loopback: the upgrade from the
//  wallet's root and its phrase step across a relaunch, Add Device on both
//  routes through `SyncAccountModel` with a wrong code, a Mac that isn't the
//  main device turned down, a recovered device approved from the Mac, and
//  this Mac keeping its chats after an admin removed it, then leaving.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncVersion2CoreTests {
    private static let master = Data((0..<32).map { UInt8(truncatingIfNeeded: 17 &* $0 &+ 3) })

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CoreEvent] = []
        func append(_ event: CoreEvent) { lock.withLock { items.append(event) } }
        var all: [CoreEvent] { lock.withLock { items } }
        func clear() { lock.withLock { items.removeAll() } }

        var lastCode: String? {
            for event in all.reversed() {
                if case let .pairingConfirmation(_, _, _, code) = event { return code }
            }
            return nil
        }

        func failed(_ reason: String) -> Bool {
            all.contains { if case let .pairingFailed(r) = $0 { return r == reason } else { return false } }
        }
    }

    private static func open(_ name: String, platform: Platform, events: Events, mdns: Bool = false) throws -> SyncCore {
        let directory = OsaurusPaths.root().appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var network = mdns ? defaultNetworkConfig() : localNetworkConfig()
        network.enabled = true
        let core = try SyncCore.open(
            dataDirectory: directory, deviceName: name, platform: platform, network: network,
            keyStore: SyncKeyStores.make(dataDirectory: directory))
        core.setListener { [events] in events.append($0) }
        return core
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

    private func link(_ cores: [SyncCore]) throws {
        for a in cores {
            for b in cores where a !== b {
                if let address = b.localAddress() { try a.addPeerAddress(address: address) }
            }
        }
    }

    /// The Mac alone in its account, upgraded from the wallet's root.
    private func upgradedMac() async throws -> SyncCore {
        let mac = try SyncService.shared.open()
        try await mac.resume()
        #expect(try mac.upgradeBlockers().isEmpty)
        _ = try mac.upgradeAccount(rootEntropy: SyncWalletLink.rootEntropy(masterKey: Self.master), devices: [])
        let account = SyncAccountModel.shared
        account.start()
        account.refresh()
        try await waitUntil("the model reads version 2") { account.isVersion2 && account.isAdmin }
        return mac
    }

    private var screen: SyncAddDevice.Screen? { SyncAccountModel.shared.addDevice?.screen }

    private func approval() -> SyncAddDevice.Approval? {
        if case let .approval(approval)? = screen { return approval }
        return nil
    }

    private func openOffer() -> SyncAddDevice.Offer? {
        if case let .offer(offer)? = screen { return offer }
        return nil
    }

    // MARK: - Upgrade

    @Test
    func theUpgradeMakesTheWalletsRootAndHoldsItsPhraseUntilSaved() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let entropy = SyncWalletLink.rootEntropy(masterKey: Self.master)
            _ = try mac.upgradeAccount(rootEntropy: entropy, devices: [])
            #expect(try mac.accountVersion() == 2)
            // The core derives the same phrase and account key the app predicts from the wallet.
            #expect(try mac.recoveryPhrase() == MasterKeyMnemonic.mnemonic(forKey: entropy))
            #expect(try mac.userKey() == SyncWalletLink.rootKey(entropy: entropy))
            #expect(throws: (any Error).self) { _ = try mac.upgradeAccount(rootEntropy: entropy, devices: []) }

            // A relaunch before "I saved it" shows the phrase step again.
            SyncService.shared.close()
            _ = try SyncService.shared.open()
            let account = SyncAccountModel.shared
            account.start()
            account.refresh()
            SyncStatusModel.shared.refresh(includeStorage: false)
            try await waitUntil("the phrase step after the relaunch") { account.card == .savePhrase([]) }

            // The wallet link holds on version 2 only for the wallet's own root.
            let core = try #require(SyncService.shared.core)
            try SyncWalletLink.link(masterKey: Self.master, core: core)
            #expect(SyncConfigurationStore.load().walletUserKey == (try core.userKey()))
            #expect(throws: SyncWalletLink.LinkError.self) {
                try SyncWalletLink.link(masterKey: Data(repeating: 9, count: 32), core: core)
            }

            account.confirmPhraseSaved()
            try await waitUntil("the phrase is forgotten") { !account.holdsUnsavedPhrase }
            #expect(try core.recoveryPhrase().isEmpty)
            #expect(account.card == .hidden)
            SyncWalletLink._resetForTesting()
        }
    }

    // MARK: - Add Device

    @Test
    func theQRRouteCountsWrongDigitsThenAddsTheDeviceAsAMember() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try await upgradedMac()
            let account = SyncAccountModel.shared
            defer { account.endAddDevice() }
            #expect(account.mainDevice == mac.deviceKey())
            #expect(!account.isMember)

            // The core suggests admin for a PC; it joins as a member all the same.
            let pcEvents = Events()
            let pc = try Self.open("pc", platform: .windows, events: pcEvents)
            try link([mac, pc])
            account.startAddDevice()
            try await waitUntil("the offer") { openOffer() != nil }
            let offer = try #require(openOffer())
            #expect(offer.offer.payload.hasPrefix("osaurus-pair:4:"))
            #expect(offer.offer.typedCode?.count == 6)

            try await pc.pairWithOffer(payload: offer.offer.payload)
            try await waitUntil("the approval") { approval() != nil }
            #expect(approval()?.enterDigits == true)
            let code = try #require(pcEvents.lastCode)
            account.setApprovalDigits(code == "000000" ? "111111" : "000000")
            account.approve()
            try await waitUntil("the wrong digits end the attempt") { openOffer()?.attemptsUsed == 1 }
            #expect(openOffer()?.notice?.hasPrefix("The digits didn't match.") == true)
            try await waitUntil("the PC hears it too") { pcEvents.failed("the digits typed don't match the new device's") }

            pcEvents.clear()
            try await pc.pairWithOffer(payload: offer.offer.payload)
            try await waitUntil("the second approval") { approval() != nil }
            let secondCode = try #require(pcEvents.lastCode)
            account.setApprovalDigits(secondCode)
            account.approve()
            try await waitUntil("waiting for the PC") { if case .waiting? = screen { return true } else { return false } }
            // The first approval is final: another is refused.
            do {
                try mac.approvePairing(device: pc.deviceKey(), digits: secondCode, role: .admin)
                Issue.record("a second approval went through")
            } catch {
                #expect((error as? SyncError)?.code == SyncErrorCode.invalidInput)
            }
            try pc.confirmPairing(device: mac.deviceKey())
            try await waitUntil("the PC is added") { if case .paired? = screen { return true } else { return false } }
            let pcKey = pc.deviceKey()
            try await waitUntil("the Mac lists the PC as a member") {
                try mac.devices().first { $0.id == pcKey }?.role == .member
            }
            account.endAddDevice()

            // An iPhone joins the same way.
            let phoneEvents = Events()
            let phone = try Self.open("phone", platform: .ios, events: phoneEvents)
            try link([mac, phone])
            account.startAddDevice()
            try await waitUntil("the second offer") { openOffer() != nil }
            let payload = try #require(openOffer()).offer.payload
            try await phone.pairWithOffer(payload: payload)
            try await waitUntil("the phone's approval") { approval() != nil }
            // Typed on an Arabic-Indic number pad: the core reads them as their ASCII digits.
            let arabic = try #require(phoneEvents.lastCode).unicodeScalars.compactMap { UnicodeScalar(0x0660 + $0.value - 0x30) }
            account.setApprovalDigits(String(String.UnicodeScalarView(arabic)))
            #expect(approval()?.digits.count == 6)
            account.approve()
            try await waitUntil("waiting for the phone") { if case .waiting? = screen { return true } else { return false } }
            try phone.confirmPairing(device: mac.deviceKey())
            let phoneKey = phone.deviceKey()
            try await waitUntil("the Mac lists the phone as a member") {
                try mac.devices().first { $0.id == phoneKey }?.role == .member
            }
            try await pc.close()
            try await phone.close()
        }
    }

    /// The core decides who may add devices; a Mac it turns down says where to do it.
    @Test
    func aMacThatIsntTheMainDeviceSaysToUseTheMainDevice() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            account.start()
            defer { account.endAddDevice() }
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Self.open("pc", platform: .windows, events: Events())
            _ = try pc.upgradeAccount(rootEntropy: Data((0..<32).map { UInt8(90 &+ $0) }), devices: [])
            try link([mac, pc])
            try await SyncTestPairing.pair(mac, into: pc)
            try await waitUntil("the Mac joined") { try mac.userKey() == pc.userKey() }

            // The core names the PC as the main device, and this Mac as a member.
            account.refresh()
            try await waitUntil("the main device") { account.mainDevice == pc.deviceKey() }
            #expect(account.isMember)

            account.startAddDevice()
            try await waitUntil("the refusal") { screen == .notMainDevice }
            #expect(throws: Never.self) { try pc.pairingOffer(ttlMs: SyncAddDevice.offerTTLMs) }
            pc.cancelPairing()
            try await pc.close()
        }
    }

    @Test
    func theTypedCodeRouteAsksOnlyForApproval() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try await upgradedMac()
            let account = SyncAccountModel.shared
            defer { account.endAddDevice() }
            let events = Events()
            let pad = try Self.open("pad", platform: .ios, events: events)
            try link([mac, pad])
            account.startAddDevice()
            try await waitUntil("the offer") { openOffer() != nil }
            let code = try #require(openOffer()?.offer.typedCode)

            // A wrong code uses an attempt and keeps the offer open.
            let wrong = code == "000000" ? "111111" : "000000"
            try? await pad.pairWithHost(device: mac.deviceKey(), code: wrong)
            try await waitUntil("the wrong code is counted") { openOffer()?.attemptsUsed == 1 }
            #expect(openOffer()?.notice?.hasPrefix("Wrong code.") == true)

            let macKey = mac.deviceKey()
            let joining = Task { try await pad.pairWithHost(device: macKey, code: code) }
            try await waitUntil("the approval") { approval() != nil }
            #expect(approval()?.enterDigits == false)
            account.approve()
            try await joining.value
            try await waitUntil("the iPad is added") { if case .paired? = screen { return true } else { return false } }
            let padKey = pad.deviceKey()
            #expect(try mac.devices().first { $0.id == padKey }?.role == .member)
            try await pad.close()
        }
    }

    // MARK: - Pending devices

    /// A recovered device knows no device to dial: it's found by its mDNS beacon, which the
    /// Mac under test can't hear (its network is off), so a PC answers it and tells the Mac.
    /// Multicast may be blocked on CI runners, so this runs only with OSAURUS_SYNC_MDNS_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OSAURUS_SYNC_MDNS_TESTS"] == "1"))
    func aDeviceRecoveredWithThePhraseWaitsUntilTheMacApprovesIt() async throws {
        try await ChatHistoryTestStorage.run {
            let mac = try await upgradedMac()
            let phrase = try mac.recoveryPhrase().joined(separator: " ")
            let account = SyncAccountModel.shared
            let pc = try Self.open("pc", platform: .windows, events: Events(), mdns: true)
            try link([mac, pc])
            try await SyncTestPairing.pair(pc, into: mac)
            try await waitUntil("the PC joined") { try pc.userKey() == mac.userKey() }

            let stranger = try Self.open("stranger", platform: .ios, events: Events(), mdns: true)
            try stranger.recoverAccount(phrase: phrase)
            let key = stranger.deviceKey()
            try await waitUntil("the PC holds it back", timeout: 60) { try pc.pendingDevices().contains { $0.device == key } }
            try link([mac, pc])
            pc.syncNow()
            try await waitUntil("the Mac holds it back", timeout: 60) { try mac.devices().first { $0.id == key }?.pending == true }
            account.refresh()
            try await waitUntil("the model lists it") { account.pendingDevices.contains { $0.device == key } }
            let pending = try #require(account.pendingDevices.first { $0.device == key })
            #expect(pending.recovery)
            #expect(pending.untilMs > pending.firstSeenMs)
            let status = SyncStatusModel.shared
            status.refresh(includeStorage: false)
            try await waitUntil("the status model lists it") { status.devices.contains { $0.id == key && $0.pending } }
            #expect(status.otherDeviceCount == 1)

            try await account.approveDevice(key)
            try await waitUntil("approved") { try mac.devices().first { $0.id == key }?.pending == false }
            try await stranger.close()
            try await pc.close()
        }
    }

    // MARK: - Removed

    @Test
    func removedByAnAdminTheMacKeepsItsChatsAndSaysSo() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            account.start()
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Self.open("pc", platform: .windows, events: Events())
            _ = try pc.upgradeAccount(rootEntropy: Data((0..<32).map { UInt8(90 &+ $0) }), devices: [])
            try link([mac, pc])
            try await SyncTestPairing.pair(mac, into: pc)
            try await waitUntil("the Mac joined") { try mac.userKey() == pc.userKey() }
            let local = try mac.createConversation(title: "Only here", replication: .deviceLocal)
            // The core tells a removed device through a synced conversation.
            let notes = try pc.createConversation(title: "Notes", replication: .synced)
            pc.syncNow()
            try await waitUntil("the Mac has the PC's chat", timeout: 60) { try mac.conversation(scope: notes) != nil }
            ToastManager.shared.dismissAll()

            let key = mac.deviceKey()
            _ = try pc.removeDevices(devices: [key])
            try link([mac, pc])
            pc.syncNow()
            mac.syncNow()
            try await waitUntil("the Mac says so", timeout: 60) {
                ToastManager.shared.toasts.contains { $0.title == "This Mac was removed from your devices" }
            }
            try await Task.sleep(for: .seconds(1))
            #expect(ToastManager.shared.toasts.filter { $0.title == "This Mac was removed from your devices" }.count == 1)
            // The same core under the same key, still on version 2, with everything it had.
            let core = try #require(SyncService.shared.core)
            #expect(core === mac)
            #expect(core.deviceKey() == key)
            #expect(try core.accountVersion() == 2)
            #expect(try core.conversations().contains { $0.scope == local })
            #expect(try core.conversations().contains { $0.scope == notes })
            SyncStatusModel.shared.refresh(includeStorage: false)
            try await waitUntil("the Devices page knows") { SyncStatusModel.shared.revoked }
            try await pc.close()
        }
    }

    /// Removed, this Mac shows its chats read-only and refuses changes. Leaving keeps them as
    /// archives, also once paired again, and the one from before it joined writable.
    @Test
    func aRemovedMacIsReadOnlyUntilItLeavesAndKeepsItsChats() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            account.start()
            defer { account.dismissPhraseAfterLeaving() }
            let store = SyncConversationStore.shared
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Self.open("pc", platform: .windows, events: Events())
            _ = try pc.upgradeAccount(rootEntropy: Data((0..<32).map { UInt8(90 &+ $0) }), devices: [])

            func chat(_ title: String) -> ChatSessionData {
                ChatSessionData(
                    id: UUID(), title: title, createdAt: Date(timeIntervalSince1970: 1_767_225_600),
                    updatedAt: Date(timeIntervalSince1970: 1_767_225_600),
                    turns: [ChatTurnData(role: .user, content: "Hello", createdAt: Date(timeIntervalSince1970: 1_767_225_600))],
                    agentId: Agent.defaultId)
            }
            // From before this Mac joined, still only here.
            let held = chat("Before")
            let heldScope = try mac.importLegacyConversation(
                conversation: LegacyConversation(
                    title: held.title, createdMs: 1_767_225_600_000, replication: .deviceLocal, pinned: false, archived: false,
                    tags: SyncConversationMapper.tags(for: held),
                    appData: [
                        AppDataEntry(
                            namespace: SyncConversationMapper.sessionNamespace,
                            bytes: try SyncConversationMapper.sessionAppData(for: held))
                    ]),
                messages: [])
            try link([mac, pc])
            // As the app adds every device.
            try await SyncTestPairing.pair(mac, into: pc, role: .member)
            try await waitUntil("the Mac joined") { try mac.userKey() == pc.userKey() }

            let synced = chat("Synced")
            try store.saveSession(synced)
            // Started here while in the account, and only here.
            let inside = try mac.createConversation(title: "Only here", replication: .deviceLocal)
            let notes = try pc.createConversation(title: "Notes", replication: .synced)
            pc.syncNow()
            try await waitUntil("the Mac has the PC's chat", timeout: 60) { try mac.conversation(scope: notes) != nil }
            #expect(!account.isRemoved)
            SyncWalletLink.record(userKey: try mac.userKey())
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            #expect(window.composerLock == nil)

            let oldKey = mac.deviceKey()
            _ = try pc.removeDevices(devices: [oldKey])
            try link([mac, pc])
            pc.syncNow()
            mac.syncNow()
            try await waitUntil("the Mac is read-only", timeout: 60) { account.isRemoved }
            #expect(window.composerLock == .removedFromAccount)
            #expect(ChatSessionsManager.refusesChanges(to: synced))
            #expect(throws: (any Error).self) { try store.saveSession(chat("New")) }
            #expect(store.loadSession(id: synced.id)?.turns.count == 1)

            try await account.leaveAfterRemoval()
            let core = try #require(SyncService.shared.core)
            #expect(core.deviceKey() != oldKey)
            #expect(try core.userKey() != pc.userKey())
            #expect(account.phraseAfterLeaving.count == 24)
            #expect(try core.recoveryPhrase() == account.phraseAfterLeaving)
            #expect(!account.isRemoved)
            #expect(SyncConfigurationStore.load().walletUserKey == nil)
            #expect(window.composerLock == nil)

            // The synced chat reads, and takes no change.
            var archive = try #require(store.loadSession(id: synced.id))
            #expect(archive.isReadOnlyArchive)
            #expect(archive.turns.map(\.content) == ["Hello"])
            #expect(ChatSessionsManager.refusesChanges(to: archive))
            #expect(throws: Never.self) { try store.saveSession(archive) }
            window.session.load(from: archive)
            #expect(window.composerLock == .keptFromLeftAccount)
            archive.turns.append(ChatTurnData(role: .user, content: "More", createdAt: Date()))
            #expect(throws: (any Error).self) { try store.saveSession(archive) }

            #expect(try core.conversation(scope: inside)?.readOnly == true)

            // The chat from before it joined is written as before.
            var local = try #require(store.loadSession(id: held.id))
            #expect(!local.isReadOnlyArchive)
            #expect(!ChatSessionsManager.refusesChanges(to: local))
            local.title = "Renamed"
            local.turns.append(ChatTurnData(role: .user, content: "More", createdAt: Date()))
            #expect(throws: Never.self) { try store.saveSession(local) }
            #expect(try core.conversation(scope: heldScope)?.title == "Renamed")

            // New chats are this Mac's own.
            let fresh = chat("New")
            try store.saveSession(fresh)
            #expect(store.loadSession(id: fresh.id)?.isReadOnlyArchive == false)

            // Paired into the account again: new chats sync, and the kept one is still read-only.
            try await core.resume()
            try link([core, pc])
            try await SyncTestPairing.pair(core, into: pc, role: .member)
            try await waitUntil("the Mac joined again") { try core.userKey() == pc.userKey() }
            let later = try pc.createConversation(title: "Later", replication: .synced)
            pc.syncNow()
            try await waitUntil("a new chat syncs", timeout: 60) { try core.conversation(scope: later) != nil }
            #expect(store.loadAllMetadata().filter { $0.id == synced.id }.map(\.isReadOnlyArchive) == [true])

            try store.deleteSession(id: synced.id)
            #expect(store.loadSession(id: synced.id) == nil)
            window.cleanup()
            try await pc.close()
        }
    }

    /// An account without a device list, here one joined by its phrase alone: the Mac says so and keeps
    /// its chats when the user starts over. Nothing starts over by itself.
    @Test
    func startingOverKeepsTheChatsAndGivesANewPhrase() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            account.start()
            defer { account.dismissPhraseAfterLeaving() }
            let mac = try SyncService.shared.open()
            try await mac.resume()
            account.refresh()
            try await waitUntil("the status is read") { account.accountStatus != nil }
            #expect(!account.needsReset)
            await #expect(throws: (any Error).self) { try await account.startOver() }
            #expect(account.phraseAfterLeaving.isEmpty)

            let core = try #require(SyncService.shared.core, "sync is back on after a refusal")
            let store = SyncConversationStore.shared
            let session = ChatSessionData(
                id: UUID(), title: "Kept", createdAt: Date(timeIntervalSince1970: 1_767_225_600),
                updatedAt: Date(timeIntervalSince1970: 1_767_225_600),
                turns: [ChatTurnData(role: .user, content: "Hello", createdAt: Date(timeIntervalSince1970: 1_767_225_600))],
                agentId: Agent.defaultId)
            try store.saveSession(session)
            let entropy = Data((0..<32).map { UInt8(40 &+ $0) })
            try core.recoverAccount(phrase: MasterKeyMnemonic.mnemonic(forKey: entropy).joined(separator: " "))
            try await waitUntil("the Mac says to start over") { account.needsReset }
            #expect(account.mainDevice == nil)
            #expect(!account.isMember)
            #expect(account.card == .hidden, "no phrase to save for the account being left")
            let oldKey = core.deviceKey()
            #expect(store.loadSession(id: session.id)?.turns.count == 1)

            try await account.startOver()
            let fresh = try #require(SyncService.shared.core)
            #expect(fresh.deviceKey() != oldKey)
            #expect(try fresh.accountVersion() == 1)
            #expect(account.phraseAfterLeaving.count == 24)
            #expect(store.loadSession(id: session.id)?.turns.count == 1)
            try await waitUntil("the notice goes") { account.accountStatus?.needsReset == false }
        }
    }

    @Test
    func removedFromAVersion1AccountTheMacSaysSyncStopped() async throws {
        try await ChatHistoryTestStorage.run {
            let account = SyncAccountModel.shared
            account.start()
            let mac = try SyncService.shared.open()
            try await mac.resume()
            let pc = try Self.open("pc", platform: .windows, events: Events())
            try link([mac, pc])
            try await SyncTestPairing.pair(mac, into: pc)
            try await waitUntil("the Mac joined") { try mac.userKey() == pc.userKey() }
            // The core tells a removed device through a synced conversation.
            let notes = try pc.createConversation(title: "Notes", replication: .synced)
            pc.syncNow()
            try await waitUntil("the Mac has the PC's chat", timeout: 60) { try mac.conversation(scope: notes) != nil }
            account.refresh()
            try await waitUntil("the model reads version 1") { account.accountVersion == 1 }
            ToastManager.shared.dismissAll()
            defer { #expect(!account.isRemoved, "version 1 keeps its own screens") }

            try pc.revokeDevice(device: mac.deviceKey())
            try link([mac, pc])
            pc.syncNow()
            mac.syncNow()
            try await waitUntil("the Mac says so", timeout: 60) {
                ToastManager.shared.toasts.contains { $0.title == "This Mac was removed from your devices" }
            }
            try await Task.sleep(for: .seconds(1))
            let titles = ToastManager.shared.toasts.map(\.title)
            #expect(titles.filter { $0 == "This Mac was removed from your devices" }.count == 1)

            // The core won't sign it out with its chats, so the row is off; they stay readable.
            let status = SyncStatusModel.shared
            status.start()
            status.refresh()
            try await waitUntil("the page knows") { status.revoked }
            do {
                try await status.signOut(keepConversations: true)
                Issue.record("the core signs a removed Mac out with its chats now: turn the row on again")
            } catch {
                #expect((error as? SyncError)?.code == SyncErrorCode.deviceRevoked)
            }
            let core = try #require(SyncService.shared.core)
            #expect(try core.conversation(scope: notes)?.title == "Notes")

            // Signing out without them works, and leaves this Mac ready to pair.
            try await status.signOut(keepConversations: false)
            let fresh = try #require(SyncService.shared.core)
            #expect(try fresh.devices().contains { $0.isSelf && $0.revoked } == false)
            #expect(try fresh.conversation(scope: notes) == nil)
            try await pc.close()
        }
    }
}
