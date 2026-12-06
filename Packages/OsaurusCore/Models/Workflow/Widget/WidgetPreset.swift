//
//  WidgetPreset.swift
//  osaurus
//
//  The presets `set_widget` takes: a preset name and a few fields of the
//  output, expanded here into a full widget. `parts` stacks two to four
//  presets in one widget, so a price with its chart is one op. A small
//  model writes a few field names far more reliably than a component
//  list; what is stored is always the full widget.
//

import Foundation

public enum WidgetPreset {
    public static let names = [
        "stat", "list", "grouped_list", "table", "chart", "digest", "agenda", "progress", "media", "quick_action",
        "capture",
    ]

    /// What each preset takes, for the Architect's instructions and refusals.
    public static let keys: [String: [String]] = [
        "stat": ["stats", "value", "label", "change", "direction", "format", "currency", "detail"],
        "list": ["items", "row_title", "detail", "meta", "leading", "tag", "open", "limit", "empty_text", "value", "label"],
        "grouped_list": ["groups", "heading", "items", "row_title", "detail", "meta", "leading", "tag", "open", "limit"],
        "table": ["rows", "columns", "limit", "empty_text", "open"],
        "chart": ["kind", "data", "over", "x", "series", "limit", "value", "label", "change", "format", "currency"],
        "digest": ["text", "heading", "max_lines"],
        "agenda": ["items", "time", "row_title", "detail", "limit", "empty_text"],
        "progress": ["value", "total", "label", "style"],
        "media": ["file", "files", "label"],
        "quick_action": ["button", "input", "show", "label"],
        "capture": ["fields", "button", "input", "show", "label"],
    ]
    static let required: [String: [String]] = [
        "list": ["items", "row_title"], "grouped_list": ["groups", "heading", "items", "row_title"],
        "table": ["rows", "columns"], "chart": ["kind", "series"], "digest": ["text"],
        "agenda": ["items", "time", "row_title"], "progress": ["value"],
        "quick_action": ["button"], "capture": ["fields", "button"],
    ]
    /// Keys the op takes beside the preset's own.
    static let widgetKeys: Set<String> = ["op", "id", "title", "summary", "icon", "size", "sample", "run_input"]

    public struct Failure: Error, Equatable {
        public var message: String
    }

    /// The widget the op describes: one `preset`, or `parts`.
    public static func expand(_ o: [String: JSONValue]) throws -> WorkflowWidget {
        let components: [WidgetComponent]
        if let parts = o["parts"] {
            if o["preset"] != nil { throw Failure(message: "takes `preset` or `parts`, not both.") }
            let stray = o.keys.filter { !widgetKeys.contains($0) && $0 != "parts" }.sorted()
            if !stray.isEmpty {
                throw Failure(
                    message: "with `parts`, put " + stray.map { "`\($0)`" }.joined(separator: ", ")
                        + " inside the part it belongs to.")
            }
            guard case .array(let list) = parts, (2...4).contains(list.count) else {
                throw Failure(message: "`parts` lists 2 to 4 presets, each {\"preset\": …, \"caption\"?: …, …its fields}.")
            }
            var all: [WidgetComponent] = []
            var roots: [JSONValue] = []
            for (index, part) in list.enumerated() {
                guard var p = part.objectValue, let name = p.removeValue(forKey: "preset")?.stringValue else {
                    throw Failure(message: "parts[\(index)] needs `preset` (\(names.joined(separator: ", "))).")
                }
                let caption = p.removeValue(forKey: "caption")
                let prefix = "p\(index + 1)_"
                if let caption, caption != .null {
                    let id = prefix + "caption"
                    all.append(
                        WidgetComponent(
                            id: id, component: "Text", properties: ["text": text(caption), "style": .string("caption")]))
                    roots.append(.string(id))
                }
                do {
                    let built = try build(name, p, prefix: prefix)
                    roots.append(.string(built[0].id))
                    all += built
                } catch let failure as Failure {
                    throw Failure(message: "parts[\(index)] (\(name)): \(failure.message)")
                }
            }
            let root = WidgetComponent(
                id: WorkflowWidget.rootID, component: "Column",
                properties: ["gap": .string("medium"), "children": .array(roots)])
            components = [root] + all
        } else {
            guard let name = o["preset"]?.stringValue else {
                throw Failure(
                    message: "needs `preset` (\(names.joined(separator: ", "))), `parts`, or a full `widget`.")
            }
            let own = o.filter { !widgetKeys.contains($0.key) && $0.key != "preset" }
            var built = try build(name, own, prefix: "")
            built[0].id = WorkflowWidget.rootID
            components = built
        }

        guard let title = o["title"]?.stringValue, !title.isEmpty else {
            throw Failure(message: "needs `title`, a few words the widget is headed with.")
        }
        let size = try o["size"].map { raw -> WorkflowWidget.Size in
            guard let s = raw.stringValue.flatMap(WorkflowWidget.Size.init) else { throw Failure(message: "`size` is half or full.") }
            return s
        }
        let defaultSize: WorkflowWidget.Size =
            components.contains { ["Table", "Timeline"].contains($0.component) } ? .full : .half
        return WorkflowWidget(
            id: o["id"]?.stringValue ?? "main",
            title: title,
            summary: o["summary"]?.stringValue,
            icon: o["icon"]?.stringValue,
            size: size ?? defaultSize,
            components: components,
            sample: o["sample"].flatMap { $0 == .null ? nil : $0 },
            runInput: o["run_input"].flatMap { $0 == .null ? nil : $0 })
    }

