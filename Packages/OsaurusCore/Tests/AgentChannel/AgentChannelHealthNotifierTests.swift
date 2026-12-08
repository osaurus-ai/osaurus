//
//  AgentChannelHealthNotifierTests.swift
//  osaurusTests
//
//  Tests for the stopped-receiving notice, persisted transport health, and
//  the plain health and setup wording the channel sheets show.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct AgentChannelHealthNotifierTests {
    private final class Box: @unchecked Sendable {
        var state: AgentChannelTransportHealthState?
        var delivered: [(String, String)] = []
        var withdrawn: [UUID] = []
        var needsAttention: [Bool] = []
    }

    private static func state(
        _ status: AgentChannelTransportHealthStatus,
        connectionId: String = "telegram"
    ) -> AgentChannelTransportHealthState {
        AgentChannelTransportHealthState(
            connectionId: connectionId,
            transportId: "telegram_long_poll",
            provider: .telegram,
            status: status,
            severity: status == .healthy ? .info : .error,
            summary: "raw summary",
            isRunning: true,
            receiveEnabled: true
        )
    }

    private func makeNotifier(_ box: Box, settleDelay: TimeInterval = 0.05) -> AgentChannelHealthNotifier {
        let id = UUID()
        return AgentChannelHealthNotifier(
            settleDelay: settleDelay,
            currentState: { _, _ in box.state },
            channelName: { _ in "Team Bot" },
            deliver: { title, body in
                box.delivered.append((title, body))
                return id
            },
            withdraw: { box.withdrawn.append($0) },
            setNeedsAttention: { box.needsAttention.append($0) }
        )
    }

    @Test func noticeWaitsOutTheSettleDelayAndIsWithdrawnOnRecovery() async throws {
        let box = Box()
        let notifier = makeNotifier(box)
        let failed = Self.state(.failed)
        box.state = failed

        notifier.handle(failed)
        #expect(box.delivered.isEmpty)
        // Polls instead of one fixed sleep: a busy main actor under the
        // parallel suite can run the settle check late.
        for _ in 0..<60 where box.delivered.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(box.delivered.count == 1)
        #expect(box.delivered.first?.0 == "Team Bot stopped receiving messages")
        #expect(box.delivered.first?.1.contains("raw summary") == false)
        #expect(box.needsAttention == [true])

        // A repeat of the same failure does not notify again.
        notifier.handle(failed)
        try await Task.sleep(for: .milliseconds(300))
        #expect(box.delivered.count == 1)

        notifier.handle(Self.state(.healthy))
        #expect(box.withdrawn.count == 1)
        #expect(box.needsAttention == [true, false])
        #expect(notifier.failingTransportCount == 0)
    }

    @Test func blipThatRecoversBeforeTheDelayNeverNotifies() async throws {
        let box = Box()
        let notifier = makeNotifier(box, settleDelay: 0.2)
        box.state = Self.state(.degraded)

        notifier.handle(Self.state(.degraded))
        box.state = Self.state(.healthy)
        notifier.handle(Self.state(.healthy))
        try await Task.sleep(for: .milliseconds(400))

        #expect(box.delivered.isEmpty)
        #expect(box.needsAttention.isEmpty)
    }

    @Test func healthCenterRemembersStatusAndLastMessageAcrossInstances() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("health-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let messageAt = Date(timeIntervalSince1970: 1_800_000_000)

        let first = AgentChannelTransportHealthCenter(memoryFile: file)
        await first.update(Self.state(.failed))
        await first.noteMessageReceived(connectionId: "telegram", at: messageAt)

        let relaunched = AgentChannelTransportHealthCenter(memoryFile: file)
        #expect(await relaunched.state(connectionId: "telegram", transportId: "telegram_long_poll") == nil)
        let remembered = await relaunched.lastKnownStates(connectionId: "telegram")
        #expect(remembered.map(\.status) == [.failed])
        #expect(await relaunched.lastMessageAt(connectionId: "telegram") == messageAt)
    }

    @Test func transportSentencesAreLocalizedPlainTextNotRuntimeSummaries() {
        let now = Date()
        for status in AgentChannelTransportHealthStatus.allCases {
            let sentence = AgentChannelStatusPresentation.transportSentence(for: Self.state(status), now: now)
            #expect(!sentence.isEmpty)
            #expect(!sentence.contains("raw summary"))
        }
        var retrying = Self.state(.degraded)
        retrying.nextRetryAt = now.addingTimeInterval(30)
        #expect(
            AgentChannelStatusPresentation.transportSentence(for: retrying, now: now).hasPrefix("Lost the connection"))
    }

    @Test func readinessStepsNameOnScreenControlsInsteadOfProofWording() {
        let report = AgentChannelLiveProofReadiness.telegram(
            TelegramConnectionDiagnostics(
                tokenSaved: true,
                bot: nil,
                readableChatIds: [],
                writableChatIds: [],
                senderAllowlist: [],
                writeEnabled: false,
                receiveStorageEnabled: true,
                longPollingEnabled: false,
                status: "connected_receive_long_poll_disabled",
                failures: []
            )
        )
        #expect(report.steps.contains("Turn on Receive Messages in Receiving."))
        #expect(report.steps.contains("Choose at least one chat in Receiving."))
        #expect(!report.steps.contains { $0.contains("proof") })
        #expect(report.blockers.contains("Enable Long Polling for local desktop receive proof."))
    }
}
