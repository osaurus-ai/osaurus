//
//  WidgetShape.swift
//  osaurus
//
//  The starting shapes `set_widget` takes: a shape name and a few
//  bindings, expanded here into a full widget block. A small model writes
//  a few bindings far more reliably than a component list; the stored
//  result is always a full block.
//

import Foundation

public enum WidgetShape {
    public static let names = ["number", "list", "table", "chart", "key_values", "text", "checklist", "form"]

    /// What each shape takes, for the Architect's instructions and refusals.
    public static let keys: [String: [String]] = [
        "number": ["value", "label", "detail", "trend"],
        "list": ["items", "title", "subtitle", "leading", "trailing", "badge", "value", "label", "max_items", "empty_text"],
        "table": ["rows", "columns", "max_rows", "empty_text"],
        "chart": ["kind", "data", "x", "series", "value", "label", "max_points"],
        "key_values": ["items"],
        "text": ["text"],
        "checklist": ["items", "title", "done", "max_items", "empty_text"],
        "form": ["fields", "button", "show", "defaults"],
    ]
    static let required: [String: [String]] = [
        "number": ["value"], "list": ["items", "title"], "table": ["rows", "columns"],
        "chart": ["kind", "data", "series"], "key_values": ["items"], "text": ["text"],
        "checklist": ["items", "title", "done"], "form": ["fields", "button"],
    ]
    /// Keys every shape takes.
    static let commonKeys: Set<String> = ["op", "shape", "title", "description", "icon", "sample", "sizes", "default_size"]

    static let roots: Set<String> = ["output", "run", "inputs", "history", "form"]

    public struct Failure: Error, Equatable {
        public var message: String
    }

