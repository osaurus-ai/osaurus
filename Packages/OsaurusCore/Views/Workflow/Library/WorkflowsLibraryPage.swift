//
//  WorkflowsLibraryPage.swift
//  osaurus
//
//  A page of the Workflows library: All Workflows, a smart group, or one
//  collection. A header with the page's face, name, count and actions;
//  search, sort, and Grid or List (remembered per page); filter chips
//  that only show when they'd match something; then the workflows as
//  cards or rows. ⌘- and ⇧-click or a card's checkbox select several,
//  and a bar offers what makes sense for many at once. Cards drag onto
//  a collection in the sidebar. What it lists comes from
//  `WorkflowsLibraryModel`.
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What a library page asks the Workflows window to do.
struct WorkflowsLibraryActions {
    var open: (WorkflowLibraryItem.Kind) -> Void
    var run: (WorkflowLibraryItem.Kind) -> Void
    /// The item's ⋯ menu content.
    var menu: (WorkflowLibraryItem.Kind) -> AnyView
    var move: ([WorkflowLibraryItem.Kind], UUID?) -> Void
    var moveToNewCollection: ([WorkflowLibraryItem.Kind]) -> Void
    var uninstall: ([WorkflowLibraryItem.Kind]) -> Void
    var newWorkflow: (UUID?) -> Void
    var importFile: () -> Void
    var renameCollection: (WorkflowCollection) -> Void
    var changeLook: (WorkflowCollection) -> Void
    var deleteCollection: (WorkflowCollection) -> Void
}

enum WorkflowsLibraryLayout: String {
    case grid, list
}

struct WorkflowsLibraryPage: View {
    @Environment(\.theme) private var theme
    @ObservedObject var overview: WorkflowsOverviewModel
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var hostedLinks = HostedWorkflowLinkStore.shared
    @ObservedObject private var registryRecords = WorkflowRegistryRecordStore.shared
    @ObservedObject private var collections = WorkflowCollectionStore.shared
    @ObservedObject private var agents = AgentManager.shared

    let scope: WorkflowLibraryScope
    let actions: WorkflowsLibraryActions

    @AppStorage private var layoutStorage: String
    @AppStorage("workflowsLibrary.sort") private var sortStorage = WorkflowsSidebarSort.lastRun.rawValue
    /// My Order, as item sort keys joined by commas; the sidebar's old
    /// order carries over.
    @AppStorage("workflowsSidebar.manualOrder") private var manualOrderStorage = ""

    @State private var searchText = ""
    @State private var query = ""
    @State private var filters: Set<WorkflowLibraryFilter> = []
    @State private var selection: Set<WorkflowLibraryItem.Kind> = []
    @State private var anchor: Int?
    @State private var dropTarget: String?

    init(overview: WorkflowsOverviewModel, scope: WorkflowLibraryScope, actions: WorkflowsLibraryActions) {
        self.overview = overview
        self.scope = scope
        self.actions = actions
        let key = scope.collectionID == nil ? (scope.token ?? "all") : "collection"
        _layoutStorage = AppStorage(wrappedValue: WorkflowsLibraryLayout.grid.rawValue, "workflowsLibrary.layout.\(key)")
    }

    private var layout: WorkflowsLibraryLayout { WorkflowsLibraryLayout(rawValue: layoutStorage) ?? .grid }
    private var sort: WorkflowsSidebarSort { WorkflowsSidebarSort(rawValue: sortStorage) ?? .lastRun }
    private var manualOrder: [String] { manualOrderStorage.split(separator: ",").map(String.init) }
    private var collection: WorkflowCollection? { scope.collectionID.flatMap { collections.collection(id: $0) } }
    private var collectionNames: [UUID: String] {
        Dictionary(collections.collections.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }

    private var allItems: [WorkflowLibraryItem] {
        WorkflowsLibraryModel.items(
            workflows: installed.workflows,
            hostedLinks: hostedLinks.links,
            automations: overview.automationFacts,
            publishedTemplateIDs: Set(installed.workflows.map(\.templateID).filter { registryRecords.record(for: $0) != nil }),
            lastRunAt: overview.lastRunAt,
            agentWorkflowIDs: Set(agents.agents.flatMap(\.settings.enabledWorkflowIDs)),
            origin: { installed.origin(of: $0) })
    }

    var body: some View {
        let all = allItems
        let inScope = all.filter { WorkflowsLibraryModel.inScope($0, scope) }
        let shown = WorkflowsLibraryModel.shown(
            all, scope: scope, query: query, filters: filters, sort: sort, manualOrder: manualOrder,
            collectionNames: collectionNames)
        ScrollView {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                header(count: inScope.count)
                toolbar
                chips(inScope)
                if !selection.isEmpty { selectionBar(shown) }
                content(shown, all: all, inScope: inScope)
            }
            .mainPageColumn(theme)
        }
        .onChange(of: scope) { _, _ in selection = [] }
        .onExitCommand { if !selection.isEmpty { selection = [] } }
        .settingsLandingAnchor(scope.collectionID == nil ? "workflows.library" : "workflows.collection")
    }

