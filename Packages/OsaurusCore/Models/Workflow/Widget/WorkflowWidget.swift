//
//  WorkflowWidget.swift
//  osaurus
//
//  A workflow's Home widget: a layout written once, as data, over the
//  workflow's latest result. Components come from the fixed
//  `osaurus.widget/1` catalog (`WidgetCatalog`) in the A2UI component
//  shape: a flat list, parents naming children by id, values that are
//  literals, `{"@path": "/output/x"}` bindings, or `{"@call": …}`
//  functions. Osaurus draws every component natively; a widget never runs
//  code or loads web content.
//
//  Component properties stay as JSON so a block with a property this
//  build does not know still decodes and `WidgetValidator` can name it.
//

import Foundation

public struct WorkflowWidget: Codable, Equatable, Sendable {
    public enum Size: String, Codable, Sendable, CaseIterable, Identifiable {
        /// One board column.
        case small
        /// Both board columns.
        case wide

        public var id: String { rawValue }
    }

    public static let currentVersion = 1
    public static let catalogID = "osaurus.widget/1"
    /// The block's encoded size at most.
    public static let maximumBytes = 48 * 1024
    public static let maximumComponents = 150
    public static let maximumDepth = 8
    /// Rows a list or table draws at most.
    public static let maximumRows = 50
    public static let maximumPoints = 200
    public static let maximumTextLength = 2_000
    public static let maximumHistory = 90

    public var version: Int
    public var catalog: String
    public var title: String?
    public var description: String?
    public var icon: String?
    public var sizes: [Size]
    public var defaultSize: Size?
    /// Earlier successful runs offered under `/history`, 0 to 90.
    public var history: Int?
    /// The root component's id for each size, by `Size.rawValue`.
    public var roots: [String: String]
    public var components: [WidgetComponent]
    /// Starting values for the widget's own inputs, by input name.
    public var formDefaults: [String: JSONValue]?
    /// Example data in the data model's shape, for previews before a real
    /// run exists.
    public var sample: Sample?

    public struct Sample: Codable, Equatable, Sendable {
        public var output: JSONValue
        public var inputs: JSONValue?
        public var history: [JSONValue]?
        /// The Architect wrote this data with personal details replaced by
        /// placeholders. Only such a sample is kept when the workflow is
        /// shared.
        public var placeholder: Bool?

        public init(
            output: JSONValue, inputs: JSONValue? = nil, history: [JSONValue]? = nil, placeholder: Bool? = nil
        ) {
            self.output = output
            self.inputs = inputs
            self.history = history
            self.placeholder = placeholder
        }
    }

    public init(
        title: String? = nil, description: String? = nil, icon: String? = nil, sizes: [Size],
        defaultSize: Size? = nil, history: Int? = nil, roots: [String: String], components: [WidgetComponent],
        formDefaults: [String: JSONValue]? = nil, sample: Sample? = nil
    ) {
        self.version = Self.currentVersion
        self.catalog = Self.catalogID
        self.title = title
        self.description = description
        self.icon = icon
        self.sizes = sizes
        self.defaultSize = defaultSize
        self.history = history
        self.roots = roots
        self.components = components
        self.formDefaults = formDefaults
        self.sample = sample
    }

    enum CodingKeys: String, CodingKey, CaseIterable {
        case version, catalog, title, description, icon, sizes, history, roots, components, sample
        case defaultSize = "default_size"
        case formDefaults = "form_defaults"
    }

    /// The top-level keys the format has.
    public static let fieldNames: Set<String> = Set(CodingKeys.allCases.map(\.rawValue))

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        catalog = try c.decode(String.self, forKey: .catalog)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        icon = try c.decodeIfPresent(String.self, forKey: .icon)
        sizes = try c.decode([Size].self, forKey: .sizes)
        defaultSize = try c.decodeIfPresent(Size.self, forKey: .defaultSize)
        history = try c.decodeIfPresent(Int.self, forKey: .history)
        roots = try c.decode([String: String].self, forKey: .roots)
        components = try c.decode([WidgetComponent].self, forKey: .components)
        formDefaults = try c.decodeIfPresent([String: JSONValue].self, forKey: .formDefaults)
        sample = try c.decodeIfPresent(Sample.self, forKey: .sample)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(catalog, forKey: .catalog)
        try c.encodeIfPresent(title, forKey: .title)
        try c.encodeIfPresent(description, forKey: .description)
        try c.encodeIfPresent(icon, forKey: .icon)
        try c.encode(sizes, forKey: .sizes)
        try c.encodeIfPresent(defaultSize, forKey: .defaultSize)
        try c.encodeIfPresent(history, forKey: .history)
        try c.encode(roots, forKey: .roots)
        try c.encode(components, forKey: .components)
        try c.encodeIfPresent(formDefaults, forKey: .formDefaults)
        try c.encodeIfPresent(sample, forKey: .sample)
    }

    /// A build draws only the catalog and version it knows; anything else
    /// gets the default card.
    public var isDrawable: Bool { version == Self.currentVersion && catalog == Self.catalogID }

    public func component(_ id: String) -> WidgetComponent? { components.first { $0.id == id } }

    /// The size used when the widget is first added.
    public var initialSize: Size {
        if let defaultSize, sizes.contains(defaultSize) { return defaultSize }
        return sizes.first ?? .small
    }

    /// The root for `size`, falling back to another size's root.
    public func rootID(for size: Size) -> String? {
        roots[size.rawValue] ?? sizes.lazy.compactMap { roots[$0.rawValue] }.first ?? roots.values.sorted().first
    }

    /// Earlier runs `/history` carries.
    public var historyCount: Int { min(max(history ?? 0, 0), Self.maximumHistory) }

    /// The block as JSON, for the validator and the Architect.
    public var jsonValue: JSONValue {
        guard let data = try? JSONEncoder().encode(self), let value = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return .null }
        return value
    }

    public static func decode(_ value: JSONValue) throws -> WorkflowWidget {
        try JSONDecoder().decode(WorkflowWidget.self, from: JSONEncoder().encode(value))
    }

    /// The input components (`TextField`, `Choice`, `Toggle`) by name.
    public var inputNames: [String] {
        components.filter { WidgetCatalog.inputComponents.contains($0.component) }.compactMap { $0.string("name") }
    }

    /// How the Add widget sheet names its kind: what the root (or the
    /// first data component under it) is.
    public var kind: WidgetKind {
        if components.contains(where: { WidgetCatalog.inputComponents.contains($0.component) }) { return .form }
        for type in components.map(\.component) {
            switch type {
            case "Chart": return .chart
            case "Table": return .table
            case "List", "Checklist": return .list
            default: continue
            }
        }
        if components.contains(where: { $0.component == "Stat" || $0.component == "Progress" }) { return .number }
        return .text
    }
}

public enum WidgetKind: String, Sendable, CaseIterable {
    case number, list, table, chart, text, form
    /// The default card of a workflow with no widget.
    case basic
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
