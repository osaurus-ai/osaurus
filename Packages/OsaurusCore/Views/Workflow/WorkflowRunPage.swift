//
//  WorkflowRunPage.swift
//  osaurus
//
//  Running a workflow from the Workflows window. Play on a row starts the
//  run at once when nothing needs filling in; otherwise
//  `WorkflowRunInputSheet` asks first. A run opens on `WorkflowRunPage`:
//  how far it has got, any form it is waiting on, the result (Copy All in
//  its header), and the steps, with Stop and Run Again in a footer that
//  never scrolls away.
//

import AppKit
import SwiftUI

// MARK: - Starting a run

@MainActor
enum WorkflowRunStarter {
    enum Outcome: Equatable {
        case started(UUID)
        /// Setup or keys stand in the way.
        case blocked
        /// Something has to be filled in first.
        case needsInput
        /// macOS access the run needs is not on yet: the access card asks
        /// for it before the run starts.
        case needsAccess
    }

    /// The person, running as `windowAgent` when that agent has the
    /// workflow turned on.
    static func caller(for workflowID: UUID, windowAgent: UUID) -> WorkflowCaller {
        let agentId = WorkflowRunLauncher.runAgent(for: workflowID, windowAgent: windowAgent)
        return WorkflowCaller(
            kind: .user, agentID: agentId, agentName: agentId.flatMap { AgentManager.shared.agent(for: $0)?.name })
    }

    static func setupReport(_ workflow: InstalledWorkflow, windowAgent: UUID) -> SetupReport {
        SetupChecker.check(
            workflow, secrets: .caller(WorkflowRunLauncher.runAgent(for: workflow.id, windowAgent: windowAgent)),
            attended: true)
    }

    /// Whether setup stands in the way of a run started here. macOS access
    /// does not: the access card asks for it before the run starts.
    static func setupBlocks(_ workflow: InstalledWorkflow, windowAgent: UUID) -> Bool {
        !blockers(setupReport(workflow, windowAgent: windowAgent)).isEmpty
    }

    /// What stands in the way of a run the person starts, apart from macOS
    /// access.
    static func blockers(_ report: SetupReport) -> [SetupItem] {
        report.blocking.filter { $0.kind != .systemPermission }
    }

    /// Clears a `needsSetup` a refused run left (an automation that could
    /// not ask for access) when nothing but access stands in the way now.
    /// False when setup still does.
    @discardableResult
    static func clearStaleSetup(_ workflow: InstalledWorkflow, windowAgent: UUID) -> Bool {
        guard workflow.needsSetup else { return true }
        guard !setupBlocks(workflow, windowAgent: windowAgent) else { return false }
        InstalledWorkflowStore.shared.setNeedsSetup(false, id: workflow.id)
        return true
    }

    /// Play: starts at once with each field's default when nothing is
    /// required. `checkAccess` false: the access card already ran.
    static func play(
        _ workflow: InstalledWorkflow, windowAgent: UUID, widgetInstanceID: UUID? = nil, checkAccess: Bool = true
    ) -> Outcome {
        guard !setupBlocks(workflow, windowAgent: windowAgent) else { return .blocked }
        if checkAccess, !WorkflowRunAccess.missing(workflow).isEmpty { return .needsAccess }
        guard !WorkflowRunPresentation.needsInput(workflow) else { return .needsInput }
        let form = WorkflowRunForm(workflow: workflow, prefill: workflow.inputDefaults)
        form.widgetInstanceID = widgetInstanceID
        return form.start(workflow, windowAgent: windowAgent).map(Outcome.started) ?? .needsInput
    }

    enum RunOrSetUp: Equatable {
        case setUp
        case played(Outcome)
    }

    /// A workflow's run button outside its page (Get Started, the sidebar,
    /// Home): setup first when it is not set up, else Play.
    static func runOrSetUp(_ workflow: InstalledWorkflow, windowAgent: UUID, checkAccess: Bool = true) -> RunOrSetUp {
        guard clearStaleSetup(workflow, windowAgent: windowAgent) else { return .setUp }
        return .played(play(workflow, windowAgent: windowAgent, checkAccess: checkAccess))
    }
}

/// A workflow's input form: the values typed so far, the problems found,
/// and starting a run with them.
@MainActor
final class WorkflowRunForm: ObservableObject {
    let fields: [DialogField]
    /// The keys shown, in order; nil shows every field. The rest still go
    /// into the run with their prefilled values.
    let shownKeys: [String]?
    @Published var values: [String: JSONValue]
    @Published var issues: [String: String] = [:]
    @Published var generalIssue: String?
    /// The placed widget the form runs for; its runs carry the id.
    var widgetInstanceID: UUID?

