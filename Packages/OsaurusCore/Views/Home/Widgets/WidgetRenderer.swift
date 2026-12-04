//
//  WidgetRenderer.swift
//  osaurus
//
//  Draws a widget's components from the run's output. Every component
//  reads the theme's roles; a widget cannot pick colors, fonts or sizes.
//  A value that does not resolve draws as nothing, never as a path, `null`
//  or JSON. Widget text is the workflow's, so it is shown as written and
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
    /// A path in the output as a file the widget may draw, else nil.
    let locateFile: (String) -> URL?
    /// The workflow's input schema, which gives a run field its label and
    /// options.
    let inputSchema: JSONValue?
    /// A preview of data no run made, so its files are names, not files.
    let isPreview: Bool
    /// The form a `run` button with fields opens beside itself, given the
    /// action's input, its fields, and how to close it. Nil sends the
    /// action to `perform` instead.
    var runForm: ((_ input: [String: JSONValue], _ fields: [WidgetRunField], _ close: @escaping () -> Void) -> AnyView)?

    init(
        widget: WorkflowWidget, perform: @escaping (WidgetAction) -> Void, locateFile: @escaping (String) -> URL?,
        inputSchema: JSONValue? = nil, isPreview: Bool = false
    ) {
        self.widget = widget
        var byID: [String: WidgetComponent] = [:]
        for component in widget.components where byID[component.id] == nil { byID[component.id] = component }
        self.byID = byID
        self.perform = perform
        self.locateFile = locateFile
        self.inputSchema = inputSchema
        self.isPreview = isPreview
    }

    func withRunForm(
        _ form: @escaping (_ input: [String: JSONValue], _ fields: [WidgetRunField], _ close: @escaping () -> Void) -> AnyView
    ) -> WidgetContext {
        var copy = self
        copy.runForm = form
        return copy
    }

    func action(_ value: JSONValue?, _ resolver: WidgetResolver) -> WidgetAction? {
        WidgetAction.resolve(value, resolver: resolver, inputSchema: inputSchema)
    }
}

/// The widget, from its root.
struct WidgetRenderer: View {
    let context: WidgetContext
    let resolver: WidgetResolver

