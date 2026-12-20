//
//  WorkflowsSidebar.swift
//  osaurus
//
//  The Workflows destination's sidebar, in the column the chat sidebar
//  uses: search, Home, Activity and New Workflow, which never scroll away,
//  then Drafts (the untouched ones folded), Pinned, the Library's smart
//  groups, Collections and Workspaces, each folding like the chat
//  sidebar's groups, with the Osaurus Store at the foot. Searching lists
//  the matching workflows instead of the library. Rows are one line: a
//  mark says where a draft stands or how a workflow runs, and hovering
//  says it in words. Workflow rows have Automate and Run beside them on
//  hover; collections take workflows dragged onto them.
//  What it lists comes from `WorkflowsSidebarModel` and
//  `WorkflowsLibraryModel`.
//

import AppKit
import SwiftUI

/// Ids the sidebar can be asked to scroll to.
enum WorkflowsSidebarSection {
    static let drafts = "drafts"
}

struct WorkflowsSidebar: View {
    @Environment(\.theme) private var theme
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject var overview: WorkflowsOverviewModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var registryRecords = WorkflowRegistryRecordStore.shared
    @ObservedObject private var drafts = WorkflowDraftStore.shared
    @ObservedObject private var workspaces = WorkspacesService.shared
    @ObservedObject private var collections = WorkflowCollectionStore.shared

    let width: CGFloat
    let selection: ChatWindowState.WorkflowsSidebarSelection
    /// A workflow row's ⋯ menu content.
    let menu: (WorkflowsSidebarModel.RowKind) -> AnyView
    let onRun: (WorkflowsSidebarModel.Row) -> Void
    let onDeleteDraft: (WorkflowDraft) -> Void
    let onNewCollection: () -> Void
    /// A library drag's payload dropped on a collection.
    let onDropOnCollection: (String, UUID) -> Void

    static let storeURL = URL(string: "https://store.osaurus.ai/")!

    /// Opens the Osaurus Store in the browser; Get Started counts the visit.
    static func openStore() {
        NSWorkspace.shared.open(storeURL)
        WorkflowsGetStartedStore.noteStoreVisited()
    }

    @State private var searchText = ""
    @State private var query = ""
    @AppStorage("workflowsSidebar.pinnedCollapsed") private var pinnedCollapsed = false
    @AppStorage("workflowsSidebar.draftsCollapsed") private var draftsCollapsed = false
    @AppStorage("workflowsSidebar.libraryCollapsed") private var libraryCollapsed = false
    @AppStorage("workflowsSidebar.collectionsCollapsed") private var collectionsCollapsed = false
    @AppStorage("workflowsSidebar.workspacesCollapsed") private var workspacesCollapsed = false
    @State private var showsMoreDrafts = false
    /// The collection a drag is over.
    @State private var dropTarget: UUID?

    private var publishedTemplateIDs: Set<UUID> {
        Set(installed.workflows.map(\.templateID).filter { registryRecords.record(for: $0) != nil })
    }

    private var model: WorkflowsSidebarModel {
        WorkflowsSidebarModel.make(
            workflows: installed.workflows,
            hostedLinks: hostedLinks.links,
            automations: overview.automationFacts,
            publishedTemplateIDs: publishedTemplateIDs,
            drafts: drafts.libraryDrafts,
            workspaces: workspaces.workspaces.map { .init(id: $0.id, name: $0.name) },
            query: query,
            sort: .name,
            lastRunAt: overview.lastRunAt)
    }

    private var libraryItems: [WorkflowLibraryItem] {
        WorkflowsLibraryModel.items(
            workflows: installed.workflows,
            hostedLinks: hostedLinks.links,
            automations: overview.automationFacts,
            publishedTemplateIDs: publishedTemplateIDs,
            lastRunAt: overview.lastRunAt,
            origin: { installed.origin(of: $0) })
    }

