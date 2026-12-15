//
//  SyncRouterLinkTests.swift
//  OsaurusCoreTests
//
//  Linking a version 2 Sync account to the Osaurus ID on the router: what
//  is linked and when, removed devices leaving the list, unlinking after
//  signing out (with the device key) and after the root changed (with the
//  wallet), retries keeping their place, and the device signature a real
//  core makes.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncRouterLinkTests {
    private static func device(
        _ id: String,
        isSelf: Bool = false,
        role: DeviceRole = .member,
        revoked: Bool = false,
        pending: Bool = false
    ) -> Device {
        Device(
            id: id,
            user: "u",
            name: id,
            platform: isSelf ? "macOS" : "iOS",
            lastSeenMs: nil,
            revoked: revoked,
            isSelf: isSelf,
            role: role,
            addedBy: nil,
            addedMs: nil,
            wipe: revoked ? .unconfirmed : .notRemoved,
            pending: pending
        )
    }

    private static let mac = device("mac", isSelf: true, role: .admin)
    private static let phone = device("phone")

    // MARK: - What is linked

    @Test
    func onlyAVersion2AdminMacWithAnOsaurusIDLinks() {
        let devices = [Self.mac, Self.phone]
        #expect(
            SyncRouterLink.target(accountVersion: 2, root: "r", devices: devices, identityExists: true)
                == .init(root: "r", devices: ["mac", "phone"])
        )
        #expect(SyncRouterLink.target(accountVersion: 1, root: "r", devices: devices, identityExists: true) == nil)
        #expect(SyncRouterLink.target(accountVersion: 2, root: "r", devices: devices, identityExists: false) == nil)
        #expect(SyncRouterLink.target(accountVersion: 2, root: nil, devices: devices, identityExists: true) == nil)
        let memberMac = Self.device("mac", isSelf: true, role: .member)
        #expect(
            SyncRouterLink.target(accountVersion: 2, root: "r", devices: [memberMac, Self.phone], identityExists: true)
                == nil
        )
        let removedMac = Self.device("mac", isSelf: true, role: .admin, revoked: true)
        #expect(
            SyncRouterLink.target(
                accountVersion: 2,
                root: "r",
                devices: [removedMac, Self.phone],
                identityExists: true
            )
                == nil
        )
    }

    @Test
    func removedAndPendingDevicesAreNotListed() {
        let devices = [
            Self.device("b-phone"), Self.mac, Self.device("a-removed", revoked: true),
            Self.device("c-waiting", pending: true),
        ]
        let target = SyncRouterLink.target(accountVersion: 2, root: "r", devices: devices, identityExists: true)
        #expect(target?.devices == ["b-phone", "mac"])
    }

    @Test
    func aLongListKeepsThisMac() {
        let others = (0 ..< 80).map { Self.device(String(format: "a%02d", $0)) }
        let target = SyncRouterLink.target(
            accountVersion: 2,
            root: "r",
            devices: others + [Self.device("zz-mac", isSelf: true, role: .admin)],
            identityExists: true
        )
        #expect(target?.devices.count == SyncRouterLink.maxDevices)
        #expect(target?.devices.contains("zz-mac") == true)
    }

    @Test
    func unlinksComeFirstAndOnlyWhenTheyCanBeSent() {
        let target = SyncRouterLink.Target(root: "new", devices: ["mac"])
        let linked = SyncRouterLink.Linked(root: "new", wallet: "0xa", devices: ["mac"])
        #expect(
            SyncRouterLink.nextStep(
                target: target,
                linked: linked,
                pendingUnlinks: ["old"],
                identityExists: true,
                currentRoot: "new"
            )
                == .unlink(root: "old", byDevice: false)
        )
        // Without the wallet only this Mac's own account can be unlinked, with its device key.
        #expect(
            SyncRouterLink.nextStep(
                target: nil,
                linked: nil,
                pendingUnlinks: ["old", "new"],
                identityExists: false,
                currentRoot: "new"
            )
                == .unlink(root: "new", byDevice: true)
        )
        #expect(
            SyncRouterLink.nextStep(
                target: nil,
                linked: nil,
                pendingUnlinks: ["old"],
                identityExists: false,
                currentRoot: "new"
            )
                == .idle
        )
        #expect(
            SyncRouterLink.nextStep(
                target: target,
                linked: linked,
                pendingUnlinks: [],
                identityExists: true,
                currentRoot: "new"
            ) == .idle
        )
        #expect(
            SyncRouterLink.nextStep(
                target: .init(root: "new", devices: ["mac", "phone"]),
                linked: linked,
                pendingUnlinks: [],
                identityExists: true,
                currentRoot: "new"
            ) == .link(.init(root: "new", devices: ["mac", "phone"]))
        )
    }

    // MARK: - Sending

    private final class Router: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        private var _failing = false
        /// Runs while a link is in flight, before it lands.
        var duringLink: (@MainActor @Sendable () -> Void)?
        var calls: [String] { lock.withLock { _calls } }
        var failing: Bool {
            get { lock.withLock { _failing } }
            set { lock.withLock { _failing = newValue } }
        }

        func record(_ call: String) throws {
            try lock.withLock {
                if _failing { throw OsaurusRouterAPIError.transport("offline") }
                _calls.append(call)
            }
        }

        var api: SyncRouterLink.API {
            SyncRouterLink.API(
                link: { root, devices, device in
                    _ = try device("PUT", "/sync/link", Data())
                    if let duringLink = self.duringLink { await duringLink() }
                    try self.record("link \(root) \(devices.joined(separator: ","))")
                    return "0xABC"
                },
                unlinkWithWallet: { root in try self.record("unlink-wallet \(root)") },
                unlinkWithDevice: { root, device in
                    _ = try device("DELETE", "/sync/link", Data())
                    try self.record("unlink-device \(root)")
                }
            )
        }
    }

    @MainActor
    private final class Account {
        var version: UInt32 = 2
        var root: String? = "root1"
        var devices: [Device] = [SyncRouterLinkTests.mac, SyncRouterLinkTests.phone]
        var identity = true
        var published = 0
    }

    private func link(_ router: Router, _ account: Account, defaults: UserDefaults) -> SyncRouterLink {
        SyncRouterLink(
            defaults: defaults,
            api: router.api,
            snapshot: {
                SyncRouterLink.Snapshot(
                    version: account.version,
                    root: account.root,
                    devices: account.devices,
                    signer: { _, _, _ in "signed" }
                )
            },
            identityExists: { account.identity },
            publishedChanged: { account.published += 1 }
        )
    }

    private func freshDefaults() -> UserDefaults {
        let name = "SyncRouterLinkTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test
    func linksOnceAndAgainWhenADeviceIsRemoved() async {
        let router = Router()
        let account = Account()
        let defaults = freshDefaults()
        let link = link(router, account, defaults: defaults)

        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone"])
        #expect(link.published == SyncDeviceFeedContract.RouterLink(address: "0xabc", root: "root1"))
        #expect(await link.drain() == false)
        #expect(router.calls.count == 1, "nothing changed: nothing sent")

        account.devices = [Self.mac, Self.device("phone", revoked: true)]
        #expect(await link.drain() == false)
        #expect(router.calls.last == "link root1 mac")

        // What landed is kept across launches.
        let relaunched = self.link(router, account, defaults: defaults)
        #expect(await relaunched.drain() == false)
        #expect(router.calls.count == 2)
    }

    @Test
    func aFailedLinkIsRetriedAndNothingIsRecordedUntilItLands() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        router.failing = true
        #expect(await link.drain() == true)
        #expect(link.linked == nil)
        #expect(link.published == nil)
        router.failing = false
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone"])
    }

    @Test
    func signingOutUnlinksWithTheDeviceKeyUntilItLands() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)

        account.identity = false
        router.failing = true
        link.forgetLinkedWallet()
        #expect(await link.drain() == true)
        #expect(link.pendingUnlinks == ["root1"])
        #expect(link.published == nil)

        router.failing = false
        #expect(await link.drain() == false)
        #expect(router.calls.last == "unlink-device root1")
        #expect(link.pendingUnlinks.isEmpty)
    }

    @Test
    func aPassThatMisreadsTheAccountKeepsTheLink() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        let landed = link.published

        // A cold existence cache, a failed device list read, an unreadable root: no unlink.
        account.identity = false
        #expect(await link.drain() == false)
        account.identity = true
        account.devices = []
        #expect(await link.drain() == false)
        account.devices = [Self.mac, Self.phone]
        account.root = nil
        #expect(await link.drain() == false)
        account.root = "root1"
        #expect(await link.drain() == false)

        #expect(router.calls == ["link root1 mac,phone"])
        #expect(link.pendingUnlinks.isEmpty)
        #expect(link.published == landed)

        // Signing out still unlinks.
        account.identity = false
        link.forgetLinkedWallet()
        #expect(await link.drain() == false)
        #expect(router.calls.last == "unlink-device root1")
    }

    @Test
    func signingOutWhileTheFirstLinkIsInFlightUnlinksIt() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        router.duringLink = {
            router.duringLink = nil
            account.identity = false
            link.forgetLinkedWallet()
        }
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone", "unlink-device root1"])
        #expect(link.linked == nil)
        #expect(link.pendingUnlinks.isEmpty)
        #expect(link.published == nil)
    }

    @Test
    func signingOutWhileARelinkIsInFlightLeavesNothingPublished() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        account.devices = [Self.mac]
        router.duringLink = {
            router.duringLink = nil
            account.identity = false
            link.forgetLinkedWallet()
        }
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone", "link root1 mac", "unlink-device root1"])
        #expect(link.linked == nil)
        #expect(link.published == nil)
    }

    @Test
    func aMacRemovedFromTheAccountUnlinks() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        account.devices = [Self.device("mac", isSelf: true, role: .admin, revoked: true), Self.phone]
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone", "unlink-wallet root1"])
        #expect(link.published == nil)
    }

    @Test
    func anUnlinkTheRouterRefusesForGoodIsDropped() async {
        let router = Router()
        let account = Account()
        let defaults = freshDefaults()
        let refusing = SyncRouterLink(
            defaults: defaults,
            api: SyncRouterLink.API(
                link: { _, _, _ in "0xabc" },
                unlinkWithWallet: { _ in },
                unlinkWithDevice: { _, _ in
                    throw OsaurusRouterAPIError.server(code: "SYNC_DEVICE_NOT_LINKED", message: "", status: 403)
                }
            ),
            snapshot: {
                SyncRouterLink.Snapshot(
                    version: account.version,
                    root: account.root,
                    devices: account.devices,
                    signer: { _, _, _ in "signed" }
                )
            },
            identityExists: { account.identity },
            publishedChanged: {}
        )
        #expect(await refusing.drain() == false)
        account.identity = false
        refusing.forgetLinkedWallet()
        #expect(await refusing.drain() == false)
        #expect(refusing.pendingUnlinks.isEmpty)
        #expect(router.calls.isEmpty)
    }

    @Test
    func anotherOsaurusIDRelinksWithoutUnlinking() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        link.forgetLinkedWallet()
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone", "link root1 mac,phone"])
        #expect(link.pendingUnlinks.isEmpty)
    }

    @Test
    func aNewRootUnlinksTheOldWithTheWalletThenLinksTheNew() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        account.root = "root2"
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone", "unlink-wallet root1", "link root2 mac,phone"])
        #expect(link.published?.root == "root2")
    }

    @Test
    func anOldRootWithNoWalletLeftIsDropped() async {
        let router = Router()
        let account = Account()
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        account.root = "root2"
        account.identity = false
        #expect(await link.drain() == false)
        #expect(router.calls == ["link root1 mac,phone"])
        #expect(link.pendingUnlinks.isEmpty)
    }

    @Test
    func version1AccountsNeverCallTheRouter() async {
        let router = Router()
        let account = Account()
        account.version = 1
        let link = link(router, account, defaults: freshDefaults())
        #expect(await link.drain() == false)
        #expect(router.calls.isEmpty)
    }

    // MARK: - The device signature

    @Test
    func theClaimIsSortedJSONOfTheRequest() throws {
        let claim = try SyncRouterDeviceAuth.claim(
            audience: "router.osaurus.ai",
            method: "put",
            pathAndQuery: "/sync/link?x=1",
            body: Data()
        )
        #expect(
            String(decoding: claim, as: UTF8.self)
                == #"{"aud":"router.osaurus.ai","body_sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","method":"PUT","path":"/sync/link?x=1","v":1}"#
        )
    }

    @Test
    func aVersion2CoreSignsARouterRequest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-router-link-\(UUID().uuidString)/sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        var network = localNetworkConfig()
        network.enabled = false
        let core = try SyncCore.open(
            dataDirectory: directory,
            deviceName: "Mac",
            platform: .macOs,
            network: network,
            keyStore: SyncKeyStores.make(dataDirectory: directory)
        )
        defer { Task { try? await core.close() } }
        _ = try core.upgradeAccount(rootEntropy: Data((0 ..< 32).map { UInt8($0) }))

        let body = Data(#"{"root":"r"}"#.utf8)
        let value = try SyncRouterDeviceAuth.value(
            core: core,
            audience: "router.osaurus.ai",
            method: "DELETE",
            pathAndQuery: "/sync/link",
            body: body
        )
        let bytes = try #require(Data(base64Encoded: value))
        // The core's push send request: the marker as its grant, an alert, no collapse id, then the claim.
        let marker = SyncRouterDeviceAuth.marker
        #expect(bytes.prefix(1 + marker.count) == Data([UInt8(marker.count)]) + marker)
        #expect(bytes[1 + marker.count] == 0)
        #expect(bytes[2 + marker.count] == 0)
        let claim = try SyncRouterDeviceAuth.claim(
            audience: "router.osaurus.ai",
            method: "DELETE",
            pathAndQuery: "/sync/link",
            body: body
        )
        #expect(bytes.range(of: claim) != nil)
        #expect(bytes.range(of: Data(try core.userKey().hexBytes)) != nil, "the chain to the root")
    }
}

extension String {
    fileprivate var hexBytes: [UInt8] {
        stride(from: 0, to: count, by: 2).compactMap {
            let start = index(startIndex, offsetBy: $0)
            return UInt8(self[start ..< index(start, offsetBy: 2)], radix: 16)
        }
    }
}
