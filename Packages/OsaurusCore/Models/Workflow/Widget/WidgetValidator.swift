//
//  WidgetValidator.swift
//  osaurus
//
//  Checks a widget block two ways. Its shape: the catalog, ids, children,
//  the limits; a block that fails is unreadable and is never drawn or
//  imported. Its bindings: every `@path` under `/output` exists in the
//  workflow's `output_schema` with a type its component accepts, every
//  `run` input exists in `input_schema`, and `sample.output` matches.
//  A broken binding is a warning: the workflow still saves and runs, and
//  the widget shows what it can.
//
//  Messages are written for the Architect, which reads them in the
//  draft's `issues`; `kind` carries what a screen needs to say it in the
//  person's words.
//

import Foundation

public struct WidgetIssue: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The block's shape: unknown component or property, ids, limits.
        case shape
        /// `path` reads `field`, which the workflow does not return.
        case missingField(componentType: String, path: String, field: String)
        /// `path` holds a value of the wrong type for its component.
        case wrongType(componentType: String, path: String)
        /// A `run` action passes an input the workflow does not take.
        case runInput(name: String)
        /// `sample.output` does not match the output schema.
        case sample
    }

    public var componentID: String?
    public var kind: Kind
    public var message: String

    public init(componentID: String? = nil, kind: Kind = .shape, _ message: String) {
        self.componentID = componentID
        self.kind = kind
        self.message = message
    }

    /// Whether the issue leaves the block unreadable.
    public var isShape: Bool { kind == .shape }

    /// The issue as a draft issue the Architect reads.
    var workflowIssue: WorkflowIssue {
        WorkflowIssue(componentID.map { "widget `\($0)`: \(message)" } ?? "widget: \(message)")
    }
}

public enum WidgetValidator {
    /// Every problem with `widget` on `definition`. `raw` is the block as
    /// written, when there is one, so keys this build drops while decoding
    /// are named too.
    public static func issues(
        _ widget: WorkflowWidget, definition: WorkflowDefinition, raw: JSONValue? = nil
    ) -> [WidgetIssue] {
        shapeIssues(widget, raw: raw) + bindingIssues(widget, definition: definition)
    }

    /// The block read from JSON, when it can be: it decodes and its shape
    /// holds. Binding warnings never make a block unreadable.
    public static func read(_ raw: JSONValue) -> (widget: WorkflowWidget?, issues: [WidgetIssue]) {
        let widget: WorkflowWidget
        do {
            widget = try WorkflowWidget.decode(raw)
        } catch {
            return (nil, [WidgetIssue(decodingMessage(error))])
        }
        let shape = shapeIssues(widget, raw: raw)
        return (shape.isEmpty ? widget : nil, shape)
    }

    static func decodingMessage(_ error: Error) -> String {
        switch error {
        case DecodingError.keyNotFound(let key, _):
            return "the block needs `\(key.stringValue)`"
        case DecodingError.typeMismatch(_, let ctx), DecodingError.valueNotFound(_, let ctx):
            let path = ctx.codingPath.map(\.stringValue).joined(separator: ".")
            return "`\(path)` has the wrong type: \(ctx.debugDescription)"
        case DecodingError.dataCorrupted(let ctx):
            return ctx.debugDescription
        default:
            return "the block could not be read: \(error.localizedDescription)"
        }
    }

    // MARK: - Shape

