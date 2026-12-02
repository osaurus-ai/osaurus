//
//  BrowserPageState.swift
//  OsaurusCore — Native Browser Use
//
//  The structured page the engine observes: headings, visible text and
//  controls in page order. Produced by `BrowserPageScripts.observe` in
//  production and built directly by the eval fixture world, then rendered
//  for the model by `BrowserStateFormatter`.
//

import Foundation

public struct BrowserPageState: Sendable, Equatable {
    public struct Control: Sendable, Equatable {
        public var id: Int
        public var role: String
        public var name: String
        public var value: String?
        public var states: [String]
        public var options: [String]
        public var moreOptions: Int
        public var href: String?
        public var isNew: Bool

        public init(
            id: Int, role: String, name: String, value: String? = nil, states: [String] = [],
            options: [String] = [], moreOptions: Int = 0, href: String? = nil, isNew: Bool = false
        ) {
            self.id = id
            self.role = role
            self.name = name
            self.value = value
            self.states = states
            self.options = options
            self.moreOptions = moreOptions
            self.href = href
            self.isNew = isNew
        }
    }

    public enum Item: Sendable, Equatable {
        case heading(String)
        case text(String)
        case control(Control)
        /// A cross-origin frame whose content the engine cannot reach.
        case frame(String)
    }

    public var url: String
    public var title: String
    /// 1-based viewport index of the current scroll position, and the page
    /// height in viewports.
    public var screen: Int
    public var screens: Int
    public var items: [Item]
    /// The walk stopped early on a very large page.
    public var truncated: Bool

    public init(
        url: String, title: String, screen: Int = 1, screens: Int = 1, items: [Item], truncated: Bool = false
    ) {
        self.url = url
        self.title = title
        self.screen = screen
        self.screens = screens
        self.items = items
        self.truncated = truncated
    }

    public var controls: [Control] {
        items.compactMap { if case .control(let c) = $0 { return c } else { return nil } }
    }

    public func control(id: Int) -> Control? {
        controls.first { $0.id == id }
    }

    /// Decodes the object `BrowserPageScripts.observe` returns.
    init?(script value: Any?) {
        guard let dict = value as? [String: Any] else { return nil }
        let rawItems = dict["items"] as? [[String: Any]] ?? []
        var items: [Item] = []
        items.reserveCapacity(rawItems.count)
        for raw in rawItems {
            switch raw["t"] as? String {
            case "h":
                if let text = raw["text"] as? String { items.append(.heading(text)) }
            case "x":
                if let text = raw["text"] as? String { items.append(.text(text)) }
            case "f":
                items.append(.frame(raw["src"] as? String ?? ""))
            case "c":
                guard let id = Self.int(raw["id"]) else { continue }
                items.append(
                    .control(
                        Control(
                            id: id,
                            role: raw["role"] as? String ?? "clickable",
                            name: raw["name"] as? String ?? "",
                            value: raw["value"] as? String,
                            states: raw["states"] as? [String] ?? [],
                            options: raw["options"] as? [String] ?? [],
                            moreOptions: Self.int(raw["more"]) ?? 0,
                            href: raw["href"] as? String,
                            isNew: raw["isNew"] as? Bool ?? false
                        )))
            default:
                continue
            }
        }
        self.init(
            url: dict["url"] as? String ?? "",
            title: dict["title"] as? String ?? "",
            screen: Self.int(dict["screen"]) ?? 1,
            screens: Self.int(dict["screens"]) ?? 1,
            items: items,
            truncated: dict["truncated"] as? Bool ?? false
        )
    }

    static func int(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double, d.isFinite { return Int(d) }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }
}
