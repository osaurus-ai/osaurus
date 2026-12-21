//
//  WorkflowDetailParts.swift
//  osaurus
//
//  The pieces of a workflow's page that watch runs going now (the header's
//  Run or Stop, the running card) and the ones it lays out with (an At a
//  Glance line, the numbered step list).
//

import SwiftUI

/// The header's one button: Stop while a run goes, Set Up… while setup
/// blocks it, else Run Now.
struct WorkflowDetailRunButton: View {
    @ObservedObject private var live = WorkflowLiveRuns.shared
    let workflow: InstalledWorkflow
    let needsSetup: Bool
    let onRun: () -> Void
    let onSetUp: () -> Void

    var body: some View {
        if let going = live.going(of: workflow.id).first {
            SettingsButton(.secondary, "Stop", icon: "stop.fill", help: "Stop this run") {
                WorkflowRunService.shared.cancel(going.id)
            }
        } else if needsSetup {
            SettingsButton(.primary, "Set Up…", icon: "wrench.and.screwdriver", help: "Finish setup so it can run", action: onSetUp)
        } else {
            SettingsButton(.primary, "Run Now", icon: "play.fill", help: AppShortcut.runWorkflow.help(L("Run now")), action: onRun)
                .keyboardShortcut(AppShortcut.runWorkflow.keys.keyboardShortcut)
                .allowsWindowActivationEvents(false)
        }
    }
}

/// The page's one status block: a run going now, else `fallback` (what
/// needs attention, an update, a name to pick).
struct WorkflowDetailStatusBlock<Fallback: View>: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var live = WorkflowLiveRuns.shared
    let workflow: InstalledWorkflow
    let onOpenRun: (UUID) -> Void
    @ViewBuilder let fallback: () -> Fallback

    var body: some View {
        if let going = live.going(of: workflow.id).first {
            running(going)
        } else {
            fallback()
        }
    }

    private func running(_ going: WorkflowLiveRuns.Summary) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s10) {
            HStack(spacing: theme.space.s8) {
                if going.isWaitingOnYou {
                    Image(systemName: "hand.raised.fill")
                        .glyphSize(.footnote, weight: .semibold)
                        .foregroundStyle(theme.statusInk(.warning))
                        .accessibilityHidden(true)
                } else {
                    SettingsSpinner(size: .mini)
                }
                Text(verbatim: going.progress(stepName: going.stepName(in: workflow.definition)))
                    .textStyle(.body, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                WorkflowStartedByLabel(caller: going.caller)
                Spacer(minLength: theme.space.s8)
                SettingsButton(.secondary, going.isWaitingOnYou ? "Answer…" : "Open", size: .compact) {
                    onOpenRun(going.id)
                }
            }
            SettingsProgressBar(
                value: Double(max(0, going.step - 1)) / Double(max(1, going.stepCount)),
                tint: WorkflowRunStyle.color(going.status, theme: theme))
                .accessibilityLabel(Text("Progress", bundle: .module))
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .settingsChrome(.card)
        .transition(.opacity)
    }
}

