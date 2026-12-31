//
//  ChatSessionsManager.swift
//  osaurus
//
//  Manages chat session list and persistence
//

import Combine
import Foundation
import SwiftUI

/// Manages all chat sessions and their persistence
@MainActor
final class ChatSessionsManager: ObservableObject {
    static let shared = ChatSessionsManager()

    /// All sessions sorted by updatedAt (most recent first)
    @Published private(set) var sessions: [ChatSessionData] = [] {
        didSet { sessionsRevision &+= 1 }
    }

    /// Currently selected session ID
    @Published var currentSessionId: UUID?

    private var cancellables: Set<AnyCancellable> = []

    /// Bumped on every change to `sessions`, so a background reload can tell
    /// a local mutation landed while it read.
    private var sessionsRevision = 0
    private var backgroundRefresh: Task<Void, Never>?
    private var backgroundRefreshQueued = false

    /// Whether `shared` has been created (and its synchronous first load
    /// paid). Lets the launch prewarm decide to warm the read path first
    /// instead of letting a speculative view construction be the first
    /// toucher.
    private(set) static var isInstantiated = false

    private static var prewarmedInitialSessions: [ChatSessionData]?

    /// Launch-prewarm entry point: open the sync core and read initial metadata
    /// off the main actor, then create `shared`, so init never blocks the launch
    /// main thread on Keychain/SQLite/SyncCore locks (APPLE-MACOS-3RT).
    static func prewarmShared() async {
        guard !isInstantiated else { return }
        if !SyncService.shared.isOpen {
            await Task.detached(priority: .userInitiated) { _ = try? SyncService.shared.open() }.value
        }
        let preloaded = await ChatSessionStore.loadAllAsync()
        if !isInstantiated {
            prewarmedInitialSessions = preloaded
        }
        _ = ChatSessionsManager.shared
        prewarmedInitialSessions = nil
    }