    /// One preset's components; the first is its root.
    static func build(_ name: String, _ o: [String: JSONValue], prefix: String) throws -> [WidgetComponent] {
        guard let own = keys[name] else {
            throw Failure(message: "`preset` must be one of \(names.joined(separator: ", ")).")
        }
        let stray = o.keys.filter { !own.contains($0) }.sorted()
        if !stray.isEmpty {
            throw Failure(
                message: "preset `\(name)` has no " + stray.map { "`\($0)`" }.joined(separator: ", ") + "; it takes "
                    + own.joined(separator: ", ") + ".")
        }
        for key in required[name] ?? [] where o[key] == nil || o[key] == .null {
            throw Failure(message: "preset `\(name)` needs `\(key)`.")
        }
        func hasTemplate(_ value: JSONValue) -> Bool {
            switch value {
            case .string(let s): return s.contains("{{")
            case .array(let list): return list.contains(where: hasTemplate)
            case .object(let o): return o.values.contains(where: hasTemplate)
            default: return false
            }
        }
        if let key = o.keys.sorted().first(where: { hasTemplate(o[$0]!) }) {
            throw Failure(
                message: "preset `\(name)` `\(key)` names a field of the workflow's output (`unread`, or `subject` "
                    + "in a row), not a `{{…}}` template.")
        }
        func id(_ local: String) -> String { prefix + local }
        func int(_ key: String, _ fallback: Int) -> JSONValue { .number(Double(o[key]?.numberValue.map(Int.init) ?? fallback)) }
        func column(_ children: [WidgetComponent], rest: [WidgetComponent] = []) -> [WidgetComponent] {
            if children.count == 1 { return children + rest }
            let main = WidgetComponent(
                id: id("main"), component: "Column",
                properties: ["gap": .string("medium"), "children": .array(children.map { .string($0.id) })])
            return [main] + children + rest
        }
        func stat(_ s: [String: JSONValue], id local: String) -> WidgetComponent {
            var stat = WidgetComponent(id: id(local), component: "Stat", properties: ["value": binding(s["value"]!)])
            if let label = s["label"] { stat.properties["label"] = text(label) }
            if let change = s["change"] { stat.properties["change"] = binding(change) }
            if let direction = s["direction"] {
                stat.properties["direction"] =
                    ["up", "down", "flat"].contains(direction.stringValue ?? "") ? direction : binding(direction)
            }
            if let format = s["format"] { stat.properties["format"] = format }
            if let currency = s["currency"] { stat.properties["currency"] = currency }
            if let detail = s["detail"] { stat.properties["detail"] = text(detail) }
            return stat
        }
        func headline() -> WidgetComponent? {
            guard let value = o["value"], value != .null else { return nil }
            return stat(o.filter { ["value", "label", "change", "direction", "format", "currency"].contains($0.key) }, id: "headline")
        }
        func item(_ local: String) -> WidgetComponent {
            var row = WidgetComponent(id: id(local), component: "Item", properties: ["title": field(o["row_title"]!)])
            if let detail = o["detail"] { row.properties["detail"] = field(detail) }
            if let meta = o["meta"] { row.properties["meta"] = field(meta) }
            if let leading = o["leading"] {
                if let s = leading.stringValue, WidgetCatalog.icons.contains(s) {
                    row.properties["leading"] = .object(["icon": .string(s)])
                } else {
                    row.properties["leading"] = field(leading)
                }
            }
            if let tag = o["tag"] {
                row.properties["tag"] = tag.objectValue?["text"] != nil ? tag : .object(["text": field(tag)])
            }
            if let open = o["open"] { row.properties["action"] = .object(["open": field(open)]) }
            return row
        }

        switch name {
        case "stat":
            var stats: [[String: JSONValue]]
            if let list = o["stats"] {
                guard case .array(let entries) = list, (1...4).contains(entries.count),
                    entries.allSatisfy({ $0.objectValue?["value"] != nil })
                else { throw Failure(message: "preset `stat` `stats` lists 1 to 4 {value, label?, change?, format?}.") }
                stats = entries.compactMap(\.objectValue)
                if o["value"] != nil { throw Failure(message: "preset `stat` takes `stats` or `value`, not both.") }
            } else {
                guard o["value"] != nil else { throw Failure(message: "preset `stat` needs `value` or `stats`.") }
                stats = [o]
            }
            for s in stats {
                let unknown = Set(s.keys).subtracting(["value", "label", "change", "direction", "format", "currency", "detail"])
                if let key = unknown.sorted().first { throw Failure(message: "a stat has no `\(key)`.") }
            }
            if stats.count == 1 { return [stat(stats[0], id: "stat")] }
            let cells = stats.enumerated().map { stat($1, id: "stat\($0 + 1)") }
            let grid = WidgetComponent(
                id: id("main"), component: "Grid",
                properties: [
                    "columns": .number(Double(min(max(stats.count, 2), 4))), "gap": .string("medium"),
                    "children": .array(cells.map { .string($0.id) }),
                ])
            return [grid] + cells
        case "list":
            var list = WidgetComponent(
                id: id("list"), component: "List",
                properties: [
                    "children": .object(["path": .string(path(o["items"]!)), "componentId": .string(id("row"))]),
                    "limit": int("limit", 5),
                ])
            if let empty = o["empty_text"]?.stringValue { list.properties["empty_text"] = .string(empty) }
            return column([headline(), list].compactMap { $0 }, rest: [item("row")])
        case "grouped_list":
            let list = WidgetComponent(
                id: id("groups"), component: "List",
                properties: [
                    "children": .object(["path": .string(path(o["groups"]!)), "componentId": .string(id("group"))]),
                    "limit": int("limit", 4),
                ])
            let group = WidgetComponent(
                id: id("group"), component: "Section",
                properties: [
                    "heading": field(o["heading"]!),
                    "children": .object([
                        "path": .string(relative(o["items"]?.stringValue ?? "")), "componentId": .string(id("row")),
                    ]),
                ])
            return [list, group, item("row")]
        case "table":
            guard let columns = o["columns"]?.arrayValue, !columns.isEmpty else {
                throw Failure(message: "preset `table` needs `columns`: field names, or {title, value, align?: start|end} objects.")
            }
            let cells: [JSONValue] = columns.map { column in
                if let name = column.stringValue {
                    return .object(["title": .string(heading(name)), "value": field(column)])
                }
                guard var c = column.objectValue, let value = c["value"] else { return column }
                c["value"] = field(value)
                if c["title"] == nil, let name = value.stringValue { c["title"] = .string(heading(name)) }
                return .object(c)
            }
            var table = WidgetComponent(
                id: id("table"), component: "Table",
                properties: ["rows": .string(path(o["rows"]!)), "columns": .array(cells), "limit": int("limit", 5)])
            if let empty = o["empty_text"]?.stringValue { table.properties["empty_text"] = .string(empty) }
            if let open = o["open"] { table.properties["action"] = .object(["open": field(open)]) }
            return [table]
        case "chart":
            let series: [JSONValue]
            switch o["series"]! {
            case .string(let name): series = [.object(["value": .string(relative(name))])]
            case .array(let list):
                series = list.map { entry in
                    if let name = entry.stringValue { return .object(["value": .string(relative(name))]) }
                    guard var s = entry.objectValue, let value = s["value"]?.stringValue else { return entry }
                    s["value"] = .string(relative(value))
                    return .object(s)
                }
            default: series = [o["series"]!]
            }
            var chart = WidgetComponent(
                id: id("chart"), component: "Chart",
                properties: ["kind": o["kind"]!, "series": .array(series), "limit": int("limit", 30)])
            if o["over"]?.stringValue == "runs" {
                chart.properties["over"] = .string("runs")
            } else if let data = o["data"] {
                chart.properties["data"] = .string(path(data))
            } else {
                throw Failure(message: "preset `chart` needs `data`, the array to draw, or `\"over\": \"runs\"`.")
            }
            if let x = o["x"]?.stringValue { chart.properties["x"] = .string(relative(x)) }
            return column([headline(), chart].compactMap { $0 })
        case "digest":
            let markdown = WidgetComponent(
                id: id("text"), component: "Markdown",
                properties: ["text": binding(o["text"]!), "max_lines": int("max_lines", 8)])
            guard let heading = o["heading"] else { return [markdown] }
            let section = WidgetComponent(
                id: id("section"), component: "Section",
                properties: ["heading": text(heading), "children": .array([.string(markdown.id)])])
            return [section, markdown]
        case "agenda":
            var timeline = WidgetComponent(
                id: id("agenda"), component: "Timeline",
                properties: [
                    "items": .string(path(o["items"]!)), "time": field(o["time"]!), "title": field(o["row_title"]!),
                    "limit": int("limit", 5),
                ])
            if let detail = o["detail"] { timeline.properties["detail"] = field(detail) }
            if let empty = o["empty_text"]?.stringValue { timeline.properties["empty_text"] = .string(empty) }
            return [timeline]
        case "progress":
            var progress = WidgetComponent(id: id("progress"), component: "Progress", properties: ["value": binding(o["value"]!)])
            if let total = o["total"] { progress.properties["total"] = total.numberValue != nil ? total : binding(total) }
            if let label = o["label"] { progress.properties["label"] = text(label) }
            if let style = o["style"] { progress.properties["style"] = style }
            return [progress]
        case "media":
            if let file = o["file"] {
                return [
                    WidgetComponent(
                        id: id("image"), component: "Image", properties: ["file": binding(file), "aspect": .string("wide")])
                ]
            }
            guard let files = o["files"] else { throw Failure(message: "preset `media` needs `file` or `files`.") }
            let chip = WidgetComponent(
                id: id("file"), component: "FileChip",
                properties: ["file": .object(["@path": .string("")])].merging(
                    o["label"].map { ["label": field($0)] } ?? [:], uniquingKeysWith: { $1 }))
            let list = WidgetComponent(
                id: id("files"), component: "List",
                properties: [
                    "children": .object(["path": .string(path(files)), "componentId": .string(chip.id)]),
                    "limit": .number(5),
                ])
            return [list, chip]
        case "quick_action", "capture":
            var run: [String: JSONValue] = [:]
            if let input = o["input"] {
                guard case .object = input else { throw Failure(message: "preset `\(name)` `input` is an object of input values.") }
                run["input"] = input
            }
            if name == "capture" {
                guard case .array(let fields)? = o["fields"], !fields.isEmpty else {
                    throw Failure(message: "preset `capture` needs `fields`: input names (each takes its label, type and choices from that input), or {name, label?, placeholder?, kind?: text|choice|toggle, options?}.")
                }
                run["fields"] = .array(fields)
            }
            let button = WidgetComponent(
                id: id("button"), component: "Button",
                properties: ["label": text(o["button"]!), "style": .string("primary"), "action": .object(["run": .object(run)])])
            guard let show = o["show"], show != .null else {
                if o["label"] != nil, o["label"] != .null {
                    throw Failure(message: "preset `\(name)` `label` names the `show` value; add `show` or leave `label` out.")
                }
                return [button]
            }
            let result = WidgetComponent(
                id: id("result"), component: "Markdown", properties: ["text": binding(show), "max_lines": .number(5)])
            guard let label = o["label"], label != .null else { return column([result, button]) }
            let caption = WidgetComponent(
                id: id("label"), component: "Text", properties: ["text": text(label), "style": .string("caption")])
            return column([caption, result, button])
        default:
            return []
        }
    }

