//
//  ArchitectWidgetPreview.swift
//  osaurus
//
//  The Home widgets in the Architect's preview. Before there is one, once
//  a try has passed, a quiet row offers it once; after the person asks,
//  each widget is drawn in the Home frame with the real renderer, over its
//  sample or the last test, with its warnings in plain words.
//

import SwiftUI

/// "Put it on Home", the one prompt for a widget: under the result in the
/// preview, in the save card, and in the chat.
struct ArchitectWidgetOffer: View {
    @Environment(\.theme) private var theme
    var name = ""
    var chrome: SettingsChrome = .canvas
    var detail = ArchitectWidgetOffer.defaultDetail
    let onDismiss: () -> Void
    let onDesign: () -> Void

    /// Whether the offer shows: a try passed, the person has not asked or
    /// said no, and there is no widget yet.
    static func shows(_ draft: WorkflowDraft, phase: ArchitectPreviewPhase) -> Bool {
        guard draft.definition.widgets.isEmpty, !draft.widgetRequested, !draft.widgetOfferDismissed else { return false }
        return phase == .worked || phase == .added || phase == .live
    }

    /// Design a Widget, wherever it is pressed: records the ask so every
    /// copy of the offer goes away, then asks the Architect.
    static func design(_ draftID: UUID, onSend: (String) -> Void) {
        WorkflowDraftStore.shared.requestWidget(draftID)
        let definition = WorkflowDraftStore.shared.draft(id: draftID)?.definition ?? WorkflowDefinition()
        onSend(ArchitectLauncher.designWidgetBrief(definition))
    }

    static func title(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Put it on Home") : L("Put \(trimmed) on Home")
    }

    static let defaultDetail = L("A widget shows its latest result on your Home, so you see it without opening it.")

    var body: some View {
        // Side by side when the words fit on their lines; else the buttons
        // go under them.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: theme.space.s12) {
                words.fixedSize()
                Spacer(minLength: theme.space.s8)
                buttons
            }
            VStack(alignment: .leading, spacing: theme.space.s12) {
                words.frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: theme.space.s8) {
                    Spacer(minLength: theme.space.s0)
                    buttons
                }
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(chrome)
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            LibraryIcon(symbol: "square.grid.2x2", tint: theme.statusInk(.info), size: theme.space.s32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: Self.title(name))
                    .textStyle(.label, weight: 600)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: detail)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: theme.space.s8) {
            SettingsButton(.tertiary, L("Not Now"), size: .compact, verbatim: true, action: onDismiss)
                .fixedSize()
            SettingsButton(.primary, L("Design a Widget"), icon: "sparkles", size: .compact, verbatim: true, action: onDesign)
                .fixedSize()
        }
    }
}

/// What the preview's data control can show.
enum ArchitectWidgetData: String, Hashable {
    case sample, lastTest
}

enum ArchitectWidgetWords {
    /// What the component is, in the person's words.
    static func noun(_ componentType: String) -> String {
        switch componentType {
        case "Item": return L("row")
        case "List": return L("list")
        case "Table": return L("table")
        case "Chart": return L("chart")
        case "Stat": return L("number")
        case "Progress": return L("progress bar")
        case "Timeline": return L("timeline")
        case "KeyValue": return L("details")
        case "Image": return L("picture")
        case "Button", "Link": return L("button")
        case "Tag": return L("tag")
        default: return L("text")
        }
    }

    /// A widget warning as the preview lists it.
    static func sentence(_ issue: WidgetIssue) -> String {
        switch issue.kind {
        case .missingField(let type, _, let field):
            return L("The \(noun(type)) reads \"\(field)\", which the workflow does not return.")
        case .wrongType(let type, let path):
            return L("The \(noun(type)) reads \"\(path)\", which holds the wrong kind of value.")
        case .runInput(let name):
            return L("A button passes \"\(name)\", which the workflow does not take.")
        case .sample:
            return L("The sample does not match what the workflow returns.")
        case .shape:
            return L("Part of the widget could not be read.")
        case .lint:
            return issue.message
        }
    }

    /// The draft's latest test that passed.
    @MainActor
    static func lastPassingTest(_ draft: WorkflowDraft) -> WorkflowRun? {
        draft.testRunIDs.reversed().lazy.compactMap { WorkflowRunStore.shared.run(id: $0) }.first { $0.status == .completed }
    }

    /// The data the preview shows: the last test once one passed, else
    /// the sample.
    static func shown(hasSample: Bool, hasLastTest: Bool) -> ArchitectWidgetData? {
        if hasLastTest { return .lastTest }
        return hasSample ? .sample : nil
    }
}

/// "On your Home": one widget as it will look on the board.
struct ArchitectWidgetPreview: View {
    @Environment(\.theme) private var theme
    let draft: WorkflowDraft
    let widget: WorkflowWidget
    /// The latest test that passed.
    let lastTest: WorkflowRun?
    var onSend: ((String) -> Void)?
    /// Half or Full, saved as an edit to the draft.
    var onSize: (WorkflowWidget.Size) -> Void
    var onRemove: () -> Void

    @State private var showsNote = false
    @State private var confirmsRemove = false

