//
//  SyncLiveAnswerTests.swift
//  OsaurusCoreTests
//
//  Answers from the user's other devices that steer this Mac when they're
//  read (attention answers, owner approvals in served chats, call answers):
//  each counts only from its device's own namespace, signed by that device,
//  while that device is still in the account.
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
            role: nil, addedBy: nil, addedMs: nil, wipe: .notRemoved, pending: false)
    }

    private func conversation(_ entries: [AppDataEntry]) -> Conversation {
        Conversation(
            scope: "scope", kind: .conversation, title: "t", pinned: false, sortOrder: nil, archived: false,
            lastActivityHlc: 0, lastPreview: nil, unread: 0, myRole: nil, members: [], replication: .synced,
            createdMs: 0, messageCount: 0, tags: [], appData: entries)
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
}
