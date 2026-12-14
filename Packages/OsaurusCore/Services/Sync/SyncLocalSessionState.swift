//
//  SyncLocalSessionState.swift
//  osaurus
//
//  Per-session state that stays on this device: the folder bookmark, tool
//  step logs, turn fields that didn't fit a synced app data write, and the
//  file paths synced turns leave out. One file per session under
//  `sync-local/`, honoring the at-rest policy.
//

import Foundation

struct SyncLocalSessionState: Codable, Sendable {
    var folderBookmark: Data?
    /// Turn id → call id → step log.
    var toolCallLogs: [String: [String: SubagentRunLog]] = [:]
    /// Turn id → JSON object of fields dropped from the synced write.
    var overflow: [String: Data] = [:]
    /// Turn id → JSON object of what the synced write said without this
    /// Mac's file paths (`SyncConversationMapper.withoutHostPaths`).
    var hostPaths: [String: Data]?

    var isEmpty: Bool {
        folderBookmark == nil && toolCallLogs.isEmpty && overflow.isEmpty && (hostPaths ?? [:]).isEmpty
    }

    func overflowObject(forTurn id: UUID) -> JSONObject? {
        SyncConversationMapper.parseObject(overflow[id.uuidString.lowercased()])
    }

    func hostPathsObject(forTurn id: UUID) -> JSONObject? {
        SyncConversationMapper.parseObject(hostPaths?[id.uuidString.lowercased()])
    }
}

enum SyncLocalSessionStore {
    private static func url(for sessionId: UUID) -> URL {
        OsaurusPaths.syncLocalState().appendingPathComponent("\(sessionId.uuidString.lowercased()).json")
    }

    static func load(_ sessionId: UUID) -> SyncLocalSessionState? {
        guard let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url(for: sessionId)) else { return nil }
        return try? JSONDecoder().decode(SyncLocalSessionState.self, from: data)
    }

    static func save(_ state: SyncLocalSessionState, for sessionId: UUID) {
        guard !state.isEmpty else {
            delete(sessionId)
            return
        }
        do {
            let data = try JSONEncoder().encode(state)
            try EncryptedFileStore.writePolicyAware(data, toPlaintextURL: url(for: sessionId))
        } catch {
            print("[SyncLocalSessionStore] Failed to save local state for \(sessionId): \(error)")
        }
    }

    static func delete(_ sessionId: UUID) {
        EncryptedFileStore.removeTwins(forPlaintextURL: url(for: sessionId))
    }

    /// Local state for `session`: its bookmark, step logs, and the overflow
    /// and host paths of each turn as it was just encoded.
    static func state(
        for session: ChatSessionData,
        overflow: [UUID: JSONObject],
        hostPaths: [UUID: JSONObject] = [:]
    ) -> SyncLocalSessionState {
        var state = SyncLocalSessionState(folderBookmark: session.folderBookmark)
        for turn in session.turns where !turn.toolCallLogs.isEmpty {
            state.toolCallLogs[turn.id.uuidString.lowercased()] = turn.toolCallLogs
        }
        for (turnId, object) in overflow where !object.isEmpty {
            if let data = try? SyncConversationMapper.serialize(object) {
                state.overflow[turnId.uuidString.lowercased()] = data
            }
        }
        for (turnId, object) in hostPaths where !object.isEmpty {
            if let data = try? SyncConversationMapper.serialize(object) {
                state.hostPaths = state.hostPaths ?? [:]
                state.hostPaths?[turnId.uuidString.lowercased()] = data
            }
        }
        return state
    }

    /// Records one turn's host paths ahead of the next save, which rewrites
    /// the whole state.
    static func saveHostPaths(_ object: JSONObject, forTurn turnId: UUID, session sessionId: UUID) {
        guard !object.isEmpty, let data = try? SyncConversationMapper.serialize(object) else { return }
        var state = load(sessionId) ?? SyncLocalSessionState()
        state.hostPaths = state.hostPaths ?? [:]
        state.hostPaths?[turnId.uuidString.lowercased()] = data
        save(state, for: sessionId)
    }
}