    var body: some View {
        let model = model
        SidebarContainer(
            attachedEdge: .leading, topPadding: theme.space.s16, width: width, roundBottomCorners: false,
            showsBorder: false
        ) {
            searchRow
            VStack(alignment: .leading, spacing: theme.space.s2) {
                destinationRow(L("Home"), icon: "house", isSelected: selection == .home) {
                    windowState.selectWorkflowsPage(nil)
                }
                activityRow
                newWorkflowRow
            }
            .padding(.horizontal, theme.space.s16)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        list(model)
                    }
                    .padding(.horizontal, theme.space.s16)
                    .padding(.bottom, theme.space.s16)
                }
                .sidebarScrollEdgeFade()
                .onAppear { scrollToTarget(proxy) }
                .onChange(of: windowState.workflowsSidebarScrollTarget) { _, _ in scrollToTarget(proxy) }
            }
            footer
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Workflows", bundle: .module))
    }

    // MARK: Search and the fixed rows

    /// With Home and Activity above the scroll, so it never scrolls away;
    /// ⌘N does the same from any Workflows page.
    private var newWorkflowRow: some View {
        NavigatorLinkRow(
            icon: "sparkles", title: L("New Workflow"), isSelected: selection == .create,
            action: {
                windowState.isWorkflowsDrawerPresented = false
                withAnimation(theme.motion.quick) { windowState.showNewWorkflow() }
            }
        )
        .help(AppShortcut.newWorkflow.help(L("Describe a task and Osaurus builds it")))
    }

    private var searchRow: some View {
        SearchField(text: $searchText, placeholder: "Search workflows", fillsAvailableWidth: true)
            .task(id: searchText) {
                let text = searchText
                if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                    try? await Task.sleep(for: SearchDebounce.interval)
                    guard !Task.isCancelled else { return }
                }
                if query != text { query = text }
            }
            .frame(minHeight: theme.space.s32)
            .padding(.horizontal, theme.space.s16)
            .padding(.bottom, theme.space.s16)
            .settingsLandingAnchor("workflows.search")
    }

    // MARK: Lists

    /// Activity, with how many workflows need attention.
    private var activityRow: some View {
        let issues = Self.issueCount(workflows: installed.workflows, automations: overview.automationFacts)
        return NavigatorLinkRow(
            icon: "waveform.path.ecg", title: L("Activity"), isSelected: selection == .activity,
            action: { windowState.selectWorkflowsPage(.activity, fromSidebar: true) }
        ) {
            if issues > 0 { StatusChip(L("\(issues) issues"), tone: .error) }
        }
    }

    /// Workflows whose automation's latest run failed or can't start it.
    static func issueCount(
        workflows: [InstalledWorkflow], automations: [UUID: [WorkflowsSidebarModel.AutomationFacts]]
    ) -> Int {
        workflows.filter { WorkflowsSidebarModel.status($0, automations: automations[$0.id] ?? []) == .problem }.count
    }

    @ViewBuilder
    private func list(_ model: WorkflowsSidebarModel) -> some View {
        let searching = !query.isEmpty
        if !model.drafts.isEmpty || !model.moreDrafts.isEmpty {
            WorkflowsSidebarGroupHeader(
                title: L("Drafts"), isCollapsed: $draftsCollapsed, isSearching: searching,
                help: (show: L("Show drafts"), hide: L("Hide drafts")))
                .id(WorkflowsSidebarSection.drafts)
                .settingsLandingAnchor("workflows.drafts")
            if !draftsCollapsed || searching {
                ForEach(model.drafts) { draftRow($0, isFolded: false) }
                if !model.moreDrafts.isEmpty {
                    let showsMore = showsMoreDrafts || searching
                    if !searching {
                        WorkflowsSidebarFoldRow(
                            title: showsMore
                                ? L("Show Fewer Drafts") : L("More Drafts (\(model.moreDrafts.count))"),
                            help: L("Older drafts")
                        ) {
                            withAnimation(theme.motion.quick) { showsMoreDrafts.toggle() }
                        }
                    }
                    if showsMore { ForEach(model.moreDrafts) { draftRow($0, isFolded: true) } }
                }
            }
        }
        if !model.pinned.isEmpty {
            WorkflowsSidebarGroupHeader(
                title: L("Pinned"), isCollapsed: $pinnedCollapsed, isSearching: searching,
                help: (show: L("Show pinned workflows"), hide: L("Hide pinned workflows")),
                workflowIDs: model.pinned.compactMap(\.workflowID))
                .settingsLandingAnchor("workflows.pin")
            if !pinnedCollapsed || searching { ForEach(model.pinned) { workflowRow($0) } }
        }
        if searching {
            if !model.all.isEmpty {
                WorkflowsSidebarGroupHeader(
                    title: L("Workflows"), isCollapsed: .constant(false), isSearching: true,
                    help: (show: "", hide: ""))
                ForEach(model.all) { workflowRow($0) }
            }
        } else {
            libraryGroup
            collectionsGroup
        }
        if !model.workspaces.isEmpty {
            WorkflowsSidebarGroupHeader(
                title: L("Workspaces"), isCollapsed: $workspacesCollapsed, isSearching: searching,
                help: (show: L("Show workspaces"), hide: L("Hide workspaces")))
                .settingsLandingAnchor("workflows.workspaces")
            if !workspacesCollapsed || searching {
                ForEach(model.workspaces) { workspace in
                    destinationRow(workspace.name, icon: "person.3", isSelected: selection == .workspace(workspace.id)) {
                        windowState.selectWorkflowsPage(.workspace(workspace.id), fromSidebar: true)
                    }
                }
            }
        }
        if model.isEmpty, !query.isEmpty {
            SidebarNoResultsView(searchQuery: query) {
                searchText = ""
                query = ""
            }
            .padding(.top, theme.space.s24)
        }
    }

    /// All Workflows and the smart groups. Needs Attention shows only
    /// while something needs it; Shared by Me and From the Store only
    /// once they hold something.
    @ViewBuilder
    private var libraryGroup: some View {
        let items = libraryItems
        WorkflowsSidebarGroupHeader(
            title: L("Library"), isCollapsed: $libraryCollapsed, isSearching: false,
            help: (show: L("Show library"), hide: L("Hide library")))
            .settingsLandingAnchor("workflows.library")
        if !libraryCollapsed {
            ForEach(WorkflowLibraryScope.smartGroups, id: \.self) { scope in
                let count = WorkflowsLibraryModel.count(items, in: scope)
                if scope == .all || scope == .runsOnItsOwn || count > 0 {
                    WorkflowsSidebarPlaceRow(
                        icon: scope.icon, title: scope.title, count: count,
                        countIsAlert: scope == .needsAttention,
                        isSelected: selection == .library(scope)
                    ) {
                        windowState.selectWorkflowsPage(.library(scope), fromSidebar: true)
                    }
                    .settingsLandingAnchor("workflows.library.\(scope.token ?? "all")")
                }
            }
        }
    }

    /// The person's collections, with + to make one. A collection takes
    /// workflows dragged onto it.
    @ViewBuilder
    private var collectionsGroup: some View {
        let items = libraryItems
        WorkflowsSidebarGroupHeader(
            title: L("Collections"), isCollapsed: $collectionsCollapsed, isSearching: false,
            help: (show: L("Show collections"), hide: L("Hide collections"))
        ) { _ in
            SidebarRowActionButton(icon: "plus", help: "New Collection", action: onNewCollection)
                .accessibilityLabel(Text("New Collection", bundle: .module))
        }
        .settingsLandingAnchor("workflows.collections")
        if !collectionsCollapsed {
            if collections.collections.isEmpty {
                WorkflowsSidebarFoldRow(
                    title: L("New Collection…"), help: L("Group workflows however you like"), action: onNewCollection)
            }
            ForEach(collections.collections) { collection in
                WorkflowsSidebarPlaceRow(
                    face: collection.face, title: collection.name,
                    count: WorkflowsLibraryModel.count(items, in: .collection(collection.id)),
                    isSelected: selection == .library(.collection(collection.id)),
                    isDropTarget: dropTarget == collection.id
                ) {
                    windowState.selectWorkflowsPage(.library(.collection(collection.id)), fromSidebar: true)
                }
                .onDrop(
                    of: [.plainText],
                    isTargeted: Binding(
                        get: { dropTarget == collection.id },
                        set: { dropTarget = $0 ? collection.id : (dropTarget == collection.id ? nil : dropTarget) })
                ) { providers in
                    WorkflowsLibraryDrop.loadPayload(providers) { onDropOnCollection($0, collection.id) }
                }
            }
        }
    }

    @ViewBuilder
    private func workflowRow(_ row: WorkflowsSidebarModel.Row) -> some View {
        let label = WorkflowsSidebarWorkflowRow(
            row: row,
            isSelected: row.workflowID.map { selection == .workflow($0) } ?? false,
            onOpen: { open(row) },
            onRun: { onRun(row) },
            automatePopover: { close in
                guard let id = row.workflowID, let workflow = installed.workflow(id: id) else { return nil }
                return AnyView(
                    WorkflowAutomatePopover(
                        workflow: workflow,
                        onOpenPage: { intent in
                            close()
                            windowState.isWorkflowsDrawerPresented = false
                            windowState.showWorkflowAutomation(workflowID: id, intent: intent)
                        },
                        onSeeAllWays: {
                            close()
                            windowState.isWorkflowsDrawerPresented = false
                            windowState.selectWorkflowsPage(.workflow(id), fromSidebar: true)
                        },
                        onClose: close))
            })
        label.assignedContextMenu { menu(row.kind) }
    }

    private func open(_ row: WorkflowsSidebarModel.Row) {
        switch row.kind {
        case .installed(let id): windowState.selectWorkflowsPage(.workflow(id), fromSidebar: true)
        case .hosted: onRun(row)
        }
    }

    private func draftRow(_ draft: WorkflowsSidebarModel.DraftRow, isFolded: Bool) -> some View {
        let resume = {
            if let stored = drafts.draft(id: draft.id) {
                windowState.isWorkflowsDrawerPresented = false
                ArchitectLauncher.resume(stored, in: windowState)
            }
        }
        let delete = {
            if let stored = drafts.draft(id: draft.id) { onDeleteDraft(stored) }
        }
        return WorkflowsSidebarDraftRow(draft: draft, isFolded: isFolded, onOpen: resume, onDelete: delete) {
            Button(action: resume) { Label(L("Continue Editing"), systemImage: "pencil.and.outline") }
            Divider()
            Button(role: .destructive, action: delete) {
                Label(L("Delete Draft…"), systemImage: "trash")
            }
        }
    }

    private func destinationRow(
        _ title: String, icon: String, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        NavigatorLinkRow(icon: icon, title: title, isSelected: isSelected, action: action)
    }

    private func scrollToTarget(_ proxy: ScrollViewProxy) {
        guard let target = windowState.workflowsSidebarScrollTarget else { return }
        windowState.workflowsSidebarScrollTarget = nil
        if target == WorkflowsSidebarSection.drafts { draftsCollapsed = false }
        withAnimation(theme.motion.quick) { proxy.scrollTo(target, anchor: .top) }
    }

    // MARK: Footer

    private var footer: some View {
        NavigatorLinkRow(icon: "storefront", title: L("Osaurus Store"), action: { Self.openStore() }) {
            Image(systemName: "arrow.up.right")
                .glyphSize(.micro, weight: .semibold)
                .foregroundStyle(theme.text.tertiary)
                .accessibilityHidden(true)
        }
        .help(L("Workflows made by others, on store.osaurus.ai"))
        .accessibilityAddTraits(.isLink)
        .settingsLandingAnchor("workflows.store")
            .padding(.horizontal, theme.space.s16)
            .padding(.top, theme.space.s8)
            .padding(.bottom, theme.space.s16)
    }
}

