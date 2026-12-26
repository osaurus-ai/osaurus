//
//  SyncLiveAnswerTests.swift
//  OsaurusCoreTests
//
//  Answers from the user's other devices that steer this Mac when they're
//  read. Attention answers, owner approvals in served chats and call answers
//  count only from their device's own namespace, signed by that device, while
//  it's still in the account. A hosted run's stop, tool approvals and secret
//  answers count only signed by a current device on this Mac's list, and only
//  for the run, approval or prompt they name. Manage requests count only from
//  their device's own namespace, signed by that device, a current device on
//  this Mac's list; one of the user's devices off the list is told so.
//

import Foundation
import OsaurusSync
import Testing

@testable import OsaurusCore

@MainActor
struct SyncLiveAnswerTests {
    private func device(_ id: String, revoked: Bool = false) -> Device {
        Device(
            id: id, user: "u", name: id, platform: "ios", lastSeenMs: nil, revoked: revoked, isSelf: false,
            role: nil, addedBy: nil, addedMs: nil, pending: false)
    }

    private func conversation(_ entries: [AppDataEntry]) -> Conversation {
        Conversation(
            scope: "scope", kind: .conversation, title: "t", pinned: false, sortOrder: nil, archived: false,
            lastActivityHlc: 0, lastPreview: nil, unread: 0, myRole: nil, members: [], replication: .synced,
            createdMs: 0, messageCount: 0, tags: [], appData: entries, readOnly: false,
            fromLeftAccount: false)
    }

    private func entry<T: Encodable>(_ namespace: String, _ value: T, signedBy signer: String?) throws -> AppDataEntry {
        var entry = AppDataEntry(namespace: namespace, bytes: try SyncHostedRunContract.encode(value))
        entry.authorDevice = signer
        return entry
    }

    /// The account: `active` and `other` are in it, `removed` was, and `member` is someone else's device.
    private var devices: [Device] { [device("active"), device("removed", revoked: true), device("other")] }

    @Test func anAttentionAnswerCountsOnlySignedByAnActiveDeviceInItsOwnNamespace() throws {
        let now = SyncHostedRunContract.nowMs()
        func answers(_ id: String) -> SyncDeviceFeedContract.AttentionAnswers {
            SyncDeviceFeedContract.AttentionAnswers(answers: [id: .init(action: "approve", answeredMs: now)])
        }
        let ns = SyncDeviceFeedContract.attentionAnswerNamespace(device:)
        let stored = conversation([
            try entry(ns("unsigned"), answers("unsigned"), signedBy: nil),
            try entry(SyncDeviceFeedContract.attentionAnswerNamespace, answers("shared"), signedBy: "active"),
            try entry(ns("removed"), answers("removed"), signedBy: "removed"),
            try entry(ns("other"), answers("forged"), signedBy: "active"),
            try entry(ns("member"), answers("member"), signedBy: "member"),
            try entry(ns("active"), answers("active"), signedBy: "active"),
        ])
        var names = SyncDeviceFeedContract.deviceNames(devices)
        names["unsigned"] = "Unsigned"
        let read = SyncAttentionFeed.answers(in: stored, deviceNames: names)
        #expect(read.map(\.id) == ["active"])
        #expect(read.first?.device == "active")

        let center = AttentionCenter(channels: [])
        var settled: [AttentionResolution] = []
        let id = center.raise(AttentionItem(kind: .toolApproval, title: "Allow?")) { settled.append($0) }
        let unsigned = conversation([try entry(ns("active"), answers(id.uuidString), signedBy: nil)])
        var applied: Set<String> = []
        SyncAttentionFeed.apply(
            SyncAttentionFeed.answers(in: unsigned, deviceNames: names), applied: &applied, center: center, nowMs: now)
        #expect(settled.isEmpty, "an unsigned answer settles nothing")
        let signed = conversation([try entry(ns("active"), answers(id.uuidString), signedBy: "active")])
        SyncAttentionFeed.apply(
            SyncAttentionFeed.answers(in: signed, deviceNames: names), applied: &applied, center: center, nowMs: now)
        #expect(settled.map(\.outcome) == [.approved])
    }