    var body: some View {
        let data = ArchitectWidgetWords.shown(hasSample: widget.sample != nil, hasLastTest: lastTest?.output != nil)
        let warnings = WidgetValidator.issues(widget, definition: draft.definition).map(ArchitectWidgetWords.sentence)
        VStack(alignment: .leading, spacing: theme.space.s12) {
            controls(data: data)
            stage(data: data)
            if showsNote {
                Text(verbatim: L("Works once the workflow is on your Home."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .transition(.opacity)
            }
            ForEach(Array(Set(warnings)).sorted(), id: \.self) { warning in
                warningRow(warning)
            }
            HStack(spacing: theme.space.s8) {
                Text(verbatim: data == .lastTest ? L("Drawn from your last test.") : L("Updates as the Architect works."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
                Spacer(minLength: theme.space.s8)
                SettingsButton(.tertiary, L("Remove Widget"), size: .compact, verbatim: true) {
                    confirmsRemove = true
                }
                .fixedSize()
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.canvas)
        .accessibilityElement(children: .contain)
        .confirmationDialog(
            Text(verbatim: L("Remove the widget?")), isPresented: $confirmsRemove
        ) {
            Button(L("Remove Widget"), role: .destructive, action: onRemove)
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(verbatim: L("The workflow stays as it is. You can ask the Architect for a widget again."))
        }
    }

    private func controls(data: ArchitectWidgetData?) -> some View {
        HStack(spacing: theme.space.s8) {
            Text(verbatim: data == .lastTest ? L("How it looks on Home") : L("On your Home"))
                .textStyle(.label, weight: 600)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: theme.space.s8)
            AssignedBaseSegmentedPicker(
                selection: Binding(get: { widget.size }, set: { onSize($0) }),
                options: [.init(.half, L("Half"), verbatim: true), .init(.full, L("Full"), verbatim: true)],
                size: .compact
            )
            .fixedSize()
            .accessibilityLabel(Text(verbatim: L("Size")))
        }
    }

    private func stage(data: ArchitectWidgetData?) -> some View {
        WidgetPreviewCard(
            widget: widget, workflowName: draft.name, lastTest: lastTest, data: data,
            inputSchema: draft.definition.inputSchema, onAct: noteInstead
        )
        .frame(width: widget.size == .half ? 340 : nil)
        .frame(maxWidth: .infinity)
        .padding(theme.space.s20)
        .settingsChrome(.inset)
    }

    private func warningRow(_ warning: String) -> some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: "exclamationmark.triangle")
                .glyphSize(.caption)
                .foregroundStyle(theme.statusInk(.warning))
                .accessibilityHidden(true)
            Text(verbatim: warning)
                .textStyle(.caption)
                .foregroundStyle(theme.text.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onSend {
                SettingsButton(.secondary, L("Ask the Architect to fix it"), size: .compact, verbatim: true) {
                    onSend(L("Please fix the Home widget \(widget.title): \(warning)"))
                }
                .fixedSize()
            }
        }
        .padding(theme.space.s12)
        .settingsChrome(.status(.warning))
        .accessibilityElement(children: .combine)
    }

    /// Buttons in the preview do not act; they say when they will.
    private func noteInstead() {
        withAnimation { showsNote = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { withAnimation { showsNote = false } }
    }
}

/// One widget in the Home frame, over its last passing test or its sample:
/// the Architect's preview, the save card, and the chat's widget card.
struct WidgetPreviewCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var model = HomeWidgetModel.shared
    let widget: WorkflowWidget
    let workflowName: String
    let lastTest: WorkflowRun?
    let data: ArchitectWidgetData?
    var inputSchema: JSONValue = .object([:])
    /// What its buttons and links do instead of acting.
    var onAct: () -> Void = {}

    /// The data a draft's widget is drawn over, with the test it came from.
    static func source(_ draft: WorkflowDraft, widget: WorkflowWidget) -> (WorkflowRun?, ArchitectWidgetData?) {
        let lastTest = ArchitectWidgetWords.lastPassingTest(draft)
        return (lastTest, ArchitectWidgetWords.shown(hasSample: widget.sample != nil, hasLastTest: lastTest?.output != nil))
    }

    var body: some View {
        let title = widget.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = workflowName.isEmpty ? L("Untitled workflow") : workflowName
        let shownTitle = title.isEmpty ? name : title
        TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: theme.space.s12) {
                HStack(spacing: theme.space.s8) {
                    if let icon = widget.icon, WidgetCatalog.icons.contains(icon) {
                        Image(systemName: icon)
                            .glyphSize(.label, weight: .medium)
                            .foregroundStyle(theme.text.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: shownTitle)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    Spacer(minLength: theme.space.s8)
                    if data == .sample { StatusChip(L("Sample"), tone: .info) }
                }
                content(now: context.date)
                HStack {
                    Text(verbatim: status(now: context.date))
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                    Spacer(minLength: theme.space.s8)
                    SettingsIconButton("arrow.clockwise", help: L("Run \(name) now"), size: .compact, action: onAct)
                }
            }
        }
        .environment(\.widgetSize, widget.size)
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
    }

    @ViewBuilder
    private func content(now: Date) -> some View {
        if !model.isDrawable(widget) {
            Text(verbatim: L("Part of the widget could not be read."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
        } else if data != nil || widget.kind == .capture || widget.kind == .quickAction {
            let output: JSONValue? =
                switch data {
                case .lastTest?: lastTest?.output
                case .sample?: widget.sample
                case nil: nil
                }
            WidgetCappedContent(size: widget.size, onOpenResult: onAct) {
                WidgetRenderer(
                    context: WidgetContext(
                        widget: widget, perform: { _ in onAct() }, locateFile: { _ in nil },
                        inputSchema: inputSchema, isPreview: true),
                    resolver: WidgetResolver(output: output, runs: [], now: now))
            }
        } else {
            Text(verbatim: L("Try it to see the widget with real data."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func status(now: Date) -> String {
        switch data {
        case .lastTest?:
            let at = lastTest?.finishedAt ?? lastTest?.startedAt ?? now
            return HomeWidgetWords.updated(min(at, now), now: now)
        case .sample?:
            return L("Sample data")
        case nil:
            return L("Not run yet")
        }
    }
}
