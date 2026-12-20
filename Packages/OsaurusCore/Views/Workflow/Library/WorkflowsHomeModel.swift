//
//  WorkflowsHomeModel.swift
//  osaurus
//
//  What Workflows Home shows, from plain values so it is testable: the four
//  header stats (always present, in a fixed order), what needs you, the
//  pinned workflows, and the ones used most recently. Home never lists the
//  whole library; All Workflows does.
//

import Foundation

/// Scroll targets on Home.
enum WorkflowsHomeSection {
    static let needsYou = "workflows.home.needsYou"
}

struct WorkflowsHomeModel {
    /// The header's four stats, left to right.
    struct Stats: Equatable {
        var library = 0
        var runOnOwn = 0
        var needYou = 0
        var running = 0
    }

    /// One row under Needs You.
    struct NeedsYou: Identifiable, Equatable {
        enum Kind: Equatable {
            /// An automation failed or can't start it.
            case attention(WorkflowAttention)
            /// A run going now stopped to ask you something.
            case waiting(runID: UUID)
            /// A run you started failed in the last day.
            case failedRun(runID: UUID, explanation: WorkflowFailureExplanation)
        }

        let kind: Kind
        let workflowID: UUID
        let workflowName: String
        /// Why it needs you, in one sentence.
        let reason: String

        var id: String {
            switch kind {
            case .attention(let attention): return "attention:" + attention.workflowID.uuidString
            case .waiting(let runID): return "waiting:" + runID.uuidString
            case .failedRun(let runID, _): return "failed:" + runID.uuidString
            }
        }
    }

    static let pinnedLimit = 8
    static let recentLimit = 6
    static let draftLimit = 3
    /// How long a failed run you started stays under Needs You.
    static let failedRunWindow: TimeInterval = 24 * 3600

    var stats = Stats()
    var needsYou: [NeedsYou] = []
    var pinned: [WorkflowLibraryItem] = []
    var recent: [WorkflowLibraryItem] = []

    /// `items` are the library's workflows; `going` the runs going now;
    /// `recorded` recent runs, newest first. `pinnedAt` orders the pins,
    /// oldest first, as the sidebar does.
    static func make(
        items: [WorkflowLibraryItem],
        attention: [WorkflowAttention],
        going: [WorkflowLiveRuns.Summary],
        recorded: [WorkflowRun],
        definitions: [UUID: WorkflowDefinition] = [:],
        pinnedAt: [UUID: Date] = [:],
        now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> WorkflowsHomeModel {
        var model = WorkflowsHomeModel()
        let names = Dictionary(
            items.compactMap { item in item.workflowID.map { ($0, item.name) } }, uniquingKeysWith: { first, _ in first })

        var rows: [NeedsYou] = going.filter(\.isWaitingOnYou).sorted { $0.startedAt > $1.startedAt }.map { run in
            NeedsYou(
                kind: .waiting(runID: run.id), workflowID: run.workflowID,
                workflowName: names[run.workflowID] ?? run.workflowName,
                reason: run.progress(stepName: run.stepName(in: definitions[run.workflowID])) + ".")
        }
        rows += attention.filter { names[$0.workflowID] != nil }.map { attention in
            NeedsYou(
                kind: .attention(attention), workflowID: attention.workflowID,
                workflowName: names[attention.workflowID] ?? attention.workflowName, reason: attention.explanation.sentence)
        }
        let covered = Set(rows.map(\.workflowID))
        var latest: [UUID: WorkflowRun] = [:]
        for run in recorded where !run.isTest && !run.isDerived && run.caller.kind != .workflow && latest[run.workflowID] == nil {
            latest[run.workflowID] = run
        }
        rows += latest.values
            .filter { run in
                run.caller.kind == .user && (run.status == .failed || run.status == .needsSetup)
                    && now.timeIntervalSince(run.finishedAt ?? run.startedAt) < failedRunWindow
                    && names[run.workflowID] != nil && !covered.contains(run.workflowID)
            }
            .sorted { $0.startedAt > $1.startedAt }
            .map { run in
                let explanation = WorkflowFailureSentence.explain(run, definition: definitions[run.workflowID])
                return NeedsYou(
                    kind: .failedRun(runID: run.id, explanation: explanation), workflowID: run.workflowID,
                    workflowName: names[run.workflowID] ?? run.workflowName,
                    reason: failedRunReason(run, explanation: explanation, now: now, style: style))
            }
        model.needsYou = rows

        let running = Set(going.filter { $0.status == .running }.map(\.workflowID))
        model.stats = Stats(
            library: items.count, runOnOwn: items.filter(\.isAutomated).count, needYou: rows.count,
            running: going.filter { $0.status == .running }.count)

        model.pinned = Array(
            items.filter(\.isPinned)
                .sorted { lhs, rhs in
                    let l = lhs.workflowID.flatMap { pinnedAt[$0] } ?? .distantPast
                    let r = rhs.workflowID.flatMap { pinnedAt[$0] } ?? .distantPast
                    return l != r ? l < r : lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
                .prefix(pinnedLimit))
        model.recent = Array(
            items.filter { item in
                !item.isPinned && item.lastRunAt != nil && !(item.workflowID.map(running.contains) ?? false)
            }
            .sorted { ($0.lastRunAt ?? .distantPast) > ($1.lastRunAt ?? .distantPast) }
            .prefix(recentLimit))
        return model
    }

    /// "Your run failed 3 hours ago: sign-in expired."
    static func failedRunReason(
        _ run: WorkflowRun, explanation: WorkflowFailureExplanation, now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) -> String {
        let ago = ago(run.finishedAt ?? run.startedAt, now: now, style: style)
        guard let reason = explanation.shortReason else { return L("Your run failed \(ago).") }
        return L("Your run failed \(ago): \(reason).")
    }

    /// "just now", "5 minutes ago", "3 hours ago".
    static func ago(_ date: Date, now: Date = Date(), style: AutomationSentence.Style = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return L("just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = style.locale
        formatter.unitsStyle = .full
        formatter.dateTimeStyle = .numeric
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// "42 in your library".
    static func libraryStat(_ count: Int) -> String { L("\(count) in your library") }

    /// "8 run on their own", "1 runs on its own".
    static func runOnOwnStat(_ count: Int) -> String {
        count == 1 ? L("1 runs on its own") : L("\(count) run on their own")
    }

    /// "2 need you", "1 needs you", or "Nothing needs you".
    static func needYouStat(_ count: Int) -> String {
        switch count {
        case 0: return L("Nothing needs you")
        case 1: return L("1 needs you")
        default: return L("\(count) need you")
        }
    }

    /// "2 running" or "Nothing running".
    static func runningStat(_ count: Int) -> String {
        count == 0 ? L("Nothing running") : L("\(count) running")
    }
}