    private init() {
        Self.isInstantiated = true
        // Use prewarmed metadata when launched via `prewarmShared()` so startup
        // never blocks the main thread waiting on SyncCore; fall back to
        // synchronous load when initialized directly (e.g. unit tests).
        if let preloaded = Self.prewarmedInitialSessions {
            Self.prewarmedInitialSessions = nil
            sessions = preloaded
        } else {
            sessions = ChatSessionStore.loadAll()
        }
        sessions = Self.inCurrentMode(sessions)

        // Production-only launch-race recovery: if the initial load raced a
        // key rotation, `ChatSessionStore` deferred the DB open rather than
        // parking the launch main thread, leaving `sessions` empty. Reload
        // once the rotation settles. Armed only when the initial load came
        // back empty, and never under tests — a rotation in an unrelated suite
        // must not trigger a stray cross-suite DB reload on the main actor (see
        // RuntimeEnvironment.isUnderTests for the prior contactsd
        // main-actor-stall incident).
        //
        // The same rotation-complete signal also drains any turn writes that
        // `ChatSessionStore` had to defer while the DB was closed (#1737), so
        // arm the observer whenever the initial open could have been deferred —
        // not only when the list came back empty. Still never under tests, to
        // avoid a stray cross-suite DB reload on the main actor.
        if !RuntimeEnvironment.isUnderTests {
            NotificationCenter.default.publisher(for: StorageMutationGate.didFinishMutatingNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    ChatSessionStore.flushPendingSaves()
                    self?.refreshInBackground()
                }
                .store(in: &cancellables)

            // The initial load can also be deferred because the sync core
            // was still opening off the main thread. Reload once it's open.
            NotificationCenter.default.publisher(for: SyncService.didOpenNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    ChatSessionStore.flushPendingSaves()
                    self?.refreshInBackground()
                }
                .store(in: &cancellables)

            SyncInboundApplier.shared.start()
            SyncLegacyImporter.shared.startIfNeeded()
            SyncStatusModel.shared.start()
            SyncAccountModel.shared.start()
            SyncMoveModel.shared.start()
            SyncFinishChats.shared.start()
            SyncWalletLink.start()
            SyncRouterLink.shared.start()
            SyncAgentDirectory.shared.start()
            SyncHostRunner.shared.start()
            HostContinuationInbox.shared.start()
            SyncAttentionFeed.shared.start()
            SyncManageFeed.shared.start()
            SyncManageDetail.shared.start()
            SyncWorkflowDrafts.shared.start()
            SyncServedChats.shared.start()
            SyncHostedRunMonitor.shared.start()

            // Pairing, recovery, rotation or sign-out replaced what's stored.
            NotificationCenter.default.publisher(for: SyncService.didReplaceIdentityNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshInBackground()
                }
                .store(in: &cancellables)

            // Rows written by the HTTP / plugin / workspace-served paths
            // bypass `save()`; pull the single row into the in-memory list
            // so the sidebar and History reflect it live (a workspace
            // teammate's conversation appears under the shared agent as it
            // lands). Debounced: an agent loop can persist several times.
            NotificationCenter.default.publisher(for: ChatHistoryWriter.didPersistExternallyNotification)
                .receive(on: DispatchQueue.main)
                .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.refreshInBackground()
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - Public API

    /// Agent mode and router mode list only their own chats.
    private static func inCurrentMode(_ rows: [ChatSessionData]) -> [ChatSessionData] {
        let configuration = DefaultAgentConfigurationStore.load()
        guard configuration.agentModeConversations != nil else { return rows }
        let me = SyncService.shared.core?.deviceKey()
        return rows.filter { row in
            configuration.lists(
                id: row.id, createdAt: row.createdAt,
                isElsewhere: row.hostDevice.map { $0 != me } == true || row.servedElsewhere(me: me) != nil)
        }
    }

    /// Full reload from disk — prefer `save()`/`delete()` for single-session mutations.
    func refresh() {
        sessions = Self.inCurrentMode(ChatSessionStore.loadAll())
    }

    /// `refresh()` with the read off the main actor, for notification-driven
    /// reloads. Calls while one runs collapse into one more reload after it.
    func refreshInBackground() {
        if backgroundRefresh != nil {
            backgroundRefreshQueued = true
            return
        }
        backgroundRefresh = Task {
            repeat {
                backgroundRefreshQueued = false
                await reloadSessionsInBackground()
            } while backgroundRefreshQueued
            backgroundRefresh = nil
        }
    }

    /// A list read before a local mutation would drop it, so a read that a
    /// mutation overlapped is read again.
    private func reloadSessionsInBackground() async {
        for _ in 0 ..< 3 {
            let revision = sessionsRevision
            let loaded = await ChatSessionStore.loadAllAsync()
            if sessionsRevision == revision {
                sessions = Self.inCurrentMode(loaded)
                return
            }
        }
        refresh()
    }

    /// Create a new session and return its ID
    @discardableResult
    func createNew(selectedModel: String? = nil, agentId: UUID? = nil) -> UUID {
        let session = ChatSessionData(
            id: UUID(),
            title: "New Chat",
            createdAt: Date(),
            updatedAt: Date(),
            selectedModel: selectedModel,
            turns: [],
            agentId: agentId
        )
        // Async write is safe for a brand-new session: `turns` is genuinely
        // empty (nothing to delete) and the in-memory upsert keeps the
        // sidebar correct immediately.
        ChatSessionStore.saveAsync(session)
        upsertInMemory(session)
        return session.id
    }

    /// Get sessions filtered by agent
    /// - Parameter agentId: The agent ID to filter by.
    ///   When Default agent (or nil) is selected, returns ALL sessions from all agents.
    ///   Otherwise returns only sessions belonging to the specified agent.
    func sessions(for agentId: UUID?) -> [ChatSessionData] {
        // Chats the user had WITH a workspace teammate's shared agent are
        // keyed by that agent's address (see `sessions(forRemoteAgentAddress:)`),
        // never by the local agent whose tab hosted them. Host-side rows
        // served FOR a teammate (`source == .workspace`) stay under the
        // local shared agent, tagged with the caller.
        // Chats another Mac hosts or served list under that Mac's agent instead.
        let me = SyncService.shared.core?.deviceKey()
        let local = sessions.filter {
            !$0.isWorkspaceAgentChat && ($0.hostDevice == nil || $0.hostDevice == me) && $0.servedElsewhere(me: me) == nil
        }
        // When Default agent is selected, show ALL sessions
        if agentId == nil || agentId == Agent.defaultId {
            return local
        }
        // Otherwise filter by agent
        return local.filter { $0.agentId == agentId }
    }

    /// History with a workspace teammate's shared agent, keyed by its
    /// lowercased address.
    func sessions(forRemoteAgentAddress address: String) -> [ChatSessionData] {
        let lowered = address.lowercased()
        return sessions.filter { $0.isWorkspaceAgentChat && $0.workspace?.agentAddress == lowered }
    }

    /// History with `agentId`, an agent the Mac `device` runs: the user's
    /// chats it hosts and the ones it served for other people.
    func sessions(forHost device: String, agentId: UUID) -> [ChatSessionData] {
        sessions.filter { ($0.hostDevice == device || $0.servedBy == device) && $0.agentId == agentId }
    }

    /// Save a session (updates the in-memory list without full disk reload)
    func save(_ session: ChatSessionData) {
        ChatSessionStore.save(session)
        upsertInMemory(session)
    }

    /// Non-blocking save. Updates the in-memory list synchronously (so the
    /// recent-sessions UI is correct immediately) but hands the disk write to
    /// the database's serial queue. Use from main-actor hot paths like run
    /// cleanup where a synchronous encode + DB transaction on a large
    /// conversation can trip the app-hang watchdog.
    func saveAsync(_ session: ChatSessionData) {
        ChatSessionStore.saveAsync(session)
        upsertInMemory(session)
    }

    /// Delete a session by ID
    func delete(id: UUID) {
        ChatSessionStore.delete(id: id)
        if currentSessionId == id {
            currentSessionId = nil
        }
        sessions.removeAll { $0.id == id }
        AttentionProducers.conversationDeleted(id)
        ChatWindowState.conversationsDeleted([id])
        Self.removeTranscripts(of: [id])
        // Drop the session's file history and collect its now-unreferenced
        // snapshot blobs.
        Task { await FileChangeJournal.shared.purgeSession(id.uuidString) }
        Task { await HarnessSessionManager.shared.close(chatId: id) }
    }

    /// `search_memory` quotes the transcript word for word, so a deleted chat
    /// leaves it too.
    private static func removeTranscripts(of ids: Set<UUID>) {
        let chats = Set(ids.map(\.uuidString))
        Task.detached(priority: .utility) {
            await MemoryService.shared.removeTranscripts(ofDeletedChats: chats)
        }
    }

    /// Delete every session owned by an agent. Strict ownership match, unlike
    /// `sessions(for:)`: the Default agent's "show everything" view must not
    /// turn a per-agent wipe into an all-agents wipe, so only sessions whose
    /// `agentId` matches (or is nil, for the Default agent's own chats) are
    /// removed.
    ///
    /// The in-memory list and selection update synchronously (the UI must
    /// reflect the wipe immediately); the database rows, artifact
    /// directories, and sandbox change records are removed on background
    /// queues — a large history deleted through per-session `delete(id:)`
    /// calls would park the main thread behind N synchronous transactions.
    /// Returns once the database batch has finished.
    func deleteAll(for agentId: UUID) async {
        let owned = sessions.filter { session in
            session.agentId == agentId
                || (agentId == Agent.defaultId && session.agentId == nil)
        }
        await delete(ids: Set(owned.map(\.id)))
    }

    /// Delete several sessions at once (the sidebar's batch delete). Same
    /// shape as `deleteAll(for:)`: the in-memory list updates synchronously,
    /// the database rows go in one background batch. Returns once that
    /// batch has finished.
    func delete(ids idSet: Set<UUID>) async {
        guard !idSet.isEmpty else { return }
        let ids = Array(idSet)
        if let current = currentSessionId, idSet.contains(current) {
            currentSessionId = nil
        }
        sessions.removeAll { idSet.contains($0.id) }
        ChatWindowState.conversationsDeleted(idSet)
        Self.removeTranscripts(of: idSet)
        for id in ids {
            AttentionProducers.conversationDeleted(id)
            Task { await FileChangeJournal.shared.purgeSession(id.uuidString) }
            Task { await HarnessSessionManager.shared.close(chatId: id) }
        }
        await withCheckedContinuation { continuation in
            ChatSessionStore.deleteBatch(ids: ids) {
                continuation.resume()
            }
        }
    }

    /// Whether the sync core would refuse any change to `session`: this Mac was removed from its
    /// account, or the chat was kept from one it left. Says so once.
    static func refusesChanges(to session: ChatSessionData) -> Bool {
        let removed = SyncAccountModel.shared.isRemoved
        guard removed || session.isReadOnlyArchive else { return false }
        let title = L("This chat is read-only")
        if !ToastManager.shared.toasts.contains(where: { $0.title == title }) {
            ToastManager.shared.info(
                title,
                message: removed
                    ? L("This Mac was removed from your account. Leave it on the Devices page to change chats again.")
                    : L("It was kept from the account this Mac left."))
        }
        return true
    }

    /// Rename a session.
    ///
    /// Pulls from the in-memory list first because new sessions are only
    /// discoverable there until the pre-stream first-turn save reaches
    /// `ChatSessionStore`; otherwise an early rename could be dropped.
    func rename(id: UUID, title: String) {
        rename(id: id, title: title, retainedTaskManager: nil)
    }

    /// Dependency seam for an isolated retained-task registry in tests. The
    /// ordinary UI entry point retains the shared implementation below.
    func rename(id: UUID, title: String, retainedTaskManager: BackgroundTaskManager?) {
        guard
            var session = sessions.first(where: { $0.id == id })
                ?? ChatSessionStore.load(id: id)
        else { return }
        guard !Self.refusesChanges(to: session) else { return }
        session.title = title
        session.updatedAt = Date()
        // Targeted title update, not a full save: the in-memory copy is
        // metadata-only (from `loadAllMetadata`), and a full `saveSession`
        // would treat its empty `turns` as truth and delete every turn row.
        // Also keeps the DB write off the main thread.
        ChatSessionStore.renameTitleAsync(id: id, title: title, updatedAt: session.updatedAt)
        // A registry-shared live instance saves itself in full
        // on turn finalize; sync its title or that save clobbers the rename.
        // Open tabs save in full when their window closes, so they follow too.
        LiveChatSessionRegistry.shared.registeredSession(for: id)?.title = title
        for live in ChatWindowManager.shared.sessions(forSessionId: id) { live.title = title }
        (retainedTaskManager ?? BackgroundTaskManager.sharedIfInitialized)?
            .synchronizeCanonicalTitle(id, title: title)
        upsertInMemory(session)
    }

    /// Rename a session without bumping `updatedAt`, persisting off the
    /// main thread. Used by the auto-title generator: a background rename
    /// must not reorder the sidebar out from under the user, and it runs on
    /// the main actor right after a completed turn — a synchronous DB
    /// transaction here could trip the app-hang watchdog. Same
    /// in-memory-first lookup as `rename`.
    func renameQuietly(id: UUID, title: String) {
        renameQuietly(id: id, title: title, retainedTaskManager: nil)
    }

    func renameQuietly(id: UUID, title: String, retainedTaskManager: BackgroundTaskManager?) {
        guard
            var session = sessions.first(where: { $0.id == id })
                ?? ChatSessionStore.load(id: id)
        else { return }
        // The canonical row may already have this title while a terminal
        // Activity record still has the old one. Reconcile before the no-op
        // fast path; neither operation bumps the conversation timestamp.
        (retainedTaskManager ?? BackgroundTaskManager.sharedIfInitialized)?
            .synchronizeCanonicalTitle(id, title: title)
        guard session.title != title, !session.isReadOnlyArchive, !SyncAccountModel.shared.isRemoved else { return }
        session.title = title
        // Title-only DB update: the in-memory copy may be metadata-only
        // (empty turns), and a full save would delete the conversation's
        // turn rows. See `ChatSessionStore.renameTitleAsync`.
        ChatSessionStore.renameTitleAsync(id: id, title: title)
        // Same live-instance sync as `rename` — see the note there.
        LiveChatSessionRegistry.shared.registeredSession(for: id)?.title = title
        upsertInMemory(session)
    }

    /// Phone chats saved before they were titled from their first message
    /// all read "Osaurus Connect → <agent>", in History here and in the
    /// phone's list. Retitles them once from what was asked; the transcript
    /// is read off the main thread, and `updatedAt` is left alone.
    func retitleLegacyPhoneChats() {
        let legacyPrefix = "Osaurus Connect → "
        let stale = sessions.filter {
            $0.title.hasPrefix(legacyPrefix) && RemoteSessionContinuation.isFromPairedPhone($0)
        }.map(\.id)
        guard !stale.isEmpty else { return }
        Task {
            for id in stale {
                guard let data = await ChatSessionStore.loadAsync(id: id) else { continue }
                let title = ChatSessionData.generateTitle(from: data.turns)
                guard title != "New Chat" else { continue }
                renameQuietly(id: id, title: title)
                ChatWindowManager.shared.syncOpenSessions(id: id) { $0.title = title }
            }
        }
    }

    /// Toggle a session's archive flag. Same in-memory-first lookup as
    /// `rename` because a freshly created chat may not be in the store yet.
    /// Does not touch `updatedAt` so an archive doesn't bubble the row to
    /// the top of the recent list and confuse the user.
    func setArchived(id: UUID, archived: Bool) {
        guard
            var session = sessions.first(where: { $0.id == id })
                ?? ChatSessionStore.load(id: id)
        else { return }
        guard session.archived != archived, !Self.refusesChanges(to: session) else { return }
        session.archived = archived
        // Flag-only update for the same reason as `rename`: the in-memory
        // copy is metadata-only and a full save would delete turn rows.
        ChatSessionStore.setArchivedAsync(id: id, archived: archived)
        // Same live-instance sync as `rename` — see the note there.
        LiveChatSessionRegistry.shared.registeredSession(for: id)?.archived = archived
        for live in ChatWindowManager.shared.sessions(forSessionId: id) { live.archived = archived }
        upsertInMemory(session)
    }

    /// Toggle a session's pin flag. Like `setArchived`, this does not touch
    /// `updatedAt`: pinning is a display-ordering concern handled by the
    /// sidebar and must not bubble the row up the recency list.
    func setPinned(id: UUID, pinned: Bool) {
        guard
            var session = sessions.first(where: { $0.id == id })
                ?? ChatSessionStore.load(id: id)
        else { return }
        guard session.pinned != pinned, !Self.refusesChanges(to: session) else { return }
        session.pinned = pinned
        // Flag-only update; see `setArchived`.
        ChatSessionStore.setPinnedAsync(id: id, pinned: pinned)
        // Same live-instance sync as `rename` — see the note there.
        LiveChatSessionRegistry.shared.registeredSession(for: id)?.pinned = pinned
        for live in ChatWindowManager.shared.sessions(forSessionId: id) { live.pinned = pinned }
        upsertInMemory(session)
    }

    /// Move a session into a project (or out, with nil). Same
    /// in-memory-first lookup as `rename`; persists via a targeted async
    /// column update so a metadata-only copy can never clobber turn rows
    /// and the main actor never blocks on the DB transaction. Does not
    /// touch `updatedAt`: grouping is a display concern.
    func setProject(id: UUID, projectId: UUID?) {
        guard
            var session = sessions.first(where: { $0.id == id })
                ?? ChatSessionStore.load(id: id)
        else { return }
        guard session.projectId != projectId, !Self.refusesChanges(to: session) else { return }
        session.projectId = projectId
        ChatSessionStore.setProjectAsync(id: id, projectId: projectId)
        upsertInMemory(session)
        // A live ChatSession for this id (an open chat window) holds its own
        // projectId copy that the NEXT compose reads — without this it keeps
        // injecting the old project's instructions/knowledge.
        NotificationCenter.default.post(
            name: .chatSessionProjectDidChange,
            object: nil,
            userInfo: ["sessionId": id, "projectId": projectId as Any]
        )
    }

    /// Detach all sessions from a deleted project and drop the project
    /// record. Call this instead of `ProjectManager.delete` directly.
    func deleteProject(id: UUID) {
        ChatSessionStore.clearProjectAsync(projectId: id)
        var updated = sessions
        for index in updated.indices where updated[index].projectId == id {
            updated[index].projectId = nil
        }
        sessions = updated
        ProjectManager.shared.delete(id: id)
        // Drop the project's shared memory namespace: DB rows, vector
        // index (memory + disk), and any cached assembler block. Off the
        // main actor and best-effort — a failure leaves orphan rows that
        // the namespace simply never reads again.
        let namespaceKey = MemoryNamespace.project(id).key
        Task.detached(priority: .utility) {
            try? MemoryDatabase.shared.deleteNamespaceData(agentId: namespaceKey)
            await MemorySearchService.shared.purgeNamespaceStorage(agentId: namespaceKey)
            await MemoryContextAssembler.shared.invalidateCache(agentId: namespaceKey)
        }
        // Live ChatSessions in other windows may still point at the dead
        // project; tell them to drop it (see setProject).
        NotificationCenter.default.post(
            name: .chatSessionProjectDidChange,
            object: nil,
            userInfo: ["clearedProjectId": id]
        )
    }

    /// Get a session by ID
    func session(for id: UUID) -> ChatSessionData? {
        sessions.first { $0.id == id }
    }

    /// Takes metadata another device changed into the list.
    func applyRemote(_ changed: [ChatSessionData]) {
        for session in changed { upsertInMemory(session) }
    }

    // MARK: - Private

    /// Insert or replace a session in the in-memory array, maintaining updatedAt descending order.
    ///
    /// Built as one assignment (not remove-then-insert) so `$sessions`
    /// observers see a single emission per upsert and never a transient
    /// state with the session absent — subscribers that race the mutation
    /// (the willSet-timing hazard documented on
    /// `ChatWindowState.observeSessionsManager`) otherwise capture the gap.
    ///
    /// The list holds metadata only, like `ChatSessionStore.loadAll()`: a
    /// saved transcript would otherwise stay resident here for every chat
    /// touched this launch. Full sessions come from `ChatSessionStore.load`.
    private func upsertInMemory(_ session: ChatSessionData) {
        var session = session
        session.turns = []
        var updated = sessions
        if let index = updated.firstIndex(where: { $0.id == session.id }) {
            updated.remove(at: index)
        }
        // A chat of the other mode still saves; it just isn't listed here.
        guard !Self.inCurrentMode([session]).isEmpty else {
            if updated.count != sessions.count { sessions = updated }
            return
        }
        // Insert at the correct position to maintain updatedAt descending order
        let insertIndex = updated.firstIndex(where: { $0.updatedAt < session.updatedAt }) ?? updated.endIndex
        updated.insert(session, at: insertIndex)
        sessions = updated
    }
}
