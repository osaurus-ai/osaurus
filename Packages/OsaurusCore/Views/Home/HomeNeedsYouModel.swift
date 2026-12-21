//
//  HomeNeedsYouModel.swift
//  osaurus
//
//  Home ▸ Needs you: everything waiting on the person. Pending items that
//  block an agent or a workflow (approvals, questions, forms) and the
//  workflows Workflows Home lists under Needs Attention. One shared list,
//  so every window and the rail's dot agree. It follows the sources that
//  change it and never polls.
//

import AppKit
import Combine
import Foundation

/// One row of Needs you.
struct HomeNeedsYouRow: Identifiable, Equatable {
    enum Source: Equatable {
        case attention(AttentionItem)
        case workflow(WorkflowAttention)
    }

    let source: Source

    var id: String {
        switch source {
        case .attention(let item): return "attention.\(item.id.uuidString)"
        case .workflow(let attention): return "workflow.\(attention.workflowID.uuidString)"
        }
    }
}

/// What one row says, and its buttons.
struct HomeNeedsYouContent: Equatable {
    enum Action: Equatable {
        /// Review / Answer / Open: where the item already shows in full.
        case open(AttentionItem)
        /// Dismiss, on a request that offers it.
        case dismissRequest(AttentionItem)
        /// What the same card does on Workflows.
        case workflow(WorkflowAttentionButton, WorkflowAttention)
    }

    struct Button: Equatable {
        /// Already localized.
        let title: String
        let action: Action

        /// Its symbol in a menu.
        var icon: String {
            switch action {
            case .open: return "arrow.up.forward.app"
            case .dismissRequest: return "xmark.circle"
            case .workflow(let button, _): return button.icon
            }
        }
    }

    enum Icon: Equatable {
        /// A local agent's avatar.
        case agent(UUID)
        case symbol(String, tone: ThemeStatusKind?)
    }

    let icon: Icon
    /// Already localized.
    let title: String
    /// Already localized.
    let detail: String
    /// The detail reads as a problem.
    var detailIsProblem = false
    /// Primary first.
    let buttons: [Button]
    /// In the row's ⋯.
    var menu: [Button] = []
}

@MainActor
final class HomeNeedsYouModel: ObservableObject {
    static let shared = HomeNeedsYouModel()

    /// Rows shown before `Show all`.
    static let visibleLimit = 5

    @Published private(set) var rows: [HomeNeedsYouRow] = []

    private let attention: AttentionCenter
    private let installed: InstalledWorkflowStore
    /// Shared with the status line's count.
    let overview: WorkflowsOverviewModel
    private var cancellables: Set<AnyCancellable> = []
    private var recomputeScheduled = false

    init(
        attention: AttentionCenter = .shared, installed: InstalledWorkflowStore = .shared,
        overview: WorkflowsOverviewModel? = nil
    ) {
        self.attention = attention
        self.installed = installed
        self.overview = overview ?? WorkflowsOverviewModel()
        let changes: [AnyPublisher<Void, Never>] = [
            attention.$pending.map { _ in () }.eraseToAnyPublisher(),
            installed.$workflows.map { _ in () }.eraseToAnyPublisher(),
            self.overview.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            WorkflowRunStore.shared.$recentPersisted.map { _ in () }.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: .workflowRunFinished)
                .receive(on: DispatchQueue.main).map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(changes)
            .sink { [weak self] in self?.scheduleRecompute() }
            .store(in: &cancellables)
        recompute()
    }