    @Test func anOwnerApprovalCountsOnlySignedByAnActiveDeviceInItsOwnNamespace() throws {
        typealias Contract = SyncServedChatsContract
        func answers(_ id: String) -> Contract.Answers {
            Contract.Answers(answers: [id: Contract.AnswerEntry(answer: .approved, answeredMs: 1)])
        }
        let ns = Contract.answerNamespace(device:)
        let stored = conversation([
            try entry(ns("unsigned"), answers("unsigned"), signedBy: nil),
            try entry(ns("removed"), answers("removed"), signedBy: "removed"),
            try entry(ns("other"), answers("forged"), signedBy: "active"),
            try entry(ns("member"), answers("member"), signedBy: "member"),
            try entry(ns("active"), answers("active"), signedBy: "active"),
        ])
        let read = Contract.answers(in: stored)
        #expect(read.keys.sorted() == ["active", "member", "removed"], "only sets their own device signed")
        var names = SyncDeviceFeedContract.deviceNames(devices)
        names["unsigned"] = "Unsigned"
        #expect(Contract.firstAnswers(read, deviceNames: names).map(\.id) == ["active"])
    }

    @Test func aCallAnswerCountsOnlySignedByAnActiveDeviceThatRang() throws {
        let call = SyncDeviceFeedContract.CallAnswer(callId: "call", outcome: "answered", atMs: 1)
        let prefix = SyncDeviceFeedContract.callAnswerNamespacePrefix
        let stored = conversation([
            try entry(prefix + "unsigned", call, signedBy: nil),
            try entry(prefix + "other", call, signedBy: "active"),
            try entry(prefix + "removed", call, signedBy: "removed"),
            try entry(prefix + "member", call, signedBy: "member"),
            try entry(prefix + "active", call, signedBy: "active"),
        ])
        let byDevice = SyncDeviceFeedContract.perDevice(
            SyncDeviceFeedContract.CallAnswer.self, prefix: prefix, in: stored, writtenByThatDevice: true,
            signedOnly: true)
        #expect(byDevice.keys.sorted() == ["active", "member", "removed"], "only answers their own device signed")
        let answers = byDevice.mapValues(\.outcome)
        let counted = SyncAgentCalls.counted(
            answers, rang: ["active", "removed", "member", "unsigned"], me: "mac", devices: devices)
        #expect(counted == ["active": "answered"], "a device removed while it rang, or not the user's, doesn't answer")
        #expect(SyncAgentCalls.counted(answers, rang: ["other"], me: "mac", devices: devices).isEmpty)
    }

    // MARK: - Hosted runs

    /// The account for hosted runs: `active` and `offList` are in it, only `active` and `removed` are on this Mac's list.
    private var hostDevices: [Device] { [device("active"), device("removed", revoked: true), device("offList")] }
    private var hostAllowed: SyncControlList { SyncControlList(allowed: ["active", "removed"]) }
    /// Every signer an answer can have, and whether it counts: unsigned, a removed device, one off the list,
    /// another user's device, and an active device on the list.
    private let signers: [(String?, Bool)] = [(nil, false), ("removed", false), ("offList", false), ("member", false), ("active", true)]

    @Test func aRunStopCountsOnlySignedByAnActiveDeviceOnTheListForThatRun() throws {
        func stops(_ stop: String, signedBy signer: String?, turn: String) throws -> Bool {
            let value = SyncHostedRunContract.RunControl(stop: stop, stopMs: 1)
            let control = SyncHostedRunContract.readFromAllowedDevice(
                SyncHostedRunContract.RunControl.self, SyncHostedRunContract.runNamespace,
                from: conversation([try entry(SyncHostedRunContract.runNamespace, value, signedBy: signer)]),
                me: "mac", devices: hostDevices, allowed: hostAllowed)
            return SyncHostRunner.stops(control, turnId: turn)
        }
        for (signer, counts) in signers {
            #expect(try stops("turn-1", signedBy: signer, turn: "turn-1") == counts, "signed by \(signer ?? "nobody")")
        }
        #expect(try !stops("turn-1", signedBy: "active", turn: "turn-2"), "an earlier run's stop, read for a later run")
    }

