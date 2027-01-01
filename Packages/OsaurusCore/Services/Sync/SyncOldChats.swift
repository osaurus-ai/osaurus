//
//  SyncOldChats.swift
//  osaurus
//
//  The synced chats while their update didn't go through: read from the store
//  as it was before, never written and never online. `SyncConversationStore`
//  asks here when no core is open.
//

import Foundation
import OsaurusSync

final class SyncOldChats: @unchecked Sendable {
    static let shared = SyncOldChats()

    private let lock = NSLock()
    private var store: OldStore?
    private var scopes: [UUID: String] = [:]
    private static let pageSize: UInt32 = 500

    private init() {}

    var isOpen: Bool { lock.withLock { store != nil } }

    func open(directory: URL, keyStore: KeyStore) throws {
        close()
        let opened = try openOldStore(dataDir: directory.path, keyStore: keyStore)
        lock.withLock { store = opened }
    }

    /// Releases the data directory. Before the core opens, or the copy goes back.
    func close() {
        let old = lock.withLock {
            defer {
                store = nil
                scopes.removeAll()
            }
            return store
        }
        old?.close()
    }

    private func conversations() -> [Conversation] {
        guard let store = lock.withLock({ store }), let all = try? store.conversations() else { return [] }
        return all.filter { $0.kind == .conversation && !SyncConversationMapper.isAppInternal($0) }
    }

    /// Every chat without its messages. Each is read-only.
    func sessions() -> [ChatSessionData] {
        var found: [UUID: String] = [:]
        let sessions = conversations().map { conversation -> ChatSessionData in
            var session = SyncConversationMapper.session(from: conversation)
            session.isReadOnlyArchive = true
            found[session.id] = conversation.scope
            return session
        }
        lock.withLock { if store != nil { scopes = found } }
        return sessions
    }

    func turnCounts(forAgent agentId: UUID?) -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for conversation in conversations() {
            if let agentId, conversation.tag(SyncConversationMapper.TagKey.agentId) != agentId.uuidString.lowercased() { continue }
            counts[SyncConversationMapper.sessionId(of: conversation)] = Int(conversation.messageCount)
        }
        return counts
    }

    func session(id: UUID) -> ChatSessionData? {
        guard let store = lock.withLock({ store }), var session = sessions().first(where: { $0.id == id }),
            let scope = lock.withLock({ scopes[id] })
        else { return nil }
        let local = SyncLocalSessionStore.load(id)
        session.folderBookmark = local?.folderBookmark
        var seen: Set<UUID> = []
        session.turns = messages(scope: scope, store: store).compactMap { message in
            let decoded = SyncConversationMapper.turn(
                from: message,
                readBlob: { Self.data($0, scope: scope, store: store) },
                materialize: { Self.materialize($0, sha256: $1, inlineLimit: $2, scope: scope, store: store) },
                hostPaths: nil)
            // A reply both a save and its stream wrote is there twice.
            return seen.insert(decoded.turn.id).inserted ? decoded.turn : nil
        }
        return session
    }

    private func messages(scope: String, store: OldStore) -> [SyncMessage] {
        var pages: [[SyncMessage]] = []
        var cursor: PageCursor?
        repeat {
            guard let page = try? store.messages(scope: scope, before: cursor, limit: Self.pageSize) else { break }
            pages.append(page.messages)
            cursor = page.nextCursor
        } while cursor != nil
        return pages.reversed().flatMap { $0 }
    }

    private static func data(_ blob: Blob, scope: String, store: OldStore) -> Data? {
        guard let path = try? store.attachmentPath(scope: scope, hash: blob.hash) else { return nil }
        return try? Data(contentsOf: URL(fileURLWithPath: path))
    }

    private static func materialize(
        _ blob: Blob, sha256: String?, inlineLimit: Int, scope: String, store: OldStore
    ) -> SyncConversationMapper.MaterializedAttachment? {
        if let sha256, AttachmentBlobStore.exists(sha256) { return .cached(hash: sha256, byteCount: Int(blob.size)) }
        guard let data = data(blob, scope: scope, store: store) else {
            return sha256.map { .cached(hash: $0, byteCount: Int(blob.size)) }
        }
        if data.count < inlineLimit { return .inline(data) }
        guard let hash = try? AttachmentBlobStore.write(data) else { return .inline(data) }
        return .cached(hash: hash, byteCount: data.count)
    }
}
