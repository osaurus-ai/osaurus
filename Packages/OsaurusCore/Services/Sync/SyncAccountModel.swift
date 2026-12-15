//
//  SyncAccountModel.swift
//  osaurus
//
//  Account version 2 on the Devices page: the account's version and this
//  Mac's role, the upgrade and its new phrase, Add a Device by grant
//  (`SyncAddDevice`), devices waiting for approval, held-back root resets,
//  and the notice after this Mac was removed. `SyncStatusModel` keeps the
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
    @Published private(set) var pendingDevices: [PendingDevice] = []
    @Published private(set) var pendingRootResets: [PendingRootReset] = []
    @Published private(set) var addDevice: SyncAddDevice?
    @Published private(set) var isApproving = false
    @Published private(set) var removedFromAccount = SyncRemovedNotice.isShown

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.account")
    private var observers: [NSObjectProtocol] = []
    private var offerAttempt = 0
    private var offerExpiry: Task<Void, Never>?
    /// The core `accountVersion` was read from.
    private weak var versionCore: SyncCore?
    /// One removal sends `selfRevoked`, and on version 2 `wiped` too: one notice for both.
    private var removalAnnounced = false
    /// The version last read from an open core. Unlike `accountVersion` it outlives the core closing,
    /// as it does while a removed Mac reopens, so the removal notice goes by it.
    private var knownVersion: UInt32 = 1

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            SyncService.didOpenNotification, SyncService.didReplaceIdentityNotification,
            SyncService.devicesDidChangeNotification, SyncService.didChangeConfigurationNotification,
            SyncRemovedNotice.didChangeNotification,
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
        var role: DeviceRole?
        var blockers: [UpgradeBlocker] = []
        var holdsPhrase = false
        var pending: [PendingDevice] = []
        var resets: [PendingRootReset] = []
    }

    var isOffered: Bool { SyncVersion2.isOffered(SyncConfigurationStore.load()) }
    var isVersion2: Bool { (accountVersion ?? 1) >= 2 }
    /// On version 2 only an admin device adds or approves devices.
    var isAdmin: Bool { role == .admin }

    var card: SyncVersion2.Card {
        let status = SyncStatusModel.shared
        return SyncVersion2.card(
            offered: isOffered, isOpen: status.isOpen, revoked: status.revoked,
            accountVersion: accountVersion, blockers: blockers,
            holdsUnsavedPhrase: holdsUnsavedPhrase, revealed: revealedPhrase)
    }

    func refresh() {
        removedFromAccount = SyncRemovedNotice.isShown
        guard let core = SyncService.shared.core else {
            accountVersion = nil
            role = nil
            blockers = []
            holdsUnsavedPhrase = false
            pendingDevices = []
            pendingRootResets = []
            return
        }
        let offered = isOffered
        Task {
            let snapshot = await Task.detached(priority: .utility) { Self.read(core, offered: offered) }.value
            guard SyncService.shared.core === core, !self.readsAsRemoved(snapshot.version, core: core) else { return }
            self.versionCore = core
            self.accountVersion = snapshot.version
            self.knownVersion = snapshot.version
            self.role = snapshot.role
            self.blockers = snapshot.blockers
            self.holdsUnsavedPhrase = snapshot.holdsPhrase
            if !snapshot.holdsPhrase { self.revealedPhrase = [] }
            self.pendingDevices = snapshot.pending
            self.pendingRootResets = snapshot.resets
        }
    }

    /// Off the main actor: every call waits on the core's lock.
    nonisolated private static func read(_ core: SyncCore, offered: Bool) -> Snapshot {
        var snapshot = Snapshot()
        snapshot.version = (try? core.accountVersion()) ?? 1
        if snapshot.version >= 2 {
            snapshot.role = (try? core.devices())?.first(where: \.isSelf)?.role
            // On version 2 the phrase is there only while this Mac holds the root unconfirmed.
            snapshot.holdsPhrase = !((try? core.recoveryPhrase()) ?? []).isEmpty
            snapshot.pending = (try? core.pendingDevices()) ?? []
            snapshot.resets = (try? core.pendingRootResets()) ?? []
        } else if offered {
            snapshot.blockers = (try? core.upgradeBlockers()) ?? []
        }
        return snapshot
    }

    /// On version 2 the core wipes this Mac before it says it was removed, and reads version 1 from
    /// then until it reopens. Until then the version known before stands: it picks the notice.
    private func readsAsRemoved(_ version: UInt32, core: SyncCore) -> Bool {
        versionCore === core && isVersion2 && version < 2
    }

    private func handle(_ event: CoreEvent) {
        switch event {
        case .pairingApproval, .pairingFailed, .pairingOfferClosed, .paired:
            if case .paired = event {
                removalAnnounced = false
                if removedFromAccount { dismissRemovedNotice() }
            }
            guard var flow = addDevice else { break }
            flow.apply(event) { SyncService.shared.deviceName(forKey: $0) }
            addDevice = flow
            if !flow.isOfferOpen { offerExpiry?.cancel() }
        case let .devicePending(_, name, _, recovery, untilMs):
            let until = Date(timeIntervalSince1970: Double(untilMs) / 1000)
            let when = until.formatted(date: .abbreviated, time: .shortened)
            ToastManager.shared.warning(
                recovery ? L("A device recovered your account") : L("A device is waiting for approval"),
                message: String(
                    format: L("%@ gets your chats on %@ unless you remove it. If it's yours, allow it on the Devices page."),
                    name, when))
        case let .rootResetPending(_, revoke, _, _):
            ToastManager.shared.warning(
                L("Someone used your recovery phrase"),
                message: String(
                    format: L("A device asked to remove %lld of your devices with your recovery phrase. Check the Devices page."),
                    revoke.count))
        case .selfRevoked:
            announceRemoval(wiped: false)
        case .wiped:
            announceRemoval(wiped: true)
        default:
            break
        }
        switch event {
        case .identityChanged, .devicesChanged, .devicePending, .rootResetPending, .deviceAdded, .peerRevoked, .wiped:
            refresh()
        default:
            break
        }
    }

    /// Removed from a version 2 account, the core has already wiped this Mac when either event
    /// arrives, so the notice goes by the version known before (`readsAsRemoved`, `knownVersion`).
    private func announceRemoval(wiped: Bool) {
        guard !removalAnnounced else { return }
        removalAnnounced = true
        if knownVersion >= 2 || wiped {
            removedFromAccount = true
            SyncRemovedNotice.record()
            ToastManager.shared.warning(
                L("This Mac was removed from your Osaurus account"),
                message: L("Its synced chats were erased from this Mac. Chats that were only on this Mac are still here."))
        } else {
            ToastManager.shared.warning(
                L("This Mac was removed from your devices"),
                message: L("Your chats stay on this Mac, but they no longer sync. Sign out in Developer Tools → Sync to add it again."))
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
        guard !readsAsRemoved(version, core: core) else { return accountVersion ?? version }
        versionCore = core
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
                var masterKey = try await Self.readWalletMasterKey()
                defer { masterKey?.zeroOut() }
                if masterKey == nil {
                    guard await CredentialReveal.confirmOwner(reason: L("upgrade your Osaurus sync account")) else { return }
                }
                var (entropy, source) = try SyncVersion2.rootEntropy(masterKey: masterKey)
                defer { entropy.zeroOut() }
                let root = entropy
                let words = try await Task.detached(priority: .userInitiated) { () throws -> [String] in
                    let rotation = try core.upgradeAccount(rootEntropy: root)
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

    /// From an admin device: a new root the core makes, so the wallet no longer derives it.
    /// The new phrase waits on the Devices page until the user says they saved it.
    func changePhrase(oldPhrase: String) async throws {
        guard let core = SyncService.shared.core else { return }
        let words = oldPhrase.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        let phrase = try await Task.detached(priority: .userInitiated) { () throws -> [String] in
            _ = try core.rotateRoot(oldPhrase: words)
            return try core.recoveryPhrase()
        }.value
        SyncWalletLink.clear()
        rootSource = .random
        revealedPhrase = phrase
        holdsUnsavedPhrase = !phrase.isEmpty
        SyncStatusModel.shared.refresh()
        refresh()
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

    func setApprovalRole(_ role: DeviceRole) { addDevice?.setRole(role) }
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
                Result { try core.approvePairing(device: approval.device, digits: digits, role: approval.role) }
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

    // MARK: - Pending devices and root resets

    /// Lets a waiting device in now instead of at its `untilMs`.
    func approveDevice(_ device: String) async throws {
        guard let core = SyncService.shared.core else { return }
        _ = try await Task.detached(priority: .userInitiated) { try core.approveDevice(device: device) }.value
        refresh()
        SyncStatusModel.shared.refresh()
    }

    /// Publishes a held-back root reset now. Only on the user's say-so: it removes devices.
    func confirmRootReset(_ hash: String) async throws {
        guard let core = SyncService.shared.core else { return }
        try await Task.detached(priority: .userInitiated) { try core.confirmRootReset(hash: hash) }.value
        refresh()
        SyncStatusModel.shared.refresh()
    }

    func pendingDevice(for device: Device) -> PendingDevice? {
        pendingDevices.first { $0.device == device.id }
    }

    func dismissRemovedNotice() {
        SyncRemovedNotice.dismiss()
        removedFromAccount = false
        removalAnnounced = false
    }
}

/// "This Mac was removed from your Osaurus account": kept until dismissed, across relaunches, since
/// the removal can land while nobody is looking.
enum SyncRemovedNotice {
    static let defaultsKey = "sync.removedFromAccount"
    static let didChangeNotification = Notification.Name("SyncRemovedNotice.didChange")

    static var isShown: Bool { UserDefaults.standard.bool(forKey: defaultsKey) }

    /// From the core's listener thread.
    static func record() {
        UserDefaults.standard.set(true, forKey: defaultsKey)
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChangeNotification, object: nil) }
    }

    static func dismiss() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}
