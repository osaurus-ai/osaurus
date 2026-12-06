//
//  WidgetResolver.swift
//  osaurus
//
//  Turns a widget's values into what it shows. Paths are JSON Pointers
//  into the run's output (`/count`, `/items/0/title`); inside a repeated
//  component a path without a leading `/` reads the current item. A value
//  is a literal, `{"@path": …}`, or `{"@call": "<function>", …arguments}`.
//  A path that does not resolve, or resolves to the wrong type, gives an
//  empty value; nothing here throws.
//

import Foundation

/// One earlier run a chart over runs reads: when it finished and what it
/// returned.
public enum WidgetRunRows {
    /// `{"ran_at": <ISO 8601>, "output": <output>}` per run, oldest first.
    public static func make(_ runs: [WorkflowRun]) -> [JSONValue] {
        runs.sorted { ($0.finishedAt ?? $0.startedAt) < ($1.finishedAt ?? $1.startedAt) }.map { run in
            .object([
                "ran_at": .string((run.finishedAt ?? run.startedAt).formatted(.iso8601)),
                "output": run.output ?? .null,
            ])
        }
    }

    /// The schema of one row, for the validator.
    static func schema(output: JSONValue) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(["ran_at": .object(["type": .string("string")]), "output": output]),
        ])
    }
}

public struct WidgetResolver: Sendable {
    /// The run's output.
    public var data: JSONValue
    /// The current item inside a repeated component.
    public var item: JSONValue?
    /// Earlier runs, for a chart with `over: "runs"`.
    public var runs: [JSONValue]
    public var now: Date
    var style: AutomationSentence.Style

    init(
        data: JSONValue, item: JSONValue? = nil, runs: [JSONValue] = [], now: Date = Date(),
        style: AutomationSentence.Style = .current
    ) {
        self.data = data
        self.item = item
        self.runs = runs
        self.now = now
        self.style = style
    }

    public init(output: JSONValue?, runs: [JSONValue] = [], now: Date = Date()) {
        self.init(data: output ?? .null, item: nil, runs: runs, now: now, style: .current)
    }

    /// Whether there is a run's output to read; before a first run there
    /// is none, and nothing in it can be called empty.
    public var hasResult: Bool { data != .null }

    /// The same resolver reading `item` for relative paths.
    public func reading(_ item: JSONValue) -> WidgetResolver {
        var copy = self
        copy.item = item
        return copy
    }

    // MARK: Lookup

    /// An absolute path reads the output; a relative one the current item
    /// ("" is the item itself).
    public func lookup(_ path: String) -> JSONValue? {
        if WidgetPointer.isAbsolute(path) { return data.value(atPointer: path) }
        guard let item else { return nil }
        return item.value(atPointer: path)
    }

    public func array(atPath path: String) -> [JSONValue]? { lookup(path)?.arrayValue }

    // MARK: Values

    /// What a property's value resolves to: the literal, the value at its
    /// path, or the function's result.
    public func resolve(_ value: JSONValue?) -> JSONValue? {
        guard let value else { return nil }
        if let path = Self.bindingPath(value) { return lookup(path) }
        if let (name, args) = Self.call(value) { return call(name, args: args) }
        return value
    }

    /// The text a value shows; empty when it does not resolve.
    public func text(_ value: JSONValue?) -> String { display(resolve(value)) }

    public func number(_ value: JSONValue?) -> Double? { Self.number(resolve(value)) }

    /// Whether a `visible` value shows its component: false, empty text,
    /// zero, an empty list and a missing value hide it.
    public func isVisible(_ value: JSONValue?) -> Bool {
        guard let value else { return true }
        return Self.isTruthy(resolve(value))
    }

    static func isTruthy(_ value: JSONValue?) -> Bool {
        switch value {
        case nil, .null?: return false
        case .bool(let b)?: return b
        case .number(let n)?: return n != 0
        case .string(let s)?: return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .array(let a)?: return !a.isEmpty
        case .object?: return true
        }
    }

    public static func bindingPath(_ value: JSONValue) -> String? {
        guard case .object(let o) = value, o.count == 1, case .string(let path)? = o["@path"] else { return nil }
        return path
    }

    /// A call's function name and its arguments, written beside `@call`.
    public static func call(_ value: JSONValue) -> (String, [String: JSONValue])? {
        guard case .object(var o) = value, case .string(let name)? = o.removeValue(forKey: "@call") else { return nil }
        return (name, o)
    }

    static func number(_ value: JSONValue?) -> Double? {
        switch value {
        case .number(let n)?: return n.isFinite ? n : nil
        case .string(let s)?:
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            guard let n = Double(trimmed), n.isFinite else { return nil }
            return n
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

    /// `${/unread} unread`: each `${path}` replaced by its text.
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

    /// The paths a `formatString` template reads.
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
        case "formatString":
            guard let value = resolve(args["value"]) else { return nil }
            if case .string(let template) = value { return .string(interpolate(template)) }
            return .string(display(value))
        case "formatNumber":
            guard let n = number(args["value"]) else { return nil }
            return .string(
                formatNumber(n, style: resolve(args["style"])?.stringValue, digits: number(args["digits"])))
        case "formatCurrency":
            guard let n = number(args["value"]) else { return nil }
            return .string(formatCurrency(n, code: resolve(args["currency"])?.stringValue))
        case "formatDate":
            guard let date = Self.date(resolve(args["value"])) else { return nil }
            return .string(formatDate(date, style: resolve(args["style"])?.stringValue))
        case "pluralize":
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
        case "and":
            return .bool((args["values"]?.arrayValue ?? []).allSatisfy { Self.isTruthy(resolve($0)) })
        case "or":
            return .bool((args["values"]?.arrayValue ?? []).contains { Self.isTruthy(resolve($0)) })
        case "not":
            return .bool(!Self.isTruthy(resolve(args["value"])))
        default:
            return nil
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

    func formatCurrency(_ n: Double, code: String?) -> String {
        let code = code.flatMap { $0.count == 3 ? $0.uppercased() : nil } ?? style.locale.currency?.identifier ?? "USD"
        return n.formatted(.currency(code: code).locale(style.locale))
    }

    /// `date`, `time`, `weekday`, `long`, `relative`, or date and time
    /// (`datetime`, the default).
    func formatDate(_ date: Date, style name: String?) -> String {
        switch name {
        case "time": return style.time(date)
        case "date": return style.date(date, template: "MMMd")
        case "weekday": return style.date(date, template: "EEEE")
        case "long": return style.date(date, template: "yMMMMEEEEd")
        case "relative": return relative(date)
        default: return L("\(style.date(date, template: "MMMd")), \(style.time(date))")
        }
    }

    /// What a Timeline row shows for its time: a date-time as its time
    /// (with the date when it is not today), a date as the date, any other
    /// text as written.
    public func timelineTime(_ value: JSONValue?) -> String {
        let value = resolve(value)
        guard case .string(let s)? = value, s.contains("T") || s.contains("-"), let date = Self.date(value)
        else { return display(value) }
        if !s.contains("T") { return formatDate(date, style: "date") }
        return Calendar.current.isDate(date, inSameDayAs: now)
            ? formatDate(date, style: "time") : formatDate(date, style: "datetime")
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
