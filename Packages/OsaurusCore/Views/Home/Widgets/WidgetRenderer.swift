//
//  WidgetRenderer.swift
//  osaurus
//
//  Draws a widget's components from its block and the data model. Every
//  component reads the theme's roles; a widget cannot pick colors, fonts
//  or sizes. A value that does not resolve draws as nothing, never as a
//  path. Widget text is the workflow's, so it is shown as written and
//  never passed through the catalog.
//

import AppKit
import SwiftUI

/// What every component in one widget shares.
struct WidgetContext {
    let widget: WorkflowWidget
    let byID: [String: WidgetComponent]
    /// Carries out an action the person clicked.
    let perform: (WidgetAction) -> Void
    /// A path in the data as a file the widget may draw, else nil.
    let locateFile: (String) -> URL?
    /// `/form`, as `WidgetForm.values` gives it.
    let form: [String: JSONValue]
    /// Keeps what the person set in an input; nil leaves inputs read-only.
    let setForm: ((String, JSONValue) -> Void)?

    init(
        widget: WorkflowWidget, perform: @escaping (WidgetAction) -> Void, locateFile: @escaping (String) -> URL?,
        form: [String: JSONValue] = [:], setForm: ((String, JSONValue) -> Void)? = nil
    ) {
        self.widget = widget
        var byID: [String: WidgetComponent] = [:]
        for component in widget.components where byID[component.id] == nil { byID[component.id] = component }
        self.byID = byID
        self.perform = perform
        self.locateFile = locateFile
        self.form = form
        self.setForm = setForm
    }

    /// Runs the widget's own run button, as Return in a text field does.
    func submit(_ resolver: WidgetResolver) {
        guard let button = WidgetForm.runButton(widget),
            let action = WidgetAction.resolve(button["action"], resolver: resolver)
        else { return }
        perform(action)
    }
}

/// The widget at `size`, from its root.
struct WidgetRenderer: View {
    let context: WidgetContext
    let resolver: WidgetResolver
    let size: WorkflowWidget.Size

