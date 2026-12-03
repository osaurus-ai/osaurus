//
//  ArchitectWidgetPreview.swift
//  osaurus
//
//  The Home widget in the Architect's preview. Before there is one, once a
//  try has passed, a quiet row offers it once; after the person asks, the
//  widget is drawn in the real frame with the real renderer, over the
//  block's sample or the last test, with its warnings in plain words.
//

import SwiftUI

/// "Show this on Home?", the only prompt for a widget.
struct ArchitectWidgetOffer: View {
    @Environment(\.theme) private var theme
    let onDismiss: () -> Void
    let onDesign: () -> Void

    /// Whether the row shows: a try passed, the person has not asked or
    /// said no, and there is no widget yet.
    static func shows(_ draft: WorkflowDraft, phase: ArchitectPreviewPhase) -> Bool {
        guard draft.definition.widget == nil, !draft.widgetRequested, !draft.widgetOfferDismissed else { return false }
        return phase == .worked || phase == .added || phase == .live
    }

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: "house")
                .glyphSize(.medium)
                .foregroundStyle(theme.text.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(verbatim: L("Show this on Home?"))
                    .textStyle(.label, weight: 600)
                    .foregroundStyle(theme.text.primary)
                Text(verbatim: L("A small view of the latest result, on your board."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SettingsButton(.secondary, L("Not now"), size: .compact, verbatim: true, action: onDismiss)
                .fixedSize()
            SettingsButton(.primary, L("Design a widget"), size: .compact, verbatim: true, action: onDesign)
                .fixedSize()
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.canvas)
        .accessibilityElement(children: .contain)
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
        case "ListItem": return L("row")
        case "List": return L("list")
        case "Table": return L("table")
        case "Chart": return L("chart")
        case "Stat": return L("number")
        case "Progress": return L("progress bar")
        case "Checklist": return L("checklist")
        case "KeyValues": return L("details")
        case "Image": return L("picture")
        case "Button": return L("button")
        case "Badge": return L("badge")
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
        }
    }

    /// The data the preview shows: the person's pick when it is there,
    /// else the last test once one passed, else the sample.
    static func shown(_ chosen: ArchitectWidgetData?, hasSample: Bool, hasLastTest: Bool) -> ArchitectWidgetData? {
        if let chosen, chosen == .sample ? hasSample : hasLastTest { return chosen }
        if hasLastTest { return .lastTest }
        return hasSample ? .sample : nil
    }
}

