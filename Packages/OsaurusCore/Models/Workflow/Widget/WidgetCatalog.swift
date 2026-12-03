//
//  WidgetCatalog.swift
//  osaurus
//
//  The `osaurus.widget/1` catalog: every component a widget may use, the
//  properties each takes, the functions and actions it may name, and the
//  symbols it may draw. Anything outside it is invalid.
//

import Foundation

public enum WidgetCatalog {
    /// What a property holds.
    public enum Property: Equatable, Sendable {
        /// A literal string or number, a binding, or a function call.
        case value
        /// Plain text written into the block (labels, empty text).
        case text
        /// A field name inside each item (`Checklist.title`).
        case field
        /// A JSON Pointer to an array in the data model.
        case path
        case int(ClosedRange<Int>)
        case oneOf([String])
        /// A list of child ids, or a repeat template.
        case children(templateOnly: Bool)
        /// One child id.
        case child
        /// An input's name, as `/form/<name>` reads it.
        case name
        case icon
        case trend
        case keyValueItems
        case columns
        case series
        case action
        case options
        case leading
        case badge
    }

    public struct Spec: Sendable {
        public let properties: [String: Property]
        public let required: Set<String>
    }

    static let tones = ["neutral", "good", "caution", "bad", "info"]
    static let gaps = ["none", "small", "medium", "large"]

    public static let components: [String: Spec] = [
        "Column": Spec(
            properties: [
                "children": .children(templateOnly: false), "gap": .oneOf(gaps),
                "align": .oneOf(["start", "center", "end", "stretch"]),
            ], required: ["children"]),
        "Row": Spec(
            properties: [
                "children": .children(templateOnly: false), "gap": .oneOf(gaps),
                "align": .oneOf(["start", "center", "end", "stretch"]),
                "justify": .oneOf(["start", "center", "end", "between"]),
            ], required: ["children"]),
        "Grid": Spec(
            properties: ["children": .children(templateOnly: false), "columns": .int(1...4), "gap": .oneOf(gaps)],
            required: ["children", "columns"]),
        "Group": Spec(properties: ["title": .value, "child": .child], required: ["title", "child"]),
        "Divider": Spec(properties: [:], required: []),
        "Text": Spec(
            properties: [
                "text": .value, "variant": .oneOf(["title", "value", "body", "caption", "label"]), "tone": .oneOf(tones),
                "max_lines": .int(1...20),
            ], required: ["text"]),
        "Markdown": Spec(properties: ["text": .value, "max_lines": .int(1...40)], required: ["text"]),
        "Badge": Spec(properties: ["text": .value, "tone": .oneOf(tones)], required: ["text"]),
        "Icon": Spec(properties: ["name": .icon, "tone": .oneOf(tones)], required: ["name"]),
        "Stat": Spec(
            properties: ["value": .value, "label": .value, "detail": .value, "trend": .trend, "tone": .oneOf(tones)],
            required: ["value"]),
        "KeyValues": Spec(properties: ["items": .keyValueItems], required: ["items"]),
        "List": Spec(
            properties: ["children": .children(templateOnly: true), "max_items": .int(1...50), "empty_text": .text],
            required: ["children"]),
        "ListItem": Spec(
            properties: [
                "title": .value, "subtitle": .value, "leading": .leading, "trailing": .value, "badge": .badge,
                "action": .action,
            ], required: ["title"]),
        "Table": Spec(
            properties: [
                "rows": .path, "columns": .columns, "max_rows": .int(1...50), "empty_text": .text, "row_action": .action,
            ], required: ["rows", "columns"]),
        "Chart": Spec(
            properties: [
                "kind": .oneOf(["bar", "stacked_bar", "line", "area", "sparkline", "donut"]), "data": .path,
                "x": .field, "series": .series, "max_points": .int(1...200),
            ], required: ["kind", "data", "series"]),
        "Progress": Spec(properties: ["value": .value, "total": .value, "label": .value], required: ["value"]),
        "Checklist": Spec(
            properties: [
                "items": .path, "title": .field, "done": .field, "max_items": .int(1...50), "empty_text": .text,
            ], required: ["items", "title", "done"]),
        "Image": Spec(
            properties: [
                "file": .value, "aspect": .oneOf(["square", "wide", "tall", "original"]), "fit": .oneOf(["fill", "fit"]),
            ], required: ["file"]),
        "TextField": Spec(properties: ["label": .text, "placeholder": .text, "name": .name], required: ["label", "name"]),
        "Choice": Spec(properties: ["label": .text, "name": .name, "options": .options], required: ["label", "name", "options"]),
        "Toggle": Spec(properties: ["label": .text, "name": .name], required: ["label", "name"]),
        "Button": Spec(
            properties: ["label": .value, "variant": .oneOf(["primary", "secondary", "plain"]), "action": .action],
            required: ["label", "action"]),
    ]

