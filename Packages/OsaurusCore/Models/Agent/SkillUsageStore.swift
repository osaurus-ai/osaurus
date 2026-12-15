//
//  SkillUsageStore.swift
//  osaurus
//
//  When each agent last loaded each skill. The prompt's skills list puts an
//  agent's own recent skills first, so a large library still opens on the
//  handful that agent actually uses.
//

import Foundation

@MainActor
public final class SkillUsageStore {
    public static let shared = SkillUsageStore()

    /// Entries kept per agent; older ones fall off.
    static let maxPerAgent = 64

    private struct Snapshot: Codable {
        var agents: [String: [String: Date]] = [:]
    }

    private var cached: (url: URL, snapshot: Snapshot)?

    private static var fileURL: URL {
        OsaurusPaths.skills().appendingPathComponent("usage.json")
    }

    public func record(skillId: UUID, agentId: UUID?, at date: Date = Date()) {
        guard let agentId else { return }
        var snapshot = load()
        var entries = snapshot.agents[agentId.uuidString] ?? [:]
        entries[skillId.uuidString] = date
        if entries.count > Self.maxPerAgent {
            let keep = entries.sorted { $0.value > $1.value }.prefix(Self.maxPerAgent)
            entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        snapshot.agents[agentId.uuidString] = entries
        save(snapshot)
    }

    /// Last-use time per skill id for `agentId`.
    public func lastUsed(by agentId: UUID) -> [UUID: Date] {
        let entries = load().agents[agentId.uuidString] ?? [:]
        var result: [UUID: Date] = [:]
        for (key, date) in entries {
            if let id = UUID(uuidString: key) { result[id] = date }
        }
        return result
    }

    private func load() -> Snapshot {
        let url = Self.fileURL
        if let cached, cached.url == url { return cached.snapshot }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot =
            (try? Data(contentsOf: url)).flatMap { try? decoder.decode(Snapshot.self, from: $0) }
            ?? Snapshot()
        cached = (url, snapshot)
        return snapshot
    }

    private func save(_ snapshot: Snapshot) {
        let url = Self.fileURL
        cached = (url, snapshot)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(snapshot) else { return }
        OsaurusPaths.ensureExistsSilent(url.deletingLastPathComponent())
        try? data.write(to: url, options: .atomic)
    }
}