    // MARK: Values

    /// A value read from the output: a field (`unread`, `/unread`,
    /// `stats.unread`), a `${…}` text, or a path or call written out.
    static func binding(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value else { return value }
        if s.contains("${") { return formatString(s) }
        return .object(["@path": .string(path(value))])
    }

    /// A field of the current row: `subject`, or a `${…}` text.
    static func field(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value else { return value }
        if s.contains("${") { return formatString(s) }
        return .object(["@path": .string(relative(s))])
    }

    /// Words shown as written, with any `${…}` filled in.
    static func text(_ value: JSONValue) -> JSONValue {
        guard case .string(let s) = value, s.contains("${") else { return value }
        return formatString(s)
    }

    static func formatString(_ s: String) -> JSONValue {
        .object(["@call": .string("formatString"), "value": .string(s)])
    }

    /// A pointer into the output; a bare or dotted field is made one.
    static func path(_ value: JSONValue) -> String {
        var s = (value.stringValue ?? "").trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("@") { s.removeFirst() }
        if s.hasPrefix("/") { return s }
        return "/" + s.replacingOccurrences(of: ".", with: "/")
    }

    static func relative(_ s: String) -> String {
        var s = s.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("@") { s.removeFirst() }
        while s.hasPrefix("/") { s.removeFirst() }
        return s.replacingOccurrences(of: ".", with: "/")
    }

    /// A column heading from a field name: `amount_due` → `Amount due`.
    static func heading(_ name: String) -> String {
        WidgetRunField.heading(relative(name).split(separator: "/").last.map(String.init) ?? name)
    }
}
