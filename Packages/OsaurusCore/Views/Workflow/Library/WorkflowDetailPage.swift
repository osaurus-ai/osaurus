//
//  WorkflowDetailPage.swift
//  osaurus
//
//  Workflows → one workflow, ordered by why people open it. The header
//  names it with the one thing to do (Run Now, Stop while it runs, Set Up…
//  while setup blocks it) and one line of where it stands. Under it, at
//  most one status block: a run going now, else what needs attention, an
//  update, or a name to pick. That shows on every tab. Then three tabs:
//  Run (what to run it with and what the last run made, beside its recent
//  runs and how it's set up at a glance), Settings (every group open, at
//  full width), and How It Works (its steps, numbered, beside the full
//  view and where its data goes). Everything else (Edit, Pin, Share,
//  Rename, Uninstall) is in the header's ⋯ menu.
//
//  The page body never watches the run store: what it shows of runs going
//  now comes from `WorkflowLiveRuns`, and the slow facts (setup, where it
//  runs, recorded runs) from `WorkflowDetailModel`.
//

import AppKit
import SwiftUI

struct WorkflowDetailPage<Actions: View>: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var store = InstalledWorkflowStore.shared
    @ObservedObject private var registryRecords = WorkflowRegistryRecordStore.shared
    @ObservedObject private var collections = WorkflowCollectionStore.shared
    @ObservedObject private var templates = TemplateStore.shared
    @ObservedObject private var highlight = SettingsHighlightCoordinator.shared
    @StateObject private var model: WorkflowDetailModel
    /// Whether it needs attention, and its automations' refused fires.
    @ObservedObject private var overview: WorkflowsOverviewModel

    let windowState: ChatWindowState
    let workflowID: UUID
    let onSetUp: (InstalledWorkflow) -> Void
    let onRun: (InstalledWorkflow) -> Void
    let onOpenRun: (UUID) -> Void
    /// Share: the chooser before publishing, the dashboard after.
    let onShare: (InstalledWorkflow) -> Void
    /// Every run of it (Activity, filtered to this workflow).
    let onSeeAllRuns: (InstalledWorkflow) -> Void
    /// What the page was opened to do (the automate popover, Home), once.
    var takeIntent: () -> WorkflowAutomationIntent? = { nil }
    /// A run started from Run With.
    var onStarted: (UUID) -> Void = { _ in }
    /// Files it in a collection; nil for No Collection.
    var onMove: (UUID?) -> Void = { _ in }
    var onUpdate: (InstalledWorkflow) -> Void = { _ in }
    /// What ⋯ does (save as a file, publish, version history, uninstall),
    /// for the tabs that offer the same.
    let menuActions: (InstalledWorkflow) -> WorkflowMenuActions
    let actionMenu: (InstalledWorkflow) -> Actions

    @State private var tagText = ""
    @State private var editingTags = false
    @State private var pageWidth: CGFloat = 0
    @State private var tab: PageTab = .run
    @State private var runForm: WorkflowRunForm?
    @State private var runFormWorkflowID: UUID?
    /// Bumped when Run found a field to fix: Run With scrolls into view.
    @State private var runWithProblem = 0
    /// What the page was opened to do, held until Who and What Can Start It
    /// opens.
    @State private var pendingIntent: WorkflowAutomationIntent?
    @State private var resultHeight: CGFloat = 0

    /// The tabs hold the workflow itself, each answering one question:
    /// use it now, when it runs without you, what it does and needs, and
    /// which version this is and who else has it. Where it sits in your
    /// library (collection, tags, pin) is in the header and ⋯.
    enum PageTab: String, CaseIterable, AnimatedTabItem {
        case run, automations, steps, versions

        var title: String {
            switch self {
            case .run: return L("Run")
            case .automations: return L("Automations")
            case .steps: return L("Steps")
            case .versions: return L("Versions")
            }
        }

        /// The tab a settings-search result lands on; nil for the header.
        static func landing(_ anchor: String) -> PageTab? {
            switch anchor {
            case "workflows.runWith", "workflows.latestResult", "workflows.recentRuns", "workflows.sharing",
                "workflows.startingDefaults":
                return .run
            case "workflows.pageAutomations", "workflows.orchestratorVisible", "workflows.teammatesCanRun",
                "workflows.agentsCanRun", "workflows.selfHeal":
                return .automations
            case let anchor where anchor.hasPrefix("workflows.automate"): return .automations
            case "workflows.whatItDoes", "workflows.savedAnswers", "workflows.storedData", "workflows.stepModel":
                return .steps
            case "workflows.pageVersions": return .versions
            default: return nil
            }
        }
    }

    init(
        windowState: ChatWindowState,
        workflowID: UUID,
        onSetUp: @escaping (InstalledWorkflow) -> Void,
        onRun: @escaping (InstalledWorkflow) -> Void,
        onOpenRun: @escaping (UUID) -> Void,
        onShare: @escaping (InstalledWorkflow) -> Void,
        onSeeAllRuns: @escaping (InstalledWorkflow) -> Void,
        takeIntent: @escaping () -> WorkflowAutomationIntent? = { nil },
        onStarted: @escaping (UUID) -> Void = { _ in },
        onMove: @escaping (UUID?) -> Void = { _ in },
        onUpdate: @escaping (InstalledWorkflow) -> Void = { _ in },
        menuActions: @escaping (InstalledWorkflow) -> WorkflowMenuActions = { _ in WorkflowMenuActions() },
        actionMenu: @escaping (InstalledWorkflow) -> Actions
    ) {
        self.menuActions = menuActions
        self.windowState = windowState
        self.workflowID = workflowID
        self.onSetUp = onSetUp
        self.onRun = onRun
        self.onOpenRun = onOpenRun
        self.onShare = onShare
        self.onSeeAllRuns = onSeeAllRuns
        self.takeIntent = takeIntent
        self.onStarted = onStarted
        self.onMove = onMove
        self.onUpdate = onUpdate
        self.actionMenu = actionMenu
        _model = StateObject(wrappedValue: WorkflowDetailModel(workflowID: workflowID))
        overview = windowState.workflowsOverview
    }

    /// Room for a section title beside its link (Recent Runs, All in Activity).
    private static var sideColumnWidth: CGFloat { 320 }
    private static var resultPreviewHeight: CGFloat { 320 }
    /// From this many fields, Run Now shows under the form too.
    private static var longFormFields: Int { 5 }

    private var contentWidth: CGFloat { pageWidth - 2 * MainPageLayout.horizontalInset(theme) }

    /// Room for the reading column and the side column beside it.
    private var isWide: Bool {
        contentWidth >= HomeLayout.leftLaneMinimumWidth + Self.sideColumnWidth + theme.space.s32
    }
    var body: some View {
        VStack(spacing: theme.space.s0) {
            if let workflow = store.workflow(id: workflowID) {
                let needsSetup = model.report?.hasBlockers ?? workflow.needsSetup
                let attention = overview.attention([workflow]).first
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: theme.space.s24) {
                            header(workflow, needsSetup: needsSetup, needsAttention: attention != nil)
                            statusBlock(workflow, attention: attention)
                            tabBar(workflow, needsSetup: needsSetup)
                            Group {
                                switch tab {
                                case .run: runTab(workflow, needsSetup: needsSetup)
                                case .automations: automationsTab(workflow, needsSetup: needsSetup)
                                case .steps: stepsTab(workflow)
                                case .versions: versionsTab(workflow)
                                }
                            }
                            .id(tab)
                            .transition(.opacity)
                        }
                        .mainPageColumn(theme)
                    }
                    .mainPageScroll()
                    .onGeometryChange(for: CGFloat.self, of: \.size.width) { pageWidth = $0 }
                    .onAppear {
                        prepareRunForm(workflow)
                        takePendingIntent()
                        land(highlight.pending, proxy: proxy)
                    }
                    .onChange(of: highlight.pending) { _, id in land(id, proxy: proxy) }
                    .onChange(of: highlight.held, initial: true) { _, id in
                        if let landing = id.flatMap(PageTab.landing) { tab = landing }
                    }
                    .onChange(of: runWithProblem) { _, _ in
                        tab = .run
                        withAnimation(theme.motion.standard) { proxy.scrollTo(Self.runWithID, anchor: .center) }
                    }                    .onReceive(NotificationCenter.default.publisher(for: .workflowAutomationIntent)) { note in
                        guard note.object as? UUID == workflowID else { return }
                        takePendingIntent()
                    }
                }
                .environment(\.settingsLandingPending, highlight.pending)
                .environment(\.lessonHeldAnchor, highlight.held)
            } else {
                Spacer()
                SettingsEmptyState(
                    inline: "trash", title: "This workflow was uninstalled.",
                    hint: "Its template is still under New Workflow, ready to add again.")
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
    }

    private static var runWithID: String { "workflows.runWith" }
    /// A search landed on a control of this page: show the tab that holds
    /// it, then scroll to it once the tab has had a moment to draw.
    private func land(_ id: String?, proxy: ScrollViewProxy) {
        guard let id, id.hasPrefix("workflows.") else { return }
        if let landing = PageTab.landing(id) { tab = landing }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            withAnimation(theme.motion.standard) { proxy.scrollTo(id, anchor: .center) }
        }
    }

    /// The automate popover or Home sent the person here to add or change
    /// an automation: Automations shows Who and What Can Start It, which
    /// acts on it.
    private func takePendingIntent() {
        if pendingIntent == nil { pendingIntent = takeIntent() }
        if pendingIntent != nil { tab = .automations }
    }

    // MARK: - Tabs

    /// Automations counts its automations and Steps its steps. A pill
    /// says why a tab needs you: its automations can't start it until
    /// setup is done, this Mac is missing something, a new version is out,
    /// or a store review asks for a change.
    private func tabBar(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let automations = EventManager.shared.events(forWorkflowID: workflow.id)
        var counts: [PageTab: Int] = [.steps: WorkflowSummary.steps(workflow.definition).count]
        if !automations.isEmpty { counts[.automations] = automations.count }
        let review = registryRecords.record(for: workflow.templateID).map { ($0, PublishReviewState(record: $0)) }
        let reviewWantsChange = review.map { $0.0.isLive && $0.1.chipText != nil } ?? false
        return AnimatedTabSelector(
            selection: $tab,
            counts: counts,
            flags: Self.tabFlags(
                blockedAutomations: needsSetup && !automations.isEmpty,
                missingSomething: beforeItRunsHasProblem(workflow, needsSetup: needsSetup),
                hasUpdate: store.availableUpdate(for: workflow) != nil,
                reviewWantsChange: reviewWantsChange)
        )
    }

    static func tabFlags(
        blockedAutomations: Bool, missingSomething: Bool, hasUpdate: Bool, reviewWantsChange: Bool
    ) -> [PageTab: String] {
        var flags: [PageTab: String] = [:]
        if blockedAutomations { flags[.automations] = L("Needs Setup") }
        if missingSomething { flags[.steps] = L("Needs Setup") }
        if reviewWantsChange {
            flags[.versions] = L("Changes Requested")
        } else if hasUpdate {
            flags[.versions] = L("Update")
        }
        return flags
    }

    // MARK: - Header

    /// Face, name, one-line summary, and the one thing to do. Everything
    /// else is in ⋯. Under it, one line of where it stands.
    private func header(_ workflow: InstalledWorkflow, needsSetup: Bool, needsAttention: Bool) -> some View {
        WorkflowPageHeader(title: workflow.name, subtitle: workflow.summary, face: workflow.face) {
            EmptyView()
        } actions: {
            pauseSwitch(workflow)
            WorkflowDetailRunButton(
                workflow: workflow, needsSetup: needsSetup, onRun: { run(workflow) }, onSetUp: { onSetUp(workflow) })
            HStack(spacing: theme.space.s0) {
                actionMenu(workflow)
                    .settingsLandingAnchor("workflows.edit")
            }
            .settingsLandingAnchor("workflows.rename")
        } status: {
            FlowLayout(spacing: theme.space.s12) {
                WorkflowDetailStatusLine(
                    workflow: workflow, needsSetup: needsSetup, needsAttention: needsAttention,
                    lastRun: model.recordedRuns.first)
                metaText(store.origin(of: workflow).label)
                libraryChips(workflow)
                if let published = registryRecords.record(for: workflow.templateID) {
                    publishedChip(published, workflow: workflow)
                }
            }
        }
    }

    /// On, or paused: nothing starts it on its own while it is off.
    private func pauseSwitch(_ workflow: InstalledWorkflow) -> some View {
        HStack(spacing: theme.space.s6) {
            Text(workflow.isPaused ? "Paused" : "On", bundle: .module)
                .font(SettingsFont.compactLabel)
                .foregroundStyle(workflow.isPaused ? theme.statusInk(.warning) : theme.text.secondary)
            Toggle(
                "",
                isOn: Binding(get: { !workflow.isPaused }, set: { on in WorkflowPause.set(!on, workflow) })
            )
            .settingsSwitch()
            .labelsHidden()
        }
        .fixedSize()
        .help(
            workflow.isPaused
                ? L("Paused: nothing starts it on its own. Turn it on to let its automations and agents start it again.")
                : L("Turn it off to pause it: its automations, agents and Osaurus can't start it until you turn it back on. Run Now still works."))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("On", bundle: .module))
        .accessibilityValue(Text(workflow.isPaused ? "Paused" : "On", bundle: .module))
        .settingsLandingAnchor("workflows.pause")
    }

    /// Where it sits in your library: its collection (click to move it)
    /// and its tags (click to edit them).
    private func libraryChips(_ workflow: InstalledWorkflow) -> some View {
        let current = workflow.collectionID.flatMap { collections.collection(id: $0) }
        return HStack(spacing: theme.space.s6) {
            AssignedActionMenu(accessibilityLabel: L("Move to a collection")) {
                ForEach(collections.collections) { collection in
                    Button { onMove(collection.id) } label: {
                        Label(collection.name, systemImage: current?.id == collection.id ? "checkmark" : collection.face.glyph)
                    }
                }
                if !collections.collections.isEmpty { Divider() }
                Button { onMove(nil) } label: {
                    Label(L("No Collection"), systemImage: current == nil ? "checkmark" : "tray")
                }
            } label: {
                libraryChip(current?.name ?? L("No Collection"), icon: current?.face.glyph ?? "tray")
            }
            .buttonStyle(.plain)
            .fixedSize()
            .pointingHandCursor()
            .help(L("Move it to another collection"))
            .accessibilityLabel(Text("Collection", bundle: .module))
            Button {
                tagText = workflow.tags.joined(separator: ", ")
                editingTags = true
            } label: {
                HStack(spacing: theme.space.s6) {
                    ForEach(workflow.tags, id: \.self) { tag in libraryChip("#\(tag)") }
                    libraryChip(workflow.tags.isEmpty ? L("Add Tags") : nil, icon: workflow.tags.isEmpty ? "tag" : "pencil")
                }
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help(workflow.tags.isEmpty ? L("Add tags to find it in the sidebar's search") : L("Edit its tags"))
            .popover(isPresented: $editingTags, arrowEdge: .bottom) { tagEditor(workflow) }
        }
        .settingsLandingAnchor("workflows.tags")
    }

    private func libraryChip(_ text: String?, icon: String? = nil) -> some View {
        HStack(spacing: theme.space.s4) {
            if let icon {
                Image(systemName: icon)
                    .glyphSize(.tiny, weight: .semibold)
                    .accessibilityHidden(true)
            }
            if let text {
                Text(verbatim: text)
                    .font(SettingsFont.rowDescription)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(theme.text.secondary)
        .padding(.horizontal, theme.space.s6)
        .frame(minHeight: theme.space.s20)
        .settingsChrome(.inset, radius: theme.radius.small)
        .contentShape(Rectangle())
    }

    /// The person's labels for finding the workflow in the sidebar, as one
    /// comma-separated line; saved on Return or Save.
    private func tagEditor(_ workflow: InstalledWorkflow) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text("Tags", bundle: .module)
                .font(SettingsFont.compactLabel)
                .foregroundStyle(theme.text.primary)
            SettingsTextField(placeholder: L("finance, weekly, reports"), text: $tagText, autofocus: true)
                .onSubmit { commitTags(workflow) }
            note(L("Separate tags with commas, up to \(InstalledWorkflow.maximumTags). They stay on this Mac."))
            HStack(spacing: theme.space.s8) {
                Spacer()
                SettingsButton(.secondary, "Cancel", size: .compact) { editingTags = false }
                SettingsButton(.primary, "Save", size: .compact) { commitTags(workflow) }
            }
        }
        .padding(theme.space.s16)
        .frame(minWidth: 300)
    }

    private func metaText(_ text: String, icon: String? = nil) -> some View {
        HStack(spacing: theme.space.s4) {
            if let icon {
                Image(systemName: icon)
                    .glyphSize(.tiny, weight: .semibold)
                    .accessibilityHidden(true)
            }
            Text(verbatim: text)
                .font(SettingsFont.rowDescription)
        }
        .foregroundStyle(theme.text.tertiary)
        .frame(minHeight: theme.space.s16)
    }

    /// Only once it is published: who can see it, and whether the store's
    /// review wants something. Click to manage.
    @ViewBuilder
    private func publishedChip(_ published: WorkflowRegistryRecord, workflow: InstalledWorkflow) -> some View {
        let review = PublishReviewState(record: published)
        Button {
            onShare(workflow)
        } label: {
            StatusChip(
                WorkflowShareCopy.status(published, includesReview: false), tone: .neutral,
                icon: published.isLive ? published.visibility.symbol : "eye.slash")
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .help(
            !published.isLive
                ? L("Taken down. Click to publish again.")
                : review.chipText != nil ? L("\(review.detail()) Click to manage.") : L("Published. Click to manage."))
        if published.isLive, review.chipText != nil || review.unseen {
            Button {
                onShare(workflow)
            } label: {
                PublishReviewChip(record: published)
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
        }
    }

    // MARK: - Status

    /// At most one: a run going now, what needs attention, or a name to
    /// pick. A new version shows on Versions.
    private func statusBlock(_ workflow: InstalledWorkflow, attention: WorkflowAttention?) -> some View {
        WorkflowDetailStatusBlock(workflow: workflow, onOpenRun: onOpenRun) {
            if let attention {
                WorkflowAttentionCard(
                    item: attention, actions: WorkflowAttentionActions(windowState: windowState, onSetUp: onSetUp))
            } else {
                nameNotice(workflow)
            }
        }
    }

    // MARK: - Name

    /// The pinned version carries another name than the one agents call.
    /// Updating never renames a workflow on its own; this is where the
    /// person picks one.
    @ViewBuilder
    private func nameNotice(_ workflow: InstalledWorkflow) -> some View {
        if let pinned = workflow.nameMismatch {
            SettingsCallout(
                icon: "character.cursor.ibeam",
                title: L("Version \(workflow.templateVersion) is named “\(pinned)”"),
                message: L("Agents still call this workflow “\(workflow.name)”. Use the new name, or keep this one."),
                tone: .info
            ) {
                SettingsButton(.primary, L("Use “\(pinned)”"), verbatim: true) {
                    do {
                        let renamed = try store.rename(id: workflow.id, to: pinned)
                        _ = ToastManager.shared.success(L("Renamed to \(renamed.name)"))
                    } catch {
                        _ = ToastManager.shared.error(L("Rename"), message: WorkflowErrorText.text(error))
                    }
                }
                SettingsButton(.secondary, L("Keep “\(workflow.name)”"), verbatim: true) {
                    WorkflowErrorText.saving(L("Couldn’t keep the name")) { try store.keepName(id: workflow.id) }
                }
            }
        }
    }

    // MARK: - Run Tab

    /// Its form and what the last run made, beside its recent runs and how
    /// it is set up. With no form and no result yet, the runs take the
    /// reading column. Narrow, everything stacks in that order.
    @ViewBuilder
    private func runTab(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let hasForm = !needsSetup && runFormWorkflowID == workflow.id && runForm?.fields.isEmpty == false
        let hasResult = !workflow.definition.widgets.isEmpty || Self.latestResultRun(model.recordedRuns) != nil
        let runsLead = !hasForm && !hasResult
        if isWide {
            HStack(alignment: .top, spacing: theme.space.s32) {
                VStack(alignment: .leading, spacing: theme.space.s32) {
                    runWith(workflow, needsSetup: needsSetup)
                    latestResult(workflow)
                    if runsLead { recentRuns(workflow, needsSetup: needsSetup) }
                }
                .pageColumn()
                VStack(alignment: .leading, spacing: theme.space.s32) {
                    if !runsLead { recentRuns(workflow, needsSetup: needsSetup) }
                    atAGlance(workflow, needsSetup: needsSetup)
                    sharing(workflow)
                }
                .pageColumn(width: Self.sideColumnWidth)
            }
        } else {
            VStack(alignment: .leading, spacing: theme.space.s32) {
                runWith(workflow, needsSetup: needsSetup)
                latestResult(workflow)
                recentRuns(workflow, needsSetup: needsSetup)
                atAGlance(workflow, needsSetup: needsSetup)
                sharing(workflow)
            }
        }
    }

    /// How it is set up, a line each; a line opens the tab that changes it.
    private func atAGlance(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let automations = EventManager.shared.events(forWorkflowID: workflow.id)
        let before = beforeSummary(workflow)
        let version = versionSummary(workflow)
        let show = { (tab: PageTab) in withAnimation(theme.motion.quick) { self.tab = tab } }
        return SettingsSection(title: "At a Glance", layout: .plain) {
            VStack(spacing: theme.space.s0) {
                WorkflowGlanceRow(
                    title: L("Who and What Can Start It"),
                    value: WorkflowAutomationsSection.startSummary(workflow, automations: automations),
                    isProblem: needsSetup && !automations.isEmpty
                ) { show(.automations) }
                if !before.text.isEmpty {
                    ThemeHairlineDivider(color: theme.border.subtle)
                    WorkflowGlanceRow(title: L("Before It Runs"), value: before.text, isProblem: before.isProblem) {
                        show(.steps)
                    }
                }
                ThemeHairlineDivider(color: theme.border.subtle)
                WorkflowGlanceRow(title: L("Version"), value: version.text, isProblem: version.isProblem) {
                    show(.versions)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous))
            .settingsChrome(.card)
        }
    }

    /// Whether it is shared and how, with the tools for it: Save as File…
    /// and Publish… until it is published, then Manage… and Copy Link.
    private func sharing(_ workflow: InstalledWorkflow) -> some View {
        let actions = menuActions(workflow)
        let published = registryRecords.record(for: workflow.templateID)
        let review = published.map(PublishReviewState.init(record:))
        let isMine = store.origin(of: workflow) == .mine
        let status: (icon: String, text: String, note: String) =
            if let published {
                (
                    WorkflowShareCopy.statusIcon(published), WorkflowShareCopy.status(published),
                    published.isLive && review?.chipText != nil
                        ? review?.detail() ?? "" : L("People install their own copy. Your data stays here.")
                )
            } else if isMine {
                ("lock", L("Only on this Mac"), L("You share the recipe, never your data."))
            } else {
                ("lock", L("Not shared"), L("Save a copy as a file to pass it on. Only its author can publish it."))
            }
        return settingsCard("Sharing") {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                HStack(spacing: theme.space.s8) {
                    Image(systemName: status.icon)
                        .glyphSize(.footnote, weight: .semibold)
                        .foregroundStyle(review?.chipText != nil ? theme.statusInk(.warning) : theme.text.secondary)
                        .accessibilityHidden(true)
                    Text(verbatim: status.text)
                        .font(SettingsFont.compactLabel)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                note(status.note)
                FlowLayout(spacing: theme.space.s8) {
                    if let published {
                        SettingsButton(.secondary, "Manage…", size: .compact) { actions.manage() }
                        if published.isLive {
                            SettingsButton(.secondary, "Copy Link", size: .compact) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(published.url.absoluteString, forType: .string)
                                _ = ToastManager.shared.success(L("Link copied"))
                            }
                        }
                    } else {
                        SettingsButton(.secondary, "Save as File…", size: .compact) { actions.saveAsFile() }
                        if isMine { SettingsButton(.secondary, "Publish…", size: .compact) { actions.publish() } }
                    }
                }
            }
        }
        .settingsLandingAnchor("workflows.sharing")
    }

    private func beforeItRunsHasProblem(_ workflow: InstalledWorkflow, needsSetup: Bool) -> Bool {
        needsSetup || beforeSummary(workflow).isProblem
    }

    // MARK: - Run With

    /// Its form, when it takes anything; the header's Run Now starts it
    /// with what is filled in here. A long form repeats Run Now under its
    /// last field, so it is where the filling in ends.
    @ViewBuilder
    private func runWith(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        if !needsSetup, let runForm, runFormWorkflowID == workflow.id, !runForm.fields.isEmpty {
            SettingsSection(title: "Run With", layout: .plain) {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    WorkflowRunFormCard(
                        workflow: workflow, windowAgent: windowState.agentId, form: runForm, chrome: .sheet,
                        foldsOptional: true, onStarted: onStarted, onSetUp: onSetUp
                    )
                    if runForm.fields.count >= Self.longFormFields {
                        ThemeHairlineDivider(color: theme.border.subtle)
                        HStack {
                            Spacer()
                            SettingsButton(.primary, "Run Now", icon: "play.fill") { run(workflow) }
                                .help(Text(verbatim: AppShortcut.runWorkflow.help(L("Run Now"))))
                        }
                    }
                }
                .padding(theme.space.s16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsChrome(.card)
            }
            .id(Self.runWithID)
            .settingsLandingAnchor(Self.runWithID)
        }
    }

    private func prepareRunForm(_ workflow: InstalledWorkflow) {
        guard runForm == nil || runFormWorkflowID != workflow.id else { return }
        runForm = WorkflowRunForm(workflow: workflow)
        runFormWorkflowID = workflow.id
    }

    /// Run Now: with Run With's answers when it has a form, else as Play.
    private func run(_ workflow: InstalledWorkflow) {
        guard let runForm, runFormWorkflowID == workflow.id, !runForm.fields.isEmpty else {
            onRun(workflow)
            return
        }
        WorkflowAccessPrompt.runWhenReady(workflow) { [windowState, onStarted] in
            if let runID = runForm.start(workflow, windowAgent: windowState.agentId) {
                onStarted(runID)
            } else {
                runWithProblem += 1
            }
        }
    }

    // MARK: - Latest Result

    /// What the last run that worked made: its widgets as Home draws them,
    /// else its result, cut to a preview that Open shows whole.
    @ViewBuilder
    private func latestResult(_ workflow: InstalledWorkflow) -> some View {
        let widgets = workflow.definition.widgets
        if !widgets.isEmpty {
            SettingsSection(title: "Latest Result", layout: .plain) {
                ForEach(widgets, id: \.id) { widget in
                    WidgetFrame(
                        workflow: workflow,
                        entry: HomeBoardEntry(workflowID: workflow.id, widgetID: widget.id, size: widget.size),
                        windowState: windowState, linksToWorkflow: false
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            .task(id: workflow.id) { HomeWidgetModel.shared.track([workflow.id]) }
        } else if let run = Self.latestResultRun(model.recordedRuns) {
            let isNew = run.id == windowState.workflowsSpotlightRunID
            let lastFailed = model.recordedRuns.first.map { $0.id != run.id && $0.status != .completed } ?? false
            SettingsSection(
                title: isNew ? "New Result" : "Latest Result", caption: Self.resultCaption(run), layout: .plain
            ) {
                resultActions(run, workflow: workflow)
            } content: {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    if lastFailed {
                        note(L("The last run didn’t finish, so this is the one before it."))
                    }
                    resultPreview(run, workflow: workflow)
                        .padding(theme.space.s16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .settingsChrome(.card)
                        .overlay {
                            if isNew {
                                RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                                    .strokeBorder(theme.statusInk(.success), lineWidth: theme.stroke.default)
                            }
                        }
                }
            }
            .settingsLandingAnchor("workflows.latestResult")
        }
    }

    /// The newest settled run that worked and left something to show.
    static func latestResultRun(_ recorded: [WorkflowRun]) -> WorkflowRun? {
        recorded.first { run in
            run.status == .completed
                && (run.output.map(WorkflowRunPage.hasResult) == true || !run.artifacts.isEmpty)
        }
    }

    /// "Today, 8:01 AM · took 1 min".
    static func resultCaption(_ run: WorkflowRun) -> String {
        let when = WorkflowRunWords.when(run.startedAt)
        guard let finished = run.finishedAt else { return when }
        return "\(when) · \(WorkflowRunWords.took(finished.timeIntervalSince(run.startedAt)))"
    }

    private func resultPreview(_ run: WorkflowRun, workflow: InstalledWorkflow) -> some View {
        Group {
            if let output = run.output, WorkflowRunPage.hasResult(output) {
                WorkflowResultCard(
                    output: output, schema: workflow.definition.outputSchema, showsTitle: false, files: run.artifacts)
            } else {
                WorkflowRunFiles(files: run.artifacts)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { resultHeight = $0 }
        .frame(maxHeight: Self.resultPreviewHeight, alignment: .top)
        .clipped()
        .mask {
            if resultHeight > Self.resultPreviewHeight {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
                    startPoint: .top, endPoint: .bottom)
            } else {
                Rectangle()
            }
        }
    }

    private func resultActions(_ run: WorkflowRun, workflow: InstalledWorkflow) -> some View {
        let files = run.artifacts.filter { $0.problem == nil && !$0.path.isEmpty }
        return HStack(spacing: theme.space.s4) {
            SettingsButton(.secondary, "Open", size: .extraSmall, help: "The whole result, with its inputs and steps") {
                onOpenRun(run.id)
            }
            SettingsActionMenu(accessibilityLabel: L("Result actions")) {
                if let output = run.output, WorkflowRunPage.hasResult(output) {
                    Button {
                        let text = WorkflowResultCard.plainText(output, schema: workflow.definition.outputSchema)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: {
                        Label(L("Copy"), systemImage: "doc.on.doc")
                    }
                }
                if !files.isEmpty {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting(files.map { URL(fileURLWithPath: $0.path) })
                    } label: {
                        Label(L("Show in Finder"), systemImage: "folder")
                    }
                }
                Button { onOpenRun(run.id) } label: {
                    Label(L("Open the Run"), systemImage: "arrow.up.right.square")
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(SettingsIconButtonStyle(size: .small, role: .tertiary))
            .fixedSize()
            .help(L("Result actions"))
        }
    }

    // MARK: - Recent Runs

    private func recentRuns(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        WorkflowRecentRuns(
            workflow: workflow, recorded: model.recordedRuns, refused: overview.refusedFires(ofWorkflow: workflow.id),
            needsSetup: needsSetup, onRun: { run(workflow) },
            onOpenRun: onOpenRun,
            onOpenRefused: { windowState.showWorkflowsActivity(.init(focusItemID: WorkflowActivityItem.id(refused: $0))) },
            onSeeAll: { onSeeAllRuns(workflow) })
    }

    // MARK: - Steps Tab

    /// Its steps, numbered as Flow View numbers them, beside the full view,
    /// what it needs on this Mac, and where its data goes. Narrow, those
    /// follow the steps.
    @ViewBuilder
    private func stepsTab(_ workflow: InstalledWorkflow) -> some View {
        if isWide {
            HStack(alignment: .top, spacing: theme.space.s32) {
                howItWorks(workflow)
                    .pageColumn()
                stepsRail(workflow)
                    .pageColumn(width: Self.sideColumnWidth)
            }
        } else {
            VStack(alignment: .leading, spacing: theme.space.s32) {
                howItWorks(workflow)
                stepsRail(workflow)
            }
        }
    }

    @ViewBuilder
    private func stepsRail(_ workflow: InstalledWorkflow) -> some View {
        let facts = dataFacts(workflow)
        let before = beforeSummary(workflow).text
        VStack(alignment: .leading, spacing: theme.space.s32) {
            settingsCard("Before It Runs", caption: before.isEmpty ? nil : before) {
                beforeItRuns(workflow)
            }
            if !workflow.definition.nodes.isEmpty {
                SettingsSection(title: "The Full View", layout: .plain) {
                    VStack(alignment: .leading, spacing: theme.space.s12) {
                        note(L("Every step on one canvas, with what each one passes on and how long it took last time."))
                        WorkflowFlowViewerButton(source: .workflow(workflow.id))
                    }
                    .padding(theme.space.s16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .settingsChrome(.card)
                }
            }
            if !facts.isEmpty {
                SettingsSection(title: "Where Your Data Goes", layout: .plain) {
                    VStack(alignment: .leading, spacing: theme.space.s10) {
                        ForEach(facts, id: \.text) { fact in
                            Label {
                                Text(verbatim: fact.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: fact.icon)
                                    .glyphSize(.footnote, weight: .medium)
                                    .foregroundStyle(theme.text.tertiary)
                            }
                            .font(SettingsFont.rowDescription)
                            .foregroundStyle(theme.text.secondary)
                        }
                    }
                    .padding(theme.space.s16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .settingsChrome(.card)
                }
            }
            if WorkflowStoredDataSection.shows(workflowID: workflow.id, definition: workflow.definition) {
                settingsCard("What It Remembers") {
                    WorkflowStoredDataSection(workflowID: workflow.id, definition: workflow.definition)
                }
            }
            settingsCard("Technical Details") { technicalDetails(workflow) }
        }
    }

    /// What it touches on this Mac, what it connects to, and where it runs.
    private func dataFacts(_ workflow: InstalledWorkflow) -> [(icon: String, text: String)] {
        let access = WorkflowAccessScope.derive(workflow.definition)
        let touchesFiles =
            !access.sources.isEmpty || access.asksToRead || access.asksToWrite || access.runsInSandbox
            || !access.hostReach.isEmpty
        let hosts = workflow.template.requirements.network
        return [
            touchesFiles ? (icon: "folder", text: access.architectSentence) : nil,
            hosts.isEmpty ? nil : (icon: "network", text: L("It connects to \(WorkflowSummary.list(hosts)).")),
            model.locality.map { (icon: $0.icon, text: $0.text + ".") },
        ].compactMap { $0 }
    }

    /// What starts it, each step numbered, what it gives back.
    private func howItWorks(_ workflow: InstalledWorkflow) -> some View {
        let definition = workflow.definition
        let inputs = WorkflowSummary.inputs(definition)
        let outputs = WorkflowSummary.outputs(definition)
        let steps = WorkflowSummary.steps(definition)
        let automations = EventManager.shared.events(forWorkflowID: workflow.id).sorted { $0.createdAt < $1.createdAt }
        let start =
            !inputs.isEmpty
            ? L("You give it \(Self.shortList(inputs))")
            : automations.first.map { AutomationSentence.short($0) } ?? L("You start it")
        let end = outputs.isEmpty ? L("Its result") : L("You get \(Self.shortList(outputs))")
        return SettingsSection(
            title: "How It Works", caption: WorkflowCardFacts.steps(definition), layout: .plain
        ) {
            Group {
                if steps.isEmpty {
                    note(L("No steps yet. Edit it to add some."))
                        .padding(theme.space.s16)
                } else {
                    WorkflowHowItWorksList(workflow: workflow, start: start, steps: steps, end: end)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
        }
        .settingsLandingAnchor("workflows.whatItDoes")
        .settingsLandingAnchor("workflows.savedAnswers")
    }

    /// "Name, Race, Class and 15 more" past four.
    private static func shortList(_ names: [String]) -> String {
        guard names.count > 4 else { return WorkflowSummary.list(names) }
        return WorkflowSummary.list(Array(names.prefix(3)) + [L("\(names.count - 3) more")])
    }

    // MARK: - Automations Tab

    /// What starts it, each as a named item (who may ask for it, and what
    /// starts it on its own), and what happens when a run fails. Beside
    /// them, its next runs and how its last automatic runs went.
    @ViewBuilder
    private func automationsTab(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let main = VStack(alignment: .leading, spacing: theme.space.s32) {
            whenItRunsCard(workflow, needsSetup: needsSetup)
            settingsCard("If It Fails") {
                ifItFails(workflow)
            }
        }
        Group {
            if isWide {
                HStack(alignment: .top, spacing: theme.space.s32) {
                    main.pageColumn()
                    automationsRail(workflow)
                        .pageColumn(width: Self.sideColumnWidth)
                }
            } else {
                VStack(alignment: .leading, spacing: theme.space.s32) {
                    main
                    automationsRail(workflow)
                }
            }
        }
        .settingsLandingAnchor("workflows.pageAutomations")
    }

    private func whenItRunsCard(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let automations = EventManager.shared.events(forWorkflowID: workflow.id)
        return settingsCard(
            "Who and What Can Start It",
            caption: needsSetup && !automations.isEmpty ? L("Waits until this Mac has what it needs") : nil
        ) {
            WorkflowAutomationsSection(
                workflow: workflow, needsSetup: needsSetup,
                takeIntent: {
                    defer { pendingIntent = nil }
                    return pendingIntent ?? takeIntent()
                },
                overview: overview, showsTitle: false)
        }
    }

    /// Its next three runs on a schedule, else how it runs today, and the
    /// last runs an automation started.
    @ViewBuilder
    private func automationsRail(_ workflow: InstalledWorkflow) -> some View {
        let automations = EventManager.shared.events(forWorkflowID: workflow.id)
        let upcoming = workflow.isPaused ? [] : Self.upcoming(automations)
        let automatic = model.recordedRuns.filter { $0.caller.eventID != nil }.prefix(3)
        VStack(alignment: .leading, spacing: theme.space.s32) {
            SettingsSection(title: "Coming Up", layout: .plain) {
                Group {
                    if upcoming.isEmpty {
                        let note = Self.quietNote(automations, isPaused: workflow.isPaused)
                        VStack(alignment: .leading, spacing: theme.space.s4) {
                            Text(verbatim: note.title)
                                .font(SettingsFont.compactLabel)
                                .foregroundStyle(theme.text.primary)
                            self.note(note.detail)
                        }
                        .padding(theme.space.s16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: theme.space.s0) {
                            ForEach(Array(upcoming.enumerated()), id: \.offset) { index, next in
                                if index > 0 { ThemeHairlineDivider(color: theme.border.subtle) }
                                HStack(spacing: theme.space.s10) {
                                    Image(systemName: "clock")
                                        .glyphSize(.footnote, weight: .medium)
                                        .foregroundStyle(theme.text.tertiary)
                                        .accessibilityHidden(true)
                                    Text(verbatim: WorkflowRunWords.when(next))
                                        .font(SettingsFont.rowDescription)
                                        .foregroundStyle(theme.text.primary)
                                    Spacer(minLength: theme.space.s8)
                                }
                                .padding(.horizontal, theme.space.s16)
                                .padding(.vertical, theme.space.s10)
                            }
                        }
                    }
                }
                .settingsChrome(.card)
            }
            if !automatic.isEmpty {
                SettingsSection(title: "Started on Its Own", layout: .plain) {
                    WorkflowRowList(items: Array(automatic)) { run in
                        let event = run.caller.eventID.flatMap { EventManager.shared.event(for: $0) }
                        WorkflowRunRow(
                            status: run.status, title: WorkflowRunWords.when(run.startedAt),
                            line: WorkflowRunWords.detail(run, event: event) { _ in nil },
                            lineIsProblem: run.status == .failed || run.status == .needsSetup
                        ) { onOpenRun(run.id) }
                    }
                }
            }
        }
    }

    /// What Coming Up says when no scheduled run is coming up.
    static func quietNote(_ automations: [OsaurusEvent], isPaused: Bool = false) -> (title: String, detail: String) {
        if isPaused {
            return (L("Paused"), L("Nothing starts it on its own until you turn it back on. Run Now still works."))
        }
        if automations.isEmpty {
            return (
                L("Nothing runs it on its own yet"),
                L("Add a time or an event under Who and What Can Start It and it runs on its own too. Every automation also shows in Settings → Automations.")
            )
        }
        if !automations.contains(where: \.isEnabled) {
            return (L("Its automations are off"), L("Turn one on under Who and What Can Start It and it runs on its own again."))
        }
        return (L("Starts when something happens"), L("Its automations wait for something to happen, not a set time."))
    }

    /// The next three times its turned-on schedules start it.
    static func upcoming(_ automations: [OsaurusEvent], now: Date = Date()) -> [Date] {
        var dates: [Date] = []
        for event in automations where event.isEnabled {
            guard let frequency = event.scheduleTiming?.frequency, var next = event.nextFireDate(asOf: now) else {
                continue
            }
            for _ in 0 ..< 3 {
                dates.append(next)
                guard let after = frequency.nextRunDate(after: next) else { break }
                next = after
            }
        }
        return Array(dates.sorted().prefix(3))
    }

    // MARK: - Versions Tab

    /// Which version this is (its notes, when it was saved, who made it),
    /// then who else has it: its store listing, the ways to share it, or
    /// where it came from. Earlier versions and what sharing sends sit
    /// beside them.
    @ViewBuilder
    private func versionsTab(_ workflow: InstalledWorkflow) -> some View {
        let main = VStack(alignment: .leading, spacing: theme.space.s32) {
            thisVersion(workflow)
            if let published = registryRecords.record(for: workflow.templateID) {
                storeListing(published, workflow: workflow)
            } else if store.origin(of: workflow) == .mine {
                shareIt(workflow)
            } else {
                cameFrom(workflow)
            }
        }
        let rail = VStack(alignment: .leading, spacing: theme.space.s32) {
            earlierVersions(workflow)
            settingsCard("What Gets Shared") { whatGetsShared(workflow) }
        }
        Group {
            if isWide {
                HStack(alignment: .top, spacing: theme.space.s32) {
                    main.pageColumn()
                    rail.pageColumn(width: Self.sideColumnWidth)
                }
            } else {
                VStack(alignment: .leading, spacing: theme.space.s32) {
                    main
                    rail
                }
            }
        }
        .settingsLandingAnchor("workflows.pageVersions")
    }

    /// The installed version: its number, when it was saved, who made it
    /// and its change notes; a newer one to update to; Share This Version…
    /// and Version History….
    private func thisVersion(_ workflow: InstalledWorkflow) -> some View {
        let template = workflow.template
        let notes = Self.noteLines(template.changelog)
        let update = store.availableUpdate(for: workflow)
        let origin = store.origin(of: workflow)
        let author = template.author?.name.flatMap { $0.isEmpty ? nil : $0 }
        let madeBy = author.map { L("Made by \($0)") } ?? (origin == .mine ? L("Made by you") : origin.label)
        return SettingsSection(
            title: "This Version",
            caption: L("Version \(template.version) · \(WorkflowRunWords.when(template.createdAt))"),
            layout: .plain
        ) {
            VStack(alignment: .leading, spacing: theme.space.s0) {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    label(madeBy)
                    if notes.isEmpty {
                        note(L("No notes for this version."))
                    } else {
                        ForEach(notes, id: \.self) { line in
                            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                                Circle()
                                    .fill(theme.text.tertiary)
                                    .frame(width: theme.space.s4, height: theme.space.s4)
                                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                                    .accessibilityHidden(true)
                                Text(verbatim: line)
                                    .font(SettingsFont.compactLabel)
                                    .foregroundStyle(theme.text.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                .padding(theme.space.s16)
                if let update {
                    ThemeHairlineDivider(color: theme.border.subtle)
                    HStack(spacing: theme.space.s12) {
                        VStack(alignment: .leading, spacing: theme.space.s2) {
                            Text(verbatim: L("Version \(update.version) is available"))
                                .font(SettingsFont.compactLabel)
                                .foregroundStyle(theme.text.primary)
                            note(Self.noteLines(update.changelog).first ?? L("Its author published a new version."))
                        }
                        Spacer(minLength: theme.space.s8)
                        SettingsButton(.primary, "Update…", size: .compact) { onUpdate(workflow) }
                    }
                    .padding(theme.space.s16)
                }
                ThemeHairlineDivider(color: theme.border.subtle)
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.secondary, "Share This Version…", size: .compact) { onShare(workflow) }
                    if templates.latest(id: workflow.templateID) != nil {
                        SettingsButton(.secondary, "Version History…", icon: "clock.arrow.circlepath", size: .compact) {
                            menuActions(workflow).versionHistory()
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, theme.space.s16)
                .padding(.vertical, theme.space.s12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
        }
    }

    /// A changelog as lines, without list markers.
    static func noteLines(_ changelog: String) -> [String] {
        changelog.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces).trimmingPrefix(while: { "-•*".contains($0) })
                .trimmingCharacters(in: .whitespaces)
        }
        .filter { !$0.isEmpty }
    }

    /// The three versions before this one, each with its first note.
    @ViewBuilder
    private func earlierVersions(_ workflow: InstalledWorkflow) -> some View {
        let earlier = Array(templates.versions(of: workflow.templateID).filter { $0.version < workflow.templateVersion }.prefix(3))
        let live = registryRecords.record(for: workflow.templateID).flatMap { $0.isLive ? $0.liveVersion ?? $0.version : nil }
        if !earlier.isEmpty {
            SettingsSection(title: "Earlier Versions", layout: .plain) {
                WorkflowTextLink(title: L("See All"), action: menuActions(workflow).versionHistory)
            } content: {
                VStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(Array(earlier.enumerated()), id: \.element.version) { index, version in
                        if index > 0 {
                            ThemeHairlineDivider(color: theme.border.subtle).padding(.horizontal, theme.space.s16)
                        }
                        VStack(alignment: .leading, spacing: theme.space.s2) {
                            HStack(spacing: theme.space.s8) {
                                Text(verbatim: L("Version \(version.version)"))
                                    .font(SettingsFont.compactLabel)
                                    .foregroundStyle(theme.text.primary)
                                Text(verbatim: WorkflowRunWords.when(version.createdAt))
                                    .font(SettingsFont.caption)
                                    .foregroundStyle(theme.text.tertiary)
                                if version.version == live { StatusChip(L("On the Store"), tone: .success) }
                            }
                            if let first = Self.noteLines(version.changelog).first {
                                note(first).lineLimit(1)
                            }
                        }
                        .padding(.horizontal, theme.space.s16)
                        .padding(.vertical, theme.space.s10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .settingsChrome(.card)
            }
        }
    }

    private func storeListing(_ published: WorkflowRegistryRecord, workflow: InstalledWorkflow) -> some View {
        let review = PublishReviewState(record: published)
        let actions = menuActions(workflow)
        let live = published.liveVersion ?? published.version
        let reviewWantsChange = published.isLive && review.chipText != nil
        return settingsCard(
            "On the Osaurus Store", caption: WorkflowShareCopy.status(published, includesReview: false)
        ) {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                if reviewWantsChange {
                    SettingsCallout(
                        icon: "exclamationmark.bubble", title: review.headline, message: review.detail(), tone: .warning
                    ) {
                        SettingsButton(.primary, "Manage…") { actions.manage() }
                    }
                }
                detailLine(L("Who can see it"), published.visibility.title)
                if let installs = published.installCount {
                    detailLine(L("Installs"), installs.formatted())
                }
                detailLine(L("Live version"), "\(live)")
                if published.isLive, workflow.templateVersion > live {
                    HStack(spacing: theme.space.s8) {
                        note(L("Version \(workflow.templateVersion) isn't on the Store yet."))
                        Spacer(minLength: theme.space.s8)
                        SettingsButton(.secondary, L("Publish Version \(workflow.templateVersion)…"), size: .compact, verbatim: true) {
                            actions.manage()
                        }
                    }
                }
                HStack(spacing: theme.space.s8) {
                    if !reviewWantsChange {
                        SettingsButton(.secondary, "Manage…", size: .compact) { actions.manage() }
                    }
                    if published.isLive {
                        SettingsButton(.secondary, "Copy Link", size: .compact) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(published.url.absoluteString, forType: .string)
                            _ = ToastManager.shared.success(L("Link copied"))
                        }
                        SettingsButton(.secondary, "Open Page", size: .compact) { NSWorkspace.shared.open(published.url) }
                    }
                    Spacer(minLength: theme.space.s8)
                    if published.isLive {
                        SettingsButton(.tertiary, "Take Down…", size: .compact) { actions.takeDown() }
                    }
                }
            }
        }
    }

    /// Someone else's: where it came from and its listing's author.
    private func cameFrom(_ workflow: InstalledWorkflow) -> some View {
        let origin = store.origin(of: workflow)
        return settingsCard(origin.label) {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                if let author = workflow.template.author?.name, !author.isEmpty {
                    detailLine(L("Made by"), author)
                }
                note(L("Share This Version… saves a copy as a file. Only its author can publish it."))
            }
        }
    }

    /// Never shared yet: Save as a File and Publish.
    private func shareIt(_ workflow: InstalledWorkflow) -> some View {
        let actions = menuActions(workflow)
        return settingsCard("Share It", caption: L("You share the recipe, never your data.")) {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                shareWay(
                    icon: "doc.badge.arrow.up", title: L("Save as a file"),
                    detail: L("A file anyone with Osaurus can import."), button: "Save as File…", action: actions.saveAsFile)
                ThemeHairlineDivider(color: theme.border.subtle)
                shareWay(
                    icon: "globe", title: L("Publish to store.osaurus.ai"),
                    detail: L("Public, unlisted, behind a password, or for a workspace."), button: "Publish…",
                    action: actions.publish)
            }
        }
    }

    private func shareWay(
        icon: String, title: String, detail: String, button: String, action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: theme.space.s12) {
            Image(systemName: icon)
                .glyphSize(.footnote, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .frame(width: theme.space.s24, height: theme.space.s24)
                .settingsChrome(.inset, radius: theme.radius.small)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: title)
                    .font(SettingsFont.compactLabel)
                    .foregroundStyle(theme.text.primary)
                note(detail)
            }
            Spacer(minLength: theme.space.s8)
            SettingsButton(.secondary, button, size: .compact, action: action)
        }
    }

    /// The share sheet's own lines, one list over the other.
    /// The share sheet's own lines, one list over the other.
    private func whatGetsShared(_ workflow: InstalledWorkflow) -> some View {
        let examples = registryRecords.record(for: workflow.templateID)?.exampleCount ?? 0
        let summary = WorkflowShareSummary.make(workflow.template, includesExampleRuns: examples > 0)
        return VStack(alignment: .leading, spacing: theme.space.s16) {
            sharedList(L("Shared"), summary.shared, icon: "checkmark", tint: theme.statusInk(.success))
            sharedList(L("Stays on your Mac"), summary.staysOnMac, icon: "lock", tint: theme.text.tertiary)
        }
    }

    private func sharedList(_ title: String, _ lines: [String], icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(verbatim: title)
                .font(SettingsFont.compactLabel)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
            ForEach(lines, id: \.self) { line in
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                    Image(systemName: icon)
                        .glyphSize(.caption, weight: .semibold)
                        .foregroundStyle(tint)
                        .accessibilityHidden(true)
                    Text(verbatim: line)
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func detailLine(_ title: String, _ value: String) -> some View {
        HStack(spacing: theme.space.s8) {
            label(title)
            Spacer(minLength: theme.space.s8)
            Text(verbatim: value)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.primary)
        }
    }

    /// "3", "3, version 4 is available", "4 · 3 is on the Store".
    private func versionSummary(_ workflow: InstalledWorkflow) -> (text: String, isProblem: Bool) {
        let version = workflow.templateVersion
        if let update = store.availableUpdate(for: workflow) {
            return (L("\(version), version \(update.version) is available"), true)
        }
        if let published = registryRecords.record(for: workflow.templateID) {
            let review = PublishReviewState(record: published)
            if published.isLive, let chip = review.chipText { return (L("\(version) · \(chip)"), true) }
            if published.isLive {
                return (L("\(version) · \(published.liveVersion ?? published.version) is on the Store"), false)
            }
        }
        return (store.origin(of: workflow) == .mine ? L("\(version) · only on this Mac") : "\(version)", false)
    }

    private func settingsCard<Content: View>(
        _ title: String, caption: String? = nil, @ViewBuilder content: () -> Content
    ) -> some View {
        SettingsSection(title: title, caption: caption, layout: .plain) {
            content()
                .padding(theme.space.s16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsChrome(.card)
        }
    }

    /// "Needs setup", "Ready on this Mac", "Needs nothing else".
    private func beforeSummary(_ workflow: InstalledWorkflow) -> (text: String, isProblem: Bool) {
        guard let report = model.report else { return ("", false) }
        if report.hasBlockers { return (L("Needs setup"), true) }
        if !SetupChecker.missingKeys(report).isEmpty { return (L("A shared key is missing"), true) }
        return usesNothing(workflow) ? (L("Needs nothing else"), false) : (L("Ready on this Mac"), false)
    }

    /// "Finance · Pinned · #daily".
    private func collectionSummary(_ workflow: InstalledWorkflow) -> String {
        let place = workflow.collectionID.flatMap { collections.collection(id: $0)?.name } ?? L("No collection")
        return ([place] + (workflow.isPinned ? [L("Pinned")] : []) + workflow.tags.map { "#\($0)" })
            .joined(separator: " · ")
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(SettingsFont.caption)
            .foregroundColor(theme.isDark ? theme.text.tertiary : theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func label(_ title: String) -> some View {
        Text(verbatim: title)
            .font(SettingsFont.smallLabel)
            .foregroundColor(theme.text.secondary)
    }

    // MARK: Before It Runs

    /// Whether this Mac has what it needs, then what it uses, with the one
    /// button that changes it.
    private func beforeItRuns(_ workflow: InstalledWorkflow) -> some View {
        // What its steps reach, including through the workflows they run.
        let reach = WorkflowRequirementsDeriver.reach(workflow.definition) { store.workflow(named: $0)?.definition }
        let reqs = reach.requirements
        let tools = workflow.definition.calledTools
        let usesNothing = usesNothing(workflow)
        let report = model.report
        let missingKeys = report.map(SetupChecker.missingKeys) ?? []
        return VStack(alignment: .leading, spacing: theme.space.s10) {
            HStack(spacing: theme.space.s8) {
                note(L("What it needs and uses on this Mac."))
                Spacer(minLength: theme.space.s8)
                if report?.hasBlockers == true || !usesNothing {
                    SettingsButton(
                        report?.hasBlockers == true ? .primary : .secondary,
                        report?.hasBlockers == true ? "Set Up…" : "Change…", size: .compact
                    ) { onSetUp(workflow) }
                }
            }
            if let report, report.hasBlockers {
                AgentSetupChecklistView(report: report)
            } else if report != nil, missingKeys.isEmpty {
                StepDoneBanner(text: L("Ready to run on this Mac."))
            }
            if !missingKeys.isEmpty {
                HStack(alignment: .top, spacing: theme.space.s8) {
                    note(L("No shared value for \(missingKeys.joined(separator: ", ")) yet. Add one in the Vault."))
                    Spacer(minLength: 0)
                    SettingsButton(.secondary, "Open Vault", icon: "key", size: .compact) {
                        WorkflowRunLauncher.openKeys()
                    }
                }
            }
            if usesNothing {
                if report == nil { note(L("It needs nothing else to run.")) }
            } else {
                VStack(spacing: theme.space.s0) {
                    ForEach(reqs.models) { slot in
                        requirementRow(
                            "cube",
                            modelLabel(slot, in: workflow, slotCount: reqs.models.count),
                            runsOn(slot, in: workflow)
                        )
                    }
                    ForEach(reqs.secrets) { secret in
                        let status = secretStatus(secret.key, in: workflow)
                        requirementRow("key", secret.label, status.text, isProblem: status.isProblem)
                    }
                    if !reqs.network.isEmpty {
                        requirementRow("network", L("Internet access"), reqs.network.joined(separator: ", "))
                    }
                    ForEach(reach.subworkflows) { child in
                        requirementRow(
                            "flowchart",
                            L("Runs \(child.name)"),
                            TemplateImportReviewView.summary(of: child),
                            isProblem: child.requirements == nil
                        )
                    }
                    ForEach(tools, id: \.name) { tool in
                        requirementRow(
                            "wrench.and.screwdriver",
                            tool.name,
                            WorkflowToolCatalog.status(of: tool.name)
                        )
                    }
                    ForEach(reqs.dependencies) { dependency in
                        let status = WorkflowSandboxEnvironment.shared.status(
                            of: dependency,
                            environmentID: workflow.templateID
                        )
                        requirementRow(
                            "shippingbox",
                            dependency.summary,
                            WorkflowDependenciesStep.label(status),
                            isProblem: status != .installed
                        )
                    }
                    if !reqs.dependencies.isEmpty {
                        note(L("Installed in this workflow's own sandbox."))
                    }
                    ForEach(reqs.folders) { folder in
                        let path = workflow.bindings.folders[folder.key]
                        requirementRow("folder", folder.label, path ?? L("Not chosen yet"), isProblem: path == nil)
                    }
                    ForEach(reqs.apps) { app in
                        let missing = report?.items.contains { $0.kind == .app && $0.value == app.bundleID } == true
                        requirementRow(
                            "macwindow", app.name, missing ? L("Not installed") : L("Installed"),
                            isProblem: missing && !app.optional)
                    }
                    ForEach(workflow.bindings.folderGrants, id: \.self) { path in
                        folderGrantRow(path, title: L("Always allowed to save")) {
                            store.removeFolderGrant(path, id: workflow.id)
                        }
                    }
                    ForEach(workflow.bindings.folderReadGrants, id: \.self) { path in
                        folderGrantRow(path, title: L("Always allowed to read")) {
                            store.removeFolderGrant(path, id: workflow.id)
                        }
                    }
                    ForEach(workflow.bindings.replaceGrants, id: \.self) { path in
                        folderGrantRow(path, title: L("Always allowed to replace files"), symbol: "arrow.triangle.2.circlepath") {
                            store.removeReplaceGrant(path, id: workflow.id)
                        }
                    }
                }
            }
        }
    }

    /// Nothing to set up and nothing it uses beyond its steps.
    private func usesNothing(_ workflow: InstalledWorkflow) -> Bool {
        let reach = WorkflowRequirementsDeriver.reach(workflow.definition) { store.workflow(named: $0)?.definition }
        let reqs = reach.requirements
        return reqs.models.isEmpty && reqs.secrets.isEmpty && reqs.network.isEmpty
            && workflow.definition.calledTools.isEmpty
            && reqs.dependencies.isEmpty && reqs.folders.isEmpty && reqs.apps.isEmpty
            && workflow.bindings.folderGrants.isEmpty
            && workflow.bindings.folderReadGrants.isEmpty && workflow.bindings.replaceGrants.isEmpty
            && reach.subworkflows.isEmpty
    }

    /// A folder the person chose "Always allow" for from a run's card.
    private func folderGrantRow(
        _ path: String, title: String, symbol: String = "folder.badge.checkmark", remove: @escaping () -> Void
    ) -> some View {
        HStack(spacing: theme.space.s10) {
            LibraryIcon(symbol: symbol, tint: theme.text.secondary, size: 22)
            Text(verbatim: title)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.primary)
                .lineLimit(1)
            Spacer(minLength: theme.space.s8)
            Text(verbatim: path)
                .font(SettingsFont.caption)
                .foregroundColor(theme.text.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(path)
            SettingsButton(.secondary, "Remove", size: .compact, action: remove)
        }
        .padding(.vertical, theme.space.s6)
    }

    /// Where a key's value comes from: a connection, the shared Keys, or
    /// only some agents' own values. A key a nested workflow declares is
    /// looked up under that workflow.
    private func secretStatus(_ key: String, in workflow: InstalledWorkflow) -> (text: String, isProblem: Bool) {
        let owner =
            workflow.template.requirements.secrets.contains { $0.key == key }
            ? workflow
            : workflow.definition.subworkflowNames.lazy.compactMap { store.workflow(named: $0) }
                .first { $0.template.requirements.secrets.contains { $0.key == key } }
        guard let owner else { return (L("Missing"), true) }
        if let bound = owner.bindings.secrets[key], WorkflowSecretsKeychain.isConnectionAccount(bound) {
            switch SetupChecker.liveConnectionState(bound) {
            case .ready: return (connectionSessionStatus(bound), false)
            case .signInNeeded: return (L("Sign in again"), true)
            case .missing: return (L("Connection gone"), true)
            }
        }
        if WorkflowCredentials.isSetUp(scope: owner.id, key: key) { return (L("Shared"), false) }
        let agents = WorkflowCredentials.agentsWithOwnValue(scope: owner.id, key: key)
            .compactMap { AgentManager.shared.agent(for: $0)?.displayName }
        if !agents.isEmpty { return (L("Only for \(agents.joined(separator: ", "))"), true) }
        return (L("Missing"), true)
    }

    /// "Session: Work · Scout uses Personal": the workflow's own pick and
    /// the agents that sign in with another session of the same service.
    private func connectionSessionStatus(_ bound: String) -> String {
        let state = SignInSessionResolver.state
        guard let id = WorkflowSecretsKeychain.connectionID(of: bound), let picked = state.session(id: id) else {
            return L("Connection")
        }
        let others = state.assignments(for: picked.service).filter { $0.session.id != picked.id }
            .compactMap { pair in
                AgentManager.shared.agent(for: pair.agentId).map { L("\($0.displayName) uses \(pair.session.name)") }
            }
        return ([L("Signs in with \(picked.name)")] + others).joined(separator: " · ")
    }

    private func requirementRow(_ icon: String, _ label: String, _ value: String, isProblem: Bool = false)
        -> some View
    {
        HStack(spacing: theme.space.s10) {
            LibraryIcon(symbol: icon, tint: theme.text.secondary, size: 22)
            Text(verbatim: label)
                .font(SettingsFont.compactLabel)
                .foregroundColor(theme.text.primary)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: theme.space.s8)
            Text(verbatim: value)
                .font(SettingsFont.caption)
                .foregroundColor(isProblem ? theme.statusInk(.warning) : theme.text.secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.vertical, theme.space.s6)
    }

    private func modelLabel(_ slot: ModelRequirement, in workflow: InstalledWorkflow, slotCount: Int) -> String {
        guard slotCount > 1 else { return L("Runs on") }
        return WorkflowSummary.slotLabel(slot.slot, in: workflow.definition)
    }

    private func runsOn(_ slot: ModelRequirement, in workflow: InstalledWorkflow) -> String {
        guard let env = model.environment,
            let resolved = SetupChecker.resolvedModel(for: slot, bindings: workflow.bindings, environment: env)
        else { return L("Not chosen yet") }
        return WorkflowModelChoices.runsOn(resolved)
    }

    // MARK: If It Fails

    private func ifItFails(_ workflow: InstalledWorkflow) -> some View {
        SettingsToggle(
            title: L("Fix repeated failures automatically"),
            description: L(
                "After the same step fails \(WorkflowSelfHealMonitor.threshold) runs in a row, Osaurus drafts a fix for you to review."
            ),
            anchorId: "workflows.selfHeal",
            verbatim: true,
            isOn: Binding(
                get: { workflow.selfHeal },
                set: { on in
                    WorkflowErrorText.saving(L("Couldn’t save the setting")) { try store.setSelfHeal(on, id: workflow.id) }
                }
            )
        )
    }

    private func commitTags(_ workflow: InstalledWorkflow) {
        WorkflowErrorText.saving(L("Couldn’t save the tags")) { try store.setTags(InstalledWorkflow.parseTags(tagText), id: workflow.id) }
        editingTags = false
    }

    // MARK: Technical Details

    private func technicalDetails(_ workflow: InstalledWorkflow) -> some View {
        let tools = workflow.definition.calledTools.map(\.name)
        return Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: theme.space.s12, verticalSpacing: theme.space.s6) {
            GridRow {
                label(L("Technical name"))
                Text(workflow.toolName)
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.secondary)
                    .textSelection(.enabled)
                    .help(L("The name agents use to call it."))
            }
            GridRow {
                label(L("Tools it calls"))
                Text(verbatim: tools.isEmpty ? L("None") : tools.joined(separator: ", "))
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Live parts

/// The line under the header: whether it runs on its own, else how the
/// last run went. A run going now has the status block instead.
private struct WorkflowDetailStatusLine: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let needsSetup: Bool
    let needsAttention: Bool
    let lastRun: WorkflowRun?

    var body: some View {
        let line = WorkflowStatusLine.line(
            needsSetup: needsSetup, liveRun: nil, liveStepName: nil,
            needsAttention: needsAttention, isPaused: workflow.isPaused,
            automations: EventManager.shared.events(forWorkflowID: workflow.id), lastRun: lastRun)
        HStack(spacing: theme.space.s6) {
            Circle()
                .fill(line.tone.map(theme.statusInk) ?? theme.text.tertiary)
                .frame(width: theme.space.s6, height: theme.space.s6)
                .frame(width: theme.space.s12, height: theme.space.s12)
                .accessibilityHidden(true)
            Text(verbatim: line.text)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(
                    line.tone == .warning || line.tone == .error
                        ? line.tone.map(theme.statusInk) ?? theme.text.secondary : theme.text.secondary
                )
                .fixedSize(horizontal: false, vertical: true)
        }
        .animation(theme.motion.quick, value: line.text)
    }
}

/// Did it work: one sentence about the last runs, then the last few, each
/// opening its run page. Runs going now are in the page's status block.
private struct WorkflowRecentRuns: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var live = WorkflowLiveRuns.shared
    @ObservedObject private var agents = AgentManager.shared
    let workflow: InstalledWorkflow
    /// Settled, newest first.
    let recorded: [WorkflowRun]
    /// Its automations' fires that could not start it, newest first.
    let refused: [EventRun]
    let needsSetup: Bool
    let onRun: () -> Void
    let onOpenRun: (UUID) -> Void
    /// A refused fire's row in Activity.
    let onOpenRefused: (UUID) -> Void
    let onSeeAll: () -> Void

    private static var shownRunCount: Int { 5 }
    private static var summaryRunCount: Int { 10 }

    private enum Item: Identifiable {
        case settled(WorkflowRun)
        /// An automation fired and could not start it.
        case refused(EventRun)

        var id: UUID {
            switch self {
            case .settled(let run): return run.id
            case .refused(let fire): return fire.id
            }
        }

        var date: Date {
            switch self {
            case .settled(let run): return run.startedAt
            case .refused(let fire): return fire.firedAt
            }
        }
    }

    var body: some View {
        let going = live.going(of: workflow.id)
        let goingIDs = Set(going.map(\.id))
        let settled = recorded.filter { !goingIDs.contains($0.id) }
        let past = (settled.map(Item.settled) + refused.map(Item.refused)).sorted { $0.date > $1.date }
        let items = Array(past.prefix(Self.shownRunCount))
        let bars = WorkflowHealth.bars(
            newestFirst: WorkflowHealth.outcomes(settled, refused: refused), count: Self.summaryRunCount)
        if !(items.isEmpty && !going.isEmpty) {
        SettingsSection(title: "Recent Runs", layout: .plain) {
            if !items.isEmpty {
                WorkflowTextLink(title: L("All in Activity"), action: onSeeAll)
                    .help(L("Every run of this workflow"))
            }
        } content: {
            if items.isEmpty {
                empty
            } else {
                WorkflowRowList(items: items, summary: WorkflowHealth.headline(bars, running: 0)) { item in
                    switch item {
                    case .settled(let run):
                        let event = run.caller.eventID.flatMap { EventManager.shared.event(for: $0) }
                        WorkflowRunRow(
                            status: run.status, title: WorkflowRunWords.when(run.startedAt),
                            line: WorkflowRunWords.detail(run, event: event) { agents.agent(for: $0)?.displayName },
                            lineIsProblem: run.status == .failed || run.status == .needsSetup
                        ) { onOpenRun(run.id) }
                    case .refused(let fire):
                        let item = WorkflowActivityItem(
                            source: .refused(fire), workflowID: workflow.id, workflowName: workflow.name)
                        WorkflowRunRow(
                            status: .failed, title: WorkflowRunWords.when(fire.firedAt),
                            line: WorkflowActivityFeed.line(item, event: EventManager.shared.event(for: fire.eventId)),
                            lineIsProblem: true
                        ) { onOpenRefused(fire.id) }
                    }
                }
                .animation(theme.motion.quick, value: items.map(\.id))
            }
        }
        .settingsLandingAnchor("workflows.recentRuns")
        }
    }

    /// One quiet row in the runs' place. Until setup is done the header's
    /// Set Up… is the only thing to do, so it offers no run.
    private var empty: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: "clock")
                .glyphSize(.footnote, weight: .semibold)
                .foregroundStyle(theme.text.tertiary)
                .frame(width: theme.space.s16, height: theme.space.s16)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text("No runs yet", bundle: .module)
                    .textStyle(.body, weight: 500)
                    .foregroundStyle(theme.text.primary)
                Text(needsSetup ? "Finish setup, then try it." : "Try it once to see what you get.", bundle: .module)
                    .font(SettingsFont.footnote)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !needsSetup {
                SettingsButton(.secondary, "Try It Now", icon: "play.fill", size: .small, action: onRun)
                    .allowsWindowActivationEvents(false)
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
    }
}

private extension View {
    /// A column of a tab: its top on the row's top, whatever it holds.
    func pageColumn(width: CGFloat? = nil) -> some View {
        frame(width: width)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .topLeading)
            .alignmentGuide(.top) { _ in 0 }
    }
}