/// One line of At a Glance: a setting's name over how it is set now, and a
/// chevron. Click opens the tab that changes it.
struct WorkflowGlanceRow: View {
    @Environment(\.theme) private var theme
    let title: String
    let value: String
    var isProblem = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: theme.space.s10) {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: title)
                        .font(SettingsFont.caption)
                        .foregroundStyle(theme.text.tertiary)
                    Text(verbatim: value)
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(isProblem ? theme.statusInk(.warning) : theme.text.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: theme.space.s8)
                Image(systemName: "chevron.right")
                    .glyphSize(.tiny, weight: .semibold)
                    .foregroundStyle(theme.text.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, theme.space.s16)
            .padding(.vertical, theme.space.s10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isHovered ? theme.surface.hover : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// How it works, a row each: what starts it, each step numbered as Flow
/// View numbers it with its kind's icon and the kind in words, and what it
/// gives back. A row opens to say more: the first one holds the starting
/// defaults, a step what it does, where its input comes from, and what can
/// be set for it (its model, the answers it remembers).
struct WorkflowHowItWorksList: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let start: String
    let steps: [WorkflowSummary.Step]
    let end: String

    @Environment(\.settingsLandingPending) private var landing
    @State private var open: Set<String> = []

    private static let startID = "__start"

    /// A search that lands on something inside a closed row opens the
    /// first row that holds it.
    private func reveal(_ anchor: String?) {
        let holds: (WorkflowNode) -> Bool
        switch anchor {
        case "workflows.stepModel":
            holds = { if case .inference = $0.kind { true } else { false } }
        case "workflows.savedAnswers":
            holds = SavedAnswersSection.remembers
        default:
            return
        }
        guard let step = steps.first(where: { workflow.definition.node($0.id).map(holds) ?? false }) else { return }
        open.insert(step.id)
    }

    private var hasForm: Bool {
        !WorkflowFormFields.fields(fromInputSchema: workflow.definition.inputSchema)
            .filter { $0.type != .secret }.isEmpty
    }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            if hasForm {
                row(
                    id: Self.startID, number: nil, icon: "square.and.pencil", title: start,
                    kind: workflow.inputDefaults.isEmpty
                        ? L("No defaults")
                        : workflow.inputDefaults.count == 1 ? L("1 default") : L("\(workflow.inputDefaults.count) defaults"),
                    isEnds: true
                ) {
                    WorkflowStartingDefaultsEditor(workflow: workflow)
                }
            } else {
                plainRow(icon: "square.and.pencil", title: start)
            }
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                ThemeHairlineDivider(color: theme.border.subtle)
                row(id: step.id, number: index + 1, icon: step.icon, title: step.name, kind: step.kind) {
                    if let node = workflow.definition.node(step.id) {
                        WorkflowStepDetail(workflow: workflow, node: node, steps: steps)
                    }
                }
            }
            ThemeHairlineDivider(color: theme.border.subtle)
            plainRow(icon: "gift", title: end)
        }
        .onAppear { reveal(landing) }
        .onChange(of: landing) { _, anchor in reveal(anchor) }
    }

    private func number(_ number: Int?) -> some View {
        Text(verbatim: number.map(String.init) ?? "")
            .font(SettingsFont.caption.monospacedDigit())
            .foregroundStyle(theme.text.tertiary)
            .frame(width: theme.space.s20, alignment: .trailing)
            .accessibilityHidden(number == nil)
    }

    private func glyph(_ icon: String) -> some View {
        Image(systemName: icon)
            .glyphSize(.footnote, weight: .medium)
            .foregroundStyle(theme.text.secondary)
            .frame(width: theme.space.s24, height: theme.space.s24)
            .settingsChrome(.inset, radius: theme.radius.small)
            .accessibilityHidden(true)
    }

    /// Where an open row's detail starts: under the title.
    private var detailInset: CGFloat { theme.space.s20 + theme.space.s12 + theme.space.s24 + theme.space.s12 }

    private func plainRow(icon: String, title: String) -> some View {
        HStack(spacing: theme.space.s12) {
            number(nil)
            glyph(icon)
            Text(verbatim: title)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: theme.space.s8)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func row<Detail: View>(
        id: String, number: Int?, icon: String, title: String, kind: String, isEnds: Bool = false,
        @ViewBuilder detail: () -> Detail
    ) -> some View {
        let isOpen = open.contains(id)
        return VStack(alignment: .leading, spacing: theme.space.s0) {
            Button {
                withAnimation(theme.motion.quick) {
                    if isOpen { open.remove(id) } else { open.insert(id) }
                }
            } label: {
                HStack(spacing: theme.space.s12) {
                    self.number(number)
                    glyph(icon)
                    Text(verbatim: title)
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(isEnds ? theme.text.secondary : theme.text.primary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: theme.space.s8)
                    Text(verbatim: kind)
                        .font(SettingsFont.caption)
                        .foregroundStyle(theme.text.tertiary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .glyphSize(.tiny, weight: .semibold)
                        .foregroundStyle(theme.text.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, theme.space.s16)
                .padding(.vertical, theme.space.s8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: number.map { L("Step \($0): \(title)") } ?? title))
            .accessibilityValue(Text(verbatim: kind))
            .accessibilityHint(Text(isOpen ? "Hides the details" : "Shows the details", bundle: .module))
            if isOpen {
                detail()
                    .padding(.leading, theme.space.s16 + detailInset)
                    .padding(.trailing, theme.space.s16)
                    .padding(.top, theme.space.s4)
                    .padding(.bottom, theme.space.s16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.opacity)
            }
        }
    }
}

/// One step, opened under How It Works: what it does, where its input
/// comes from, and what can be set for it here.
struct WorkflowStepDetail: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let node: WorkflowNode
    let steps: [WorkflowSummary.Step]

    @State private var showsAllInstructions = false

    private static let instructionLines = 4

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            Text(verbatim: DraftStepDetail.description(node) ?? WorkflowFlowInspector.does(node))
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            if node.mode == .bypass {
                StatusChip(L("Turned off, so runs skip it"), tone: .neutral, icon: "forward")
            }
            if let from = inputFrom {
                fact(L("Gets its input from"), from)
            }
            switch node.kind {
            case .inference(let spec):
                model(spec)
                if !spec.instructions.isEmpty { instructions(spec.instructions) }
            case .agent(let spec):
                fact(L("Hands its work to"), spec.workspace == nil ? spec.agent : L("\(spec.agent), a teammate's agent"))
            case .workflow(let spec):
                fact(L("Runs"), spec.workflow)
            case .dialog:
                if SavedAnswersSection.remembers(node) {
                    VStack(alignment: .leading, spacing: theme.space.s6) {
                        label(L("Answers it remembers"))
                        SavedAnswersSection(workflowID: workflow.id, definition: workflow.definition, nodeID: node.id)
                    }
                }
            default:
                EmptyView()
            }
        }
    }

    /// "What you fill in to start it and step 2, Find past notes".
    private var inputFrom: String? {
        let found = WorkflowFlowStory.sources(of: node, in: workflow.definition)
        guard !found.isEmpty else { return nil }
        var parts: [String] = found.form ? [L("what you fill in to start it")] : []
        for id in found.steps {
            guard let index = steps.firstIndex(where: { $0.id == id }) else { continue }
            parts.append(L("step \(index + 1), \(steps[index].name)"))
        }
        guard let first = parts.first else { return nil }
        parts[0] = first.prefix(1).uppercased() + first.dropFirst()
        return WorkflowSummary.list(parts)
    }

    /// The model it runs on, changed here; steps sharing the slot change too.
    private func model(_ spec: InferenceSpec) -> some View {
        let requirement =
            workflow.template.requirements.models.first { $0.slot == spec.modelSlot }
            ?? ModelRequirement(slot: spec.modelSlot)
        let shared = workflow.definition.nodes.filter { other in
            guard other.id != node.id, case .inference(let otherSpec) = other.kind else { return false }
            return otherSpec.modelSlot == spec.modelSlot
        }
        return VStack(alignment: .leading, spacing: theme.space.s6) {
            label(L("Runs on"))
            WorkflowModelSlotPicker(
                requirement: requirement, bound: workflow.bindings.models[spec.modelSlot],
                boundLabel: { WorkflowModelChoices.runsOn($0) }
            ) { picked in
                WorkflowErrorText.saving(L("Couldn’t change the model")) {
                    try InstalledWorkflowStore.shared.setModel(picked, slot: spec.modelSlot, id: workflow.id)
                }
            }
            .frame(maxWidth: 360, alignment: .leading)
            if !shared.isEmpty {
                Text(
                    verbatim: shared.count == 1
                        ? L("\(shared[0].name) uses this model too; changing it changes both.")
                        : L("\(WorkflowSummary.list(shared.map(\.name))) use this model too; changing it changes all of them.")
                )
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .settingsLandingAnchor("workflows.stepModel")
    }

    private func instructions(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            label(L("What it is told"))
            Text(verbatim: text)
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(showsAllInstructions ? nil : Self.instructionLines)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if text.split(whereSeparator: \.isNewline).count > Self.instructionLines || text.count > 320 {
                SettingsButton(.tertiary, showsAllInstructions ? "Show Less" : "Show All", size: .extraSmall) {
                    withAnimation(theme.motion.quick) { showsAllInstructions.toggle() }
                }
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(verbatim: text)
            .font(SettingsFont.caption.weight(.semibold))
            .foregroundStyle(theme.text.tertiary)
    }

    private func fact(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            label(title)
            Text(verbatim: value)
                .font(SettingsFont.rowDescription)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The values every run starts with, set ahead of time: the run form,
/// a one-click run and an automation's empty fields use them. Secrets are
/// never kept here.
struct WorkflowStartingDefaultsEditor: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow

    @State private var values: [String: JSONValue] = [:]
    @State private var loaded = false

    private var fields: [DialogField] {
        WorkflowFormFields.fields(fromInputSchema: workflow.definition.inputSchema).filter { $0.type != .secret }
    }

    var body: some View {
        let fields = fields
        let kept = WorkflowFormFields.startingDefaults(values, fields: fields, schema: workflow.definition.inputSchema)
        VStack(alignment: .leading, spacing: theme.space.s12) {
            Text(
                "Every run starts with these: Run Now, a one-click run, and any field an automation leaves empty. You can still change them before a run.",
                bundle: .module
            )
            .font(SettingsFont.footnote)
            .foregroundStyle(theme.text.secondary)
            .fixedSize(horizontal: false, vertical: true)
            WorkflowFormView(fields: fields, values: $values)
            HStack(spacing: theme.space.s8) {
                Spacer(minLength: theme.space.s0)
                if !workflow.inputDefaults.isEmpty {
                    SettingsButton(.secondary, "Clear Defaults", size: .compact) {
                        save([:])
                        values = WorkflowFormFields.initialValues(fields, prefill: [:])
                    }
                }
                SettingsButton(.primary, "Save Defaults", size: .compact) { save(kept) }
                    .disabled(kept == workflow.inputDefaults)
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            values = WorkflowFormFields.initialValues(fields, prefill: workflow.inputDefaults)
        }
        .settingsLandingAnchor("workflows.startingDefaults")
    }

    private func save(_ defaults: [String: JSONValue]) {
        WorkflowErrorText.saving(L("Couldn’t save the defaults")) {
            try InstalledWorkflowStore.shared.setInputDefaults(defaults, id: workflow.id)
        }
    }
}

