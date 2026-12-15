//
//  WidgetAction.swift
//  osaurus
//
//  What a widget's controls may do, read against the output the widget
//  shows: `open` an `https` link, an `osaurus://` page or a file the run
//  produced; `run` the widget's own workflow, with an input and, when it
//  declares fields, an ask field or popover first; `ask` an agent, with a drafted
//  message that is not sent. Nothing happens without a click.
//

import Foundation

public enum WidgetAction: Equatable, Sendable {
    case openURL(URL)
    /// An `osaurus://` page: Home, Workflows, Chats or Settings.
    case openRoute(URL)
    /// A path as the output gives it, opened only when the run produced it.
    case openFile(String)
    case run(input: [String: JSONValue], fields: [WidgetRunField])
    case ask(agent: String, message: String)
    /// The run the widget shows; the frame's own links, never a widget's.
    case openRun

    /// The `osaurus://` hosts `open` may go to: pages, never an import,
    /// install or sign-in link.
    public static let routeHosts: Set<String> = ["home", "workflows", "chats", "settings"]

    /// The action `value` names, read with `resolver`; nil when it is
    /// malformed or its target is not allowed. `inputSchema` gives a
    /// field its label, kind and options.
    public static func resolve(_ value: JSONValue?, resolver: WidgetResolver, inputSchema: JSONValue? = nil) -> WidgetAction? {
        guard case .object(let o)? = value, o.count == 1, let (verb, body) = o.first else { return nil }
        switch verb {
        case "open":
            return open(resolver.text(body))
        case "run":
            guard case .object(let spec) = body else { return nil }
            var input: [String: JSONValue] = [:]
            for (name, field) in spec["input"]?.objectValue ?? [:] {
                if let resolved = resolver.resolve(field), resolved != .null { input[name] = resolved }
            }
            let fields = (spec["fields"]?.arrayValue ?? []).compactMap { WidgetRunField.make($0, inputSchema: inputSchema) }
            return .run(input: input, fields: fields)
        case "ask":
            guard case .object(let spec) = body, let agent = spec["agent"]?.stringValue, !agent.isEmpty else { return nil }
            return .ask(agent: agent, message: resolver.text(spec["message"]))
        default:
            return nil
        }
    }

    /// What `open` goes to for `text`, else nil.
    public static func open(_ text: String) -> WidgetAction? {
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        if let url = httpsURL(target) { return .openURL(url) }
        if let url = URL(string: target), url.scheme?.lowercased() == "osaurus" {
            guard let host = url.host?.lowercased(), routeHosts.contains(host) else { return nil }
            return .openRoute(url)
        }
        guard !target.contains("://") else { return nil }
        return .openFile(target)
    }

    /// `text` as an `https` link with a host, else nil.
    public static func httpsURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
            url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }

    /// Whether `value` is a `run` that asks for fields first.
    public static func declaresFields(_ value: JSONValue?) -> Bool {
        guard case .object(let o)? = value, case .object(let spec)? = o["run"] else { return false }
        return !(spec["fields"]?.arrayValue ?? []).isEmpty
    }

    /// The words a screen reader says for a control that does this.
    public var accessibilityHint: String {
        switch self {
        case .run: return L("Runs the workflow")
        case .openRun: return L("Opens the run")
        case .openRoute: return L("Opens the page in Osaurus")
        case .openFile(let path): return L("Opens \((path as NSString).lastPathComponent)")
        case .openURL(let url): return L("Opens \(url.host ?? "") in your browser")
        case .ask(let agent, _): return L("Starts a message to \(agent)")
        }
    }
}

/// One field a `run` action asks for before it starts: the same kinds a
/// workflow's form has.
public struct WidgetRunField: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable { case text, choice, toggle }

    public let name: String
    public let label: String
    public let kind: Kind
    public let options: [Option]
    public let placeholder: String?
    public let initial: JSONValue?

    public var id: String { name }

    public struct Option: Equatable, Sendable {
        public let label: String
        public let value: JSONValue
    }

    /// A field from an input name or `{name, label?, kind?, options?,
    /// placeholder?}`, filled in from `inputSchema`'s property of that name.
    public static func make(_ spec: JSONValue, inputSchema: JSONValue?) -> WidgetRunField? {
        let o = spec.objectValue ?? [:]
        guard let name = spec.stringValue ?? o["name"]?.stringValue, !name.isEmpty else { return nil }
        let property = inputSchema?.objectValue?["properties"]?.objectValue?[name]?.objectValue ?? [:]
        let options = (o["options"]?.arrayValue ?? property["enum"]?.arrayValue)?.map(option)
        let kind =
            o["kind"]?.stringValue.flatMap(Kind.init)
            ?? (property["type"]?.stringValue == "boolean" ? .toggle : options != nil ? .choice : .text)
        if kind == .choice, (options ?? []).isEmpty { return nil }
        let label = o["label"]?.stringValue ?? property["title"]?.stringValue ?? heading(name)
        let placeholder = o["placeholder"]?.stringValue ?? property["description"]?.stringValue
        let initial = property["default"].flatMap { $0 == .null ? nil : $0 }
        return WidgetRunField(
            name: name, label: label, kind: kind, options: options ?? [], placeholder: placeholder, initial: initial)
    }

    static func option(_ value: JSONValue) -> Option {
        if let o = value.objectValue, let label = o["label"]?.stringValue, let inner = o["value"] {
            return Option(label: label, value: inner)
        }
        switch value {
        case .string(let s): return Option(label: s, value: value)
        case .bool(let b): return Option(label: b ? L("Yes") : L("No"), value: value)
        default: return Option(label: value.compactJSONString, value: value)
        }
    }

    /// `amount_due` → `Amount due`.
    static func heading(_ name: String) -> String {
        let spaced = name.replacingOccurrences(of: "_", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    /// What the form starts with: the input's default, else the first
    /// option, else off.
    public var startingValue: JSONValue? {
        if let initial { return initial }
        switch kind {
        case .choice: return options.first?.value
        case .toggle: return .bool(false)
        case .text: return nil
        }
    }
}