    /// Starts from `prefill`; when nil, from input staged for this
    /// workflow, else its starting values over the last run's. `labels`
    /// renames fields by key.
    init(
        workflow: InstalledWorkflow, prefill: [String: JSONValue]? = nil, only shownKeys: [String]? = nil,
        labels: [String: String] = [:]
    ) {
        fields = WorkflowFormFields.fields(fromInputSchema: workflow.definition.inputSchema).map { field in
            var field = field
            if let label = labels[field.key], !label.isEmpty { field.label = label }
            return field
        }
        self.shownKeys = shownKeys
        let start =
            prefill ?? WorkflowRunLauncher.takePrefill(for: workflow.id)
            ?? WorkflowFormFields.withDefaults(Self.lastInput(workflow) ?? [:], workflow.inputDefaults, override: true)
        values = WorkflowFormFields.initialValues(fields, prefill: start)
    }

    static func lastInput(_ workflow: InstalledWorkflow) -> [String: JSONValue]? {
        WorkflowRunStore.shared.recentRuns().first { $0.workflowID == workflow.id }?.input.objectValue
    }

    /// The fields on screen: the shown ones, then any hidden one with a
    /// problem, so it can be fixed.
    var shownFields: [DialogField] {
        guard let shownKeys else { return fields }
        let shown = shownKeys.compactMap { key in fields.first { $0.key == key } }
        return shown + fields.filter { !shownKeys.contains($0.key) && issues[$0.key] != nil }
    }

    func fill(_ input: [String: JSONValue]) {
        values = WorkflowFormFields.initialValues(fields, prefill: input)
        issues = [:]
        generalIssue = nil
    }

    /// The new run's id, or nil with `issues` set when the input does not
    /// fit the workflow.
    func start(_ workflow: InstalledWorkflow, windowAgent: UUID) -> UUID? {
        let schema = workflow.definition.inputSchema
        let input = WorkflowFormFields.inputValue(values, fields: fields, schema: schema)
        let problems = JSONSchemaValidator.validate(input, against: schema)
        guard problems.isEmpty else {
            var byField: [String: String] = [:]
            var other: [String] = []
            for problem in problems {
                if let field = fields.first(where: { problem.path.hasPrefix("$.\($0.key)") }) {
                    byField[field.key] = problem.message
                } else {
                    other.append(problem.description)
                }
            }
            issues = byField
            generalIssue = other.isEmpty ? nil : other.joined(separator: "; ")
            return nil
        }
        issues = [:]
        generalIssue = nil
        var caller = WorkflowRunStarter.caller(for: workflow.id, windowAgent: windowAgent)
        caller.widgetInstanceID = widgetInstanceID
        return WorkflowRunService.shared.start(workflow, input: input, caller: caller)
    }
}

// MARK: - Input

