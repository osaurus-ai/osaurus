//
//  SyncControlListTests.swift
//  OsaurusCoreTests
//
//  Who may steer this Mac (`SyncControlList`): a control value whose
//  signature doesn't verify counts for nothing, a device off the list gets
//  its run declined, and the first list holds the devices already in the
//  account.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct SyncControlListTests {
    private final class Recorder<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [T] = []
        func append(_ new: [T]) { lock.withLock { items += new } }
        var all: [T] { lock.withLock { items } }
    }

    private func waitUntil(
        _ what: String,
        timeout: TimeInterval = 20,
        _ condition: () throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while try !condition() {
            if Date() > deadline {
                Issue.record("timed out waiting for \(what)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func device(_ id: String, platform: String = "ios", revoked: Bool = false, isSelf: Bool = false) -> Device {
        Device(
            id: id, user: "u", name: id, platform: platform, lastSeenMs: nil, revoked: revoked, isSelf: isSelf,
            role: nil, addedBy: nil, addedMs: nil, pending: false)
    }

    private func conversation(_ entries: [AppDataEntry]) -> Conversation {
        Conversation(
            scope: "scope", kind: .conversation, title: "t", pinned: false, sortOrder: nil, archived: false,
            lastActivityHlc: 0, lastPreview: nil, unread: 0, myRole: nil, members: [], replication: .synced,
            createdMs: 0, messageCount: 0, tags: [], appData: entries, readOnly: false,
            fromLeftAccount: false)
    }

    // MARK: - Signatures

    @Test func aControlValueWithAnInvalidSignatureIsIgnored() throws {
        let devices = [device("p1")]
        let allowed = SyncControlList(allowed: ["p1"])
        func trusted(_ signature: SyncHostedRunContract.SignatureState) -> Bool {
            SyncHostedRunContract.isTrustedSigner(signature, me: "mac", devices: devices, allowed: allowed)
        }
        #expect(!trusted(.invalid), "not taken for an unsigned value")
        #expect(trusted(.signed(by: "P1")))
        #expect(!trusted(.unsigned), "an unsigned value names no device to check")

        // An entry the app builds has no signature state and reads by its author.
        let stop = SyncHostedRunContract.RunControl(stop: "turn-1", stopMs: 1)
        var entry = AppDataEntry(
            namespace: SyncHostedRunContract.runNamespace, bytes: try SyncHostedRunContract.encode(stop))
        entry.authorDevice = "p1"
        #expect(SyncHostedRunContract.signatureState(of: entry) == .signed(by: "p1"))
        entry.authorDevice = nil
        #expect(SyncHostedRunContract.signatureState(of: entry) == .unsigned)

        // An invalid one wins over any author.
        #expect(SyncHostedRunContract.signatureState(invalid: true, author: "p1") == .invalid)
        #expect(SyncHostedRunContract.signatureState(invalid: true, author: nil) == .invalid)
        #expect(SyncHostedRunContract.signatureState(invalid: false, author: "p1") == .signed(by: "p1"))
        #expect(SyncHostedRunContract.signatureState(invalid: false, author: nil) == .unsigned)
    }

    @Test func theCoresSignatureStateDecides() throws {
        let stop = SyncHostedRunContract.RunControl(stop: "turn-1", stopMs: 1)
        func entry(_ signature: AppDataSignatureState, author: String?) throws -> AppDataEntry {
            var entry = AppDataEntry(
                namespace: SyncHostedRunContract.runNamespace, bytes: try SyncHostedRunContract.encode(stop))
            entry.signature = signature
            entry.authorDevice = author
            return entry
        }
        #expect(SyncHostedRunContract.signatureState(of: try entry(.signed, author: "p1")) == .signed(by: "p1"))
        #expect(SyncHostedRunContract.signatureState(of: try entry(.unsigned, author: nil)) == .unsigned)
        #expect(SyncHostedRunContract.signatureState(of: try entry(.invalid, author: nil)) == .invalid)

        // The core names no author for an invalid signature, which used to read as unsigned and count.
        let read = SyncHostedRunContract.readFromAllowedDevice(
            SyncHostedRunContract.RunControl.self, SyncHostedRunContract.runNamespace,
            from: conversation([try entry(.invalid, author: nil)]), me: "mac", devices: [device("p1")],
            allowed: SyncControlList(allowed: ["p1"]))
        #expect(read == nil)
    }

    @Test func controlValuesCountOnlyFromDevicesOnTheList() throws {
        let devices = [device("p1"), device("p2"), device("old", revoked: true)]
        let allowed = SyncControlList(allowed: ["p1", "old"])
        let stop = SyncHostedRunContract.RunControl(stop: "turn-1", stopMs: 1)
        func control(signedBy signer: String?) throws -> SyncHostedRunContract.RunControl? {
            var entry = AppDataEntry(
                namespace: SyncHostedRunContract.runNamespace, bytes: try SyncHostedRunContract.encode(stop))
            entry.authorDevice = signer
            return SyncHostedRunContract.readFromAllowedDevice(
                SyncHostedRunContract.RunControl.self, SyncHostedRunContract.runNamespace,
                from: conversation([entry]), me: "mac", devices: devices, allowed: allowed)
        }
        #expect(try control(signedBy: "p1") == stop)
        #expect(try control(signedBy: "mac") == stop, "this Mac is always allowed")
        #expect(try control(signedBy: "p2") == nil, "in the account, not on this Mac's list")
        #expect(try control(signedBy: "old") == nil, "on the list, but removed from the account")
        #expect(try control(signedBy: "stranger") == nil)

        #expect(SyncHostRunner.mayControl("P1", me: "mac", devices: devices, allowed: allowed))
        #expect(SyncHostRunner.mayControl("mac", me: "mac", devices: devices, allowed: allowed))
        #expect(!SyncHostRunner.mayControl("p2", me: "mac", devices: devices, allowed: allowed))
        #expect(!SyncHostRunner.mayControl(nil, me: "mac", devices: devices, allowed: allowed))
    }

    @Test func anAttentionAnswerFromADeviceOffTheListIsIgnored() throws {
        let now = SyncHostedRunContract.nowMs()
        let answers = SyncDeviceFeedContract.AttentionAnswers(answers: ["a": .init(action: "approve", answeredMs: now)])
        var allowedEntry = AppDataEntry(
            namespace: SyncDeviceFeedContract.attentionAnswerNamespace(device: "p1"),
            bytes: try SyncHostedRunContract.encode(answers))
        allowedEntry.authorDevice = "p1"
        var otherEntry = AppDataEntry(
            namespace: SyncDeviceFeedContract.attentionAnswerNamespace(device: "p2"),
            bytes: try SyncHostedRunContract.encode(answers))
        otherEntry.authorDevice = "p2"
        let allowed = SyncControlList(allowed: ["p1"])
        let names = SyncDeviceFeedContract.deviceNames([device("p1"), device("p2")]).filter { allowed.contains($0.key) }
        let entries = SyncAttentionFeed.answers(
            in: conversation([allowedEntry, otherEntry]), deviceNames: names)
        #expect(entries.map(\.device) == ["p1"])
    }

    // MARK: - The list

    @Test func theFirstListHoldsTheDevicesAlreadyInTheAccount() async throws {
        try await ChatHistoryTestStorage.run {
            SyncControlStore.resetCacheForTests()
            defer { SyncControlStore.resetCacheForTests() }
            let devices = [
                device("mac", platform: "macos", isSelf: true), device("p1"), device("m2", platform: "macos"),
                device("old", revoked: true),
            ]
            #expect(SyncControlStore.load() == nil)
            #expect(SyncControlStore.current(seedingFrom: []) == SyncControlList())
            #expect(SyncControlStore.load() == nil, "nothing is saved before the account's devices load")

            let seeded = SyncControlStore.current(seedingFrom: devices)
            #expect(seeded.allowed == ["p1", "m2"])
            #expect(
                SyncControlStore.current(seedingFrom: devices + [device("later")]) == seeded,
                "a device that joins afterwards isn't added by seeding")
            SyncControlStore.resetCacheForTests()
            #expect(SyncControlStore.load() == seeded, "saved")

            SyncControlStore.setAllowed(true, device: "LATER", devices: devices)
            SyncControlStore.setAllowed(false, device: "p1", devices: devices)
            SyncControlStore.resetCacheForTests()
            #expect(SyncControlStore.load()?.allowed == ["m2", "later"])
        }
    }

    // MARK: - Hosted runs

    /// Opens this Mac's core and a second device paired with it over loopback.
    private func pairedCores() async throws -> (mac: SyncCore, peer: SyncCore) {
        let mac = try SyncService.shared.open()
        try await mac.resume()
        let directory = OsaurusPaths.root().appendingPathComponent("other-mac/sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var network = localNetworkConfig()
        network.enabled = true
        let peer = try SyncCore.open(
            dataDirectory: directory,
            deviceName: "Other Mac",
            network: network,
            keyStore: SyncKeyStores.make(dataDirectory: directory)
        )
        let events = Recorder<CoreEvent>()
        peer.setListener { events.append([$0]) }
        try mac.addPeerAddress(address: #require(peer.localAddress()))
        try peer.addPeerAddress(address: #require(mac.localAddress()))
        let offer = try mac.pairingOffer(ttlMs: 300_000)
        try await peer.pairWithOffer(payload: offer.payload)
        try await SyncTestPairing.confirm(host: mac, joiner: peer)
        try await waitUntil("paired") {
            events.all.contains { if case .paired = $0 { return true } else { return false } }
        }
        return (mac, peer)
    }

    private func requestRun(on host: String, from core: SyncCore, scope: String) throws {
        var turn = ChatTurnData(role: .user, content: "Summarize the report", createdAt: Date())
        turn.hostRun = HostRunRequest(device: host)
        let encoded = try SyncConversationMapper.encode(turn: turn, toolName: nil)
        _ = try core.sendMessage(
            scope: scope,
            message: OutgoingMessage(
                role: encoded.role,
                content: encoded.content,
                attachments: [],
                replyTo: nil,
                asAgent: nil,
                toolCallId: nil,
                toolName: nil,
                appData: [AppDataWrite(namespace: SyncConversationMapper.turnNamespace, bytes: encoded.appData, attachments: [])]
            )
        )
        core.syncNow()
    }

    @Test func aDeviceOffTheListGetsADeclinedRun() async throws {
        try await ChatHistoryTestStorage.run {
            SyncControlStore.resetCacheForTests()
            let (mac, peer) = try await pairedCores()
            let runner = SyncHostRunner.shared
            defer {
                runner._resetForTesting()
                SyncService.shared.close()
                SyncControlStore.resetCacheForTests()
            }
            // Past the list, a request is declined for this instead, so no agent runs here.
            var configuration = SyncConfigurationStore.load()
            configuration.hostAgentsForOtherDevices = false
            SyncConfigurationStore.save(configuration)

            let peerKey = peer.deviceKey()
            try await waitUntil("the Mac lists the other device") {
                SyncService.shared.devices.contains { $0.id == peerKey && !$0.revoked }
            }
            try await waitUntil("allowed, as paired from this Mac") {
                SyncControlStore.load()?.contains(peerKey) == true
            }
            SyncControlStore.setAllowed(false, device: peerKey, devices: SyncService.shared.devices)

            let store = SyncConversationStore.shared
            let session = ChatSessionData(
                id: UUID(), title: "Report", createdAt: Date(), updatedAt: Date(),
                turns: [
                    ChatTurnData(role: .user, content: "Hi", createdAt: Date()),
                    ChatTurnData(role: .assistant, content: "Hello", createdAt: Date()),
                ],
                agentId: UUID(), source: .chat, hostDevice: mac.deviceKey())
            try store.saveSession(session)
            let scope = try #require(store.scope(forSession: session.id))
            try await waitUntil("the chat on the other device") { try peer.conversation(scope: scope) != nil }

            runner._resetForTesting()
            runner.start()
            try requestRun(on: mac.deviceKey(), from: peer, scope: scope)
            try await waitUntil("declined") { (store.loadSession(id: session.id)?.turns.count ?? 0) == 4 }
            let reply = try #require(store.loadSession(id: session.id)?.turns.last)
            #expect(reply.role == .assistant)
            #expect(reply.terminalStopReason == SyncHostedRunContract.declinedStopReason)
            #expect(reply.content.contains("Can Use This Mac"))

            // Back on the list, the next request gets past it.
            SyncControlStore.setAllowed(true, device: peerKey, devices: SyncService.shared.devices)
            try requestRun(on: mac.deviceKey(), from: peer, scope: scope)
            try await waitUntil("answered") { (store.loadSession(id: session.id)?.turns.count ?? 0) == 6 }
            let next = try #require(store.loadSession(id: session.id)?.turns.last)
            #expect(next.terminalStopReason == SyncHostedRunContract.declinedStopReason)
            #expect(next.content.contains("Run Agents for My Other Devices"), "declined only because hosting is off")
            try await peer.close()
        }
    }
}
