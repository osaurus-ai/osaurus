//
//  WorkflowRunView.swift
//  osaurus
//
//  One run, step by step: each step's status, retries, and duration, its
//  progress while it works, and on expand its model, files, input,
//  output, error, logs, requests, and tool calls; the final output is
//  laid out by the workflow's output schema. The one step list of the
//  workflow tab, the Architect's tests, and a workflow's past runs.
//

import AppKit
import SwiftUI

struct WorkflowRunView: View {
    enum Header {
        /// Status, start time, duration, and the Insights link.
        case full
        /// Start time, duration, and Insights, under a title that already
        /// says the status.
        case timing
        /// None: the host shows status and `WorkflowRunTiming` itself.
        case none
    }

    let run: WorkflowRun
    var definition: WorkflowDefinition?
    /// Off where the run's result is shown beside it.
    var showsOutput = true
    var header: Header = .full
    /// Steps open when the view appears, such as the one a run failed at.
    var initiallyOpen: Set<String> = []
    /// Shown on a failed run as "Fix It". Nil where the
    /// surrounding card already offers it.
    var onFix: (() -> Void)?
    /// Shown on a failed run as "Retry from Failed Step", where it can be.
    var onRetry: (() -> Void)?

    /// The steps listed before Show All; nil lists every one.
    var shownSteps: Int? = nil
    /// Off where the host shows why the run stopped itself (the run page's
    /// `WorkflowRunFailureCard`).
    var showsErrorCallout = true

