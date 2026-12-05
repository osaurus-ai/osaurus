//
//  WorkflowWidget.swift
//  osaurus
//
//  One of a workflow's Home widgets: a view written once, as data, over the
//  output of the workflow's latest run. Components come from the fixed
//  `osaurus.home/1` catalog (`WidgetCatalog`) in the A2UI component shape:
//  a flat list with one `root`, parents naming children by id, values that
//  are literals, `{"@path": "/x"}` pointers into the output, or
//  `{"@call": …}` functions. Osaurus draws every component natively; a
//  widget never runs code, calls tools or loads anything.
//
//  Component properties stay as JSON so a widget with a property this
//  build does not know still decodes and `WidgetValidator` can name it.
//

import Foundation

public struct WorkflowWidget: Codable, Equatable, Sendable, Identifiable {
    public enum Size: String, Codable, Sendable, CaseIterable, Identifiable {
        /// One board column.
        case half
        /// Both board columns.
        case full

        public var id: String { rawValue }
    }

    public static let catalogID = "osaurus.home/1"
    public static let maximumWidgets = 5
    /// One widget's encoded size at most.
    public static let maximumBytes = 64 * 1024
    public static let maximumComponents = 150
    public static let maximumDepth = 8
    /// Rows a list, table or timeline draws at most.
    public static let maximumRows = 50
    public static let maximumPoints = 200
    public static let maximumTextLength = 2_000
    /// Earlier runs a chart over runs reads at most.
    public static let maximumRuns = 90
    /// The id of the component every widget draws from.
    public static let rootID = "root"

    /// Stable within the workflow; the board names a widget by it.
    public var id: String
    public var title: String
    /// One line, shown in Add widget.
    public var summary: String?
    /// A symbol from `WidgetCatalog.icons` beside the title.
    public var icon: String?
    public var size: Size
    public var catalog: String
    public var components: [WidgetComponent]
    /// Invented output in `output_schema`'s shape, for previews before a
    /// real run. Never a run's output: it travels with the template.
    public var sample: JSONValue?
    /// The inputs a newly placed copy starts with; each copy may hold its
    /// own (`HomeBoardEntry.parameters`) and shows only runs with them.
    public var runInput: JSONValue?

    public init(
        id: String, title: String, summary: String? = nil, icon: String? = nil, size: Size = .half,
        components: [WidgetComponent], sample: JSONValue? = nil, runInput: JSONValue? = nil
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.icon = icon
        self.size = size
        self.catalog = Self.catalogID
        self.components = components
        self.sample = sample
        self.runInput = runInput
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, title, summary, icon, size, catalog, components, sample
        case runInput = "run_input"
    }

    /// The top-level keys the format has.
    public static let fieldNames: Set<String> = Set(CodingKeys.allCases.map(\.rawValue))

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        size = try c.decodeIfPresent(Size.self, forKey: .size) ?? .half
        catalog = try c.decode(String.self, forKey: .catalog)
        components = try c.decode([WidgetComponent].self, forKey: .components)
        sample = try c.decodeIfPresent(JSONValue.self, forKey: .sample)
        runInput = try c.decodeIfPresent(JSONValue.self, forKey: .runInput)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encodeIfPresent(summary, forKey: .summary)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encode(size, forKey: .size)
        try c.encode(catalog, forKey: .catalog)
        try c.encode(components, forKey: .components)
        try c.encodeIfPresent(sample, forKey: .sample)
        try c.encodeIfPresent(runInput, forKey: .runInput)
    }

    /// A build draws only the catalog version it knows; anything else gets
    /// the Last result card.
    public var isDrawable: Bool { catalog == Self.catalogID }

    public func component(_ id: String) -> WidgetComponent? { components.first { $0.id == id } }

    /// The widget as JSON, for the validator and the Architect.
    public var jsonValue: JSONValue {
        guard let data = try? JSONEncoder().encode(self), let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }
        return value
    }

    public static func decode(_ value: JSONValue) throws -> WorkflowWidget {
        try JSONDecoder().decode(WorkflowWidget.self, from: JSONEncoder().encode(value))
    }

    /// The most earlier runs a chart over runs on this widget reads.
    public var runsRead: Int {
        components.filter { $0.component == "Chart" && $0.string("over") == "runs" }
            .map { min($0.int("limit") ?? 30, Self.maximumRuns) }.max() ?? 0
    }

    /// What the widget mostly shows, for evals and the Architect's summary.
    public var kind: WidgetKind {
        let types = components.map(\.component)
        if components.contains(where: { WidgetAction.declaresFields($0["action"]) }) { return .capture }
        for type in types {
            switch type {
            case "Chart": return .chart
            case "Table": return .table
            case "Timeline": return .agenda
            case "List": return .list
            default: continue
            }
        }
        if types.contains("Stat") { return .stat }
        if types.contains("Progress") { return .progress }
        if types.contains("Image") || types.contains("FileChip") { return .media }
        if types.contains("Button") { return .quickAction }
        return .digest
    }
}

public enum WidgetKind: String, Sendable, CaseIterable {
    case stat, list, table, chart, digest, agenda, progress, media, capture
    case quickAction = "quick_action"
    /// The Last result card of a workflow with no widget of its own.
    case lastResult = "last_result"
}

/// One component: its id, its catalog type, and the rest of its
/// properties as written.
public struct WidgetComponent: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var component: String
    public var properties: [String: JSONValue]

    public init(id: String, component: String, properties: [String: JSONValue] = [:]) {
        self.id = id
        self.component = component
        self.properties = properties
    }

    public init(from decoder: Decoder) throws {
        var all = try decoder.singleValueContainer().decode([String: JSONValue].self)
        guard case .string(let id)? = all.removeValue(forKey: "id") else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "component needs a string `id`"))
        }
        guard case .string(let type)? = all.removeValue(forKey: "component") else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "component `\(id)` needs a string `component`"))
        }
        self.id = id
        self.component = type
        self.properties = all
    }

    public func encode(to encoder: Encoder) throws {
        var all = properties
        all["id"] = .string(id)
        all["component"] = .string(component)
        var c = encoder.singleValueContainer()
        try c.encode(all)
    }

    public subscript(_ key: String) -> JSONValue? { properties[key] }

    /// A property written as plain text.
    public func string(_ key: String) -> String? { properties[key]?.stringValue }

    public func int(_ key: String) -> Int? {
        properties[key]?.numberValue.map { $0.clampedInt(.toNearestOrAwayFromZero, in: 0...10_000) }
    }

    /// The child ids a container names, or its repeat template.
    public var children: WidgetChildren? {
        switch properties["children"] {
        case .array(let list)?: return .ids(list.compactMap(\.stringValue))
        case .object(let o)?:
            guard let path = o["path"]?.stringValue, let componentID = o["componentId"]?.stringValue else { return nil }
            return .template(path: path, componentID: componentID)
        default: return nil
        }
    }
}

public enum WidgetChildren: Equatable, Sendable {
    case ids([String])
    /// One `componentID` per item of the array at `path`.
    case template(path: String, componentID: String)
}
