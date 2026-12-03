//
//  WidgetResolver.swift
//  osaurus
//
//  Turns a widget's values into what it shows. The data model is one
//  object: `/output` (the latest successful run's result), `/run`,
//  `/inputs`, `/history` and `/form`. A value is a literal, a binding
//  (`{"@path": …}`) or a function (`{"@call": …, "args": …}`). A binding
//  that does not resolve, or resolves to the wrong type, gives an empty
//  value; nothing here throws.
//

import Foundation

public enum WidgetDataModel {
    /// The model for `run`. A result that is not an object is wrapped as
    /// `{ "value": … }` so every binding starts at an object.
    public static func make(
        run: WorkflowRun?, history: [WorkflowRun] = [], form: [String: JSONValue] = [:]
    ) -> JSONValue {
        var root: [String: JSONValue] = [
            "output": wrapped(run?.output),
            "inputs": run?.input ?? .object([:]),
            "history": .array(history.map(historyEntry)),
            "form": .object(form),
        ]
        if let run { root["run"] = runFacts(run) }
        return .object(root)
    }

    /// The model a widget's `sample` describes, for previews.
    public static func sample(_ widget: WorkflowWidget, form: [String: JSONValue] = [:]) -> JSONValue {
        let sample = widget.sample
        return .object([
            "output": wrapped(sample?.output),
            "inputs": sample?.inputs ?? .object([:]),
            "history": .array(sample?.history ?? []),
            "form": .object(form),
        ])
    }

    /// The model for a result that came from somewhere other than a stored
    /// run (the Architect's last test).
    public static func make(output: JSONValue?, inputs: JSONValue? = nil, form: [String: JSONValue] = [:]) -> JSONValue {
        .object([
            "output": wrapped(output), "inputs": inputs ?? .object([:]), "history": .array([]), "form": .object(form),
        ])
    }

    public static func wrapped(_ output: JSONValue?) -> JSONValue {
        switch output {
        case nil, .null?: return .object([:])
        case .object?: return output!
        case let other?: return .object(["value": other])
        }
    }

    static func historyEntry(_ run: WorkflowRun) -> JSONValue {
        .object([
            "finished_at": iso8601(run.finishedAt ?? run.startedAt),
            "output": wrapped(run.output),
        ])
    }

    static func runFacts(_ run: WorkflowRun) -> JSONValue {
        var facts: [String: JSONValue] = [
            "status": .string(run.status.rawValue),
            "started_at": iso8601(run.startedAt),
            "started_by": .string(run.caller.kind.rawValue),
        ]
        if let finished = run.finishedAt {
            facts["finished_at"] = iso8601(finished)
            facts["duration_seconds"] = .number(max(0, finished.timeIntervalSince(run.startedAt).rounded()))
        }
        return .object(facts)
    }

    static func iso8601(_ date: Date) -> JSONValue { .string(date.formatted(.iso8601)) }

    /// The `/run` fields a binding may read.
    public static let runFields: Set<String> = ["status", "started_at", "finished_at", "duration_seconds", "started_by"]
    public static let roots: Set<String> = ["output", "run", "inputs", "history", "form"]
}

public struct WidgetResolver: Sendable {
    public var data: JSONValue
    /// The current item inside a repeated component.
    public var item: JSONValue?
    public var now: Date
    var style: AutomationSentence.Style

    init(data: JSONValue, item: JSONValue? = nil, now: Date = Date(), style: AutomationSentence.Style = .current) {
        self.data = data
        self.item = item
        self.now = now
        self.style = style
    }

    public init(data: JSONValue, now: Date = Date()) {
        self.init(data: data, item: nil, now: now, style: .current)
    }

    /// The same resolver reading `item` for relative paths.
    public func reading(_ item: JSONValue) -> WidgetResolver {
        var copy = self
        copy.item = item
        return copy
    }

    // MARK: Lookup

    /// An absolute path reads the data model; a relative one the current
    /// item ("" is the item itself).
    public func lookup(_ path: String) -> JSONValue? {
        if WidgetPointer.isAbsolute(path) { return data.value(atPointer: path) }
        guard let item else { return nil }
        return item.value(atPointer: path)
    }

    public func array(atPath path: String) -> [JSONValue]? { lookup(path)?.arrayValue }

    // MARK: Values

    /// What a property's value resolves to: the literal, the bound value,
    /// or the function's result.
    public func resolve(_ value: JSONValue?) -> JSONValue? {
        guard let value else { return nil }
        if let path = Self.bindingPath(value) { return lookup(path) }
        if let (name, args) = Self.call(value) { return call(name, args: args) }
        return value
    }

    /// The text a value shows; empty when it does not resolve.
    public func text(_ value: JSONValue?) -> String { display(resolve(value)) }

    public func number(_ value: JSONValue?) -> Double? { Self.number(resolve(value)) }

    public static func bindingPath(_ value: JSONValue) -> String? {
        guard case .object(let o) = value, o.count == 1, case .string(let path)? = o["@path"] else { return nil }
        return path
    }

    public static func call(_ value: JSONValue) -> (String, [String: JSONValue])? {
        guard case .object(let o) = value, case .string(let name)? = o["@call"] else { return nil }
        return (name, o["args"]?.objectValue ?? [:])
    }

    static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .number(let n)?: return n.isFinite ? n : nil
        case .string(let s)?: return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    // MARK: Display