    @Test func aSecretAnswerCountsOnlySignedByAnActiveDeviceOnTheListForThatPrompt() async throws {
        let queue = SyncSecretPromptQueue.shared
        let scope = "scope-\(UUID().uuidString)"
        func ask() async throws -> (SyncSecretPromptQueue.Request, Task<String?, Never>) {
            let waiting = Task { @MainActor in
                await queue.request(scope: scope, key: "TOKEN", description: "", instructions: "")
            }
            let deadline = Date().addingTimeInterval(20)
            while queue.pending(scope: scope).isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            return (try #require(queue.pending(scope: scope).first), waiting)
        }
        func answer(_ prompt: SyncSecretPromptQueue.Request, signedBy signer: String?) throws -> Conversation {
            let id = prompt.id.uuidString.lowercased()
            let sealed = try PairingKeyEnvelope.seal(
                secret: "sk-\(id)", recipientPublicKeyBase64url: prompt.sealKey,
                info: SyncHostedRunContract.promptSealInfo(id))
            let answers = SyncHostedRunContract.PromptAnswers(answers: [id: .init(sealed: sealed)])
            return conversation([try entry(SyncHostedRunContract.promptAnswerNamespace, answers, signedBy: signer)])
        }
        func apply(_ conversation: Conversation) {
            SyncHostRunner.applyAnswers(
                scope: scope, conversation: conversation, me: "mac", devices: hostDevices, allowed: hostAllowed,
                deviceLabel: "Your iPhone")
        }

        let (first, firstValue) = try await ask()
        for (signer, counts) in signers where !counts {
            apply(try answer(first, signedBy: signer))
            #expect(queue.pending(scope: scope).map(\.id) == [first.id], "signed by \(signer ?? "nobody")")
        }
        let earlier = try answer(first, signedBy: "active")
        apply(earlier)
        #expect(await firstValue.value == "sk-\(first.id.uuidString.lowercased())")

        let (second, secondValue) = try await ask()
        apply(earlier)
        #expect(queue.pending(scope: scope).map(\.id) == [second.id], "the earlier prompt's answer, read for a later one")
        apply(try answer(second, signedBy: "active"))
        #expect(await secondValue.value == "sk-\(second.id.uuidString.lowercased())")
    }

    // MARK: - Manage requests

    @Test func aManageRequestCountsOnlySignedByAnActiveDeviceOnTheListInItsOwnNamespace() async throws {
        let now = SyncHostedRunContract.nowMs()
        // `second` is a current device on the list too, so a list in its namespace counts only signed by it.
        let devices = hostDevices + [device("second")]
        let allowed = SyncControlList(allowed: ["active", "removed", "second"])
        func requests(_ id: String) -> SyncDeviceFeedContract.ManageRequests {
            SyncDeviceFeedContract.ManageRequests(requests: [
                .init(id: id, op: .setFavorite, key: "m", favorite: true, requestedMs: now),
                .init(id: id + "-call", op: .cancelCallback, requestedMs: now),
            ])
        }
        let ns = SyncDeviceFeedContract.manageRequestNamespace(device:)
        let refused: [(String, AppDataEntry)] = [
            ("unsigned", try entry(ns("active"), requests("unsigned"), signedBy: nil)),
            (
                "the shared list",
                try entry(SyncDeviceFeedContract.manageRequestNamespace, requests("shared"), signedBy: "active")
            ),
            ("a removed device", try entry(ns("removed"), requests("removed"), signedBy: "removed")),
            ("a device off the list", try entry(ns("offList"), requests("offList"), signedBy: "offList")),
            ("another user's device", try entry(ns("member"), requests("member"), signedBy: "member")),
            ("another device's namespace", try entry(ns("second"), requests("second"), signedBy: "active")),
        ]
        typealias Results = [String: SyncDeviceFeedContract.ManageResult]
        // What runs, and which devices are answered in their own namespace.
        func run(_ entries: [AppDataEntry]) async -> (ran: [String], answered: [String: Results]) {
            var ledger = SyncManageFeed.Ledger()
            var ran: [String] = []
            var answered: [String: Results] = [:]
            let sources = SyncManageFeed.sources(
                in: conversation(entries), me: "mac", devices: devices, allowed: allowed)
            for source in sources {
                answered[source.device] =
                    await SyncManageFeed.apply(
                        source: source, ledger: &ledger, nowMs: now, save: { _ in },
                        perform: { request in
                            ran.append(request.id)
                            return .init(ok: true, doneMs: now)
                        }
                    ).results
            }
            return (ran, answered)
        }
        for (what, refused) in refused {
            let (ran, answered) = await run([refused])
            #expect(ran.isEmpty, "\(what)")
            // Only a current device of this user hears back, and only in its own namespace.
            #expect(Set(answered.keys) == (what == "a device off the list" ? ["offList"] : []), "\(what)")
        }
        let active = try entry(ns("active"), requests("active"), signedBy: "active")
        let (ran, answered) = await run(refused.map(\.1) + [active])
        #expect(ran == ["active", "active-call"])
        #expect(Set(answered.keys) == ["active", "offList"])
        #expect(answered["offList"].map { Set($0.keys) } == ["offList", "offList-call"])
        #expect(answered["offList"]?.values.allSatisfy { !$0.ok } == true)
    }

    @Test func aDeviceOffTheListIsToldToTurnOnCanUseThisMacAndNothingRuns() async throws {
        let now = SyncHostedRunContract.nowMs()
        let ns = SyncDeviceFeedContract.manageRequestNamespace(device: "offList")
        let resultNs = SyncDeviceFeedContract.manageResultNamespace(device: "offList")
        func list(_ ids: [String]) -> SyncDeviceFeedContract.ManageRequests {
            SyncDeviceFeedContract.ManageRequests(
                requests: ids.map { .init(id: $0, op: .setFavorite, key: "m", favorite: true, requestedMs: now) })
        }
        func apply(
            _ entries: [AppDataEntry], allowed: [String], nowMs: Int64
        ) async -> (ran: [String], results: [String: SyncDeviceFeedContract.ManageResult]) {
            let sources = SyncManageFeed.sources(
                in: conversation(entries), me: "mac", devices: hostDevices,
                allowed: SyncControlList(allowed: allowed))
            #expect(sources.map(\.device) == ["offList"])
            #expect(sources.first?.resultNamespace == resultNs)
            var ledger = SyncManageFeed.Ledger()
            var ran: [String] = []
            let results =
                await SyncManageFeed.apply(
                    source: sources[0], ledger: &ledger, nowMs: nowMs, save: { _ in },
                    perform: { request in
                        ran.append(request.id)
                        return .init(ok: true, doneMs: nowMs)
                    }
                ).results
            return (ran, results)
        }

        let asked = try entry(ns, list(["r1"]), signedBy: "offList")
        let (ran, first) = await apply([asked], allowed: ["active"], nowMs: now)
        #expect(ran.isEmpty)
        #expect(first["r1"]?.ok == false)
        #expect(first["r1"]?.error == SyncHostedRunContract.declinedStopReason)
        #expect(first["r1"]?.message == SyncHostRunner.notOnListText)

        // Once written, a later pass gives the same answer, so it isn't written again.
        let answered = try entry(resultNs, SyncDeviceFeedContract.ManageResults(results: first), signedBy: "mac")
        let (_, again) = await apply([asked, answered], allowed: ["active"], nowMs: now + 1000)
        #expect(again == first)

        // Let in later, the refused request stays refused and a new one runs.
        let more = try entry(ns, list(["r1", "r2"]), signedBy: "offList")
        let (ranAfter, after) = await apply([more, answered], allowed: ["active", "offList"], nowMs: now + 2000)
        #expect(ranAfter == ["r2"])
        #expect(after["r1"] == first["r1"])
        #expect(after["r2"]?.ok == true)
    }
}

// Held approvals live in the process-wide prompt state that the queue suite resets, so this joins that
// serialized suite.
extension ToolPermissionPromptQueueTests {
    @Test("a tool approval counts only signed by an active device on the list, for that approval")
    @MainActor
    func aToolApprovalCountsOnlySignedByAnActiveDeviceOnTheListForThatApproval() async throws {
        ToolPermissionPromptService.resetForTesting()
        defer { ToolPermissionPromptService.resetForTesting() }
        let scope = "scope-\(UUID().uuidString)"
        let devices = [
            Device(
                id: "active", user: "u", name: "active", platform: "ios", lastSeenMs: nil, revoked: false, isSelf: false,
                role: nil, addedBy: nil, addedMs: nil, pending: false),
            Device(
                id: "removed", user: "u", name: "removed", platform: "ios", lastSeenMs: nil, revoked: true,
                isSelf: false, role: nil, addedBy: nil, addedMs: nil, pending: false),
            Device(
                id: "offList", user: "u", name: "offList", platform: "ios", lastSeenMs: nil, revoked: false,
                isSelf: false, role: nil, addedBy: nil, addedMs: nil, pending: false),
        ]
        let allowed = SyncControlList(allowed: ["active", "removed"])
        func ask() async throws -> (String, Task<ToolPermissionPromptService.ApprovalOutcome, Never>) {
            let waiting = Task { @MainActor in
                await ToolPermissionPromptService.$presentationOverrideForTests.withValue({ _, _, _ in }) {
                    await ChatExecutionContext.$syncReviewerScope.withValue(scope) {
                        await ToolPermissionPromptService.requestApprovalOutcome(
                            toolName: "sandbox_exec", description: "Run a shell command", argumentsJSON: #"{"cmd":"ls"}"#)
                    }
                }
            }
            let deadline = Date().addingTimeInterval(20)
            while ToolPermissionPromptService.syncedPrompts(scope: scope).isEmpty, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            let held = try #require(ToolPermissionPromptService.syncedPrompts(scope: scope).first)
            return (held.id.uuidString.lowercased(), waiting)
        }
        func answer(_ id: String, signedBy signer: String?) throws -> Conversation {
            var entry = AppDataEntry(
                namespace: SyncHostedRunContract.approvalAnswerNamespace,
                bytes: try SyncHostedRunContract.encode(SyncHostedRunContract.ApprovalAnswers(answers: [id: .allowOnce])))
            entry.authorDevice = signer
            return Conversation(
                scope: scope, kind: .conversation, title: "t", pinned: false, sortOrder: nil, archived: false,
                lastActivityHlc: 0, lastPreview: nil, unread: 0, myRole: nil, members: [], replication: .synced,
                createdMs: 0, messageCount: 0, tags: [], appData: [entry], readOnly: false,
                fromLeftAccount: false)
        }
        func apply(_ conversation: Conversation) {
            SyncHostRunner.applyAnswers(
                scope: scope, conversation: conversation, me: "mac", devices: devices, allowed: allowed,
                deviceLabel: "Your iPhone")
        }
        func held() -> [String] { ToolPermissionPromptService.syncedPrompts(scope: scope).map { $0.id.uuidString.lowercased() } }

        let (first, firstOutcome) = try await ask()
        for signer in [nil, "removed", "offList", "member"] as [String?] {
            apply(try answer(first, signedBy: signer))
            #expect(held() == [first], "signed by \(signer ?? "nobody")")
        }
        let earlier = try answer(first, signedBy: "active")
        apply(earlier)
        #expect(await firstOutcome.value == .allowOnce)

        let (second, secondOutcome) = try await ask()
        apply(earlier)
        #expect(held() == [second], "the earlier approval's answer, read for a later one")
        apply(try answer(second, signedBy: "active"))
        #expect(await secondOutcome.value == .allowOnce)
    }
}