    var body: some View {
        WidgetNode(id: WorkflowWidget.rootID, resolver: resolver, context: context, depth: 1)
            .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// One component and, through it, its children. A component whose
/// `visible` resolves false is left out.
struct WidgetNode: View {
    let id: String
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    var body: some View {
        if depth <= WorkflowWidget.maximumDepth, let component = context.byID[id],
            resolver.isVisible(component["visible"])
        {
            content(component)
        }
    }

    @ViewBuilder
    private func content(_ c: WidgetComponent) -> some View {
        switch c.component {
        case "Column", "Row", "Grid": WidgetLayoutView(component: c, resolver: resolver, context: context, depth: depth)
        case "Section": WidgetSectionView(component: c, resolver: resolver, context: context, depth: depth)
        case "Divider": Divider()
        case "Text": WidgetTextView(component: c, resolver: resolver)
        case "Markdown": WidgetMarkdownView(text: resolver.text(c["text"]), maxLines: c.int("max_lines"))
        case "Tag": WidgetTag(text: resolver.text(c["text"]), tone: c.string("tone"))
        case "Icon": WidgetIconView(name: c.string("name"), tone: c.string("tone"))
        case "Stat": WidgetStatView(component: c, resolver: resolver)
        case "KeyValue": WidgetKeyValueView(component: c, resolver: resolver)
        case "List": WidgetListView(component: c, resolver: resolver, context: context, depth: depth)
        case "Item": WidgetItemView(component: c, resolver: resolver, context: context)
        case "Table": WidgetTableView(component: c, resolver: resolver, context: context)
        case "Chart": WidgetChartView(component: c, resolver: resolver)
        case "Progress": WidgetProgressView(component: c, resolver: resolver)
        case "Timeline": WidgetTimelineView(component: c, resolver: resolver, context: context)
        case "Avatar": WidgetAvatarView(agent: c.string("agent"), name: resolver.text(c["name"]))
        case "Image": WidgetImageView(component: c, resolver: resolver, context: context)
        case "FileChip": WidgetFileChipView(component: c, resolver: resolver, context: context)
        case "Button": WidgetButtonView(component: c, resolver: resolver, context: context)
        case "Link": WidgetLinkView(component: c, resolver: resolver, context: context)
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

/// Rows past a list's or table's limit; opens the run.
struct WidgetMoreLink: View {
    let hidden: Int
    let context: WidgetContext

    var body: some View {
        if hidden > 0 {
            WorkflowTextLink(title: L("\(hidden) more")) { context.perform(.openRun) }
        }
    }
}

/// The line a list or table with no rows shows.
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

/// A clickable row: an item or table row with an action.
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

/// Each child with the resolver it reads: a fixed list shares the
/// parent's, a repeat reads each item.
enum WidgetChildList {
    static func make(_ children: WidgetChildren?, resolver: WidgetResolver, limit: Int = WorkflowWidget.maximumRows)
        -> [(key: String, id: String, resolver: WidgetResolver)]
    {
        switch children {
        case .ids(let ids)?:
            return ids.prefix(limit).enumerated().map { ("\($0.offset)", $0.element, resolver) }
        case .template(let path, let child)?:
            let items = resolver.array(atPath: path) ?? []
            return items.prefix(limit).enumerated().map { ("\($0.offset)", child, resolver.reading($0.element)) }
        case nil:
            return []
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

    var body: some View {
        let children = WidgetChildList.make(component.children, resolver: resolver)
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

/// A heading over its children.
struct WidgetSectionView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext
    let depth: Int

    var body: some View {
        let children = WidgetChildList.make(component.children, resolver: resolver)
        VStack(alignment: .leading, spacing: theme.space.s6) {
            let heading = resolver.text(component["heading"])
            if !heading.isEmpty {
                Text(verbatim: heading)
                    .textStyle(.labelEmphasis)
                    .foregroundStyle(theme.text.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .widgetLabel(component["heading"])
            }
            ForEach(children, id: \.key) { child in
                WidgetNode(id: child.id, resolver: child.resolver, context: context, depth: depth + 1)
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
        let style = component.string("style")
        if !text.isEmpty {
            Text(verbatim: text)
                .textStyle(role, weight: style == "title" ? 600 : nil)
                .foregroundStyle(WidgetTone.ink(component.string("tone"), theme: theme, fallback: color))
                .lineLimit(component.int("max_lines"))
                .fixedSize(horizontal: false, vertical: true)
                .help(component.int("max_lines") == nil ? "" : text)
                .accessibilityAddTraits(style == "title" ? .isHeader : [])
                .widgetLabel(component["text"])
        }
    }

    private var role: ThemeTextStyleRole {
        switch component.string("style") {
        case "title": return .subheading
        case "caption": return .caption
        case "mono": return .code
        default: return .body
        }
    }

    private var color: Color {
        component.string("style") == "caption" ? theme.text.secondary : theme.text.primary
    }
}

/// Headings, bold, italic, inline code, lists and links.
enum WidgetMarkdown {
    enum Block: Equatable {
        case heading(String)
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
            } else if line.hasPrefix("#") {
                flush()
                out.append(.heading(String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)))
            } else if let rest = bulletBody(line) {
                flush()
                out.append(.bullet(rest))
            } else if let (marker, rest) = numbered(line) {
                flush()
                out.append(.numbered(marker, rest))
            } else {
                paragraph.append(line)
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

    /// One line's inline formatting. Only `https` links stay links; any
    /// other link is plain text.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard var parsed = try? AttributedString(markdown: text, options: options) else { return AttributedString(text) }
        for run in parsed.runs {
            guard let link = run.link else { continue }
            if WidgetAction.httpsURL(link.absoluteString) == nil { parsed[run.range].link = nil }
        }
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
                case .heading(let line):
                    Text(WidgetMarkdown.inline(line))
                        .textStyle(.body, weight: 600)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                case .paragraph(let line):
                    styled(Text(WidgetMarkdown.inline(line)))
                case .bullet(let line):
                    item("•", line)
                case .numbered(let marker, let line):
                    item(marker, line)
                }
            }
        }
        .tint(theme.text.link)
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

/// A short label with a tone; the tone always comes with its text.
struct WidgetTag: View {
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

/// An agent's avatar, or the initials of a name.
struct WidgetAvatarView: View {
    @Environment(\.theme) private var theme
    let agent: String?
    let name: String

    var body: some View {
        let resolved = agent.flatMap { WorkflowStepAgent.resolve($0, in: AgentManager.shared.agents) }
        let shown = resolved?.displayName ?? (name.isEmpty ? (agent ?? "") : name)
        if !shown.isEmpty {
            AgentAvatarView(
                mascotId: resolved?.avatar, name: shown, tint: theme.dataInk(seed: resolved?.name ?? shown),
                diameter: theme.space.s24, customImageURL: resolved?.customAvatarURL, monogramFontSize: 11,
                borderWidth: 0
            )
            .accessibilityLabel(Text(verbatim: shown))
        }
    }
}

// MARK: - Data

/// How a Stat shows its value and change.
enum WidgetStatFormat {
    /// The value in `format`: number, compact, percent or currency. Text
    /// is shown as written.
    static func value(_ value: JSONValue?, format: String?, currency: String?, resolver: WidgetResolver) -> String {
        guard case .number(let n)? = value, n.isFinite else { return resolver.display(value) }
        switch format {
        case "compact": return resolver.formatNumber(n, style: "compact", digits: nil)
        case "percent": return resolver.formatNumber(n, style: "percent", digits: nil)
        case "currency": return resolver.formatCurrency(n, code: currency)
        default: return resolver.formatNumber(n)
        }
    }

    /// A number change, signed: `+1.2`, `−3`. With a percent stat, as a
    /// percent. Text is shown as written.
    static func change(_ value: JSONValue?, format: String?, resolver: WidgetResolver) -> String {
        guard case .number(let n)? = value, n.isFinite else { return resolver.display(value) }
        let locale = resolver.style.locale
        if format == "percent" {
            return n.formatted(.percent.precision(.fractionLength(0...1)).sign(strategy: .always(includingZero: false)).locale(locale))
        }
        return n.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always(includingZero: false)).locale(locale))
    }

    enum Direction: Equatable { case up, down, flat }

    /// `direction` when it names one, else the sign of `change`.
    static func direction(_ direction: JSONValue?, change: JSONValue?, resolver: WidgetResolver) -> Direction? {
        switch resolver.text(direction).lowercased() {
        case "up": return .up
        case "down": return .down
        case "flat": return .flat
        default: break
        }
        switch change {
        case .number(let n)?:
            return n > 0 ? .up : n < 0 ? .down : .flat
        case .string(let s)?:
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("+") || trimmed.hasPrefix("▲") { return .up }
            if trimmed.hasPrefix("-") || trimmed.hasPrefix("−") || trimmed.hasPrefix("▼") { return .down }
            if let n = Double(trimmed.filter { $0.isNumber || $0 == "." }), n == 0 { return .flat }
            return nil
        default:
            return nil
        }
    }
}

struct WidgetStatView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    var body: some View {
        let format = component.string("format")
        let value = WidgetStatFormat.value(
            resolver.resolve(component["value"]), format: format, currency: resolver.text(component["currency"]).nilIfEmpty,
            resolver: resolver)
        let label = resolver.text(component["label"])
        let detail = resolver.text(component["detail"])
        let changeValue = resolver.resolve(component["change"])
        let change = WidgetStatFormat.change(changeValue, format: format, resolver: resolver)
        let direction = WidgetStatFormat.direction(component["direction"].flatMap(resolver.resolve), change: changeValue, resolver: resolver)
        VStack(alignment: .leading, spacing: theme.space.s2) {
            if !label.isEmpty {
                Text(verbatim: label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .lineLimit(1)
                    .widgetLabel(component["label"])
            }
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: value.isEmpty ? "–" : value)
                    .textStyle(.title, monospacedDigit: true, weight: 600)
                    .foregroundStyle(WidgetTone.ink(component.string("tone"), theme: theme, fallback: theme.text.primary))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if direction != nil || !change.isEmpty {
                    StatusChip(
                        chipText(direction: direction, change: change), tone: WidgetTone.chip(component.string("tone")),
                        icon: icon(direction))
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

    /// The change with its direction in words, so it is never told by
    /// color or arrow alone.
    private func chipText(direction: WidgetStatFormat.Direction?, change: String) -> String {
        let word: String?
        switch direction {
        case .up?: word = L("Up")
        case .down?: word = L("Down")
        case .flat?: word = L("No change")
        case nil: word = nil
        }
        guard let word else { return change }
        if change.isEmpty || direction == .flat { return word }
        return L("\(word) \(change)")
    }

    private func icon(_ direction: WidgetStatFormat.Direction?) -> String? {
        switch direction {
        case .up?: return "arrow.up.right"
        case .down?: return "arrow.down.right"
        case .flat?: return "arrow.right"
        case nil: return nil
        }
    }
}

struct WidgetKeyValueView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver

    private var pairs: [(label: String, value: String, labelSource: JSONValue?)] {
        switch component["items"] {
        case .array(let list)?:
            return list.prefix(20).compactMap { item in
                guard case .object(let o) = item else { return nil }
                return (resolver.text(o["label"]), resolver.text(o["value"]), o["label"])
            }
        case .object(let o)?:
            let rows = o["path"]?.stringValue.flatMap(resolver.array(atPath:)) ?? []
            return rows.prefix(20).map { row in
                let item = resolver.reading(row)
                return (item.text(o["label"]), item.text(o["value"]), o["label"])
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
                        .widgetLabel(pair.labelSource)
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
            let limit = min(component.int("limit") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
            if items.isEmpty {
                WidgetEmptyText(text: resolver.hasResult ? component.string("empty_text") : nil)
            } else {
                VStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { index, item in
                        if index > 0 { Divider() }
                        WidgetNode(id: child, resolver: resolver.reading(item), context: context, depth: depth + 1)
                            .padding(.vertical, theme.space.s6)
                    }
                    WidgetMoreLink(hidden: items.count - limit, context: context)
                        .padding(.top, theme.space.s4)
                }
            }
        }
    }
}

struct WidgetItemView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let title = resolver.text(component["title"])
        let detail = resolver.text(component["detail"])
        let meta = resolver.text(component["meta"])
        if !title.isEmpty || !detail.isEmpty {
            WidgetRowButton(action: context.action(component["action"], resolver), perform: context.perform) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s12) {
                    leading
                    VStack(alignment: .leading, spacing: theme.space.s2) {
                        if !title.isEmpty {
                            Text(verbatim: title)
                                .textStyle(.body, weight: 600)
                                .foregroundStyle(theme.text.primary)
                                .lineLimit(1)
                                .help(title)
                        }
                        if !detail.isEmpty {
                            Text(verbatim: detail)
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                                .lineLimit(2)
                                .help(detail)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let tag = component["tag"]?.objectValue {
                        WidgetTag(text: resolver.text(tag["text"]), tone: tag["tone"]?.stringValue)
                    }
                    if !meta.isEmpty {
                        Text(verbatim: meta)
                            .textStyle(.caption, monospacedDigit: true)
                            .foregroundStyle(theme.text.secondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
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
        let limit = min(component.int("limit") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
        let columns = columns
        if rows.isEmpty {
            WidgetEmptyText(text: resolver.hasResult ? component.string("empty_text") : nil)
        } else {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Grid(alignment: .leading, horizontalSpacing: theme.space.s16, verticalSpacing: theme.space.s8) {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { index, column in
                            Text(verbatim: column.title)
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.secondary)
                                .unredacted()
                                .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                                .gridColumnAlignment(column.trailing ? .trailing : .leading)
                        }
                    }
                    .accessibilityAddTraits(.isHeader)
                    ForEach(Array(rows.prefix(limit).enumerated()), id: \.offset) { _, row in
                        Divider().gridCellUnsizedAxes(.horizontal)
                        let item = resolver.reading(row)
                        let action = context.action(component["action"], item)
                        GridRow {
                            ForEach(Array(columns.enumerated()), id: \.offset) { index, column in
                                WidgetRowButton(action: action, perform: context.perform) {
                                    Text(verbatim: item.text(column.value))
                                        .textStyle(.body, monospacedDigit: column.trailing)
                                        .foregroundStyle(theme.text.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(item.text(column.value))
                                        .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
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
                        .widgetLabel(component["label"])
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
            if component.string("style") == "steps", let value, let total, total >= 1, total <= 12 {
                HStack(spacing: theme.space.s4) {
                    ForEach(0..<Int(total), id: \.self) { step in
                        SettingsProgressBar(
                            value: Double(step) < value ? 1 : 0, tint: theme.dataInk(.blue), height: theme.space.s6)
                    }
                }
                .accessibilityHidden(true)
            } else {
                SettingsProgressBar(value: fraction ?? 0, tint: theme.dataInk(.blue))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Entries down a line, each at its time.
struct WidgetTimelineView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let items = component.string("items").flatMap(resolver.array(atPath:)) ?? []
        let limit = min(component.int("limit") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
        if items.isEmpty {
            WidgetEmptyText(text: resolver.hasResult ? component.string("empty_text") : nil)
        } else {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                ForEach(Array(items.prefix(limit).enumerated()), id: \.offset) { _, row in
                    let item = resolver.reading(row)
                    let detail = item.text(component["detail"])
                    HStack(alignment: .firstTextBaseline, spacing: theme.space.s12) {
                        Text(verbatim: time(item))
                            .textStyle(.caption, monospacedDigit: true)
                            .foregroundStyle(theme.text.secondary)
                            .frame(minWidth: theme.space.s48, alignment: .leading)
                        VStack(alignment: .leading, spacing: theme.space.s2) {
                            Text(verbatim: item.text(component["title"]))
                                .textStyle(.body, weight: 600)
                                .foregroundStyle(theme.text.primary)
                                .lineLimit(1)
                                .help(item.text(component["title"]))
                            if !detail.isEmpty {
                                Text(verbatim: detail)
                                    .textStyle(.caption)
                                    .foregroundStyle(theme.text.secondary)
                                    .lineLimit(2)
                                    .help(detail)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
                WidgetMoreLink(hidden: items.count - limit, context: context)
            }
        }
    }

    /// A date-time as its time, today's date as just the time, text as written.
    private func time(_ item: WidgetResolver) -> String {
        let value = item.resolve(component["time"])
        guard case .string(let s)? = value, s.contains("T") || s.contains("-"),
            let date = WidgetResolver.date(value)
        else { return item.display(value) }
        if !s.contains("T") { return item.formatDate(date, style: "date") }
        return Calendar.current.isDate(date, inSameDayAs: item.now)
            ? item.formatDate(date, style: "time") : item.formatDate(date, style: "datetime")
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
        if context.isPreview, url == nil, image == nil,
            !resolver.text(component["file"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            Color.clear
                .settingsChrome(.inset)
                .overlay(
                    Image(systemName: "photo")
                        .glyphSize(.xxlarge, weight: .regular)
                        .foregroundStyle(theme.text.tertiary)
                )
                .frame(maxWidth: .infinity)
                .aspectRatio(aspect ?? 16.0 / 9.0, contentMode: .fit)
                .accessibilityLabel(Text(verbatim: L("Image")))
        } else if url != nil || image != nil {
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

/// A file the run made, as a chip that opens it.
struct WidgetFileChipView: View {
    @Environment(\.theme) private var theme
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let path = resolver.text(component["file"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty, !path.contains("://") {
            let label = resolver.text(component["label"])
            let name = label.isEmpty ? (path as NSString).lastPathComponent : label
            if context.locateFile(path) != nil {
                Button { context.perform(.openFile(path)) } label: { chip(name) }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text(verbatim: WidgetAction.openFile(path).accessibilityHint))
            } else if context.isPreview {
                chip(name)
            }
        }
    }

    private func chip(_ name: String) -> some View {
        HStack(spacing: theme.space.s6) {
            Image(systemName: "doc")
                .glyphSize(.caption, weight: .medium)
                .foregroundStyle(theme.text.secondary)
            Text(verbatim: name)
                .textStyle(.caption)
                .foregroundStyle(theme.text.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(name)
        }
        .padding(.horizontal, theme.space.s8)
        .padding(.vertical, theme.space.s4)
        .settingsChrome(.inset, radius: theme.radius.small)
    }
}

// MARK: - Controls

struct WidgetButtonView: View {
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    @State private var showsForm = false

    var body: some View {
        let title = resolver.text(component["label"])
        if !title.isEmpty, let action = context.action(component["action"], resolver) {
            if case .run(let input, let fields) = action,
                let field = WidgetAskField.field(fields, inputSchema: context.inputSchema)
            {
                WidgetAskField(prompt: title) { text in
                    context.perform(
                        .run(input: input.merging([field.name: .string(text)]) { _, typed in typed }, fields: []))
                }
            } else if case .run(let input, let fields) = action, !fields.isEmpty, let form = context.runForm {
                SettingsButton(role, title, size: .compact, verbatim: true) { showsForm = true }
                    .fixedSize()
                    .accessibilityHint(Text(verbatim: action.accessibilityHint))
                    .popover(isPresented: $showsForm, arrowEdge: .bottom) {
                        form(input, fields) { showsForm = false }
                    }
            } else {
                SettingsButton(role, title, size: .compact, verbatim: true) { context.perform(action) }
                    .fixedSize()
                    .accessibilityHint(Text(verbatim: action.accessibilityHint))
            }
        }
    }

    private var role: SettingsButtonRole {
        switch component.string("style") {
        case "primary": return .primary
        case "plain": return .tertiary
        default: return .secondary
        }
    }
}

/// A `run` button whose one field is short text, drawn as that field with
/// a send button, so the person types straight into the widget. The
/// button's label is the placeholder.
struct WidgetAskField: View {
    @Environment(\.theme) private var theme
    let prompt: String
    let onSubmit: (String) -> Void

    @State private var text = ""

    /// The one field, when it is short text: a plain string input, not a
    /// date, file, folder or long text.
    static func field(_ fields: [WidgetRunField], inputSchema: JSONValue?) -> WidgetRunField? {
        guard fields.count == 1, let field = fields.first, field.kind == .text else { return nil }
        let property = inputSchema?.objectValue?["properties"]?.objectValue?[field.name]?.objectValue ?? [:]
        if let type = property["type"]?.stringValue, type != "string" { return nil }
        guard property["format"] == nil else { return nil }
        return field
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        SettingsTextField(
            placeholder: prompt, text: $text, onSubmit: submit,
            trailing: AnyView(
                SettingsIconButton("arrow.up", help: prompt, size: .compact, action: submit)
                    .disabled(trimmed.isEmpty)
                    .accessibilityLabel(Text(verbatim: prompt))))
    }

    private func submit() {
        guard !trimmed.isEmpty else { return }
        onSubmit(trimmed)
        text = ""
    }
}

struct WidgetLinkView: View {
    let component: WidgetComponent
    let resolver: WidgetResolver
    let context: WidgetContext

    var body: some View {
        let title = resolver.text(component["label"])
        if !title.isEmpty, let action = context.action(component["action"], resolver) {
            WorkflowTextLink(title: title) { context.perform(action) }
                .accessibilityHint(Text(verbatim: action.accessibilityHint))
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension View {
    /// Text the widget writes itself (a label, a heading) stays readable
    /// when the widget is drawn as a placeholder before its first run;
    /// text read from a result does not.
    @ViewBuilder
    func widgetLabel(_ source: JSONValue?) -> some View {
        if case .string? = source { unredacted() } else { self }
    }
}