    public static func shapeIssues(_ widget: WorkflowWidget, raw: JSONValue? = nil) -> [WidgetIssue] {
        var out: [WidgetIssue] = []
        func add(_ message: String, at id: String? = nil) { out.append(WidgetIssue(componentID: id, message)) }

        if let keys = raw?.objectValue?.keys {
            for key in keys.sorted() where !WorkflowWidget.fieldNames.contains(key) {
                add("unknown field `\(key)`; the block has \(WorkflowWidget.fieldNames.sorted().joined(separator: ", "))")
            }
        }
        if widget.version != WorkflowWidget.currentVersion { add("`version` must be \(WorkflowWidget.currentVersion)") }
        if widget.catalog != WorkflowWidget.catalogID { add("`catalog` must be `\(WorkflowWidget.catalogID)`") }
        if let title = widget.title, title.count > 60 { add("`title` is longer than 60 characters") }
        if let description = widget.description, description.count > 160 {
            add("`description` is longer than 160 characters")
        }
        if let icon = widget.icon, !WidgetCatalog.icons.contains(icon) { add("`icon` `\(icon)` is not an allowed symbol") }
        if widget.sizes.isEmpty { add("`sizes` needs at least one of small, wide") }
        if Set(widget.sizes).count != widget.sizes.count { add("`sizes` lists a size twice") }
        if let size = widget.defaultSize, !widget.sizes.contains(size) {
            add("`default_size` `\(size.rawValue)` is not in `sizes`")
        }
        if let history = widget.history, !(0...WorkflowWidget.maximumHistory).contains(history) {
            add("`history` must be 0 to \(WorkflowWidget.maximumHistory)")
        }
        if widget.components.isEmpty { add("`components` is empty") }
        if widget.components.count > WorkflowWidget.maximumComponents {
            add("\(widget.components.count) components; the most is \(WorkflowWidget.maximumComponents)")
        }
        if let data = try? JSONEncoder().encode(widget), data.count > WorkflowWidget.maximumBytes {
            add("the block is \(data.count / 1024) KB; the most is \(WorkflowWidget.maximumBytes / 1024) KB")
        }

        var byID: [String: WidgetComponent] = [:]
        for component in widget.components {
            if !WidgetCatalog.isValidID(component.id) {
                add("id must start with a letter or _ and use letters, digits and _ (64 at most)", at: component.id)
            }
            if byID[component.id] != nil { add("id is used twice", at: component.id) }
            byID[component.id] = component
            out += componentIssues(component)
        }

        for (key, root) in widget.roots.sorted(by: { $0.key < $1.key }) {
            if WorkflowWidget.Size(rawValue: key) == nil { add("`roots` has `\(key)`; sizes are small and wide") }
            if byID[root] == nil { add("root `\(root)` for \(key) is not a component") }
        }
        for size in widget.sizes where widget.roots[size.rawValue] == nil {
            add("`roots` has no root for \(size.rawValue)")
        }

        for component in widget.components {
            for child in references(component) where byID[child] == nil {
                add("names `\(child)`, which is not a component", at: component.id)
            }
        }
        out += cycleAndDepthIssues(widget, byID: byID)

        let inputs = Set(widget.inputNames)
        for key in (widget.formDefaults ?? [:]).keys.sorted() where !inputs.contains(key) {
            add("`form_defaults` has `\(key)`, which no TextField, Choice or Toggle is named")
        }
        return out
    }

    /// The ids a component names: its children, its child, its template.
    static func references(_ component: WidgetComponent) -> [String] {
        var ids: [String] = []
        switch component.children {
        case .ids(let list)?: ids += list
        case .template(_, let id)?: ids.append(id)
        case nil: break
        }
        if let child = component.string("child") { ids.append(child) }
        return ids
    }

    static func cycleAndDepthIssues(_ widget: WorkflowWidget, byID: [String: WidgetComponent]) -> [WidgetIssue] {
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
        for root in Set(widget.roots.values).sorted() { visit(root, depth: 1, stack: []) }
        return out
    }

    // MARK: Components

    static func componentIssues(_ component: WidgetComponent) -> [WidgetIssue] {
        guard let spec = WidgetCatalog.components[component.component] else {
            return [
                WidgetIssue(
                    componentID: component.id,
                    "`\(component.component)` is not in the catalog; use one of \(WidgetCatalog.componentOrder.joined(separator: ", "))")
            ]
        }
        var out: [WidgetIssue] = []
        func add(_ message: String) { out.append(WidgetIssue(componentID: component.id, message)) }
        for key in component.properties.keys.sorted() where spec.properties[key] == nil {
            let known = spec.properties.keys.sorted()
            add("\(component.component) has no `\(key)`" + (known.isEmpty ? "" : "; it takes \(known.joined(separator: ", "))"))
        }
        for key in spec.required.sorted() where component.properties[key] == nil {
            add("\(component.component) needs `\(key)`")
        }
        for (key, kind) in spec.properties.sorted(by: { $0.key < $1.key }) {
            guard let value = component.properties[key] else { continue }
            if let problem = propertyProblem(value, kind) { add("`\(key)` \(problem)") }
        }
        return out
    }

