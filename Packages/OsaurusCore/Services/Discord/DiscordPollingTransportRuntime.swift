//
//  DiscordPollingTransportRuntime.swift
//  osaurus
//
//  Cursor-based Discord receive transport for allowlisted channels.
//

import Foundation

actor DiscordPollingTransportRuntime: AgentChannelReceiveTransportRuntime {
    static let transportId = "discord_polling"

    private let service: DiscordConnectionService
    private let healthCenter: AgentChannelTransportHealthCenter
    private let sleeper: any AgentChannelTransportSleeping
    private let backoffPolicy: AgentChannelTransportBackoffPolicy
    private var worker: Task<Void, Never>?
    private var consecutiveFailures = 0

    init(
        service: DiscordConnectionService = .shared,
        healthCenter: AgentChannelTransportHealthCenter = .shared,
        sleeper: any AgentChannelTransportSleeping = AgentChannelTransportTaskSleeper(),
        backoffPolicy: AgentChannelTransportBackoffPolicy = AgentChannelTransportBackoffPolicy(initialDelay: 5)
    ) {
        self.service = service
        self.healthCenter = healthCenter
        self.sleeper = sleeper
        self.backoffPolicy = backoffPolicy
    }

    func start(pollInterval: TimeInterval = 3) async {
        guard worker == nil else { return }
        let interval = max(2, pollInterval)
        worker = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let result = await self.runStep()
                do {
                    try await self.sleeper.sleep(for: max(result.retryDelay ?? interval, interval))
                } catch {
                    break
                }
            }
        }
    }

    func stop(now: Date = Date()) async {
        worker?.cancel()
        worker = nil
        consecutiveFailures = 0
        await healthCenter.update(
            AgentChannelTransportHealthState(
                connectionId: service.connectionId,
                transportId: Self.transportId,
                provider: .discord,
                status: .disabled,
                severity: .info,
                summary: "Discord polling is stopped.",
                isRunning: false,
                receiveEnabled: false,
                updatedAt: now
            )
        )
    }

    @discardableResult
    func runStep(
        now: Date = Date(),
        jitter: Double = Double.random(in: 0 ... 1)
    ) async -> AgentChannelTransportStepResult {
        do {
            let batch = try await service.pollInboundMessages()
            consecutiveFailures = 0
            let health = AgentChannelTransportHealthState(
                connectionId: service.connectionId,
                transportId: Self.transportId,
                provider: .discord,
                status: .healthy,
                severity: .info,
                summary: "Discord polling is healthy.",
                isRunning: true,
                receiveEnabled: true,
                lastSuccessAt: now,
                lastReceivedCount: batch.received,
                lastStoredCount: batch.stored,
                dispatchAttemptedCount: batch.dispatchAttempted,
                dispatchSuppressedCount: batch.dispatchSuppressed,
                updatedAt: now
            )
            await healthCenter.update(health)
            return AgentChannelTransportStepResult(
                disposition: .succeeded,
                health: health,
                received: batch.received,
                stored: batch.stored,
                dispatchAttempted: batch.dispatchAttempted,
                dispatchSuppressed: batch.dispatchSuppressed
            )
        } catch {
            consecutiveFailures += 1
            let delay: TimeInterval
            let status: AgentChannelTransportHealthStatus
            let severity: AgentChannelTransportHealthSeverity
            let summary: String
            switch error as? DiscordAPIError {
            case .invalidToken?:
                // A rejected token will not fix itself; retry slowly until
                // the user replaces it.
                delay = backoffPolicy.maxDelay
                status = .failed
                severity = .error
                summary = "Discord rejected the bot token."
            case .rateLimited(_, let retryAfter)?:
                let backoff = backoffPolicy.delay(consecutiveFailures: consecutiveFailures, jitter: jitter)
                delay = min(max(backoff, retryAfter ?? 0), 3_600)
                status = .degraded
                severity = .warning
                summary = "Discord is rate limiting polling."
            default:
                delay = backoffPolicy.delay(consecutiveFailures: consecutiveFailures, jitter: jitter)
                status = consecutiveFailures >= 3 ? .failed : .degraded
                severity = consecutiveFailures >= 3 ? .error : .warning
                summary = "Discord polling failed."
            }
            let health = AgentChannelTransportHealthState(
                connectionId: service.connectionId,
                transportId: Self.transportId,
                provider: .discord,
                status: status,
                severity: severity,
                summary: summary,
                detail: error.localizedDescription,
                isRunning: true,
                receiveEnabled: true,
                lastFailureAt: now,
                nextRetryAt: now.addingTimeInterval(delay),
                consecutiveFailures: consecutiveFailures,
                updatedAt: now
            )
            await healthCenter.update(health)
            return AgentChannelTransportStepResult(disposition: .failed, health: health, retryDelay: delay)
        }
    }
}
