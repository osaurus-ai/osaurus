//
//  SyncService.swift
//  osaurus
//
//  Owns the process's one `SyncCore`: open and close, network settings,
//  sleep/wake and connectivity hooks, and core events. Conversations go
//  through `SyncConversationStore`; this type only manages the core.
//

import AppKit
import Foundation
import Network
import OsaurusRepository
import OsaurusSync
import os

final class SyncService: @unchecked Sendable {
    static let shared = SyncService()

    /// Posted on the main queue after the core opens (launch, reopen after a
    /// settings change, reset or sign-out).
    static let didOpenNotification = Notification.Name("SyncService.didOpen")
    /// Posted on the main queue after the core closed (close, reopen or
    /// sign-out). Subscriptions on it no longer deliver.
    static let didCloseNotification = Notification.Name("SyncService.didClose")
    /// Posted on the main queue when everything shown may be stale: pairing,
    /// recovery or rotation replaced the identity, or the core was reset.
    static let didReplaceIdentityNotification = Notification.Name("SyncService.didReplaceIdentity")
    /// Posted on the main queue with a `CoreEvent` under `eventUserInfoKey`.
    static let didReceiveEventNotification = Notification.Name("SyncService.didReceiveEvent")
    static let eventUserInfoKey = "event"
    /// Posted on the main queue when `devices` changed.
    static let devicesDidChangeNotification = Notification.Name("SyncService.devicesDidChange")
    /// Posted on the main queue after `apply` saved a changed configuration.
    static let didChangeConfigurationNotification = Notification.Name("SyncService.didChangeConfiguration")

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync")

    private let stateLock = NSLock()
    private let openLock = NSLock()
    private var _core: SyncCore?
    private var _openDirectory: String?
    private var _openWithMetrics = false
    private var _lastOpenError: Error?
    private var _lastOpenAfterNewerBuild = false
    private var _opening = false
    /// The update of the store that didn't go through. Nothing opens until the person tries again.
    private var _updateError: Error?
    private var lifecycle: Lifecycle?
    private var _devices: [Device] = []

    private init() {}

    /// This user's devices, this one included, as of the last change.
    var devices: [Device] { stateLock.withLock { _devices } }

    /// Whether anything this Mac writes to a synced conversation goes somewhere.
    var hasOtherDevices: Bool { devices.contains { !$0.isSelf && !$0.revoked } }

    func deviceName(forKey key: String) -> String? {
        devices.first { $0.id == key }?.name
    }

    private func refreshDevices(_ core: SyncCore) {
        let list = (try? core.devices()) ?? []
        let changed = stateLock.withLock {
            guard _devices != list else { return false }
            _devices = list
            return true
        }
        guard changed else { return }
        // The first list this build sees seeds who may steer this Mac, before any device joins after it.
        _ = SyncControlStore.current(seedingFrom: list)
        postOnMain(Self.devicesDidChangeNotification)
    }

    // MARK: - State

