//
//  ChatExportOptions.swift
//  osaurus
//
//  User-selectable flags for chat export. Persisted via UserDefaults
//  so the export chooser remembers the user's last selection.
//

import Foundation

public struct ChatExportOptions: Codable, Equatable, Sendable {
    public var includeTimestamps: Bool
    public var includeDeltas: Bool
    public var includeTokenUsage: Bool
    /// Each assistant turn's saved reasoning text, quoted above its answer.
    public var includeThinking: Bool
    /// Stop reason, latency, prompt token counts, context exclusion, and the
    /// tool call ids that pair each tool result with its call.
    public var includeDiagnostics: Bool

    public init(
        includeTimestamps: Bool = false,
        includeDeltas: Bool = false,
        includeTokenUsage: Bool = false,
        includeThinking: Bool = false,
        includeDiagnostics: Bool = false
    ) {
        self.includeTimestamps = includeTimestamps
        self.includeDeltas = includeDeltas
        self.includeTokenUsage = includeTokenUsage
        self.includeThinking = includeThinking
        self.includeDiagnostics = includeDiagnostics
    }

    /// Selections saved before a flag existed decode with that flag off
    /// rather than discarding the whole remembered choice.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        includeTimestamps = try container.decodeIfPresent(Bool.self, forKey: .includeTimestamps) ?? false
        includeDeltas = try container.decodeIfPresent(Bool.self, forKey: .includeDeltas) ?? false
        includeTokenUsage = try container.decodeIfPresent(Bool.self, forKey: .includeTokenUsage) ?? false
        includeThinking = try container.decodeIfPresent(Bool.self, forKey: .includeThinking) ?? false
        includeDiagnostics = try container.decodeIfPresent(Bool.self, forKey: .includeDiagnostics) ?? false
    }

    /// True if anything timing-related should appear in the turn headers.
    public var hasAnyTimingFlag: Bool {
        includeTimestamps || includeDeltas || includeTokenUsage
    }

    private static let defaultsKey = "chat.export.options.lastChoice"

    public static func loadLast() -> ChatExportOptions {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
            let value = try? JSONDecoder().decode(ChatExportOptions.self, from: data)
        else { return ChatExportOptions() }
        return value
    }

    public func saveAsLast() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        UserDefaults.standard.set(data, forKey: Self.defaultsKey)
    }
}

extension ChatSessionData {
    /// True if at least one turn carries any timing data. Used by the
    /// chooser to enable / disable the page-2 toggles.
    public var hasAnyTimingData: Bool {
        turns.contains { turn in
            turn.createdAt != nil
                || turn.completedAt != nil
                || turn.generationTokenCount != nil
                || turn.timeToFirstToken != nil
                || turn.generationTokensPerSecond != nil
                || turn.modelLoadSeconds != nil
                || turn.lastOutputAt != nil
        }
    }

    /// True if at least one turn kept reasoning text to export.
    public var hasAnyThinking: Bool {
        turns.contains { !$0.thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}
