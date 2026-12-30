//
//  ConfigHistoryFixtures.swift
//  osaurus
//
//  Seeded configuration history for evaluation lanes: real applies to the
//  (isolated) live store, each recorded with the caller, request, label, and
//  time a case needs, so questions about past changes have real versions to
//  read and revert to.
//

import Foundation

public enum ConfigHistoryFixtures {
    public struct Step: Sendable {
        public let yaml: String
        public let prune: Bool
        public let caller: ConfigChangeCaller
        public let requestText: String?
        public let label: String?
        public let takenAt: Date

        public init(
            yaml: String, prune: Bool = false, caller: ConfigChangeCaller, requestText: String? = nil,
            label: String? = nil, takenAt: Date
        ) {
            self.yaml = yaml
            self.prune = prune
            self.caller = caller
            self.requestText = requestText
            self.label = label
            self.takenAt = takenAt
        }
    }

    public struct SeedError: LocalizedError {
        public let step: Int
        public let reason: String
        public var errorDescription: String? { "step \(step): \(reason)" }
    }

    /// Replaces the history with the document as found (version 0, taken at
    /// `foundAt`, named `foundLabel`; `prepare` is applied first so the case
    /// starts from a known state) followed by one version per step. Each
    /// step's document is applied to the live store first; a step that does
    /// not fully land (failed, cancelled, waiting on the user) or changes
    /// nothing throws, since the history would no longer be the one the case
    /// describes. Steps can't create providers: that opens the credential
    /// sheet. The live document ends at the last step.
    public static func seed(
        _ steps: [Step], foundAt: Date, foundLabel: String? = nil, prepare: String? = nil
    ) async throws {
        let database = ConfigHistoryRecorder.database
        if let prepare {
            // No history caller: the seed writes its own rows below.
            let document = try ConfigYAML.decode(prepare)
            let results = await ConfigApplier.apply(document: document, prune: false, caller: nil)
            if let missed = results.first(where: { $0.status != .done }) {
                throw SeedError(
                    step: 0, reason: "\(missed.section) \(missed.target) \(missed.status.rawValue): \(missed.message ?? "")")
            }
        }
        try database.deleteAll()
        if let found = try database.append(
            yaml: try await canonicalLiveDocument(), caller: .observed(noticedAt: .launch), takenAt: foundAt),
            let foundLabel
        {
            try database.setLabel(foundLabel, sequence: found.sequence)
        }
        for (index, step) in steps.enumerated() {
            let document = try ConfigYAML.decode(step.yaml)
            let results = await ConfigApplier.apply(document: document, prune: step.prune, caller: nil)
            if let missed = results.first(where: { $0.status != .done }) {
                throw SeedError(
                    step: index + 1,
                    reason: "\(missed.section) \(missed.target) \(missed.status.rawValue): \(missed.message ?? "")")
            }
            guard
                let row = try database.append(
                    yaml: try await canonicalLiveDocument(), caller: step.caller, requestText: step.requestText,
                    takenAt: step.takenAt)
            else { throw SeedError(step: index + 1, reason: "the document did not change") }
            if let label = step.label { try database.setLabel(label, sequence: row.sequence) }
        }
        await ConfigHistoryRecorder.refreshLatestSequence()
    }

    /// Empties the history after a case.
    public static func clear() async {
        try? ConfigHistoryRecorder.database.deleteAll()
        await ConfigHistoryRecorder.refreshLatestSequence()
    }

    /// Sections a case's changes are undone in by applying them again as they
    /// were. Entity lists (agents, providers, MCP servers, automations,
    /// commands, collections) are swept by id instead; models, plugins and
    /// harness runtimes install or delete things outside the document.
    public static let restorableSections: Set<ConfigSectionID> = [
        .memory, .defaultAgent, .configurator, .activeAgent, .modelDefaults, .chat, .app, .tools,
        .delegation, .channels, .searchProviders,
    ]

    /// The restorable sections as they are now, taken before a case.
    public static func snapshot() async -> OsaurusConfigDocument {
        await ConfigExporter.exportOffMain(sections: restorableSections)
    }

    /// Applies each restorable section that differs from `snapshot` as it was,
    /// so one trial's change is not the next trial's starting state. No
    /// history row is written. Returns the sections put back and the items
    /// that did not apply.
    @discardableResult
    public static func restore(_ snapshot: OsaurusConfigDocument) async -> (
        restored: [ConfigSectionID], failed: [String]
    ) {
        let live = await ConfigExporter.exportOffMain(sections: restorableSections)
        let changed = restorableSections.filter { section in
            (try? ConfigYAML.canonical(snapshot.filtered(to: [section])))
                != (try? ConfigYAML.canonical(live.filtered(to: [section])))
        }
        guard !changed.isEmpty else { return ([], []) }
        let document = snapshot.filtered(to: changed)
        let results = await ConfigApplier.apply(document: document, prune: false, caller: nil)
        let failed = results.filter { $0.status != .done }.map {
            "\($0.section) \($0.target) \($0.status.rawValue): \($0.message ?? "")"
        }
        return (changed.sorted { $0.rawValue < $1.rawValue }, failed)
    }

    /// One recorded change, for a case to check who made it and why.
    public struct Change: Codable, Sendable {
        public let sequence: Int64
        public let caller: String
        public let sessionId: String?
        public let approved: Bool
        public let requestText: String?
        public let sections: [String]
        /// Who asked, when `caller` is a template.
        public var askedBy: String?
        public var askedBySession: String?
    }

    /// The recorded changes that weren't only noticed, oldest first.
    public static func changes() -> [Change] {
        ((try? ConfigHistoryRecorder.database.list(limit: 200)) ?? []).filter { !$0.caller.isObserved }.map {
            Change(
                sequence: Int64($0.sequence), caller: $0.caller.kind, sessionId: $0.caller.detail,
                approved: $0.approvalId != nil, requestText: $0.requestText,
                sections: $0.sectionsChanged.map(\.rawValue).sorted(), askedBy: $0.askedBy?.kind,
                askedBySession: $0.askedBy?.detail)
        }.sorted { $0.sequence < $1.sequence }
    }

    /// The whole document as it is now; empty if it can't be rendered.
    public static func canonicalDocument() async -> String { (try? await canonicalLiveDocument()) ?? "" }

    private static func canonicalLiveDocument() async throws -> String {
        try ConfigYAML.canonical(await ConfigExporter.exportOffMain())
    }
}