    // MARK: Header

    @ViewBuilder
    private func header(count: Int) -> some View {
        HStack(alignment: .center, spacing: theme.space.s14) {
            if let collection {
                WorkflowFaceTile(face: collection.face, size: theme.space.s40)
            } else {
                LibraryIcon(symbol: scope.icon, tint: theme.text.secondary, size: theme.space.s40)
            }
            VStack(alignment: .leading, spacing: theme.space.s4) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                    Text(verbatim: collection?.name ?? scope.title)
                        .textStyle(.title)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: "\(count)")
                        .textStyle(.label)
                        .monospacedDigit()
                        .foregroundStyle(theme.text.tertiary)
                }
                Text(verbatim: scope.subtitle)
                    .font(SettingsFont.rowDescription)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: theme.space.s12)
            HStack(spacing: theme.space.s8) {
                SettingsButton(.secondary, "New Workflow", icon: "plus") { actions.newWorkflow(scope.collectionID) }
                    .help(L("Describe a task and Osaurus builds it"))
                    .settingsLandingAnchor("workflows.new")
                SettingsOverflowMenu(help: collection == nil ? "Library actions" : "Collection actions") {
                    if let collection {
                        Button { actions.renameCollection(collection) } label: {
                            Label(L("Rename Collection…"), systemImage: "pencil")
                        }
                        Button { actions.changeLook(collection) } label: {
                            Label(L("Change Color and Glyph…"), systemImage: "paintpalette")
                        }
                        Divider()
                        Button(role: .destructive) { actions.deleteCollection(collection) } label: {
                            Label(L("Delete Collection…"), systemImage: "trash")
                        }
                    } else {
                        Button(action: actions.importFile) {
                            Label(L("Import from File…"), systemImage: "doc.badge.plus")
                        }
                        Button { selectAll() } label: {
                            Label(L("Select All"), systemImage: "checkmark.circle")
                        }
                    }
                }
            }
            .fixedSize()
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: theme.space.s8) {
            SearchField(text: $searchText, placeholder: "Search \(collection?.name ?? scope.title)")
                .task(id: searchText) {
                    let text = searchText
                    if !text.trimmingCharacters(in: .whitespaces).isEmpty {
                        try? await Task.sleep(for: SearchDebounce.interval)
                        guard !Task.isCancelled else { return }
                    }
                    if query != text { query = text }
                }
                .settingsLandingAnchor("workflows.library.search")
            SettingsMenuButton(.tertiary, L("Sort: \(sort.title)"), icon: "arrow.up.arrow.down", size: .compact, verbatim: true) {
                ForEach(WorkflowsSidebarSort.allCases, id: \.self) { option in
                    Button {
                        withAnimation(theme.motion.quick) { sortStorage = option.rawValue }
                    } label: {
                        if option == sort {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(verbatim: option.title)
                        }
                    }
                }
            }
            .fixedSize()
            .settingsLandingAnchor("workflows.library.sort")
            Spacer(minLength: theme.space.s8)
            HStack(spacing: theme.space.s2) {
                SettingsIconButton("square.grid.2x2", help: "Grid", size: .compact, isActive: layout == .grid) {
                    layoutStorage = WorkflowsLibraryLayout.grid.rawValue
                }
                SettingsIconButton("list.bullet", help: "List", size: .compact, isActive: layout == .list) {
                    layoutStorage = WorkflowsLibraryLayout.list.rawValue
                }
            }
            .settingsLandingAnchor("workflows.library.layout")
        }
    }

    @ViewBuilder
    private func chips(_ inScope: [WorkflowLibraryItem]) -> some View {
        let available = WorkflowsLibraryModel.availableFilters(inScope, active: filters)
        if !available.isEmpty {
            FilterChipScroller {
                ForEach(available, id: \.self) { filter in
                    FilterChip(filter.title, icon: filter.icon, isSelected: filters.contains(filter)) {
                        withAnimation(theme.motion.quick) {
                            if filters.contains(filter) { filters.remove(filter) } else { filters.insert(filter) }
                        }
                    }
                }
            }
        }
    }

    // MARK: Selection

    private func selectionBar(_ shown: [WorkflowLibraryItem]) -> some View {
        let kinds = shown.map(\.kind).filter { selection.contains($0) }
        return HStack(spacing: theme.space.s10) {
            Text(verbatim: L("\(selection.count) selected"))
                .textStyle(.label, weight: 600)
                .foregroundStyle(theme.text.primary)
            Text("Drag them onto a collection in the sidebar, too.", bundle: .module)
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
                .lineLimit(1)
            Spacer(minLength: theme.space.s8)
            SettingsButton(.tertiary, "Clear", size: .compact) { selection = [] }
            SettingsButton(.tertiary, "Uninstall…", size: .compact) { actions.uninstall(kinds) }
            SettingsMenuButton(.secondary, "Move To", icon: "folder", size: .compact) {
                WorkflowMoveToMenuContent(
                    collections: collections.collections, onMove: { id in
                        actions.move(kinds, id)
                        selection = []
                    },
                    onNewCollection: {
                        actions.moveToNewCollection(kinds)
                        selection = []
                    })
            }
            .fixedSize()
            .settingsLandingAnchor("workflows.moveTo")
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s8)
        .settingsChrome(.overlay)
        .settingsLandingAnchor("workflows.library.select")
        .transition(.opacity)
    }

    private func selectAll() {
        let all = allItems.filter { WorkflowsLibraryModel.inScope($0, scope) }
        selection = Set(all.map(\.kind))
    }

    private func click(_ item: WorkflowLibraryItem, at index: Int, in shown: [WorkflowLibraryItem]) {
        let flags = NSEvent.modifierFlags
        if let next = WorkflowsLibraryModel.click(
            item.kind, at: index, in: shown, selection: selection, anchor: anchor,
            command: flags.contains(.command), shift: flags.contains(.shift))
        {
            selection = next.selection
            anchor = next.anchor
        } else {
            actions.open(item.kind)
        }
    }

    private func toggle(_ item: WorkflowLibraryItem, at index: Int) {
        if selection.contains(item.kind) { selection.remove(item.kind) } else { selection.insert(item.kind) }
        anchor = index
    }

    // MARK: Content

    @ViewBuilder
    private func content(_ shown: [WorkflowLibraryItem], all: [WorkflowLibraryItem], inScope: [WorkflowLibraryItem])
        -> some View
    {
        if shown.isEmpty {
            emptyState(isFiltered: !inScope.isEmpty)
        } else if layout == .grid {
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 210), spacing: theme.space.s12, alignment: .top)],
                alignment: .leading, spacing: theme.space.s12
            ) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                    WorkflowLibraryCard(
                        item: item,
                        collectionName: scope == .all ? item.collectionID.flatMap { collectionNames[$0] } : nil,
                        isSelected: selection.contains(item.kind),
                        anySelected: !selection.isEmpty,
                        isDropTarget: dropTarget == item.sortKey,
                        onClick: { click(item, at: index, in: shown) },
                        onToggle: { toggle(item, at: index) },
                        onRun: { actions.run(item.kind) },
                        menu: { actions.menu(item.kind) })
                    .modifier(draggable(item, all: all))
                }
            }
        } else {
            listHeader
            VStack(spacing: theme.space.s0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().opacity(0.6) }
                    WorkflowLibraryListRow(
                        item: item,
                        place: collection == nil
                            ? (item.collectionID.flatMap { collectionNames[$0] } ?? L("No collection"))
                            : item.origin.label,
                        isSelected: selection.contains(item.kind),
                        isDropTarget: dropTarget == item.sortKey,
                        onClick: { click(item, at: index, in: shown) },
                        onToggle: { toggle(item, at: index) },
                        onRun: { actions.run(item.kind) },
                        menu: { actions.menu(item.kind) })
                    .modifier(draggable(item, all: all))
                }
            }
            .settingsChrome(.canvas)
        }
    }

    private var listHeader: some View {
        HStack(spacing: theme.space.s10) {
            Color.clear.frame(width: theme.space.s20)
            Text("Name", bundle: .module).frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if collection == nil { Text("Collection", bundle: .module) } else { Text("Origin", bundle: .module) }
            }
            .frame(width: WorkflowLibraryListRow.placeWidth, alignment: .leading)
            Text("Last Run", bundle: .module).frame(width: WorkflowLibraryListRow.statusWidth, alignment: .leading)
            Color.clear.frame(width: WorkflowLibraryListRow.trailingWidth)
        }
        .textStyle(.caption)
        .foregroundStyle(theme.text.tertiary)
        .padding(.horizontal, theme.space.s12)
        .padding(.bottom, -theme.space.s8)
    }

    @ViewBuilder
    private func emptyState(isFiltered: Bool) -> some View {
        VStack(spacing: theme.space.s8) {
            if isFiltered {
                Text("No workflows match", bundle: .module)
                    .textStyle(.label, weight: 600)
                    .foregroundStyle(theme.text.primary)
                SettingsButton(.tertiary, "Clear Search and Filters", size: .compact) {
                    searchText = ""
                    query = ""
                    filters = []
                }
            } else {
                Text(verbatim: emptyMessage)
                    .font(SettingsFont.rowDescription)
                    .foregroundStyle(theme.text.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, theme.space.s48)
    }

    private var emptyMessage: String {
        switch scope {
        case .all: return L("No workflows yet. Start one with New Workflow.")
        case .runsOnItsOwn: return L("Nothing runs on its own yet. Add a schedule, a folder, or an event on a workflow's page.")
        case .needsAttention: return L("Nothing needs attention.")
        case .sharedByMe: return L("You haven't published a workflow yet. Choose Publish… in a workflow's menu.")
        case .fromStore: return L("Nothing from the Osaurus Store yet.")
        case .collection:
            return L("Nothing here yet. Drag workflows onto this collection in the sidebar, or use Move To in a workflow's menu.")
        }
    }

    // MARK: Drag

    private func draggable(_ item: WorkflowLibraryItem, all: [WorkflowLibraryItem]) -> LibraryItemDrag {
        let dragged = selection.contains(item.kind) ? all.map(\.kind).filter { selection.contains($0) } : [item.kind]
        return LibraryItemDrag(
            payload: WorkflowsLibraryModel.dragPayload(dragged),
            acceptsReorder: sort == .manual && query.isEmpty,
            onTargeted: { dropTarget = $0 ? item.sortKey : (dropTarget == item.sortKey ? nil : dropTarget) },
            onDropPayload: { payload in
                let moved = Set(
                    WorkflowsLibraryModel.kinds(fromDragPayload: payload).compactMap { kind in
                        all.first { $0.kind == kind }?.sortKey
                    })
                guard !moved.isEmpty, !moved.contains(item.sortKey) else { return }
                let everything = WorkflowsLibraryModel.order(all, by: .manual, manualOrder: manualOrder)
                manualOrderStorage = WorkflowsLibraryModel.reorder(everything, moving: moved, before: item.sortKey)
                    .joined(separator: ",")
            })
    }
}

/// Drags a card's payload out (onto a sidebar collection) and, under My
/// Order, takes another card dropped on it as a move before it.
private struct LibraryItemDrag: ViewModifier {
    let payload: String
    let acceptsReorder: Bool
    let onTargeted: (Bool) -> Void
    let onDropPayload: @MainActor (String) -> Void

    func body(content: Content) -> some View {
        content
            .onDrag { NSItemProvider(object: payload as NSString) }
            .onDrop(
                of: acceptsReorder ? [UTType.plainText] : [],
                isTargeted: Binding(get: { false }, set: { onTargeted($0) })
            ) { providers in
                WorkflowsLibraryDrop.loadPayload(providers, then: onDropPayload)
            }
    }
}

/// Reads a library drag's payload from dropped providers.
enum WorkflowsLibraryDrop {
    @MainActor
    static func loadPayload(_ providers: [NSItemProvider], then handle: @escaping @MainActor (String) -> Void) -> Bool {
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String else { return }
            Task { @MainActor in handle(text) }
        }
        return true
    }
}

