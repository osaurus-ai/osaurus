//
//  WidgetDefaultCard.swift
//  osaurus
//
//  What a workflow with no widget shows on the board, read from its latest
//  result: text as its first lines, an object as its numbers and short
//  strings, a list as its count and first three items. Anything else is a
//  link to the result. Workflow output is shown as written, never localized.
//

import SwiftUI

enum WidgetDefaultShape: Equatable {
    struct Pair: Equatable {
        let label: String
        let value: String
    }

    case text(String)
    case pairs([Pair])
    /// `label` names the list when it is a field of the result.
    case list(count: Int, label: String?, items: [String])
    case openResult

    /// Longer than this, or on more than one line, a string is text rather
    /// than a value beside a label.
    static let shortLength = 80
    static let listPreview = 3
    static let maximumPairs = 6

    static func make(_ output: JSONValue?, schema: JSONValue) -> WidgetDefaultShape {
        switch output {
        case .string(let text)?:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .openResult : .text(trimmed)
        case .array(let items)?:
            return list(items, label: nil)
        case .object(let fields)?:
            return object(fields, schema: schema)
        default:
            return .openResult
        }
    }

    private static func object(_ fields: [String: JSONValue], schema: JSONValue) -> WidgetDefaultShape {
        let order = keys(fields, schema: schema)
        let strings = order.compactMap { key -> String? in
            guard case .string(let text)? = fields[key] else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let first = strings.first, !isShort(first) { return .text(first) }
        let arrays = order.filter { if case .array = fields[$0] { true } else { false } }
        if arrays.count == 1, case .array(let items)? = fields[arrays[0]] {
            return list(items, label: label(arrays[0], schema: schema))
        }
        let pairs = order.compactMap { key -> Pair? in
            guard let value = fields[key].flatMap(shortValue) else { return nil }
            return Pair(label: label(key, schema: schema), value: value)
        }
        return pairs.isEmpty ? .openResult : .pairs(Array(pairs.prefix(maximumPairs)))
    }

    private static func list(_ items: [JSONValue], label: String?) -> WidgetDefaultShape {
        let titles = items.lazy.compactMap(title).prefix(listPreview)
        return .list(count: items.count, label: label, items: Array(titles))
    }

    /// The schema's fields in the order the run page lists them, then any
    /// the result has beyond them.
    private static func keys(_ fields: [String: JSONValue], schema: JSONValue) -> [String] {
        var keys: [String] = []
        if case .object(let root) = schema, case .object(let properties)? = root["properties"] {
            let required: [String]
            if case .array(let list)? = root["required"] {
                required = list.compactMap(\.stringValue).filter { properties[$0] != nil }
            } else {
                required = []
            }
            for key in required + properties.keys.sorted() where !keys.contains(key) { keys.append(key) }
        }
        return keys.filter { fields[$0] != nil } + fields.keys.filter { !keys.contains($0) }.sorted()
    }

    private static func label(_ key: String, schema: JSONValue) -> String {
        if case .object(let root) = schema, case .object(let properties)? = root["properties"],
            case .object(let property)? = properties[key], let title = property["title"]?.stringValue, !title.isEmpty
        {
            return title
        }
        return WorkflowOutputLayout.humanize(key)
    }

    private static func isShort(_ text: String) -> Bool { text.count <= shortLength && !text.contains("\n") }

    private static func shortValue(_ value: JSONValue) -> String? {
        switch value {
        case .number(let number): return number.formatted(.number)
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && isShort(trimmed) ? trimmed : nil
        default: return nil
        }
    }

    /// Fields that usually name an item, in the order they are tried.
    static let titleFields = [
        "title", "name", "subject", "label", "headline", "summary", "text", "file", "filename", "path", "url",
    ]

    /// An item as one line: a scalar as itself, an object by its most
    /// title-like field, else its first string.
    static func title(_ item: JSONValue) -> String? {
        switch item {
        case .string(let text):
            let line = firstLine(text)
            return line.isEmpty ? nil : line
        case .number(let number):
            return number.formatted(.number)
        case .object(let fields):
            for key in titleFields {
                if let text = fields[key]?.stringValue.map(firstLine), !text.isEmpty { return text }
            }
            for key in fields.keys.sorted() {
                if let text = fields[key]?.stringValue.map(firstLine), !text.isEmpty { return text }
            }
            return nil
        default:
            return nil
        }
    }

    private static func firstLine(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? trimmed
    }
}

struct WidgetDefaultCard: View {
    @Environment(\.theme) private var theme
    let shape: WidgetDefaultShape
    let size: WorkflowWidget.Size
    let onOpenResult: () -> Void

    var body: some View {
        switch shape {
        case .text(let text):
            WidgetMarkdownView(text: text, maxLines: size == .half ? 4 : 6)
        case .pairs(let pairs):
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: theme.space.s16, verticalSpacing: theme.space.s6) {
                ForEach(Array(pairs.prefix(size == .half ? 4 : WidgetDefaultShape.maximumPairs).enumerated()), id: \.offset) {
                    _, pair in
                    GridRow {
                        Text(verbatim: pair.label)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.secondary)
                        Text(verbatim: pair.value)
                            .textStyle(.body, weight: 600)
                            .foregroundStyle(theme.text.primary)
                            .lineLimit(2)
                            .help(pair.value)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        case .list(let count, let label, let items):
            VStack(alignment: .leading, spacing: theme.space.s4) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                    Text(verbatim: count.formatted(.number))
                        .textStyle(.title, weight: 600)
                        .foregroundStyle(theme.text.primary)
                    if let label {
                        Text(verbatim: label)
                            .textStyle(.caption)
                            .foregroundStyle(theme.text.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Divider()
                    Text(verbatim: item)
                        .textStyle(.body)
                        .foregroundStyle(theme.text.primary)
                        .lineLimit(1)
                        .help(item)
                        .padding(.vertical, theme.space.s4)
                }
                if count > items.count {
                    WorkflowTextLink(title: L("\(count - items.count) more"), action: onOpenResult)
                        .padding(.top, theme.space.s4)
                }
            }
        case .openResult:
            WorkflowTextLink(title: L("Open result"), action: onOpenResult)
        }
    }
}
