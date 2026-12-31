//
//  SyncStatusModel.swift
//  osaurus
//
//  What the Devices page and Developer Tools → Sync show, and the account
//  actions they run: pairing, devices, the recovery phrase, network settings
//  and sign-out. Core events that need the user's attention become toasts here.
//

import AppKit
import Foundation
import OsaurusSync
import os

@MainActor
final class SyncStatusModel: ObservableObject {
    static let shared = SyncStatusModel()

    enum Pairing: Equatable {
        case idle
        case offering(PairingOffer)
        case joining
        case confirming(PairingConfirmation)
        case paired(deviceName: String)
        case failed(String)
        /// The code shown ran out of time with no device using it; an open sheet makes a new one.
        case expired
    }

    /// Both devices show the same number before the account is handed over.
    struct PairingConfirmation: Equatable {
        let device: String
        let name: String
        let code: String
        /// The offer this Mac showed; nil when this Mac is the one joining.
        let offer: PairingOffer?
        var confirmed = false
        /// Joining a version 2 account: the other device shows no number. Its user types this one.
        var otherTypesCode = false
    }

    var isConfirmingPairing: Bool {
        if case .confirming = pairing { return true }
        return false
    }

    @Published private(set) var isOpen = false
    @Published private(set) var openError: String?
    /// `openError` goes away with an update of Osaurus.
    @Published private(set) var openNeedsUpdate = false
    /// Devices that don't fully sync with this version, or it with them, since the app started (`SyncUpdateNotice`).
    @Published private(set) var mismatchedDevices: [String] = []
    private var mismatchNotice: Task<Void, Never>?
    @Published private(set) var configuration = SyncConfigurationStore.load()
    /// Who may steer this Mac (`SyncControlList`).
    @Published private(set) var controlList = SyncControlStore.load() ?? SyncControlList()
    @Published private(set) var devices: [Device] = []
    @Published private(set) var peers: [PeerConnection] = []
    @Published private(set) var relays: [RelayState] = []
    @Published private(set) var pendingMessages = 0
    /// Synced chats whose older messages haven't all arrived yet.
    @Published private(set) var chatsDownloading = 0
    /// Older messages wait while the network is metered or in Low Data
    /// Mode, or Low Power Mode is on.
    @Published private(set) var historyPaused = false
    /// Same Network has found none of the user's other devices for a while.
    @Published private(set) var suggestAnywhere = false
    /// Whether macOS lets Osaurus reach the local network (`LocalNetworkAccess`).
    @Published private(set) var localNetwork: LocalNetworkAccess.Status = .unknown
    @Published private(set) var storage: StorageUsage?
    @Published private(set) var recoveryAvailable = false
    /// Databases set aside when the key store lost their key, that no phrase entered here has
    /// been tried on and the user hasn't dismissed (`lockedDatabases()`).
    @Published private(set) var waitingDatabases: [LockedDatabase] = []
    @Published private(set) var revoked = false
    /// What a signed-out Mac says about coming back; only of use while `revoked`.
    @Published private(set) var wayBack: SyncWayBack.Stage = .untried
    @Published private(set) var pairing: Pairing = .idle

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.status")
    private static let pairingTTL: UInt64 = 5 * 60_000
    private var observers: [NSObjectProtocol] = []
    private var watchers = 0
    private var poll: Task<Void, Never>?
    private var pairingExpiry: Task<Void, Never>?
    /// Bumped by every `startPairing` and anything that ends pairing, so an offer the core
    /// returns late (after a cancel, a join or a newer request) isn't shown.
    private var pairingAttempt = 0
    /// The link being joined is a version 2 account's (`osaurus-pair:4:`).
    private var joiningByGrant = false
    private var unreachableSince: Date?
    private var localNetworkCheck: Task<Void, Never>?
    private var localNetworkCheckedAt: Date?

    /// How long Same Network finds nobody before suggesting Anywhere.
    static let anywhereHintDelay: TimeInterval = 30
    /// While a page shows sync and access isn't known to be allowed, how often to ask again: the
    /// user may be switching it on in System Settings.
    static let localNetworkRecheckInterval: TimeInterval = 5