    /// The block `shape` describes. `o` is the op's object; `inputSchema`
    /// gives a `form` field its label, kind, options and default.
    public static func expand(_ shape: String, _ o: [String: JSONValue], inputSchema: JSONValue? = nil) throws
        -> WorkflowWidget
    {
        guard let own = keys[shape] else {
            throw Failure(message: "`shape` must be one of \(names.joined(separator: ", ")).")
        }
        let allowed = commonKeys.union(own)
        let stray = o.keys.filter { !allowed.contains($0) }.sorted()
        if !stray.isEmpty {
            throw Failure(
                message: "shape `\(shape)` has no " + stray.map { "`\($0)`" }.joined(separator: ", ") + "; it takes "
                    + own.joined(separator: ", ") + " (and title, description, icon, sample).")
        }
        for key in required[shape] ?? [] where o[key] == nil || o[key] == .null {
            throw Failure(message: "shape `\(shape)` needs `\(key)`.")
        }
        func hasTemplate(_ value: JSONValue) -> Bool {
            switch value {
            case .string(let s): return s.contains("{{")
            case .array(let list): return list.contains(where: hasTemplate)
            case .object(let o): return o.values.contains(where: hasTemplate)
            default: return false
            }
        }
        if let key = o.keys.sorted().first(where: { $0 != "sample" && hasTemplate(o[$0]!) }) {
            throw Failure(
                message: "shape `\(shape)` `\(key)` names a field of the workflow's output (`unread`, or `subject` "
                    + "in a row), not a `{{…}}` template.")
        }
        // `title` is the widget's title everywhere but list and checklist,
        // where it names the field each row shows.
        let rowTitle = shape == "list" || shape == "checklist"
        var components: [WidgetComponent] = []
        var sizes: [WorkflowWidget.Size] = [.small, .wide]
        var defaultSize: WorkflowWidget.Size = .small
        var history: Int?
        var formDefaults: [String: JSONValue] = [:]
        func int(_ key: String, _ fallback: Int) -> JSONValue { .number(Double(o[key]?.numberValue.map(Int.init) ?? fallback)) }
        func headline() -> WidgetComponent? {
            guard let value = o["value"], value != .null else { return nil }
            var stat = WidgetComponent(id: "headline", component: "Stat", properties: ["value": binding(value)])
            if let label = o["label"] { stat.properties["label"] = text(label) }
            return stat
        }
        func column(_ children: [WidgetComponent]) {
            if children.count == 1, var only = children.first {
                only.id = "root"
                components.insert(only, at: 0)
            } else {
                components.insert(
                    WidgetComponent(
                        id: "root", component: "Column",
                        properties: ["gap": .string("medium"), "children": .array(children.map { .string($0.id) })]),
                    at: 0)
                components.insert(contentsOf: children, at: 1)
            }
        }

        switch shape {
        case "number":
            var stat = WidgetComponent(id: "root", component: "Stat", properties: ["value": binding(o["value"]!)])
            if let label = o["label"] { stat.properties["label"] = text(label) }
            if let detail = o["detail"] { stat.properties["detail"] = text(detail) }
            if let trend = o["trend"] {
                if let s = trend.stringValue, ["up", "down", "flat"].contains(s) {
                    stat.properties["trend"] = .string(s)
                } else {
                    stat.properties["trend"] = binding(trend)
                }
            }
            components = [stat]
        case "list":
            var row = WidgetComponent(id: "row", component: "ListItem", properties: ["title": field(o["title"]!)])
            if let subtitle = o["subtitle"] { row.properties["subtitle"] = field(subtitle) }
            if let trailing = o["trailing"] { row.properties["trailing"] = field(trailing) }
            if let leading = o["leading"] {
                if let s = leading.stringValue, WidgetCatalog.icons.contains(s) {
                    row.properties["leading"] = .object(["icon": .string(s)])
                } else {
                    row.properties["leading"] = field(leading)
                }
            }
            if let badge = o["badge"] {
                row.properties["badge"] = badge.objectValue?["text"] != nil ? badge : .object(["text": field(badge)])
            }
            var list = WidgetComponent(
                id: "list", component: "List",
                properties: [
                    "children": .object(["path": .string(path(o["items"]!)), "componentId": .string("row")]),
                    "max_items": int("max_items", 3),
                ])
            if let empty = o["empty_text"]?.stringValue { list.properties["empty_text"] = .string(empty) }
            column([headline(), list].compactMap { $0 })
            components.append(row)
        case "table":
            guard let columns = o["columns"]?.arrayValue, !columns.isEmpty else {
                throw Failure(message: "shape `table` needs `columns`: field names, or {title, value, align?} objects.")
            }
            let cells: [JSONValue] = columns.map { column in
                if let name = column.stringValue {
                    return .object(["title": .string(heading(name)), "value": field(column)])
                }
                guard var o = column.objectValue, let value = o["value"] else { return column }
                o["value"] = field(value)
                if o["title"] == nil, let name = value.stringValue { o["title"] = .string(heading(name)) }
                return .object(o)
            }
            var table = WidgetComponent(
                id: "root", component: "Table",
                properties: ["rows": .string(path(o["rows"]!)), "columns": .array(cells), "max_rows": int("max_rows", 5)])
            if let empty = o["empty_text"]?.stringValue { table.properties["empty_text"] = .string(empty) }
            components = [table]
            sizes = [.wide, .small]
            defaultSize = .wide
        case "chart":
            let series: [JSONValue]
            switch o["series"]! {
            case .string(let name): series = [.object(["value": .string(relative(name))])]
            case .array(let list):
                series = list.map { item in
                    if let name = item.stringValue { return .object(["value": .string(relative(name))]) }
                    return item
                }
            default: series = [o["series"]!]
            }
            var chart = WidgetComponent(
                id: "chart", component: "Chart",
                properties: [
                    "kind": o["kind"]!, "data": .string(path(o["data"]!)), "series": .array(series),
                    "max_points": int("max_points", 30),
                ])
            if let x = o["x"]?.stringValue { chart.properties["x"] = .string(relative(x)) }
            // A chart over earlier runs asks for as many as it draws.
            if WidgetPointer.root(path(o["data"]!)) == "history" {
                history = min(o["max_points"]?.numberValue.map(Int.init) ?? 30, WorkflowWidget.maximumHistory)
            }
            column([headline(), chart].compactMap { $0 })
        case "key_values":
            let items: JSONValue
            switch o["items"]! {
            case .array(let pairs):
                items = .array(
                    pairs.map { pair in
                        guard var p = pair.objectValue else { return pair }
                        if let label = p["label"] { p["label"] = text(label) }
                        if let value = p["value"] { p["value"] = binding(value) }
                        return .object(p)
                    })
            case .object(var repeated):
                if let at = repeated["path"] { repeated["path"] = .string(path(at)) }
                if let label = repeated["label"] { repeated["label"] = field(label) }
                if let value = repeated["value"] { repeated["value"] = field(value) }
                items = .object(repeated)
            case let other:
                items = other
            }
            components = [WidgetComponent(id: "root", component: "KeyValues", properties: ["items": items])]
        case "text":
            components = [
                WidgetComponent(id: "root", component: "Markdown", properties: ["text": binding(o["text"]!), "max_lines": .number(6)])
            ]
        case "checklist":
            var checklist = WidgetComponent(
                id: "root", component: "Checklist",
                properties: [
                    "items": .string(path(o["items"]!)),
                    "title": .string(relative(o["title"]?.stringValue ?? "")),
                    "done": .string(relative(o["done"]?.stringValue ?? "")),
                    "max_items": int("max_items", 5),
                ])
            if let empty = o["empty_text"]?.stringValue { checklist.properties["empty_text"] = .string(empty) }
            components = [checklist]
        case "form":
            let form = try formComponents(o, inputSchema: inputSchema)
            formDefaults = form.defaults
            column(form.components)
        default:
            break
        }

        if let listed = o["sizes"]?.arrayValue?.compactMap({ $0.stringValue.flatMap(WorkflowWidget.Size.init) }),
            !listed.isEmpty
        {
            sizes = listed
        }
        if let raw = o["default_size"]?.stringValue, let size = WorkflowWidget.Size(rawValue: raw) {
            defaultSize = size
        }
        if !sizes.contains(defaultSize) { defaultSize = sizes[0] }
        var widget = WorkflowWidget(
            title: rowTitle ? nil : o["title"]?.stringValue,
            description: o["description"]?.stringValue,
            icon: o["icon"]?.stringValue,
            sizes: sizes,
            defaultSize: defaultSize,
            history: history,
            roots: Dictionary(uniqueKeysWithValues: sizes.map { ($0.rawValue, "root") }),
            components: components,
            formDefaults: formDefaults.isEmpty ? nil : formDefaults)
        if let sample = o["sample"], sample != .null { widget.sample = placeholderSample(sample) }
        return widget
    }

