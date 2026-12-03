//
//  WidgetFrame.swift
//  osaurus
//
//  The frame Osaurus draws around every widget on Home: the title (opens
//  the workflow), where it comes from, how it last went, and Run. Inside,
//  the widget drawn from its latest good run, or what the state calls for
//  instead: never sample data. Content taller than the size allows is cut,
//  with a link to the full result.
//

import AppKit
import SwiftUI

enum HomeWidgetLayout {
    /// The tallest a widget's content grows before it is cut.
    static func contentCap(_ size: WorkflowWidget.Size) -> CGFloat {
        switch size {
        case .small: return 240
        case .wide: return 280
        }
    }
}

struct WidgetFrame: View {
    @Environment(\.theme) private var theme
    let workflow: InstalledWorkflow
    let size: WorkflowWidget.Size
    let windowState: ChatWindowState
    @ObservedObject private var model = HomeWidgetModel.shared
    @ObservedObject private var live = WorkflowLiveRuns.shared
    @ObservedObject private var forms = HomeWidgetFormStore.shared

    @State private var pendingURL: URL?

    init(workflow: InstalledWorkflow, size: WorkflowWidget.Size, windowState: ChatWindowState) {
        self.workflow = workflow
        self.size = size
        self.windowState = windowState
    }

    private var widget: WorkflowWidget? {
        workflow.definition.widget.flatMap { model.isDrawable($0) ? $0 : nil }
    }

    private var title: String {
        let title = widget?.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty ? workflow.name : title
    }

    var body: some View {
        let state = model.state(for: workflow, live: live)
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: theme.space.s12) {
                header(state, now: context.date)
                content(state, now: context.date)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .confirmationDialog(
            Text(verbatim: L("Open \(pendingURL?.host ?? "")?")),
            isPresented: Binding(get: { pendingURL != nil }, set: { if !$0 { pendingURL = nil } })
        ) {
            Button(L("Open in Browser")) {
                if let url = pendingURL { WidgetActionPerformer.perform(.openURL(url), target(state)) }
                pendingURL = nil
            }
            Button(L("Cancel"), role: .cancel) { pendingURL = nil }
        } message: {
            Text(verbatim: pendingURL?.absoluteString ?? "")
        }
    }

    // MARK: Header

    private func header(_ state: HomeWidgetState, now: Date) -> some View {
        WidgetFrameHeader(
            title: title, source: source, status: HomeWidgetWords.status(state, now: now),
            workflowName: workflow.name, isRunning: state.isRunning,
            onTitle: { windowState.selectWorkflowsPage(.workflow(workflow.id)) },
            onRun: { run(from: state, now: now) })
    }

    /// Run in the header: the widget's own run button when it has one, so
    /// it passes what the person typed, else what Run does everywhere.
    private func run(from state: HomeWidgetState, now: Date) {
        if let widget, let button = WidgetForm.runButton(widget),
            let action = WidgetAction.resolve(button["action"], resolver: resolver(widget, run: state.shown, now: now))
        {
            open(action, run: state.shown)
        } else {
            HomeWidgetRunner.run(workflow, in: windowState)
        }
    }

    /// A widget with its own inputs shows them before it has a result.
    private var hasInputs: Bool { widget?.kind == .form }

    private var source: String {
        HomeWidgetWords.source(
            title: title, workflowName: workflow.name,
            agentName: HomeWidgetWords.agentName(workflow.definition, name: HomeWidgetWords.liveAgentName))
    }

    // MARK: Body

    @ViewBuilder
    private func content(_ state: HomeWidgetState, now: Date) -> some View {
        switch state {
        case .needsSetup:
            needsSetup
        case .notRunYet:
            if hasInputs { result(nil, now: now) } else { notRunYet(showsRun: true) }
        case .running(_, let shown):
            if shown != nil || hasInputs { result(shown, now: now) } else { notRunYet(showsRun: false) }
        case .upToDate(let run):
            result(run, now: now)
        case .failed(let run, let lastGood):
            failure(run, lastGood: lastGood, now: now)
            if lastGood != nil || hasInputs { result(lastGood, now: now) }
        }
    }