/// Move To's choices for a bar acting on several workflows; nothing is
/// checked because the selection may be spread across places.
struct WorkflowMoveToMenuContent: View {
    let collections: [WorkflowCollection]
    let onMove: (UUID?) -> Void
    let onNewCollection: () -> Void

    var body: some View {
        ForEach(collections) { collection in
            Button { onMove(collection.id) } label: { Text(verbatim: collection.name) }
        }
        Button { onMove(nil) } label: { Text("No Collection", bundle: .module) }
        Divider()
        Button(action: onNewCollection) { Label(L("New Collection…"), systemImage: "folder.badge.plus") }
    }
}

// MARK: - Faces and marks

extension WorkflowColor {
    var ink: DataInk {
        switch self {
        case .blue: return .blue
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .teal: return .teal
        case .pink: return .pink
        case .indigo: return .indigo
        case .cyan: return .cyan
        case .gray: return .gray
        }
    }
}

/// A workflow's or collection's symbol on its color.
struct WorkflowFaceTile: View {
    @Environment(\.theme) private var theme
    let face: WorkflowFace
    var size: CGFloat = 36

    var body: some View {
        LibraryIcon(symbol: face.glyph, tint: theme.dataInk(face.color.ink), size: size)
            .accessibilityHidden(true)
    }
}