    /// What is wrong with `value` as a property of `kind`, or nil.
    static func propertyProblem(_ value: JSONValue, _ kind: WidgetCatalog.Property) -> String? {
        switch kind {
        case .value:
            return valueProblem(value)
        case .text, .field:
            guard case .string(let s) = value else { return "must be text" }
            return s.count > 200 ? "is longer than 200 characters" : nil
        case .path:
            return value.stringValue == nil ? "must be a path such as \"/output/items\"" : nil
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
                guard Set(o.keys) == ["path", "componentId"], o["path"]?.stringValue != nil,
                    o["componentId"]?.stringValue != nil
                else { return "must be {\"path\": …, \"componentId\": …}" }
                return nil
            default:
                return templateOnly
                    ? "must be {\"path\": …, \"componentId\": …}"
                    : "must be a list of ids or {\"path\": …, \"componentId\": …}"
            }
        case .child:
            return value.stringValue == nil ? "must be a component id" : nil
        case .name:
            guard let s = value.stringValue, WidgetCatalog.isValidID(s) else { return "must be a name of letters, digits and _" }
            return nil
        case .icon:
            guard let s = value.stringValue, WidgetCatalog.icons.contains(s) else { return "is not an allowed symbol" }
            return nil
        case .trend:
            if let s = value.stringValue { return ["up", "down", "flat"].contains(s) ? nil : "must be up, down or flat" }
            return valueProblem(value)
        case .keyValueItems:
            switch value {
            case .array(let list):
                if list.count > 20 { return "lists more than 20 pairs" }
                for item in list {
                    guard case .object(let o) = item, Set(o.keys) == ["label", "value"] else {
                        return "items must each be {\"label\": …, \"value\": …}"
                    }
                    if let problem = valueProblem(o["label"]!) ?? valueProblem(o["value"]!) { return problem }
                }
                return nil
            case .object(let o):
                guard Set(o.keys) == ["path", "label", "value"], o["path"]?.stringValue != nil else {
                    return "must be a list of pairs or {\"path\": …, \"label\": …, \"value\": …}"
                }
                return valueProblem(o["label"]!) ?? valueProblem(o["value"]!)
            default:
                return "must be a list of pairs or {\"path\": …, \"label\": …, \"value\": …}"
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
                guard case .object(let o) = series, o["value"]?.stringValue != nil,
                    Set(o.keys).isSubset(of: ["value", "label"]), o["label"].map({ $0.stringValue != nil }) ?? true
                else { return "series must each be {\"value\": \"<field>\", \"label\"?: …}" }
            }
            return nil
        case .action:
            return actionProblem(value)
        case .options:
            guard case .array(let list) = value, (2...8).contains(list.count) else { return "must list 2 to 8 options" }
            for option in list {
                guard case .object(let o) = option, Set(o.keys) == ["label", "value"], o["label"]?.stringValue != nil else {
                    return "options must each be {\"label\": …, \"value\": …}"
                }
                switch o["value"] {
                case .string?, .number?, .bool?: continue
                default: return "an option's value must be text, a number or true/false"
                }
            }
            return nil
        case .leading:
            if case .object(let o) = value, o.keys.contains("icon") {
                guard o.count == 1, let icon = o["icon"]?.stringValue, WidgetCatalog.icons.contains(icon) else {
                    return "`icon` is not an allowed symbol"
                }
                return nil
            }
            return valueProblem(value)
        case .badge:
            guard case .object(let o) = value, let text = o["text"], Set(o.keys).isSubset(of: ["text", "tone"]) else {
                return "must be {\"text\": …, \"tone\"?: …}"
            }
            if let tone = o["tone"], !WidgetCatalog.tones.contains(tone.stringValue ?? "") {
                return "tone must be one of \(WidgetCatalog.tones.joined(separator: ", "))"
            }
            return valueProblem(text)
        }
    }

    /// A literal, a binding, or a function call with valid arguments.
    static func valueProblem(_ value: JSONValue) -> String? {
        switch value {
        case .string, .number, .bool, .null:
            return nil
        case .object(let o):
            if o["@path"] != nil {
                guard o.count == 1, o["@path"]?.stringValue != nil else { return "binding must be {\"@path\": \"/output/…\"}" }
                return nil
            }
            if let name = o["@call"] {
                guard let name = name.stringValue, WidgetCatalog.functions.contains(name) else {
                    return "`@call` must be one of \(WidgetCatalog.functions.sorted().joined(separator: ", "))"
                }
                guard Set(o.keys).isSubset(of: ["@call", "args"]), let args = o["args"]?.objectValue ?? (o["args"] == nil ? [:] : nil)
                else { return "a call is {\"@call\": …, \"args\": {…}}" }
                for arg in args.values { if let problem = valueProblem(arg) { return problem } }
                return nil
            }
            return "must be text, a number, {\"@path\": …} or {\"@call\": …}"
        case .array:
            return "must be text, a number, {\"@path\": …} or {\"@call\": …}"
        }
    }

    static func actionProblem(_ value: JSONValue) -> String? {
        guard case .object(let o) = value, let type = o["type"]?.stringValue else { return "must be {\"type\": …}" }
        guard WidgetCatalog.actions.contains(type) else {
            return "type must be one of \(WidgetCatalog.actions.sorted().joined(separator: ", "))"
        }
        let unknown = Set(o.keys).subtracting(WidgetCatalog.actionKeys)
        if let key = unknown.sorted().first { return "action has no `\(key)`" }
        let needs: [String: [String]] = [
            "open_file": ["file"], "open_url": ["url"], "ask_agent": ["agent", "message"], "copy": ["text"],
        ]
        for key in needs[type] ?? [] where o[key] == nil { return "\(type) needs `\(key)`" }
        if let inputs = o["inputs"] {
            guard type == "run", case .object(let fields) = inputs else { return "only run takes `inputs`, an object" }
            for field in fields.values { if let problem = valueProblem(field) { return problem } }
        }
        if let agent = o["agent"], agent.stringValue == nil { return "`agent` must be an agent's name" }
        for key in ["file", "url", "message", "text"] {
            if let field = o[key], let problem = valueProblem(field) { return problem }
        }
        return nil
    }

    // MARK: - Bindings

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
        var formNames: Set<String>
        /// The current item's schema inside a repeated component; `.unknown`
        /// when the array's items are not described.
        var item: Lookup?
    }

    public static func bindingIssues(_ widget: WorkflowWidget, definition: WorkflowDefinition) -> [WidgetIssue] {
        var byID: [String: WidgetComponent] = [:]
        for component in widget.components where byID[component.id] == nil { byID[component.id] = component }
        let base = Scope(
            output: definition.outputSchema, inputs: definition.inputSchema,
            formNames: Set(widget.inputNames).union((widget.formDefaults ?? [:]).keys), item: nil)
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
            if let child = component.string("child") { visit(child, scope, depth: depth + 1) }
        }
        for root in Set(widget.roots.values).sorted() { visit(root, base, depth: 1) }

        if let sample = widget.sample {
            let problems = JSONSchemaValidator.validate(WidgetDataModel.wrapped(sample.output), against: wrappedOutput(definition.outputSchema))
            if let first = problems.first {
                record(WidgetIssue(kind: .sample, "`sample.output` does not match output_schema: \(first)"))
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
                if let issue = pathIssue(path, scope, componentID: component.id, type: type, expect: directPath(value) == path ? expect : nil) {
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
                        "reads `\(field)` from each item, which the items do not have"))
            }
        }

        let textLike: Set<String> = ["string", "number", "integer", "boolean", "array", "null"]
        switch type {
        case "Stat":
            check(component["value"], expect: ["number", "integer", "string"])
            for key in ["label", "detail", "trend"] { check(component[key], expect: textLike) }
        case "Progress":
            check(component["value"], expect: ["number", "integer"])
            check(component["total"], expect: ["number", "integer"])
            check(component["label"], expect: textLike)
        case "Image":
            check(component["file"], expect: ["string"])
        case "KeyValues":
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
            if let action = component["row_action"] { out += actionIssues(action, component: component, inner) }
        case "Chart":
            let item = checkArray(component.string("data"))
            checkField(component.string("x"), in: item)
            for series in component["series"]?.arrayValue ?? [] { checkField(series.objectValue?["value"]?.stringValue, in: item) }
        case "Checklist":
            let item = checkArray(component.string("items"))
            checkField(component.string("title"), in: item)
            checkField(component.string("done"), in: item)
        case "List":
            if case .template(let path, _)? = component.children { _ = checkArray(path) }
        case "Column", "Row", "Grid":
            if case .template(let path, _)? = component.children { _ = checkArray(path) }
        case "ListItem":
            for key in ["title", "subtitle", "trailing"] { check(component[key], expect: textLike) }
            if let leading = component["leading"], leading.objectValue?["icon"] == nil { check(leading, expect: textLike) }
            check(component["badge"]?.objectValue?["text"], expect: textLike)
            if let action = component["action"] { out += actionIssues(action, component: component, scope) }
        case "Button":
            check(component["label"], expect: textLike)
            if let action = component["action"] { out += actionIssues(action, component: component, scope) }
        default:
            for key in ["text", "title"] { check(component[key], expect: textLike) }
        }
        return out
    }

    static func actionIssues(_ action: JSONValue, component: WidgetComponent, _ scope: Scope) -> [WidgetIssue] {
        guard case .object(let o) = action else { return [] }
        var out: [WidgetIssue] = []
        for key in ["file", "url", "message", "text"] {
            guard let value = o[key] else { continue }
            for path in paths(in: value) {
                if let issue = pathIssue(path, scope, componentID: component.id, type: component.component, expect: nil) {
                    out.append(issue)
                }
            }
        }
        if o["type"]?.stringValue == "run", case .object(let inputs)? = o["inputs"] {
            let declared = scope.inputs.objectValue?["properties"]?.objectValue
            for (name, value) in inputs.sorted(by: { $0.key < $1.key }) {
                if let declared, declared[name] == nil {
                    out.append(
                        WidgetIssue(
                            componentID: component.id, kind: .runInput(name: name),
                            "runs the workflow with `\(name)`, which input_schema does not have"))
                }
                for path in paths(in: value) {
                    if let issue = pathIssue(path, scope, componentID: component.id, type: component.component, expect: nil) {
                        out.append(issue)
                    }
                }
            }
        }
        return out
    }

    /// The path a value binds directly, when it is a binding.
    static func directPath(_ value: JSONValue) -> String? { WidgetResolver.bindingPath(value) }

    /// Every path a value reads: its binding, its function's arguments, and
    /// the `${…}` paths of `text` and `plural` templates.
    static func paths(in value: JSONValue) -> [String] {
        if let path = WidgetResolver.bindingPath(value) { return [path] }
        guard let (name, args) = WidgetResolver.call(value) else { return [] }
        var out: [String] = []
        for key in args.keys.sorted() {
            let arg = args[key]!
            out += paths(in: arg)
            if ["text", "plural"].contains(name), case .string(let template) = arg {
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
            let tokens = WidgetPointer.tokens(path)
            switch tokens.first {
            case "output"?: lookup = walk(wrappedOutput(scope.output), Array(tokens.dropFirst()))
            case "inputs"?: lookup = walk(scope.inputs, Array(tokens.dropFirst()))
            case "run"?:
                if tokens.count == 1 {
                    lookup = .unknown
                } else if WidgetDataModel.runFields.contains(tokens[1]) {
                    lookup = .unknown
                } else {
                    lookup = .missing(field: tokens[1])
                }
            case "history"?: lookup = tokens.count == 1 ? .found(.object(["type": .string("array")])) : .unknown
            case "form"?:
                lookup = tokens.count < 2 || scope.formNames.contains(tokens[1]) ? .unknown : .missing(field: tokens[1])
            default:
                return WidgetIssue(
                    componentID: componentID,
                    "reads `\(path)`; a path starts with /output, /run, /inputs, /history or /form")
            }
        } else {
            guard let item = scope.item else {
                return WidgetIssue(
                    componentID: componentID,
                    "reads `\(path)` outside a repeated list; start it with /output/ or put it under a List")
            }
            switch item {
            case .found(let schema): lookup = walk(schema, WidgetPointer.tokens(path))
            default: lookup = .unknown
            }
        }
        switch lookup {
        case .missing(let field):
            let source = WidgetPointer.root(path) == "inputs" ? "input_schema" : WidgetPointer.root(path) == "form" ? "the widget's inputs" : "output_schema"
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

    /// The output schema as an object: a schema for anything else is the
    /// `value` of one, as `/output` wraps it.
    static func wrappedOutput(_ schema: JSONValue) -> JSONValue {
        guard let types = schemaTypes(schema) else { return schema }
        if types.contains("object") { return schema }
        return .object(["type": .string("object"), "properties": .object(["value": schema])])
    }

    static func itemSchema(atPath path: String, _ scope: Scope) -> Lookup {
        let lookup: Lookup
        if WidgetPointer.isAbsolute(path) {
            let tokens = WidgetPointer.tokens(path)
            switch tokens.first {
            case "output"?: lookup = walk(wrappedOutput(scope.output), Array(tokens.dropFirst()))
            case "inputs"?: lookup = walk(scope.inputs, Array(tokens.dropFirst()))
            case "history"? where tokens.count == 1:
                return .found(
                    .object([
                        "type": .string("object"),
                        "properties": .object([
                            "finished_at": .object(["type": .string("string")]),
                            "output": wrappedOutput(scope.output),
                        ]),
                    ]))
            default: lookup = .unknown
            }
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
}