/// What a run needs before it starts: the form, or what stands in the way.
struct WorkflowRunInputBody: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    @ObservedObject var form: WorkflowRunForm
    /// Required fields first, the optional ones under More Details when
    /// there are enough of them to bury the required ones.
    var foldsOptional = false
    let onSubmit: () -> Void
    let onSetUp: (InstalledWorkflow) -> Void

    @State private var showsOptional = false

    private static var foldMinimum: Int { 3 }

    private var runAgentId: UUID? { WorkflowRunLauncher.runAgent(for: workflow.id, windowAgent: windowAgent) }

    var body: some View {
        let report = WorkflowRunStarter.setupReport(workflow, windowAgent: windowAgent)
        let blocking = WorkflowRunStarter.blockers(report)
        if !blocking.isEmpty, SetupChecker.onlyKeysMissing(report) {
            blocked(
                title: L("Add the missing keys to run this workflow"), blocking: blocking,
                action: L("Open Vault"), icon: "key.fill"
            ) { WorkflowRunLauncher.openKeys(agentId: runAgentId) }
        } else if !blocking.isEmpty {
            blocked(
                title: L("Finish setup to run this workflow"), blocking: blocking,
                action: L("Set Up"), icon: "wrench.and.screwdriver"
            ) { onSetUp(workflow) }
        } else {
            VStack(alignment: .leading, spacing: theme.space.s16) {
                if form.shownFields.isEmpty {
                    Text("This workflow needs nothing from you. Press Run to start it.", bundle: .module)
                        .textStyle(.body)
                        .foregroundStyle(theme.text.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    fields(form.shownFields)
                }
                if let issue = form.generalIssue {
                    Text(verbatim: issue)
                        .textStyle(.caption)
                        .foregroundStyle(theme.statusInk(.error))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// A problem under an optional field keeps More Details open.
    @ViewBuilder
    private func fields(_ shown: [DialogField]) -> some View {
        let captions = WorkflowAccessScope.derive(workflow.definition).inputCaptions
        let optional = foldsOptional ? shown.filter { !$0.required } : []
        if optional.count >= Self.foldMinimum, optional.count < shown.count {
            let opens = showsOptional || optional.contains { form.issues[$0.key] != nil }
            WorkflowFormView(
                fields: shown.filter(\.required), values: $form.values, issues: form.issues, onSubmit: onSubmit,
                accessCaptions: captions)
            Button {
                withAnimation(theme.motion.quick) { showsOptional.toggle() }
            } label: {
                HStack(spacing: theme.space.s6) {
                    Image(systemName: "chevron.right")
                        .glyphSize(.tiny, weight: .semibold)
                        .rotationEffect(.degrees(opens ? 90 : 0))
                    Text("More Details", bundle: .module)
                        .textStyle(.bodySmall, weight: 500)
                        .foregroundStyle(theme.text.secondary)
                    Text(verbatim: L("\(optional.count) optional"))
                        .textStyle(.caption)
                }
                .foregroundStyle(theme.text.tertiary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityAddTraits(opens ? .isSelected : [])
            if opens {
                WorkflowFormView(
                    fields: optional, values: $form.values, issues: form.issues, onSubmit: onSubmit,
                    accessCaptions: captions)
                .transition(.opacity)
            }
        } else {
            WorkflowFormView(
                fields: shown, values: $form.values, issues: form.issues, onSubmit: onSubmit,
                accessCaptions: captions)
        }
    }

    private func blocked(
        title: String, blocking: [SetupItem], action: String, icon: String, perform: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text(verbatim: title)
                .textStyle(.body, weight: 600)
                .foregroundStyle(theme.text.primary)
            ForEach(blocking) { item in
                HStack(alignment: .top, spacing: theme.space.s8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(theme.statusInk(.warning))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text(verbatim: item.title)
                            .textStyle(.body)
                            .foregroundStyle(theme.text.primary)
                        if !item.detail.isEmpty {
                            Text(verbatim: item.detail)
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                SettingsButton(.primary, action, icon: icon, verbatim: true, action: perform)
            }
        }
    }
}

/// Whose keys a run started here uses, so a missing or different value is
/// no surprise.
struct WorkflowRunKeysCaption: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let windowAgent: UUID

    var body: some View {
        if !workflow.template.requirements.secrets.isEmpty {
            let name = WorkflowRunLauncher.runAgent(for: workflow.id, windowAgent: windowAgent)
                .flatMap { AgentManager.shared.agent(for: $0)?.displayName }
            Text(verbatim: name.map { L("Uses \($0)'s keys") } ?? L("Uses shared keys"))
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
                .help(
                    name == nil
                        ? L("Runs started here use the keys shared by all agents in Settings → Vault.")
                        : L("This agent's own keys override the shared ones in Settings → Vault."))
        }
    }
}

/// Start from an example, above the run sheet's form. A picker rather than
/// a menu button: picker menus open from sheets.
struct WorkflowRunExampleRow: View {
    @Environment(\.theme) private var theme
    let examples: [WorkflowExample]
    let onFill: (WorkflowExample) -> Void

    @State private var chosen = ""

    var body: some View {
        HStack(spacing: theme.space.s12) {
            Label {
                Text("Start from an example", bundle: .module)
            } icon: {
                Image(systemName: "wand.and.stars")
                    .foregroundStyle(theme.text.tertiary)
            }
            .textStyle(.bodySmall)
            .foregroundStyle(theme.text.secondary)
            .lineLimit(1)
            Spacer(minLength: theme.space.s8)
            if examples.count == 1, let example = examples.first {
                SettingsButton(.secondary, example.name, size: .compact, verbatim: true) { onFill(example) }
                    .help(L("Fills in the form with this example"))
            } else {
                SettingsMenuPicker(selection: selection) {
                    if chosen.isEmpty {
                        Text("Choose…", bundle: .module).tag("")
                    }
                    ForEach(examples) { example in
                        Text(verbatim: example.name).tag(example.name)
                    }
                }
                .settingsPickerHugging()
                .accessibilityLabel(Text("Start from an example", bundle: .module))
            }
        }
        .padding(.leading, theme.space.s12)
        .padding(.trailing, theme.space.s6)
        .padding(.vertical, theme.space.s6)
        .settingsChrome(.inset)
    }

    private var selection: Binding<String> {
        Binding(
            get: { chosen },
            set: { name in
                chosen = name
                if let example = examples.first(where: { $0.name == name }) { onFill(example) }
            })
    }
}

/// A run's form wherever one starts (the run page, the run sheet, a
/// widget's popover): an example to start from, the fields in a group or
/// what stands in the way, whose keys it uses, and Run. Return in a field
/// runs it; problems show under their fields.
struct WorkflowRunFormCard: View {
    enum Chrome {
        /// Fields grouped on a card, Run below: the run page.
        case card
        /// No card of its own, Run below: a popover.
        case plain
        /// No card and no Run: a sheet whose footer has it.
        case sheet
    }

    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    @ObservedObject var form: WorkflowRunForm
    var chrome: Chrome = .card
    var foldsOptional = false
    let onStarted: (UUID) -> Void
    let onSetUp: (InstalledWorkflow) -> Void

    var body: some View {
        let blocked = WorkflowRunStarter.setupBlocks(workflow, windowAgent: windowAgent)
        VStack(alignment: .leading, spacing: chrome == .plain ? theme.space.s12 : theme.space.s16) {
            if !blocked, form.shownKeys == nil, !form.fields.isEmpty, !workflow.definition.examples.isEmpty {
                WorkflowRunExampleRow(examples: workflow.definition.examples) {
                    form.fill($0.input.objectValue ?? [:])
                }
            }
            grouped(
                WorkflowRunInputBody(
                    workflow: workflow, windowAgent: windowAgent, form: form, foldsOptional: foldsOptional,
                    onSubmit: run, onSetUp: onSetUp))
            if !blocked {
                HStack(spacing: theme.space.s8) {
                    WorkflowRunKeysCaption(workflow: workflow, windowAgent: windowAgent)
                    Spacer(minLength: theme.space.s8)
                    if chrome != .plain, form.shownKeys == nil, !form.fields.isEmpty { saveAsDefaults }
                    if chrome != .sheet {
                        SettingsButton(.primary, "Run", icon: "play.fill", size: chrome == .plain ? .compact : .regular) {
                            run()
                        }
                        .keyboardShortcut(AppShortcut.runWorkflow.keys.keyboardShortcut)
                        .allowsWindowActivationEvents(false)
                        .help(Text(verbatim: AppShortcut.runWorkflow.help(L("Run"))))
                    }
                }
            }
        }
    }

    /// Keeps what is filled in as the workflow's starting defaults.
    private var saveAsDefaults: some View {
        let schema = workflow.definition.inputSchema
        let values = WorkflowFormFields.startingDefaults(form.values, fields: form.fields, schema: schema)
        return SettingsButton(.tertiary, "Save as Defaults", size: .compact) {
            WorkflowErrorText.saving(L("Couldn’t save the defaults")) {
                try InstalledWorkflowStore.shared.setInputDefaults(values, id: workflow.id)
            }
            _ = ToastManager.shared.success(
                L("Saved as defaults"),
                message: L("\(workflow.name) starts with these, here, from a one-click run and in its automations."))
        }
        .disabled(values == workflow.inputDefaults)
        .help(L("Start every run of this workflow with what is filled in now. Change them under Steps → How It Works."))
        .settingsLandingAnchor("workflows.startingDefaults")
    }

    @ViewBuilder
    private func grouped(_ content: some View) -> some View {
        if chrome == .card {
            content
                .padding(theme.space.s16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsChrome(.card)
        } else {
            content
        }
    }

    func run() {
        WorkflowAccessPrompt.runWhenReady(workflow) { [form, workflow, windowAgent, onStarted] in
            guard let runID = form.start(workflow, windowAgent: windowAgent) else { return }
            onStarted(runID)
        }
    }
}

/// Run on a workflow that needs input: its form in a sheet. Run starts it
/// and hands back the new run.
struct WorkflowRunInputSheet: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    let onStarted: (UUID) -> Void
    let onSetUp: (InstalledWorkflow) -> Void
    let onClose: () -> Void

    @StateObject private var form: WorkflowRunForm

    init(
        workflow: InstalledWorkflow, windowAgent: UUID, prefill: [String: JSONValue]? = nil,
        onStarted: @escaping (UUID) -> Void, onSetUp: @escaping (InstalledWorkflow) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.workflow = workflow
        self.windowAgent = windowAgent
        self.onStarted = onStarted
        self.onSetUp = onSetUp
        self.onClose = onClose
        _form = StateObject(wrappedValue: WorkflowRunForm(workflow: workflow, prefill: prefill))
    }

    private var isBlocked: Bool { WorkflowRunStarter.setupBlocks(workflow, windowAgent: windowAgent) }

    var body: some View {
        let blocked = isBlocked
        SettingsSheet(
            icon: "play.fill",
            title: "Run \(workflow.name)",
            width: SettingsSheetWidth.regular,
            maxBodyHeight: 520,
            primary: blocked ? nil : .init(label: "Run", handler: run),
            secondary: .init(label: "Cancel", handler: onClose),
            onClose: onClose
        ) {
            WorkflowRunFormCard(
                workflow: workflow, windowAgent: windowAgent, form: form, chrome: .sheet, onStarted: onStarted,
                onSetUp: { workflow in
                    onClose()
                    onSetUp(workflow)
                })
        }
        .subtitle(verbatim: workflow.summary.flatMap { $0.isEmpty ? nil : $0 }, lineLimit: 2)
    }

    private func run() {
        WorkflowAccessPrompt.runWhenReady(workflow) { [form, workflow, windowAgent, onStarted] in
            guard let runID = form.start(workflow, windowAgent: windowAgent) else { return }
            onStarted(runID)
        }
    }
}

/// What a run was given, by the workflow's form labels. Edit turns the
/// rows into the run form, filled in with them, right there; Run Again
/// starts a new run with what changed.
struct WorkflowRunInputsSection: View {
    @Environment(\.theme) private var theme
    let run: WorkflowRun
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    let fields: [WorkflowOutputLayout.Field]
    let onStarted: (UUID) -> Void
    let onSetUp: (InstalledWorkflow) -> Void

    /// Set while editing.
    @State private var form: WorkflowRunForm?

    var body: some View {
        SettingsSection(title: "Inputs", anchorId: "workflows.runInputs", layout: form == nil ? .grouped : .plain) {
            if form == nil {
                SettingsButton(
                    .secondary, "Edit", icon: "pencil", size: .extraSmall, help: "Change these and run again"
                ) { edit() }
            } else {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.tertiary, "Cancel", size: .extraSmall, help: "Keep this run's inputs") {
                        form = nil
                    }
                    if !WorkflowRunStarter.setupBlocks(workflow, windowAgent: windowAgent) {
                        SettingsButton(
                            .primary, "Run Again", icon: "play.fill", size: .extraSmall,
                            help: "Starts a new run with these inputs"
                        ) { runAgain() }
                    }
                }
            }
        } content: {
            if let form {
                WorkflowRunInputBody(
                    workflow: workflow, windowAgent: windowAgent, form: form, onSubmit: runAgain, onSetUp: onSetUp
                )
                .padding(theme.space.s16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsChrome(.card)
                .transition(.opacity)
            } else {
                ForEach(fields) { field in
                    if field.text.contains(where: \.isNewline) {
                        stacked(field)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            SettingsValueRow(title: field.label, value: field.text, verbatimTitle: true)
                            stacked(field)
                        }
                    }
                }
            }
        }
        .animation(theme.motion.quick, value: form == nil)
    }

    /// A value too long for one line beside its label (a pasted email)
    /// goes under it instead, so the label stays readable.
    private func stacked(_ field: WorkflowOutputLayout.Field) -> some View {
        SettingsRow(title: field.label, verbatimTitle: true) {
            Text(verbatim: field.text)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(6)
                .textSelection(.enabled)
        } trailing: {
            EmptyView()
        }
    }

    private func edit() {
        form = WorkflowRunForm(workflow: workflow, prefill: run.input.objectValue ?? [:])
    }

    private func runAgain() {
        guard let form else { return }
        WorkflowAccessPrompt.runWhenReady(workflow) { [workflow, windowAgent, onStarted] in
            guard let runID = form.start(workflow, windowAgent: windowAgent) else { return }
            self.form = nil
            onStarted(runID)
        }
    }
}

// MARK: - Run page

/// One run in the Workflows window, or the form for a new one when
/// `runID` is nil. Its workflow's page is always under it (Back reads the
/// workflow's name), so the header repeats the workflow and says, in one
/// sentence, where this run stands, with the one thing to do about it.
struct WorkflowRunPage: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    let workflowID: UUID
    let runID: UUID?
    /// The agent whose window a new run starts from (see
    /// `WorkflowRunLauncher.runAgent`).
    let agentId: UUID
    /// Shows another run of this workflow here, or the form for nil.
    let onShowRun: (UUID?) -> Void
    var onSetUp: (InstalledWorkflow) -> Void = { WorkflowRunLauncher.openSetup($0) }
    /// Set Up opened on the step that holds a failed run's fix.
    var onSetUpStep: (InstalledWorkflow, WorkflowSetupWizardView.Step?) -> Void = {
        WorkflowRunLauncher.openSetup($0, focus: $1)
    }

    @ObservedObject private var workflows = InstalledWorkflowStore.shared
    @ObservedObject private var runs = WorkflowRunStore.shared
    @ObservedObject private var dialogs = DialogCoordinator.shared
    @ObservedObject private var agents = AgentManager.shared

    @State private var form: WorkflowRunForm?
    @State private var formWorkflowID: UUID?
    @State private var accessRequest: WorkflowAccessRequest?

    private var workflow: InstalledWorkflow? { workflows.workflow(id: workflowID) }
    private var run: WorkflowRun? { runID.flatMap { runs.run(id: $0) } }
    private var windowAgent: UUID { agentId }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            if let workflow {
                ScrollView {
                    VStack(alignment: .leading, spacing: theme.space.s32) {
                        hero(workflow)
                        if let run {
                            runContent(run, workflow: workflow)
                        } else if let form {
                            formContent(workflow, form: form)
                        }
                    }
                    .mainPageColumn(theme)
                }
                .mainPageScroll()
            } else {
                Spacer()
                SettingsEmptyState(
                    inline: "trash", title: "This workflow was uninstalled.",
                    hint: "Its runs are gone with it.")
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surface.canvas)
        .onAppear(perform: prepareForm)
        .onChange(of: runID) { _, _ in prepareForm() }
        .workflowAccessSheet($accessRequest)
    }

    // MARK: Hero

    @ViewBuilder
    private func hero(_ workflow: InstalledWorkflow) -> some View {
        if let run {
            let line = WorkflowRunWords.status(run, definition: definition(run, workflow))
            WorkflowPageHeader(
                title: L("Run · \(WorkflowRunWords.when(run.startedAt))"), subtitle: subtitle(run),
                parent: WorkflowPageParent(
                    title: workflow.name, help: "Open Workflow", anchorId: "workflows.runOpenWorkflow",
                    action: openWorkflow)
            ) {
                EmptyView()
            } actions: {
                action(run, workflow: workflow)
                menu(run)
            } status: {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    HStack(spacing: theme.space.s6) {
                        Group {
                            if run.status == .running {
                                SettingsSpinner(size: .mini)
                            } else {
                                Circle()
                                    .fill(line.tone.map(theme.statusInk) ?? theme.text.tertiary)
                                    .frame(width: theme.space.s6, height: theme.space.s6)
                            }
                        }
                        .frame(width: theme.space.s12, height: theme.space.s12)
                        .accessibilityHidden(true)
                        Text(verbatim: line.text)
                            .font(SettingsFont.rowDescription)
                            .foregroundStyle(
                                line.tone == .error || line.tone == .warning
                                    ? line.tone.map(theme.statusInk) ?? theme.text.secondary : theme.text.secondary
                            )
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: theme.space.s8)
                        if !run.status.isTerminal { WorkflowRunElapsed(run: run) }
                    }
                    if !run.status.isTerminal {
                        WorkflowRunProgressBar(run: run)
                            .transition(.opacity)
                    }
                }
            }
            .animation(theme.motion.quick, value: run.status)
        } else {
            WorkflowPageHeader(title: workflow.name, subtitle: workflow.summary) {
                EmptyView()
            } actions: {
                newRunMenu
            } status: {
                EmptyView()
            }
        }
    }

    /// "On schedule, took 42 sec": when it ran is the title.
    private func subtitle(_ run: WorkflowRun) -> String {
        let event = run.caller.eventID.flatMap { EventManager.shared.event(for: $0) }
        return WorkflowRunWords.detail(run, event: event) { agents.agent(for: $0)?.displayName }
    }

    private func openWorkflow() {
        if Self.workflowIsUnder(path: windowState.workflowsPath, workflowID: workflowID) {
            windowState.popWorkflowsPage()
        } else {
            windowState.selectWorkflowsPage(.workflow(workflowID))
        }
    }

    /// The run's workflow page is the one under it, so opening the workflow
    /// is Back, and Back afterwards still leads where it did.
    static func workflowIsUnder(path: [ChatWindowState.WorkflowsPage], workflowID: UUID) -> Bool {
        guard case .run(let shown, _, _)? = path.last, shown == workflowID else { return false }
        return path.dropLast().last == .workflow(workflowID)
    }

    /// The one thing to do now: Stop while it runs, Try Again when it
    /// did not work, Run Again once it did. Waiting on you, the question
    /// itself is the action.
    @ViewBuilder
    private func action(_ run: WorkflowRun, workflow: InstalledWorkflow) -> some View {
        switch run.status {
        case .running:
            SettingsButton(.secondary, "Stop", icon: "stop.fill", help: "Stop (Esc or ⌘.)") {
                windowState.stopActiveRun()
            }
        case .awaitingUser:
            EmptyView()
        case .failed, .needsSetup:
            SettingsButton(
                .primary, "Try Again", icon: "arrow.clockwise", help: AppShortcut.runWorkflow.help(L("Try again"))
            ) {
                tryAgain(run, workflow: workflow)
            }
            .keyboardShortcut(AppShortcut.runWorkflow.keys.keyboardShortcut)
            .allowsWindowActivationEvents(false)
        case .completed, .cancelled:
            SettingsButton(
                .primary, "Run Again", icon: "arrow.clockwise", help: AppShortcut.runWorkflow.help(L("Run again"))
            ) {
                runAgain(run, workflow: workflow)
            }
            .keyboardShortcut(AppShortcut.runWorkflow.keys.keyboardShortcut)
            .allowsWindowActivationEvents(false)
        }
    }

    /// ⋯: a new run, Stop while it waits on you, and this workflow's
    /// earlier runs.
    private func menu(_ run: WorkflowRun) -> some View {
        let past = runs.recentRuns().filter { $0.workflowID == workflowID && $0.id != run.id }.prefix(20)
        return SettingsActionMenu(accessibilityLabel: L("Run actions")) {
            Button { openWorkflow() } label: { Label(L("Open Workflow"), systemImage: "flowchart") }
            Button { onShowRun(nil) } label: { Label(L("New Run…"), systemImage: "plus") }
            if run.status == .awaitingUser {
                Button { WorkflowRunService.shared.cancel(run.id) } label: { Label(L("Stop"), systemImage: "stop") }
            }
            if !past.isEmpty {
                Divider()
                Menu {
                    ForEach(Array(past)) { item in
                        Button { onShowRun(item.id) } label: {
                            Label(
                                String("\(WorkflowRunWords.when(item.startedAt)) · \(WorkflowRunPresentation.shortStatus(item.status))"),
                                systemImage: WorkflowRunPresentation.statusIcon(item.status))
                        }
                    }
                } label: {
                    Label(L("Earlier Runs"), systemImage: "clock.arrow.circlepath")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .buttonStyle(SettingsIconButtonStyle(size: .standard, role: .tertiary))
        .fixedSize()
        .help(L("Run actions"))
    }

    /// The form's ⋯: this workflow's earlier runs.
    @ViewBuilder
    private var newRunMenu: some View {
        let past = runs.recentRuns().filter { $0.workflowID == workflowID }.prefix(20)
        if !past.isEmpty {
            SettingsActionMenu(accessibilityLabel: L("Earlier Runs")) {
                ForEach(Array(past)) { item in
                    Button { onShowRun(item.id) } label: {
                        Label(
                            String("\(WorkflowRunWords.when(item.startedAt)) · \(WorkflowRunPresentation.shortStatus(item.status))"),
                            systemImage: WorkflowRunPresentation.statusIcon(item.status))
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .buttonStyle(SettingsIconButtonStyle(size: .standard, role: .tertiary))
            .fixedSize()
            .help(L("Earlier Runs"))
        }
    }

    private func definition(_ run: WorkflowRun, _ workflow: InstalledWorkflow) -> WorkflowDefinition? {
        run.workflowID == workflow.id ? workflow.definition : nil
    }

    // MARK: Run

    @ViewBuilder
    private func runContent(_ run: WorkflowRun, workflow: InstalledWorkflow) -> some View {
        let definition = definition(run, workflow)
        if let dialog = dialogs.presentable.first(where: { $0.runID == run.id }) {
            SettingsSection(title: dialog.title, layout: .plain, verbatimTitle: true) {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    if !dialog.message.isEmpty {
                        Text(verbatim: dialog.message)
                            .font(SettingsFont.rowDescription)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    WorkflowDialogForm(dialog: dialog).id(dialog.id)
                }
                .padding(theme.space.s16)
                .settingsChrome(.card)
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
        if Self.showsFailureCard(run, workflow: workflow) {
            SettingsSection(title: "What Went Wrong", layout: .plain) {
                WorkflowRunFailureCard(
                    run: run, workflow: workflow, windowAgent: windowAgent,
                    onRetry: WorkflowRunService.reasonNotToRetry(run) == nil ? { tryAgain(run, workflow: workflow) } : nil,
                    onFix: run.status == .failed ? { ArchitectLauncher.repair(run, of: workflow, in: windowState) } : nil,
                    onSetUp: { onSetUpStep(workflow, $0) },
                    onKeySaved: { tryAgain(run, workflow: workflow) })
            }
            .transition(.opacity)
        }
        if let output = run.output, Self.hasResult(output) || !run.artifacts.isEmpty {
            let schema = definition?.outputSchema ?? .object([:])
            SettingsSection(title: "Result", layout: .plain) {
                WorkflowResultCopyAllButton(output: output, schema: schema)
            } content: {
                WorkflowResultCard(output: output, schema: schema, showsTitle: false, files: run.artifacts)
                    .padding(theme.space.s16)
                    .settingsChrome(.card)
            }
            .transition(.opacity)
        } else if !run.artifacts.isEmpty {
            SettingsSection(title: "Files", layout: .plain) {
                WorkflowRunFiles(files: run.artifacts)
                    .padding(theme.space.s16)
                    .settingsChrome(.card)
            }
        }
        if !run.hostWrites.isEmpty {
            SettingsSection(title: "Changes on Your Mac", layout: .plain) {
                WorkflowHostWritesSummary(run: run, definition: definition, boundFolders: workflow.bindings.folders)
                    .padding(theme.space.s16)
                    .settingsChrome(.card)
            }
            .transition(.opacity)
        }
        inputs(run, workflow: workflow, definition: definition)
        steps(run, workflow: workflow, definition: definition)
    }

    /// A failed or stopped-for-setup run of this workflow: why, and its fix.
    static func showsFailureCard(_ run: WorkflowRun, workflow: InstalledWorkflow) -> Bool {
        run.workflowID == workflow.id && (run.status == .failed || run.status == .needsSetup)
    }

    @ViewBuilder
    private func inputs(_ run: WorkflowRun, workflow: InstalledWorkflow, definition: WorkflowDefinition?) -> some View {
        if let definition, let fields = WorkflowOutputLayout.fields(run.input, schema: definition.inputSchema),
            !fields.isEmpty
        {
            WorkflowRunInputsSection(
                run: run, workflow: workflow, windowAgent: windowAgent, fields: fields,
                onStarted: { onShowRun($0) }, onSetUp: onSetUp
            )
            .id(run.id)
        }
    }

    /// An output with nothing in it (`{}`, `[]`, `""`, null) shows no Result.
    static func hasResult(_ output: JSONValue) -> Bool {
        switch output {
        case .null: return false
        case .string(let text): return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .object(let fields): return fields.values.contains(where: hasResult)
        case .array(let items): return items.contains(where: hasResult)
        case .number, .bool: return true
        }
    }

    /// What each step did, each opening to its details. Once a long run
    /// worked, only its first steps until asked for the rest.
    private func steps(_ run: WorkflowRun, workflow: InstalledWorkflow, definition: WorkflowDefinition?) -> some View {
        let ownRun = run.workflowID == workflow.id
        return SettingsSection(title: "Steps", caption: definition.map(WorkflowCardFacts.steps), layout: .plain) {
            HStack(spacing: theme.space.s8) {
                WorkflowInsightsLink(runID: run.id, refresh: run.finishedAt)
                if definition != nil {
                    WorkflowFlowViewerButton(source: .run(runID: run.id, workflowID: workflow.id))
                }
            }
        } content: {
            WorkflowRunView(
                run: run, definition: definition, showsOutput: false, header: .none,
                onFix: ownRun ? { ArchitectLauncher.repair(run, of: workflow, in: windowState) } : nil,
                onRetry: ownRun && WorkflowRunService.reasonNotToRetry(run) == nil
                    ? { tryAgain(run, workflow: workflow) } : nil,
                shownSteps: run.status == .completed ? Self.shownStepsOnceItWorked : nil,
                showsErrorCallout: !Self.showsFailureCard(run, workflow: workflow)
            )
        }
    }

    private static var shownStepsOnceItWorked: Int { 8 }

    // MARK: Form

    private func formContent(_ workflow: InstalledWorkflow, form: WorkflowRunForm) -> some View {
        SettingsSection(title: "What It Needs", layout: .plain) {
            WorkflowRunFormCard(
                workflow: workflow, windowAgent: windowAgent, form: form, onStarted: onShowRun, onSetUp: onSetUp)
        }
    }

    private func prepareForm() {
        guard run == nil, let workflow else { return }
        if let staged = WorkflowRunLauncher.takePrefill(for: workflowID) {
            form = WorkflowRunForm(workflow: workflow, prefill: staged)
            formWorkflowID = workflowID
        } else if form == nil || formWorkflowID != workflowID {
            form = WorkflowRunForm(workflow: workflow)
            formWorkflowID = workflowID
        }
    }

    /// The same run again: retried from where it stopped when it can be,
    /// else started over with the same input.
    private func tryAgain(_ run: WorkflowRun, workflow: InstalledWorkflow) {
        whenAccessReady(workflow) {
            if run.workflowID == workflow.id, WorkflowRunService.reasonNotToRetry(run) == nil,
                let newID = WorkflowRunService.shared.retry(runID: run.id)
            {
                onShowRun(newID)
                return
            }
            runAgainNow(run, workflow: workflow)
        }
    }

    /// Same input again: at once when the workflow takes none, else the
    /// form, filled in with it.
    private func runAgain(_ run: WorkflowRun, workflow: InstalledWorkflow) {
        whenAccessReady(workflow) { runAgainNow(run, workflow: workflow) }
    }

    /// `body` at once, or after the access card when the run needs macOS
    /// access it does not have.
    private func whenAccessReady(_ workflow: InstalledWorkflow, _ body: @escaping @MainActor () -> Void) {
        let request = WorkflowAccessRequest.make(workflow) { start in
            accessRequest = nil
            if start { DispatchQueue.main.async(execute: body) }
        }
        accessRequest = request
        if request == nil { body() }
    }

    private func runAgainNow(_ run: WorkflowRun, workflow: InstalledWorkflow) {
        let input = run.input.objectValue ?? [:]
        let fields = WorkflowFormFields.fields(fromInputSchema: workflow.definition.inputSchema)
        if fields.isEmpty,
            case .started(let newID) = WorkflowRunStarter.play(workflow, windowAgent: windowAgent, checkAccess: false)
        {
            onShowRun(newID)
            return
        }
        form = WorkflowRunForm(workflow: workflow, prefill: input)
        formWorkflowID = workflowID
        onShowRun(nil)
    }
}