/// The few glyphs that say how a workflow can start and where it is:
/// on its own, by agents, published, waiting on setup.
struct WorkflowLibraryMarks: View {
    @Environment(\.theme) private var theme
    let item: WorkflowLibraryItem

    private var marks: [(icon: String, help: String, warning: Bool)] {
        var marks: [(String, String, Bool)] = []
        if item.isAutomated { marks.append(("repeat", L("Runs on its own"), false)) }
        if item.agentsCanStart {
            marks.append(("person.crop.circle.badge.checkmark", L("Agents and the Orchestrator can start this"), false))
        }
        if item.isPublished { marks.append(("globe", L("Published to the Osaurus Store"), false)) }
        if item.needsSetup { marks.append(("exclamationmark.circle", L("Needs setup before it can run"), true)) }
        if item.isHosted { marks.append(("person.2", L("Runs on a teammate's Mac"), false)) }
        return marks
    }

    var body: some View {
        HStack(spacing: theme.space.s6) {
            ForEach(marks, id: \.icon) { mark in
                Image(systemName: mark.icon)
                    .glyphSize(.footnote, weight: .medium)
                    .foregroundStyle(mark.warning ? theme.statusInk(.warning) : theme.text.tertiary)
                    .help(mark.help)
                    .accessibilityLabel(Text(verbatim: mark.help))
            }
        }
    }
}

