//
//  SystemPermissionGate.swift
//  osaurus
//
//  What the tool permission gate does for one missing macOS permission:
//  ask macOS first, and when macOS cannot ask (denied before, or a
//  permission it never asks for) show the Osaurus panel instead of failing
//  with nothing on screen. Asks take turns: parallel steps and runs never
//  stack dialogs, and a call waiting on the same permission takes the
//  answer the person just gave.
//

import Foundation

@MainActor
enum SystemPermissionGate {
    enum Outcome: Equatable, Sendable {
        case granted
        /// The Automation probe could not decide (a timeout, or the app did
        /// not answer). The tool runs and reports its own error.
        case undetermined
        /// The person answered the macOS dialog with "Don't Allow" just now.
        case declined
        /// The person chose Not Now on the Osaurus panel, or no panel could
        /// be shown (headless, a paired phone, a synced device).
        case notNow
        /// The panel timed out with no answer.
        case notAnswered

        var allowsCall: Bool { self == .granted || self == .undetermined }
    }

    /// The system calls the gate makes, replaceable for tests.
    struct Environment: Sendable {
        var macOSCanAsk: @MainActor @Sendable (SystemPermission) async -> Bool
        var request: @MainActor @Sendable (SystemPermission) async -> PermissionProbeResult.Status
        var isGranted: @MainActor @Sendable (SystemPermission) async -> Bool
        var calendarIsAddOnly: @MainActor @Sendable () async -> Bool

        static let live = Environment(
            macOSCanAsk: { await SystemPermissionService.shared.macOSCanAsk($0) },
            request: { await SystemPermissionService.shared.requestPermissionDecision($0) },
            isGranted: { await SystemPermissionService.shared.missingPermissions(from: [$0.rawValue]).isEmpty },
            calendarIsAddOnly: { await SystemPermissionService.shared.calendarIsAddOnly() }
        )
    }

    @TaskLocal static var environmentOverrideForTests: Environment?

    /// How long a grant macOS reported may take to show in the status the
    /// tools read.
    static let grantSettleSeconds: Double = 1

    static func ensure(_ permission: SystemPermission, toolName: String) async -> Outcome {
        if ChatExecutionContext.skippedSystemPermissions.contains(permission) { return .notNow }
        let env = environmentOverrideForTests ?? .live
        switch await takeTurn(for: permission) {
        case .answered(let outcome):
            return outcome
        case .yours(let waited):
            if waited, await env.isGranted(permission) { return finishTurn(permission, .granted) }
            if Task.isCancelled {
                passTurn()
                return .notNow
            }
            return finishTurn(permission, await decide(permission, toolName: toolName, env: env))
        }
    }

    /// Asks macOS for `permission` before a run, in turn with every other
    /// ask: its dialog when it can still show one, nothing when it cannot.
    /// True once the tools can use it.
    static func requestFromMacOS(_ permission: SystemPermission) async -> Bool {
        let env = environmentOverrideForTests ?? .live
        switch await takeTurn(for: permission) {
        case .answered(let outcome):
            return outcome == .granted
        case .yours:
            if await env.isGranted(permission) {
                finishTurn(permission, .granted)
                return true
            }
            let status = await whileWaitingOnPerson { await env.request(permission) }
            guard status == .granted, await confirmed(permission, env: env) else {
                passTurn()
                return false
            }
            finishTurn(permission, .granted)
            return true
        }
    }

    private static func decide(_ permission: SystemPermission, toolName: String, env: Environment) async -> Outcome {
        let macOSAsks = permission.promptsWhenMissing ? await env.macOSCanAsk(permission) : false
        let status = macOSAsks ? await whileWaitingOnPerson { await env.request(permission) } : await env.request(permission)
        switch status {
        case .granted: return await confirmed(permission, env: env) ? .granted : .declined
        case .unknown: return .undetermined
        case .denied: break
        }
        if macOSAsks { return .declined }

        let reason: SystemPermissionPanelService.Reason
        if !permission.promptsWhenMissing {
            reason = .settingsOnly
        } else if permission == .calendar, await env.calendarIsAddOnly() {
            reason = .addOnly
        } else {
            reason = .turnedOff
        }
        let request = SystemPermissionPanelService.Request(
            permission: permission,
            toolName: toolName,
            requesterName: requesterName(),
            reason: reason
        )
        let recheck: SystemPermissionPanelService.Recheck = { permission in
            if permission.isAutomationBased { return await env.request(permission) == .granted }
            return await env.isGranted(permission)
        }
        switch await SystemPermissionPanelService.ask(request, recheck: recheck) {
        case .granted: return .granted
        case .notNow: return .notNow
        case .timedOut: return .notAnswered
        }
    }

    /// A grant macOS reported, read back the way the tools read it, so a
    /// call never runs into its own "not granted". Automation has no status
    /// to read apart from the probe that just answered.
    private static func confirmed(_ permission: SystemPermission, env: Environment) async -> Bool {
        if permission.isAutomationBased { return true }
        let deadline = Date().addingTimeInterval(grantSettleSeconds)
        while true {
            if await env.isGranted(permission) { return true }
            if Date() >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// The step waits on the person while macOS's dialog is up, so its
    /// time limit does not count the wait and it shows as waiting on you.
    private static func whileWaitingOnPerson<T>(_ body: () async -> T) async -> T {
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        let value = await body()
        await observer?(false)
        return value
    }

    // MARK: - Turns

    private enum Turn {
        case yours(waited: Bool)
        /// Someone asked for the same permission while this call waited.
        case answered(Outcome)
    }

    private struct Waiter {
        let permission: SystemPermission
        let continuation: CheckedContinuation<Turn, Never>
    }

    private static var turnTaken = false
    private static var waiting: [Waiter] = []

    private static func takeTurn(for permission: SystemPermission) async -> Turn {
        guard turnTaken else {
            turnTaken = true
            return .yours(waited: false)
        }
        let observer = ChatExecutionContext.approvalWaitObserver
        await observer?(true)
        let turn: Turn
        if turnTaken {
            turn = await withCheckedContinuation { waiting.append(Waiter(permission: permission, continuation: $0)) }
        } else {
            turnTaken = true
            turn = .yours(waited: true)
        }
        await observer?(false)
        return turn
    }

    /// Answers every call waiting on `permission` with `outcome`, then
    /// hands the turn on.
    @discardableResult
    private static func finishTurn(_ permission: SystemPermission, _ outcome: Outcome) -> Outcome {
        let same = waiting.filter { $0.permission == permission }
        waiting.removeAll { $0.permission == permission }
        for waiter in same { waiter.continuation.resume(returning: .answered(outcome)) }
        passTurn()
        return outcome
    }

    private static func passTurn() {
        if waiting.isEmpty {
            turnTaken = false
        } else {
            waiting.removeFirst().continuation.resume(returning: .yours(waited: true))
        }
    }

    static var waitingForTesting: Int { waiting.count }

    /// Calendar is granted as Add Only: events can be added, not read.
    static func calendarIsAddOnly() async -> Bool {
        await (environmentOverrideForTests ?? .live).calendarIsAddOnly()
    }

    /// The running agent's name for the panel title; "Osaurus" for the
    /// Orchestrator and for runs with no agent.
    static func requesterName() -> String {
        guard let id = ChatExecutionContext.currentAgentId, id != Agent.defaultId,
            let agent = AgentManager.shared.agent(for: id)
        else { return L("Osaurus") }
        return agent.displayName
    }
}