/// "On your Home": the widget as it will look on the board.
struct ArchitectWidgetPreview: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var model = HomeWidgetModel.shared
    let draft: WorkflowDraft
    /// The latest test that passed.
    let lastTest: WorkflowRun?
    var onSend: ((String) -> Void)?
    var onRemove: () -> Void

    @State private var size: WorkflowWidget.Size?
    @State private var chosen: ArchitectWidgetData?
    @State private var showsNote = false
    @State private var confirmsRemove = false
    /// What the person typed into the preview's inputs; not kept.
    @State private var typed: [String: JSONValue] = [:]

    private var widget: WorkflowWidget? { draft.definition.widget }

    var body: some View {
        if let widget {
            let shownSize = size.flatMap { widget.sizes.contains($0) ? $0 : nil } ?? widget.initialSize
            let data = ArchitectWidgetWords.shown(
                chosen, hasSample: widget.sample != nil, hasLastTest: lastTest?.output != nil)
            let warnings = WidgetValidator.issues(widget, definition: draft.definition).map(ArchitectWidgetWords.sentence)
            VStack(alignment: .leading, spacing: theme.space.s12) {
                controls(widget, size: shownSize, data: data)
                stage(widget, size: shownSize, data: data)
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
                    Text(verbatim: L("Updates as the Architect works."))
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.tertiary)
                    Spacer(minLength: theme.space.s8)
                    SettingsButton(.destructive, L("Remove widget"), size: .compact, verbatim: true) {
                        confirmsRemove = true
                    }
                    .fixedSize()
                }
            }
            .padding(theme.space.s16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .settingsChrome(.canvas)
            .accessibilityElement(children: .contain)
            .onChange(of: lastTest?.id) { _, _ in chosen = nil }
            .confirmationDialog(
                Text(verbatim: L("Remove the widget?")), isPresented: $confirmsRemove
            ) {
                Button(L("Remove widget"), role: .destructive, action: onRemove)
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(verbatim: L("The workflow stays as it is. You can ask the Architect for a widget again."))
            }
        }
    }

    private func controls(_ widget: WorkflowWidget, size: WorkflowWidget.Size, data: ArchitectWidgetData?) -> some View {
        HStack(spacing: theme.space.s8) {
            Text(verbatim: L("On your Home"))
                .textStyle(.label, weight: 600)
                .foregroundStyle(theme.text.primary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: theme.space.s8)
            if widget.sizes.count > 1 {
                AssignedBaseSegmentedPicker(
                    selection: Binding(get: { size }, set: { self.size = $0 }),
                    options: widget.sizes.map { .init($0, $0 == .small ? L("Small") : L("Wide"), verbatim: true) },
                    size: .compact)
                    .fixedSize()
            }
            if let data, widget.sample != nil, lastTest?.output != nil {
                AssignedBaseSegmentedPicker(
                    selection: Binding(get: { data }, set: { chosen = $0 }),
                    options: [
                        .init(ArchitectWidgetData.sample, L("Sample"), verbatim: true),
                        .init(ArchitectWidgetData.lastTest, L("Last test"), verbatim: true),
                    ],
                    size: .compact)
                    .fixedSize()
            }
        }
    }

    private func stage(_ widget: WorkflowWidget, size: WorkflowWidget.Size, data: ArchitectWidgetData?) -> some View {
        frame(widget, size: size, data: data)
            .frame(width: size == .small ? 320 : nil)
            .frame(maxWidth: .infinity)
            .padding(theme.space.s20)
            .settingsChrome(.inset)
    }

    private func frame(_ widget: WorkflowWidget, size: WorkflowWidget.Size, data: ArchitectWidgetData?) -> some View {
        let title = widget.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = draft.name.isEmpty ? L("Untitled workflow") : draft.name
        let shownTitle = title.isEmpty ? name : title
        return TimelineView(.everyMinute) { context in
            VStack(alignment: .leading, spacing: theme.space.s12) {
                WidgetFrameHeader(
                    title: shownTitle,
                    source: HomeWidgetWords.source(
                        title: shownTitle, workflowName: name,
                        agentName: HomeWidgetWords.agentName(draft.definition, name: HomeWidgetWords.liveAgentName)),
                    status: status(data, now: context.date), workflowName: name,
                    onTitle: noteInstead, onRun: noteInstead)
                content(widget, size: size, data: data, now: context.date)
            }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .settingsChrome(.card)
    }

    @ViewBuilder
    private func content(_ widget: WorkflowWidget, size: WorkflowWidget.Size, data: ArchitectWidgetData?, now: Date)
        -> some View
    {
        if !model.isDrawable(widget) {
            Text(verbatim: L("Part of the widget could not be read."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
        } else if data != nil || widget.kind == .form {
            let form = WidgetForm.values(widget, typed: typed)
            let values: JSONValue =
                switch data {
                case .lastTest?: WidgetDataModel.make(run: lastTest, form: form)
                case .sample?: WidgetDataModel.sample(widget, form: form)
                case nil: WidgetDataModel.make(run: nil, form: form)
                }
            WidgetCappedContent(size: size, onOpenResult: noteInstead) {
                WidgetRenderer(
                    context: WidgetContext(
                        widget: widget, perform: { _ in noteInstead() }, locateFile: { _ in nil }, form: form,
                        setForm: { name, value in typed[name] = value }),
                    resolver: WidgetResolver(data: values, now: now), size: size)
            }
        } else {
            Text(verbatim: L("Try it to see the widget with real data."))
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func status(_ data: ArchitectWidgetData?, now: Date) -> String {
        switch data {
        case .lastTest?:
            let at = lastTest?.finishedAt ?? lastTest?.startedAt ?? now
            let formatter = RelativeDateTimeFormatter()
            formatter.dateTimeStyle = .named
            return L("Last test, \(formatter.localizedString(for: min(at, now), relativeTo: now))")
        case .sample?:
            return L("Sample")
        case nil:
            return L("Not run yet")
        }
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
                    onSend(L("Please fix the Home widget: \(warning)"))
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
