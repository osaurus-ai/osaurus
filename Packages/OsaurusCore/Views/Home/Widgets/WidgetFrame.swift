//
//  WidgetFrame.swift
//  osaurus
//
//  The frame Osaurus draws around every widget on Home: icon and title
//  (opens the workflow), a menu, the widget drawn from its latest good run,
//  and a footer with when it last updated and Run. What the state calls
//  for replaces the widget when there is nothing to draw: never sample
//  data. Content taller than the size allows is cut, with a link to the
//  run. A widget this build cannot draw shows its Last result card.
//

import AppKit
import SwiftUI

enum HomeWidgetLayout {
    /// The tallest a widget's content grows before it is cut.
    static func contentCap(_ size: WorkflowWidget.Size) -> CGFloat {
        switch size {
        case .half: return 260
        case .full: return 320
        }
    }
}

struct WidgetFrame: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let entry: HomeBoardEntry
    let windowState: ChatWindowState
    /// Off on the workflow's own page, where the title and Open workflow
    /// would lead back to it.
    var linksToWorkflow = true
    /// The board the widget is placed on. nil on the workflow's page and the
    /// Start card, where it stands for the workflow and has no inputs or id
    /// of its own.
    var board: SpaceBoard?
    @ObservedObject private var model = HomeWidgetModel.shared
    @ObservedObject private var live = WorkflowLiveRuns.shared
    @ObservedObject private var permissions = SystemPermissionService.shared

    @State private var pendingURL: URL?
    /// A run that needs input first: the form opens beside Run.
    @State private var formRequest: FormRequest?
    /// A run that needs macOS access first: the access card opens beside Run.
    @State private var access: WorkflowAccessRequest?
    /// The last Run could not start for setup; the widget says what to do.
    @State private var blocked = false
    @State private var editingInputs = false

    struct FormRequest: Identifiable {
        let id = UUID()
        let input: [String: JSONValue]
    }

    private var widget: WorkflowWidget? {
        guard !entry.isLastResult,
            let widget = workflow.definition.widgets.first(where: { $0.id == entry.widgetID }),
            model.isDrawable(widget)
        else { return nil }
        return widget
    }

    private var title: String {
        let title = widget?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? workflow.name : title
    }

    /// The placed widget's id, which the runs it starts carry.
    private var placedID: UUID? { board == nil ? nil : entry.id }

    /// The inputs it runs with and shows runs of.
    private var scope: [String: JSONValue] {
        entry.scope(entry.isLastResult ? nil : workflow.definition.widgets.first { $0.id == entry.widgetID })
    }

    /// "NVDA": its inputs, beside the title, so two copies tell apart. Only
    /// for a placed widget whose inputs the person can change.
    private var inputsLabel: String? {
        guard board != nil else { return nil }
        let label = WidgetParameters.label(scope, inputSchema: workflow.definition.inputSchema)
        return label == title ? nil : label
    }

    private var takesInputs: Bool { !WidgetParameters.fields(workflow.definition.inputSchema).isEmpty }

    var body: some View {
        let state = model.state(for: workflow, scope: scope, live: live)
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: theme.space.s12) {
                header(state)
                if blocked, !workflow.needsSetup { setupNotice }
                content(state, now: context.date)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .id(Self.contentKey(state))
                    .transition(.opacity)
                Spacer(minLength: 0)
                footer(state, now: context.date)
            }
            .animation(theme.motion.standard, value: Self.contentKey(state))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .environment(\.widgetSize, entry.size)
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: inputsLabel.map { L("\(title), \($0)") } ?? title))
        .confirmationDialog(
            Text(verbatim: L("Open \(pendingURL?.host ?? "")?")),
            isPresented: Binding(get: { pendingURL != nil }, set: { if !$0 { pendingURL = nil } })
        ) {
            Button(L("Open in Browser")) {
                if let url = pendingURL { WidgetActionPerformer.perform(.openURL(url), target(state.shown)) }
                pendingURL = nil
            }
            Button(L("Cancel"), role: .cancel) { pendingURL = nil }
        } message: {
            Text(verbatim: pendingURL?.absoluteString ?? "")
        }
    }

    /// What the content is showing, so a new result fades in over the old.
    /// A running widget keeps its key while steps advance.
    static func contentKey(_ state: HomeWidgetState) -> String {
        switch state {
        case .needsSetup: return "setup"
        case .notRunYet: return "empty"
        case .running(let going, let shown):
            return going.isWaitingOnYou ? "waiting-\(going.id)" : "running-\(shown?.id.uuidString ?? "")"
        case .upToDate(let run): return "run-\(run.id)"
        case .failed(let run, _): return "failed-\(run.id)"
        }
    }

    // MARK: Header and footer

    private func header(_ state: HomeWidgetState) -> some View {
        HStack(alignment: .center, spacing: theme.space.s8) {
            if let icon = widget?.icon, WidgetCatalog.icons.contains(icon) {
                Image(systemName: icon)
                    .glyphSize(.label, weight: .medium)
                    .foregroundStyle(theme.text.secondary)
                    .accessibilityHidden(true)
            }
            if linksToWorkflow {
                Button { windowState.selectWorkflowsPage(.workflow(workflow.id)) } label: { titleText }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityHint(Text(verbatim: L("Opens the workflow")))
            } else {
                titleText.accessibilityAddTraits(.isHeader)
            }
            if let inputsLabel {
                Text(verbatim: inputsLabel)
                    .textStyle(.body)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(L("Inputs: \(inputsLabel)"))
            }
            Spacer(minLength: theme.space.s8)
            menu(state)
                .popover(isPresented: $editingInputs, arrowEdge: .bottom) { inputsForm }
        }
    }

    /// Edit Inputs: the inputs this copy runs with.
    private var inputsForm: some View {
        WidgetInputsPopover(
            title: L("Inputs for \(title)"), inputSchema: workflow.definition.inputSchema, initial: scope,
            confirmLabel: L("Save"),
            onSave: { parameters in
                guard let placedID else { return nil }
                guard SpaceBoardStore.shared.setParameters(parameters, for: placedID) else {
                    return L("Another copy of this widget here already uses these inputs.")
                }
                editingInputs = false
                return nil
            },
            onCancel: { editingInputs = false })
    }

    private var titleText: some View {
        Text(verbatim: title)
            .textStyle(.body, weight: 600)
            .foregroundStyle(theme.text.primary)
            .lineLimit(1)
    }

    private func menu(_ state: HomeWidgetState) -> some View {
        SettingsActionMenu(accessibilityLabel: L("\(title) options")) {
            if case .running(let going, _) = state {
                Button { WorkflowRunService.shared.cancel(going.id) } label: { Label(L("Stop"), systemImage: "stop") }
            } else {
                Button { run(state) } label: { Label(L("Run now"), systemImage: "arrow.clockwise") }
            }
            if placedID != nil, takesInputs {
                Button { editingInputs = true } label: { Label(L("Edit Inputs…"), systemImage: "slider.horizontal.3") }
            }
            if placedID != nil {
                Menu {
                    ForEach(AutomationPresets.presets(name: workflow.name, summary: workflow.summary)) { preset in
                        switch preset.kind {
                        case .schedule(let frequency):
                            Button { addSchedule(frequency) } label: { Label(preset.title, systemImage: "clock") }
                        case .pickDayAndTime:
                            Button { addSchedule(nil) } label: { Label(preset.title, systemImage: "calendar") }
                        case .folder:
                            EmptyView()
                        }
                    }
                } label: {
                    Label(L("Refresh on a Schedule"), systemImage: "calendar.badge.clock")
                }
            }
            if linksToWorkflow {
                Button { windowState.selectWorkflowsPage(.workflow(workflow.id)) } label: {
                    Label(L("Open workflow"), systemImage: "arrow.up.right.square")
                }
            }
            Button { open(.openRun, run: latestRun(state)) } label: {
                Label(L("See last run"), systemImage: "clock")
            }
            .disabled(latestRun(state) == nil)
            Button { copyResult(state) } label: { Label(L("Copy Result"), systemImage: "doc.on.doc") }
                .disabled(state.shown?.output == nil)
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(SettingsIconButtonStyle(size: .compact, role: .tertiary))
        .fixedSize()
        .help(L("\(title) options"))
    }

    @ViewBuilder
    private func footer(_ state: HomeWidgetState, now: Date) -> some View {
        HStack(alignment: .center, spacing: theme.space.s8) {
            if let line = HomeWidgetWords.footer(state, now: now) {
                let date = state.shown.map { $0.finishedAt ?? $0.startedAt }
                Text(verbatim: line)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
                    .help(date.map { HomeWidgetWords.exactly($0, now: now) } ?? "")
            }
            Spacer(minLength: theme.space.s8)
            runButton(state)
            .popover(item: $formRequest, arrowEdge: .bottom) { request in
                runForm(input: request.input, fields: []) { formRequest = nil }
            }
            .background { if let access { WorkflowAccessPopoverAnchor(request: access) } }
        }
    }

    /// Run now: a labelled button before the first run, an icon after.
    @ViewBuilder
    private func runButton(_ state: HomeWidgetState) -> some View {
        if case .notRunYet = state {
            SettingsButton(.secondary, L("Run now"), icon: "play.fill", size: .compact, verbatim: true) { run(state) }
                .fixedSize()
                .accessibilityLabel(Text(verbatim: L("Run \(workflow.name) now")))
        } else {
            SettingsIconButton(
                "arrow.clockwise", isLoading: state.isRunning, help: L("Run \(workflow.name) now"), size: .compact
            ) { run(state) }
            .disabled(state.isRunning)
            .accessibilityLabel(Text(verbatim: L("Run \(workflow.name) now")))
        }
    }

    /// The run form beside a Run: the fields named (all of them when none
    /// are), over `input` and the saved answers.
    private func runForm(
        input: [String: JSONValue], fields: [WidgetRunField], close: @escaping () -> Void
    ) -> some View {
        WidgetRunPopover(
            workflow: workflow, windowAgent: windowState.agentId,
            input: scope.merging(input) { _, new in new },
            fields: fields, widget: placedID, saved: ownLastInput,
            onStarted: { runID in
                blocked = false
                close()
                repoint(after: runID)
            },
            onSetUp: { workflow in
                close()
                HomeWidgetRunner.openSetup(workflow, in: windowState)
            })
    }

    /// Run with `input`, staying on Home: the access card opens when macOS
    /// access is missing, the form when something must be filled in, and
    /// the setup notice when setup stands in the way. Set Up there is the
    /// only way to the setup wizard. `checkAccess` false: the card already ran.
    private func start(_ input: [String: JSONValue], checkAccess: Bool = true) {
        let base = placedID != nil && !input.isEmpty ? ownLastInput ?? [:] : nil
        switch HomeWidgetRunner.run(
            workflow, inputs: input, windowAgent: windowState.agentId, widget: placedID, base: base,
            checkAccess: checkAccess)
        {
        case .started(let runID):
            blocked = false
            repoint(after: runID)
        case .needsInput: formRequest = FormRequest(input: input)
        case .blocked: blocked = true
        case .needsAccess:
            blocked = false
            let request = WorkflowAccessRequest.make(workflow, title: title) { go in
                access = nil
                guard go else { return }
                // After the card's popover is down: the form may open in its place.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { start(input, checkAccess: false) }
            }
            access = request
            if request == nil { start(input, checkAccess: false) }
        }
    }

    /// A schedule that refreshes this copy only, with its inputs, running as
    /// the agent a click here runs as. A chosen time starts at once, with
    /// Undo; otherwise its page opens on it to set.
    private func addSchedule(_ frequency: ScheduleFrequency?) {
        let source = frequency.map { EventSource.schedule(ScheduleSourceConfig(frequency: $0)) } ?? AutomationDefaults.schedule
        let event = WidgetAutomations.schedule(
            for: entry, workflow: workflow, source: source, scope: scope,
            runAs: WorkflowRunLauncher.runAgent(for: workflow.id, windowAgent: windowState.agentId))
        let created = EventManager.shared.create(event, telemetryOrigin: "user")
        if let frequency, created.isEnabled {
            let name = inputsLabel.map { L("\(title) (\($0))") } ?? title
            WorkflowAutomationUndo.offer(
                created, message: L("\(name) will refresh \(AutomationPresets.schedulePhrase(frequency))."))
        } else {
            windowState.showWorkflowAutomation(workflowID: workflow.id, intent: .highlight(created.id))
        }
    }

    /// The input of the newest run this copy shows, which its run form
    /// starts from: never another copy's.
    private var ownLastInput: [String: JSONValue]? {
        guard placedID != nil else { return nil }
        return model.runs(for: workflow.id, scope: scope).first?.input.objectValue
    }

    /// A value typed for one of the inputs it shows runs of points it at
    /// the new run, so the run it just started is the one it shows.
    private func repoint(after runID: UUID) {
        guard let placedID, let input = WorkflowRunStore.shared.run(id: runID)?.input.objectValue else { return }
        let current = scope
        let next = WidgetParameters.repointed(current, by: input)
        guard next != current else { return }
        SpaceBoardStore.shared.setParameters(next, for: placedID)
    }

    /// Why Run did not start, with the way to fix it.
    private var setupNotice: some View {
        let blockers = WorkflowRunStarter.blockers(
            WorkflowRunStarter.setupReport(workflow, windowAgent: windowState.agentId))
        let reason = blockers.first?.title ?? L("Something it needs is not set up.")
        return HStack(alignment: .center, spacing: theme.space.s8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(theme.statusInk(.warning))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: L("Finish setup to run this"))
                    .textStyle(.caption, weight: 600)
                    .foregroundStyle(theme.text.primary)
                Text(verbatim: reason)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(.primary, L("Set Up"), size: .compact, verbatim: true) {
                blocked = false
                HomeWidgetRunner.openSetup(workflow, in: windowState)
            }
            .fixedSize()
        }
        .padding(theme.space.s12)
        .settingsChrome(.status(.warning))
        .onChange(of: blockers.isEmpty) { _, cleared in if cleared { blocked = false } }
    }

    /// The result the widget draws, as the run page's Copy All copies it.
    private func copyResult(_ state: HomeWidgetState) {
        guard let output = state.shown?.output else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(
            WorkflowResultCard.copyText(output, schema: workflow.definition.outputSchema), forType: .string)
        ToastManager.shared.success(L("Result copied"))
    }

    private func latestRun(_ state: HomeWidgetState) -> WorkflowRun? {
        switch state {
        case .failed(let run, _): return run
        default: return state.shown
        }
    }

    /// Run: what Run does everywhere, with this copy's inputs.
    private func run(_ state: HomeWidgetState) {
        start(scope)
    }

    // MARK: Body

    /// A widget whose buttons start runs draws before it has a result.
    private var drawsWithoutResult: Bool {
        guard let widget else { return false }
        return widget.kind == .capture || widget.kind == .quickAction
    }

    @ViewBuilder
    private func content(_ state: HomeWidgetState, now: Date) -> some View {
        switch state {
        case .needsSetup:
            if WorkflowRunStarter.setupBlocks(workflow, windowAgent: windowState.agentId) {
                placeholder(
                    title: nil, line: L("Finish setting this up to use it."), button: L("Set Up"),
                    action: { HomeWidgetRunner.openSetup(workflow, in: windowState) })
            } else {
                // Refused while nobody was there to allow macOS access (an
                // automation): Run asks for it now.
                let needs = WorkflowRunAccess.missing(workflow)
                placeholder(
                    title: nil,
                    line: needs.isEmpty
                        ? L("Ready to run.") : L("It needs access to \(WorkflowRunAccess.list(needs)) to run."),
                    button: needs.isEmpty ? L("Run now") : L("Allow Access"),
                    action: { run(state) })
            }
        case .notRunYet:
            if drawsWithoutResult {
                result(nil, now: now)
            } else {
                skeleton(now: now)
            }
        case .running(let going, let shown):
            if going.isWaitingOnYou {
                placeholder(
                    title: L("Waiting on you"), line: going.stepName(in: workflow.definition), button: L("Open"),
                    action: {
                        windowState.showWorkflowRun(workflowID: workflow.id, runID: going.id, agentId: windowState.agentId)
                    })
            } else if shown != nil || drawsWithoutResult {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    progress(going)
                    result(shown, now: now)
                        .opacity(0.5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            } else {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    progress(going)
                    skeleton(now: now)
                }
            }
        case .upToDate(let run):
            result(run, now: now)
        case .failed(let run, let lastGood):
            VStack(alignment: .leading, spacing: theme.space.s12) {
                failure(run)
                if lastGood != nil || drawsWithoutResult { result(lastGood, now: now) }
            }
        }
    }

    /// The step a run is on, step N of M, and a bar for how far it is.
    private func progress(_ going: WorkflowLiveRuns.Summary) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack(spacing: theme.space.s8) {
                SettingsSpinner(size: .mini)
                Text(verbatim: HomeWidgetWords.progress(going, stepName: going.stepName(in: workflow.definition)))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
            }
            SettingsProgressBar(value: Self.fraction(going))
                .accessibilityLabel(Text("Progress", bundle: .module))
        }
        .accessibilityElement(children: .combine)
    }

    /// The share of steps finished; nil, an indefinite bar, before the
    /// steps are known.
    static func fraction(_ going: WorkflowLiveRuns.Summary) -> Double? {
        guard going.stepCount > 0 else { return nil }
        return Double(max(0, going.step - 1)) / Double(going.stepCount)
    }

    /// Before a first result: the widget's own shape drawn from its sample
    /// with every value blanked out and its labels kept, so the board
    /// already reads as what it will be. Without a sample, one quiet line.
    @ViewBuilder
    private func skeleton(now: Date) -> some View {
        if let widget, let sample = widget.sample {
            WidgetRenderer(
                context: WidgetContext(
                    widget: widget, perform: { _ in }, locateFile: { _ in nil },
                    inputSchema: workflow.definition.inputSchema, isPreview: true),
                resolver: WidgetResolver(output: sample, runs: [], now: now)
            )
            .redacted(reason: .placeholder)
            .opacity(0.7)
            .frame(maxHeight: HomeWidgetLayout.contentCap(entry.size), alignment: .top)
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        } else {
            Text(verbatim: L("Fills in after its first run."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func placeholder(title: String?, line: String?, button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            if let title {
                Text(verbatim: title)
                    .textStyle(.body, weight: 600)
                    .foregroundStyle(theme.text.primary)
            }
            if let line {
                Text(verbatim: line)
                    .textStyle(.body)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsButton(.primary, button, size: .compact, verbatim: true, action: action)
                .fixedSize()
        }
    }

    private func failure(_ run: WorkflowRun) -> some View {
        let explanation = WorkflowFailureSentence.explain(run, definition: workflow.definition)
        return VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .top, spacing: theme.space.s8) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(theme.statusInk(.warning))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: L("Could not update \(title)"))
                        .textStyle(.caption, weight: 600)
                        .foregroundStyle(theme.text.primary)
                    Text(verbatim: explanation.sentence)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: theme.space.s8) {
                if let remedy = explanation.remedy, !isAllowedNow(remedy) {
                    SettingsButton(.primary, remedy.title, size: .compact, verbatim: true) { perform(remedy, for: run) }
                        .fixedSize()
                } else {
                    SettingsButton(.primary, L("Retry"), icon: "arrow.clockwise", size: .compact, verbatim: true) {
                        retry(run)
                    }
                    .fixedSize()
                }
                SettingsButton(.tertiary, L("See Run"), size: .compact, verbatim: true) {
                    windowState.showWorkflowRun(workflowID: workflow.id, runID: run.id, agentId: windowState.agentId)
                }
                .fixedSize()
            }
        }
        .padding(theme.space.s12)
        .settingsChrome(.status(.warning))
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Back from System Settings: Retry once the permission is on.
            if case .fix(.allowPermission)? = explanation.remedy { permissions.refreshAllPermissions() }
        }
    }

    /// From the failed step when it can, else the same input again.
    /// The access card first when access is still missing.
    private func retry(_ run: WorkflowRun) {
        let input = run.input.objectValue ?? scope
        guard WorkflowRunService.reasonNotToRetry(run) == nil else {
            start(input)
            return
        }
        let request = WorkflowAccessRequest.make(workflow, title: title) { go in
            access = nil
            if go { DispatchQueue.main.async { retryNow(run, input: input) } }
        }
        access = request
        if request == nil { retryNow(run, input: input) }
    }

    private func retryNow(_ run: WorkflowRun, input: [String: JSONValue]) {
        if WorkflowRunService.shared.retry(runID: run.id) == nil { start(input, checkAccess: false) }
    }

    /// The permission a step was refused is on now (turned on in System
    /// Settings): Retry instead of asking for it.
    private func isAllowedNow(_ remedy: WorkflowActivityRemedy) -> Bool {
        guard case .fix(.allowPermission(let permission)) = remedy else { return false }
        return permissions.cachedIsGranted(permission)
    }

    private func perform(_ remedy: WorkflowActivityRemedy, for run: WorkflowRun) {
        switch remedy {
        case .fix(let fix): fix.perform(over: NSApp.keyWindow) { retry(run) }
        case .signInAgain, .setUp, .addKeys:
            HomeWidgetRunner.openSetup(workflow, in: windowState)
        case .replaceKey:
            WorkflowRunLauncher.openSetup(workflow, focus: .secrets, in: windowState)
        case .fixAutomation:
            windowState.pushWorkflowsPage(.workflow(workflow.id))
        }
    }

    // MARK: Result

    private func result(_ run: WorkflowRun?, now: Date) -> some View {
        WidgetCappedContent(size: entry.size, onOpenResult: { open(.openRun, run: run) }) {
            resultContent(run, now: now)
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func resultContent(_ run: WorkflowRun?, now: Date) -> some View {
        if let widget, run == nil || WidgetFit.draws(widget, output: run?.output) {
            let earlier =
                widget.runsRead > 0
                ? model.earlierRuns(for: workflow.id, scope: scope, count: widget.runsRead, upTo: run) : []
            WidgetRenderer(
                context: WidgetContext(
                    widget: widget, perform: { open($0, run: run) },
                    locateFile: { [folders = WidgetFileAccess.folders(of: workflow)] path in
                        WidgetFileAccess.locate(path, run: run, folders: folders)
                    },
                    inputSchema: workflow.definition.inputSchema
                ).withRunForm { input, fields, close in AnyView(runForm(input: input, fields: fields, close: close)) },
                resolver: WidgetResolver(output: run?.output, runs: WidgetRunRows.make(earlier), now: now))
        } else if let run {
            WidgetDefaultCard(
                shape: WidgetDefaultShape.make(run.output, schema: workflow.definition.outputSchema), size: entry.size,
                onOpenResult: { open(.openRun, run: run) })
        }
    }

    private func open(_ action: WidgetAction, run: WorkflowRun?) {
        switch action {
        case .openURL(let url):
            pendingURL = url
        case .run(let input, _):
            start(input)
        default:
            WidgetActionPerformer.perform(action, target(run))
        }
    }

    private func target(_ run: WorkflowRun?) -> WidgetActionPerformer.Target {
        WidgetActionPerformer.Target(workflow: workflow, run: run, windowState: windowState)
    }
}

/// Whether a widget can draw over a run's output: at least one path it
/// reads resolves. A saved run from before the output changed shape drops
/// the components whose data is missing; one where nothing resolves gets
/// the Last result card instead.
enum WidgetFit {
    static func draws(_ widget: WorkflowWidget, output: JSONValue?) -> Bool {
        let paths = WidgetValidator.absolutePaths(widget)
        guard !paths.isEmpty else { return true }
        let resolver = WidgetResolver(output: output, runs: [], now: Date())
        return paths.contains { resolver.lookup($0) != nil }
    }
}

/// A widget's content cut at the size's height, with a link to the run
/// when it was cut.
struct WidgetCappedContent<Content: View>: View {
    @Environment(\.theme) private var theme
    let size: WorkflowWidget.Size
    let onOpenResult: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var naturalHeight: CGFloat = 0

    var body: some View {
        let cap = HomeWidgetLayout.contentCap(size)
        VStack(alignment: .leading, spacing: theme.space.s8) {
            // Cut only when it runs over, so a field's focus ring that
            // fits is drawn whole.
            content()
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { naturalHeight = $0 }
                .frame(maxHeight: cap, alignment: .top)
                .clipShape(Rectangle().inset(by: naturalHeight > cap + 1 ? 0 : -theme.space.s8))
            if naturalHeight > cap + 1 {
                WorkflowTextLink(title: L("See last run"), action: onOpenResult)
            }
        }
    }
}

/// The run form a widget opens beside its button: the fields its `run`
/// action names (every field when it names none), over the action's input
/// and the saved answers. Run starts it and closes; the widget shows it go.
struct WidgetRunPopover: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    let onStarted: (UUID) -> Void
    let onSetUp: (InstalledWorkflow) -> Void

    @StateObject private var form: WorkflowRunForm

    static let width: CGFloat = 360

    /// `widget`: the placed widget it runs for, whose id the run carries;
    /// `saved` is that widget's own last input. Without a widget it starts
    /// from the workflow's last run.
    init(
        workflow: InstalledWorkflow, windowAgent: UUID, input: [String: JSONValue], fields: [WidgetRunField],
        widget: UUID? = nil, saved: [String: JSONValue]? = nil,
        onStarted: @escaping (UUID) -> Void, onSetUp: @escaping (InstalledWorkflow) -> Void
    ) {
        self.workflow = workflow
        self.windowAgent = windowAgent
        self.onStarted = onStarted
        self.onSetUp = onSetUp
        let saved = widget == nil ? WorkflowRunForm.lastInput(workflow) ?? [:] : saved ?? [:]
        let form = WorkflowRunForm(
            workflow: workflow, prefill: saved.merging(input) { _, new in new },
            only: fields.isEmpty ? nil : fields.map(\.name),
            labels: Dictionary(fields.map { ($0.name, $0.label) }, uniquingKeysWith: { first, _ in first }))
        form.widgetInstanceID = widget
        _form = StateObject(wrappedValue: form)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text(verbatim: L("Run \(workflow.name)"))
                .textStyle(.heading)
                .foregroundStyle(theme.text.primary)
                .lineLimit(2)
            WorkflowRunFormCard(
                workflow: workflow, windowAgent: windowAgent, form: form, chrome: .plain, onStarted: onStarted,
                onSetUp: onSetUp)
        }
        .padding(theme.space.s16)
        .frame(width: Self.width, alignment: .leading)
    }
}
