//
//  WorkflowsHomeSections.swift
//  osaurus
//
//  Home's sections under the header, each only when it has something:
//  drafts to continue, what needs you (an automation that failed or can't
//  start, a run waiting on you, a run you started that failed today),
//  what is running now, pinned and recently used workflows, and the
//  collections. Every row puts its main button just left of ⋯.
//

import SwiftUI

struct WorkflowsHomeSections: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject var overview: WorkflowsOverviewModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var collections = WorkflowCollectionStore.shared
    @ObservedObject private var drafts = WorkflowDraftStore.shared
    /// Redraws when a run starts, moves a step or ends, never per streamed word.
    @ObservedObject private var live = WorkflowLiveRuns.shared

    let menu: (WorkflowLibraryItem.Kind) -> AnyView
    let open: (WorkflowLibraryItem.Kind) -> Void
    let onSetUp: (InstalledWorkflow) -> Void
    let onOpenRun: (WorkflowLiveRuns.Summary) -> Void

    /// Bumps once the recorded runs load, so Needs You reads them.
    @State private var recordedCount = -1

    /// Home's model from the shared stores; the header's stats read it too.
    @MainActor
    static func model(
        overview: WorkflowsOverviewModel, installed: InstalledWorkflowStore, hostedLinks: HostedWorkflowLinkStore,
        live: WorkflowLiveRuns
    ) -> WorkflowsHomeModel {
        let items = WorkflowsLibraryModel.items(
            workflows: installed.workflows, hostedLinks: hostedLinks.links, automations: overview.automationFacts,
            lastRunAt: overview.lastRunAt, origin: { installed.origin(of: $0) })
        return WorkflowsHomeModel.make(
            items: items, attention: overview.attention(installed.workflows), going: Array(live.byRun.values),
            recorded: WorkflowRunStore.shared.recentRuns(),
            definitions: Dictionary(installed.workflows.map { ($0.id, $0.definition) }, uniquingKeysWith: { first, _ in first }),
            pinnedAt: Dictionary(
                installed.workflows.compactMap { w in w.pinnedAt.map { (w.id, $0) } }, uniquingKeysWith: { first, _ in first }))
    }

    private var attentionActions: WorkflowAttentionActions {
        WorkflowAttentionActions(windowState: windowState, onSetUp: onSetUp)
    }

    var body: some View {
        let _ = recordedCount
        let model = Self.model(overview: overview, installed: installed, hostedLinks: hostedLinks, live: live)
        let continuing = Array(drafts.libraryDrafts.prefix(WorkflowsHomeModel.draftLimit))
        VStack(alignment: .leading, spacing: theme.space.s32) {
            if !continuing.isEmpty { continueSection(continuing) }
            if !model.needsYou.isEmpty { needsYou(model.needsYou) }
            WorkflowsRunningNow(
                onAllActivity: { windowState.showWorkflowsActivity(.init(focusRunning: true)) }, onOpen: onOpenRun)
            if !model.pinned.isEmpty {
                tiles(model.pinned, title: "Pinned")
            }
            if !model.recent.isEmpty {
                tiles(model.recent, title: "Recently Used").settingsLandingAnchor("workflows.yourWorkflows")
            }
            if !collections.collections.isEmpty { collectionsSection(count: model.stats.library) }
        }
        .task { await WorkflowRunStore.shared.loadRecentRunsIfNeeded() }
        .onReceive(WorkflowRunStore.shared.$recentPersisted.map { $0?.count ?? -1 }.removeDuplicates()) {
            recordedCount = $0
        }
    }

    // MARK: Continue

    private func continueSection(_ drafts: [WorkflowDraft]) -> some View {
        SettingsSection(title: "Continue Where You Left Off", layout: .plain) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 220), spacing: theme.space.s12, alignment: .top)],
                alignment: .leading, spacing: theme.space.s12
            ) {
                ForEach(drafts) { draft in
                    WorkflowsHomeDraftCard(draft: draft) {
                        windowState.isWorkflowsDrawerPresented = false
                        ArchitectLauncher.resume(draft, in: windowState)
                    }
                }
            }
        }
        .settingsLandingAnchor("workflows.continue")
    }

    // MARK: Needs you

    private func needsYou(_ rows: [WorkflowsHomeModel.NeedsYou]) -> some View {
        SettingsSection(title: "Needs You", layout: .plain) {
            WorkflowRowList(items: rows) { row in
                WorkflowsNeedsYouRow(
                    row: row, face: installed.workflow(id: row.workflowID)?.face,
                    secondary: secondary(row), primary: primary(row),
                    onOpen: { windowState.pushWorkflowsPage(.workflow(row.workflowID)) },
                    menu: { menuContent(row) })
            }
        }
        .id(WorkflowsHomeSection.needsYou)
        .settingsLandingAnchor("workflows.needsAttention")
    }

    private func secondary(_ row: WorkflowsHomeModel.NeedsYou) -> WorkflowsNeedsYouAction? {
        switch row.kind {
        case .attention(let attention):
            guard !attention.isTargetProblem, attention.explanation.remedy != nil || canFix(attention.runID, row) else {
                return nil
            }
            return .init(title: L("Try Again")) { attentionActions.runAgain(attention) }
        case .failedRun(let runID, _):
            return .init(title: L("Try Again")) { attentionActions.runAgain(retry(row, runID: runID)) }
        case .waiting:
            return nil
        }
    }

    private func primary(_ row: WorkflowsHomeModel.NeedsYou) -> WorkflowsNeedsYouAction? {
        switch row.kind {
        case .attention(let attention):
            if let remedy = attention.explanation.remedy {
                return .init(title: remedy.title) { attentionActions.perform(remedy, for: attention) }
            }
            if let runID = attention.runID, canFix(runID, row) { return fixIt(runID, row) }
            return .init(title: L("Try Again")) { attentionActions.runAgain(attention) }
        case .failedRun(let runID, let explanation):
            if let remedy = explanation.remedy {
                return .init(title: remedy.title) { attentionActions.perform(remedy, for: retry(row, runID: runID)) }
            }
            return canFix(runID, row) ? fixIt(runID, row) : nil
        case .waiting(let runID):
            return .init(title: L("Answer…")) {
                windowState.showWorkflowRun(workflowID: row.workflowID, runID: runID, agentId: windowState.agentId)
            }
        }
    }

    /// Fix It hands a failed run to the Architect, for workflows you made.
    private func canFix(_ runID: UUID?, _ row: WorkflowsHomeModel.NeedsYou) -> Bool {
        guard runID != nil, let workflow = installed.workflow(id: row.workflowID) else { return false }
        return installed.origin(of: workflow) == .mine
    }

    private func fixIt(_ runID: UUID, _ row: WorkflowsHomeModel.NeedsYou) -> WorkflowsNeedsYouAction {
        .init(title: L("Fix It"), icon: "wand.and.stars") {
            guard let run = WorkflowRunStore.shared.run(id: runID), let workflow = installed.workflow(id: row.workflowID)
            else { return }
            ArchitectLauncher.repair(run, of: workflow, in: windowState)
        }
    }

    /// A failed run you started, as Try Again and the fixes take it.
    private func retry(_ row: WorkflowsHomeModel.NeedsYou, runID: UUID) -> WorkflowAttention {
        let explanation: WorkflowFailureExplanation
        if case .failedRun(_, let found) = row.kind { explanation = found } else {
            explanation = WorkflowFailureExplanation(sentence: row.reason, failedStep: nil, shortReason: nil, remedy: nil)
        }
        return WorkflowAttention(
            workflowID: row.workflowID, workflowName: row.workflowName, date: Date(), explanation: explanation,
            runID: runID, itemID: WorkflowActivityItem.id(run: runID), started: true)
    }

    @ViewBuilder
    private func menuContent(_ row: WorkflowsHomeModel.NeedsYou) -> some View {
        if case .attention(let attention) = row.kind, attention.eventID != nil {
            Button { attentionActions.dismiss(attention) } label: {
                Label(L("Dismiss"), systemImage: "xmark.circle")
            }
            Divider()
        }
        menu(.installed(row.workflowID))
    }

    // MARK: Tiles

    private func tiles(_ items: [WorkflowLibraryItem], title: String) -> some View {
        SettingsSection(title: title, layout: .plain) {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 200), spacing: theme.space.s12, alignment: .top)],
                alignment: .leading, spacing: theme.space.s12
            ) {
                ForEach(items) { item in
                    WorkflowsHomeTile(item: item, onOpen: { open(item.kind) }, menu: { menu(item.kind) })
                }
            }
        }
    }

    // MARK: Collections

    private func collectionsSection(count: Int) -> some View {
        SettingsSection(title: "Collections", layout: .plain) {
            WorkflowTextLink(title: L("Show All \(count) Workflows")) {
                windowState.selectWorkflowsPage(.library(.all), fromSidebar: true)
            }
        } content: {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 180), spacing: theme.space.s12, alignment: .top)],
                alignment: .leading, spacing: theme.space.s12
            ) {
                ForEach(collections.collections) { collection in
                    let faces = installed.workflows.filter { $0.collectionID == collection.id }.map(\.face)
                        + hostedLinks.links.filter { $0.collectionID == collection.id }.map {
                            WorkflowFace.derived(name: $0.name, summary: $0.summary)
                        }
                    WorkflowsHomeCollectionCard(collection: collection, faces: faces) {
                        windowState.selectWorkflowsPage(.library(.collection(collection.id)), fromSidebar: true)
                    }
                }
            }
        }
    }
}

