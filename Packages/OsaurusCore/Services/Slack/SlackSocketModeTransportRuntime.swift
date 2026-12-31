//
//  SlackSocketModeTransportRuntime.swift
//  osaurus
//
//  Desktop Slack Socket Mode receive runtime for native Agent Channels.
//

import Foundation
import os

protocol SlackSocketModeWebSocket: Sendable {
    func receiveText() async throws -> String
    func sendText(_ text: String) async throws
    /// Returns when the server answers with a pong.
    func ping() async throws
    func cancel()
}

extension SlackSocketModeWebSocket {
    func ping() async throws {}
}

/// How often the runtime pings an open Socket Mode connection, and how long
/// it waits for the pong before treating the connection as dead. A socket
/// that went quiet after sleep or a network change otherwise never errors.
struct SlackSocketModeKeepalive: Equatable, Sendable {
    var pingInterval: TimeInterval = 30
    var pongTimeout: TimeInterval = 10
}

protocol SlackSocketModeWebSocketFactory: Sendable {
    func connect(to url: URL) -> any SlackSocketModeWebSocket
}

struct URLSessionSlackSocketModeWebSocketFactory: SlackSocketModeWebSocketFactory {
    private let sessionProvider: @Sendable () -> URLSession

    init(sessionProvider: @escaping @Sendable () -> URLSession = { GlobalProxySettings.sharedSession() }) {
        self.sessionProvider = sessionProvider
    }

    func connect(to url: URL) -> any SlackSocketModeWebSocket {
        URLSessionSlackSocketModeWebSocket(url: url, session: sessionProvider())
    }
}