// MARK: - Rows

/// A section header in the chat sidebar's anatomy: the title folds the
/// section, and a folded section still shows when one of its workflows is
/// running or waiting on you. A search keeps every section open.
private struct WorkflowsSidebarGroupHeader<Trailing: View>: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var live = WorkflowLiveRuns.shared
    let title: String
    @Binding var isCollapsed: Bool
    let isSearching: Bool
    let help: (show: String, hide: String)
    let workflowIDs: [UUID]
    let trailing: (Bool) -> Trailing

    init(
        title: String, isCollapsed: Binding<Bool>, isSearching: Bool, help: (show: String, hide: String),
        workflowIDs: [UUID] = [], @ViewBuilder trailing: @escaping (Bool) -> Trailing = { _ in EmptyView() }
    ) {
        self.title = title
        _isCollapsed = isCollapsed
        self.isSearching = isSearching
        self.help = help
        self.workflowIDs = workflowIDs
        self.trailing = trailing
    }

    var body: some View {
        let collapsed = isCollapsed && !isSearching
        NavigatorGroupHeader(
            title: title,
            isCollapsed: collapsed,
            isToggleEnabled: !isSearching,
            help: collapsed ? help.show : help.hide,
            activityStatus: collapsed ? activity : nil,
            onToggle: { withAnimation(theme.motion.quick) { isCollapsed.toggle() } },
            trailing: trailing
        )
        .padding(.top, theme.space.s14)
    }

    private var activity: SessionActivityMonitor.Status? {
        guard !workflowIDs.isEmpty else { return nil }
        let ids = Set(workflowIDs)
        return SessionActivityMonitor.rollUp(
            live.going.filter { ids.contains($0.workflowID) }.map { $0.isWaitingOnYou ? .waitingForInput : .working })
    }
}