    /// `objectWillChange` fires before the new value lands; read it on the
    /// next turn, once for a burst of changes.
    private func scheduleRecompute() {
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            recomputeScheduled = false
            recompute()
        }
    }

    private func recompute() {
        let next = Self.rows(pending: attention.pending, failures: overview.attention(installed.workflows), now: Date())
        if next != rows { rows = next }
    }

    // MARK: - Order

    /// Pending items that block something, then workflows that could not
    /// run. Items with an expiry come first, soonest first; then the other
    /// items, oldest first; then the workflows, most recent first.
    static func rows(pending: [AttentionItem], failures: [WorkflowAttention], now: Date) -> [HomeNeedsYouRow] {
        let blocking = pending.filter { item in
            guard item.kind.isBlocking, item.state == .pending else { return false }
            return item.expiresAt.map { $0 > now } ?? true
        }
        let expiring = blocking.filter { $0.expiresAt != nil }
            .sorted { ($0.expiresAt!, $0.createdAt) < ($1.expiresAt!, $1.createdAt) }
        let open = blocking.filter { $0.expiresAt == nil }.sorted { $0.createdAt < $1.createdAt }
        let workflows = failures.sorted { $0.date > $1.date }
        return (expiring + open).map { HomeNeedsYouRow(source: .attention($0)) }
            + workflows.map { HomeNeedsYouRow(source: .workflow($0)) }
    }

    /// The rows on screen: all of them once expanded, else the first five.
    /// `hidden` is how many `Show all` would add.
    static func visible(_ rows: [HomeNeedsYouRow], expanded: Bool) -> (shown: [HomeNeedsYouRow], hidden: Int) {
        guard !expanded, rows.count > visibleLimit else { return (rows, 0) }
        return (Array(rows.prefix(visibleLimit)), rows.count - visibleLimit)
    }

    // MARK: - Words

    /// Names the row needs that live in other stores.
    struct Lookup {
        var agentName: (UUID) -> String? = { _ in nil }
        var isLocalAgent: (UUID) -> Bool = { _ in false }
        var chatTitle: (UUID) -> String? = { _ in nil }
        /// A workflow's name from one of its runs.
        var workflowName: (UUID) -> String? = { _ in nil }

        @MainActor static var live: Lookup {
            Lookup(
                agentName: { AgentManager.shared.agent(for: $0)?.displayName },
                isLocalAgent: { AgentManager.shared.agent(for: $0) != nil },
                chatTitle: { id in
                    let title = ChatSessionsManager.shared.session(for: id)?.title
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return title?.isEmpty == false ? title : nil
                },
                workflowName: { WorkflowRunStore.shared.run(id: $0)?.workflowName })
        }
    }

    static func content(
        _ row: HomeNeedsYouRow, now: Date, lookup: Lookup, style: AutomationSentence.Style = .current
    ) -> HomeNeedsYouContent {
        switch row.source {
        case .workflow(let attention):
            return workflowContent(attention, now: now, style: style)
        case .attention(let item):
            return attentionContent(item, now: now, lookup: lookup)
        }
    }

    private static func workflowContent(
        _ attention: WorkflowAttention, now: Date, style: AutomationSentence.Style
    ) -> HomeNeedsYouContent {
        func row(_ button: WorkflowAttentionButton) -> HomeNeedsYouContent.Button {
            .init(title: button.title, action: .workflow(button, attention))
        }
        return HomeNeedsYouContent(
            icon: .symbol("exclamationmark.triangle", tone: .warning),
            title: attention.title(now: now, style: style),
            detail: attention.explanation.sentence,
            buttons: attention.buttons.map(row), menu: attention.menu.map(row))
    }

    private static func attentionContent(_ item: AttentionItem, now: Date, lookup: Lookup) -> HomeNeedsYouContent {
        var content = requestContent(item, now: now, lookup: lookup)
        if item.actions.contains(.dismiss) { content.menu = [.init(title: L("Dismiss"), action: .dismissRequest(item))] }
        return content
    }

    private static func requestContent(_ item: AttentionItem, now: Date, lookup: Lookup) -> HomeNeedsYouContent {
        let agentName =
            item.agent?.agentName ?? item.agent?.displayName ?? item.agentId.flatMap(lookup.agentName)
            ?? L("Your agent")
        let icon: HomeNeedsYouContent.Icon =
            item.agentId.map(lookup.isLocalAgent) == true ? .agent(item.agentId!) : .symbol(symbol(item.kind), tone: nil)
        let asked = askedPhrase(item.createdAt, now: now)
        switch item.kind {
        case .toolApproval, .ownerApproval:
            guard let toolName = item.toolName, !toolName.isEmpty else { break }
            let tool = ToolDisplayName.approvalTitle(for: toolName, arguments: item.argumentsPreview).title
            let detail = item.sessionId.flatMap(lookup.chatTitle).map { L("\(asked), in the chat “\($0)”.") } ?? L("\(asked).")
            return HomeNeedsYouContent(
                icon: icon, title: L("\(agentName) wants to \(lowercasingFirst(tool))"), detail: detail,
                buttons: [.init(title: L("Review"), action: .open(item))])
        case .clarification:
            let question = oneLine(item.body)
            return HomeNeedsYouContent(
                icon: icon, title: L("\(agentName) is waiting on a question"),
                detail: question.isEmpty ? L("\(asked).") : L("“\(question)” \(asked)."),
                buttons: [.init(title: L("Answer"), action: .open(item))])
        case .workflowDialog:
            let workflow = item.workflowRunId.flatMap(lookup.workflowName) ?? L("A workflow")
            return HomeNeedsYouContent(
                icon: .symbol(symbol(item.kind), tone: nil), title: L("\(workflow) needs an answer to continue"),
                detail: oneLine(item.body), buttons: [.init(title: L("Open"), action: .open(item))])
        default:
            break
        }
        return HomeNeedsYouContent(
            icon: icon, title: oneLine(item.title), detail: oneLine(item.body),
            buttons: [.init(title: L("Review"), action: .open(item))])
    }

    /// "Asked just now", "Asked 12 min ago".
    static func askedPhrase(_ date: Date, now: Date) -> String {
        let seconds = now.timeIntervalSince(date)
        guard seconds >= 60 else { return L("Asked just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        formatter.locale = Locale.current
        return L("Asked \(formatter.localizedString(for: date, relativeTo: now))")
    }

    private static func symbol(_ kind: AttentionKind) -> String {
        switch kind {
        case .toolApproval, .ownerApproval, .configApproval: return "checkmark.shield"
        case .clarification: return "questionmark.bubble"
        case .workflowDialog, .elicitation: return "list.bullet.rectangle"
        case .computerUse: return "cursorarrow.rays"
        case .browserHandoff: return "safari"
        case .secretRequest: return "key"
        case .privacyReview: return "eye.slash"
        case .inboundMessage: return "bubble.left"
        case .inboundSharedRun: return "person.2"
        case .agentNotice: return "bell"
        }
    }

    private static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "Send an email" → "send an email", leaving acronyms ("PII") alone.
    static func lowercasingFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        let second = text.dropFirst().first
        if let second, second.isUppercase { return text }
        return first.lowercased() + text.dropFirst()
    }

}