    /// Catalog order, for the Architect's instructions and the gallery.
    public static let componentOrder = [
        "Column", "Row", "Grid", "Group", "Divider", "Text", "Markdown", "Badge", "Icon", "Stat", "KeyValues", "List",
        "ListItem", "Table", "Chart", "Progress", "Checklist", "Image", "TextField", "Choice", "Toggle", "Button",
    ]

    public static let inputComponents: Set<String> = ["TextField", "Choice", "Toggle"]
    /// Components that hold others.
    public static let containers: Set<String> = ["Column", "Row", "Grid", "Group", "List"]

    public static let functions: Set<String> = [
        "text", "number", "currency", "date", "relative_time", "count", "plural", "default",
    ]

    public static let actions: Set<String> = [
        "run", "open_result", "open_workflow", "open_file", "open_url", "ask_agent", "copy",
    ]
    static let actionKeys: Set<String> = ["type", "inputs", "file", "url", "agent", "message", "text"]

    /// Every component type has an `id` and a `component`; nothing else
    /// sits beside the catalog's properties.
    static let identityKeys: Set<String> = ["id", "component"]

    public static func isValidID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.unicodeScalars.count <= 64 else { return false }
        func letter(_ c: Unicode.Scalar) -> Bool { c.isASCII && (CharacterSet.letters.contains(c) || c == "_") }
        return letter(first) && id.unicodeScalars.allSatisfy { letter($0) || ("0"..."9").contains($0) }
    }

    /// The SF Symbols a widget may draw: the widget's own icon, `Icon`, and
    /// a list item's leading icon.
    public static let icons: Set<String> = [
        "envelope", "envelope.open", "tray", "tray.full", "calendar", "calendar.badge.clock", "clock", "alarm",
        "checklist", "checkmark.circle", "checkmark.circle.fill", "circle", "xmark.circle", "exclamationmark.triangle",
        "exclamationmark.circle", "info.circle", "questionmark.circle", "bell", "star", "star.fill", "flag", "flag.fill",
        "bookmark", "tag", "doc", "doc.text", "doc.richtext", "folder", "folder.fill", "arrow.down.circle",
        "arrow.up.circle", "arrow.up.right", "arrow.down.right", "arrow.right", "arrow.clockwise", "chart.bar",
        "chart.line.uptrend.xyaxis", "chart.pie", "chart.xyaxis.line", "dollarsign.circle", "creditcard", "cart",
        "bag", "person", "person.2", "person.crop.circle", "bubble.left", "bubble.left.and.bubble.right", "phone",
        "video", "link", "globe", "magnifyingglass", "newspaper", "book", "books.vertical", "lightbulb", "sparkles",
        "bolt", "flame", "leaf", "sun.max", "cloud", "cloud.rain", "snowflake", "moon", "house", "building.2",
        "car", "airplane", "map", "location", "photo", "camera", "music.note", "film", "gamecontroller", "hammer",
        "wrench.and.screwdriver", "gearshape", "terminal", "chevron.left.forwardslash.chevron.right", "cpu",
        "externaldrive", "lock", "key", "shield", "heart", "cross.case", "figure.walk", "list.bullet", "list.number",
        "square.and.pencil", "pencil", "paperclip", "trash", "archivebox", "shippingbox", "gift", "graduationcap",
        "briefcase", "banknote", "percent", "number", "timer", "hourglass", "repeat", "pin", "eye", "hand.raised",
    ]
}