final class URLSessionSlackSocketModeWebSocket: SlackSocketModeWebSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(url: URL, session: URLSession) {
        self.task = session.webSocketTask(with: url)
        self.task.resume()
    }

    func receiveText() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            task.receive { result in
                switch result {
                case .success(.string(let text)):
                    continuation.resume(returning: text)
                case .success(.data(let data)):
                    if let text = String(data: data, encoding: .utf8) {
                        continuation.resume(returning: text)
                    } else {
                        continuation.resume(throwing: SlackSocketModeTransportError.invalidEnvelope)
                    }
                case .failure(let error):
                    continuation.resume(throwing: error)
                @unknown default:
                    continuation.resume(throwing: SlackSocketModeTransportError.invalidEnvelope)
                }
            }
        }
    }

    func sendText(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            task.send(.string(text)) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func ping() async throws {
        try await Self.awaitPong { task.sendPing(pongReceiveHandler: $0) }
    }

    /// Waits for the first call of a ping's pong handler. URLSession can call
    /// it again when the connection drops after the pong, and resuming twice
    /// traps (APPLE-MACOS-51X).
    static func awaitPong(_ sendPing: (@escaping @Sendable ((any Error)?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let pending = OSAllocatedUnfairLock<CheckedContinuation<Void, any Error>?>(initialState: continuation)
            sendPing { error in
                let first = pending.withLock { waiting in
                    defer { waiting = nil }
                    return waiting
                }
                if let error {
                    first?.resume(throwing: error)
                } else {
                    first?.resume(returning: ())
                }
            }
        }
    }

    func cancel() {
        task.cancel(with: .goingAway, reason: nil)
    }
}

enum SlackSocketModeTransportError: LocalizedError, Equatable, Sendable {
    case missingAppToken
    case receiveNotConfigured
    case invalidEnvelope
    case disconnected(String?)

    var errorDescription: String? {
        switch self {
        case .missingAppToken:
            return "Slack Socket Mode app token is not configured."
        case .receiveNotConfigured:
            return "Slack Socket Mode receive requires readable channels and authorized sender IDs."
        case .invalidEnvelope:
            return "Slack Socket Mode envelope could not be decoded."
        case .disconnected(let reason):
            return reason.map { "Slack Socket Mode disconnected: \($0)" }
                ?? "Slack Socket Mode disconnected."
        }
    }
}

struct SlackSocketModeProcessResult: Equatable, Sendable {
    var received: Int
    var stored: Int
    var dispatchAttempted: Int = 0
    var dispatchSuppressed: Int
}

actor SlackSocketModeTransportRuntime {
    static let transportId = "slack_socket_mode"

    private let service: SlackConnectionService
    private let client: SlackAPIClientProtocol
    private let webSocketFactory: any SlackSocketModeWebSocketFactory
    private let healthCenter: AgentChannelTransportHealthCenter
    private let activityCenter: AgentChannelInboundActivityCenter
    private let backoffPolicy: AgentChannelTransportBackoffPolicy
    private let sleeper: any AgentChannelTransportSleeping
    private let keepalive: SlackSocketModeKeepalive
    private let healthTransportId: String
    private var worker: Task<Void, Never>?
    private var currentSocket: (any SlackSocketModeWebSocket)?
    /// Set when the keepalive closed the socket because no pong came back.
    private var keepaliveLost = false
    private var socketGeneration = 0
    private var consecutiveFailures = 0
    private var lastHealth: AgentChannelTransportHealthState

    init(
        service: SlackConnectionService = .shared,
        client: SlackAPIClientProtocol = SlackAPIClient(),
        webSocketFactory: any SlackSocketModeWebSocketFactory = URLSessionSlackSocketModeWebSocketFactory(),
        healthCenter: AgentChannelTransportHealthCenter = .shared,
        activityCenter: AgentChannelInboundActivityCenter = .shared,
        backoffPolicy: AgentChannelTransportBackoffPolicy = AgentChannelTransportBackoffPolicy(),
        sleeper: any AgentChannelTransportSleeping = AgentChannelTransportTaskSleeper(),
        keepalive: SlackSocketModeKeepalive = SlackSocketModeKeepalive()
    ) {
        self.service = service
        self.client = client
        self.webSocketFactory = webSocketFactory
        self.healthCenter = healthCenter
        self.activityCenter = activityCenter
        self.backoffPolicy = backoffPolicy
        self.sleeper = sleeper
        self.keepalive = keepalive
        self.healthTransportId = Self.transportId
        self.lastHealth = AgentChannelTransportHealthState(
            connectionId: service.connectionId,
            transportId: healthTransportId,
            provider: .slack,
            status: .idle,
            severity: .info,
            summary: "Slack Socket Mode is idle.",
            isRunning: false,
            receiveEnabled: false
        )
    }

    func health() -> AgentChannelTransportHealthState {
        lastHealth
    }

    func start(pollInterval: TimeInterval = 1) {
        guard worker == nil else { return }
        worker = Task { [weak self] in
            await self?.runLoop(pollInterval: pollInterval)
        }
    }

    func stop(now: Date = Date()) async {
        let oldWorker = worker
        worker = nil
        currentSocket?.cancel()
        currentSocket = nil
        oldWorker?.cancel()
        await oldWorker?.value
        consecutiveFailures = 0
        await publish(
            AgentChannelTransportHealthState(
                connectionId: service.connectionId,
                transportId: healthTransportId,
                provider: .slack,
                status: .idle,
                severity: .info,
                summary: "Slack Socket Mode is idle.",
                isRunning: false,
                receiveEnabled: service.hasAppToken(),
                updatedAt: now
            )
        )
    }

    func runStep(
        maxMessages: Int? = nil,
        now: Date = Date(),
        jitter: Double = Double.random(in: 0 ... 1)
    ) async -> AgentChannelTransportStepResult {
        guard let appToken = service.socketModeAppToken() else {
            consecutiveFailures = 0
            let health = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: .disabled,
                    severity: .info,
                    summary: "Slack Socket Mode app token is not configured.",
                    isRunning: false,
                    receiveEnabled: false,
                    updatedAt: now
                )
            )
            return AgentChannelTransportStepResult(disposition: .skipped, health: health)
        }
        do {
            try await service.ensureBotIdentity()
            let url = try await client.openSocketModeConnection(appToken: appToken)
            let socket = webSocketFactory.connect(to: url)
            currentSocket = socket
            socketGeneration += 1
            let keepaliveTask = startKeepalive(socket, generation: socketGeneration)
            defer { keepaliveTask.cancel() }
            consecutiveFailures = 0
            _ = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: .healthy,
                    severity: .info,
                    summary: "Slack Socket Mode is connected.",
                    isRunning: worker != nil,
                    receiveEnabled: true,
                    lastSuccessAt: now,
                    updatedAt: now
                )
            )

            var received = 0
            var stored = 0
            var attempted = 0
            var suppressed = 0
            while !Task.isCancelled {
                if let maxMessages, received >= maxMessages {
                    break
                }
                let text = try await socket.receiveText()
                let result = try await processEnvelope(text, socket: socket)
                received += result.received
                stored += result.stored
                attempted += result.dispatchAttempted
                suppressed += result.dispatchSuppressed
                // Publish progress per envelope: the socket stays open for
                // hours, so waiting for the loop to exit would leave the UI
                // stuck at "connected" while messages are flowing (or being
                // rejected) right now.
                if result.received > 0 {
                    _ = await publish(
                        AgentChannelTransportHealthState(
                            connectionId: service.connectionId,
                            transportId: healthTransportId,
                            provider: .slack,
                            status: .healthy,
                            severity: .info,
                            summary: "Slack Socket Mode is connected and processing events.",
                            isRunning: worker != nil,
                            receiveEnabled: true,
                            lastSuccessAt: Date(),
                            lastReceivedCount: received,
                            lastStoredCount: stored,
                            dispatchAttemptedCount: attempted,
                            dispatchSuppressedCount: suppressed,
                            updatedAt: Date()
                        )
                    )
                }
            }
            currentSocket = nil
            let health = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: .healthy,
                    severity: .info,
                    summary: "Slack Socket Mode processed inbound events.",
                    isRunning: worker != nil,
                    receiveEnabled: true,
                    lastSuccessAt: now,
                    lastReceivedCount: received,
                    lastStoredCount: stored,
                    dispatchAttemptedCount: attempted,
                    dispatchSuppressedCount: suppressed,
                    updatedAt: now
                )
            )
            return AgentChannelTransportStepResult(
                disposition: .succeeded,
                health: health,
                received: received,
                stored: stored,
                dispatchAttempted: attempted,
                dispatchSuppressed: suppressed
            )
        } catch is CancellationError {
            currentSocket?.cancel()
            currentSocket = nil
            let health = await publish(lastHealth)
            return AgentChannelTransportStepResult(disposition: .skipped, health: health)
        } catch SlackSocketModeTransportError.disconnected(let reason) where Self.isPlannedRefresh(reason) {
            // Slack periodically asks Socket Mode clients to reconnect
            // (`refresh_requested`). That is routine operation, not a failure:
            // reconnect promptly without a backoff or failure penalty.
            currentSocket?.cancel()
            currentSocket = nil
            consecutiveFailures = 0
            let health = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: .healthy,
                    severity: .info,
                    summary: "Slack requested a Socket Mode connection refresh; reconnecting.",
                    isRunning: worker != nil,
                    receiveEnabled: true,
                    lastSuccessAt: now,
                    updatedAt: now
                )
            )
            return AgentChannelTransportStepResult(
                disposition: .succeeded,
                health: health,
                retryDelay: 1
            )
        } catch SlackAPIError.rateLimited(let message, let retryAfter) {
            currentSocket?.cancel()
            currentSocket = nil
            consecutiveFailures += 1
            let backoffDelay = backoffPolicy.delay(consecutiveFailures: consecutiveFailures, jitter: jitter)
            // Honor Slack's Retry-After when it is longer than our computed
            // backoff, bounded to the sleeper's clamp window.
            let delay = min(max(backoffDelay, retryAfter ?? 0), 3_600)
            let health = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: .degraded,
                    severity: .warning,
                    summary: "Slack is rate limiting Socket Mode connections.",
                    detail: service.redactSecrets(in: message),
                    isRunning: worker != nil,
                    receiveEnabled: true,
                    lastFailureAt: now,
                    nextRetryAt: now.addingTimeInterval(delay),
                    consecutiveFailures: consecutiveFailures,
                    updatedAt: now
                )
            )
            return AgentChannelTransportStepResult(
                disposition: .failed,
                health: health,
                retryDelay: delay
            )
        } catch {
            currentSocket?.cancel()
            currentSocket = nil
            consecutiveFailures += 1
            let lostKeepalive = keepaliveLost
            keepaliveLost = false
            let rejected = (error as? SlackAPIError) == .invalidToken
            // A rejected token will not fix itself; retry slowly until the
            // user replaces it.
            let delay =
                rejected
                ? backoffPolicy.maxDelay
                : backoffPolicy.delay(consecutiveFailures: consecutiveFailures, jitter: jitter)
            let summary =
                rejected
                ? "Slack rejected the token."
                : lostKeepalive
                    ? "Slack Socket Mode stopped answering pings; reconnecting."
                    : "Slack Socket Mode receive failed."
            let health = await publish(
                AgentChannelTransportHealthState(
                    connectionId: service.connectionId,
                    transportId: healthTransportId,
                    provider: .slack,
                    status: lostKeepalive ? .degraded : .failed,
                    severity: rejected ? .error : .warning,
                    summary: summary,
                    detail: service.redactSecrets(in: error.localizedDescription),
                    isRunning: worker != nil,
                    receiveEnabled: true,
                    lastFailureAt: now,
                    nextRetryAt: now.addingTimeInterval(delay),
                    consecutiveFailures: consecutiveFailures,
                    updatedAt: now
                )
            )
            return AgentChannelTransportStepResult(
                disposition: .failed,
                health: health,
                retryDelay: delay
            )
        }
    }

    func processEnvelope(
        _ text: String,
        socket: any SlackSocketModeWebSocket
    ) async throws -> SlackSocketModeProcessResult {
        guard let data = text.data(using: .utf8),
              let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw SlackSocketModeTransportError.invalidEnvelope
        }

        if envelope["type"] as? String == "disconnect" {
            throw SlackSocketModeTransportError.disconnected(envelope["reason"] as? String)
        }

        let envelopeId = envelope["envelope_id"] as? String

        guard let payloadObject = envelope["payload"],
              JSONSerialization.isValidJSONObject(payloadObject),
              let payloadData = try? JSONSerialization.data(withJSONObject: payloadObject)
        else {
            try await acknowledge(envelopeId, socket: socket)
            return SlackSocketModeProcessResult(received: 0, stored: 0, dispatchSuppressed: 0)
        }

        guard let slackEnvelope = try? JSONDecoder().decode(SlackEventEnvelope.self, from: payloadData) else {
            await activityCenter.record(
                connectionId: service.connectionId,
                providerEventId: envelopeId ?? "unknown",
                stage: .rejected,
                reason: "undecodable_envelope"
            )
            try await acknowledge(envelopeId, socket: socket)
            return SlackSocketModeProcessResult(received: 1, stored: 0, dispatchSuppressed: 0)
        }

        let providerEventId = slackEnvelope.eventId ?? envelopeId ?? "unknown"
        await activityCenter.record(
            connectionId: service.connectionId,
            providerEventId: providerEventId,
            stage: .received
        )

        // Store before acking so a persistence failure leaves the envelope
        // un-acked and Slack redelivers it; event-id dedupe absorbs retries
        // of envelopes that were stored but whose ack did not reach Slack.
        let outcome = try service.recordInboundEventOutcome(slackEnvelope)
        let stored: Int
        let submission: AgentChannelInboundRelaySubmission
        switch outcome {
        case .accepted(let normalized):
            stored = 1
            await activityCenter.record(
                connectionId: service.connectionId,
                providerEventId: providerEventId,
                stage: .stored
            )
            submission = await service.relayInboundMessage(normalized)
            switch submission {
            case .dispatched(let target, let rule):
                await activityCenter.record(
                    connectionId: service.connectionId,
                    providerEventId: providerEventId,
                    stage: .dispatched,
                    reason: AgentChannelInboundActivityPresentation.dispatchReason(
                        target: target,
                        rule: rule
                    )
                )
            case .fired(let eventNames, _):
                await activityCenter.record(
                    connectionId: service.connectionId,
                    providerEventId: providerEventId,
                    stage: .dispatched,
                    reason: AgentChannelInboundActivityPresentation.firedReason(eventNames: eventNames)
                )
            case .suppressed(let reason):
                await activityCenter.record(
                    connectionId: service.connectionId,
                    providerEventId: providerEventId,
                    stage: .dispatchSuppressed,
                    reason: reason
                )
            }
        case .rejected(let reason):
            stored = 0
            submission = .suppressed(reason)
            await activityCenter.record(
                connectionId: service.connectionId,
                providerEventId: providerEventId,
                stage: .rejected,
                reason: reason
            )
        }
        try await acknowledge(envelopeId, socket: socket)
        return SlackSocketModeProcessResult(
            received: 1,
            stored: stored,
            dispatchAttempted: submission.dispatchAttempted,
            dispatchSuppressed: stored == 0 ? 0 : submission.dispatchSuppressed
        )
    }

    private func acknowledge(
        _ envelopeId: String?,
        socket: any SlackSocketModeWebSocket
    ) async throws {
        guard let envelopeId = envelopeId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !envelopeId.isEmpty
        else { return }
        try await socket.sendText(Self.ackPayload(envelopeId: envelopeId))
    }

    /// Pings the open socket every `pingInterval`. When a ping fails or no
    /// pong arrives within `pongTimeout`, closes the socket so the receive
    /// loop errors out and reconnects.
    private func startKeepalive(_ socket: any SlackSocketModeWebSocket, generation: Int) -> Task<Void, Never> {
        keepaliveLost = false
        let keepalive = keepalive
        return Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(keepalive.pingInterval)) } catch { return }
                let watchdog = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(keepalive.pongTimeout)) } catch { return }
                    await self?.keepaliveDidFail(socket, generation: generation)
                }
                let answered = (try? await socket.ping()) != nil
                watchdog.cancel()
                guard !Task.isCancelled else { return }
                if !answered {
                    await self?.keepaliveDidFail(socket, generation: generation)
                    return
                }
            }
        }
    }

    private func keepaliveDidFail(_ socket: any SlackSocketModeWebSocket, generation: Int) {
        guard currentSocket != nil, generation == socketGeneration else { return }
        keepaliveLost = true
        socket.cancel()
    }

    private func runLoop(pollInterval: TimeInterval) async {
        while !Task.isCancelled {
            let result = await runStep()
            let delay = max(result.retryDelay ?? pollInterval, 1)
            do {
                try await sleeper.sleep(for: delay)
            } catch {
                break
            }
        }
    }

    @discardableResult
    private func publish(_ health: AgentChannelTransportHealthState) async -> AgentChannelTransportHealthState {
        lastHealth = health
        await healthCenter.update(health)
        return health
    }

    private static func isPlannedRefresh(_ reason: String?) -> Bool {
        reason?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "refresh_requested"
    }

    private static func ackPayload(envelopeId: String) throws -> String {
        let data = try JSONSerialization.data(
            withJSONObject: ["envelope_id": envelopeId],
            options: .sortedKeys
        )
        guard let text = String(data: data, encoding: .utf8) else {
            throw SlackSocketModeTransportError.invalidEnvelope
        }
        return text
    }
}

extension SlackSocketModeTransportRuntime: AgentChannelReceiveTransportRuntime {}
