//
//  WidgetCatalog.swift
//  osaurus
//
//  The `osaurus.home/1` catalog: every component a widget may use, the
//  properties each takes, the functions and actions it may name, and the
//  symbols it may draw. Anything outside it is invalid. Beyond the spec's
//  set it has the `area`, `sparkline` and `stacked_bar` chart kinds, a
//  chart over the workflow's earlier runs (`over: "runs"`), and a Stat's
//  `detail`, `format` and `currency`.
//

import Foundation

public enum WidgetCatalog {
    /// What a property holds.
    public enum Property: Equatable, Sendable {
        /// A literal, a pointer, or a function call.
        case value
        /// Plain text written into the widget (empty text).
        case text
        /// A field of each row (`Chart.x`).
        case field
        /// A JSON Pointer to an array in the output.
        case path
        case int(ClosedRange<Int>)
        case oneOf([String])
        /// A list of child ids, or a repeat template.
        case children(templateOnly: Bool)
        case icon
        case direction
        case keyValueItems
        case columns
        case series
        case action
        case leading
        case tag
        /// An agent's name, written as is.
        case agent
    }

    public struct Spec: Sendable {
        public let properties: [String: Property]
        public let required: Set<String>
    }

    static let tones = ["neutral", "good", "caution", "bad", "info"]
    static let gaps = ["none", "small", "medium", "large"]
    public static let chartKinds = ["line", "bar", "donut", "area", "sparkline", "stacked_bar"]

    public static let components: [String: Spec] = {
        var all: [String: Spec] = [
            "Column": Spec(
                properties: [
                    "children": .children(templateOnly: false), "gap": .oneOf(gaps),
                    "align": .oneOf(["start", "center", "end", "stretch"]),
                ], required: ["children"]),
            "Row": Spec(
                properties: [
                    "children": .children(templateOnly: false), "gap": .oneOf(gaps),
                    "align": .oneOf(["start", "center", "end"]),
                    "justify": .oneOf(["start", "center", "end", "between"]),
                ], required: ["children"]),
            "Grid": Spec(
                properties: ["children": .children(templateOnly: false), "columns": .int(2...4), "gap": .oneOf(gaps)],
                required: ["children", "columns"]),
            "Section": Spec(properties: ["heading": .value, "children": .children(templateOnly: false)], required: ["children"]),
            "Divider": Spec(properties: [:], required: []),
            "List": Spec(
                properties: ["children": .children(templateOnly: true), "limit": .int(1...50), "empty_text": .text],
                required: ["children"]),
            "Text": Spec(
                properties: [
                    "text": .value, "style": .oneOf(["title", "body", "caption", "mono"]), "tone": .oneOf(tones),
                    "max_lines": .int(1...20),
                ], required: ["text"]),
            "Markdown": Spec(properties: ["text": .value, "max_lines": .int(1...40)], required: ["text"]),
            "Stat": Spec(
                properties: [
                    "value": .value, "label": .value, "change": .value, "direction": .direction, "detail": .value,
                    "tone": .oneOf(tones), "format": .oneOf(["number", "compact", "percent", "currency"]),
                    "currency": .value,
                ], required: ["value"]),
            "KeyValue": Spec(properties: ["items": .keyValueItems], required: ["items"]),
            "Table": Spec(
                properties: [
                    "rows": .path, "columns": .columns, "limit": .int(1...50), "empty_text": .text, "action": .action,
                ], required: ["rows", "columns"]),
            "Chart": Spec(
                properties: [
                    "kind": .oneOf(chartKinds), "data": .path, "over": .oneOf(["runs"]), "x": .field, "series": .series,
                    "limit": .int(1...200),
                ], required: ["kind", "series"]),
            "Progress": Spec(
                properties: ["value": .value, "total": .value, "label": .value, "style": .oneOf(["bar", "steps"])],
                required: ["value"]),
            "Timeline": Spec(
                properties: [
                    "items": .path, "time": .value, "title": .value, "detail": .value, "limit": .int(1...50),
                    "empty_text": .text,
                ], required: ["items", "time", "title"]),
            "Item": Spec(
                properties: [
                    "leading": .leading, "title": .value, "detail": .value, "meta": .value, "tag": .tag, "action": .action,
                ], required: ["title"]),
            "Tag": Spec(properties: ["text": .value, "tone": .oneOf(tones)], required: ["text"]),
            "Icon": Spec(properties: ["name": .icon, "tone": .oneOf(tones)], required: ["name"]),
            "Avatar": Spec(properties: ["agent": .agent, "name": .value], required: []),
            "Image": Spec(
                properties: [
                    "file": .value, "aspect": .oneOf(["square", "wide", "tall", "original"]), "fit": .oneOf(["fill", "fit"]),
                ], required: ["file"]),
            "FileChip": Spec(properties: ["file": .value, "label": .value], required: ["file"]),
            "Button": Spec(
                properties: ["label": .value, "style": .oneOf(["primary", "secondary", "plain"]), "action": .action],
                required: ["label", "action"]),
            "Link": Spec(properties: ["label": .value, "action": .action], required: ["label", "action"]),
        ]
        for (name, spec) in all {
            var properties = spec.properties
            properties["visible"] = .value
            all[name] = Spec(properties: properties, required: spec.required)
        }
        return all
    }()

    /// Catalog order, for the Architect's instructions.
    public static let componentOrder = [
        "Column", "Row", "Grid", "Section", "Divider", "List", "Text", "Markdown", "Stat", "KeyValue", "Table", "Chart",
        "Progress", "Timeline", "Item", "Tag", "Icon", "Avatar", "Image", "FileChip", "Button", "Link",
    ]

    /// Components that hold others.
    public static let containers: Set<String> = ["Column", "Row", "Grid", "Section", "List"]

    /// Each function and the arguments it takes beside `@call`.
    public static let functionArguments: [String: Set<String>] = [
        "formatString": ["value"],
        "formatNumber": ["value", "style", "digits"],
        "formatCurrency": ["value", "currency"],
        "formatDate": ["value", "style"],
        "pluralize": ["count", "zero", "one", "other"],
        "and": ["values"],
        "or": ["values"],
        "not": ["value"],
    ]
    public static var functions: Set<String> { Set(functionArguments.keys) }

    public static let actions: Set<String> = ["open", "run", "ask"]

    /// The kinds a `run` action's field may be.
    public static let fieldKinds = ["text", "choice", "toggle"]

    /// No `/`: a board entry's key is `<workflow>/<widget>`.
    public static func isValidID(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.unicodeScalars.count <= 64 else { return false }
        func letter(_ c: Unicode.Scalar) -> Bool { c.isASCII && (CharacterSet.letters.contains(c) || c == "_") }
        return letter(first) && id.unicodeScalars.allSatisfy { letter($0) || ("0"..."9").contains($0) || $0 == "-" }
    }

    /// The SF Symbols a widget may draw: its icon, `Icon`, and an item's
    /// leading icon.
    public static let icons = Set(iconsInOrder)

    /// `icons` with related symbols side by side, for pickers.
    public static let iconsInOrder: [String] = [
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
        "moon.stars", "sunset", "arrow.triangle.branch",
    ]
}