    private var accessWords: String? {
        let names = WorkflowShareSummary.accessNames(workflow.template)
        return names.isEmpty ? nil : ListFormatter.localizedString(byJoining: names)
    }

    private var needsSetup: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(
                verbatim: accessWords.map { L("\(workflow.name) needs access to \($0) before it can run.") }
                    ?? L("\(workflow.name) needs setup before it can run.")
            )
            .textStyle(.body)
            .foregroundStyle(theme.text.primary)
            .fixedSize(horizontal: false, vertical: true)
            SettingsButton(.primary, L("Finish setup"), size: .compact, verbatim: true) {
                HomeWidgetRunner.run(workflow, in: windowState)
            }
            .fixedSize()
        }
    }

    private func notRunYet(showsRun: Bool) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            if let summary = workflow.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .textStyle(.body)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let accessWords {
                Text(verbatim: L("Reads \(accessWords)"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
            }
            if showsRun {
                SettingsButton(.primary, L("Run now"), size: .compact, verbatim: true) {
                    HomeWidgetRunner.run(workflow, in: windowState)
                }
                .fixedSize()
            }
        }
    }

    private func failure(_ run: WorkflowRun, lastGood: WorkflowRun?, now: Date) -> some View {
        let explanation = WorkflowFailureSentence.explain(run, definition: workflow.definition)
        let day = WorkflowRunWords.day(run.finishedAt ?? run.startedAt, now: now)
        var line = AttributedString(L("Could not run \(day)."))
        line.inlinePresentationIntent = .stronglyEmphasized
        line += AttributedString(" " + explanation.sentence)
        if let lastGood {
            let shown = WorkflowRunWords.day(lastGood.finishedAt ?? lastGood.startedAt, now: now)
            line += AttributedString(" " + L("Showing the result from \(shown)."))
        }
        return HStack(alignment: .center, spacing: theme.space.s12) {
            Text(line)
                .textStyle(.caption)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let remedy = explanation.remedy {
                SettingsButton(.primary, remedy.title, size: .compact, verbatim: true) { perform(remedy) }
                    .fixedSize()
            } else {
                SettingsButton(.secondary, L("See what happened"), size: .compact, verbatim: true) {
                    windowState.showWorkflowRun(workflowID: workflow.id, runID: run.id, agentId: windowState.agentId)
                }
                .fixedSize()
            }
        }
        .padding(theme.space.s12)
        .settingsChrome(.status(.warning))
    }

    private func perform(_ remedy: WorkflowActivityRemedy) {
        switch remedy {
        case .fix(let fix): fix.perform(over: NSApp.keyWindow)
        case .signInAgain:
            ManagementStateManager.shared.pendingSetupSubject = .workflow(.setup(workflow))
            windowState.showWorkflowsHome()
        }
    }

    // MARK: Result

    /// The widget over `run`; nil only for a widget with inputs that has
    /// no result yet.
    private func result(_ run: WorkflowRun?, now: Date) -> some View {
        WidgetCappedContent(size: size, onOpenResult: { open(.openResult, run: run) }) {
            resultContent(run, now: now)
        }
    }

    private func resolver(_ widget: WorkflowWidget, run: WorkflowRun?, now: Date) -> WidgetResolver {
        let data = WidgetDataModel.make(
            run: run, history: model.history(for: workflow.id, count: widget.historyCount, after: run),
            form: forms.values(for: workflow.id, widget: widget))
        return WidgetResolver(data: data, now: now)
    }

    @ViewBuilder
    private func resultContent(_ run: WorkflowRun?, now: Date) -> some View {
        if widget != nil, let run, !model.fits(run, schema: workflow.definition.outputSchema) {
            earlierResult(run)
        } else if let widget {
            WidgetRenderer(
                context: WidgetContext(
                    widget: widget, perform: { open($0, run: run) },
                    locateFile: { [folders = WidgetFileAccess.folders(of: workflow)] path in
                        WidgetFileAccess.locate(path, run: run, folders: folders)
                    },
                    form: forms.values(for: workflow.id, widget: widget),
                    setForm: { [id = workflow.id] name, value in HomeWidgetFormStore.shared.set(value, name: name, for: id) }),
                resolver: resolver(widget, run: run, now: now), size: widget.sizes.contains(size) ? size : widget.initialSize)
        } else if let run {
            WidgetDefaultCard(
                shape: WidgetDefaultShape.make(run.output, schema: workflow.definition.outputSchema), size: size,
                onOpenResult: { open(.openResult, run: run) })
        }
    }

    /// A result made before the workflow's output changed shape.
    private func earlierResult(_ run: WorkflowRun) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            Text(verbatim: L("This result is from an earlier version of \(workflow.name). Run it again to fill the widget."))
                .textStyle(.body)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: theme.space.s12) {
                SettingsButton(.primary, L("Run now"), size: .compact, verbatim: true) {
                    HomeWidgetRunner.run(workflow, in: windowState)
                }
                .fixedSize()
                WorkflowTextLink(title: L("Open result")) { open(.openResult, run: run) }
            }
        }
    }

    private func open(_ action: WidgetAction, run: WorkflowRun?) {
        if case .openURL(let url) = action {
            pendingURL = url
            return
        }
        WidgetActionPerformer.perform(action, WidgetActionPerformer.Target(workflow: workflow, run: run, windowState: windowState))
    }

    private func target(_ state: HomeWidgetState) -> WidgetActionPerformer.Target {
        WidgetActionPerformer.Target(workflow: workflow, run: state.shown, windowState: windowState)
    }
}

