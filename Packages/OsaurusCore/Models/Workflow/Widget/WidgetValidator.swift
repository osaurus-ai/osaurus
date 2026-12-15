//
//  WidgetValidator.swift
//  osaurus
//
//  Checks a workflow's widgets. Their shape: the catalog, ids, one
//  `root`, children, the limits; a widget whose shape fails is unreadable
//  and is never drawn or imported. Their paths: every `@path` exists in
//  the workflow's `output_schema` with a type its component accepts,
//  every `run` input exists in `input_schema`, and `sample` matches the
//  output schema. Any of those blocks a save, so a saved widget always
//  agrees with the workflow it shows. Lints never block.
//
//  Messages are written for the Architect, which reads them in the
//  draft's `issues`; `kind` carries what a screen needs to say it in the
//  person's words.
//

import Foundation

public struct WidgetIssue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The widget's shape: unknown component or property, ids, limits.
        case shape
        /// `path` reads `field`, which the workflow does not return.
        case missingField(componentType: String, path: String, field: String)
        /// `path` holds a value of the wrong type for its component.
        case wrongType(componentType: String, path: String)
        /// A `run` action or `run_input` passes an input the workflow does
        /// not take.
        case runInput(name: String)
        /// `sample` does not match the output schema.
        case sample
        /// Worth fixing, never blocking.
        case lint
    }

    public var widgetID: String?
    public var componentID: String?
    public var kind: Kind
    public var message: String

    public init(widgetID: String? = nil, componentID: String? = nil, kind: Kind = .shape, _ message: String) {
        self.widgetID = widgetID
        self.componentID = componentID
        self.kind = kind
        self.message = message
    }

    /// Whether the issue leaves the widget unreadable.
    public var isShape: Bool { kind == .shape }

    /// Whether the issue stops the workflow from saving.
    public var blocksSave: Bool { kind != .lint }

    /// The issue as a draft issue the Architect reads.
    var workflowIssue: WorkflowIssue {
        var place = "widget"
        if let widgetID { place += " `\(widgetID)`" }
        if let componentID { place += ", component `\(componentID)`" }
        return WorkflowIssue("\(place): \(message)")
    }

    func on(_ widgetID: String) -> WidgetIssue {
        var copy = self
        copy.widgetID = widgetID
        return copy
    }
}