/// One workflow: how it runs (a dot and a few words), then Automate and Run.
struct WorkflowsSidebarWorkflowRow: View {
    @Environment(\.theme) private var theme
    let row: WorkflowsSidebarModel.Row
    let isSelected: Bool
    let onOpen: () -> Void
    let onRun: () -> Void
    /// The bolt's popover; its argument closes it.
    let automatePopover: (_ close: @escaping () -> Void) -> AnyView?
    @State private var isHovered = false
    @State private var containsFocus = false
    @FocusState private var runFocused: Bool
    @State private var showsAutomate = false
    /// The presenter keeps a card hidden until it has a height.
    @State private var automateHeight: CGFloat = 0

    private var showsActions: Bool { isHovered || containsFocus || runFocused || showsAutomate }

    var body: some View {
        WorkflowLiveRunReader(workflowID: row.workflowID) { going in
            content(going: going)
        }
    }

    private func content(going: WorkflowLiveRuns.Summary?) -> some View {
        HStack(spacing: NavigatorRowMetrics.iconGap) {
            Group {
                if let going {
                    if going.isWaitingOnYou {
                        Image(systemName: "hand.raised.fill")
                            .glyphSize(.footnote, weight: .semibold)
                            .foregroundStyle(theme.statusInk(.warning))
                    } else {
                        SettingsSpinner(size: .mini)
                    }
                } else {
                    WorkflowStatusMark(status: row.status)
                }
            }
            .frame(width: NavigatorRowMetrics.iconColumn, height: theme.space.s16)
            .help(going?.shortLine ?? WorkflowStatusMark.label(row.status))
            HStack(spacing: theme.space.s4) {
                Text(verbatim: row.name)
                    .textStyle(.label)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                if row.isPublished {
                    Image(systemName: "globe")
                        .glyphSize(.micro, weight: .semibold)
                        .foregroundStyle(theme.text.tertiary)
                        .help(L("Published"))
                        .accessibilityLabel(Text("Published", bundle: .module))
                }
                if row.isNew {
                    Text("New", bundle: .module)
                        .componentInspectionText(41, role: .caption, fallback: .micro, weight: 600, theme: theme)
                        .foregroundStyle(theme.statusInk(.info))
                        .help(L("Added in the last few minutes"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(Text(verbatim: "\(row.name) · \(going?.shortLine ?? row.subtitle)"))
            .accessibilityValue(Text(verbatim: going?.shortLine ?? row.subtitle))
            .navigatorKeyboardRow(activate: onOpen)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { onOpen() }
            .accessibilityAction(named: Text("Run now", bundle: .module)) { onRun() }
            if showsActions { actions }
        }
        .padding(.leading, NavigatorRowMetrics.leadingInset)
        .padding(.trailing, NavigatorRowMetrics.trailingInset)
        .frame(height: NavigatorRowMetrics.rowHeight)
        .sidebarRowChrome(isSelected: isSelected, isHovered: isHovered)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: theme.space.s8) {
            if row.canAutomate {
                SidebarRowActionButton(icon: "bolt", help: "Automate") { showsAutomate.toggle() }
                    .assignedBaseKeyboardButton(41) { showsAutomate.toggle() }
                    .accessibilityLabel(Text("Automate \(row.name)", bundle: .module))
                    .anchoredCard(
                        isPresented: $showsAutomate,
                        size: CGSize(width: WorkflowAutomatePopover.width, height: automateHeight),
                        besideAnchor: true, shadowPadding: theme.space.s20, shadowPassesThrough: true,
                        accessibilityLabel: L("Automate \(row.name)")
                    ) {
                        automateCard
                    }
            }
            SettingsIconButton("play", help: "Run now", size: .extraExtraSmall, role: .secondary, action: onRun)
                .focused($runFocused)
                .allowsWindowActivationEvents(false)
                .accessibilityLabel(Text("Run \(row.name) now", bundle: .module))
        }
        .transition(.opacity)
    }

    /// The card leaves the sidebar, so it draws with the app theme rather
    /// than the sidebar's family scope, which would give it the sidebar's
    /// fill and no border. The surface wraps the scroll view so its shadow
    /// is not clipped.
    private var automateCard: some View {
        let cardTheme = theme.unscopedTheme
        return ScrollView(.vertical) {
            if showsAutomate, let card = automatePopover({ showsAutomate = false }) {
                card
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if abs(automateHeight - height) > 0.5 { automateHeight = max(1, height) }
                    }
            }
        }
        .scrollIndicators(.never)
        .clipShape(RoundedRectangle(cornerRadius: cardTheme.radius.xlarge, style: .continuous))
        .settingsChrome(.overlay)
        .environment(\.theme, cardTheme)
    }
}

/// A place in the library: a smart group (a plain glyph) or a collection
/// (its own symbol and color), with how many workflows it holds. A
/// collection lights up while workflows are dragged over it.
private struct WorkflowsSidebarPlaceRow: View {
    @Environment(\.theme) private var theme
    var icon: String?
    var face: WorkflowFace?
    let title: String
    let count: Int
    var countIsAlert = false
    let isSelected: Bool
    var isDropTarget = false
    let action: () -> Void
    @State private var isHovered = false

    init(
        icon: String? = nil, face: WorkflowFace? = nil, title: String, count: Int, countIsAlert: Bool = false,
        isSelected: Bool, isDropTarget: Bool = false, action: @escaping () -> Void
    ) {
        self.icon = icon
        self.face = face
        self.title = title
        self.count = count
        self.countIsAlert = countIsAlert
        self.isSelected = isSelected
        self.isDropTarget = isDropTarget
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s0) {
                Image(systemName: face?.glyph ?? icon ?? "folder")
                    .glyphSize(.footnote)
                    .foregroundStyle(
                        face.map { theme.dataInk($0.color.ink) }
                            ?? (isSelected ? theme.text.primary : theme.text.secondary))
                    .frame(width: NavigatorRowMetrics.iconColumn)
                    .padding(.leading, NavigatorRowMetrics.leadingInset)
                    .padding(.trailing, NavigatorRowMetrics.iconGap)
                Text(verbatim: title)
                    .textStyle(.label)
                    .foregroundStyle(isSelected ? theme.text.primary : theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(count)")
                    .textStyle(.caption, weight: countIsAlert ? 600 : nil)
                    .monospacedDigit()
                    .foregroundStyle(countIsAlert ? theme.statusInk(.error) : theme.text.tertiary)
                    .padding(.trailing, NavigatorRowMetrics.trailingInset)
            }
            .frame(height: NavigatorRowMetrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sidebarRowChrome(isSelected: isSelected || isDropTarget, isHovered: isHovered, compactChatStyle: true)
        .navigatorKeyboardRow(activate: action)
        .onHover { isHovered = $0 }
        .help(Text(verbatim: title))
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityValue(Text(verbatim: "\(count)"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Shows or hides the drafts past the newest few.
private struct WorkflowsSidebarFoldRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let help: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .textStyle(.caption)
                .foregroundStyle(isHovered ? theme.text.secondary : theme.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, NavigatorRowMetrics.leadingInset + NavigatorRowMetrics.iconColumn
                    + NavigatorRowMetrics.iconGap)
                .frame(minHeight: NavigatorRowMetrics.rowHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovered = $0 }
    }
}

/// A draft and where it stands: click to keep editing it. On hover, the
/// chat rows' ⋯ opens the same menu as a right-click. Not a
/// `NavigatorLinkRow`: a menu inside that row's button would not get its
/// own click. Reads its chat and its test itself, so a draft that changes
/// redraws only its row.
private struct WorkflowsSidebarDraftRow<Menu: View>: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var store = WorkflowDraftStore.shared
    @ObservedObject private var runs = WorkflowRunStore.shared
    @ObservedObject private var activity = SessionActivityMonitor.shared
    let draft: WorkflowsSidebarModel.DraftRow
    let isFolded: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let menu: () -> Menu
    @State private var isHovered = false
    @State private var containsFocus = false

    private var showsMenu: Bool { isHovered || containsFocus }

    private var state: WorkflowsSidebarModel.DraftState {
        guard let stored = store.draft(id: draft.id) else { return .draft }
        let latest = stored.testRunIDs.last.flatMap { runs.run(id: $0) }
        return WorkflowsSidebarModel.DraftState.derive(
            kind: DraftRevisionCache.status(stored, latest: latest).kind,
            chat: draft.sessionID.flatMap { activity.status(for: $0) },
            isEditing: draft.isEditing)
    }

    /// What hovering says: the name, where it stands, and when a folded one was last touched.
    private func hoverText(_ state: WorkflowsSidebarModel.DraftState) -> String {
        guard isFolded else { return "\(draft.name) · \(state.label)" }
        let day = WorkflowRunWords.day(draft.updatedAt, now: Date(), style: .current)
        return "\(draft.name) · \(state.label) · \(L("Last changed \(day)"))"
    }

    var body: some View {
        let control = theme.assignedMetric(SettingsButtonSize.extraSmall.assignment("height"), fallback: theme.space.s24)
        let state = state
        return HStack(spacing: theme.space.s0) {
            HStack(spacing: theme.space.s0) {
                WorkflowDraftStateMark(state: state)
                    .frame(width: NavigatorRowMetrics.iconColumn)
                    .padding(.leading, NavigatorRowMetrics.leadingInset)
                    .padding(.trailing, NavigatorRowMetrics.iconGap)
                Text(verbatim: draft.name)
                    .textStyle(.label)
                    .foregroundStyle(isFolded ? theme.text.secondary : theme.text.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .help(Text(verbatim: hoverText(state)))
            .accessibilityValue(Text(verbatim: state.label))
            .navigatorKeyboardRow(activate: onOpen)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onOpen() }
            .accessibilityAction(named: Text("Delete Draft", bundle: .module)) { onDelete() }
            AssignedActionMenu(accessibilityLabel: L("More actions")) {
                menu()
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(SettingsIconButtonStyle(size: .extraSmall, role: .tertiary))
            .frame(width: control, height: control)
            .opacity(showsMenu ? 1 : 0)
            .allowsHitTesting(showsMenu)
            .padding(.leading, theme.space.s4)
            .padding(.trailing, NavigatorRowMetrics.trailingInset)
        }
        .frame(height: NavigatorRowMetrics.rowHeight)
        .sidebarRowChrome(isSelected: false, isHovered: isHovered, compactChatStyle: true)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .onHover { isHovered = $0 }
        .assignedContextMenu(chatMenu: true, menuItems: menu)
        .environment(\.assignedMenuAppearance, .chatContext)
    }
}

/// Where a draft stands, never by color alone: a spinner while its chat
/// or test is going, then a glyph for each state.
struct WorkflowDraftStateMark: View {
    @Environment(\.theme) private var theme
    let state: WorkflowsSidebarModel.DraftState

    var body: some View {
        Group {
            switch state {
            case .building, .testing:
                SettingsSpinner(size: .mini)
            case .needsYou:
                glyph("hand.raised.fill", theme.statusInk(.warning))
            case .couldNotFinish:
                glyph("exclamationmark.circle.fill", theme.statusInk(.error))
            case .editing:
                glyph("pencil.circle", theme.statusInk(.info))
            case .readyToKeep:
                glyph("checkmark.circle.fill", theme.statusInk(.success))
            case .readyToTry:
                glyph("play.circle", theme.statusInk(.success))
            case .draft:
                glyph("pencil.and.outline", theme.text.tertiary)
            }
        }
        .frame(width: theme.space.s16, height: theme.space.s16)
        .help(state.label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: state.label))
    }

    private func glyph(_ name: String, _ ink: Color) -> some View {
        Image(systemName: name)
            .glyphSize(.footnote, weight: .semibold)
            .foregroundStyle(ink)
    }
}

/// How a workflow runs, never by color alone: a filled dot when it runs
/// on its own, a filled problem dot when it needs attention, a hollow
/// dot when only the person runs it, the setup glyph before it can run.
struct WorkflowStatusMark: View {
    @Environment(\.theme) private var theme
    let status: WorkflowsSidebarModel.Status

    var body: some View {
        Group {
            switch status {
            case .needsSetup:
                Image(systemName: "exclamationmark.circle")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.statusInk(.warning))
            case .problem:
                Image(systemName: "exclamationmark.circle.fill")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.statusInk(.error))
            case .automated:
                Circle().fill(theme.statusInk(.success))
                    .frame(width: theme.space.s8, height: theme.space.s8)
            case .paused:
                Image(systemName: "pause.circle")
                    .glyphSize(.footnote, weight: .semibold)
                    .foregroundStyle(theme.text.tertiary)
            case .manual:
                // The sidebar's family scope sets `stroke.default` to zero.
                Circle().strokeBorder(theme.text.tertiary, lineWidth: theme.unscopedTheme.stroke.default)
                    .frame(width: theme.space.s8, height: theme.space.s8)
            }
        }
        .frame(width: theme.space.s16, height: theme.space.s16)
        .help(Self.label(status))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.label(status)))
    }

    static func label(_ status: WorkflowsSidebarModel.Status) -> String {
        switch status {
        case .needsSetup: return L("Needs setup")
        case .problem: return L("Needs attention")
        case .automated: return L("Runs on its own")
        case .manual: return L("Run by hand")
        case .paused: return L("Paused")
        }
    }
}