    private init() {}

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            SyncService.didOpenNotification, SyncService.didReplaceIdentityNotification,
            SyncService.devicesDidChangeNotification, SyncControlStore.didChangeNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SyncStatusModel.shared.refresh() }
            })
        }
        observers.append(
            center.addObserver(forName: SyncService.didReceiveEventNotification, object: nil, queue: .main) { note in
                guard let event = note.userInfo?[SyncService.eventUserInfoKey] as? CoreEvent else { return }
                MainActor.assumeIsolated { SyncStatusModel.shared.handle(event) }
            }
        )
        observers.append(
            center.addObserver(forName: SyncService.didOpenNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SyncStatusModel.shared.checkLocalNetwork() }
            }
        )
        refresh()
        checkLocalNetwork()
    }

    /// Keeps the connection details current while a view shows them.
    func beginWatching() {
        watchers += 1
        guard poll == nil else { return }
        refresh()
        checkLocalNetwork()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self else { return }
                self.refresh()
                if self.localNetwork != .allowed,
                    Date().timeIntervalSince(self.localNetworkCheckedAt ?? .distantPast)
                        >= Self.localNetworkRecheckInterval
                {
                    self.checkLocalNetwork()
                }
            }
        }
    }

    /// Asks macOS whether Osaurus may reach the local network, unless a check is under way. Never
    /// under tests: the probe advertises on the real network.
    func checkLocalNetwork() {
        guard localNetworkCheck == nil, !RuntimeEnvironment.isUnderTests, configuration.networkEnabled else { return }
        localNetworkCheck = Task { [weak self] in
            let status = await LocalNetworkAccess.check()
            guard let self else { return }
            self.localNetworkCheck = nil
            self.localNetworkCheckedAt = Date()
            // No answer in time says nothing new: keep what an earlier check found.
            if status != .unknown { self.localNetwork = status }
            self.updateAnywhereHint(now: Date())
        }
    }

    /// What the pages say about Local Network access.
    enum LocalNetworkNotice: Equatable {
        case none
        /// Same Network can't find anything: macOS blocks it.
        case sameNetworkBlocked
        /// Anywhere still syncs, through Osaurus servers rather than directly.
        case connectingThroughServers
    }

    nonisolated static func localNetworkNotice(
        configuration: SyncConfiguration, access: LocalNetworkAccess.Status
    ) -> LocalNetworkNotice {
        guard configuration.networkEnabled, access == .denied else { return .none }
        switch configuration.networkMode {
        case .localNetworkOnly: return .sameNetworkBlocked
        case .anywhere: return .connectingThroughServers
        }
    }

    var localNetworkNotice: LocalNetworkNotice {
        Self.localNetworkNotice(configuration: configuration, access: localNetwork)
    }

    static let localNetworkSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    func openLocalNetworkSettings() {
        NSWorkspace.shared.open(Self.localNetworkSettingsURL)
    }

    func endWatching() {
        watchers = max(0, watchers - 1)
        guard watchers == 0 else { return }
        poll?.cancel()
        poll = nil
    }

    /// Keeps `devicesStatus` current for the rail's Devices button: devices
    /// and connections only, on a slow clock. The page's `beginWatching`
    /// polls everything faster while it is open.
    func beginSummaryWatching() {
        summaryWatchers += 1
        guard summaryPoll == nil else { return }
        start()
        summaryPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.summaryInterval)
                guard let self else { return }
                if self.poll == nil { self.refresh(includeStorage: false) }
            }
        }
    }

    func endSummaryWatching() {
        summaryWatchers = max(0, summaryWatchers - 1)
        guard summaryWatchers == 0 else { return }
        summaryPoll?.cancel()
        summaryPoll = nil
    }

    private var summaryWatchers = 0
    private var summaryPoll: Task<Void, Never>?
    static let summaryInterval: Duration = .seconds(15)

    // MARK: - Reading

    private struct Snapshot: Sendable {
        var devices: [Device] = []
        var diagnostics: Diagnostics?
        var storage: StorageUsage?
        var recoveryAvailable = false
        var waitingDatabases: [LockedDatabase] = []
    }

    /// `includeStorage` false skips the storage query, which reads the
    /// database's size: the rail's summary doesn't show it.
    func refresh(includeStorage: Bool = true) {
        let service = SyncService.shared
        configuration = SyncConfigurationStore.load()
        controlList = SyncControlStore.load() ?? SyncControlList()
        guard let core = service.core else {
            isOpen = false
            openError = service.lastOpenErrorMessage
            openNeedsUpdate = service.openNeedsUpdate
            devices = []
            peers = []
            relays = []
            pendingMessages = 0
            chatsDownloading = 0
            historyPaused = false
            suggestAnywhere = false
            storage = nil
            return
        }
        Task {
            let snapshot = await Task.detached(priority: .utility) {
                Snapshot(
                    devices: (try? core.devices()) ?? [],
                    diagnostics: core.diagnostics(),
                    storage: includeStorage ? try? core.storageUsage() : nil,
                    recoveryAvailable: (try? core.recoveryAvailable()) ?? false,
                    waitingDatabases: ((try? core.lockedDatabases()) ?? []).filter { !$0.phraseTried }
                )
            }.value
            guard SyncService.shared.core === core else { return }
            self.isOpen = true
            self.openError = nil
            self.openNeedsUpdate = false
            self.devices = Self.ordered(snapshot.devices)
            self.peers = snapshot.diagnostics?.peers ?? []
            self.relays = snapshot.diagnostics?.homeRelays ?? []
            self.pendingMessages = Int(snapshot.diagnostics?.scopes.reduce(0) { $0 + $1.pendingOutbox } ?? 0)
            self.chatsDownloading = snapshot.diagnostics?.scopes.filter { !$0.backfillComplete }.count ?? 0
            self.historyPaused = snapshot.diagnostics?.backfillPaused ?? false
            if includeStorage { self.storage = snapshot.storage }
            self.recoveryAvailable = snapshot.recoveryAvailable
            self.waitingDatabases = snapshot.waitingDatabases
            if !snapshot.waitingDatabases.isEmpty {
                CrashReportingService.recordSyncStoreProblem(.setAside(count: snapshot.waitingDatabases.count))
            }
            self.revoked = snapshot.devices.contains { $0.isSelf && $0.revoked }
            if !self.revoked { self.wayBack = .untried }
            self.updateAnywhereHint(now: Date())
        }
    }

    private func updateAnywhereHint(now: Date) {
        let hint = Self.anywhereHint(
            configuration: configuration,
            otherDevices: otherDeviceCount,
            connected: connectedDeviceCount,
            unreachableSince: unreachableSince,
            now: now
        )
        unreachableSince = hint.unreachableSince
        // The Local Network notice names the cause and offers Anywhere itself.
        suggestAnywhere = hint.suggest && localNetworkNotice == .none
    }

    /// Same Network with other devices and none connected starts a clock;
    /// the hint shows once it has run for `anywhereHintDelay`.
    static func anywhereHint(
        configuration: SyncConfiguration,
        otherDevices: Int,
        connected: Int,
        unreachableSince: Date?,
        now: Date
    ) -> (suggest: Bool, unreachableSince: Date?) {
        let stranded =
            configuration.networkEnabled && configuration.networkMode == .localNetworkOnly
            && otherDevices > 0 && connected == 0
        guard stranded else { return (false, nil) }
        let since = unreachableSince ?? now
        return (now.timeIntervalSince(since) >= anywhereHintDelay, since)
    }

    func isRelayed(_ device: Device) -> Bool {
        peers.contains { $0.device == device.id && $0.connected && $0.relayed }
    }

    /// This Mac first, then the rest by most recently seen; revoked last.
    private static func ordered(_ devices: [Device]) -> [Device] {
        devices.sorted { a, b in
            if a.isSelf != b.isSelf { return a.isSelf }
            if a.revoked != b.revoked { return !a.revoked }
            return (a.lastSeenMs ?? 0) > (b.lastSeenMs ?? 0)
        }
    }

    var deviceName: String {
        devices.first(where: \.isSelf)?.name ?? SyncService.deviceName
    }

    func isConnected(_ device: Device) -> Bool {
        isConnected(deviceId: device.id)
    }

    func isConnected(deviceId: String) -> Bool {
        peers.contains { $0.device == deviceId && $0.connected }
    }

    /// Devices waiting for approval don't sync yet, so neither count includes them.
    var connectedDeviceCount: Int {
        devices.filter { !$0.isSelf && !$0.revoked && isConnected($0) }.count
    }

    var otherDeviceCount: Int {
        devices.filter { !$0.isSelf && !$0.revoked }.count
    }

    /// Whether chats are crossing to `device` right now.
    func isSyncing(_ device: Device) -> Bool {
        peers.contains { $0.device == device.id && $0.connected && $0.syncing }
    }

    /// Chats are crossing to a connected device, or waiting to.
    var isSyncingNow: Bool {
        guard connectedDeviceCount > 0 else { return false }
        return peers.contains { $0.connected && $0.syncing } || pendingMessages > 0
    }

    /// How sync is doing, in one word: the rail's Devices dot and the Devices
    /// page's status line.
    enum DevicesStatus: Equatable {
        /// Sync isn't running, this Mac was removed, or a recovery phrase is needed.
        case attention
        /// Sync is still opening.
        case starting
        /// Sync Chats is off.
        case off
        /// No other device in the account.
        case noDevices
        /// Other devices, none connected.
        case waiting
        case syncing
        case upToDate
    }

    var devicesStatus: DevicesStatus {
        Self.devicesStatus(
            isOpen: isOpen,
            hasOpenError: openError != nil,
            revoked: revoked,
            recoveryAvailable: recoveryAvailable,
            networkEnabled: configuration.networkEnabled,
            otherDevices: otherDeviceCount,
            connected: connectedDeviceCount,
            syncing: isSyncingNow
        )
    }

    static func devicesStatus(
        isOpen: Bool,
        hasOpenError: Bool,
        revoked: Bool,
        recoveryAvailable: Bool,
        networkEnabled: Bool,
        otherDevices: Int,
        connected: Int,
        syncing: Bool
    ) -> DevicesStatus {
        if hasOpenError || revoked || recoveryAvailable { return .attention }
        if !isOpen { return .starting }
        if !networkEnabled { return .off }
        if otherDevices == 0 { return .noDevices }
        if connected == 0 { return .waiting }
        return syncing ? .syncing : .upToDate
    }

    // MARK: - Events

    private func handle(_ event: CoreEvent) {
        switch event {
        case let .paired(device):
            pairingExpiry?.cancel()
            pairingExpiry = nil
            let name = SyncService.shared.deviceName(forKey: device) ?? L("your other device")
            pairing = .paired(deviceName: name)
            FeatureTelemetry.syncDevicePaired(platform: SyncPhoneDevices.isPhone(deviceKey: device) ? "iphone" : "other")
            ToastManager.shared.success(L("Device added"), message: String(format: L("Your chats now sync with %@."), name))
        case let .pairingConfirmation(device, name, _, code):
            switch pairing {
            case let .offering(offer):
                pairing = .confirming(PairingConfirmation(device: device, name: name, code: code, offer: offer))
            case .joining:
                pairingExpiry?.cancel()
                pairing = .confirming(
                    PairingConfirmation(
                        device: device, name: name, code: code, offer: nil, otherTypesCode: joiningByGrant))
            default:
                // Nothing here is pairing any more; unconfirmed, it hands over nothing.
                Self.log.notice("ignored a pairing confirmation with no pairing in progress")
            }
        case let .pairingFailed(reason):
            Self.log.notice("pairing failed: \(reason, privacy: .public)")
            switch pairing {
            case .joining:
                pairingExpiry?.cancel()
                pairing = .failed(Self.pairingFailureMessage(reason))
            case let .confirming(confirmation):
                // A new device that leaves before confirming leaves the offer open.
                if let offer = confirmation.offer, Self.isOfferStillOpen(after: reason) {
                    pairing = .offering(offer)
                } else {
                    pairingExpiry?.cancel()
                    pairing = .failed(Self.pairingFailureMessage(reason))
                }
            default:
                // An offer shown here stays open.
                break
            }
        case let .incompatiblePeer(device, _):
            guard !mismatchedDevices.contains(device) else { break }
            mismatchedDevices.append(device)
            // Several turn up together as the devices connect: one toast for all of them.
            mismatchNotice?.cancel()
            mismatchNotice = Task {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                ToastManager.shared.warning(
                    L("Osaurus needs an update"), message: SyncUpdateNotice.message(mismatchedNames))
            }
        case .selfRevoked:
            // `SyncAccountModel` says so, in version 1's words or version 2's.
            revoked = true
        case .recoveryAvailable:
            recoveryAvailable = true
            ToastManager.shared.info(
                L("Enter your recovery phrase"),
                message: L("Some chats on this Mac wait for your recovery phrase. Enter it on the Devices page to read them.")
            )
        default:
            break
        }
        refresh()
    }

    /// The devices of `mismatchedDevices` by name.
    var mismatchedNames: [String] {
        SyncUpdateNotice.names(mismatchedDevices) { SyncService.shared.deviceName(forKey: $0) }
    }

    // MARK: - Settings

    func setNetworkEnabled(_ enabled: Bool) {
        var next = SyncConfigurationStore.load()
        next.networkEnabled = enabled
        apply(next)
    }

    func setNetworkMode(_ mode: SyncConfiguration.NetworkMode) {
        var next = SyncConfigurationStore.load()
        next.networkMode = mode
        next.networkModeChosen = true
        apply(next)
    }

    func setOffersAccountVersion2(_ offers: Bool?) {
        var next = SyncConfigurationStore.load()
        next.offersAccountVersion2 = offers
        apply(next)
        SyncAccountModel.shared.refresh()
    }

    func setHostAgentsForOtherDevices(_ enabled: Bool) {
        var next = SyncConfigurationStore.load()
        next.hostAgentsForOtherDevices = enabled
        apply(next)
    }

    /// Whether `device` may run agents on this Mac and answer its approvals and secret prompts.
    func canControl(_ device: Device) -> Bool {
        controlList.contains(device.id)
    }

    func setCanControl(_ allowed: Bool, device: Device) {
        SyncControlStore.setAllowed(allowed, device: device.id, devices: SyncService.shared.devices)
        controlList = SyncControlStore.load() ?? controlList
    }

    private func apply(_ next: SyncConfiguration) {
        configuration = next
        SyncService.shared.apply(next)
        refresh()
    }

    func retryOpen() {
        Task.detached(priority: .userInitiated) { _ = try? SyncService.shared.open() }
    }

    // MARK: - Pairing

    func startPairing() {
        guard let core = SyncService.shared.core else { return }
        pairingAttempt += 1
        let attempt = pairingAttempt
        let ttl = Self.pairingTTL
        // `.idle` reads as a code still being made while the core prepares it.
        if pairing == .expired { pairing = .idle }
        Task { [weak self] in
            // The core takes its own lock to make an offer, and that lock can be held by sync work
            // for seconds: never wait on it from the main actor.
            let result = await Task.detached(priority: .userInitiated) {
                Result { try core.pairingOffer(ttlMs: ttl) }
            }.value
            guard let self, attempt == self.pairingAttempt else { return }
            // A confirmation or a finished pairing that arrived meanwhile wins over the new code.
            switch self.pairing {
            case .idle, .offering: break
            default: return
            }
            switch result {
            case let .success(offer):
                self.pairing = .offering(offer)
                self.pairingExpiry?.cancel()
                self.pairingExpiry = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(Self.pairingTTL)))
                    guard !Task.isCancelled, let self, case .offering = self.pairing else { return }
                    // Not `.idle`: that reads as a code still being made, and the sheet span on it for good.
                    self.pairing = .expired
                }
            case let .failure(error):
                self.pairing = .failed(error.syncUserMessage)
            }
        }
    }

    func cancelPairing() {
        pairingAttempt += 1
        pairingExpiry?.cancel()
        SyncService.shared.core?.cancelPairing()
        pairing = .idle
    }

    func dismissPairingResult() {
        if case .offering = pairing { return }
        if isConfirmingPairing { return }
        pairing = .idle
    }

    /// The user saw the same number on the other device.
    func confirmPairing() {
        guard case var .confirming(confirmation) = pairing, !confirmation.confirmed,
            let core = SyncService.shared.core
        else { return }
        do {
            try core.confirmPairing(device: confirmation.device)
            confirmation.confirmed = true
            pairing = .confirming(confirmation)
        } catch {
            pairing = .failed(error.syncUserMessage)
        }
    }

    /// The numbers differ, or the user stopped: the other device gets a refusal.
    func rejectPairing() {
        guard case let .confirming(confirmation) = pairing else { return }
        try? SyncService.shared.core?.rejectPairing(device: confirmation.device)
        pairingExpiry?.cancel()
        pairing = .failed(L("Pairing stopped, and no device was added. To add your own device, start again with a new code."))
    }

    nonisolated static let pairingPayloadPrefix = "osaurus-pair:"

    /// A version 2 account's code: its device approves by typing the digits this one shows.
    nonisolated static func isGrantPairing(_ payload: String) -> Bool {
        PhonePairingLink.offerVersion(payload) == PhonePairingLink.accountVersion2Offer
    }

    /// Whether `link` looks like a pairing link at all: the payload itself, or
    /// the https link a QR code shows (`PhonePairingLink`).
    static func isPairingLink(_ link: String) -> Bool {
        PhonePairingLink.payload(from: link) != nil
    }

    /// Joins the account of the device that showed `link`. The core reports
    /// the result as an event; a host that never answers sends none, so the
    /// join gives up after `joinTimeout`.
    func join(link: String) {
        guard let payload = PhonePairingLink.payload(from: link) else {
            pairing = .failed(L("Paste the whole pairing link shown on your other device."))
            return
        }
        guard let core = SyncService.shared.core else { return }
        pairingAttempt += 1
        joiningByGrant = Self.isGrantPairing(payload)
        pairing = .joining
        pairingExpiry?.cancel()
        pairingExpiry = Task { [weak self] in
            try? await Task.sleep(for: Self.joinTimeout)
            guard !Task.isCancelled, let self, self.pairing == .joining else { return }
            self.pairing = .failed(
                Self.unansweredMessage(
                    removed: self.revoked, mode: self.configuration.networkMode, access: self.localNetwork))
        }
        // Where the other device listens, when its link says: no wait on discovery.
        if let address = PhonePairingLink.peerAddress(payload: payload, hints: PhonePairingLink.hints(from: link)) {
            do {
                try core.addPeerAddress(address: address)
            } catch {
                Self.log.error("pairing link hints refused: \(String(describing: error), privacy: .public)")
            }
        }
        Task {
            do {
                try await core.pairWithOffer(payload: payload)
            } catch {
                if self.pairing == .joining {
                    pairingExpiry?.cancel()
                    let refused = (error as? SyncError)?.code == SyncErrorCode.deviceRevoked
                    self.pairing = .failed(refused ? SyncWayBack.pairingOtherAccount : error.syncUserMessage)
                }
            }
        }
    }

    static let joinTimeout: Duration = .seconds(45)

    /// What the user can do about a pairing the core refused.
    static func pairingFailureMessage(_ reason: String) -> String {
        let reason = reason.lowercased()
        // This Mac is signed out, and the other device isn't in its account.
        if reason.contains("this device has been revoked") { return SyncWayBack.pairingOtherAccount }
        if reason.contains("invalid or expired") {
            return L("The code was wrong or has expired. Show a new code on your other device and paste its link again.")
        }
        if reason.contains("digits typed") {
            return L("The digits typed on the other device didn't match. Show a new code there and paste its link again.")
        }
        if reason.contains("prove") || reason.contains("does not match") {
            return L("The other device couldn't confirm the code. Use a link shown on your own device's screen, then try again.")
        }
        if reason.contains("declined") {
            return L("The other device stopped pairing, so no device was added. If you're adding your own device, start again with a new code.")
        }
        if reason.contains("cancelled") {
            return L("Pairing was cancelled on the other device.")
        }
        if reason.contains("expired before the number") {
            return L("The code expired before both devices confirmed the number. Show a new code and try again.")
        }
        if reason.contains("update the app") {
            return L("The new device needs the latest version of Osaurus to pair. Update it, then try again.")
        }
        if reason.contains("another device is being paired") {
            return L("Another device is being added right now. Wait for it to finish, then try again.")
        }
        if reason.contains("disconnected") {
            return L("The other device disconnected before pairing finished. Try again.")
        }
        return L("Pairing didn't finish. Check the code and try again.")
    }

    /// The core keeps an offer open when the new device leaves before confirming.
    static func isOfferStillOpen(after reason: String) -> Bool {
        reason.lowercased().contains("new device disconnected")
    }

    /// The six digits both devices show, split for reading aloud.
    nonisolated static func groupedConfirmationCode(_ code: String) -> String {
        let digits = code.filter(\.isNumber)
        guard digits.count == 6 else { return code }
        return "\(digits.prefix(3)) \(digits.suffix(3))"
    }

    /// A join that got no answer. On a signed-out Mac the network may not be the reason.
    static func unansweredMessage(
        removed: Bool, mode: SyncConfiguration.NetworkMode, access: LocalNetworkAccess.Status = .unknown
    ) -> String {
        removed ? SyncWayBack.pairingUnanswered : unreachableMessage(mode: mode, access: access)
    }

    static func unreachableMessage(
        mode: SyncConfiguration.NetworkMode, access: LocalNetworkAccess.Status = .unknown
    ) -> String {
        switch mode {
        case .localNetworkOnly where access == .denied:
            return L("This Mac couldn't reach the other device: macOS blocks Osaurus from the local network. Turn on Osaurus in System Settings → Privacy & Security → Local Network, or set Find Devices to Anywhere (Beta).")
        case .localNetworkOnly:
            return L("This Mac couldn't reach the other device. Check that it still shows the code and is on the same network, or set Find Devices to Anywhere (Beta) on both.")
        case .anywhere:
            return L("This Mac couldn't reach the other device. Check that it still shows the code and is online, then try again.")
        }
    }

    // MARK: - Devices

    /// The core calls run off the main thread (KEEP): they wait on its lock, held for seconds while it syncs.
    func revoke(_ device: Device) async throws {
        guard let core = SyncService.shared.core else { return }
        let id = device.id
        do {
            try await Task.detached(priority: .userInitiated) { try core.revokeDevice(device: id) }.value
        } catch {
            Self.logRemoveFailure(error, device: device)
            throw error
        }
        FeatureTelemetry.syncDeviceRemoved(rotatedKeys: false)
        dismissPairingResult()
        refresh()
        // The router refuses a removed device once its list no longer has it.
        SyncRouterLink.shared.refresh()
    }

    /// Revokes `device` and replaces this account's keys. Returns the new
    /// recovery phrase.
    func revokeAndRotate(_ device: Device) async throws -> [String] {
        guard let core = SyncService.shared.core else { return [] }
        let id = device.id
        do {
            _ = try await Task.detached(priority: .userInitiated) { try core.revokeAndRotate(devices: [id]) }.value
        } catch {
            Self.logRemoveFailure(error, device: device)
            throw error
        }
        FeatureTelemetry.syncDeviceRemoved(rotatedKeys: true)
        SyncWalletLink.clear()
        dismissPairingResult()
        refresh()
        SyncRouterLink.shared.refresh()
        return try await Task.detached(priority: .userInitiated) { try core.recoveryPhrase() }.value
    }

    /// 1, or 2 once the account uses device grants. Picks the Remove Device dialog, so it is read when
    /// the dialog opens rather than taken from the last refresh.
    func accountVersion() async throws -> UInt32 {
        guard let core = SyncService.shared.core else { return 1 }
        return try await Task.detached(priority: .userInitiated) { try core.accountVersion() }.value
    }

    /// Version 2: the devices `admin` added that aren't removed, newest first.
    func devicesAdded(by admin: Device) async throws -> [Device] {
        guard let core = SyncService.shared.core else { return [] }
        let id = admin.id
        return try await Task.detached(priority: .userInitiated) { try core.devicesAddedBy(admin: id) }.value
    }

    /// Version 2: removes `devices` in one action. Each is revoked everywhere and the conversations'
    /// keys rotate once; the recovery phrase, the user key and the wallet link stay as they are. A
    /// removed device stops syncing when it hears of it and keeps what it already holds.
    /// Returns the chats a removed device is still in, because it took this Mac's say there: normally none.
    @discardableResult
    func remove(_ devices: [Device]) async throws -> [String] {
        guard let core = SyncService.shared.core, let first = devices.first else { return [] }
        let ids = devices.map(\.id)
        let left: [String]
        do {
            left = try await Task.detached(priority: .userInitiated) { try core.removeDevices(devices: ids) }.value
        } catch {
            Self.logRemoveFailure(error, device: first)
            throw error
        }
        FeatureTelemetry.syncDeviceRemoved(rotatedKeys: false)
        dismissPairingResult()
        refresh()
        // The router refuses a removed device once its list no longer has it.
        SyncRouterLink.shared.refresh()
        return left
    }

    /// Removing a device shows only "That Didn't Work" and a short message; the full error goes to
    /// the log (2026-11-12: two leftover simulator iPhones that never come off).
    private static func logRemoveFailure(_ error: Error, device: Device) {
        let detail = error.syncLogDetail
        let id = String(device.id.prefix(8))
        log.error("removing \(id, privacy: .public) failed: \(detail, privacy: .public)")
        #if DEBUG
            print("[SyncDevices] removing \(id) failed: \(detail)")
        #endif
    }

    // MARK: - Recovery

    func recoveryPhrase() throws -> [String] {
        guard let core = SyncService.shared.core else { return [] }
        return try core.recoveryPhrase()
    }

    /// The user's phrase, tried on this Mac. Nothing is deleted.
    @discardableResult
    func recover(phrase: String) throws -> SyncWayBack.PhraseResult {
        guard let core = SyncService.shared.core else { throw SyncConversationStoreError.notOpen }
        let result =
            try core.accountVersion() < 2 && SyncWayBack.isRemoved(core)
            ? SyncWayBack.recover(phrase, core: core)
            : SyncOldPhrase.recover(phrase, linked: SyncConfigurationStore.load().walletUserKey, core: core)
        if result != .opensOldChats {
            revoked = result == .stillRemoved
            wayBack = result == .stillRemoved ? .stillRemoved : .untried
            recoveryAvailable = false
        }
        refresh()
        return result
    }

    /// Opens the old chats of the version 2 account whose phrase this is, once the user agreed: this Mac is then a new
    /// device in no account, with the chats to read.
    func openOldChats(phrase: String) async throws {
        cancelPairing()
        let words = SyncOldPhrase.phrase(phrase, account: SyncConfigurationStore.load().walletUserKey)
        try await SyncService.shared.openOldChats(phrase: words.joined(separator: " "))
        revoked = false
        refresh()
    }

    /// The user has no phrase for the set-aside databases: they stop prompting, and stay where
    /// they are. Every phrase entered later is still tried on them.
    func dismissWaitingDatabases() async throws {
        guard let core = SyncService.shared.core else { return }
        try await Task.detached(priority: .userInitiated) { try core.dismissLockedDatabases() }.value
        refresh()
    }

    /// The recovery notice's words for databases set aside on this Mac, or nil for none.
    static func setAsideMessage(_ databases: [LockedDatabase]) -> String? {
        guard let only = databases.first else { return nil }
        guard databases.count == 1 else {
            return String(
                format: L("Osaurus set aside %lld databases of your chats because this Mac's sync keys went missing. Nothing was deleted. Enter the recovery phrase of the account they belong to to read them."),
                databases.count)
        }
        guard let ms = only.setAsideMs else {
            return L("Osaurus set aside a database of your chats because this Mac's sync keys went missing. Nothing was deleted. Enter the recovery phrase of the account it belongs to to read it.")
        }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened)
        return String(
            format: L("Osaurus set aside a database of your chats on %@ because this Mac's sync keys went missing. Nothing was deleted. Enter the recovery phrase of the account it belongs to to read it."),
            date)
    }

    // MARK: - Support and account

    func supportBundle() -> String? {
        SyncService.shared.core?.supportBundle()
    }

    func signOut(keepConversations: Bool) async throws {
        cancelPairing()
        try await SyncService.shared.signOut(keepConversations: keepConversations)
        revoked = false
        refresh()
    }

    func startOver() async throws {
        cancelPairing()
        try await SyncService.shared.startOver()
        revoked = false
        refresh()
    }

    func moveToNewAccount(withoutMain: Bool) async throws {
        cancelPairing()
        try await SyncService.shared.moveToNewAccount(withoutMain: withoutMain)
        revoked = false
        refresh()
    }
}