    /// The `form` shape: an input per field, read from the input schema
    /// unless the field says otherwise, a button that runs the workflow
    /// with them, and the output field `show` names under it.
    static func formComponents(_ o: [String: JSONValue], inputSchema: JSONValue?) throws
        -> (components: [WidgetComponent], defaults: [String: JSONValue])
    {
        guard let fields = o["fields"]?.arrayValue, !fields.isEmpty else {
            throw Failure(message: "shape `form` needs `fields`: input names, or {name, label?, kind?, options?, placeholder?} objects.")
        }
        let properties = inputSchema?.objectValue?["properties"]?.objectValue ?? [:]
        var components: [WidgetComponent] = []
        var defaults: [String: JSONValue] = [:]
        var inputs: [String: JSONValue] = [:]
        func option(_ value: JSONValue) -> JSONValue {
            if value.objectValue != nil { return value }
            let label: String
            switch value {
            case .string(let s): label = s
            case .bool(let b): label = b ? "Yes" : "No"
            default: label = value.compactJSONString
            }
            return .object(["label": .string(label), "value": value])
        }
        for field in fields {
            let spec = field.objectValue ?? [:]
            let allowed: Set<String> = ["name", "label", "kind", "options", "placeholder"]
            guard let name = field.stringValue ?? spec["name"]?.stringValue, !name.isEmpty,
                Set(spec.keys).isSubset(of: allowed)
            else {
                throw Failure(message: "shape `form` `fields` must each be an input name or {name, label?, kind?, options?, placeholder?}.")
            }
            let property = properties[name]?.objectValue ?? [:]
            let options = (spec["options"]?.arrayValue ?? property["enum"]?.arrayValue)?.map(option)
            let kind =
                spec["kind"]?.stringValue
                ?? (property["type"]?.stringValue == "boolean" ? "toggle" : options != nil ? "choice" : "text")
            var properties: [String: JSONValue] = [
                "name": .string(name),
                "label": text(spec["label"] ?? property["title"] ?? .string(heading(name))),
            ]
            let type: String
            switch kind {
            case "text":
                type = "TextField"
                if let placeholder = spec["placeholder"] ?? property["description"] { properties["placeholder"] = text(placeholder) }
            case "choice":
                guard let options else {
                    throw Failure(message: "shape `form` field `\(name)` is a choice, so it needs `options` (the input schema has no `enum`).")
                }
                type = "Choice"
                properties["options"] = .array(options)
            case "toggle":
                type = "Toggle"
            default:
                throw Failure(message: "shape `form` field `\(name)`: `kind` must be text, choice or toggle.")
            }
            if let value = property["default"], value != .null { defaults[name] = value }
            components.append(WidgetComponent(id: "field_" + name, component: type, properties: properties))
            inputs[name] = .object(["@path": .string("/form/" + name)])
        }
        for (name, value) in o["defaults"]?.objectValue ?? [:] { defaults[name] = value }
        components.append(
            WidgetComponent(
                id: "run", component: "Button",
                properties: [
                    "label": text(o["button"]!), "variant": .string("primary"),
                    "action": .object(["type": .string("run"), "inputs": .object(inputs)]),
                ]))
        if let show = o["show"], show != .null {
            components.append(WidgetComponent(id: "divider", component: "Divider"))
            components.append(
                WidgetComponent(id: "result", component: "Markdown", properties: ["text": binding(show), "max_lines": .number(5)]))
        }
        return (components, defaults)
    }