// MARK: - Rows and cards

/// Something that needs you: the workflow, why in one sentence, then the
/// right buttons and ⋯.
struct WorkflowsNeedsYouAction {
    /// Already localized.
    let title: String
    var icon: String? = nil
    let perform: () -> Void
}

struct WorkflowsNeedsYouRow<Menu: View>: View {
    typealias Action = WorkflowsNeedsYouAction

    @Environment(\.theme) private var theme
    let row: WorkflowsHomeModel.NeedsYou
    let face: WorkflowFace?
    let secondary: Action?
    let primary: Action?
    let onOpen: () -> Void
    @ViewBuilder let menu: () -> Menu
    @State private var isHovered = false

    var body: some View {
        WorkflowRowFit {
            WorkflowFaceTile(face: face ?? WorkflowFace.derived(name: row.workflowName), size: (theme.space.s24 + theme.space.s4))
        } info: {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: row.workflowName)
                    .textStyle(.label, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                Text(verbatim: row.reason)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } actions: {
            if let secondary {
                SettingsButton(.tertiary, secondary.title, icon: secondary.icon, size: .compact, verbatim: true, action: secondary.perform)
            }
            if let primary {
                SettingsButton(.secondary, primary.title, icon: primary.icon, size: .compact, verbatim: true, action: primary.perform)
            }
            AssignedActionMenu(accessibilityLabel: L("Workflow actions")) {
                menu()
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(SettingsIconButtonStyle(size: .compact, role: .tertiary))
            .fixedSize()
            .help(L("Workflow actions"))
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .background { if isHovered { theme.surface.hover } }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { isHovered = $0 }
        .assignedContextMenu { menu() }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Open", bundle: .module), onOpen)
    }
}

/// A pinned or recently used workflow on Home: its face, name, and how it
/// stands. Click opens its page; right-click has its menu.
struct WorkflowsHomeTile: View {
    @Environment(\.theme) private var theme
    let item: WorkflowLibraryItem
    let onOpen: () -> Void
    let menu: () -> AnyView
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: theme.space.s10) {
            WorkflowFaceTile(face: item.face, size: theme.space.s32)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: item.name)
                    .textStyle(.label, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                HStack(spacing: theme.space.s6) {
                    WorkflowStatusMark(status: item.status)
                    Text(verbatim: item.statusLine)
                        .textStyle(.caption)
                        .foregroundStyle(item.status == .problem ? theme.statusInk(.error) : theme.text.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(theme.space.s10)
        .homeCardChrome(isHovered: isHovered)
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .assignedContextMenu { menu() }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Text(verbatim: item.statusLine))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }
}

/// A collection on Home: its face, name, how many it holds, and a few of
/// their faces.
struct WorkflowsHomeCollectionCard: View {
    @Environment(\.theme) private var theme
    let collection: WorkflowCollection
    let faces: [WorkflowFace]
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            HStack(spacing: theme.space.s8) {
                WorkflowFaceTile(face: collection.face, size: theme.space.s24)
                Text(verbatim: collection.name)
                    .textStyle(.label, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(faces.count)")
                    .textStyle(.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.text.tertiary)
            }
            HStack(spacing: theme.space.s4) {
                ForEach(Array(faces.prefix(4).enumerated()), id: \.offset) { _, face in
                    WorkflowFaceTile(face: face, size: theme.space.s20)
                }
                if faces.isEmpty {
                    Text("Empty", bundle: .module)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.tertiary)
                }
            }
            .frame(height: theme.space.s20)
        }
        .padding(theme.space.s12)
        .homeCardChrome(isHovered: isHovered)
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }
}

