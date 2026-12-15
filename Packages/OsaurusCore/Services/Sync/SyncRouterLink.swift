//
//  SyncRouterLink.swift
//  osaurus
//
//  Links this Mac's Osaurus Sync account (version 2) to its Osaurus ID on
//  the Osaurus Router, so the account's iPhones use Help and push
//  notifications signed with their own Sync device keys, as this Osaurus
//  ID, with no copy of the Osaurus ID on the phone (osaurus-router
//  docs/sync-device-auth.md).
//
//  `PUT /sync/link` is signed by the wallet and by this Mac's admin device
//  key, and lists the account's devices: one removed from the account is
//  refused by the router once the next link lands, and its push tokens are
//  signed out. The Mac sends it whenever what it would send changes, and
//  again once what landed is a day old (at launch, or on a timer), and
//  keeps retrying until it lands; what landed last is kept across launches.
//  Signing out of Osaurus ID, or the account root changing, queues
//  `DELETE /sync/link` for the old link, retried the same way.
//

import Foundation
import OsaurusSync
import os

/// A router request signed with this device's Sync key: the core's version 2
/// push send request carrying a router request marker and a claim of the
/// request, which the router checks against the request and the device's
/// grant chain. The core refuses on a device removed from its account.
enum SyncRouterDeviceAuth {
    static let header = "x-sync-device-auth"
    static let marker = Data("osaurus-router/request/v1".utf8)

    struct Claim: Codable, Equatable {
        var v = 1
        var aud: String
        var method: String
        var path: String
        var bodySha256: String

        private enum CodingKeys: String, CodingKey {
            case v, aud, method, path
            case bodySha256 = "body_sha256"
        }
    }

    static func claim(audience: String, method: String, pathAndQuery: String, body: Data) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(
            Claim(
                aud: audience,
                method: method.uppercased(),
                path: pathAndQuery,
                bodySha256: OsaurusRouterAuthSigner.sha256Hex(body)
            )
        )
    }

    /// The header value for a request to `audience` (the router's host).
    static func value(core: SyncCore, audience: String, method: String, pathAndQuery: String, body: Data) throws
        -> String
    {
        let payload = try claim(audience: audience, method: method, pathAndQuery: pathAndQuery, body: body)
        return try core.pushSendRequest(grant: marker, kind: .alert, collapseId: nil, payload: payload)
            .base64EncodedString()
    }
}

/// `PUT /sync/link`'s body: `wallet` is the one signing.
struct OsaurusRouterSyncLinkBody: Encodable, Equatable, Sendable {
    var root: String
    var wallet: String
    var devices: [String]
}

@MainActor
final class SyncRouterLink {
    static let shared = SyncRouterLink()

    /// Signs one router request with this device's Sync key: method, path
    /// and query, body.
    typealias DeviceSigner = @Sendable (_ method: String, _ pathAndQuery: String, _ body: Data) throws -> String

    struct API: Sendable {
        /// Links `root` with `devices`; returns the wallet address it linked.
        var link: @Sendable (_ root: String, _ devices: [String], _ device: @escaping DeviceSigner) async throws -> String
        var unlinkWithWallet: @Sendable (_ root: String) async throws -> Void
        var unlinkWithDevice: @Sendable (_ root: String, _ device: @escaping DeviceSigner) async throws -> Void

        static let live = API(
            link: { try await OsaurusRouterAPIClient.shared.linkSyncAccount(root: $0, devices: $1, device: $2) },
            unlinkWithWallet: { try await OsaurusRouterAPIClient.shared.unlinkSyncAccount(root: $0, device: nil) },
            unlinkWithDevice: { try await OsaurusRouterAPIClient.shared.unlinkSyncAccount(root: $0, device: $1) }
        )
    }

    /// What landed last: the account root, the wallet it acts as, the
    /// devices listed (sorted), and when.
    struct Linked: Codable, Equatable, Sendable {
        var root: String
        var wallet: String
        var devices: [String]
        var at: Date?
    }

    /// What should be linked now.
    struct Target: Equatable, Sendable {
        var root: String
        var devices: [String]
    }

    enum Step: Equatable, Sendable {
        case idle
        /// Unlink `root` as the wallet, or (`byDevice`) with this Mac's device key.
        case unlink(root: String, byDevice: Bool)
        case link(Target)
    }