    /// A value as text: numbers in the person's locale, lists joined.
    public func display(_ value: JSONValue?) -> String {
        switch value {
        case .string(let s)?: return Self.capped(s)
        case .number(let n)?: return formatNumber(n)
        case .bool(let b)?: return b ? L("Yes") : L("No")
        case .array(let list)?:
            let parts = list.compactMap { element -> String? in
                switch element {
                case .string, .number, .bool:
                    let text = display(element)
                    return text.isEmpty ? nil : text
                default: return nil
                }
            }
            return Self.capped(parts.formatted(.list(type: .and).locale(style.locale)))
        default: return ""
        }
    }

    static func capped(_ text: String) -> String {
        text.count > WorkflowWidget.maximumTextLength ? String(text.prefix(WorkflowWidget.maximumTextLength)) : text
    }

    func formatNumber(_ n: Double) -> String {
        guard n.isFinite else { return "" }
        if n.rounded() == n, abs(n) < 1e15 {
            return Int(n).formatted(.number.locale(style.locale))
        }
        return n.formatted(.number.precision(.fractionLength(0...2)).locale(style.locale))
    }

    /// `${/output/unread} unread`: each `${path}` replaced by its text.
    public func interpolate(_ template: String) -> String {
        var out = ""
        var rest = Substring(template)
        while let open = rest.range(of: "${") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.firstIndex(of: "}") else {
                out += rest[open.lowerBound...]
                return Self.capped(out)
            }
            let path = after[..<close].trimmingCharacters(in: .whitespaces)
            out += display(lookup(path))
            rest = after[after.index(after: close)...]
        }
        out += rest
        return Self.capped(out)
    }

    /// The paths a `text` template reads.
    public static func interpolatedPaths(_ template: String) -> [String] {
        var paths: [String] = []
        var rest = Substring(template)
        while let open = rest.range(of: "${") {
            let after = rest[open.upperBound...]
            guard let close = after.firstIndex(of: "}") else { break }
            paths.append(after[..<close].trimmingCharacters(in: .whitespaces))
            rest = after[after.index(after: close)...]
        }
        return paths
    }

    // MARK: Functions

    func call(_ name: String, args: [String: JSONValue]) -> JSONValue? {
        switch name {
        case "text":
            guard let value = resolve(args["value"]) else { return nil }
            if case .string(let template) = value { return .string(interpolate(template)) }
            return .string(display(value))
        case "number":
            guard let n = number(args["value"]) else { return nil }
            return .string(formatNumber(n, style: args["style"]?.stringValue, digits: args["digits"]?.numberValue))
        case "currency":
            guard let n = number(args["value"]) else { return nil }
            let code = resolve(args["code"])?.stringValue ?? style.locale.currency?.identifier ?? "USD"
            return .string(n.formatted(.currency(code: code).locale(style.locale)))
        case "date":
            guard let date = Self.date(resolve(args["value"])) else { return nil }
            return .string(formatDate(date, style: args["style"]?.stringValue))
        case "relative_time":
            guard let date = Self.date(resolve(args["value"])) else { return nil }
            return .string(relative(date))
        case "count":
            switch resolve(args["value"]) {
            case .array(let list)?: return .number(Double(list.count))
            case .object(let o)?: return .number(Double(o.count))
            default: return nil
            }
        case "plural":
            guard let count = number(args["count"]) else { return nil }
            let form: JSONValue?
            if count == 0, let zero = args["zero"] {
                form = zero
            } else if count == 1 {
                form = args["one"] ?? args["other"]
            } else {
                form = args["other"]
            }
            guard let chosen = resolve(form) else { return nil }
            let text = interpolate(display(chosen)).replacingOccurrences(of: "{count}", with: formatNumber(count))
            return .string(text)
        case "default":
            let value = resolve(args["value"])
            if Self.isEmpty(value) { return resolve(args["fallback"]) }
            return value
        default:
            return nil
        }
    }

    static func isEmpty(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null?: return true
        case .string(let s)?: return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let a)?: return a.isEmpty
        default: return false
        }
    }

    func formatNumber(_ n: Double, style name: String?, digits: Double?) -> String {
        let locale = style.locale
        let fraction = digits.map { $0.clampedInt(.toNearestOrAwayFromZero, in: 0...6) }
        switch name {
        case "compact":
            return n.formatted(.number.notation(.compactName).precision(.fractionLength(0...(fraction ?? 1))).locale(locale))
        case "percent":
            return n.formatted(.percent.precision(.fractionLength(0...(fraction ?? 0))).locale(locale))
        default:
            if let fraction { return n.formatted(.number.precision(.fractionLength(fraction)).locale(locale)) }
            return formatNumber(n)
        }
    }

    /// `date`, `time`, `weekday`, or both date and time (the default).
    func formatDate(_ date: Date, style name: String?) -> String {
        switch name {
        case "time": return style.time(date)
        case "date": return style.date(date, template: "MMMd")
        case "weekday": return style.date(date, template: "EEEE")
        case "long_date": return style.date(date, template: "yMMMMEEEEd")
        default: return L("\(style.date(date, template: "MMMd")), \(style.time(date))")
        }
    }

    func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = style.locale
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    /// An ISO 8601 date or date-time, or seconds since 1970.
    static func date(_ value: JSONValue?) -> Date? {
        switch value {
        case .number(let n)?: return n.isFinite ? Date(timeIntervalSince1970: n) : nil
        case .string?: return value.flatMap(WorkflowCondition.date)
        default: return nil
        }
    }
}