public enum WidgetValidator {
    /// Every problem with the widgets on `definition`. `raw` is the
    /// `widgets` array as written, when there is one, so keys this build
    /// drops while decoding are named too.
    public static func issues(_ definition: WorkflowDefinition, raw: [JSONValue]? = nil) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        let widgets = definition.widgets
        if widgets.count > WorkflowWidget.maximumWidgets {
            out.append(WidgetIssue("\(widgets.count) widgets; a workflow has at most \(WorkflowWidget.maximumWidgets)"))
        }
        var seen = Set<String>()
        for (index, widget) in widgets.enumerated() {
            if !seen.insert(widget.id).inserted { out.append(WidgetIssue(widgetID: widget.id, "two widgets have this id")) }
            let rawWidget = raw.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            out += issues(widget, definition: definition, raw: rawWidget)
        }
        return out
    }

    /// Every problem with one widget on `definition`.
    public static func issues(
        _ widget: WorkflowWidget, definition: WorkflowDefinition, raw: JSONValue? = nil
    ) -> [WidgetIssue] {
        let shape = shapeIssues(widget, raw: raw)
        let rest = shape.isEmpty ? bindingIssues(widget, definition: definition) + lints(widget, definition: definition) : []
        return (shape + rest).map { $0.on(widget.id) }
    }

    /// The widget read from JSON, when it can be: it decodes and its shape
    /// holds.
    public static func read(_ raw: JSONValue) -> (widget: WorkflowWidget?, issues: [WidgetIssue]) {
        let widget: WorkflowWidget
        do {
            widget = try WorkflowWidget.decode(raw)
        } catch {
            return (nil, [WidgetIssue(widgetID: raw.objectValue?["id"]?.stringValue, decodingMessage(error))])
        }
        let shape = shapeIssues(widget, raw: raw).map { $0.on(widget.id) }
        return (shape.isEmpty ? widget : nil, shape)
    }

    static func decodingMessage(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _):
            return "the widget needs `\(key.stringValue)`"
        case DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return "`\(path)` has the wrong type: \(ctx.debugDescription)"
        case DecodingError.dataCorrupted(let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            if path == "size" { return "`size` must be half or full" }
            return ctx.debugDescription
        default:
            return "the widget could not be read: \(error.localizedDescription)"
        }
    }

    // MARK: - Shape

    public static func shapeIssues(_ widget: WorkflowWidget, raw: JSONValue? = nil) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        func add(_ message: String, at id: String? = nil) { out.append(WidgetIssue(componentID: id, message)) }

        if let keys = raw?.objectValue?.keys {
            for key in keys.sorted() where !WorkflowWidget.fieldNames.contains(key) {
                add("unknown field `\(key)`; a widget has \(WorkflowWidget.fieldNames.sorted().joined(separator: ", "))")
            }
        }
        if !WidgetCatalog.isValidID(widget.id) {
            add("`id` must start with a letter or _ and use letters, digits, _ and - (64 at most)")
        }
        if widget.catalog != WorkflowWidget.catalogID { add("`catalog` must be `\(WorkflowWidget.catalogID)`") }
        let title = widget.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { add("`title` is empty") }
        if title.count > 40 { add("`title` is longer than 40 characters") }
        if let summary = widget.summary, summary.count > 120 { add("`summary` is longer than 120 characters") }
        if let icon = widget.icon, !WidgetCatalog.icons.contains(icon) { add("`icon` `\(icon)` is not an allowed symbol") }
        if let input = widget.runInput, input.objectValue == nil { add("`run_input` must be an object of input values") }
        if widget.components.isEmpty { add("`components` is empty") }
        if widget.components.count > WorkflowWidget.maximumComponents {
            add("\(widget.components.count) components; the most is \(WorkflowWidget.maximumComponents)")
        }
        if let data = try? JSONEncoder().encode(widget), data.count > WorkflowWidget.maximumBytes {
            add("the widget is \(data.count / 1024) KB; the most is \(WorkflowWidget.maximumBytes / 1024) KB")
        }

        var byID: [String: WidgetComponent] = [:]
        for component in widget.components {
            if !WidgetCatalog.isValidID(component.id) {
                add("id must start with a letter or _ and use letters, digits, _ and - (64 at most)", at: component.id)
            }
            if byID[component.id] != nil { add("id is used twice", at: component.id) }
            byID[component.id] = component
            out += componentIssues(component)
        }
        if !widget.components.isEmpty, byID[WorkflowWidget.rootID] == nil {
            add("no component has the id `root`; the widget draws from it")
        }

        for component in widget.components {
            for child in references(component) where byID[child] == nil {
                add("names `\(child)`, which is not a component", at: component.id)
            }
        }
        out += cycleAndDepthIssues(byID: byID)
        return out
    }

    /// The ids a component names: its children or its template.
    static func references(_ component: WidgetComponent) -> [String] {
        switch component.children {
        case .ids(let list)?: return list
        case .template(_, let id)?: return [id]
        case nil: return []
        }
    }

    static func cycleAndDepthIssues(byID: [String: WidgetComponent]) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        var reported = Set<String>()
        func visit(_ id: String, depth: Int, stack: [String]) {
            guard let component = byID[id] else { return }
            if stack.contains(id) {
                if reported.insert("cycle." + id).inserted {
                    out.append(WidgetIssue(componentID: id, "contains itself (\((stack + [id]).joined(separator: " → ")))"))
                }
                return
            }
            if depth > WorkflowWidget.maximumDepth {
                if reported.insert("depth").inserted {
                    out.append(WidgetIssue(componentID: id, "nests deeper than \(WorkflowWidget.maximumDepth) levels"))
                }
                return
            }
            for child in references(component) { visit(child, depth: depth + 1, stack: stack + [id]) }
        }
        visit(WorkflowWidget.rootID, depth: 1, stack: [])
        return out
    }

    // MARK: Components

    static func componentIssues(_ component: WidgetComponent) -> [WidgetIssue] {
        guard let spec = WidgetCatalog.components[component.component] else {
            let hint: String
            switch component.component {
            case "Tabs": hint = "; Tabs is not in osaurus.home/1, use Section"
            case "TextField", "Choice", "Toggle", "Checklist":
                hint = "; inputs are fields of a `run` action: {\"run\": {\"fields\": [\"<input>\"]}}"
            default: hint = ""
            }
            return [
                WidgetIssue(
                    componentID: component.id,
                    "`\(component.component)` is not in the catalog\(hint); use one of \(WidgetCatalog.componentOrder.joined(separator: ", "))"
                )
            ]
        }
        var out: [WidgetIssue] = []
        func add(_ message: String) { out.append(WidgetIssue(componentID: component.id, message)) }
        for key in component.properties.keys.sorted() where spec.properties[key] == nil {
            let known = spec.properties.keys.sorted()
            add("\(component.component) has no `\(key)`; it takes \(known.joined(separator: ", "))")
        }
        for key in spec.required.sorted() where component.properties[key] == nil {
            add("\(component.component) needs `\(key)`")
        }
        for (key, kind) in spec.properties.sorted(by: { $0.key < $1.key }) {
            guard let value = component.properties[key] else { continue }
            if let problem = propertyProblem(value, kind) { add("`\(key)` \(problem)") }
        }
        if component.component == "Chart" {
            let over = component["over"] != nil
            if over == (component["data"] != nil) { add("Chart needs either `data` or `\"over\": \"runs\"`, not both") }
            if component.string("kind") != "donut", component["x"] == nil, !over { add("Chart needs `x`, the field along the bottom") }
        }
        return out
    }

    /// What is wrong with `value` as a property of `kind`, or nil.
    static func propertyProblem(_ value: JSONValue, _ kind: WidgetCatalog.Property) -> String? {
        switch kind {
        case .value:
            return valueProblem(value)
        case .text, .agent:
            guard case .string(let s) = value else { return "must be text" }
            return s.count > 200 ? "is longer than 200 characters" : nil
        case .field:
            guard case .string(let s) = value else { return "must be a field of each row, such as \"date\"" }
            return WidgetPointer.isAbsolute(s) ? "names a field of each row, without a leading /" : nil
        case .path:
            guard let s = value.stringValue, WidgetPointer.isAbsolute(s) else {
                return "must be a path into the output, such as \"/items\""
            }
            return nil
        case .int(let range):
            guard let n = value.numberValue, n.rounded() == n, range.contains(Int(n)) else {
                return "must be a whole number from \(range.lowerBound) to \(range.upperBound)"
            }
            return nil
        case .oneOf(let options):
            guard let s = value.stringValue, options.contains(s) else { return "must be one of \(options.joined(separator: ", "))" }
            return nil
        case .children(let templateOnly):
            switch value {
            case .array(let list) where !templateOnly:
                if list.count > WorkflowWidget.maximumRows { return "lists more than \(WorkflowWidget.maximumRows) children" }
                return list.allSatisfy({ $0.stringValue != nil }) ? nil : "must list component ids"
            case .object(let o):
                guard Set(o.keys) == ["path", "componentId"], let path = o["path"]?.stringValue,
                    o["componentId"]?.stringValue != nil
                else { return "must be {\"path\": …, \"componentId\": …}" }
                return path.isEmpty ? "`path` is empty" : nil
            default:
                return templateOnly
                    ? "must be {\"path\": …, \"componentId\": …}"
                    : "must be a list of ids or {\"path\": …, \"componentId\": …}"
            }
        case .icon:
            guard let s = value.stringValue, WidgetCatalog.icons.contains(s) else { return "is not an allowed symbol" }
            return nil
        case .direction:
            if let s = value.stringValue { return ["up", "down", "flat"].contains(s) ? nil : "must be up, down or flat" }
            return valueProblem(value)
        case .keyValueItems:
            switch value {
            case .array(let list):
                if list.isEmpty || list.count > 20 { return "must list 1 to 20 pairs" }
                for item in list {
                    guard case .object(let o) = item, Set(o.keys) == ["label", "value"] else {
                        return "items must each be {\"label\": …, \"value\": …}"
                    }
                    if let problem = valueProblem(o["label"]!) ?? valueProblem(o["value"]!) { return problem }
                }
                return nil
            case .object(let o):
                guard Set(o.keys) == ["path", "label", "value"], let path = o["path"]?.stringValue,
                    WidgetPointer.isAbsolute(path)
                else { return "must be a list of pairs or {\"path\": \"/…\", \"label\": …, \"value\": …}" }
                return valueProblem(o["label"]!) ?? valueProblem(o["value"]!)
            default:
                return "must be a list of pairs or {\"path\": \"/…\", \"label\": …, \"value\": …}"
            }
        case .columns:
            guard case .array(let list) = value, (1...6).contains(list.count) else { return "must list 1 to 6 columns" }
            for column in list {
                guard case .object(let o) = column, o["title"]?.stringValue != nil, let cell = o["value"],
                    Set(o.keys).isSubset(of: ["title", "value", "align"])
                else { return "columns must each be {\"title\": …, \"value\": …, \"align\"?: …}" }
                if let align = o["align"], !["start", "end"].contains(align.stringValue ?? "") {
                    return "column `align` must be start or end"
                }
                if let problem = valueProblem(cell) { return problem }
            }
            return nil
        case .series:
            guard case .array(let list) = value, (1...6).contains(list.count) else { return "must list 1 to 6 series" }
            for series in list {
                guard case .object(let o) = series, let field = o["value"]?.stringValue,
                    Set(o.keys).isSubset(of: ["value", "label"]), o["label"].map({ $0.stringValue != nil }) ?? true
                else { return "series must each be {\"value\": \"<field>\", \"label\"?: …}" }
                if WidgetPointer.isAbsolute(field) { return "a series `value` names a field of each row, without a leading /" }
            }
            return nil
        case .action:
            return actionProblem(value)
        case .leading:
            if case .object(let o) = value, o.keys.contains("icon") {
                guard o.count == 1, let icon = o["icon"]?.stringValue, WidgetCatalog.icons.contains(icon) else {
                    return "`icon` is not an allowed symbol"
                }
                return nil
            }
            return valueProblem(value)
        case .tag:
            guard case .object(let o) = value, let text = o["text"], Set(o.keys).isSubset(of: ["text", "tone"]) else {
                return "must be {\"text\": …, \"tone\"?: …}"
            }
            if let tone = o["tone"], !WidgetCatalog.tones.contains(tone.stringValue ?? "") {
                return "tone must be one of \(WidgetCatalog.tones.joined(separator: ", "))"
            }
            return valueProblem(text)
        }
    }

    /// A literal, a path, or a function call with valid arguments.
    static func valueProblem(_ value: JSONValue) -> String? {
        switch value {
        case .string, .number, .bool, .null:
            return nil
        case .object(let o):
            if o["@path"] != nil {
                guard o.count == 1, o["@path"]?.stringValue != nil else { return "a path is {\"@path\": \"/…\"}" }
                return nil
            }
            if let name = o["@call"] {
                guard let name = name.stringValue, let allowed = WidgetCatalog.functionArguments[name] else {
                    return "`@call` must be one of \(WidgetCatalog.functions.sorted().joined(separator: ", "))"
                }
                let args = o.filter { $0.key != "@call" }
                if args["args"] != nil, !allowed.contains("args") {
                    return "write \(name)'s arguments beside `@call`, not under `args`"
                }
                if let key = Set(args.keys).subtracting(allowed).sorted().first {
                    return "\(name) has no `\(key)`; it takes \(allowed.sorted().joined(separator: ", "))"
                }
                for (key, arg) in args.sorted(by: { $0.key < $1.key }) {
                    if key == "values" {
                        guard case .array(let list) = arg, !list.isEmpty else { return "\(name) `values` must be a list" }
                        for element in list { if let problem = valueProblem(element) { return problem } }
                    } else if let problem = valueProblem(arg) {
                        return problem
                    }
                }
                let needs: [String: String] = [
                    "formatString": "value", "formatNumber": "value", "formatCurrency": "value", "formatDate": "value",
                    "pluralize": "count", "and": "values", "or": "values", "not": "value",
                ]
                if let need = needs[name], args[need] == nil { return "\(name) needs `\(need)`" }
                if name == "pluralize", args["other"] == nil { return "pluralize needs `other`" }
                return nil
            }
            return "must be text, a number, {\"@path\": …} or {\"@call\": …}"
        case .array:
            return "must be text, a number, {\"@path\": …} or {\"@call\": …}"
        }
    }

    static func actionProblem(_ value: JSONValue) -> String? {
        guard case .object(let o) = value, o.count == 1, let (verb, body) = o.first,
            WidgetCatalog.actions.contains(verb)
        else { return "must be {\"open\": …}, {\"run\": {…}} or {\"ask\": {…}}" }
        switch verb {
        case "open":
            if let problem = valueProblem(body) { return problem }
            if case .string(let target) = body, WidgetAction.open(target) == nil {
                return "opens only https links, osaurus:// pages (home, workflows, chats, settings) and files the run produced"
            }
            return nil
        case "run":
            guard case .object(let spec) = body, Set(spec.keys).isSubset(of: ["input", "fields"]) else {
                return "run is {\"input\"?: {…}, \"fields\"?: […]}"
            }
            if let input = spec["input"] {
                guard case .object(let values) = input else { return "run `input` must be an object" }
                for field in values.values { if let problem = valueProblem(field) { return problem } }
            }
            if let fields = spec["fields"] {
                guard case .array(let list) = fields, (1...6).contains(list.count) else { return "run `fields` lists 1 to 6 inputs" }
                for field in list {
                    if field.stringValue != nil { continue }
                    guard case .object(let f) = field, f["name"]?.stringValue != nil,
                        Set(f.keys).isSubset(of: ["name", "label", "kind", "options", "placeholder"])
                    else { return "a field is an input's name or {\"name\": …, \"label\"?, \"kind\"?, \"options\"?, \"placeholder\"?}" }
                    if let kind = f["kind"], !WidgetCatalog.fieldKinds.contains(kind.stringValue ?? "") {
                        return "a field's `kind` must be one of \(WidgetCatalog.fieldKinds.joined(separator: ", ")); leave `kind` out and the field follows its input's own type"
                    }
                    if let options = f["options"] {
                        guard case .array(let list) = options, (2...8).contains(list.count) else {
                            return "a field's `options` lists 2 to 8 choices"
                        }
                        for option in list {
                            switch option {
                            case .string, .number, .bool: continue
                            case .object(let o) where Set(o.keys) == ["label", "value"] && o["label"]?.stringValue != nil:
                                continue
                            default: return "an option is text, a number, true/false, or {\"label\": …, \"value\": …}"
                            }
                        }
                    }
                }
            }
            return nil
        default:
            guard case .object(let spec) = body, Set(spec.keys).isSubset(of: ["agent", "message"]),
                let agent = spec["agent"]?.stringValue, !agent.isEmpty
            else { return "ask is {\"agent\": \"<name>\", \"message\"?: …}" }
            return spec["message"].flatMap(valueProblem)
        }
    }

    // MARK: - Paths

    /// What the output schema says about a path.
    enum Lookup: Equatable {
        case found(JSONValue)
        /// The schema does not say; nothing to check.
        case unknown
        case missing(field: String)
    }

    struct Scope {
        var output: JSONValue
        var inputs: JSONValue
        /// The current item's schema inside a repeated component; `.unknown`
        /// when the array's items are not described.
        var item: Lookup?
    }

    public static func bindingIssues(_ widget: WorkflowWidget, definition: WorkflowDefinition) -> [WidgetIssue] {
        var byID: [String: WidgetComponent] = [:]
        for component in widget.components where byID[component.id] == nil { byID[component.id] = component }
        let base = Scope(output: definition.outputSchema, inputs: definition.inputSchema, item: nil)
        var out: [WidgetIssue] = []
        var seen = Set<String>()
        func record(_ issue: WidgetIssue) {
            if seen.insert("\(issue.componentID ?? "")|\(issue.message)").inserted { out.append(issue) }
        }
        var visiting = Set<String>()
        func visit(_ id: String, _ scope: Scope, depth: Int) {
            guard depth <= WorkflowWidget.maximumDepth + 1, let component = byID[id], visiting.insert(id).inserted else { return }
            defer { visiting.remove(id) }
            for issue in componentBindingIssues(component, scope) { record(issue) }
            switch component.children {
            case .ids(let list)?:
                for child in list { visit(child, scope, depth: depth + 1) }
            case .template(let path, let child)?:
                var inner = scope
                inner.item = itemSchema(atPath: path, scope)
                visit(child, inner, depth: depth + 1)
            case nil:
                break
            }
        }
        visit(WorkflowWidget.rootID, base, depth: 1)

        if let input = widget.runInput?.objectValue {
            let declared = definition.inputSchema.objectValue?["properties"]?.objectValue
            for name in input.keys.sorted() where declared?[name] == nil {
                record(WidgetIssue(kind: .runInput(name: name), "`run_input` has `\(name)`, which input_schema does not have"))
            }
        }
        if let sample = widget.sample {
            let problems = JSONSchemaValidator.validate(sample, against: definition.outputSchema)
            if let first = problems.first {
                record(WidgetIssue(kind: .sample, "`sample` does not match output_schema: \(first)"))
            }
        }
        return out
    }

    static func componentBindingIssues(_ component: WidgetComponent, _ scope: Scope) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        let type = component.component
        func check(_ value: JSONValue?, expect: Set<String>? = nil, scope: Scope = scope) {
            guard let value else { return }
            for path in paths(in: value) {
                let direct = WidgetResolver.bindingPath(value) == path ? expect : nil
                if let issue = pathIssue(path, scope, componentID: component.id, type: type, expect: direct) {
                    out.append(issue)
                }
            }
        }
        func checkArray(_ path: String?) -> Lookup? {
            guard let path else { return nil }
            if let issue = pathIssue(path, scope, componentID: component.id, type: type, expect: ["array"]) {
                out.append(issue)
                return nil
            }
            return itemSchema(atPath: path, scope)
        }
        func checkField(_ field: String?, in item: Lookup?) {
            guard let field, let item, case .found(let schema) = item else { return }
            if case .missing(let name) = walk(schema, WidgetPointer.tokens(field)) {
                out.append(
                    WidgetIssue(
                        componentID: component.id, kind: .missingField(componentType: type, path: field, field: name),
                        "reads `\(field)` from each row, which the rows do not have"))
            }
        }

        let textLike: Set<String> = ["string", "number", "integer", "boolean", "array", "null"]
        check(component["visible"])
        switch type {
        case "Stat":
            check(component["value"], expect: ["number", "integer", "string"])
            for key in ["label", "detail", "change", "direction", "currency"] { check(component[key], expect: textLike) }
        case "Progress":
            check(component["value"], expect: ["number", "integer"])
            check(component["total"], expect: ["number", "integer"])
            check(component["label"], expect: textLike)
        case "Image", "FileChip":
            check(component["file"], expect: ["string"])
            check(component["label"], expect: textLike)
        case "KeyValue":
            if case .object(let o)? = component["items"], let path = o["path"]?.stringValue {
                var inner = scope
                inner.item = checkArray(path)
                check(o["label"], expect: textLike, scope: inner)
                check(o["value"], expect: textLike, scope: inner)
            } else if case .array(let list)? = component["items"] {
                for pair in list {
                    check(pair.objectValue?["label"], expect: textLike)
                    check(pair.objectValue?["value"], expect: textLike)
                }
            }
        case "Table":
            var inner = scope
            inner.item = checkArray(component.string("rows"))
            for column in component["columns"]?.arrayValue ?? [] {
                check(column.objectValue?["value"], expect: textLike, scope: inner)
            }
            if let action = component["action"] { out += actionIssues(action, component: component, inner) }
        case "Chart":
            let item: Lookup?
            if component["over"] != nil {
                item = .found(WidgetRunRows.schema(output: scope.output))
            } else {
                item = checkArray(component.string("data"))
            }
            checkField(component.string("x"), in: item)
            for series in component["series"]?.arrayValue ?? [] { checkField(series.objectValue?["value"]?.stringValue, in: item) }
        case "Timeline":
            var inner = scope
            inner.item = checkArray(component.string("items"))
            check(component["time"], expect: textLike, scope: inner)
            check(component["title"], expect: textLike, scope: inner)
            check(component["detail"], expect: textLike, scope: inner)
        case "List", "Column", "Row", "Grid", "Section":
            if case .template(let path, _)? = component.children { _ = checkArray(path) }
            check(component["heading"], expect: textLike)
        case "Item":
            for key in ["title", "detail", "meta"] { check(component[key], expect: textLike) }
            if let leading = component["leading"], leading.objectValue?["icon"] == nil { check(leading, expect: textLike) }
            check(component["tag"]?.objectValue?["text"], expect: textLike)
            if let action = component["action"] { out += actionIssues(action, component: component, scope) }
        case "Button", "Link":
            check(component["label"], expect: textLike)
            if let action = component["action"] { out += actionIssues(action, component: component, scope) }
        case "Avatar":
            check(component["name"], expect: textLike)
        default:
            check(component["text"], expect: textLike)
        }
        return out
    }

    static func actionIssues(_ action: JSONValue, component: WidgetComponent, _ scope: Scope) -> [WidgetIssue] {
        guard case .object(let o) = action, let (verb, body) = o.first else { return [] }
        var out: [WidgetIssue] = []
        func check(_ value: JSONValue?) {
            guard let value else { return }
            for path in paths(in: value) {
                if let issue = pathIssue(path, scope, componentID: component.id, type: component.component, expect: nil) {
                    out.append(issue)
                }
            }
        }
        switch verb {
        case "open": check(body)
        case "ask": check(body.objectValue?["message"])
        case "run":
            let declared = scope.inputs.objectValue?["properties"]?.objectValue
            func needInput(_ name: String) {
                guard let declared, declared[name] == nil else { return }
                out.append(
                    WidgetIssue(
                        componentID: component.id, kind: .runInput(name: name),
                        "runs the workflow with `\(name)`, which input_schema does not have"))
            }
            for (name, value) in (body.objectValue?["input"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
                needInput(name)
                check(value)
            }
            for field in body.objectValue?["fields"]?.arrayValue ?? [] {
                if let name = field.stringValue ?? field.objectValue?["name"]?.stringValue { needInput(name) }
            }
        default: break
        }
        return out
    }

    /// The pointers into the output a widget reads from the top: bindings
    /// written with a leading `/`, array `path` properties and repeat
    /// templates. Rows inside a repeat are left out.
    public static func absolutePaths(_ widget: WorkflowWidget) -> [String] {
        var out: [String] = []
        func visit(_ value: JSONValue) {
            out += paths(in: value)
            switch value {
            case .object(let fields): fields.keys.sorted().forEach { visit(fields[$0]!) }
            case .array(let list): list.forEach(visit)
            default: break
            }
        }
        for component in widget.components {
            let spec = WidgetCatalog.components[component.component]
            if case .template(let path, _) = component.children { out.append(path) }
            for key in component.properties.keys.sorted() where key != "children" {
                let value = component.properties[key]!
                if spec?.properties[key] == .path, let path = value.stringValue { out.append(path) }
                visit(value)
            }
        }
        var seen: Set<String> = []
        return out.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
    }

    /// Every path a value reads: its own, its function's arguments, and
    /// the `${…}` paths of `formatString` and `pluralize` templates.
    static func paths(in value: JSONValue) -> [String] {
        if let path = WidgetResolver.bindingPath(value) { return [path] }
        guard let (name, args) = WidgetResolver.call(value) else { return [] }
        var out: [String] = []
        for key in args.keys.sorted() {
            let arg = args[key]!
            if case .array(let list) = arg {
                for element in list { out += paths(in: element) }
                continue
            }
            out += paths(in: arg)
            if ["formatString", "pluralize"].contains(name), case .string(let template) = arg {
                out += WidgetResolver.interpolatedPaths(template)
            }
        }
        return out
    }

    static func pathIssue(
        _ path: String, _ scope: Scope, componentID: String, type: String, expect: Set<String>?
    ) -> WidgetIssue? {
        let lookup: Lookup
        if WidgetPointer.isAbsolute(path) {
            lookup = walk(scope.output, WidgetPointer.tokens(path))
        } else {
            guard let item = scope.item else {
                return WidgetIssue(
                    componentID: componentID,
                    "reads `\(path)` outside a repeated list; start it with / to read the output, or put it under a List")
            }
            switch item {
            case .found(let schema): lookup = walk(schema, WidgetPointer.tokens(path))
            default: lookup = .unknown
            }
        }
        switch lookup {
        case .missing(let field):
            let source = WidgetPointer.isAbsolute(path) ? "output_schema" : "each row"
            return WidgetIssue(
                componentID: componentID, kind: .missingField(componentType: type, path: path, field: field),
                "reads `\(path)`, but \(source) has no `\(field)`")
        case .found(let schema):
            guard let expect, let types = schemaTypes(schema), types.isDisjoint(with: expanded(expect)) else { return nil }
            return WidgetIssue(
                componentID: componentID, kind: .wrongType(componentType: type, path: path),
                "reads `\(path)`, a \(types.sorted().joined(separator: "/")); \(type) needs \(expect.sorted().joined(separator: " or "))")
        case .unknown:
            return nil
        }
    }

    /// `integer` is a `number`.
    static func expanded(_ types: Set<String>) -> Set<String> {
        types.contains("number") ? types.union(["integer"]) : types
    }

    static func itemSchema(atPath path: String, _ scope: Scope) -> Lookup {
        let lookup: Lookup
        if WidgetPointer.isAbsolute(path) {
            lookup = walk(scope.output, WidgetPointer.tokens(path))
        } else if case .found(let schema)? = scope.item {
            lookup = walk(schema, WidgetPointer.tokens(path))
        } else {
            lookup = .unknown
        }
        guard case .found(let array) = lookup, let items = array.objectValue?["items"], !items.isEmptySchema else {
            return .unknown
        }
        return .found(items)
    }

    /// Follows `tokens` down a schema's properties and items.
    static func walk(_ schema: JSONValue, _ tokens: [String]) -> Lookup {
        guard let token = tokens.first else { return .found(schema) }
        guard case .object(let o) = schema else { return .unknown }
        for key in ["anyOf", "oneOf"] {
            guard let branches = o[key]?.arrayValue else { continue }
            var sawUnknown = false
            var missing: Lookup?
            for branch in branches {
                switch walk(branch, tokens) {
                case .found(let s): return .found(s)
                case .unknown: sawUnknown = true
                case let m: missing = missing ?? m
                }
            }
            return sawUnknown ? .unknown : (missing ?? .unknown)
        }
        let types = schemaTypes(schema) ?? []
        if let props = o["properties"]?.objectValue {
            if let next = props[token] { return walk(next, Array(tokens.dropFirst())) }
            if case .object(let extra)? = o["additionalProperties"] { return walk(.object(extra), Array(tokens.dropFirst())) }
            return .missing(field: token)
        }
        if types.contains("array") || o["items"] != nil {
            guard Int(token) != nil else { return .missing(field: token) }
            guard let items = o["items"], !items.isEmptySchema else { return .unknown }
            return walk(items, Array(tokens.dropFirst()))
        }
        if !types.isEmpty, types.isDisjoint(with: ["object", "array"]) { return .missing(field: token) }
        return .unknown
    }

    /// The types a schema allows, nil when it does not say.
    static func schemaTypes(_ schema: JSONValue) -> Set<String>? {
        guard case .object(let o) = schema else { return nil }
        switch o["type"] {
        case .string(let t)?: return [t]
        case .array(let list)?: return Set(list.compactMap(\.stringValue))
        default: break
        }
        for key in ["anyOf", "oneOf"] {
            guard let branches = o[key]?.arrayValue else { continue }
            var all = Set<String>()
            for branch in branches {
                guard let types = schemaTypes(branch) else { return nil }
                all.formUnion(types)
            }
            return all
        }
        if o["properties"] != nil { return ["object"] }
        if o["items"] != nil { return ["array"] }
        return nil
    }

    // MARK: - Lints

    /// What is worth fixing but never stops a save: a literal is valid,
    /// but one that looks like a path almost always meant one.
    static func lints(_ widget: WorkflowWidget, definition: WorkflowDefinition) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        if widget.sample == nil {
            out.append(
                WidgetIssue(
                    kind: .lint, "has no `sample`; until the first run, Add widget and the preview have nothing to show"))
        }
        let reads = widget.components.contains { component in
            component.properties.values.contains(where: containsPath)
                || component.children.map { if case .template = $0 { return true } else { return false } } ?? false
                || component["data"] != nil || component["rows"] != nil || component["items"]?.objectValue != nil
                || component["over"] != nil
        }
        if !reads {
            out.append(WidgetIssue(kind: .lint, "reads nothing from the output; it shows the same thing after every run"))
        }
        let fieldNames = Set(definition.outputSchema.objectValue?["properties"]?.objectValue?.keys.map { $0 } ?? [])
        let textKeys: Set<String> = ["text", "value", "label", "title", "detail", "meta", "heading", "change", "name", "file"]
        func lint(_ component: WidgetComponent, _ message: String) {
            out.append(WidgetIssue(componentID: component.id, kind: .lint, message))
        }
        func inspect(_ value: JSONValue, key: String, in component: WidgetComponent, insideCall: String?) {
            switch value {
            case .string(let s):
                let trimmed = s.trimmingCharacters(in: .whitespaces)
                if insideCall == nil, textKeys.contains(key) {
                    if trimmed.hasPrefix("/"), !trimmed.contains(" "), trimmed.count > 1 {
                        lint(component, "`\(key)` is the text \"\(trimmed)\"; to show that value, write {\"@path\": \"\(trimmed)\"}")
                    } else if fieldNames.contains(trimmed) {
                        lint(component, "`\(key)` is the text \"\(trimmed)\", the name of an output field; to show its value, write {\"@path\": \"/\(trimmed)\"}")
                    }
                }
                if s.contains("${"), insideCall != "formatString", insideCall != "pluralize" {
                    lint(component, "`\(key)` has ${…} outside formatString, so it shows as written; wrap it in {\"@call\": \"formatString\", \"value\": …}")
                }
            case .object(let o):
                if let path = WidgetResolver.bindingPath(value) {
                    if path.split(separator: "/").contains(where: { $0.contains(".") && Double($0) == nil }) {
                        lint(component, "path `\(path)` has dots; paths separate fields with /, as in /stats/unread")
                    }
                    return
                }
                let call = WidgetResolver.call(value)?.0
                for (k, v) in o where k != "@call" { inspect(v, key: k, in: component, insideCall: call ?? insideCall) }
            case .array(let list):
                for element in list { inspect(element, key: key, in: component, insideCall: insideCall) }
            default:
                break
            }
        }
        for component in widget.components {
            for (key, value) in component.properties.sorted(by: { $0.key < $1.key }) where key != "action" {
                inspect(value, key: key, in: component, insideCall: nil)
            }
            for value in component.properties.values {
                if let (name, args) = WidgetResolver.call(value), name == "formatString",
                    case .string(let template)? = args["value"], WidgetResolver.interpolatedPaths(template).isEmpty
                {
                    lint(component, "formatString has no ${…}; write the text as a plain string")
                }
            }
        }
        return out
    }

    static func containsPath(_ value: JSONValue) -> Bool {
        switch value {
        case .object(let o): return o["@path"] != nil || o.values.contains(where: containsPath)
        case .array(let list): return list.contains(where: containsPath)
        default: return false
        }
    }
}