    /// The router lists at most this many devices per account.
    nonisolated static let maxDevices = 64
    nonisolated static let linkedKey = "SyncRouterLink.linked"
    nonisolated static let pendingUnlinksKey = "SyncRouterLink.pendingUnlinks"
    /// Waits after a failed attempt, the last repeating.
    nonisolated static let retryDelays: [Duration] = [
        .seconds(30), .seconds(120), .seconds(600), .seconds(1800), .seconds(3600),
    ]
    /// A link is sent again once it is this old, though nothing changed: a
    /// removed or demoted admin Mac's grant chain still verifies, so it can
    /// move the link to its own Osaurus ID, and the router doesn't say so.
    nonisolated static let relinkAfter: TimeInterval = 24 * 60 * 60
    /// The shortest wait before a timed re-link.
    nonisolated static let minRelinkWait: TimeInterval = 60
    /// How often a link is checked while a pass can't tell what to link
    /// (Sync closed, no Osaurus ID or device list read): local reads only.
    nonisolated static let relinkRecheck: TimeInterval = 60 * 60

    private static let log = Logger(subsystem: "ai.osaurus", category: "sync.router-link")

    /// The account as it is now, and a signer for this Mac's device key.
    struct Snapshot: @unchecked Sendable {
        var version: UInt32
        var root: String?
        var devices: [Device]
        var signer: DeviceSigner
    }

    private let defaults: UserDefaults
    private let api: API
    private let snapshot: @MainActor () async -> Snapshot?
    private let identityExists: @MainActor () -> Bool
    private let publishedChanged: @MainActor () -> Void
    private let now: @MainActor () -> Date
    private var observers: [NSObjectProtocol] = []
    private var running: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var relink: Task<Void, Never>?
    private var failures = 0
    private var dirty = false
    /// Bumped by `forgetLinkedWallet`: a link sent before is another wallet's.
    private var identityGeneration = 0
    /// What the last pass would link.
    private var lastTarget: Target?
    /// Timed re-links wait until then: the last one couldn't read the wallet key.
    private var relinksPausedUntil: Date?
    /// Whether the request that last failed was a re-link.
    private var failedRelink = false

    init(
        defaults: UserDefaults = .standard,
        api: API = .live,
        snapshot: @escaping @MainActor () async -> Snapshot? = { await SyncRouterLink.liveSnapshot() },
        identityExists: @escaping @MainActor () -> Bool = { OsaurusIdentity.existsCached() },
        publishedChanged: @escaping @MainActor () -> Void = { SyncManageFeed.shared.schedulePublish() },
        now: @escaping @MainActor () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.api = api
        self.snapshot = snapshot
        self.identityExists = identityExists
        self.publishedChanged = publishedChanged
        self.now = now
    }

    // MARK: Rules

    /// What to link: version 2, an Osaurus ID on this Mac, and this Mac an
    /// admin still in its account. Lists the devices still in it (none
    /// pending), this Mac first if they must be cut to `maxDevices`.
    nonisolated static func target(
        accountVersion: UInt32,
        root: String?,
        devices: [Device],
        identityExists: Bool
    ) -> Target? {
        guard accountVersion >= 2, identityExists, let root, !root.isEmpty else { return nil }
        guard let me = devices.first(where: \.isSelf), !me.revoked, !me.pending, me.role == .admin else { return nil }
        let others = devices.filter { !$0.isSelf && !$0.revoked && !$0.pending }.map(\.id).sorted()
        let listed = Array(([me.id] + others.filter { $0 != me.id }).prefix(maxDevices))
        return Target(root: root, devices: Array(Set(listed)).sorted())
    }

    /// The next request: queued unlinks first (as the wallet while there is
    /// one, else only for the current root, with this Mac's device key), then
    /// a link when the target differs from what landed, or (`mayRelink`) when
    /// what landed is `relinkAfter` old.
    nonisolated static func nextStep(
        target: Target?,
        linked: Linked?,
        pendingUnlinks: [String],
        identityExists: Bool,
        currentRoot: String?,
        now: Date = Date(),
        mayRelink: Bool = true
    ) -> Step {
        for root in pendingUnlinks {
            if identityExists { return .unlink(root: root, byDevice: false) }
            if root == currentRoot { return .unlink(root: root, byDevice: true) }
        }
        guard let target else { return .idle }
        if let linked, linked.root == target.root, linked.devices == target.devices {
            return mayRelink && !isFresh(linked, now: now) ? .link(target) : .idle
        }
        return .link(target)
    }

    /// Whether `linked` landed less than `relinkAfter` ago. A clock set back
    /// past it, or no time recorded, counts as old.
    nonisolated static func isFresh(_ linked: Linked, now: Date) -> Bool {
        guard let at = linked.at else { return false }
        let age = now.timeIntervalSince(at)
        return age >= 0 && age < relinkAfter
    }

