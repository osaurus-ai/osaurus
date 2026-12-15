//
//  WidgetInputsPopover.swift
//  osaurus
//
//  The inputs one placed widget runs with and shows runs of: NVDA on one
//  stock widget, TSLA on another. Opened by Add when the workflow takes
//  inputs, and by Edit Inputs on a widget. A field left empty matches any
//  value. Only fields a widget may keep are offered (`WidgetParameters`).
//

import SwiftUI

struct WidgetInputsPopover: View {
    @Environment(\.theme) private var theme
    let title: String
    let inputSchema: JSONValue
    let confirmLabel: String
    /// Saves the cleaned inputs; returns why it could not, or nil when done.
    let onSave: ([String: JSONValue]) -> String?
    let onCancel: () -> Void

    private let fields: [DialogField]
    /// The keys the widget scoped on before, so a switch it held stays held.
    private let kept: Set<String>
    @State private var values: [String: JSONValue]
    @State private var problem: String?
    @State private var formHeight: CGFloat = 0

    static let width: CGFloat = 340
    /// Taller forms scroll, so the title and buttons stay on screen.
    static let maxFormHeight: CGFloat = 360

    init(
        title: String, inputSchema: JSONValue, initial: [String: JSONValue], confirmLabel: String,
        onSave: @escaping ([String: JSONValue]) -> String?, onCancel: @escaping () -> Void
    ) {
        self.title = title
        self.inputSchema = inputSchema
        self.confirmLabel = confirmLabel
        self.onSave = onSave
        self.onCancel = onCancel
        let fields = WidgetParameters.fields(inputSchema).map { field in
            var field = field
            field.required = false
            field.defaultValue = nil
            return field
        }
        self.fields = fields
        kept = Set(initial.keys)
        _values = State(initialValue: WorkflowFormFields.initialValues(fields, prefill: initial))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s12) {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text(verbatim: title)
                    .textStyle(.heading)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(2)
                Text(verbatim: L("This widget runs with these and shows only runs made with them. Leave one empty to match any value."))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                WorkflowFormView(fields: fields, values: $values, onSubmit: save)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { formHeight = $0 }
            }
            .frame(height: min(formHeight, Self.maxFormHeight))
            .scrollBounceBehavior(.basedOnSize)
            if let problem {
                HStack(alignment: .top, spacing: theme.space.s6) {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(theme.statusInk(.warning))
                        .accessibilityHidden(true)
                    Text(verbatim: problem)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: theme.space.s8) {
                Spacer(minLength: theme.space.s8)
                SettingsButton(.secondary, L("Cancel"), size: .compact, verbatim: true, action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .fixedSize()
                SettingsButton(.primary, confirmLabel, size: .compact, verbatim: true, action: save)
                    .keyboardShortcut(.defaultAction)
                    .fixedSize()
            }
        }
        .padding(theme.space.s16)
        .frame(width: Self.width, alignment: .leading)
        .onChange(of: values) { problem = nil }
    }

    private func save() {
        problem = onSave(WidgetParameters.cleaned(values, inputSchema: inputSchema, kept: kept))
    }
}