    @State private var expanded: Set<String> = []
    @State private var showsAllSteps = false
    @State private var unfolded: Set<Int> = []
    @State private var rawShown: Set<String> = []
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            headerRow
            if showsErrorCallout {
                if let error = run.error {
                    errorCallout(error)
                } else if let fixAction {
                    WorkflowFixButton(action: fixAction)
                }
            }
            stepList
            if showsOutput, let output = run.output {
                if let fields = definition.flatMap({ WorkflowOutputLayout.fields(output, schema: $0.outputSchema) }) {
                    outputFields(fields, raw: output)
                } else {
                    jsonBlock(title: "Output", value: output)
                }
            }
        }
        .onAppear { expanded.formUnion(initiallyOpen) }
    }

    private func outputFields(_ fields: [WorkflowOutputLayout.Field], raw: JSONValue) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack {
                Text("Output", bundle: .module)
                    .textStyle(.footnote, weight: 600)
                    .foregroundColor(theme.text.tertiary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(raw.prettyJSONString, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .glyphSize(.micro)
                        .foregroundColor(theme.text.tertiary)
                }
                .buttonStyle(.plain)
                .localizedHelp("Copy JSON")
            }
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(field.label)
                        .textStyle(.caption, weight: 500)
                        .foregroundColor(theme.text.secondary)
                    if field.isStructured {
                        WorkflowValueView(value: field.value, maxHeight: 220, full: true)
                    } else {
                        Text(field.text)
                            .textStyle(.bodySmall)
                            .foregroundColor(theme.text.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(theme.space.s12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.inset)
    }

    private var fixAction: (() -> Void)? { run.status == .failed ? onFix : nil }
    private var retryAction: (() -> Void)? { run.status == .failed ? onRetry : nil }

    @ViewBuilder
    private var headerRow: some View {
        switch header {
        case .full:
            HStack(spacing: theme.space.s8) {
                StatusChip(WorkflowRunTabView.statusText(run.status), tint: color(run.status))
                if run.isTest { StatusChip(L("Test"), tone: .neutral) }
                Spacer()
                WorkflowRunTiming(run: run)
            }
        case .timing:
            HStack(spacing: theme.space.s8) {
                Spacer(minLength: theme.space.s8)
                WorkflowRunTiming(run: run)
                    .fixedSize()
            }
        case .none:
            EmptyView()
        }
    }

    /// Why the run stopped, under the name of the step it stopped at, with
    /// the failure's hint and, where offered, Retry from Failed Step and
    /// Fix It.
    @ViewBuilder
    private func errorCallout(_ error: WorkflowRunError) -> some View {
        let step = error.nodeID.flatMap { id in definition?.node(id)?.name }
        let failed = run.status == .failed
        let icon = failed ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"
        let title = step.map { L("Stopped at \($0)") } ?? WorkflowRunTabView.statusText(run.status)
        let message = [error.reason, run.primaryFailure?.hint].compactMap { $0 }.filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        let tone: ThemeStatusKind = failed ? .error : .warning
        if fixAction != nil || retryAction != nil {
            SettingsCallout(icon: icon, title: title, message: message, tone: tone) {
                if let retryAction {
                    Button(action: retryAction) {
                        Label {
                            Text("Retry from Failed Step", bundle: .module)
                        } icon: {
                            Image(systemName: "arrow.uturn.forward")
                        }
                    }
                    .buttonStyle(.settings(.secondary, size: .compact))
                    .localizedHelp("Runs the failed step and everything after it again, keeping the steps that finished.")
                }
                if let fixAction { WorkflowFixButton(action: fixAction) }
            }
            .textSelection(.enabled)
        } else {
            SettingsCallout(icon: icon, title: title, message: message, tone: tone)
                .textSelection(.enabled)
        }
    }

    /// The steps in the order they run, those not reached yet as waiting,
    /// then any the definition no longer has. Without a definition, the
    /// run's own order.
    static func rows(_ run: WorkflowRun, definition: WorkflowDefinition?) -> [NodeRun] {
        guard let definition else { return run.nodes }
        let steps = WorkflowSummary.steps(definition)
        let known = Set(steps.map(\.id))
        return steps.map { run.node($0.id) ?? NodeRun(nodeID: $0.id) }
            + run.nodes.filter { !known.contains($0.nodeID) }
    }

    static func stateText(_ status: NodeRunStatus?) -> String {
        switch status {
        case nil, .pending?: return L("waiting")
        case .running?: return L("working…")
        case .awaitingUser?: return L("waiting for you")
        case .done?, .pinned?: return L("done")
        case .skipped?: return L("skipped")
        case .failed?: return L("failed")
        }
    }

    /// "Retried ×2" on a step that took three attempts; nil on the first.
    static func retryText(_ node: NodeRun) -> String? {
        node.attempts > 1 ? L("Retried ×\(node.attempts - 1)") : nil
    }

    /// The files a step made, that can be shown.
    private func media(_ node: NodeRun) -> [WorkflowArtifact] {
        WorkflowMediaGalleryModel.items(run.artifacts.filter { $0.nodeID == node.nodeID })
    }

    private func hasDetails(_ node: NodeRun) -> Bool {
        node.model != nil || node.error != nil || node.attempts > 1 || !Self.isEmpty(node.input)
            || !Self.isEmpty(node.output) || !node.logs.isEmpty || !node.fetches.isEmpty
            || !node.toolCalls.isEmpty || !node.toolCallRecords.isEmpty || node.inputTokens != nil
            || !media(node).isEmpty
    }

    /// Nothing worth a block: absent, null, `{}` or `[]`.
    static func isEmpty(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null?: return true
        case .object(let o)?: return o.isEmpty
        case .array(let a)?: return a.isEmpty
        default: return false
        }
    }

    /// One line of the step list: a step, or a run of steps folded into
    /// one line until clicked.
    enum StepLine: Equatable {
        case step(Int)
        case folded(ClosedRange<Int>, finished: Bool)
    }

    /// Past `foldsAfter` steps, a run that hasn't finished well folds the
    /// steps that worked before the one it stopped or is at (all but the
    /// last two) and those it never reached (all but the first two), so the
    /// step that matters is in view. Shorter runs list every step.
    static func lines(_ rows: [NodeRun], runStatus: WorkflowRunStatus, unfolded: Set<Int> = []) -> [StepLine] {
        let all = rows.indices.map(StepLine.step)
        guard rows.count > foldsAfter, runStatus != .completed,
            let focus = rows.firstIndex(where: { $0.status != .done && $0.status != .pinned && $0.status != .skipped })
        else { return all }
        var lines: [StepLine] = []
        let kept = 2
        if focus - kept >= kept, !unfolded.contains(0) {
            lines.append(.folded(0...(focus - kept - 1), finished: true))
            lines += (focus - kept..<focus).map(StepLine.step)
        } else {
            lines += (0..<focus).map(StepLine.step)
        }
        lines.append(.step(focus))
        let after = focus + 1
        let notReached = rows[after...].prefix { $0.status == .pending }.count
        if notReached > kept + 1, !unfolded.contains(after + kept) {
            lines += (after..<after + kept).map(StepLine.step)
            lines.append(.folded((after + kept)...(after + notReached - 1), finished: false))
            lines += (after + notReached..<rows.count).map(StepLine.step)
        } else {
            lines += (after..<rows.count).map(StepLine.step)
        }
        return lines
    }

    static let foldsAfter = 12

    /// The steps as one list, divided rather than boxed one by one.
    private var stepList: some View {
        let all = Self.rows(run, definition: definition)
        let limit = showsAllSteps ? nil : shownSteps.flatMap { all.count > $0 + 1 ? $0 : nil }
        let lines = limit.map { Array(all.indices.prefix($0)).map(StepLine.step) }
            ?? Self.lines(all, runStatus: run.status, unfolded: unfolded)
        return VStack(alignment: .leading, spacing: theme.space.s0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                if index > 0 { stepDivider }
                switch line {
                case .step(let i): nodeRow(all[i])
                case .folded(let range, let finished):
                    foldLine(
                        finished ? L("\(range.count) steps finished") : L("\(range.count) more steps didn't run"),
                        icon: finished ? "checkmark.circle" : "circle.dotted"
                    ) { unfolded.insert(range.lowerBound) }
                }
            }
            if limit != nil {
                stepDivider
                foldLine(L("Show all \(all.count) steps"), icon: nil) { showsAllSteps = true }
            }
        }
        .settingsChrome(.inset)
    }

    /// Between steps, starting under the names so the icons read as one column.
    private var stepDivider: some View {
        ThemeHairlineDivider(color: theme.border.subtle)
            .padding(.leading, Self.rowInset(theme) + theme.space.s16 + theme.space.s10)
    }

    private static func rowInset(_ theme: any ThemeProtocol) -> CGFloat { theme.space.s12 }

    private func foldLine(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(theme.motion.quick) { action() }
        } label: {
            HStack(spacing: theme.space.s10) {
                Group {
                    if let icon {
                        Image(systemName: icon).glyphSize(.caption, weight: .medium)
                    } else {
                        Color.clear
                    }
                }
                .foregroundColor(theme.text.tertiary)
                .frame(width: theme.space.s16, height: theme.space.s16)
                .accessibilityHidden(true)
                Text(verbatim: title)
                    .textStyle(.bodySmall)
                    .foregroundColor(theme.text.secondary)
                Spacer(minLength: theme.space.s8)
                Text("Show", bundle: .module)
                    .font(SettingsFont.footnote)
                    .foregroundColor(theme.text.link)
            }
            .padding(.horizontal, Self.rowInset(theme))
            .padding(.vertical, theme.space.s8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
    }

    /// The word under a step's name, where its icon doesn't already say
    /// it: nil once it's done, and for a reused step, whose chip does.
    static func stateNote(_ node: NodeRun, runStatus: WorkflowRunStatus? = nil) -> String? {
        if node.reusedFrom != nil { return nil }
        switch node.status {
        case .done, .pinned: return nil
        case .pending where runStatus?.isTerminal == true: return L("didn't run")
        default: return stateText(node.status)
        }
    }

    private func nodeRow(_ node: NodeRun) -> some View {
        let isOpen = expanded.contains(node.nodeID)
        let expandable = hasDetails(node)
        let note = Self.stateNote(node, runStatus: run.status)
        let retried = Self.retryText(node)
        return VStack(alignment: .leading, spacing: theme.space.s6) {
            Button {
                guard expandable else { return }
                if isOpen { expanded.remove(node.nodeID) } else { expanded.insert(node.nodeID) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s10) {
                    WorkflowStepStatusIcon(status: node.status)
                        .frame(width: theme.space.s16, height: theme.space.s16)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + theme.space.s4 }
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        Text(verbatim: definition?.node(node.nodeID)?.name ?? node.nodeID)
                            .foregroundColor(node.status == .skipped ? theme.text.tertiary : theme.text.primary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if note != nil || node.reusedFrom != nil || retried != nil {
                            FlowLayout(spacing: theme.space.s4) {
                                if let note {
                                    Text(verbatim: note)
                                        .textStyle(.caption)
                                        .foregroundColor(
                                            node.status == .failed
                                                ? theme.statusInk(.error) : theme.text.tertiary)
                                }
                                if node.reusedFrom != nil {
                                    StatusChip(
                                        L("Reused"), tone: .neutral, icon: "arrow.uturn.backward",
                                        help: L(
                                            "Not run again: the result of this step in the previous test, unchanged since."
                                        ))
                                }
                                if let retried {
                                    StatusChip(
                                        retried, tone: .warning, icon: "arrow.clockwise",
                                        help: L(
                                            "It took \(node.attempts) tries. Open the step to see why the earlier ones failed."
                                        ))
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let ms = node.durationMs {
                        Text(Self.duration(Double(ms) / 1000))
                            .font(SettingsFont.footnote)
                            .monospacedDigit()
                            .foregroundColor(theme.text.tertiary)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .glyphSize(.tiny, weight: .semibold)
                        .foregroundColor(theme.text.tertiary)
                        .rotationEffect(.degrees(isOpen ? 90 : 0))
                        .frame(width: theme.space.s12, height: theme.space.s16)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + theme.space.s4 }
                        .opacity(expandable ? 1 : 0)
                        .accessibilityHidden(!expandable)
                }
                .textStyle(.bodySmall)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expandable ? Text(isOpen ? "Hides the step's details" : "Shows the step's details", bundle: .module) : Text(verbatim: ""))

            Group {
                if !isOpen, node.status == .failed, let error = node.error, !error.isEmpty,
                    run.error?.nodeID != node.nodeID
                {
                    Text(verbatim: error)
                        .font(SettingsFont.footnote)
                        .foregroundColor(theme.statusInk(.error))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let agent = Self.agentStep(node, definition: definition) {
                    agentStepLine(agent, node: node)
                } else if node.status == .running, let progress = node.progress {
                    WorkflowNodeProgressLine(progress: progress)
                }
                if node.status == .running, let streamed = node.streamed, !streamed.isEmpty {
                    Text(verbatim: String(streamed.suffix(600)))
                        .font(SettingsFont.monoSmall)
                        .foregroundColor(theme.text.secondary)
                        .lineLimit(6)
                        .truncationMode(.head)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text("Model output so far", bundle: .module))
                }
                if isOpen {
                    details(node)
                        .padding(theme.space.s12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: theme.radius.small, style: .continuous)
                                .fill(theme.surface.canvas))
                        .overlay(
                            RoundedRectangle(cornerRadius: theme.radius.small, style: .continuous)
                                .strokeBorder(theme.border.subtle))
                        .padding(.top, theme.space.s4)
                }
            }
            .padding(.leading, theme.space.s16 + theme.space.s10)
        }
        .padding(.horizontal, Self.rowInset(theme))
        .padding(.vertical, theme.space.s10)
    }

    /// What an agent step's row says beyond its status.
    struct AgentStep: Equatable {
        var agent: String
        var isShared: Bool
        var sessionID: UUID?
        var needsInput: Bool
        var timeout: TimeInterval
    }

    static func agentStep(_ node: NodeRun, definition: WorkflowDefinition?) -> AgentStep? {
        guard let step = definition?.node(node.nodeID), case .agent(let spec)? = step.kind else { return nil }
        let output = node.output?.objectValue
        return AgentStep(
            agent: output?["agent"]?.stringValue ?? spec.agent, isShared: spec.workspace != nil,
            sessionID: output?["session_id"]?.stringValue.flatMap(UUID.init(uuidString:)),
            needsInput: output?["needs_input"] == .bool(true), timeout: step.timeout)
    }

    /// "Asking Research · 1m 4s of 10m 0s" while the step works.
    static func askingText(_ step: AgentStep, node: NodeRun, now: Date) -> String? {
        guard node.status == .running else { return nil }
        let asking = step.isShared ? L("Asking \(step.agent) on a teammate's Mac") : L("Asking \(step.agent)")
        guard let started = node.startedAt else { return asking }
        return "\(asking) · " + L("\(clock(now.timeIntervalSince(started))) of \(clock(step.timeout))")
    }

    /// "4s", "1m 4s": whole seconds, for a clock that ticks.
    static func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return whole < 60 ? "\(whole)s" : "\(whole / 60)m \(whole % 60)s"
    }

    @ViewBuilder
    private func agentStepLine(_ step: AgentStep, node: NodeRun) -> some View {
        if node.status == .running {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let text = Self.askingText(step, node: node, now: context.date) {
                    Text(verbatim: text)
                        .font(SettingsFont.footnote)
                        .monospacedDigit()
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if step.needsInput || step.sessionID != nil {
            FlowLayout(spacing: theme.space.s8) {
                if step.needsInput {
                    Text(verbatim: L("\(step.agent) needs more information"))
                        .font(SettingsFont.footnote)
                        .foregroundColor(theme.statusInk(.warning))
                }
                if let sessionID = step.sessionID {
                    Button {
                        TaskControl.openChat(sessionID, agentId: nil)
                    } label: {
                        Text("Open Conversation", bundle: .module)
                            .font(SettingsFont.footnote)
                            .foregroundColor(theme.text.link)
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                }
            }
        }
    }

    private func details(_ node: NodeRun) -> some View {
        let files = media(node)
        let showsRaw = files.isEmpty || rawShown.contains(node.nodeID)
        return VStack(alignment: .leading, spacing: theme.space.s8) {
            if node.model != nil || node.attempts > 1 || node.inputTokens != nil {
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    if let model = node.model { detailLine("Model", model) }
                    if node.attempts > 1 { detailLine("Attempts", "\(node.attempts)") }
                    if let tokens = node.inputTokens.map({ L("\($0) in / \(node.outputTokens ?? 0) out") }) {
                        detailLine("Tokens", tokens)
                    }
                }
            }
            if let error = node.error {
                Text(error)
                    .textStyle(.caption)
                    .foregroundColor(theme.statusInk(.error))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !files.isEmpty { WorkflowMediaGallery(files: files) }
            if showsRaw {
                if !Self.isEmpty(node.input), let input = node.input { jsonBlock(title: "Input", value: input) }
                if !Self.isEmpty(node.output), let output = node.output { jsonBlock(title: "Output", value: output) }
            }
            if !node.logs.isEmpty { listBlock(title: "Log", items: node.logs) }
            if !node.fetches.isEmpty { listBlock(title: "Requests", items: node.fetches) }
            if !node.toolCallRecords.isEmpty {
                toolCallsBlock(node.toolCallRecords)
            } else if !node.toolCalls.isEmpty {
                listBlock(title: "Tool calls", items: node.toolCalls)
            }
            if !files.isEmpty, !Self.isEmpty(node.input) || !Self.isEmpty(node.output) {
                Button {
                    if showsRaw { rawShown.remove(node.nodeID) } else { rawShown.insert(node.nodeID) }
                } label: {
                    Text(showsRaw ? "Hide input and output" : "Show input and output", bundle: .module)
                        .textStyle(.caption)
                        .foregroundColor(theme.text.link)
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
            }
        }
    }

    private func detailLine(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
            Text(label, bundle: .module)
                .foregroundColor(theme.text.tertiary)
            Text(verbatim: value)
                .foregroundColor(theme.text.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .textStyle(.caption)
    }

    private func jsonBlock(title: LocalizedStringKey, value: JSONValue) -> some View {
        WorkflowJSONBlock(title: title, value: value).equatable()
    }

    private func listBlock(title: LocalizedStringKey, items: [String]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            Text(title, bundle: .module)
                .textStyle(.footnote, weight: 600)
                .foregroundColor(theme.text.tertiary)
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Text(verbatim: String(item.prefix(Self.shortTextLimit)))
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.secondary)
                    .textSelection(.enabled)
                    .lineLimit(6)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func toolCallsBlock(_ records: [WorkflowToolCallRecord]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            Text("Tool calls", bundle: .module)
                .textStyle(.footnote, weight: 600)
                .foregroundColor(theme.text.tertiary)
            ForEach(Array(records.enumerated()), id: \.offset) { _, record in
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    HStack(spacing: theme.space.s6) {
                        Image(systemName: record.isError ? "xmark.circle" : "checkmark.circle")
                            .glyphSize(.micro)
                            .foregroundColor(
                                record.isError ? theme.statusInk(.error) : theme.statusInk(.success)
                            )
                        Text(record.name)
                            .font(SettingsFont.monoSmall)
                            .foregroundColor(theme.text.primary)
                        Spacer()
                        if let ms = record.durationMs {
                            Text(Self.duration(Double(ms) / 1000))
                                .textStyle(.footnote)
                                .foregroundColor(theme.text.tertiary)
                        }
                    }
                    toolText(record.arguments, color: theme.text.secondary)
                    if let result = record.resultPreview, !result.isEmpty {
                        toolText(result, color: record.isError ? theme.statusInk(.error) : theme.text.tertiary)
                    }
                }
                .padding(theme.space.s6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .settingsChrome(.code)
            }
        }
    }

    /// Six lines of a log entry or tool call never need more than this.
    private static var shortTextLimit: Int { 1_200 }

    private func toolText(_ text: String, color: Color) -> some View {
        Text(verbatim: String(text.prefix(Self.shortTextLimit)))
            .font(SettingsFont.monoSmall)
            .foregroundColor(color)
            .textSelection(.enabled)
            .lineLimit(6)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func color(_ status: WorkflowRunStatus) -> Color {
        WorkflowRunStyle.color(status, theme: theme)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        if seconds < 1 { return "\(Int(seconds * 1000)) ms" }
        if seconds < 60 { return String(format: "%.1f s", seconds) }
        return "\(Int(seconds) / 60)m \(Int(seconds) % 60)s"
    }
}

/// When a run started, how long it took, and its Insights link.
struct WorkflowRunTiming: View {
    let run: WorkflowRun

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: theme.space.s8) {
            Text(run.startedAt, style: .time)
            if let finished = run.finishedAt {
                Text(verbatim: WorkflowRunView.duration(finished.timeIntervalSince(run.startedAt)))
            }
            WorkflowInsightsLink(runID: run.id, refresh: run.finishedAt)
        }
        .textStyle(.caption)
        .foregroundColor(theme.text.tertiary)
    }
}

/// A run's output laid out by the workflow's output schema: one labeled
/// field per property, required properties first.
enum WorkflowOutputLayout {
    struct Field: Identifiable, Equatable {
        let key: String
        let label: String
        let text: String
        /// Nested objects and lists, drawn by `WorkflowValueView`; `text`
        /// is their JSON, for Copy.
        let isStructured: Bool
        var value: JSONValue = .null
        var id: String { key }
    }

    /// Nil when the output is not an object or the schema names no
    /// properties; the caller shows the raw JSON instead.
    static func fields(_ output: JSONValue, schema: JSONValue) -> [Field]? {
        guard case .object(let values) = output,
            case .object(let root) = schema,
            case .object(let properties)? = root["properties"], !properties.isEmpty
        else { return nil }
        var required: [String] = []
        if case .array(let list)? = root["required"] {
            required = list.compactMap { if case .string(let s) = $0 { s } else { nil } }
        }
        required = unique(required)
        let rest = properties.keys.filter { !required.contains($0) }.sorted()
        let extra = values.keys.filter { properties[$0] == nil }.sorted()
        return (required + rest + extra).compactMap { key in
            guard let value = values[key] else { return nil }
            var title: String?
            if case .object(let property)? = properties[key], case .string(let t)? = property["title"] {
                title = t
            }
            let (text, structured) = render(value)
            return Field(key: key, label: title ?? humanize(key), text: text, isStructured: structured, value: value)
        }
    }

    /// Output field labels in display order, before any run.
    static func labels(schema: JSONValue) -> [String] {
        guard case .object(let root) = schema, case .object(let properties)? = root["properties"] else { return [] }
        var required: [String] = []
        if case .array(let list)? = root["required"] {
            required = list.compactMap { if case .string(let s) = $0, properties[s] != nil { s } else { nil } }
        }
        required = unique(required)
        let rest = properties.keys.filter { !required.contains($0) }.sorted()
        return (required + rest).map { key in
            if case .object(let property)? = properties[key], case .string(let t)? = property["title"] { return t }
            return humanize(key)
        }
    }

    /// A schema can list a required key twice; fields are identified by key.
    private static func unique(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    static func humanize(_ key: String) -> String {
        let spaced = key.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    private static func render(_ value: JSONValue) -> (String, Bool) {
        switch value {
        case .string(let s): return (s, false)
        case .number(let n):
            return (n.rounded() == n && abs(n) < 1e15 ? String(Int64(n)) : String(n), false)
        case .bool(let b): return (b ? L("Yes") : L("No"), false)
        case .null: return ("—", false)
        case .array(let items) where items.allSatisfy(isScalar):
            return (items.map { "• " + render($0).0 }.joined(separator: "\n"), false)
        case .array(let items) where items.allSatisfy(isFlatObject):
            return (items.map { "• " + line($0) }.joined(separator: "\n"), true)
        case .array, .object: return (value.prettyJSONString, true)
        }
    }

    /// A flat object as one line: its non-empty values in key order, a
    /// timestamp as a date and time.
    private static func line(_ value: JSONValue) -> String {
        guard case .object(let fields) = value else { return render(value).0 }
        return fields.keys.sorted().compactMap { key -> String? in
            guard let field = fields[key] else { return nil }
            if case .string(let s) = field, let date = timestamp(s) {
                return date.formatted(date: .abbreviated, time: .shortened)
            }
            if case .bool = field { return nil }
            let text = render(field).0.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty || text == "—" ? nil : text
        }.joined(separator: " · ")
    }

    private static func timestamp(_ text: String) -> Date? {
        guard text.count >= 20, text.contains("T") else { return nil }
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    private static func isFlatObject(_ value: JSONValue) -> Bool {
        guard case .object(let fields) = value else { return false }
        return fields.values.allSatisfy(isScalar)
    }

    private static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .array, .object: return false
        default: return true
        }
    }
}

/// A step's input or output with its Copy button. Formatted once per
/// value: the run page redraws on every run update.
private struct WorkflowJSONBlock: View, Equatable {
    let title: LocalizedStringKey
    let value: JSONValue
    @Environment(\.theme) private var theme

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s4) {
            HStack {
                Text(title, bundle: .module)
                    .textStyle(.footnote, weight: 600)
                    .foregroundColor(theme.text.tertiary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value.prettyJSONString, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .glyphSize(.micro)
                        .foregroundColor(theme.text.tertiary)
                }
                .buttonStyle(.plain)
                .localizedHelp("Copy")
            }
            WorkflowJSONText(text: value.prettyJSONString, maxHeight: 220)
        }
    }
}

/// Pretty-printed JSON wrapped to the width it has, at its natural height
/// up to `maxHeight` and scrolling down past that. The height is measured,
/// with the line count as the first guess: a bare `ScrollView` with only a
/// height cap let long values draw over the rows below. Only the start of a
/// long value is laid out; laying out all of it stalls opening the step.
struct WorkflowJSONText: View {
    let text: String
    var maxHeight: CGFloat

    @State private var measured: CGFloat = 0
    @Environment(\.theme) private var theme

    static let shownLineLimit = 400
    static let shownCharacterLimit = 24_000

    /// The first `lines` lines or `characters` characters, whichever ends first.
    static func start(of text: String, lines: Int = shownLineLimit, characters: Int = shownCharacterLimit)
        -> (text: Substring, isCut: Bool)
    {
        var index = text.startIndex
        var count = 0
        var newlines = 0
        while index < text.endIndex {
            if count == characters { return (text[..<index], true) }
            if text[index].isNewline {
                newlines += 1
                if newlines == lines { return (text[..<index], true) }
            }
            index = text.index(after: index)
            count += 1
        }
        return (text[...], false)
    }

    private func height(lines: Int) -> CGFloat {
        guard measured == 0 else { return min(maxHeight, measured) }
        let lineHeight = NSLayoutManager().defaultLineHeight(for: theme.nsFont(.footnote, family: .code))
        return min(maxHeight, ceil(CGFloat(lines) * lineHeight))
    }

    var body: some View {
        let shown = Self.start(of: text, lines: Self.shownLineLimit, characters: Self.shownCharacterLimit)
        let overflows = measured > maxHeight
        VStack(alignment: .leading, spacing: theme.space.s4) {
            ScrollView(.vertical, showsIndicators: overflows) {
                lines(shown.text)
            }
            .scrollDisabled(!overflows)
            .frame(height: height(lines: shown.text.reduce(into: 1) { if $1.isNewline { $0 += 1 } }))
            .clipped()
            .onPreferenceChange(WorkflowJSONHeightKey.self) { measured = $0 }
            if shown.isCut {
                Text("Showing the start. It's too long to show in full.", bundle: .module)
                    .textStyle(.caption)
                    .foregroundColor(theme.text.tertiary)
            }
        }
    }

    private func lines(_ text: Substring) -> some View {
        Text(verbatim: String(text))
            .font(SettingsFont.monoSmall)
            .foregroundColor(theme.text.secondary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                GeometryReader { geo in
                    Color.clear.preference(key: WorkflowJSONHeightKey.self, value: geo.size.height)
                })
    }
}

private struct WorkflowJSONHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Opens Insights on a run's log row. Hidden until the run has one.
struct WorkflowInsightsLink: View {
    let runID: UUID
    /// Changes when the run may have written its row.
    var refresh: Date?

    @State private var available = false
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            if available {
                Button {
                    if InsightsService.shared.focus(workflowRunId: runID) {
                        AppDelegate.shared?.showManagementWindow(initialTab: .insights)
                    }
                } label: {
                    Image(systemName: "chart.bar.doc.horizontal")
                        .glyphSize(.footnote)
                        .foregroundColor(theme.text.tertiary)
                }
                .buttonStyle(.plain)
                .localizedHelp("View in Insights")
            }
        }
        .task(id: refresh) {
            available = InsightsService.shared.hasLog(workflowRunId: runID)
        }
    }
}

/// "Fix It" on a failed run: the Architect, starting from that run.
struct WorkflowFixButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text("Fix It", bundle: .module)
            } icon: {
                Image(systemName: "wand.and.stars")
            }
        }
        .buttonStyle(.settings(.secondary, size: .compact))
        .localizedHelp("Opens the workflow in an Architect chat that reads this run, fixes the failed step, and re-tests it.")
        .settingsLandingAnchor("workflows.runFix")
    }
}
