//
//  WorkflowCollection.swift
//  osaurus
//
//  How the library is organized on this Mac: collections the person makes
//  (a workflow is in at most one), the face each workflow wears (a symbol
//  and a color, derived from its name until the person picks one), and
//  where each workflow came from. All three are local to this Mac: never
//  part of a template, never exported or published. Being in a collection
//  never changes who can start a workflow.
//

import Foundation

/// The colors a workflow or collection can wear, in the theme's data
/// series order. Views map them onto `DataInk`.
public enum WorkflowColor: String, Codable, CaseIterable, Sendable {
    case blue, green, orange, purple, teal, pink, indigo, cyan, gray
}

/// A workflow's or collection's look: an SF Symbol on a tinted tile.
public struct WorkflowFace: Equatable, Sendable {
    public var glyph: String
    public var color: WorkflowColor

    public init(glyph: String, color: WorkflowColor) {
        self.glyph = glyph
        self.color = color
    }

    static let fallbackGlyph = "flowchart"

    /// Topic words, checked in order against the name, then the tags, then
    /// the summary. The first rule that matches picks the symbol and color.
    static let rules: [(words: [String], glyph: String, color: WorkflowColor)] = [
        (["receipt", "invoice", "expense", "bookkeep", "ledger", "stripe", "tax", "budget", "finance"],
         "dollarsign.circle", .green),
        (["price", "stock", "shopping", "tracker"], "chart.line.uptrend.xyaxis", .green),
        (["headshot", "hairstyle", "photo", "image", "hero", "portrait", "picture"], "photo", .pink),
        (["design", "brand", "color", " ad ", " ads ", "concept"], "paintpalette", .pink),
        (["video", "youtube", "film", "clip"], "film", .cyan),
        (["podcast", "audio", "episode", "transcri"], "waveform", .cyan),
        (["mail", "email", "inbox", "reply"], "envelope", .blue),
        (["slack", "message", "chat", "post", "social", "tweet"], "bubble.left.and.bubble.right", .blue),
        (["calendar", "meeting", "agenda", "kickoff", "standup"], "calendar", .orange),
        (["research", "company", "contract", "paper", "digest", "news"], "magnifyingglass", .purple),
        (["brief", "daily", "morning", "recap", "review", "weekly"], "sun.max", .orange),
        (["github", "code", "release", "commit", "pull request", "opencode", " dev "],
         "chevron.left.forwardslash.chevron.right", .indigo),
        (["csv", "spreadsheet", "table", "data", "sheet"], "tablecells", .indigo),
        (["card", "print", "pdf", "worksheet", "holiday"], "printer", .orange),
        (["character", "d&d", "game", "fun"], "dice", .purple),
        (["screenshot", "file", "folder", "download", "cleanup", "archive"], "folder", .teal),
        (["newsletter", "write", "writing", "notes", "text", "slop", "draft"], "text.alignleft", .orange),
        (["client", "onboard", "customer"], "person.2", .teal),
    ]

    /// The look a workflow gets until the person picks one: from its topic
    /// when a word says it, else the flowchart in a color hashed from the
    /// name, so a large library never looks uniform.
    public static func derived(name: String, tags: [String] = [], summary: String? = nil) -> WorkflowFace {
        let fields = [name, tags.joined(separator: " "), summary ?? ""].map { " " + $0.lowercased() + " " }
        for field in fields {
            for rule in rules where rule.words.contains(where: { field.contains($0) }) {
                return WorkflowFace(glyph: rule.glyph, color: rule.color)
            }
        }
        return WorkflowFace(glyph: fallbackGlyph, color: hashedColor(name))
    }

    /// FNV-1a over the lower-cased name, so a name keeps its color across
    /// launches and Macs.
    static func hashedColor(_ seed: String) -> WorkflowColor {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in seed.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        let series = WorkflowColor.allCases.filter { $0 != .gray }
        return series[Int(hash % UInt64(series.count))]
    }
}

/// Where a workflow came from, for the library's From the Store, Made by
/// You and Starters filters and its origin column.
public enum WorkflowOrigin: String, Codable, CaseIterable, Sendable {
    /// Bundled with Osaurus: a team starter (`TeamSeeder`) or a built-in
    /// template from the ready-made gallery.
    case starter
    /// Installed from the Osaurus Store.
    case store
    /// Imported from a file someone else made.
    case file
    /// Made on this Mac with the Architect.
    case mine
    /// Listed by a workspace this Mac belongs to.
    case workspace

    public var label: String {
        switch self {
        case .starter: return L("Starter")
        case .store: return L("From the Store")
        case .file: return L("From a file")
        case .mine: return L("Made by you")
        case .workspace: return L("From a workspace")
        }
    }

    /// The one-time inference for workflows installed before origins were
    /// stored: a store listing says store (or workspace), a bundled
    /// template says starter, one this Mac published, with no author, or
    /// signed by one of this Mac's identities says mine, anything else
    /// came in as a file.
    static func inferred(
        source: InstalledWorkflow.Source?, templateID: UUID, authorAddress: String?,
        starterTemplateIDs: Set<UUID>, publishedHere: Bool = false, isOwnAddress: (String) -> Bool
    ) -> WorkflowOrigin {
        if let source { return source.workspaceID == nil ? .store : .workspace }
        if starterTemplateIDs.contains(templateID) { return .starter }
        if publishedHere { return .mine }
        guard let address = authorAddress?.trimmingCharacters(in: .whitespaces), !address.isEmpty else { return .mine }
        return isOwnAddress(address) ? .mine : .file
    }
}

/// A place in the library the person made. A workflow, a teammate's
/// hosted workflow, or a draft is in at most one.
public struct WorkflowCollection: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public var name: String
    public var glyph: String
    public var color: WorkflowColor
    /// Sidebar order, ascending.
    public var order: Int
    public var createdAt: Date

    public static let defaultGlyph = "folder"
    public static let maximumNameLength = 40

    public init(
        id: UUID = UUID(), name: String, glyph: String = WorkflowCollection.defaultGlyph,
        color: WorkflowColor = .blue, order: Int = 0, createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.glyph = glyph
        self.color = color
        self.order = order
        self.createdAt = createdAt
    }

    public var face: WorkflowFace { WorkflowFace(glyph: glyph, color: color) }

    enum CodingKeys: String, CodingKey {
        case id, name, glyph, color, order
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        glyph = try c.decodeIfPresent(String.self, forKey: .glyph) ?? Self.defaultGlyph
        color = (try? c.decodeIfPresent(WorkflowColor.self, forKey: .color)) ?? .blue
        order = try c.decodeIfPresent(Int.self, forKey: .order) ?? 0
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    /// Trimmed and capped; nil when nothing is left.
    public static func cleanedName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maximumNameLength))
    }
}