    /// How long until `linked` is sent again, when it is what should be
    /// linked (`target`); with no target read, until it is checked again;
    /// nil when nothing landed, or a link is due anyway.
    nonisolated static func relinkDelay(
        linked: Linked?,
        target: Target?,
        pausedUntil: Date?,
        now: Date
    ) -> TimeInterval? {
        guard let linked else { return nil }
        guard let target else { return relinkRecheck }
        guard linked.root == target.root, linked.devices == target.devices else { return nil }
        var due = isFresh(linked, now: now) ? (linked.at ?? now).addingTimeInterval(relinkAfter) : now
        if let pausedUntil, pausedUntil > due { due = pausedUntil }
        return max(due.timeIntervalSince(now), minRelinkWait)
    }

    /// The wait before retrying a failed request, the `failures` before it.
    /// A re-link waits at least the longest: nothing changed, and each
    /// attempt reads the wallet key.
    nonisolated static func retryDelay(failures: Int, relink: Bool) -> Duration {
        let delay = retryDelays[min(failures, retryDelays.count - 1)]
        guard relink, let longest = retryDelays.last else { return delay }
        return max(delay, longest)
    }

    /// Whether `step` sends again what already landed.
    nonisolated static func isRelink(_ step: Step, linked: Linked?) -> Bool {
        guard case .link(let target) = step, let linked else { return false }
        return linked.root == target.root && linked.devices == target.devices
    }

    /// What `linked` leaves to unlink: a link to another root, once the
    /// account's root reads as a different one, or this one once the account
    /// lists this Mac as removed or a member. Nothing else in a pass does: no
    /// Osaurus ID read (the existence cache is cold or a keychain query
    /// failed) or no device list can be a passing misread, and an unlink
    /// signs out every device's push tokens. Signing out of Osaurus ID
    /// unlinks through `forgetLinkedWallet`.
    nonisolated static func staleRoot(linked: Linked?, root: String?, devices: [Device]) -> String? {
        guard let linked, let root, !root.isEmpty else { return nil }
        if root != linked.root { return linked.root }
        guard let me = devices.first(where: \.isSelf), me.revoked || me.role == .member else { return nil }
        return linked.root
    }

    /// Unlinks that can still be sent: the wallet's for any root, the device's only for its own.
    nonisolated static func sendable(_ pending: [String], identityExists: Bool, currentRoot: String?) -> [String] {
        identityExists ? pending : pending.filter { $0 == currentRoot }
    }

    // MARK: State