/// The header's status line: what ran on its own, then what waits. Either
/// sentence is left out at zero; with neither, all is quiet.
struct HomeStatusLine: Equatable {
    /// "4 workflows ran on their own since yesterday."
    var ran: String?
    /// "3 things need you."
    var needs: String?

    static func make(needsYou: Int, ranOnTheirOwn: Int) -> HomeStatusLine {
        HomeStatusLine(
            ran: ranOnTheirOwn > 0 ? L("\(ranOnTheirOwn) workflows ran on their own since yesterday.") : nil,
            needs: needsYou > 0 ? L("\(needsYou) things need you.") : nil)
    }

    var isQuiet: Bool { ran == nil && needs == nil }

    var text: String {
        if isQuiet { return L("All quiet. Nothing needs you.") }
        return [ran, needs].compactMap { $0 }.joined(separator: " ")
    }
}

// MARK: - Acting

@MainActor
enum HomeNeedsYouActions {
    static func perform(_ action: HomeNeedsYouContent.Action, in windowState: ChatWindowState) {
        switch action {
        case .open(let item):
            AttentionOpener.open(item)
        case .dismissRequest(let item):
            AttentionCenter.shared.resolve(id: item.id, with: AttentionProducers.inline(.dismissed))
        case .workflow(let button, let attention):
            WorkflowAttentionActions(windowState: windowState).perform(button, for: attention)
        }
    }
}
