//
//  TurnWatch.swift
//  osaurus
//
//  Decides when an automation's agent turn has gone wrong without ending:
//  no progress for a while, too long running, or a question nobody
//  answered. Time waiting on a person or for a slot is not run time, and a
//  gap longer than a few polls (the Mac slept) counts as nothing.
//

import Foundation

struct TurnWatch {
    static let pollSeconds: TimeInterval = 5
    /// Running with no new output, activity or tokens, no tool running and
    /// no model loading.
    static let stallLimit: TimeInterval = 15 * 60
    /// Total running time, waits excluded.
    static let activeLimit: TimeInterval = 2 * 60 * 60
    /// The run's automation lane stays held while it waits (ordered
    /// delivery), so an unanswered question bounds how long later fires wait.
    static let personWaitLimit: TimeInterval = 60 * 60

    enum Verdict: Equatable {
        case fine
        /// `phase` is `no_output` (nothing came back yet) or `mid_run`.
        case stalled(phase: String)
        case timedOut
        /// `waitingOn` is `approval`, `clarify` or `folder`.
        case unanswered(waitingOn: String)

        /// The run row's reason and failure kind.
        var reason: String? {
            switch self {
            case .fine: return nil
            case .stalled: return "turn_stalled"
            case .timedOut: return "turn_timed_out"
            case .unanswered(let waitingOn): return waitingOn == "approval" ? "approval_unanswered" : "input_unanswered"
            }
        }

        var failure: NodeRunFailure? {
            guard let reason else { return nil }
            let detail: String
            switch self {
            case .stalled(let phase): detail = "stalled." + phase
            case .unanswered(let waitingOn): detail = "unanswered." + waitingOn
            default: detail = "timed_out"
            }
            return NodeRunFailure(
                kind: reason, retryable: false, errorType: "TurnWatch." + detail,
                fixIn: self == .timedOut ? .workflow : .retry)
        }

        var message: String {
            switch self {
            case .fine: return ""
            case .stalled:
                return L("The agent made no progress for \(Int(TurnWatch.stallLimit / 60)) minutes, so the run was stopped.")
            case .timedOut:
                return L("The agent ran for \(Int(TurnWatch.activeLimit / 3600)) hours without finishing, so the run was stopped.")
            case .unanswered:
                return L("Nobody answered the agent's question within \(Int(TurnWatch.personWaitLimit / 60)) minutes, so the run was stopped.")
            }
        }
    }

    /// Anything that changes while the run is doing work.
    struct Progress: Equatable {
        var turns = 0
        var lastRevision: UInt64 = 0
        var lastOutputAt: Date?
        var activityAt: Date?
        var tokensOut = 0
    }

    struct Snapshot: Equatable {
        var status: BackgroundTaskStatus
        var progress = Progress()
        var hasOutput = false
        var toolRunning = false
        var loadingModel = false
        var waitingOn = "approval"
    }

    private var lastProgress: Progress?
    private var lastProgressAt: Date
    private var lastTick: Date
    private var active: TimeInterval = 0
    private var waitingSince: Date?

    init(now: Date) {
        lastProgressAt = now
        lastTick = now
    }

    mutating func observe(_ snapshot: Snapshot, at now: Date) -> Verdict {
        let gap = now.timeIntervalSince(lastTick)
        lastTick = now
        let slept = gap > Self.pollSeconds * 4
        let elapsed = slept ? 0 : max(0, gap)
        if slept {
            lastProgressAt = now
            waitingSince = waitingSince.map { $0.addingTimeInterval(gap) }
        }
        switch snapshot.status {
        case .waitingForInput:
            let since = waitingSince ?? now
            waitingSince = since
            lastProgressAt = now
            return now.timeIntervalSince(since) >= Self.personWaitLimit
                ? .unanswered(waitingOn: snapshot.waitingOn) : .fine
        case .running:
            waitingSince = nil
            active += elapsed
            if snapshot.progress != lastProgress || snapshot.toolRunning || snapshot.loadingModel {
                lastProgress = snapshot.progress
                lastProgressAt = now
            }
            if active >= Self.activeLimit { return .timedOut }
            if now.timeIntervalSince(lastProgressAt) >= Self.stallLimit {
                return .stalled(phase: snapshot.hasOutput ? "mid_run" : "no_output")
            }
            return .fine
        default:
            waitingSince = nil
            lastProgressAt = now
            return .fine
        }
    }
}

extension TurnWatch.Snapshot {
    @MainActor
    init(_ state: BackgroundTaskState) {
        let session = state.chatSession
        let turns = session?.turns ?? []
        let lastAssistant = turns.last { $0.role == .assistant }
        self.init(
            status: state.status,
            progress: TurnWatch.Progress(
                turns: turns.count, lastRevision: turns.last?.contentRevision ?? 0,
                lastOutputAt: lastAssistant?.lastOutputAt, activityAt: state.lastActivityAt,
                tokensOut: state.tokensOut),
            hasOutput: turns.contains { $0.role == .assistant && ($0.contentLength > 0 || $0.toolCalls?.isEmpty == false) },
            toolRunning: lastAssistant.map { turn in
                (turn.toolCalls ?? []).contains { turn.toolResults[$0.id] == nil }
            } ?? false,
            loadingModel: session?.sessionId.map {
                InferenceProgressManager.shared.loadingSessionIDs[$0.uuidString] != nil
            } ?? false,
            waitingOn: session?.awaitingClarify != nil ? "clarify" : session?.waitingForFolder == true ? "folder" : "approval")
    }
}