/// The frame's top line: the title (a button), where it comes from, how
/// it last went, and Run.
struct WidgetFrameHeader: View {
    @Environment(\.theme) private var theme
    let title: String
    let source: String
    let status: String
    let workflowName: String
    var isRunning = false
    let onTitle: () -> Void
    let onRun: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: theme.space.s8) {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Button(action: onTitle) {
                    Text(verbatim: title)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHint(Text(verbatim: L("Opens the workflow")))
                Text(verbatim: source)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: theme.space.s8)
            Text(verbatim: status)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(1)
                .padding(.top, theme.space.s2)
            SettingsIconButton(
                "arrow.clockwise", isLoading: isRunning, help: L("Run \(workflowName) now"), size: .compact, action: onRun)
            .accessibilityLabel(Text(verbatim: L("Run \(workflowName) now")))
        }
    }
}

/// A widget's content cut at the size's height, with a link to the full
/// result when it was cut.
struct WidgetCappedContent<Content: View>: View {
    @Environment(\.theme) private var theme
    let size: WorkflowWidget.Size
    let onOpenResult: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var naturalHeight: CGFloat = 0

    var body: some View {
        let cap = HomeWidgetLayout.contentCap(size)
        VStack(alignment: .leading, spacing: theme.space.s8) {
            content()
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { naturalHeight = $0 }
                .frame(maxHeight: cap, alignment: .top)
                .clipped()
            if naturalHeight > cap + 1 {
                WorkflowTextLink(title: L("Open result"), action: onOpenResult)
            }
        }
    }
}

/// A teammate's workflow on the board. It runs on their Mac and its
/// results stay with the run that asked, so the card says what it does and
/// where it runs, with no run button.
struct HostedWidgetFrame: View {
    @Environment(\.theme) private var theme
    let link: HostedWorkflowLink
    let windowState: ChatWindowState

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Button { windowState.showWorkflowsHome() } label: {
                    Text(verbatim: link.name)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                .accessibilityHint(Text(verbatim: L("Opens Workflows")))
                Text(verbatim: L("From \(link.agentName)"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
            }
            if let summary = link.summary, !summary.isEmpty {
                Text(verbatim: summary)
                    .textStyle(.body)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: L("Runs on \(link.hostLabel)."))
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: link.name))
    }
}
