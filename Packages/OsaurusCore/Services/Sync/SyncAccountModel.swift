//
//  SyncAccountModel.swift
//  osaurus
//
//  Account version 2 on the Devices page: the account's version and this
//  Mac's role, the upgrade and its new phrase, Add a Device by grant
//  (`SyncAddDevice`), devices waiting for approval and held-back root
//  resets, leaving, and moving to a new account. `SyncStatusModel` keeps the
//  rest (devices, connections, version 1 pairing).
//

import Foundation
import OsaurusSync
import os

@MainActor
final class SyncAccountModel: ObservableObject {
    static let shared = SyncAccountModel()

    /// 1 or 2 as this Mac knows the account; nil until sync opens.
    @Published private(set) var accountVersion: UInt32?
    /// What the core reports about the account: its main device, its members and where this Mac
    /// stands. Nil until read.
    @Published private(set) var accountStatus: AccountStatus?
    /// This Mac's role on version 2; nil on version 1.
    @Published private(set) var role: DeviceRole?
    @Published private(set) var blockers: [UpgradeBlocker] = []
    /// This Mac holds the root until the user confirms they saved the phrase.
    @Published private(set) var holdsUnsavedPhrase = false
    /// The phrase on screen: right after the upgrade, or once the owner asked to see it.
    @Published private(set) var revealedPhrase: [String] = []
    @Published private(set) var isUpgrading = false
    @Published private(set) var upgradeError: String?
    /// Where this launch's upgrade took its root from, for the phrase step's wording. After a
    /// relaunch it's nil and the stored wallet link decides.
    @Published private(set) var rootSource: SyncVersion2.RootSource?
    @Published private(set) var addDevice: SyncAddDevice?
    @Published private(set) var isApproving = false
    /// The core says this Mac was removed from its version 2 account: everything it holds is
    /// read-only until it leaves.
    @Published private(set) var isRemoved = false
    @Published private(set) var isLeaving = false
    /// This Mac left while none of its other devices could hear it: they list it until one does.
    @Published private(set) var leftUnheard = false
    /// The version 2 accounts this Mac left with its chats, as the core lists them.
    @Published private(set) var leftAccounts: [LeftAccount] = []
    /// This Mac is in an account of its own, with no other device.
    @Published private(set) var isAlone = false
    /// The chats a removed device is still in, by name, after a removal that couldn't take it out of them.
    @Published private(set) var chatsNotReached: [String] = []
    /// This Mac's own recovery phrase after it left an account, until the user wrote it down.
    @Published private(set) var phraseAfterLeaving: [String] = []

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.account")
    private var observers: [NSObjectProtocol] = []
    private var offerAttempt = 0
    private var offerExpiry: Task<Void, Never>?

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            SyncService.didOpenNotification, SyncService.didReplaceIdentityNotification,
            SyncService.devicesDidChangeNotification, SyncService.didChangeConfigurationNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SyncAccountModel.shared.refresh() }
            })
        }
        observers.append(
            center.addObserver(forName: SyncService.didReceiveEventNotification, object: nil, queue: .main) { note in
                guard let event = note.userInfo?[SyncService.eventUserInfoKey] as? CoreEvent else { return }
                MainActor.assumeIsolated { SyncAccountModel.shared.handle(event) }
            })
        refresh()
    }

    // MARK: - Reading

    private struct Snapshot: Sendable {
        var version: UInt32 = 1
        var status: AccountStatus?
        var role: DeviceRole?
        var removed = false
        var blockers: [UpgradeBlocker] = []
        var holdsPhrase = false
        var left: [LeftAccount] = []
        var alone = false
    }

    var isOffered: Bool { SyncVersion2.isOffered(SyncConfigurationStore.load()) }
    var isVersion2: Bool { (accountVersion ?? 1) >= 2 }
    /// On version 2 an admin device approves waiting devices. Adding one asks the core (`startAddDevice`).
    var isAdmin: Bool { role == .admin }
    /// The account's main device as the core reports it; never worked out from `Device.role`, which
    /// more than one device can hold as an admin.
    var mainDevice: String? { accountStatus?.admin }
    /// The core reports this Mac as the account's main device.
    var isMainDevice: Bool { accountStatus?.members.contains { $0.isSelf && $0.isAdmin } == true }
    /// This Mac left its version 2 account but hasn't signed out yet: it was cut off in between.
    var hasLeft: Bool { accountStatus?.standing == .left }
    /// The core reports more than one device list for the account and can't tell which is right. No
    /// device can be added or removed until that ends.
    var inConflict: Bool { accountStatus?.inConflict == true }
    /// The account is from an earlier beta: nothing syncs and no device can be added until this Mac
    /// starts over (`startOver`).
    var needsReset: Bool { accountStatus?.needsReset == true }
    /// The list written with the recovery phrase that the user hasn't been told about: until they say it was them, it
    /// is an alarm on every start.
    var alarm: AccountCheckpoint? { accountStatus?.checkpoint.flatMap { $0.seen || $0.first ? nil : $0 } }
    /// This Mac could become the account's main device with the recovery phrase. The core has the last word.
    var canRecover: Bool {
        guard let status = accountStatus, isVersion2, !isMainDevice else { return false }
        return !status.inConflict && !status.needsReset && !status.pairingUnfinished && status.behind == nil
            && [.active, .removed].contains(status.standing)
    }
    /// Asked for from outside the Devices page, which opens it: the move, from the alarm.
    @Published var asksToMove = false

    /// A device by its key, for what the core reports about it.
    func deviceName(_ key: String) -> String {
        SyncStatusModel.shared.devices.first { $0.id == key }?.name
            ?? accountStatus?.members.first { $0.device == key }?.name
            ?? L("an unknown device")
    }

    /// The user says they made that device the main one. A newer list isn't covered: it shows next.
    func acknowledge(_ checkpoint: AccountCheckpoint) {
        guard let core = SyncService.shared.core else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try core.dismissCheckpoint(id: checkpoint.id) }.value
            } catch {
                Self.log.notice("dismissing a recovery alert: \(error.syncLogDetail, privacy: .public)")
            }
            refresh()
        }
    }

    /// This Mac is in the account, and another device is the main one.
    var isMember: Bool { SyncVersion2.isMember(accountStatus) }

    var card: SyncVersion2.Card {
        let status = SyncStatusModel.shared
        return SyncVersion2.card(
            offered: isOffered, isOpen: status.isOpen, revoked: status.revoked, needsReset: needsReset,
            accountVersion: accountVersion, blockers: blockers,
            holdsUnsavedPhrase: holdsUnsavedPhrase, revealed: revealedPhrase,
            leftAccount: !leftAccounts.isEmpty, isAlone: isAlone)
    }

    func refresh() {
        guard let core = SyncService.shared.core else {
            accountVersion = nil
            accountStatus = nil
            role = nil
            isRemoved = false
            blockers = []
            holdsUnsavedPhrase = false
            leftAccounts = []
            isAlone = false
            return
        }
        let offered = isOffered
        Task {
            let snapshot = await Task.detached(priority: .utility) { Self.read(core, offered: offered) }.value
            guard SyncService.shared.core === core else { return }
            self.accountVersion = snapshot.version
            if self.accountStatus != snapshot.status { self.accountStatus = snapshot.status }
            self.role = snapshot.role
            let removed = snapshot.removed && !self.isLeaving
            if self.isRemoved != removed { self.isRemoved = removed }
            self.blockers = snapshot.blockers
            if self.leftAccounts != snapshot.left { self.leftAccounts = snapshot.left }
            if self.isAlone != snapshot.alone { self.isAlone = snapshot.alone }
            self.holdsUnsavedPhrase = snapshot.holdsPhrase
            if !snapshot.holdsPhrase { self.revealedPhrase = [] }
        }
    }

    /// Off the main actor: every call waits on the core's lock.
    nonisolated private static func read(_ core: SyncCore, offered: Bool) -> Snapshot {
        var snapshot = Snapshot()
        snapshot.version = (try? core.accountVersion()) ?? 1
        snapshot.status = try? core.accountStatus()
        snapshot.left = (try? core.leftAccounts()) ?? []
        snapshot.alone = (try? core.devices())?.contains { !$0.isSelf && !$0.revoked } == false
        if snapshot.version >= 2 {
            let me = (try? core.devices())?.first(where: \.isSelf)
            snapshot.role = me?.role
            snapshot.removed = me?.revoked == true
            // On version 2 the phrase is there only while this Mac holds the root unconfirmed.
            snapshot.holdsPhrase = !((try? core.recoveryPhrase()) ?? []).isEmpty
        } else if offered {
            snapshot.blockers = (try? core.upgradeBlockers()) ?? []
        }
        return snapshot
    }

    private func handle(_ event: CoreEvent) {
        switch event {
        case .pairingApproval, .pairingFailed, .pairingOfferClosed, .paired:
            guard var flow = addDevice else { break }
            flow.apply(event) { SyncService.shared.deviceName(forKey: $0) }
            addDevice = flow
            if !flow.isOfferOpen { offerExpiry?.cancel() }
        case let .accountConflictChanged(inConflict) where inConflict:
            ToastManager.shared.warning(
                L("Your devices don't agree on your account"),
                message: L("There is more than one list of the devices in it. Your chats are safe. Open Devices to see the lists."))
        // Leaving revokes this Mac itself, which is no removal.
        case .selfRevoked where !isLeaving:
            // Either version: the core stops syncing and keeps every chat, read-only.
            ToastManager.shared.warning(
                L("This Mac was removed from your devices"),
                message: isVersion2
                    ? L("Its chats are still here to read. Open Devices to leave the account.")
                    : L("Your chats stay on this Mac to read, but they no longer sync. Open Devices to see how to bring it back."))
        default:
            break
        }
        switch event {
        case .identityChanged, .devicesChanged, .deviceAdded, .peerRevoked, .selfRevoked,
            .accountStatusChanged, .accountConflictChanged:
            refresh()
        default:
            break
        }
    }

    /// Reads the version (and this Mac's role) when a dialog opens, not from the last refresh.
    func currentVersion() async -> UInt32 {
        guard let core = SyncService.shared.core else { return 1 }
        let (version, role) = await Task.detached(priority: .userInitiated) { () -> (UInt32, DeviceRole?) in
            let version = (try? core.accountVersion()) ?? 1
            guard version >= 2 else { return (version, nil) }
            return (version, (try? core.devices())?.first(where: \.isSelf)?.role)
        }.value
        accountVersion = version
        self.role = role
        return version
    }

    // MARK: - Upgrade

    /// One owner check (reading the wallet's master key is one), then the upgrade, then the new
    /// phrase on screen. Not undone: the account is version 2 from here on for every device.
    func upgrade() {
        guard !isUpgrading, let core = SyncService.shared.core else { return }
        isUpgrading = true
        upgradeError = nil
        Task {
            defer { isUpgrading = false }
            do {
                var (entropy, source) = try await SyncVersion2.rootEntropy(for: core, masterKey: Self.readWalletMasterKey)
                defer { entropy.zeroOut() }
                if source == .random {
                    guard await CredentialReveal.confirmOwner(reason: L("upgrade your Osaurus sync account")) else { return }
                }
                let root = entropy
                let words = try await Task.detached(priority: .userInitiated) { () throws -> [String] in
                    // A device left out is cut off, so every one goes in.
                    let devices = try core.upgradeCandidates().map(\.device)
                    let rotation = try core.upgradeAccount(rootEntropy: root, devices: devices)
                    Self.log.notice("account upgraded to version 2, \(rotation.rotated.count, privacy: .public) conversations rotated")
                    return try core.recoveryPhrase()
                }.value
                switch source {
                case .wallet: SyncWalletLink.record(userKey: try core.userKey())
                case .random: SyncWalletLink.clear()
                }
                rootSource = source
                revealedPhrase = words
                holdsUnsavedPhrase = !words.isEmpty
                accountVersion = 2
                // The phrase from before the new account opens nothing now.
                dismissPhraseAfterLeaving()
                SyncStatusModel.shared.refresh()
                refresh()
            } catch {
                Self.log.error("upgrade failed: \(error.syncLogDetail, privacy: .public)")
                upgradeError = SyncVersion2.upgradeFailureMessage(error)
                refresh()
            }
        }
    }

    /// The wallet master key, read once with Touch ID, or nil when this Mac has no wallet. A
    /// cancelled prompt throws, so the upgrade never quietly falls back to a random root.
    private static func readWalletMasterKey() async throws -> Data? {
        guard OsaurusIdentity.exists() else { return nil }
        return try await Task.detached(priority: .userInitiated) {
            try MasterKey.getPrivateKey(context: OsaurusIdentityContext.biometric())
        }.value
    }

    /// After a relaunch the phrase waits behind the owner check, as the version 1 phrase does.
    func revealPhrase() {
        guard holdsUnsavedPhrase, let core = SyncService.shared.core else { return }
        SyncAccountActions.asOwner(L("show your new recovery phrase")) {
            Task {
                let words = await Task.detached(priority: .userInitiated) { (try? core.recoveryPhrase()) ?? [] }.value
                SyncAccountModel.shared.revealedPhrase = words
            }
        }
    }

    /// The user said they wrote the phrase down: this Mac stops holding the root.
    func confirmPhraseSaved() {
        guard let core = SyncService.shared.core else { return }
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try core.confirmPhraseSaved() }.value
                revealedPhrase = []
                holdsUnsavedPhrase = false
                rootSource = nil
            } catch {
                upgradeError = error.syncUserMessage
            }
            refresh()
        }
    }

    func dismissUpgradeError() { upgradeError = nil }

    // MARK: - Removing

    /// Names the chats `remove` came back with, which a removed device is still in.
    func removalLeft(_ scopes: [String]) {
        chatsNotReached = scopes.map { SyncVersion2.chatName($0, core: SyncService.shared.core) }
    }

    func dismissChatsNotReached() { chatsNotReached = [] }

    /// Takes a device out by its key: one the account's list doesn't have, or has again (`accountStatus`).
    func remove(key: String) async throws {
        guard let core = SyncService.shared.core else { return }
        let left = try await Task.detached(priority: .userInitiated) { () -> [String] in
            let left = try core.removeDevices(devices: [key])
            core.syncNow()
            return left
        }.value
        removalLeft(left)
        SyncStatusModel.shared.refresh()
        refresh()
    }

    /// Takes a removal the account's list never saw off the notices, on this Mac and for good.
    func dismiss(_ removal: UnseenRemoval) {
        guard let core = SyncService.shared.core else { return }
        Task {
            try? await Task.detached(priority: .userInitiated) { try core.dismissUnseenRemoval(id: removal.id) }.value
            refresh()
        }
    }

    // MARK: - Leaving, and starting over

    /// How long leaving waits for another of the account's devices to hear of it.
    nonisolated static let leaveWait: Duration = .seconds(10)

    /// Leaves the version 2 account on the user's say-so and keeps the chats. The account is told first,
    /// and gets `wait` to hear it; if no device was in reach, this Mac goes on telling it afterwards.
    /// The core refuses it on the main device of an account with other devices.
    func leaveAccount(wait: Duration = SyncAccountModel.leaveWait) async throws {
        guard let core = SyncService.shared.core else { return }
        var heard = true
        try await leave {
            heard = try await Self.tellTheOthers(core, wait: wait)
            try await SyncStatusModel.shared.signOut(keepConversations: true)
        }
        leftUnheard = !heard
    }

    /// Whether another device has the leave before `wait` is over.
    nonisolated private static func tellTheOthers(_ core: SyncCore, wait: Duration) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            let left = try core.leaveAccount()
            log.notice("left the account in \(left, privacy: .public) conversations")
            core.syncNow()
            let deadline = ContinuousClock.now + wait
            while try core.leavePending() > 0 {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .milliseconds(250))
            }
            return true
        }.value
    }

    /// Moves this Mac out of its version 2 account to a new identity in no account, keeping its chats: those
    /// that synced stay read-only until they're moved into a new account. The old account isn't told and goes
    /// on listing this Mac. Throws `mainDeviceCantLeave`, with nothing changed, where the user has to agree to
    /// leave the account without its main device: ask, then call it again with `withoutMain`.
    func moveToNewAccount(withoutMain: Bool) async throws {
        try await leave { try await SyncStatusModel.shared.moveToNewAccount(withoutMain: withoutMain) }
    }

    /// Leaves the account this Mac was removed from and keeps its chats, read-only except some
    /// that never synced (docs/SYNC.md). This Mac is then a new device in no account, with
    /// its own recovery phrase to write down. Nothing is sent to the old account.
    func leaveAfterRemoval() async throws {
        try await leave { try await SyncStatusModel.shared.signOut(keepConversations: true) }
    }

    /// Starts this Mac over in no account, keeping its chats. Only on the user's say-so, on each device
    /// by itself; the core refuses it when there is nothing to start over from.
    func startOver() async throws {
        try await leave { try await SyncStatusModel.shared.startOver() }
    }

    /// The old chats of a version 2 account, opened with its phrase (`SyncWayBack.PhraseResult.opensOldChats`).
    func openOldChats(phrase: String) async throws {
        try await leave { try await SyncStatusModel.shared.openOldChats(phrase: phrase) }
    }

    private func leave(_ action: @MainActor () async throws -> Void) async throws {
        guard !isLeaving else { return }
        isLeaving = true
        defer {
            isLeaving = false
            refresh()
        }
        try await action()
        SyncWalletLink.clear()
        isRemoved = false
        if let core = SyncService.shared.core {
            // This Mac has left either way; without the words here they're in Developer Tools → Sync.
            phraseAfterLeaving =
                await Task.detached(priority: .userInitiated) { (try? core.recoveryPhrase()) ?? [] }.value
        }
        chatsNotReached = []
    }

    func dismissPhraseAfterLeaving() {
        phraseAfterLeaving = []
        leftUnheard = false
    }

    // MARK: - Add a Device

    func startAddDevice() {
        guard let core = SyncService.shared.core else { return }
        offerAttempt += 1
        let attempt = offerAttempt
        offerExpiry?.cancel()
        addDevice = SyncAddDevice()
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try core.pairingOffer(ttlMs: SyncAddDevice.offerTTLMs) }
            }.value
            guard attempt == offerAttempt, var flow = addDevice, flow.screen == .preparing else { return }
            switch result {
            case let .success(offer):
                flow.offerReady(offer)
                addDevice = flow
                watchExpiry()
            case let .failure(error):
                Self.log.error("pairing offer failed: \(error.syncLogDetail, privacy: .public)")
                flow.offerFailed(error)
                addDevice = flow
            }
        }
    }

    private func watchExpiry() {
        guard case let .offer(offer) = addDevice?.screen else { return }
        let attempt = offerAttempt
        offerExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, offer.expiresAt.timeIntervalSinceNow) + 1))
            guard !Task.isCancelled, let self, attempt == self.offerAttempt, var flow = self.addDevice else { return }
            flow.offerTimedOut()
            self.addDevice = flow
        }
    }

    /// Closes the window: whatever offer is open closes with it.
    func endAddDevice() {
        offerAttempt += 1
        offerExpiry?.cancel()
        if addDevice?.isOfferOpen == true { SyncService.shared.core?.cancelPairing() }
        addDevice = nil
    }

    func setApprovalDigits(_ digits: String) { addDevice?.setDigits(digits) }

    func approve() {
        guard case let .approval(approval)? = addDevice?.screen, !isApproving,
            let core = SyncService.shared.core
        else { return }
        isApproving = true
        let digits = approval.enterDigits ? approval.digits : nil
        Task {
            defer { isApproving = false }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try core.approvePairing(device: approval.device, digits: digits, role: .member) }
            }.value
            guard case .approval? = addDevice?.screen else { return }
            switch result {
            case .success: addDevice?.approved()
            case let .failure(error):
                Self.log.notice("approving a pairing failed: \(error.syncLogDetail, privacy: .public)")
                addDevice?.approveFailed(error)
            }
        }
    }

    func decline() {
        guard case let .approval(approval)? = addDevice?.screen, let core = SyncService.shared.core else { return }
        offerExpiry?.cancel()
        addDevice?.declined()
        Task.detached(priority: .userInitiated) { try? core.rejectPairing(device: approval.device) }
    }
}