    /// The open core, or nil before the first open finishes (or after it failed).
    var core: SyncCore? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _core
    }

    var isOpen: Bool { core != nil }

    var lastOpenError: Error? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastOpenError
    }

    /// Whether the last open failed because this version of Osaurus is too old for the chats.
    var openNeedsUpdate: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastOpenError?.syncOpenIssueKind(afterNewerBuild: _lastOpenAfterNewerBuild) == .forwardVersion
    }

    /// Copy for `lastOpenError` (`SyncError.openUserMessage`).
    var lastOpenErrorMessage: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastOpenError?.syncOpenUserMessage(afterNewerBuild: _lastOpenAfterNewerBuild)
    }

    // MARK: - Open and close

    /// Opens the core for the current `OsaurusPaths` root, or returns the one
    /// already open. Blocks on the Keychain and the database open, so the main
    /// thread uses `openInBackground()` instead.
    @discardableResult
    func open() throws -> SyncCore {
        openLock.lock()
        defer { openLock.unlock() }
        return try openLocked()
    }

    /// Opens after the person asked to try the update of the store again. `withoutBackup` goes ahead where there is
    /// no room for the copy.
    @discardableResult
    func retryUpdate(withoutBackup: Bool = false) throws -> SyncCore {
        openLock.lock()
        defer { openLock.unlock() }
        stateLock.withLock { _updateError = nil }
        return try openLocked(retryUpdate: true, withoutBackup: withoutBackup)
    }

    /// Whether the chats wait for an update that didn't go through.
    var updateDidntFinish: Bool { stateLock.withLock { _updateError != nil } }

    /// Puts the store from before the update back for the earlier version of Osaurus, which opens it next. What was
    /// written since stays beside it. Nothing opens here afterwards until the person asks. False if someone who
    /// left or was removed since may be back in.
    @discardableResult
    func goBackToEarlierStore() throws -> Bool {
        openLock.lock()
        defer { openLock.unlock() }
        let directory = OsaurusPaths.sync()
        // After an update that failed the store is back already, and being able to read it shows that.
        if let waiting = stateLock.withLock({ _updateError }) {
            if !SyncOldChats.shared.isOpen { throw waiting }
            SyncBuildHistory.putBackBuildBeforeUpdate()
            return true
        }
        closeLocked()
        let everyoneOutStaysOut: Bool
        do {
            everyoneOutStaysOut = try restoreUpdateBackup(
                dataDir: directory.path, build: SyncBuildHistory.currentBuild ?? "",
                keyStore: SyncKeyStores.make(dataDirectory: directory))
        } catch {
            Self.log.error("the store from before the update didn't go back: \((error as? SyncError)?.logDetail ?? "\(error)", privacy: .public)")
            _ = try? openLocked()
            throw error
        }
        SyncBuildHistory.putBackBuildBeforeUpdate()
        // Opening reports that the person went back, and shows the chats as they were.
        _ = try? openLocked()
        return everyoneOutStaysOut
    }

    private func openLocked(retryUpdate: Bool = false, withoutBackup: Bool = false) throws -> SyncCore {
        let directory = OsaurusPaths.sync()
        try TestProcessIsolation.refuseRealData(directory)
        stateLock.lock()
        let existing = _core
        let existingDirectory = _openDirectory
        stateLock.unlock()
        if let existing, existingDirectory == directory.path { return existing }
        if existing != nil { closeLocked() }
        if let waiting = stateLock.withLock({ _updateError }) { throw waiting }
        SyncOldChats.shared.close()

        let build = SyncBuildHistory.currentBuild ?? ""
        let keyStore = SyncKeyStores.make(dataDirectory: directory)
        var needed: UpdateNeeded?
        // With the Keychain locked, it can't be told whether the chats need an update.
        var couldCheck = true
        if FileManager.default.fileExists(atPath: directory.path) {
            do {
                needed = try updateNeeded(dataDir: directory.path, keyStore: keyStore)
            } catch {
                couldCheck = false
                Self.log.error("couldn't check for an update of the store: \((error as? SyncError)?.logDetail ?? "\(error)", privacy: .public)")
            }
        }
        // This build tried before: the core answers at once, without trying again.
        let runsUpdate = needed.map { retryUpdate || $0.lastFailure?.build != build } ?? false
        let started = Date()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Before the open: it migrates and can rekey, and may not finish.
            if needed != nil { SyncBuildHistory.keepBuildBeforeUpdate() }
            // Recorded now, this build would pass for the earlier one at the next open.
            if couldCheck { SyncBuildHistory.recordOpen() }
            if runsUpdate { SyncStoreUpdate.post(.running(.backingUp, fraction: nil)) }
            let progress = SyncUpdateProgress()
            let onProgress: @Sendable (UpdateStage, UInt64, UInt64) -> Void = { stage, done, total in
                if runsUpdate { progress.report(stage, done, total) }
            }
            let failsForTest = runsUpdate && Self.takeFailNextUpdate()
            let configuration = SyncConfigurationStore.load()
            var network = Self.networkConfig(for: configuration)
            // Off, this Mac can't make or join an account on version 2; one it is already in goes on.
            let allowVersion2 = SyncVersion2.isOffered(configuration)
            let core: SyncCore
            do {
                core = try SyncCore.open(
                    dataDirectory: directory,
                    deviceName: Self.deviceName,
                    network: network,
                    allowVersion2: allowVersion2,
                    build: build,
                    retryUpdate: retryUpdate,
                    updateWithoutBackup: withoutBackup,
                    failUpdateForTest: failsForTest,
                    keyStore: keyStore,
                    updateProgress: onProgress
                )
            } catch let error as SyncError where error.code == SyncErrorCode.invalidInput && network.irohServicesApiKey != nil {
                // A bad published metrics key mustn't stop sync.
                Self.log.error("sync core rejected the metrics settings; opening without them")
                network.irohServicesApiKey = nil
                network.metricsIntervalSecs = nil
                core = try SyncCore.open(
                    dataDirectory: directory,
                    deviceName: Self.deviceName,
                    network: network,
                    allowVersion2: allowVersion2,
                    build: build,
                    retryUpdate: retryUpdate,
                    updateWithoutBackup: withoutBackup,
                    failUpdateForTest: failsForTest,
                    keyStore: keyStore,
                    updateProgress: onProgress
                )
            }
            stateLock.lock()
            _core = core
            _openDirectory = directory.path
            _openWithMetrics = network.irohServicesApiKey != nil
            _lastOpenError = nil
            _lastOpenAfterNewerBuild = false
            stateLock.unlock()
            PersistenceHealth.shared.clearStoreIssue(store: StorageRecoveryService.Store.sync.rawValue)
            if !couldCheck { SyncBuildHistory.recordOpen() }
            SyncBuildHistory.updateFinished()
            if let needed { Self.reportUpdated(needed, core: core, seconds: Date().timeIntervalSince(started)) }
            core.setListener { [weak self] event in self?.handle(event) }
            refreshDevices(core)
            startLifecycle(core)
            SyncNetworkDirectoryStore.refreshInBackground()
            Self.log.info("sync core opened")
            postOnMain(Self.didOpenNotification)
            return core
        } catch {
            noteUpdateFailure(
                error, needed: needed, directory: directory, keyStore: keyStore,
                seconds: runsUpdate ? Date().timeIntervalSince(started) : nil)
            let afterNewerBuild = SyncBuildHistory.newerBuildOpened()
            stateLock.lock()
            _lastOpenError = error
            _lastOpenAfterNewerBuild = afterNewerBuild
            stateLock.unlock()
            let detail = (error as? SyncError)?.logDetail ?? "\(error)"
            Self.log.error(
                "sync core failed to open: \(detail, privacy: .public); a newer build opened it before: \(afterNewerBuild, privacy: .public)"
            )
            PersistenceHealth.shared.recordStoreIssue(
                store: StorageRecoveryService.Store.sync.rawValue,
                kind: error.syncOpenIssueKind(afterNewerBuild: afterNewerBuild),
                message: error.syncOpenUserMessage(afterNewerBuild: afterNewerBuild),
                path: directory.path
            )
            if case let .UpdateFailed(_, _, step, cause, restored)? = error as? SyncError {
                if runsUpdate {
                    CrashReportingService.recordSyncStoreProblem(.updateFailed(step: step, cause: cause, restored: restored))
                }
            } else {
                CrashReportingService.recordSyncStoreProblem(
                    .openFailed(code: (error as? SyncError)?.code, afterNewerBuild: afterNewerBuild))
            }
            postOnMain(Self.didOpenNotification)
            throw error
        }
    }

    /// The store was updated: says so, and keeps the numbers for a report.
    private static func reportUpdated(_ needed: UpdateNeeded, core: SyncCore, seconds: TimeInterval) {
        let backup = try? core.updateBackup()
        var report = SyncStoreUpdate.Report(needed, result: "updated")
        report.seconds = seconds
        report.fewerListed = backup?.fewerListed
        report.failedViews = backup?.failedViews
        report.previousBuild = SyncBuildHistory.buildBeforeUpdate()
        SyncStoreUpdate.post(
            SyncStoreUpdate.done(
                backupExpiresMs: backup?.expiresMs, isVersion2: ((try? core.accountVersion()) ?? 1) >= 2,
                needsReset: (try? core.accountStatus())?.needsReset == true),
            report: report)
    }

    /// An update of the store that didn't go through: the chats are as they were, so they are shown from there, and
    /// nothing opens again until the person asks. Any other error is left alone.
    private func noteUpdateFailure(
        _ error: Error, needed: UpdateNeeded?, directory: URL, keyStore: KeyStore, seconds: TimeInterval?
    ) {
        guard let needed else { return }
        var report = SyncStoreUpdate.Report(needed, result: "failed")
        report.seconds = seconds
        report.previousBuild = SyncBuildHistory.buildBeforeUpdate()
        let blocks: Bool
        switch error as? SyncError {
        case .UpdateFailed?, .UpdateNeedsSpace?: blocks = true
        default: blocks = false
        }
        guard blocks else {
            // Locked Keychain, another copy running: the update didn't start, or goes on at the next open.
            if seconds != nil { SyncStoreUpdate.post(.none) }
            return
        }
        stateLock.withLock { _updateError = error }
        do {
            try SyncOldChats.shared.open(directory: directory, keyStore: keyStore)
        } catch {
            Self.log.error("the chats from before the update can't be read: \((error as? SyncError)?.logDetail ?? "\(error)", privacy: .public)")
        }
        let canRead = SyncOldChats.shared.isOpen
        switch error as? SyncError {
        case let .UpdateNeedsSpace(_, _, neededBytes, freeBytes)?:
            SyncBuildHistory.putBackBuildBeforeUpdate()
            report.result = "no_room"
            SyncStoreUpdate.post(.noRoom(needed: neededBytes, free: freeBytes, canRead: canRead), report: report)
        case let .UpdateFailed(_, _, step, cause, restored)?:
            // Opening the old chats finishes putting them back.
            let restored = restored || canRead
            if restored { SyncBuildHistory.putBackBuildBeforeUpdate() }
            (report.step, report.cause, report.restored) = (step, cause, restored)
            if step == "went_back" { report.result = "went_back" }
            SyncStoreUpdate.post(
                .failed(.init(step: step, cause: cause, restored: restored, canRead: canRead)), report: report)
        default:
            break
        }
    }

    /// Makes the next update fail once, to try the screens and the way back:
    /// `defaults write com.dinoki.osaurus syncFailNextUpdate -bool YES`. The chats go back as they were.
    static let failNextUpdateKey = "syncFailNextUpdate"

    private static func takeFailNextUpdate(in defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: failNextUpdateKey) else { return false }
        defaults.removeObject(forKey: failNextUpdateKey)
        return true
    }

    /// Waits before each automatic retry of an open that failed for a reason
    /// that can clear by itself.
    static let openRetryDelays: [Duration] = [.seconds(5), .seconds(30), .seconds(120), .seconds(600)]

    /// Opens off the calling thread, retrying transient failures. Repeated
    /// calls while an open is running are ignored; `didOpenNotification`
    /// fires after each attempt.
    func openInBackground() {
        stateLock.lock()
        if _core != nil || _opening || _updateError != nil {
            stateLock.unlock()
            return
        }
        _opening = true
        stateLock.unlock()
        Task.detached(priority: .userInitiated) { [self] in
            defer { stateLock.withLock { _opening = false } }
            for delay in [Duration.zero] + Self.openRetryDelays {
                if delay > .zero { try? await Task.sleep(for: delay) }
                if core != nil { return }
                do {
                    _ = try open()
                    return
                } catch {
                    guard (error as? SyncError)?.isTransientOpenFailure == true else { return }
                    Self.log.notice("sync open will retry")
                }
            }
        }
    }

    /// Stops networking, flushes and releases the data directory. Blocks
    /// until the core has closed.
    func close() {
        openLock.lock()
        defer { openLock.unlock() }
        closeLocked()
    }

    private func closeLocked() {
        SyncOldChats.shared.close()
        stateLock.lock()
        let core = _core
        _core = nil
        _openDirectory = nil
        stateLock.unlock()
        stopLifecycle()
        guard let core else { return }
        core.setListener(listener: nil)
        _ = Self.blocking { try await core.close() }
        postOnMain(Self.didCloseNotification)
    }

    /// Calls `attach` with the core now if it's open, and again after every
    /// open or identity replacement; calls `detach` after it closes. `attach`
    /// replaces whatever the previous call set up. Keep the returned
    /// observers for as long as the callbacks should run.
    @MainActor
    func observeCore(
        attach: @escaping @MainActor @Sendable (SyncCore) -> Void,
        detach: @escaping @MainActor @Sendable () -> Void
    ) -> [NSObjectProtocol] {
        let center = NotificationCenter.default
        let reattach: @Sendable (Notification) -> Void = { _ in
            MainActor.assumeIsolated {
                if let core = SyncService.shared.core { attach(core) }
            }
        }
        let observers = [
            center.addObserver(forName: Self.didOpenNotification, object: nil, queue: .main, using: reattach),
            center.addObserver(forName: Self.didReplaceIdentityNotification, object: nil, queue: .main, using: reattach),
            center.addObserver(forName: Self.didCloseNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { detach() }
            },
        ]
        if let core { attach(core) }
        return observers
    }

    /// Closes and opens again, for settings that only apply at open.
    func reopen() {
        Task.detached(priority: .userInitiated) { [self] in
            close()
            _ = try? open()
        }
    }

    /// Reopens when the usage-analytics choice turns metrics reporting on or
    /// off, so declining stops reports now rather than at the next launch.
    func usageConsentChanged() {
        stateLock.lock()
        let open = _core != nil
        let reporting = _openWithMetrics
        stateLock.unlock()
        guard open else { return }
        let wanted = Self.networkConfig(for: SyncConfigurationStore.load()).irohServicesApiKey != nil
        if wanted != reporting { reopen() }
    }

    // MARK: - Settings

    static func networkConfig(for configuration: SyncConfiguration) -> NetworkConfig {
        if RuntimeEnvironment.isUnderTests {
            var net = localNetworkConfig()
            net.enabled = false
            return net
        }
        var net: NetworkConfig
        switch configuration.networkMode {
        case .localNetworkOnly:
            net = defaultNetworkConfig()
        case .anywhere:
            net = defaultNetworkConfig()
            SyncNetworkDirectoryStore.current().apply(to: &net, metrics: TelemetryService.usageConsentGranted())
        }
        net.enabled = configuration.networkEnabled
        return net
    }

    /// Saves `configuration` and applies it: the network switch takes effect
    /// right away, a server change reopens the core.
    func apply(_ configuration: SyncConfiguration) {
        let previous = SyncConfigurationStore.load()
        SyncConfigurationStore.save(configuration)
        guard previous != configuration else { return }
        postOnMain(Self.didChangeConfigurationNotification)
        // Given to the core when it opens.
        let changesVersion2 = SyncVersion2.isOffered(previous) != SyncVersion2.isOffered(configuration)
        guard previous.networkEnabled != configuration.networkEnabled
            || previous.networkMode != configuration.networkMode || changesVersion2
        else { return }
        if previous.networkMode != configuration.networkMode || changesVersion2 {
            reopen()
            return
        }
        guard let core else { return }
        Task.detached(priority: .utility) {
            do {
                if configuration.networkEnabled {
                    try await core.resume()
                } else {
                    try await core.suspend()
                }
            } catch {
                Self.log.error("network switch failed: \((error as? SyncError)?.logDetail ?? "\(error)", privacy: .public)")
            }
        }
    }

    static var deviceName: String {
        Host.current().localizedName ?? "Mac"
    }

    // MARK: - Account

    /// Signs this Mac out. `keepConversations` keeps them here as device-local
    /// conversations under a new identity; otherwise this Mac's sync data and
    /// keys are deleted. Opens a fresh core afterwards.
    func signOut(keepConversations: Bool) async throws {
        try await replaceIdentity { core in
            if keepConversations {
                try await core.signOut(keepConversations: true)
            } else {
                try await core.reset()
            }
        }
    }

    /// Moves this Mac to a new identity in no account, keeping its chats, for an account the core says
    /// can't go on or a pairing that didn't finish (`AccountStatus.needsReset`, `pairingUnfinished`).
    /// The core refuses it otherwise. Opens a fresh core afterwards.
    func startOver() async throws {
        try await replaceIdentity { try await $0.startOver() }
    }

    /// Opens the old chats of the version 2 account whose recovery phrase this is, and moves this Mac to a new identity
    /// in no account with them. Opens a fresh core afterwards.
    func openOldChats(phrase: String) async throws {
        try await replaceIdentity { try await $0.startOverFromPhrase(phrase: phrase) }
    }

    private func replaceIdentity(_ leave: @escaping @Sendable (SyncCore) async throws -> Void) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            try openLock.withLock { try replaceIdentityLocked(leave) }
        }.value
    }

    /// Holds `openLock` throughout, so a settings reopen or launch open can't
    /// land between the sign-out and the fresh core.
    private func replaceIdentityLocked(_ leave: @escaping @Sendable (SyncCore) async throws -> Void) throws {
        guard let core else { return }
        stopLifecycle()
        core.setListener(listener: nil)
        stateLock.withLock {
            _core = nil
            _openDirectory = nil
        }
        postOnMain(Self.didCloseNotification)
        let result = Self.blocking { try await leave(core) }
        if case .failure(let error)? = result {
            Self.log.error("leaving the account failed: \((error as? SyncError)?.logDetail ?? "\(error)", privacy: .public)")
            // A refusal can leave the core open, and an open one locks its folder.
            _ = Self.blocking { try await core.close() }
            _ = try? openLocked()
            throw error
        }
        postOnMain(Self.didReplaceIdentityNotification)
        _ = try openLocked()
    }

    // MARK: - Events

    private func handle(_ event: CoreEvent) {
        switch event {
        case .identityChanged:
            postOnMain(Self.didReplaceIdentityNotification)
        case let .incompatiblePeer(_, version):
            Self.log.notice("peer runs incompatible protocol version \(version)")
        case .selfRevoked:
            Self.log.notice("this device was revoked")
        default:
            break
        }
        switch event {
        case .devicesChanged, .paired, .peerRevoked, .identityChanged, .selfRevoked:
            if let core { refreshDevices(core) }
        default:
            break
        }
        // The user just confirmed the pairing number with that device on this Mac.
        if case let .paired(device) = event {
            SyncControlStore.setAllowed(true, device: device, devices: devices)
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: Self.didReceiveEventNotification,
                object: nil,
                userInfo: [Self.eventUserInfoKey: event]
            )
        }
    }

    private func postOnMain(_ name: Notification.Name) {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: name, object: nil)
        }
    }

    // MARK: - Lifecycle

    private func startLifecycle(_ core: SyncCore) {
        guard !RuntimeEnvironment.isUnderTests else { return }
        // The sleep gate hands IOKit an unretained pointer, so a replaced
        // lifecycle must deregister before it is released.
        stopLifecycle()
        let lifecycle = Lifecycle(core: core)
        lifecycle.start()
        self.lifecycle = lifecycle
    }

    private func stopLifecycle() {
        lifecycle?.stop()
        lifecycle = nil
    }

    /// Sleep and wake, app activation and network changes.
    private final class Lifecycle: @unchecked Sendable {
        private let core: SyncCore
        private var observers: [NSObjectProtocol] = []
        private let pathMonitor = NWPathMonitor()
        private let backfill: BackfillPolicyMonitor
        private let sleepGate: SyncSleepGate

        init(core: SyncCore) {
            self.core = core
            self.backfill = BackfillPolicyMonitor(core: core)
            self.sleepGate = SyncSleepGate(timeout: 5) { [core] in
                try? SyncConversationStore.shared.performWrite {
                    SyncAgentDirectory.writePresence(.sleeping, core: $0)
                }
                try? await core.suspend()
            }
        }

        func start() {
            // This Mac's directory reaches a new iPhone before any chat; its manage and attention
            // conversations after the chats (`offerSystemConversationsFirst`).
            Task.detached(priority: .utility) { [core] in
                SyncDeviceFeedContract.offerSystemConversationsFirst(core: core)
                // Decided, release builds included: with no storage server, the core keeps every
                // value ever written, and a new iPhone downloaded all of it (every manage request,
                // attention change and streaming write); compacting took a new iPhone's first sync
                // from minutes to about 72 s. The trade-off: history older than the compaction is
                // dropped for good. Nothing this app reads needs it (the manage and attention state
                // are current values). Turn off here once a storing peer keeps history.
                try? core.setCompactWithoutStorage(on: true)
            }
            // The presence write and suspend should land before the Mac sleeps.
            // The gate holds the IOKit sleep acknowledgment (up to 5s) on its own
            // queue, so a slow core (e.g. mid-compaction) never blocks the main thread.
            sleepGate.start()
            let workspace = NSWorkspace.shared.notificationCenter
            observers.append(
                workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) {
                    [core] _ in
                    guard SyncConfigurationStore.load().networkEnabled else { return }
                    Task.detached(priority: .utility) { try? await core.resume() }
                    Task { @MainActor in SyncAgentDirectory.shared.schedulePublish() }
                }
            )
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didBecomeActiveNotification,
                    object: nil,
                    queue: nil
                ) { [core] _ in
                    core.syncNow()
                }
            )
            // Any change while online counts: Wi-Fi to Ethernet, a VPN, a
            // hotspot. Each can leave connections on the old route.
            pathMonitor.pathUpdateHandler = { [weak self] path in
                guard let self, path.status == .satisfied else { return }
                self.core.syncNow()
                SyncNetworkDirectoryStore.refreshInBackground()
            }
            pathMonitor.start(queue: DispatchQueue(label: "ai.osaurus.sync.path"))
            backfill.start()
        }

        func stop() {
            for observer in observers {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            sleepGate.stop()
            pathMonitor.cancel()
            backfill.stop()
        }
    }

    // MARK: - Blocking bridge

    /// Runs an async core call to completion from synchronous code. The work
    /// runs detached so it never needs the caller's actor while it waits.
    @discardableResult
    static func blocking<T: Sendable>(
        timeout: TimeInterval? = nil,
        _ body: @escaping @Sendable () async throws -> T
    ) -> Result<T, Error>? {
        let semaphore = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do {
                box.set(.success(try await body()))
            } catch {
                box.set(.failure(error))
            }
            semaphore.signal()
        }
        if let timeout {
            guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        } else {
            semaphore.wait()
        }
        return box.get()
    }

    private final class ResultBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Result<T, Error>?
        func set(_ result: Result<T, Error>) {
            lock.lock()
            value = result
            lock.unlock()
        }
        func get() -> Result<T, Error>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    #if DEBUG
        /// Closes the core and forgets the last error, for test isolation.
        func _resetForTesting() {
            close()
            stateLock.lock()
            _lastOpenError = nil
            _updateError = nil
            stateLock.unlock()
        }
    #endif
}