/// A workflow's status mark and its few words; red words when it needs
/// attention.
private struct WorkflowLibraryStatusLine: View {
    @Environment(\.theme) private var theme
    let item: WorkflowLibraryItem

    var body: some View {
        HStack(spacing: theme.space.s6) {
            WorkflowStatusMark(status: item.status)
            Text(verbatim: item.statusLine)
                .textStyle(.caption)
                .foregroundStyle(item.status == .problem ? theme.statusInk(.error) : theme.text.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

// MARK: - Card

struct WorkflowLibraryCard: View {
    @Environment(\.theme) private var theme
    let item: WorkflowLibraryItem
    /// On All Workflows, the collection it's in.
    let collectionName: String?
    let isSelected: Bool
    let anySelected: Bool
    let isDropTarget: Bool
    let onClick: () -> Void
    let onToggle: () -> Void
    let onRun: () -> Void
    let menu: () -> AnyView
    @State private var isHovered = false
    @State private var containsFocus = false

    private var showsControls: Bool { (isHovered || containsFocus) && !anySelected }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .top) {
                WorkflowFaceTile(face: item.face)
                Spacer(minLength: theme.space.s8)
                if isHovered || anySelected || isSelected {
                    WorkflowLibraryCheckbox(isOn: isSelected, name: item.name, action: onToggle)
                }
            }
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: item.name)
                    .textStyle(.label, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(2)
                if !item.summary.isEmpty {
                    Text(verbatim: item.summary)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: theme.space.s0)
            HStack(spacing: theme.space.s6) {
                WorkflowLibraryStatusLine(item: item)
                Spacer(minLength: theme.space.s4)
                if showsControls {
                    HStack(spacing: theme.space.s4) {
                        SettingsButton(.secondary, "Run…", icon: "play", size: .compact, action: onRun)
                            .help(L("Open its run form"))
                        AssignedActionMenu(accessibilityLabel: L("Workflow actions")) {
                            menu()
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .buttonStyle(SettingsIconButtonStyle(size: .compact, role: .tertiary))
                        .fixedSize()
                        .help(L("Workflow actions"))
                    }
                    .transition(.opacity)
                } else {
                    WorkflowLibraryMarks(item: item)
                }
            }
            .frame(minHeight: (theme.space.s24 + theme.space.s4))
            if let collectionName {
                Text(verbatim: collectionName)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, minHeight: 156, alignment: .topLeading)
        .background {
            RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                .fill(isSelected ? theme.surface.selected : (isHovered ? theme.surface.hover : theme.surface.canvas))
        }
        .overlay {
            RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous)
                .strokeBorder(
                    isSelected || isDropTarget ? theme.border.focus : theme.border.subtle,
                    lineWidth: isSelected || isDropTarget ? theme.stroke.focus : theme.stroke.default)
        }
        .contentShape(RoundedRectangle(cornerRadius: theme.radius.large, style: .continuous))
        .onTapGesture(perform: onClick)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .assignedContextMenu { menu() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityValue(Text(verbatim: item.statusLine))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { onClick() }
    }
}

/// The checkbox a card or row shows to join a multi-select.
private struct WorkflowLibraryCheckbox: View {
    let isOn: Bool
    let name: String
    let action: () -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) { EmptyView() }
            .settingsCheckbox()
            .labelsHidden()
            .accessibilityLabel(Text("Select \(name)", bundle: .module))
    }
}

// MARK: - List row

struct WorkflowLibraryListRow: View {
    @Environment(\.theme) private var theme
    let item: WorkflowLibraryItem
    /// Its collection on a smart group page, where it came from on a
    /// collection's.
    let place: String
    let isSelected: Bool
    let isDropTarget: Bool
    let onClick: () -> Void
    let onToggle: () -> Void
    let onRun: () -> Void
    let menu: () -> AnyView
    @State private var isHovered = false
    @State private var containsFocus = false