/// A draft on Home: where it stands, when it last changed, what it does,
/// and Resume. Reads its chat and its test itself, as the sidebar does.
struct WorkflowsHomeDraftCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var runs = WorkflowRunStore.shared
    @ObservedObject private var activity = SessionActivityMonitor.shared
    let draft: WorkflowDraft
    let onResume: () -> Void
    @State private var isHovered = false

    private var state: WorkflowsSidebarModel.DraftState {
        let latest = draft.testRunIDs.last.flatMap { runs.run(id: $0) }
        return WorkflowsSidebarModel.DraftState.derive(
            kind: DraftRevisionCache.status(draft, latest: latest).kind,
            chat: draft.sessionID.flatMap(UUID.init(uuidString:)).flatMap { activity.status(for: $0) },
            isEditing: draft.templateID != nil)
    }

    private var detail: String {
        if !draft.summary.isEmpty { return draft.summary }
        let steps = draft.definition.nodes.count
        switch steps {
        case 0: return L("Not started yet")
        case 1: return L("1 step so far")
        default: return L("\(steps) steps so far")
        }
    }

    var body: some View {
        let state = state
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack(spacing: theme.space.s6) {
                WorkflowDraftStateMark(state: state)
                Text(verbatim: state.label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                Spacer(minLength: theme.space.s4)
                Text(verbatim: L("Changed \(WorkflowRunWords.day(draft.updatedAt))"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
                    .lineLimit(1)
            }
            Text(verbatim: draft.name.isEmpty ? L("Untitled Workflow") : draft.name)
                .textStyle(.label, weight: 600)
                .foregroundStyle(theme.text.primary)
                .lineLimit(1)
            Text(verbatim: detail)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            Spacer(minLength: theme.space.s0)
            HStack {
                Spacer()
                SettingsButton(.secondary, "Resume", size: .compact, action: onResume)
            }
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        .homeCardChrome(isHovered: isHovered)
        .onTapGesture(perform: onResume)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: Text("Resume", bundle: .module), onResume)
    }
}

extension View {
    /// The card look Home's tiles share with the library's cards.
    fileprivate func homeCardChrome(isHovered: Bool) -> some View {
        modifier(HomeCardChrome(isHovered: isHovered))
    }
}

private struct HomeCardChrome: ViewModifier {
    @Environment(\.theme) private var theme
    let isHovered: Bool

    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                    .fill(isHovered ? theme.surface.hover : theme.surface.canvas)
            }
            .overlay {
                RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                    .strokeBorder(theme.border.subtle, lineWidth: theme.stroke.default)
            }
            .contentShape(RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous))
            .pointingHandCursor()
    }
}
