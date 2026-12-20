//
//  WorkflowsActivityPage.swift
//  osaurus
//
//  Activity: find any run. Runs going now stay pinned on top; under them a
//  filter bar that stays put while you scroll (search, collection, time
//  frame, who started it, and outcome pills with counts), then every run by
//  day, newest first. A row says how it went in one line and shows its
//  actions on hover: Try Again then the fix for a failure, Answer… while it
//  waits on you, otherwise Open Run, then ⋯. A problem with no row (a
//  broken target, an older failure) shows as a card above the days.
//

import AppKit
import SwiftUI

struct WorkflowsActivityPage: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject var overview: WorkflowsOverviewModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var collections = WorkflowCollectionStore.shared
    /// Redraws when a run starts, moves a step or ends, never per streamed word.
    @ObservedObject private var live = WorkflowLiveRuns.shared
    @ObservedObject private var agents = AgentManager.shared
    private var runs: WorkflowRunStore { .shared }

    let menu: (WorkflowLibraryItem.Kind) -> AnyView
    let onSetUp: (InstalledWorkflow) -> Void
    let onOpenRun: (WorkflowLiveRuns.Summary) -> Void

    @State private var filters = WorkflowActivityFilters()
    @State private var searchText = ""
    @State private var workflowFilter: UUID?
    @State private var pages = 1
    @State private var focusItemID: String?
    @State private var highlightedItem: String?
    /// The item a link asked for, until it has loaded.
    @State private var pendingFocus: String?
    @State private var highlightsRunning = false
    @State private var scrollsToRunning = false
    /// Bumps once the recorded runs load.
    @State private var recordedCount = -1

    private static var runningID: String { "workflows.activity.running" }

    private var actions: WorkflowAttentionActions {
        WorkflowAttentionActions(windowState: windowState, onSetUp: onSetUp)
    }

    var body: some View {
        let _ = recordedCount
        let all = items
        let attention = overview.attention(installed.workflows)
        let explanations = Self.explanations(all, attention: attention, installed: installed)
        let kept = filtered(all, explanations: explanations)
        let counts = WorkflowActivityFeed.counts(kept)
        let shown = filters.outcome.map { outcome in kept.filter { $0.outcome == outcome } } ?? kept
        let page = WorkflowActivityFeed.page(shown, pages: pages)
        let cards =
            filters.outcome == nil || filters.outcome == .failed
            ? WorkflowActivityFeed.unlisted(attention, in: all).filter { workflowFilter == nil || $0.workflowID == workflowFilter }
            : []
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.space.s20, pinnedViews: [.sectionHeaders]) {
                    header
                    WorkflowsRunningNow(isHighlighted: highlightsRunning, onOpen: onOpenRun)
                        .id(Self.runningID)
                    Section {
                        ForEach(cards) { item in
                            WorkflowAttentionCard(item: item, actions: actions, showsSeeWhatHappened: false)
                        }
                        if page.isEmpty {
                            if cards.isEmpty { empty }
                        } else {
                            ForEach(WorkflowActivityFeed.days(page)) { day in
                                dayGroup(day, explanations: explanations)
                            }
                            if shown.count > page.count {
                                SettingsButton(.secondary, "Show More", size: .small) { pages += 1 }
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    } header: {
                        filterBar(counts: counts)
                    }
                }
                .mainPageColumn(theme)
            }
            .mainPageScroll()
            .onChange(of: focusItemID) { _, id in
                guard let id else { return }
                DispatchQueue.main.async {
                    withAnimation(theme.motion.standard) { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .onChange(of: scrollsToRunning) { _, scrolls in
                guard scrolls else { return }
                scrollsToRunning = false
                DispatchQueue.main.async {
                    withAnimation(theme.motion.standard) { proxy.scrollTo(Self.runningID, anchor: .top) }
                }
            }
        }
        .onAppear { apply(windowState.takeWorkflowsActivityRequest()) }
        .onReceive(NotificationCenter.default.publisher(for: .workflowsActivityRequest)) { _ in
            apply(windowState.takeWorkflowsActivityRequest())
        }
        .onChange(of: filters) { _, _ in pages = 1 }
        .onChange(of: workflowFilter) { _, _ in pages = 1 }
        .task { await runs.loadRecentRunsIfNeeded() }
        .onReceive(WorkflowRunStore.shared.$recentPersisted.map { $0?.count ?? -1 }.removeDuplicates()) {
            recordedCount = $0
            DispatchQueue.main.async { revealFocus() }
        }
        .onReceive(overview.$recentRuns) { _ in DispatchQueue.main.async { revealFocus() } }
        .background(theme.surface.canvas)
        .settingsLandingAnchor("workflows.activity")
    }

    private var items: [WorkflowActivityItem] {
        let names = Dictionary(installed.workflows.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let eventWorkflows = Dictionary(
            overview.workflowEvents.compactMap { event in event.action.workflow.map { (event.id, $0.workflowID) } },
            uniquingKeysWith: { first, _ in first })
        return WorkflowActivityFeed.items(
            runs: runs.recentRuns().filter { names[$0.workflowID] != nil },
            eventRuns: overview.recentRuns.values.flatMap { $0 },
            eventWorkflows: eventWorkflows, names: names)
    }

    /// Each failure's plain sentence and fix, as its row and search read it.
    private static func explanations(
        _ items: [WorkflowActivityItem], attention: [WorkflowAttention], installed: InstalledWorkflowStore
    ) -> [String: WorkflowAttention] {
        let listed = Dictionary(
            attention.compactMap { item in item.itemID.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
        var found: [String: WorkflowAttention] = [:]
        for item in items where item.isFailed {
            found[item.id] = listed[item.id] ?? Self.attention(for: item, workflow: item.workflowID.flatMap(installed.workflow(id:)))
        }
        return found
    }

    private func filtered(_ all: [WorkflowActivityItem], explanations: [String: WorkflowAttention]) -> [WorkflowActivityItem] {
        let summaries = Dictionary(
            installed.workflows.map { ($0.id, $0.summary ?? "") }, uniquingKeysWith: { first, _ in first })
        return WorkflowActivityFeed.filter(
            all, filters, workflowID: workflowFilter,
            collection: { installed.workflow(id: $0)?.collectionID },
            text: { item in
                [item.workflowName, item.workflowID.flatMap { summaries[$0] } ?? "",
                    explanations[item.id]?.explanation.sentence ?? ""]
                    .joined(separator: " ")
            },
            ignoringOutcome: true)
    }

    private func apply(_ request: WorkflowActivityRequest?) {
        guard let request else { return }
        var next = WorkflowActivityFilters()
        next.outcome = request.outcome
        if request.workflowID != nil || request.focusItemID != nil { next.timeFrame = .all }
        filters = next
        searchText = ""
        workflowFilter = request.workflowID
        pages = 1
        if let id = request.focusItemID {
            pendingFocus = id
            revealFocus()
        }
        if request.focusRunning {
            scrollsToRunning = true
            highlightsRunning = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { highlightsRunning = false }
        }
    }

    /// Once the focused item has loaded: enough pages to reach it, then
    /// scrolls to it and marks it for a moment.
    private func revealFocus() {
        guard let id = pendingFocus else { return }
        let all = items
        let explanations = Self.explanations(all, attention: overview.attention(installed.workflows), installed: installed)
        let shown = filtered(all, explanations: explanations).filter { filters.outcome == nil || $0.outcome == filters.outcome }
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return }
        pendingFocus = nil
        pages = max(pages, index / WorkflowActivityFeed.pageSize + 1)
        focusItemID = nil
        highlightedItem = id
        DispatchQueue.main.async { focusItemID = id }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if highlightedItem == id { highlightedItem = nil }
        }
    }

    // MARK: Header and filters

    private var header: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            Text("Activity", bundle: .module)
                .textStyle(.title)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
            Text("Every run, newest first. Anything running stays pinned to the top.", bundle: .module)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.secondary)
        }
    }

    private func filterBar(counts: [WorkflowActivityOutcome?: Int]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            FlowLayout(spacing: theme.space.s8) {
                SearchField(text: $searchText, placeholder: "Search runs")
                    .task(id: searchText) {
                        let text = searchText
                        if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                            try? await Task.sleep(for: SearchDebounce.interval)
                            guard !Task.isCancelled else { return }
                        }
                        if filters.query != text { filters.query = text }
                    }
                    .settingsLandingAnchor("workflows.activity.search")
                collectionMenu
                SettingsMenuButton(.tertiary, filters.timeFrame.title, icon: "calendar", size: .compact, verbatim: true) {
                    ForEach(WorkflowActivityTimeFrame.allCases, id: \.self) { frame in
                        Button { filters.timeFrame = frame } label: {
                            Label(frame.title, systemImage: filters.timeFrame == frame ? "checkmark" : "calendar")
                        }
                    }
                }
                .fixedSize()
                .settingsLandingAnchor("workflows.activity.timeFrame")
                SettingsMenuButton(.tertiary, filters.startedBy.title, icon: "person", size: .compact, verbatim: true) {
                    ForEach(WorkflowActivityStarter.allCases, id: \.self) { starter in
                        Button { filters.startedBy = starter } label: {
                            Label(starter.title, systemImage: filters.startedBy == starter ? "checkmark" : Self.icon(starter))
                        }
                    }
                }
                .fixedSize()
                .settingsLandingAnchor("workflows.activity.startedBy")
                if !filters.isDefault {
                    SettingsButton(.tertiary, "Clear Filters", size: .compact) { clearFilters() }
                        .settingsLandingAnchor("workflows.activity.clear")
                }
            }
            FilterChipScroller {
                FilterChip(L("All"), count: counts[nil] ?? 0, isSelected: filters.outcome == nil) { filters.outcome = nil }
                ForEach(WorkflowActivityOutcome.allCases, id: \.self) { outcome in
                    FilterChip(
                        outcome.title, count: counts[outcome] ?? 0, isSelected: filters.outcome == outcome,
                        tint: outcome == .failed ? theme.statusInk(.error) : nil
                    ) {
                        filters.outcome = filters.outcome == outcome ? nil : outcome
                    }
                }
            }
            .settingsLandingAnchor("workflows.activity.outcome")
            if let workflowFilter {
                HStack(spacing: theme.space.s6) {
                    Text(verbatim: L("Showing only \(installed.workflow(id: workflowFilter)?.name ?? L("one workflow"))."))
                        .font(SettingsFont.footnote)
                        .foregroundStyle(theme.text.secondary)
                    WorkflowTextLink(title: L("Show all")) { self.workflowFilter = nil }
                }
            }
        }
        .padding(.vertical, theme.space.s10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.surface.canvas)
        .overlay(alignment: .bottom) { ThemeHairlineDivider(color: theme.border.subtle) }
    }

    private var collectionMenu: some View {
        let title: String
        switch filters.collection {
        case .any: title = L("All Collections")
        case .none: title = L("No Collection")
        case .collection(let id): title = collections.collection(id: id)?.name ?? L("Collection")
        }
        return SettingsMenuButton(.tertiary, title, icon: "folder", size: .compact, verbatim: true) {
            Button { filters.collection = .any } label: {
                Label(L("All Collections"), systemImage: filters.collection == .any ? "checkmark" : "square.grid.2x2")
            }
            Divider()
            ForEach(collections.collections) { collection in
                Button { filters.collection = .collection(collection.id) } label: {
                    Label(
                        collection.name,
                        systemImage: filters.collection == .collection(collection.id) ? "checkmark" : collection.face.glyph)
                }
            }
            Button { filters.collection = .none } label: {
                Label(L("No Collection"), systemImage: filters.collection == .none ? "checkmark" : "tray")
            }
        }
        .fixedSize()
        .settingsLandingAnchor("workflows.activity.collection")
    }

    private static func icon(_ starter: WorkflowActivityStarter) -> String {
        switch starter {
        case .anyone: return "person.2"
        case .you: return "person"
        case .automations: return "bolt"
        case .orchestrator: return "sparkles"
        case .agents: return "person.crop.circle"
        }
    }

    private func clearFilters() {
        searchText = ""
        filters = WorkflowActivityFilters()
    }

    @ViewBuilder
    private var empty: some View {
        let isFiltered = !filters.isDefault || workflowFilter != nil
        VStack(spacing: theme.space.s8) {
            Text(verbatim: isFiltered ? L("No runs match these filters.") : L("Nothing here yet."))
                .textStyle(.label, weight: 600)
                .foregroundStyle(theme.text.primary)
            if isFiltered {
                SettingsButton(.tertiary, "Clear Filters", size: .compact) {
                    clearFilters()
                    workflowFilter = nil
                }
            } else {
                Text("Runs show up here as your workflows run, whoever starts them.", bundle: .module)
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, theme.space.s48)
    }

    // MARK: Days and rows

    private func dayGroup(_ day: WorkflowActivityDay, explanations: [String: WorkflowAttention]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(spacing: theme.space.s6) {
                Text(verbatim: day.title.uppercased(with: .current))
                    .textStyle(.caption, weight: 600)
                    .foregroundStyle(theme.text.tertiary)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: "\(day.items.count)")
                    .textStyle(.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.text.tertiary)
            }
            WorkflowRowList(items: day.items) { item in
                row(item, explanation: explanations[item.id])
                    .id(item.id)
            }
        }
    }

    private func row(_ item: WorkflowActivityItem, explanation: WorkflowAttention?) -> some View {
        let workflow = item.workflowID.flatMap(installed.workflow(id:))
        return WorkflowActivityRow(
            item: item, face: workflow?.face,
            collection: workflow?.collectionID.flatMap { collections.collection(id: $0)?.name },
            line: explanation?.explanation.sentence ?? line(item),
            isHighlighted: highlightedItem == item.id,
            secondary: secondary(item, workflow: workflow, explanation: explanation),
            primary: primary(item, workflow: workflow, explanation: explanation),
            onOpen: { open(item) },
            menu: workflow.map { workflow in { menu(.installed(workflow.id)) } })
    }

    private func secondary(
        _ item: WorkflowActivityItem, workflow: InstalledWorkflow?, explanation: WorkflowAttention?
    ) -> WorkflowsNeedsYouAction? {
        guard let explanation, workflow != nil, !explanation.isTargetProblem else { return nil }
        return .init(title: L("Try Again")) { actions.runAgain(explanation) }
    }

    private func primary(
        _ item: WorkflowActivityItem, workflow: InstalledWorkflow?, explanation: WorkflowAttention?
    ) -> WorkflowsNeedsYouAction? {
        if let explanation {
            if let remedy = explanation.explanation.remedy {
                return .init(title: remedy.title) { actions.perform(remedy, for: explanation) }
            }
            if let run = item.run, let workflow, installed.origin(of: workflow) == .mine {
                return .init(title: L("Fix It"), icon: "wand.and.stars") {
                    ArchitectLauncher.repair(run, of: workflow, in: windowState)
                }
            }
        }
        guard item.run != nil else { return nil }
        return .init(title: item.outcome == .waiting ? L("Answer…") : L("Open Run")) { open(item) }
    }

    private func line(_ item: WorkflowActivityItem) -> String {
        let event = item.eventID.flatMap { EventManager.shared.event(for: $0) }
        return WorkflowActivityFeed.line(item, event: event) { agents.agent(for: $0)?.displayName }
    }

    // MARK: Actions

    private func open(_ item: WorkflowActivityItem) {
        if let run = item.run {
            windowState.showWorkflowRun(workflowID: run.workflowID, runID: run.id, agentId: windowState.agentId)
        } else if let id = item.workflowID, installed.workflow(id: id) != nil {
            windowState.pushWorkflowsPage(.workflow(id))
        }
    }

    /// An older failure as the card would show it, so its fix and Try Again
    /// act the same way (for the same widget, with its inputs).
    static func attention(for item: WorkflowActivityItem, workflow: InstalledWorkflow?) -> WorkflowAttention {
        let event = item.eventID.flatMap { EventManager.shared.event(for: $0) }
        let explanation: WorkflowFailureExplanation
        switch item.source {
        case .run(let run): explanation = WorkflowFailureSentence.explain(run, definition: workflow?.definition)
        case .refused(let fire):
            explanation = WorkflowFailureSentence.explain(
                refused: fire, workflowName: item.workflowName, needsSetup: workflow?.needsSetup ?? false,
                inputSchema: workflow?.definition.inputSchema)
        }
        return WorkflowAttention(
            workflowID: item.workflowID ?? UUID(), workflowName: item.workflowName, date: item.date,
            explanation: explanation, runID: item.run?.id, itemID: item.id, eventID: item.eventID,
            widgetInstanceID: event?.action.workflow?.widgetInstanceID ?? item.run?.caller.widgetInstanceID,
            started: item.run != nil)
    }
}