    var body: some View {
        if let root = context.widget.rootID(for: size) {
            WidgetNode(id: root, resolver: resolver, context: context, depth: 1)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}

/// One component and, through it, its children.
struct WidgetNode: View {
    let id: String
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    var body: some View {
        if depth <= WorkflowWidget.maximumDepth, let component = context.byID[id] {
            content(component)
        }
    }

    @ViewBuilder
    private func content(_ c: WidgetComponent) -> some View {
        switch c.component {
        case "Column", "Row", "Grid": WidgetLayoutView(component: c, resolver: resolver, context: context, depth: depth)
        case "Group": WidgetGroupView(component: c, resolver: resolver, context: context, depth: depth)
        case "Divider": Divider()
        case "Text": WidgetTextView(component: c, resolver: resolver)
        case "Markdown": WidgetMarkdownView(text: resolver.text(c["text"]), maxLines: c.int("max_lines"))
        case "Badge": WidgetBadge(text: resolver.text(c["text"]), tone: c.string("tone"))
        case "Icon": WidgetIconView(name: c.string("name"), tone: c.string("tone"))
        case "Stat": WidgetStatView(component: c, resolver: resolver)
        case "KeyValues": WidgetKeyValuesView(component: c, resolver: resolver)
        case "List": WidgetListView(component: c, resolver: resolver, context: context, depth: depth)
        case "ListItem": WidgetListItemView(component: c, resolver: resolver, context: context)
        case "Table": WidgetTableView(component: c, resolver: resolver, context: context)
        case "Chart": WidgetChartView(component: c, resolver: resolver)
        case "Progress": WidgetProgressView(component: c, resolver: resolver)
        case "Checklist": WidgetChecklistView(component: c, resolver: resolver, context: context)
        case "Image": WidgetImageView(component: c, resolver: resolver, context: context)
        case "Button": WidgetButtonView(component: c, resolver: resolver, context: context)
        case "TextField": WidgetTextFieldView(component: c, resolver: resolver, context: context)
        case "Choice": WidgetChoiceView(component: c, resolver: resolver, context: context)
        case "Toggle": WidgetToggleView(component: c, resolver: resolver, context: context)
        default: EmptyView()
        }
    }
}

// MARK: - Tokens

enum WidgetTone {
    static func kind(_ tone: String?) -> ThemeStatusKind? {
        switch tone {
        case "good": return .success
        case "caution": return .warning
        case "bad": return .error
        case "info": return .info
        default: return nil
        }
    }

    static func chip(_ tone: String?) -> StatusChip.Tone { StatusChip.Tone(kind(tone)) }

    static func ink(_ tone: String?, theme: any ThemeProtocol, fallback: Color) -> Color {
        kind(tone).map { theme.statusInk($0) } ?? fallback
    }
}

extension ThemeProtocol {
    func widgetGap(_ name: String?, default fallback: String = "medium") -> CGFloat {
        switch name ?? fallback {
        case "none": return space.s0
        case "small": return space.s4
        case "large": return space.s16
        default: return space.s8
        }
    }
}

/// Rows past a list's or table's maximum.
struct WidgetMoreLink: View {
    let hidden: Int
    let context: WidgetContext

    var body: some View {
        if hidden > 0 {
            WorkflowTextLink(title: L("\(hidden) more")) { context.perform(.openResult) }
        }
    }
}

/// The line a list or table bound to nothing shows.
struct WidgetEmptyText: View {
    @Environment(\.theme) private var theme
    let text: String?

    var body: some View {
        if let text, !text.isEmpty {
            Text(verbatim: text)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A clickable row: a list item or table row with an action.
struct WidgetRowButton<Label: View>: View {
    let action: WidgetAction?
    let perform: (WidgetAction) -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        if let action {
            Button { perform(action) } label: {
                label().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(verbatim: action.accessibilityHint))
        } else {
            label()
        }
    }
}

// MARK: - Layout

struct WidgetLayoutView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    /// Each child with the resolver it reads: a fixed list shares this
    /// one, a template reads each item.
    private var children: [(key: String, id: String, resolver: WidgetResolver)] {
        switch component.children {
        case .ids(let ids)?:
            return ids.prefix(WorkflowWidget.maximumRows).enumerated().map { ("\($0.offset)", $0.element, resolver) }
        case .template(let path, let child)?:
            let items = resolver.array(atPath: path) ?? []
            return items.prefix(WorkflowWidget.maximumRows).enumerated().map {
                ("\($0.offset)", child, resolver.reading($0.element))
            }
        case nil:
            return []
        }
    }

    var body: some View {
        let children = children
        switch component.component {
        case "Row":
            HStack(alignment: verticalAlignment, spacing: theme.widgetGap(component.string("gap"), default: "small")) {
                if ["center", "end"].contains(component.string("justify")) { Spacer(minLength: theme.space.s0) }
                ForEach(Array(children.enumerated()), id: \.element.key) { index, child in
                    if index > 0, component.string("justify") == "between" { Spacer(minLength: theme.space.s0) }
                    node(child)
                }
                if ["start", "center", nil].contains(component.string("justify")) { Spacer(minLength: theme.space.s0) }
            }
        case "Grid":
            let columns = max(1, min(4, component.int("columns") ?? 2))
            let rows = stride(from: 0, to: children.count, by: columns).map { Array(children[$0..<min($0 + columns, children.count)]) }
            Grid(
                alignment: .topLeading, horizontalSpacing: theme.widgetGap(component.string("gap")),
                verticalSpacing: theme.widgetGap(component.string("gap"))
            ) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(row, id: \.key) { child in
                            node(child).frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        if row.count < columns {
                            ForEach(row.count..<columns, id: \.self) { _ in Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                        }
                    }
                }
            }
        default:
            VStack(alignment: horizontalAlignment, spacing: theme.widgetGap(component.string("gap"))) {
                ForEach(children, id: \.key) { child in
                    if component.string("align") == "stretch" {
                        node(child).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        node(child)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: frameAlignment)
        }
    }

    private func node(_ child: (key: String, id: String, resolver: WidgetResolver)) -> WidgetNode {
        WidgetNode(id: child.id, resolver: child.resolver, context: context, depth: depth + 1)
    }

    private var horizontalAlignment: HorizontalAlignment {
        switch component.string("align") {
        case "center": return .center
        case "end": return .trailing
        default: return .leading
        }
    }

    private var frameAlignment: Alignment {
        switch component.string("align") {
        case "center": return .top
        case "end": return .topTrailing
        default: return .topLeading
        }
    }

    private var verticalAlignment: VerticalAlignment {
        switch component.string("align") {
        case "start": return .top
        case "end": return .bottom
        case "center": return .center
        default: return .firstTextBaseline
        }
    }
}

struct WidgetGroupView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            let title = resolver.text(component["title"])
            if !title.isEmpty {
                Text(verbatim: title)
                    .textStyle(.labelEmphasis)
                    .foregroundStyle(theme.text.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            if let child = component.string("child") {
                WidgetNode(id: child, resolver: resolver, context: context, depth: depth + 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Text

struct WidgetTextView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    var body: some View {
        let text = resolver.text(component["text"])
        if !text.isEmpty {
            Text(verbatim: text)
                .textStyle(role, weight: component.string("variant") == "title" ? 600 : nil)
                .foregroundStyle(WidgetTone.ink(component.string("tone"), theme: theme, fallback: color))
                .lineLimit(component.int("max_lines"))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(component.string("variant") == "title" ? .isHeader : [])
        }
    }

    private var role: ThemeTextStyleRole {
        switch component.string("variant") {
        case "title": return .body
        case "value": return .title
        case "caption": return .caption
        case "label": return .labelEmphasis
        default: return .body
        }
    }

    private var color: Color {
        switch component.string("variant") {
        case "caption", "label": return theme.text.secondary
        default: return theme.text.primary
        }
    }
}

/// Bold, italic, inline code and lists. Links show as text.
enum WidgetMarkdown {
    enum Block: Equatable {
        case paragraph(String)
        case bullet(String)
        case numbered(String, String)
    }

    static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var paragraph: [String] = []
        func flush() {
            if !paragraph.isEmpty { out.append(.paragraph(paragraph.joined(separator: " "))) }
            paragraph = []
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                flush()
            } else if let rest = bulletBody(line) {
                flush()
                out.append(.bullet(rest))
            } else if let (marker, rest) = numbered(line) {
                flush()
                out.append(.numbered(marker, rest))
            } else {
                paragraph.append(line.hasPrefix("#") ? String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces) : line)
            }
        }
        flush()
        return out
    }

    private static func bulletBody(_ line: String) -> String? {
        for marker in ["- ", "* ", "• "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        return nil
    }

    private static func numbered(_ line: String) -> (String, String)? {
        let digits = line.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3 else { return nil }
        let rest = line.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return (digits + ".", String(rest.dropFirst(2)))
    }

    /// One line's inline formatting, with links turned into plain text.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var parsed = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in parsed.runs where run.link != nil { parsed[run.range].link = nil }
        return parsed
    }
}

struct WidgetMarkdownView: View {
    @Environment(\.theme) private var theme
    let text: String
    let maxLines: Int?

    var body: some View {
        let blocks = Array(WidgetMarkdown.blocks(text).prefix(maxLines ?? 40))
        VStack(alignment: .leading, spacing: theme.space.s4) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let line):
                    styled(Text(WidgetMarkdown.inline(line)))
                case .bullet(let line):
                    item("•", line)
                case .numbered(let marker, let line):
                    item(marker, line)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(_ marker: String, _ line: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
            Text(verbatim: marker)
                .textStyle(.body)
                .foregroundStyle(theme.text.secondary)
                .accessibilityHidden(true)
            styled(Text(WidgetMarkdown.inline(line)))
        }
    }

    private func styled(_ text: Text) -> some View {
        text.textStyle(.body)
            .foregroundStyle(theme.text.primary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WidgetBadge: View {
    let text: String
    let tone: String?

    var body: some View {
        if !text.isEmpty { StatusChip(text, tone: WidgetTone.chip(tone)) }
    }
}

struct WidgetIconView: View {
    @Environment(\.theme) private var theme
    let name: String?
    let tone: String?

    var body: some View {
        if let name, WidgetCatalog.icons.contains(name) {
            Image(systemName: name)
                .glyphSize(.body, weight: .medium)
                .foregroundStyle(WidgetTone.ink(tone, theme: theme, fallback: theme.text.secondary))
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Data

struct WidgetStatView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    var body: some View {
        let value = resolver.text(component["value"])
        let label = resolver.text(component["label"])
        let detail = resolver.text(component["detail"])
        VStack(alignment: .leading, spacing: theme.space.s2) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                Text(verbatim: value.isEmpty ? "–" : value)
                    .textStyle(.title, monospacedDigit: true, weight: 600)
                    .foregroundStyle(WidgetTone.ink(component.string("tone"), theme: theme, fallback: theme.text.primary))
                if !label.isEmpty {
                    Text(verbatim: label)
                        .textStyle(.body)
                        .foregroundStyle(theme.text.secondary)
                }
                if let trend {
                    StatusChip(trend.word, tone: WidgetTone.chip(component.string("tone")), icon: trend.icon)
                }
            }
            if !detail.isEmpty {
                Text(verbatim: detail)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var trend: (word: String, icon: String)? {
        let raw = component["trend"]
        let word = raw?.stringValue.flatMap { ["up", "down", "flat"].contains($0) ? $0 : nil } ?? resolver.text(raw)
        switch word {
        case "up": return (L("Up"), "arrow.up.right")
        case "down": return (L("Down"), "arrow.down.right")
        case "flat": return (L("No change"), "arrow.right")
        default: return nil
        }
    }
}

struct WidgetKeyValuesView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    private var pairs: [(label: String, value: String)] {
        switch component["items"] {
        case .array(let list)?:
            return list.prefix(20).compactMap { item in
                guard case .object(let o) = item else { return nil }
                return (resolver.text(o["label"]), resolver.text(o["value"]))
            }
        case .object(let o)?:
            let rows = o["path"]?.stringValue.flatMap(resolver.array(atPath:)) ?? []
            return rows.prefix(20).map { row in
                let item = resolver.reading(row)
                return (item.text(o["label"]), item.text(o["value"]))
            }
        default:
            return []
        }
    }

    var body: some View {
        let pairs = pairs.filter { !$0.value.isEmpty }
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: theme.space.s16, verticalSpacing: theme.space.s6) {
            ForEach(Array(pairs.enumerated()), id: \.offset) { _, pair in
                GridRow {
                    Text(verbatim: pair.label)
                        .textStyle(.caption)
                        .foregroundStyle(theme.text.secondary)
                    Text(verbatim: pair.value)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

struct WidgetListView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    var body: some View {
        if case .template(let path, let child)? = component.children {
            let items = resolver.array(atPath: path) ?? []
            let limit = min(component.int("max_items") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
            if items.isEmpty {
                WidgetEmptyText(text: component.string("empty_text"))
            } else {
                VStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, item in
                        Divider()
                        WidgetNode(id: child, resolver: resolver.reading(item), context: context, depth: depth + 1)
                            .padding(.vertical, theme.space.s8)
                    }
                    WidgetMoreLink(hidden: items.count - limit, context: context)
                        .padding(.top, theme.space.s4)
                }
            }
        }
    }
}

struct WidgetListItemView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let title = resolver.text(component["title"])
        let subtitle = resolver.text(component["subtitle"])
        let trailing = resolver.text(component["trailing"])
        WidgetRowButton(action: WidgetAction.resolve(component["action"], resolver: resolver), perform: context.perform) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s12) {
                leading
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(verbatim: title)
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.secondary)
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let badge = component["badge"]?.objectValue {
                    WidgetBadge(text: resolver.text(badge["text"]), tone: badge["tone"]?.stringValue)
                }
                if !trailing.isEmpty {
                    Text(verbatim: trailing)
                        .textStyle(.caption, monospacedDigit: true)
                        .foregroundStyle(theme.text.secondary)
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var leading: some View {
        if let icon = component["leading"]?.objectValue?["icon"]?.stringValue {
            WidgetIconView(name: icon, tone: nil)
        } else {
            let text = resolver.text(component["leading"])
            if !text.isEmpty {
                Text(verbatim: text)
                    .textStyle(.caption, monospacedDigit: true)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
                    .frame(minWidth: theme.space.s48, alignment: .leading)
            }
        }
    }
}

struct WidgetTableView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    private struct Column {
        let title: String
        let value: JSONValue?
        let trailing: Bool
    }

    private var columns: [Column] {
        (component["columns"]?.arrayValue ?? []).prefix(6).compactMap { column in
            guard case .object(let o) = column else { return nil }
            return Column(
                title: o["title"]?.stringValue ?? "", value: o["value"], trailing: o["align"]?.stringValue == "end")
        }
    }

    var body: some View {
        let rows = component.string("rows").flatMap(resolver.array(atPath:)) ?? []
        let limit = min(component.int("max_rows") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
        let columns = columns
        if rows.isEmpty {
            WidgetEmptyText(text: component.string("empty_text"))
        } else {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Grid(alignment: .leading, horizontalSpacing: theme.space.s16, verticalSpacing: theme.space.s8) {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                            Text(verbatim: column.title)
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                                .gridColumnAlignment(column.trailing ? .trailing : .leading)
                        }
                    }
                    .accessibilityAddTraits(.isHeader)
                    ForEach(Array(rows.prefix(limit).enumerated()), id: \.offset) { _, row in
                        Divider().gridCellUnsizedAxes(.horizontal)
                        let item = resolver.reading(row)
                        let action = WidgetAction.resolve(component["row_action"], resolver: item)
                        GridRow {
                            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                                WidgetRowButton(action: action, perform: context.perform) {
                                    Text(verbatim: item.text(column.value))
                                        .textStyle(.body)
                                        .foregroundStyle(theme.text.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                WidgetMoreLink(hidden: rows.count - limit, context: context)
            }
        }
    }
}

struct WidgetProgressView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    var body: some View {
        let value = resolver.number(component["value"])
        let total = resolver.number(component["total"])
        let label = resolver.text(component["label"])
        let fraction: Double? = value.map { v in
            guard let total else { return min(max(v > 1 ? v / 100 : v, 0), 1) }
            return total > 0 ? min(max(v / total, 0), 1) : 0
        }
        VStack(alignment: .leading, spacing: theme.space.s6) {
            HStack(alignment: .firstTextBaseline) {
                if !label.isEmpty {
                    Text(verbatim: label).textStyle(.body).foregroundStyle(theme.text.primary)
                }
                Spacer(minLength: theme.space.s8)
                if let value, let total {
                    Text(verbatim: L("\(resolver.display(.number(value))) of \(resolver.display(.number(total)))"))
                        .textStyle(.body, monospacedDigit: true, weight: 600)
                        .foregroundStyle(theme.text.primary)
                } else if let fraction {
                    Text(verbatim: fraction.formatted(.percent.precision(.fractionLength(0))))
                        .textStyle(.body, monospacedDigit: true, weight: 600)
                        .foregroundStyle(theme.text.primary)
                }
            }
            SettingsProgressBar(value: fraction ?? 0, tint: theme.dataInk(.blue))
        }
        .accessibilityElement(children: .combine)
    }
}

struct WidgetChecklistView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let items = component.string("items").flatMap(resolver.array(atPath:)) ?? []
        let limit = min(component.int("max_items") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
        if items.isEmpty {
            WidgetEmptyText(text: component.string("empty_text"))
        } else {
            VStack(alignment: .leading, spacing: theme.space.s6) {
                ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, row in
                    let item = resolver.reading(row)
                    let title = component.string("title").map { item.text(.object(["@path": .string($0)])) } ?? ""
                    let done = component.string("done").flatMap { item.lookup($0) } == .bool(true)
                    HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                        Image(systemName: done ? "checkmark.square.fill" : "square")
                            .glyphSize(.body, weight: .medium)
                            .foregroundStyle(done ? theme.statusInk(.success) : theme.text.tertiary)
                        Text(verbatim: title)
                            .strikethrough(done)
                            .textStyle(.body)
                            .foregroundStyle(done ? theme.text.secondary : theme.text.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: done ? L("\(title), done") : L("\(title), not done")))
                }
                WidgetMoreLink(hidden: items.count - limit, context: context)
            }
        }
    }
}

// MARK: - Media

struct WidgetImageView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext
    @State private var image: NSImage?

    private var url: URL? {
        let path = resolver.text(component["file"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !path.contains("://") else { return nil }
        return context.locateFile(path)
    }

    var body: some View {
        let url = url
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: component.string("fit") == "fit" ? .fit : .fill)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(aspect, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium))
        .accessibilityLabel(Text(verbatim: url?.lastPathComponent ?? ""))
        .task(id: url) {
            guard let url else {
                image = nil
                return
            }
            image = await Task.detached(priority: .utility) { NSImage(contentsOf: url) }.value
        }
    }

    private var aspect: CGFloat? {
        switch component.string("aspect") {
        case "square": return 1
        case "tall": return 3.0 / 4.0
        case "original": return image.map { $0.size.height > 0 ? $0.size.width / $0.size.height : 16.0 / 9.0 }
        default: return 16.0 / 9.0
        }
    }
}

// MARK: - Input

struct WidgetButtonView: View {
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let title = resolver.text(component["label"])
        if !title.isEmpty, let action = WidgetAction.resolve(component["action"], resolver: resolver) {
            SettingsButton(role, title, size: .compact, verbatim: true) { context.perform(action) }
                .fixedSize()
        }
    }

    private var role: SettingsButtonRole {
        switch component.string("variant") {
        case "primary": return .primary
        case "plain": return .tertiary
        default: return .secondary
        }
    }
}

// MARK: - Inputs

/// An input's label, above it.
private struct WidgetInputLabel: View {
    @Environment(\.theme) private var theme
    let text: String

    var body: some View {
        if !text.isEmpty {
            Text(verbatim: text)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
                .lineLimit(1)
        }
    }
}

/// A line of text kept in `/form/<name>`. Return runs the widget's run
/// button.
struct WidgetTextFieldView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        if let name = component.string("name") {
            let label = resolver.text(component["label"])
            VStack(alignment: .leading, spacing: theme.space.s4) {
                WidgetInputLabel(text: label)
                SettingsTextField(
                    placeholder: resolver.text(component["placeholder"]),
                    text: Binding(
                        get: { context.form[name]?.stringValue ?? "" },
                        set: { context.setForm?(name, .string($0)) }),
                    onSubmit: { context.submit(resolver) })
                .accessibilityLabel(Text(verbatim: label))
            }
            .disabled(context.setForm == nil)
        }
    }
}

/// One of a few options kept in `/form/<name>`: segmented for up to
/// three, a menu past that.
struct WidgetChoiceView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    private var options: [(label: String, value: JSONValue)] {
        (component["options"]?.arrayValue ?? []).compactMap { option in
            guard let o = option.objectValue, let label = o["label"]?.stringValue, let value = o["value"] else { return nil }
            return (label, value)
        }
    }

    var body: some View {
        let options = options
        if let name = component.string("name"), !options.isEmpty {
            let label = resolver.text(component["label"])
            let selection = Binding<Int>(
                get: { options.firstIndex { $0.value == context.form[name] } ?? 0 },
                set: { index in if options.indices.contains(index) { context.setForm?(name, options[index].value) } })
            let pickerOptions = options.enumerated().map {
                SettingsPickerRow<Int>.Option($0.offset, $0.element.label, verbatim: true)
            }
            VStack(alignment: .leading, spacing: theme.space.s4) {
                WidgetInputLabel(text: label)
                Group {
                    if options.count <= 3 {
                        AssignedBaseSegmentedPicker(selection: selection, options: pickerOptions, size: .compact)
                    } else {
                        SettingsMenuPicker(selection: selection, options: pickerOptions)
                    }
                }
                .fixedSize()
                .accessibilityLabel(Text(verbatim: label))
            }
            .disabled(context.setForm == nil)
        }
    }
}

/// On or off, kept in `/form/<name>`.
struct WidgetToggleView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        if let name = component.string("name") {
            let label = resolver.text(component["label"])
            HStack(spacing: theme.space.s8) {
                Text(verbatim: label)
                    .textStyle(.body)
                    .foregroundStyle(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: theme.space.s8)
                Toggle(
                    isOn: Binding(
                        get: { context.form[name]?.boolValue ?? false },
                        set: { context.setForm?(name, .bool($0)) })
                ) {
                    Text(verbatim: label)
                }
                .settingsSwitch()
            }
            .disabled(context.setForm == nil)
        }
    }
}