    static let placeWidth: CGFloat = 140
    static let statusWidth: CGFloat = 180
    static let trailingWidth: CGFloat = 116

    private var showsControls: Bool { isHovered || containsFocus }

    var body: some View {
        HStack(spacing: theme.space.s10) {
            WorkflowLibraryCheckbox(isOn: isSelected, name: item.name, action: onToggle)
                .frame(width: theme.space.s20)
            HStack(spacing: theme.space.s10) {
                WorkflowFaceTile(face: item.face, size: (theme.space.s24 + theme.space.s4))
                VStack(alignment: .leading, spacing: theme.space.s0) {
                    Text(verbatim: item.name)
                        .textStyle(.label, weight: 500)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    if !item.summary.isEmpty {
                        Text(verbatim: item.summary)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.tertiary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: place)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(1)
                .frame(width: Self.placeWidth, alignment: .leading)
            WorkflowLibraryStatusLine(item: item)
                .frame(width: Self.statusWidth, alignment: .leading)
            ZStack(alignment: .trailing) {
                if showsControls {
                    HStack(spacing: theme.space.s4) {
                        SettingsIconButton("play", help: "Run…", size: .extraSmall, role: .secondary, action: onRun)
                            .accessibilityLabel(Text("Run \(item.name)", bundle: .module))
                        AssignedActionMenu(accessibilityLabel: L("Workflow actions")) {
                            menu()
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .buttonStyle(SettingsIconButtonStyle(size: .extraSmall, role: .tertiary))
                        .fixedSize()
                        .help(L("Workflow actions"))
                    }
                } else {
                    WorkflowLibraryMarks(item: item)
                }
            }
            .frame(width: Self.trailingWidth, alignment: .trailing)
        }
        .padding(.horizontal, theme.space.s12)
        .padding(.vertical, theme.space.s8)
        .background {
            Rectangle().fill(
                isSelected ? theme.surface.selected : (isHovered ? theme.surface.hover : Color.clear))
        }
        .overlay {
            if isDropTarget {
                Rectangle().strokeBorder(theme.border.focus, lineWidth: theme.stroke.focus)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onClick)
        .onHover { isHovered = $0 }
        .onPreferenceChange(AssignedDescendantFocusKey.self) { containsFocus = $0 }
        .assignedContextMenu { menu() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.name))
        .accessibilityValue(Text(verbatim: item.statusLine))
        .accessibilityAction { onClick() }
    }
}