// MARK: - Row

/// One run in Activity: how it went, its face and name with its
/// collection, one line (how it started and how long it took, or why it
/// failed, in red), and the time. On hover the time gives way to its
/// actions and ⋯.
private struct WorkflowActivityRow: View {
    @Environment(\.theme) private var theme
    let item: WorkflowActivityItem
    let face: WorkflowFace?
    let collection: String?
    let line: String
    let isHighlighted: Bool
    let secondary: WorkflowsNeedsYouAction?
    let primary: WorkflowsNeedsYouAction?
    let onOpen: () -> Void
    let menu: (() -> AnyView)?
    @State private var isHovered = false
    @State private var containsFocus = false

    private var showsActions: Bool { isHovered || containsFocus }

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s10) {
            WorkflowRunStatusIcon(status: item.run?.status ?? .failed, size: 12)
                .frame(width: theme.space.s16, height: theme.space.s16)
                .accessibilityHidden(true)
            WorkflowFaceTile(face: face ?? WorkflowFace.derived(name: item.workflowName), size: theme.space.s24)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                    Text(verbatim: item.workflowName)
                        .textStyle(.label, weight: 500)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    if let collection {
                        Text(verbatim: collection)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.tertiary)
                            .lineLimit(1)
                    }
                }
                Text(verbatim: line)
                    .textStyle(.caption)
                    .foregroundStyle(item.isFailed ? theme.statusInk(.error) : theme.text.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .trailing) {
                Text(verbatim: AutomationSentence.Style.current.time(item.date))
                    .textStyle(.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.text.tertiary)
                    .opacity(showsActions ? 0 : 1)
                if showsActions {
                    HStack(spacing: theme.space.s6) {
                        if let secondary {
                            SettingsButton(
                                .tertiary, secondary.title, icon: secondary.icon, size: .compact, verbatim: true,
                                action: secondary.perform)
                        }
                        if let primary {
                            SettingsButton(
                                .secondary, primary.title, icon: primary.icon, size: .compact, verbatim: true,
                                action: primary.perform)
                        }
                        if let menu {
                            AssignedActionMenu(accessibilityLabel: L("Workflow actions")) {
                                menu()
                            } label: {
                                Image(systemName: "ellipsis")
                            }
                            .buttonStyle(SettingsIconButtonStyle(size: .compact, role: .tertiary))
                            .fixedSize()
                            .help(L("Workflow actions"))
                        }
                    }
                    .fixedSize()
                    .transition(.opacity)
                }
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s10)
        .frame(minHeight: theme.space.s48)
        .background {
            if isHighlighted {
                theme.surface.selected
            } else if isHovered {
                theme.surface.hover
            }
        }
        .animation(.easeOut(duration: 0.6), value: isHighlighted)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { isHovered = $0 }
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .modifier(OptionalContextMenu(menu: menu))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.workflowName))
        .accessibilityValue(Text(verbatim: line))
        .accessibilityAction(named: Text("Open", bundle: .module), onOpen)
    }
}

private struct OptionalContextMenu: ViewModifier {
    let menu: (() -> AnyView)?

    func body(content: Content) -> some View {
        if let menu {
            content.assignedContextMenu { menu() }
        } else {
            content
        }
    }
}