    var linked: Linked? {
        get { defaults.data(forKey: Self.linkedKey).flatMap { try? JSONDecoder().decode(Linked.self, from: $0) } }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.linkedKey)
            } else {
                defaults.removeObject(forKey: Self.linkedKey)
            }
        }
    }

    var pendingUnlinks: [String] {
        get { defaults.stringArray(forKey: Self.pendingUnlinksKey) ?? [] }
        set {
            if newValue.isEmpty {
                defaults.removeObject(forKey: Self.pendingUnlinksKey)
            } else {
                defaults.set(newValue, forKey: Self.pendingUnlinksKey)
            }
        }
    }

    /// The link the account's iPhones are told about (`router_link`): the
    /// wallet this account's devices act as, for the account as last read.
    var published: SyncDeviceFeedContract.RouterLink? {
        guard let linked, let currentRoot, linked.root == currentRoot else { return nil }
        return SyncDeviceFeedContract.RouterLink(address: linked.wallet, root: linked.root)
    }

    /// The account root as the last pass read it.
    private(set) var currentRoot: String?

    // MARK: Running

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            SyncService.didOpenNotification, SyncService.devicesDidChangeNotification,
            SyncService.didReplaceIdentityNotification,
        ] {
            observers.append(
                center.addObserver(forName: name, object: nil, queue: .main) { _ in
                    MainActor.assumeIsolated { SyncRouterLink.shared.refresh() }
                }
            )
        }
        observers.append(
            center.addObserver(forName: .osaurusIdentityChanged, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { SyncRouterLink.shared.identityChanged() }
            }
        )
        refresh()
    }

    func identityChanged() {
        forgetLinkedWallet()
        refresh()
    }

    /// Another Osaurus ID, or none: whatever landed was another wallet's.
    /// With none left, its link is queued to come off; with another, the
    /// next link moves it.
    func forgetLinkedWallet() {
        identityGeneration += 1
        if let linked {
            if !identityExists(), !pendingUnlinks.contains(linked.root) {
                pendingUnlinks.append(linked.root)
            }
            self.linked = nil
            publishedChanged()
        }
    }

    /// Works out what to send and sends it, one request at a time, until
    /// nothing is left or a request fails (then retried after a wait).
    func refresh() {
        guard running == nil else {
            dirty = true
            return
        }
        retry?.cancel()
        retry = nil
        relink?.cancel()
        relink = nil
        running = Task { @MainActor [weak self] in
            if await self?.drain() == true {
                self?.scheduleRetry()
            } else {
                self?.scheduleRelink()
            }
            self?.running = nil
            if self?.dirty == true {
                self?.dirty = false
                self?.refresh()
            }
        }
    }

    /// One pass: sends until nothing is left or a request fails. Returns whether it failed.
    @discardableResult
    func drain() async -> Bool {
        while !Task.isCancelled {
            guard let snapshot = await snapshot() else {
                lastTarget = nil
                return false
            }
            if currentRoot != snapshot.root {
                currentRoot = snapshot.root
                publishedChanged()
            }
            let identityExists = identityExists()
            let target = Self.target(
                accountVersion: snapshot.version,
                root: snapshot.root,
                devices: snapshot.devices,
                identityExists: identityExists
            )
            if let stale = Self.staleRoot(linked: linked, root: snapshot.root, devices: snapshot.devices) {
                if !pendingUnlinks.contains(stale) { pendingUnlinks.append(stale) }
                linked = nil
                publishedChanged()
            }
            // An unlink that can never be sent (another root's, with no wallet left) is dropped.
            pendingUnlinks = pendingUnlinks.filter {
                Self.sendable([$0], identityExists: identityExists, currentRoot: snapshot.root).count == 1
            }
            lastTarget = target
            let now = self.now()
            let step = Self.nextStep(
                target: target,
                linked: linked,
                pendingUnlinks: pendingUnlinks,
                identityExists: identityExists,
                currentRoot: snapshot.root,
                now: now,
                mayRelink: relinksPausedUntil.map { now >= $0 } ?? true
            )
            guard step != .idle else {
                failures = 0
                return false
            }
            let relinking = Self.isRelink(step, linked: linked)
            do {
                try await perform(step, device: snapshot.signer)
                failures = 0
                if relinking { relinksPausedUntil = nil }
            } catch {
                Self.log.notice(
                    "router link: \(String(describing: step), privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
                )
                if relinking, error is OsaurusIdentityError {
                    // The wallet key couldn't be read for a re-link nothing else asked for. Retrying on a
                    // timer could bring up the keychain's access dialog each time: wait a day, or a relaunch.
                    relinksPausedUntil = now.addingTimeInterval(Self.relinkAfter)
                    failures = 0
                    return false
                }
                failedRelink = relinking
                return true
            }
        }
        return false
    }

    private func perform(_ step: Step, device: @escaping DeviceSigner) async throws {
        switch step {
        case .idle:
            return
        case .unlink(let root, let byDevice):
            do {
                if byDevice {
                    try await api.unlinkWithDevice(root, device)
                } else {
                    try await api.unlinkWithWallet(root)
                }
            } catch OsaurusRouterAPIError.server(_, _, let status) where status == 400 || status == 403 {
                // Refused for good (this Mac no longer on the account's list): retrying can't help.
            }
            pendingUnlinks.removeAll { $0 == root }
            if linked?.root == root {
                linked = nil
                publishedChanged()
            }
        case .link(let target):
            let generation = identityGeneration
            let wallet = try await api.link(target.root, target.devices, device)
            guard generation == identityGeneration else {
                // The Osaurus ID changed while it was in flight: with none left, it comes off;
                // with another, the next link moves it.
                if !identityExists(), !pendingUnlinks.contains(target.root) { pendingUnlinks.append(target.root) }
                return
            }
            let before = published
            linked = Linked(root: target.root, wallet: wallet.lowercased(), devices: target.devices, at: now())
            if published != before { publishedChanged() }
        }
    }

    /// Sends the link again once it is `relinkAfter` old.
    private func scheduleRelink() {
        relink?.cancel()
        relink = nil
        guard
            let delay = Self.relinkDelay(
                linked: linked,
                target: lastTarget,
                pausedUntil: relinksPausedUntil,
                now: now()
            )
        else { return }
        relink = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.relink = nil
            self?.refresh()
        }
    }

    private func scheduleRetry() {
        let delay = Self.retryDelay(failures: failures, relink: failedRelink)
        failures += 1
        retry = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.refresh()
        }
    }

    /// The open core's account. Off the main thread: the core's calls wait on its lock.
    static func liveSnapshot() async -> Snapshot? {
        guard let core = SyncService.shared.core else { return nil }
        let audience = OsaurusRouter.defaultBaseURL.host ?? "router.osaurus.ai"
        let signer: DeviceSigner = { method, path, body in
            try SyncRouterDeviceAuth.value(
                core: core,
                audience: audience,
                method: method,
                pathAndQuery: path,
                body: body
            )
        }
        return await Task.detached(priority: .utility) {
            guard let version = try? core.accountVersion() else { return nil }
            return Snapshot(
                version: version,
                root: try? core.userKey(),
                devices: (try? core.devices()) ?? [],
                signer: signer
            )
        }.value
    }
}