    /// A sample the Architect wrote: `{output, inputs?, history?}`, or the
    /// output alone.
    static func placeholderSample(_ value: JSONValue) -> WorkflowWidget.Sample {
        if let o = value.objectValue, let output = o["output"], Set(o.keys).isSubset(of: ["output", "inputs", "history", "placeholder"]) {
            return WorkflowWidget.Sample(
                output: output, inputs: o["inputs"], history: o["history"]?.arrayValue, placeholder: true)
        }
        return WorkflowWidget.Sample(output: value, placeholder: true)
    }

    // MARK: Values

    /// A value read from the data model: a field of the output (`unread`,
    /// `/output/unread`, `stats.unread`), a `${…}` text, or a binding or
    /// call written out.
    static func binding(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value else { return value }
        if s.contains("${") { return textCall(s) }
        return .object(["@path": .string(path(value))])
    }

    /// A field of the current row: `subject`, or a `${…}` text.
    static func field(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value else { return value }
        if s.contains("${") { return textCall(s) }
        return .object(["@path": .string(relative(s))])
    }

    /// Words shown as written, with any `${…}` filled in.
    static func text(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value, s.contains("${") else { return value }
        return textCall(s)
    }

    static func textCall(_ s: String) -> JSONValue {
        .object(["@call": .string("text"), "args": .object(["value": .string(s)])])
    }

    /// An absolute pointer into the data model; a bare field reads `/output`.
    static func path(_ value: JSONValue) -> String {
        var s = (value.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("@") { s.removeFirst() }
        if s.hasPrefix("/") {
            let first = s.dropFirst().split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            return roots.contains(first) ? s : "/output" + s
        }
        return "/output/" + s.replacingOccurrences(of: ".", with: "/")
    }

    static func relative(_ s: String) -> String {
        var s = s.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("@") { s.removeFirst() }
        while s.hasPrefix("/") { s.removeFirst() }
        return s.replacingOccurrences(of: ".", with: "/")
    }

    /// A column heading from a field name: `amount_due` → `Amount due`.
    static func heading(_ name: String) -> String {
        let words = relative(name).split(separator: "/").last.map(String.init) ?? name
        let spaced = words.replacingOccurrences(of: "_", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }
}
