//
//  WorkflowDetailPage.swift
//  osaurus
//
//  Workflows → one workflow, ordered by why people open it. The header
//  names it with the one thing to do (Run Now, Stop while it runs, Set Up…
//  while setup blocks it) and one line of where it stands. Under it, at
//  most one status block: a run going now, else what needs attention, an
//  update, or a name to pick. Then, on the left, what to run it with, what
//  the last run made, and its recent runs; on the right, how it works and
//  its settings, each a line until opened. Everything else (Edit, Pin,
//  Share, Rename, Uninstall) is in the header's ⋯ menu.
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
    let actionMenu: (InstalledWorkflow) -> Actions

    @State private var tagText = ""
    @State private var editingTags = false
    @State private var pageWidth: CGFloat = 0
    @State private var openSetting: Setting?
    @State private var runForm: WorkflowRunForm?
    @State private var runFormWorkflowID: UUID?
    /// Bumped when Run found a field to fix: Run With scrolls into view.
    @State private var runWithProblem = 0
    /// What the page was opened to do, held until When It Runs opens.
    @State private var pendingIntent: WorkflowAutomationIntent?
    @State private var resultHeight: CGFloat = 0

    /// The settings, in the order they are listed.
    enum Setting: String, CaseIterable {
        case whenItRuns, whoCanStart, beforeItRuns, ifItFails, collection, remembers, store, technical

        /// The row a settings-search result opens.
        static func landing(_ anchor: String) -> Setting? {
            switch anchor {
            case "workflows.orchestratorVisible", "workflows.teammatesCanRun": return .whoCanStart
            case "workflows.selfHeal": return .ifItFails
            case "workflows.tags": return .collection
            case "workflows.savedAnswers", "workflows.storedData": return .remembers
            case let anchor where anchor.hasPrefix("workflows.automate"): return .whenItRuns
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
        actionMenu: @escaping (InstalledWorkflow) -> Actions
    ) {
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

    private static var sideColumnWidth: CGFloat { 340 }
    private static var resultPreviewHeight: CGFloat { 320 }

    /// Room for the reading column and the side column beside it.
    private var isWide: Bool {
        pageWidth >= HomeLayout.leftLaneMinimumWidth + Self.sideColumnWidth + theme.space.s32
            + 2 * MainPageLayout.horizontalInset(theme)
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
                            if isWide {
                                HStack(alignment: .top, spacing: theme.space.s32) {
                                    mainColumn(workflow, needsSetup: needsSetup)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    sideColumn(workflow, needsSetup: needsSetup)
                                        .frame(width: Self.sideColumnWidth)
                                }
                            } else {
                                mainColumn(workflow, needsSetup: needsSetup)
                                sideColumn(workflow, needsSetup: needsSetup)
                            }
                        }
                        .animation(theme.motion.quick, value: openSetting)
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
                        if let setting = id.flatMap(Setting.landing) { openSetting = setting }
                    }
                    .onChange(of: runWithProblem) { _, _ in
                        withAnimation(theme.motion.standard) { proxy.scrollTo(Self.runWithID, anchor: .center) }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .workflowAutomationIntent)) { note in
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

    /// A search landed on a control of this page: open the setting that
    /// holds it, then scroll to it once it has had a moment to open.
    private func land(_ id: String?, proxy: ScrollViewProxy) {
        guard let id, id.hasPrefix("workflows.") else { return }
        if let setting = Setting.landing(id) { openSetting = setting }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            withAnimation(theme.motion.standard) { proxy.scrollTo(id, anchor: .center) }
        }
    }

    /// The automate popover or Home sent the person here to add or change
    /// an automation: When It Runs opens and acts on it.
    private func takePendingIntent() {
        if pendingIntent == nil { pendingIntent = takeIntent() }
        if pendingIntent != nil { openSetting = .whenItRuns }
    }

    // MARK: - Header

    /// Face, name, one-line summary, and the one thing to do. Everything
    /// else is in ⋯. Under it, one line of where it stands.
    private func header(_ workflow: InstalledWorkflow, needsSetup: Bool, needsAttention: Bool) -> some View {
        WorkflowPageHeader(title: workflow.name, subtitle: workflow.summary, face: workflow.face) {
            EmptyView()
        } actions: {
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
                if let id = workflow.collectionID, let collection = collections.collection(id: id) {
                    metaText(collection.name, icon: collection.face.glyph)
                }
                if let published = registryRecords.record(for: workflow.templateID) {
                    publishedChip(published, workflow: workflow)
                }
            }
        }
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

    /// At most one: a run going now, what needs attention, an update, or a
    /// name to pick.
    private func statusBlock(_ workflow: InstalledWorkflow, attention: WorkflowAttention?) -> some View {
        WorkflowDetailStatusBlock(workflow: workflow, onOpenRun: onOpenRun) {
            if let attention {
                WorkflowAttentionCard(
                    item: attention, actions: WorkflowAttentionActions(windowState: windowState, onSetUp: onSetUp))
            } else if let update = store.availableUpdate(for: workflow) {
                SettingsCallout(
                    icon: "arrow.down.circle",
                    title: L("Version \(update.version) is available"),
                    message: L("Its author published a new version. Update to get the changes."),
                    tone: .info
                ) {
                    SettingsButton(.secondary, "Update…") { onUpdate(workflow) }
                }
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

    // MARK: - Columns

    /// Run it, see what it made, check its runs.
    private func mainColumn(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            runWith(workflow, needsSetup: needsSetup)
            latestResult(workflow)
            recentRuns(workflow, needsSetup: needsSetup)
        }
    }

    /// How it works, then its settings.
    private func sideColumn(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s32) {
            howItWorks(workflow)
            settings(workflow, needsSetup: needsSetup)
        }
    }

    // MARK: - Run With

    /// Its form, when it takes anything; the header's Run Now starts it
    /// with what is filled in here.
    @ViewBuilder
    private func runWith(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        if !needsSetup, let runForm, runFormWorkflowID == workflow.id, !runForm.fields.isEmpty {
            SettingsSection(title: "Run With", layout: .plain) {
                WorkflowRunFormCard(
                    workflow: workflow, windowAgent: windowState.agentId, form: runForm, chrome: .sheet,
                    onStarted: onStarted, onSetUp: onSetUp
                )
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
                                    .strokeBorder(theme.statusInk(.success), lineWidth: 1)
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

    // MARK: - How It Works

    /// What starts it, its steps, what it gives back; then where it runs
    /// and what it touches.
    private func howItWorks(_ workflow: InstalledWorkflow) -> some View {
        let definition = workflow.definition
        let inputs = WorkflowSummary.inputs(definition)
        let outputs = WorkflowSummary.outputs(definition)
        let steps = WorkflowSummary.steps(definition)
        let automations = EventManager.shared.events(forWorkflowID: workflow.id).sorted { $0.createdAt < $1.createdAt }
        let access = WorkflowAccessScope.derive(definition)
        let touchesFiles =
            !access.sources.isEmpty || access.asksToRead || access.asksToWrite || access.runsInSandbox
            || !access.hostReach.isEmpty
        let hosts = workflow.template.requirements.network
        let start =
            !inputs.isEmpty
            ? L("You give it \(WorkflowSummary.list(inputs))")
            : automations.first.map { AutomationSentence.short($0) } ?? L("You start it")
        let end = outputs.isEmpty ? L("Its result") : L("You get \(WorkflowSummary.list(outputs))")
        let facts = [
            touchesFiles ? (icon: "folder", text: access.architectSentence) : nil,
            hosts.isEmpty ? nil : (icon: "network", text: L("It connects to \(WorkflowSummary.list(hosts)).")),
            model.locality.map { (icon: $0.icon, text: $0.text + ".") },
        ].compactMap { $0 }
        return SettingsSection(
            title: "How It Works", caption: WorkflowCardFacts.steps(definition), layout: .plain
        ) {
            if !steps.isEmpty { WorkflowFlowViewerButton(source: .workflow(workflow.id)) }
        } content: {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                if steps.isEmpty {
                    note(L("No steps yet. Edit it to add some."))
                } else {
                    WorkflowDetailStepLine(start: start, steps: steps, end: end)
                }
                if !facts.isEmpty {
                    VStack(alignment: .leading, spacing: theme.space.s6) {
                        ForEach(facts, id: \.text) { fact in
                            Label {
                                Text(verbatim: fact.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: fact.icon)
                                    .glyphSize(.tiny, weight: .semibold)
                            }
                            .font(SettingsFont.caption)
                            .foregroundStyle(theme.text.tertiary)
                        }
                    }
                }
            }
            .padding(theme.space.s16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.card)
        }
        .settingsLandingAnchor("workflows.whatItDoes")
    }

    // MARK: - Settings

    /// Each setting as one line saying how it is set; click one to change
    /// it in place. A search result opens the one it lands on.
    private func settings(_ workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let shown = Setting.allCases.filter { setting in
            switch setting {
            case .remembers:
                return SavedAnswersSection.remembers(workflow.definition)
                    || WorkflowStoredDataSection.shows(workflowID: workflow.id, definition: workflow.definition)
            case .store: return registryRecords.record(for: workflow.templateID) != nil
            default: return true
            }
        }
        return SettingsSection(title: "Settings", layout: .plain) {
            VStack(spacing: theme.space.s0) {
                ForEach(Array(shown.enumerated()), id: \.element) { index, setting in
                    if index > 0 { ThemeHairlineDivider(color: theme.border.subtle) }
                    settingRow(setting, workflow: workflow, needsSetup: needsSetup)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous))
            .settingsChrome(.card)
        }
        .settingsLandingAnchor("workflows.pageSettings")
    }

    @ViewBuilder
    private func settingRow(_ setting: Setting, workflow: InstalledWorkflow, needsSetup: Bool) -> some View {
        let isOpen = openSetting == setting
        let toggle = { openSetting = isOpen ? nil : setting }
        switch setting {
        case .whenItRuns:
            let automations = EventManager.shared.events(forWorkflowID: workflow.id).sorted { $0.createdAt < $1.createdAt }
            WorkflowSettingRow(
                title: L("When It Runs"), value: WorkflowAutomationsSection.summary(automations),
                isProblem: needsSetup && !automations.isEmpty, isOpen: isOpen, onToggle: toggle
            ) {
                WorkflowAutomationsSection(
                    workflow: workflow, needsSetup: needsSetup,
                    takeIntent: {
                        defer { pendingIntent = nil }
                        return pendingIntent ?? takeIntent()
                    },
                    overview: overview, showsTitle: false)
            }
        case .whoCanStart:
            WorkflowSettingRow(
                title: L("Who Can Start It"), value: whoSummary(workflow), isOpen: isOpen, onToggle: toggle
            ) {
                whoCanStart(workflow)
            }
        case .beforeItRuns:
            let summary = beforeSummary(workflow)
            WorkflowSettingRow(
                title: L("Before It Runs"), value: summary.text, isProblem: summary.isProblem, isOpen: isOpen,
                onToggle: toggle
            ) {
                beforeItRuns(workflow)
            }
        case .ifItFails:
            WorkflowSettingRow(
                title: L("If It Fails"),
                value: workflow.selfHeal
                    ? L("Drafts a fix after \(WorkflowSelfHealMonitor.threshold) failures") : L("Off"),
                isOpen: isOpen, onToggle: toggle
            ) {
                ifItFails(workflow)
            }
        case .collection:
            WorkflowSettingRow(
                title: L("Collection and Tags"), value: collectionSummary(workflow), isOpen: isOpen, onToggle: toggle
            ) {
                collectionAndTags(workflow)
            }
        case .remembers:
            WorkflowSettingRow(title: L("Saved Answers and Data"), value: "", isOpen: isOpen, onToggle: toggle) {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    SavedAnswersSection(workflowID: workflow.id, definition: workflow.definition)
                    WorkflowStoredDataSection(workflowID: workflow.id, definition: workflow.definition)
                }
            }
        case .store:
            if let published = registryRecords.record(for: workflow.templateID) {
                let review = PublishReviewState(record: published)
                WorkflowSettingRow(
                    title: L("On the Osaurus Store"),
                    value: WorkflowShareCopy.status(published, includesReview: false),
                    isProblem: published.isLive && review.chipText != nil, isOpen: isOpen, onToggle: toggle
                ) {
                    HStack(alignment: .top, spacing: theme.space.s8) {
                        note(
                            !published.isLive
                                ? L("Taken down. Publish it again to list it.")
                                : review.chipText != nil ? review.detail() : L("Listed on the Osaurus Store."))
                        Spacer(minLength: theme.space.s8)
                        SettingsButton(.secondary, "Manage…", size: .compact) { onShare(workflow) }
                    }
                }
            }
        case .technical:
            WorkflowSettingRow(title: L("Technical Details"), value: "", isOpen: isOpen, onToggle: toggle) {
                technicalDetails(workflow)
            }
        }
    }

    /// "Only you", "You, Osaurus and 2 agents".
    private func whoSummary(_ workflow: InstalledWorkflow) -> String {
        let agents = AgentManager.shared.agents.filter { $0.settings.enabledWorkflowIDs.contains(workflow.id) }.count
        var who: [String] = []
        if workflow.orchestratorVisible { who.append(L("Osaurus")) }
        if workflow.teammatesCanRun { who.append(L("teammates")) }
        if agents > 0 { who.append(agents == 1 ? L("1 agent") : L("\(agents) agents")) }
        guard !who.isEmpty else { return L("Only you") }
        return ListFormatter.localizedString(byJoining: [L("You")] + who)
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

    // MARK: Who Can Start It

    private func whoCanStart(_ workflow: InstalledWorkflow) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            SettingsToggle(
                title: "Osaurus can run this for you",
                description: "When you ask in chat, Osaurus may start it.",
                anchorId: "workflows.orchestratorVisible",
                isOn: Binding(
                    get: { workflow.orchestratorVisible },
                    set: { on in
                        WorkflowErrorText.saving(L("Couldn’t save the setting")) { try store.setOrchestratorVisible(on, id: workflow.id) }
                    }
                )
            )
            SettingsToggle(
                title: "Teammates can run this",
                description: "People using an agent you shared can start it. It runs on this Mac and asks you first.",
                anchorId: "workflows.teammatesCanRun",
                isOn: Binding(
                    get: { workflow.teammatesCanRun },
                    set: { on in
                        WorkflowErrorText.saving(L("Couldn’t save the setting")) { try store.setTeammatesCanRun(on, id: workflow.id) }
                    }
                )
            )
            agentsUsingIt(workflow)
            note(L("Moving it to a collection never changes who can start it."))
        }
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

    private func agentsUsingIt(_ workflow: InstalledWorkflow) -> some View {
        WorkflowAgentsUsingIt(workflowID: workflow.id)
    }

    // MARK: Collection and Tags

    private func collectionAndTags(_ workflow: InstalledWorkflow) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            HStack(spacing: theme.space.s8) {
                label(L("Collection"))
                Spacer(minLength: theme.space.s8)
                let current = workflow.collectionID.flatMap { collections.collection(id: $0) }
                SettingsMenuButton(
                    .secondary, current?.name ?? L("No Collection"), icon: current?.face.glyph ?? "tray", size: .compact,
                    verbatim: true
                ) {
                    ForEach(collections.collections) { collection in
                        Button { onMove(collection.id) } label: {
                            Label(collection.name, systemImage: current?.id == collection.id ? "checkmark" : collection.face.glyph)
                        }
                    }
                    if !collections.collections.isEmpty { Divider() }
                    Button { onMove(nil) } label: {
                        Label(L("No Collection"), systemImage: current == nil ? "checkmark" : "tray")
                    }
                }
                .fixedSize()
                .accessibilityLabel(Text("Collection", bundle: .module))
            }
            SettingsToggle(
                title: L("Pinned"),
                description: L("Keeps it under Pinned in the sidebar and on Home."),
                verbatim: true,
                isOn: Binding(
                    get: { workflow.isPinned },
                    set: { on in
                        WorkflowErrorText.saving(L("Couldn’t save the setting")) { try store.setPinned(on, id: workflow.id) }
                    }
                )
            )
            tags(workflow)
        }
    }

    /// The person's labels for finding the workflow in the sidebar. Edited
    /// as one comma-separated line; saved on Return or Save.
    private func tags(_ workflow: InstalledWorkflow) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(spacing: theme.space.s8) {
                label(L("Tags"))
                Spacer(minLength: theme.space.s8)
                if editingTags {
                    SettingsButton(.secondary, "Cancel", size: .compact) { editingTags = false }
                    SettingsButton(.primary, "Save", size: .compact) { commitTags(workflow) }
                } else {
                    SettingsButton(.secondary, workflow.tags.isEmpty ? "Add Tags" : "Edit", size: .compact) {
                        tagText = workflow.tags.joined(separator: ", ")
                        editingTags = true
                    }
                }
            }
            if editingTags {
                SettingsTextField(placeholder: L("finance, weekly, reports"), text: $tagText, autofocus: true)
                    .onSubmit { commitTags(workflow) }
                note(L("Separate tags with commas, up to \(InstalledWorkflow.maximumTags). They stay on this Mac."))
            } else if workflow.tags.isEmpty {
                note(L("Tags help you find it in the sidebar's search."))
            } else {
                FlowLayout(spacing: theme.space.s6) {
                    ForEach(workflow.tags, id: \.self) { tag in
                        StatusChip(tag)
                    }
                }
            }
        }
        .settingsLandingAnchor("workflows.tags")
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
                label(L("Version"))
                Text(verbatim: "\(workflow.templateVersion)")
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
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
            needsAttention: needsAttention, automations: EventManager.shared.events(forWorkflowID: workflow.id),
            lastRun: lastRun)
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
                if let headline = WorkflowHealth.headline(bars, running: 0) {
                    Text(verbatim: headline)
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                WorkflowRowList(items: items) { item in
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

/// The agents that have this workflow turned on.
private struct WorkflowAgentsUsingIt: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var agents = AgentManager.shared
    let workflowID: UUID

    var body: some View {
        let users = agents.agents.filter { $0.settings.enabledWorkflowIDs.contains(workflowID) }
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text("Agents that can use it", bundle: .module)
                .font(SettingsFont.smallLabel)
                .foregroundColor(theme.text.secondary)
            if users.isEmpty {
                Text("None yet. Open an agent and turn it on under Abilities → Workflows.", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.isDark ? theme.text.tertiary : theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                FlowLayout(spacing: theme.space.s8) {
                    ForEach(users) { agent in
                        HStack(spacing: theme.space.s6) {
                            AgentAvatarView(
                                mascotId: agent.avatar,
                                name: agent.displayName,
                                tint: theme.dataInk(seed: agent.displayName),
                                diameter: 20,
                                customImageURL: agent.customAvatarURL,
                                monogramFontSize: 9,
                                borderWidth: 1
                            )
                            Text(verbatim: agent.displayName)
                                .font(SettingsFont.compactLabel)
                                .foregroundColor(theme.text.primary)
                                .lineLimit(1)
                        }
                        .padding(.leading, theme.space.s4)
                        .padding(.trailing, theme.space.s8)
                        .padding(.vertical, theme.space.s4)
                        .settingsChrome(.subtle)
                    }
                }
            }
        }
    }
}
