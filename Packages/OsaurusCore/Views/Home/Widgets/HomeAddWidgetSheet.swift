//
//  HomeAddWidgetSheet.swift
//  osaurus
//
//  Add widget, for Home's board or a Space's: a gallery. Workflows on the left, newest
//  run first, with search; the picked one's widgets on the right, drawn at
//  the size they take on the board from its latest run (or their sample,
//  tagged Sample), each with Add. A workflow with no widget offers
//  its Last result and Design a widget. It stays open, so several can be
//  added in one visit.
//

import SwiftUI

struct HomeAddWidgetSheet: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    /// The board widgets are added to.
    var board: SpaceBoard = .home
    /// The workflow it opens on; nil picks the first with something to add.
    var initialSelection: UUID?
    let onClose: () -> Void

    @ObservedObject private var store = SpaceBoardStore.shared
    @ObservedObject private var installed = InstalledWorkflowStore.shared
    @ObservedObject private var overview = HomeNeedsYouModel.shared.overview

    @State private var query = ""
    @State private var selection: UUID?
    @State private var confirmingDesign: InstalledWorkflow?

    static let width: CGFloat = 980
    static let height: CGFloat = 680
    static let sidebarWidth: CGFloat = 280

    private func groups(now: Date) -> [HomeAddWidgetGroup] {
        HomeAddWidgetModel.groups(
            workflows: installed.workflows,
            onBoard: Set(store.entries(in: board).map { "\($0.workflowID.uuidString)/\($0.widgetID)" }),
            lastRunAt: overview.lastRunAt, automations: overview.automationFacts,
            isDrawable: { HomeWidgetModel.shared.isDrawable($0) }, now: now)
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let shown = HomeAddWidgetModel.shown(groups(now: context.date), query: query)
            let selected = shown.first { $0.workflowID == selection } ?? shown.first
            VStack(spacing: theme.space.s0) {
                SettingsSheetHeader(
                    icon: "square.grid.2x2", title: "Add widget",
                    subtitleText: board == .home
                        ? L("Pick a workflow to see its widget, then add it to Home.")
                        : L("Pick a workflow to see its widget, then add it to \(store.name(of: board))."),
                    onClose: onClose)
                HStack(spacing: theme.space.s0) {
                    sidebar(shown, selected: selected?.workflowID)
                        .frame(width: Self.sidebarWidth)
                    ThemeHairlineDivider(axis: .vertical, color: theme.border.default)
                    detail(selected, now: context.date)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(maxHeight: .infinity)
                SettingsSheetFooter(primary: .init(label: "Done", handler: onClose))
            }
        }
        .frame(width: Self.width, height: Self.height)
        .settingsSheetSurface()
        .themedAlert(
            L("Design a Widget"),
            isPresented: Binding(get: { confirmingDesign != nil }, set: { if !$0 { confirmingDesign = nil } }),
            message: confirmingDesign.map { ArchitectLauncher.designWidgetExplainer(
                    $0.name, madeByYou: InstalledWorkflowStore.shared.origin(of: $0) == .mine) } ?? "",
            primaryButton: .primary(L("Start Designing"), action: {
                if let workflow = confirmingDesign {
                    onClose()
                    ArchitectLauncher.designWidget(workflow, in: windowState)
                }
                confirmingDesign = nil
            }),
            secondaryButton: .cancel(L("Cancel")),
            presentationStyle: .contained)
        .onAppear { selection = initialSelection ?? HomeAddWidgetModel.firstSelection(groups(now: Date())) }
    }

    // MARK: Workflows

    private func sidebar(_ shown: [HomeAddWidgetGroup], selected: UUID?) -> some View {
        VStack(spacing: theme.space.s0) {
            SearchField(
                text: $query, placeholder: "Search workflows and widgets", fillsAvailableWidth: true, autofocus: true)
                .padding(theme.space.s12)
            if shown.isEmpty {
                noMatches
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: theme.space.s2) {
                        ForEach(shown) { group in
                            HomeAddWidgetRow(
                                group: group, isSelected: group.workflowID == selected, onBoardLabel: onBoardLabel
                            ) {
                                selection = group.workflowID
                            }
                        }
                    }
                    .padding(.horizontal, theme.space.s8)
                    .padding(.bottom, theme.space.s12)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(theme.surface.subtle)
    }

    private var noMatches: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(verbatim: installed.workflows.isEmpty ? L("No workflows yet") : L("Nothing matches"))
                .textStyle(.body, weight: 600)
                .foregroundStyle(theme.text.primary)
            if installed.workflows.isEmpty {
                Text(verbatim: L("Workflows you add show here with their widgets."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
            } else {
                Text(verbatim: L("Try a different word."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                SettingsButton(.secondary, L("Clear search"), size: .compact, verbatim: true) { query = "" }
                    .fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s8)
    }

    // MARK: The picked workflow

    @ViewBuilder
    private func detail(_ group: HomeAddWidgetGroup?, now: Date) -> some View {
        if let group, let workflow = installed.workflow(id: group.workflowID) {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s24) {
                    VStack(alignment: .leading, spacing: theme.space.s4) {
                        Text(verbatim: group.name)
                            .font(SettingsFont.cardTitle)
                            .foregroundStyle(theme.text.primary)
                            .accessibilityAddTraits(.isHeader)
                        if let summary = workflow.summary, !summary.isEmpty {
                            Text(verbatim: summary)
                                .textStyle(.body)
                                .foregroundStyle(theme.text.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text(verbatim: group.line)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.tertiary)
                    }
                    if !group.hasWidgets { noWidget(workflow) }
                    ForEach(group.items) { item in
                        HomeAddWidgetOption(
                            item: item, workflow: workflow, now: now, store: store, board: board,
                            onBoardLabel: onBoardLabel,
                            showsTitle: HomeAddWidgetModel.showsTitle(item, in: group))
                    }
                }
                .padding(theme.space.s24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(group.workflowID)
            .task(id: group.workflowID) { HomeWidgetModel.shared.track([group.workflowID]) }
        }
    }

    private var onBoardLabel: String { board == .home ? L("On Home") : L("In this Space") }

    private func noWidget(_ workflow: InstalledWorkflow) -> some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: L("No widget yet"))
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                Text(verbatim: L("Show its latest result as it is, or have the Architect design a widget for it."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(.secondary, L("Design a widget"), icon: "wand.and.stars", size: .compact, verbatim: true) {
                confirmingDesign = workflow
            }
            .fixedSize()
        }
        .padding(theme.space.s12)
        .settingsChrome(.subtle)
    }
}

/// A workflow in the gallery's list: its name, how many widgets it has and
/// when it last ran, and a check when something of it is on the board.
private struct HomeAddWidgetRow: View {
    @Environment(\.theme) private var theme
    let group: HomeAddWidgetGroup
    let isSelected: Bool
    let onBoardLabel: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s8) {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: group.name)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    Text(verbatim: HomeAddWidgetModel.rowLine(group))
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: theme.space.s4)
                if group.onBoardCount > 0 {
                    Image(systemName: "checkmark.circle.fill")
                        .glyphSize(.label)
                        .foregroundStyle(theme.text.secondary)
                        .help(onBoardLabel)
                        .accessibilityLabel(Text(verbatim: onBoardLabel))
                }
            }
            .padding(.horizontal, theme.space.s10)
            .padding(.vertical, theme.space.s8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .sidebarRowChrome(isSelected: isSelected, isHovered: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// One widget the picked workflow offers: its name and what it shows, its
/// size and where the preview comes from, Add (On Home with Remove, or
/// with Add another when copies can differ by input), and the widget drawn
/// as the board will draw it.
private struct HomeAddWidgetOption: View {
    @Environment(\.theme) private var theme
    let item: HomeAddWidgetItem
    let workflow: InstalledWorkflow
    let now: Date
    @ObservedObject var store: SpaceBoardStore
    let board: SpaceBoard
    let onBoardLabel: String
    /// Off for a workflow's only widget named like the workflow.
    var showsTitle = true
    @ObservedObject private var model = HomeWidgetModel.shared
    @State private var askingInputs = false

    private var widget: WorkflowWidget? {
        item.isLastResult ? nil : workflow.definition.widgets.first { $0.id == item.widgetID }
    }

    /// The workflow takes inputs a widget can keep, so each copy can have its
    /// own and Add stays available.
    private var takesInputs: Bool { !WidgetParameters.fields(workflow.definition.inputSchema).isEmpty }

    private var copies: Int {
        store.entries(in: board).filter { $0.workflowID == item.workflowID && $0.widgetID == item.widgetID }.count
    }

    /// The latest finished run, when the widget can draw it; one from
    /// before the output changed falls back to the sample.
    private var run: WorkflowRun? {
        guard
            let latest = HomeWidgetModel.settled(
                model.runs(for: workflow.id, scope: widget?.runInput?.objectValue ?? [:])
            )
            .first(where: { $0.status == .completed })
        else { return nil }
        if let widget, !WidgetFit.draws(widget, output: latest.output) { return nil }
        return latest
    }

    private var previewWidth: CGFloat {
        item.size == .full ? HomeLayout.leftLaneWidth : (HomeLayout.leftLaneWidth - theme.space.s16) / 2
    }

    var body: some View {
        let run = run
        let source = HomeAddWidgetModel.PreviewSource.make(
            hasRun: run != nil, hasSample: widget?.sample != nil,
            drawsWithoutResult: widget.map { $0.kind == .capture || $0.kind == .quickAction } ?? false)
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(alignment: .top, spacing: theme.space.s12) {
                VStack(alignment: .leading, spacing: theme.space.s4) {
                    if showsTitle {
                        Text(verbatim: item.title)
                            .textStyle(.body, weight: 600)
                            .foregroundStyle(theme.text.primary)
                    }
                    if let summary = item.summary ?? (item.isLastResult ? L("Shows its latest result as it is.") : nil),
                        !summary.isEmpty
                    {
                        Text(verbatim: summary)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    facts(source)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                action
            }
            preview(run: run, source: source)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: item.title))
    }

    private func facts(_ source: HomeAddWidgetModel.PreviewSource) -> some View {
        HStack(spacing: theme.space.s6) {
            Text(verbatim: item.size == .full ? L("Full width") : L("Half width"))
            Text(verbatim: "·").accessibilityHidden(true)
            if source == .sample { StatusChip(L("Sample"), tone: .info) }
            Text(verbatim: source.caption)
        }
        .textStyle(.caption)
        .foregroundStyle(theme.text.tertiary)
    }

    /// A first copy is added as it comes unless the workflow requires an
    /// input it has no value for; a further copy always asks, since only
    /// different inputs tell copies apart.
    @ViewBuilder
    private var action: some View {
        if takesInputs {
            HStack(spacing: theme.space.s8) {
                if copies > 0 {
                    Label(copiesLabel, systemImage: "checkmark.circle.fill")
                        .textStyle(.caption, weight: 600)
                        .foregroundStyle(theme.text.secondary)
                    SettingsButton(.secondary, L("Add another…"), icon: "plus", size: .compact, verbatim: true) {
                        askingInputs = true
                    }
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: addLabel))
                } else if WidgetParameters.asksBeforeAdding(
                    workflow.definition.inputSchema, runInput: widget?.runInput?.objectValue ?? [:])
                {
                    SettingsButton(.primary, L("Add…"), icon: "plus", size: .compact, verbatim: true) {
                        askingInputs = true
                    }
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: addLabel))
                } else {
                    addButton
                }
            }
            .popover(isPresented: $askingInputs, arrowEdge: .bottom) {
                WidgetInputsPopover(
                    title: addLabel, inputSchema: workflow.definition.inputSchema,
                    initial: widget?.runInput?.objectValue ?? [:], confirmLabel: L("Add"),
                    onSave: { parameters in
                        let added = withAnimation(theme.motion.quick) {
                            store.add(
                                item.workflowID, widgetID: item.widgetID, size: item.size, parameters: parameters,
                                to: board)
                        }
                        guard added != nil else {
                            return board == .home
                                ? L("This widget is already on Home with these inputs.")
                                : L("This widget is already in this Space with these inputs.")
                        }
                        askingInputs = false
                        return nil
                    },
                    onCancel: { askingInputs = false })
            }
        } else if item.isOnBoard {
            HStack(spacing: theme.space.s8) {
                Label(onBoardLabel, systemImage: "checkmark.circle.fill")
                    .textStyle(.caption, weight: 600)
                    .foregroundStyle(theme.text.secondary)
                SettingsButton(.tertiary, L("Remove"), size: .compact, verbatim: true) {
                    if let entry = store.entries(in: board).first(where: {
                        $0.workflowID == item.workflowID && $0.widgetID == item.widgetID
                    }) {
                        withAnimation(theme.motion.quick) { store.remove(entry, from: board) }
                        WidgetAutomations.deleteBound(to: [entry.id])
                    }
                }
                .fixedSize()
                .accessibilityLabel(
                    Text(
                        verbatim: board == .home
                            ? L("Remove \(item.title) from Home")
                            : L("Remove \(item.title) from \(store.name(of: board))")))
            }
        } else {
            addButton
        }
    }

    /// Add with the widget's own `run_input`, no questions.
    private var addButton: some View {
        SettingsButton(.primary, L("Add"), icon: "plus", size: .compact, verbatim: true) {
            withAnimation(theme.motion.quick) {
                _ = store.add(item.workflowID, widgetID: item.widgetID, size: item.size, to: board)
            }
        }
        .fixedSize()
        .accessibilityLabel(Text(verbatim: addLabel))
    }

    private var addLabel: String {
        board == .home ? L("Add \(item.title) to Home") : L("Add \(item.title) to \(store.name(of: board))")
    }

    /// "1 on Home", "2 in this Space".
    private var copiesLabel: String {
        board == .home ? L("\(copies) on Home") : L("\(copies) in this Space")
    }

    /// The widget in the board's own card, at the board's width for its
    /// size and cut where the board cuts it.
    private func preview(run: WorkflowRun?, source: HomeAddWidgetModel.PreviewSource) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(spacing: theme.space.s8) {
                if let icon = widget?.icon, WidgetCatalog.icons.contains(icon) {
                    Image(systemName: icon)
                        .glyphSize(.label, weight: .medium)
                        .foregroundStyle(theme.text.secondary)
                }
                Text(verbatim: widget == nil ? workflow.name : item.title)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                Spacer(minLength: theme.space.s0)
            }
            content(run: run, source: source)
        }
        .environment(\.widgetSize, item.size)
        .padding(theme.space.s16)
        .frame(width: previewWidth, alignment: .topLeading)
        .settingsChrome(.card)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func content(run: WorkflowRun?, source: HomeAddWidgetModel.PreviewSource) -> some View {
        switch source {
        case .latestRun, .sample, .noResultNeeded:
            if let widget {
                WidgetCappedContent(size: item.size, onOpenResult: {}) {
                    WidgetRenderer(
                        context: WidgetContext(
                            widget: widget, perform: { _ in }, locateFile: { _ in nil },
                            inputSchema: workflow.definition.inputSchema, isPreview: true),
                        resolver: WidgetResolver(output: run?.output ?? widget.sample, runs: [], now: now))
                }
            } else if let run {
                WidgetDefaultCard(
                    shape: WidgetDefaultShape.make(run.output, schema: workflow.definition.outputSchema), size: .half,
                    onOpenResult: {})
            }
        case .none:
            Text(verbatim: L("Run it once to fill this in."))
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
        }
    }
}
