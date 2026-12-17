//
//  PerChatFolderIsolationTests.swift
//  osaurusTests
//
//  Pins the per-chat folder isolation contract: folder ownership lives on
//  each chat session, tools resolve the EXECUTING chat's root from the
//  TaskLocal execution scope (`ChatExecutionContext.currentFolderRoot`),
//  undo resolves against the root recorded on each operation, cached tool
//  state fingerprints fork per folder identity, and the legacy process-wide
//  bookmark is adopted exactly once.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
struct PerChatFolderIsolationTests {

    // MARK: - Helpers

    private func makeRoot(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-isolation-\(label)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeContext(root: URL, isGitRepo: Bool = false) -> FolderContext {
        FolderContext(
            rootPath: root,
            projectType: .unknown,
            tree: "./\n",
            manifest: nil,
            gitStatus: nil,
            isGitRepo: isGitRepo
        )
    }

    // MARK: - TaskLocal tool routing

    /// The same canonical tool instance (no fixed root) executes against
    /// whichever root the surrounding execution scope binds — two chats
    /// with different folders read their own files, never each other's.
    @Test func canonicalToolResolvesRootFromExecutionScope() async throws {
        let rootA = try makeRoot("a")
        let rootB = try makeRoot("b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try "alpha".write(
            to: rootA.appendingPathComponent("who.txt"), atomically: true, encoding: .utf8)
        try "bravo".write(
            to: rootB.appendingPathComponent("who.txt"), atomically: true, encoding: .utf8)

        let tool = FileReadTool()  // canonical: root comes from the scope

        let fromA = try await ChatExecutionContext.$currentFolderRoot.withValue(rootA) {
            try await tool.execute(argumentsJSON: #"{"path": "who.txt"}"#)
        }
        let fromB = try await ChatExecutionContext.$currentFolderRoot.withValue(rootB) {
            try await tool.execute(argumentsJSON: #"{"path": "who.txt"}"#)
        }

        #expect(fromA.contains("alpha") && !fromA.contains("bravo"))
        #expect(fromB.contains("bravo") && !fromB.contains("alpha"))
    }

    /// Two concurrent executions with different bound roots must not
    /// cross-route — this is the exact bug the per-chat isolation fixes
    /// (one chat's folder change no longer affects another mid-run).
    @Test func concurrentScopesDoNotCrossRoute() async throws {
        let rootA = try makeRoot("conc-a")
        let rootB = try makeRoot("conc-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }

        let write = FileWriteTool()
        let sessionA = "iso-a-\(UUID().uuidString)"
        let sessionB = "iso-b-\(UUID().uuidString)"

        async let a: String = ChatExecutionContext.$currentFolderRoot.withValue(rootA) {
            try await ChatExecutionContext.$currentSessionId.withValue(sessionA) {
                try await write.execute(
                    argumentsJSON: #"{"path": "out.txt", "content": "from-A"}"#)
            }
        }
        async let b: String = ChatExecutionContext.$currentFolderRoot.withValue(rootB) {
            try await ChatExecutionContext.$currentSessionId.withValue(sessionB) {
                try await write.execute(
                    argumentsJSON: #"{"path": "out.txt", "content": "from-B"}"#)
            }
        }
        let (resultA, resultB) = try await (a, b)
        #expect(ToolEnvelope.isSuccess(resultA), "got: \(resultA)")
        #expect(ToolEnvelope.isSuccess(resultB), "got: \(resultB)")

        let contentA = try String(
            contentsOf: rootA.appendingPathComponent("out.txt"), encoding: .utf8)
        let contentB = try String(
            contentsOf: rootB.appendingPathComponent("out.txt"), encoding: .utf8)
        #expect(contentA == "from-A")
        #expect(contentB == "from-B")
    }

    /// With no folder bound anywhere in scope, a canonical folder tool
    /// returns the typed "no working folder" envelope instead of touching
    /// a process-wide default.
    @Test func noBoundRootReturnsUnavailableEnvelope() async throws {
        let tool = FileReadTool()
        let result = try await tool.execute(argumentsJSON: #"{"path": "who.txt"}"#)
        #expect(ToolEnvelope.isError(result))
        #expect(EnvelopeAssertions.failureKind(result) == "unavailable")
    }

    // MARK: - Per-operation undo roots

    /// Undo resolves against the root recorded ON THE CHANGE SET, so a
    /// session can undo a write made under root A even while a different
    /// root (another chat's folder) is currently bound.
    @Test func undoUsesRootRecordedOnOperation() async throws {
        let env = try FileHistoryTestEnv.make()
        defer { env.cleanup() }
        let rootA = try makeRoot("undo-a")
        let rootB = try makeRoot("undo-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let file = rootA.appendingPathComponent("undo.txt")
        try "original".write(to: file, atomically: true, encoding: .utf8)

        let sessionId = "undo-\(UUID().uuidString)"
        let written = try await ChatExecutionContext.$currentFolderRoot.withValue(rootA) {
            try await env.run(
                FileWriteTool(), #"{"path": "undo.txt", "content": "clobbered"}"#,
                sessionId: sessionId, folder: rootA)
        }
        let opId = try #require(EnvelopeAssertions.successPayload(written)?["operation_id"] as? String)

        // Undo while a DIFFERENT root is bound — the change set's own root wins.
        let undo = FileUndoTool(journal: env.journal)
        let result = try await ChatExecutionContext.$currentFolderRoot.withValue(rootB) {
            try await env.call(undo, #"{"operation_id": "\#(opId)"}"#, sessionId: sessionId)
        }
        #expect(ToolEnvelope.isSuccess(result), "got: \(result)")
        let after = try String(contentsOf: file, encoding: .utf8)
        #expect(after == "original")
    }

    // MARK: - Session tool-state fingerprint

    /// The fingerprint forks per folder identity: same mode + different
    /// root must invalidate cached tool state (the composed folder
    /// sections depend on which root is mounted).
    @Test func fingerprintForksPerTrustedFolderAndIgnoresLegacySandboxBridge() throws {
        let rootA = try makeRoot("fp-a")
        let rootB = try makeRoot("fp-b")
        defer {
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        let a = SessionToolState.fingerprint(
            executionMode: .hostFolder(makeContext(root: rootA)), toolMode: .auto)
        let b = SessionToolState.fingerprint(
            executionMode: .hostFolder(makeContext(root: rootB)), toolMode: .auto)
        let aAgain = SessionToolState.fingerprint(
            executionMode: .hostFolder(makeContext(root: rootA)), toolMode: .auto)

        #expect(a != b, "different roots must fork the fingerprint")
        #expect(a == aAgain, "the identity must be stable for the same root")
        // The raw path must not appear (non-sensitive identity).
        #expect(!a.contains(rootA.path))

        let legacySandboxA = SessionToolState.fingerprint(
            executionMode: .sandbox(hostRead: makeContext(root: rootA), hostWrite: false),
            toolMode: .auto)
        let legacySandboxB = SessionToolState.fingerprint(
            executionMode: .sandbox(hostRead: makeContext(root: rootB), hostWrite: false),
            toolMode: .auto)
        let plainSandbox = SessionToolState.fingerprint(
            executionMode: .sandbox(hostRead: nil, hostWrite: false), toolMode: .auto)
        #expect(legacySandboxA == plainSandbox)
        #expect(legacySandboxB == plainSandbox)
        #expect(plainSandbox == "sandbox/auto", "no folder -> no identity suffix")
    }

    // MARK: - Persistence round-trip

    /// `ChatSessionData` round-trips the folder bookmark + display path
    /// through Codable, and rows persisted before the fields existed
    /// decode with both nil.
    @Test func sessionDataCodableRoundTripsFolderFields() throws {
        let bookmark = Data([0xDE, 0xAD, 0xBE, 0xEF])
        var session = ChatSessionData(title: "with folder")
        session.folderBookmark = bookmark
        session.folderPath = "/Users/example/project"

        let encoded = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(ChatSessionData.self, from: encoded)
        #expect(decoded.folderBookmark == bookmark)
        #expect(decoded.folderPath == "/Users/example/project")

        // Legacy row: no folder keys at all.
        var legacyJSON = try #require(
            try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyJSON.removeValue(forKey: "folderBookmark")
        legacyJSON.removeValue(forKey: "folderPath")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        let legacy = try JSONDecoder().decode(ChatSessionData.self, from: legacyData)
        #expect(legacy.folderBookmark == nil)
        #expect(legacy.folderPath == nil)
    }

    /// The folder fields round-trip through the conversation store, and
    /// sessions without a folder have none.
    @MainActor
    @Test func storeRoundTripsFolderFields() async throws {
        try await ChatHistoryTestStorage.run {
            let store = SyncConversationStore.shared
            let bookmark = Data([0x01, 0x02, 0x03, 0x04, 0x05])
            var withFolder = ChatSessionData(
                title: "folder chat", turns: [ChatTurnData(role: .user, content: "work here")])
            withFolder.folderBookmark = bookmark
            withFolder.folderPath = "/Users/example/repo"
            ChatSessionStore.save(withFolder)

            let withoutFolder = ChatSessionData(
                title: "plain chat", turns: [ChatTurnData(role: .user, content: "no folder")])
            ChatSessionStore.save(withoutFolder)

            let loadedWith = store.loadSession(id: withFolder.id)
            #expect(loadedWith?.folderBookmark == bookmark)
            #expect(loadedWith?.folderPath == "/Users/example/repo")

            let loadedWithout = store.loadSession(id: withoutFolder.id)
            #expect(loadedWithout != nil)
            #expect(loadedWithout?.folderBookmark == nil)
            #expect(loadedWithout?.folderPath == nil)
        }
    }

    // MARK: - Session round-trip through ChatSession

    /// A stale (unresolvable) bookmark is dropped on restore but the
    /// display path survives, `toSessionData()` reflects the live folder
    /// state, and `reset()` clears it — a new chat starts folder-less.
    @Test @MainActor func chatSessionRestoreStaleBookmarkAndReset() async throws {
        let session = ChatSession()
        // An opaque blob can never resolve as a security-scoped bookmark —
        // this is exactly the "folder was moved/deleted since last launch"
        // path: the bookmark is dropped, the display path is kept.
        let restored = await session.folderState.restoreAndWait(
            bookmark: Data([0xAA, 0xBB]),
            path: "/Users/example/somewhere",
            reason: .sessionLoad
        )
        #expect(restored == nil)
        #expect(session.folderState.hasActiveFolder == false)
        #expect(session.folderState.persistedBookmark == nil, "stale bookmark must be dropped")
        let data = session.toSessionData()
        #expect(data.folderBookmark == nil)
        #expect(data.folderPath == "/Users/example/somewhere")

        session.reset()
        #expect(session.folderState.persistedBookmark == nil)
        #expect(session.folderState.persistedPath == nil)
        let afterReset = session.toSessionData()
        #expect(afterReset.folderBookmark == nil)
        #expect(afterReset.folderPath == nil)
    }

    // MARK: - Legacy global-bookmark migration

    /// The legacy process-wide `FolderContextBookmark` default is adopted
    /// by exactly ONE eligible chat, deleted from UserDefaults, and never
    /// offered to a second chat.
    @Test @MainActor func legacyGlobalBookmarkAdoptedExactlyOnce() throws {
        let key = "FolderContextBookmark"
        let previous = UserDefaults.standard.data(forKey: key)
        defer {
            ChatFolderState._resetLegacyAdoptionForTesting()
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        ChatFolderState._resetLegacyAdoptionForTesting()
        let legacy = Data([0x10, 0x20, 0x30])
        UserDefaults.standard.set(legacy, forKey: key)

        let first = ChatFolderState()
        first.adoptLegacyGlobalBookmarkIfNeeded()
        // The global key is consumed immediately, whether or not the
        // bookmark later resolves.
        #expect(UserDefaults.standard.data(forKey: key) == nil)

        // A second chat must not see any legacy default.
        UserDefaults.standard.set(legacy, forKey: key)  // even if re-planted
        let second = ChatFolderState()
        second.adoptLegacyGlobalBookmarkIfNeeded()
        #expect(second.persistedBookmark == nil)
        UserDefaults.standard.removeObject(forKey: key)
    }

    // MARK: - Clearing one chat's folder leaves another untouched

    /// Two folder states are fully independent: clearing one leaves the
    /// other's persisted state intact.
    @Test @MainActor func clearingOneFolderStateLeavesOtherUntouched() async throws {
        let stateA = ChatFolderState()
        let stateB = ChatFolderState()
        _ = await stateA.restoreAndWait(bookmark: nil, path: "/tmp/a", reason: .sessionLoad)
        _ = await stateB.restoreAndWait(bookmark: nil, path: "/tmp/b", reason: .sessionLoad)

        stateA.clearFolder(reason: .sessionReset)
        #expect(stateA.persistedPath == nil)
        #expect(stateB.persistedPath == "/tmp/b")
    }

    // MARK: - Restore ordering (explicit dispatch precedence)

    /// A queued fire-and-forget `restore()` must NEVER supersede a LATER
    /// `restoreAndWait` (the explicit dispatch-bookmark path), regardless of
    /// task scheduling. The generation is claimed synchronously at call
    /// time, so by the time the queued task runs it is already stale — with
    /// generation claimed at task-run time instead, the queued restore
    /// (which suspends resolving its bookmark off-actor) would apply LAST
    /// and clobber the explicit restore's state.
    @Test @MainActor func queuedRestoreNeverSupersedesLaterExplicitRestore() async throws {
        let state = ChatFolderState()

        // Queued but not yet running (nothing on this actor has yielded).
        state.restore(bookmark: Data([0x51]), path: "/tmp/queued", reason: .sessionLoad)
        let queued = try #require(state.pendingRestore)

        // Explicit restore issued AFTER must win…
        _ = await state.restoreAndWait(bookmark: nil, path: "/tmp/explicit", reason: .sessionLoad)
        // …even once the earlier queued task has fully run its course.
        _ = await queued.value

        #expect(state.persistedPath == "/tmp/explicit")
        #expect(state.persistedBookmark == nil)
    }

    // MARK: - Prompt folder mutation persistence (durable select/clear)

    /// User folder mutations fire the persistence callback exactly once per
    /// real change; restores never fire it (they ARE persistence), and
    /// clearing an already-empty state is a no-op — so `reset()` can't dirty
    /// a fresh session.
    @Test @MainActor func mutationCallbackFiresOnlyForRealUserMutations() async throws {
        let state = ChatFolderState()
        var fired = 0
        state.onFolderMutated = { fired += 1 }

        _ = await state.restoreAndWait(bookmark: nil, path: "/tmp/restored", reason: .sessionLoad)
        #expect(fired == 0, "restore is persistence, not a user mutation")

        state.clearFolder(reason: .sessionReset)
        #expect(fired == 1, "clearing an actual folder is a user mutation")

        state.clearFolder(reason: .sessionReset)
        #expect(fired == 1, "clearing empty state must not re-fire")
    }

    /// Clearing a folder mid-conversation persists PROMPTLY — the session
    /// row on disk loses its folder without waiting for the next turn or
    /// window teardown (which is where a crash/force-quit would lose it).
    @Test @MainActor func folderClearPersistsWithoutWaitingForNextTurn() async throws {
        try await ChatHistoryTestStorage.run {
            let existingId = UUID()
            var existing = ChatSessionData(
                id: existingId,
                title: "Folder chat",
                turns: [ChatTurnData(role: .user, content: "hello")]
            )
            existing.folderPath = "/tmp/previous-folder"
            ChatSessionsManager.shared.save(existing)

            let session = ChatSession()
            session.load(from: existing)
            // Let load()'s fire-and-forget restore settle first, so it can't
            // re-apply the old path after the clear below.
            _ = await session.folderState.contextWaitingForRestore()
            #expect(session.folderState.persistedPath == "/tmp/previous-folder")

            // No send, no teardown — the clear alone must reach disk.
            session.folderState.clearFolder(reason: .sessionReset)
            try await waitUntil(timeout: .seconds(3)) {
                ChatSessionStore.load(id: existingId)?.folderPath == nil
            }
        }
    }

    // MARK: - Send readiness (await in-flight restore)

    /// `contextWaitingForRestore()` — what the send path composes with —
    /// covers an in-flight restore: when it returns, the restore has fully
    /// applied instead of the send racing it and composing folder-less.
    @Test @MainActor func contextWaitingForRestoreCoversInFlightRestore() async throws {
        let state = ChatFolderState()

        // Nothing pending: immediate nil, no hang.
        let idle = await state.contextWaitingForRestore()
        #expect(idle == nil)

        // Queue a fire-and-forget restore whose bookmark resolution suspends
        // off the main actor — exactly the window where an unawaited send
        // would compose before the folder loaded.
        state.restore(bookmark: Data([0xAA, 0xBB]), path: "/tmp/pending", reason: .sessionLoad)
        _ = await state.contextWaitingForRestore()

        // The restore fully applied before the wait returned: display path
        // landed, stale bookmark dropped.
        #expect(state.persistedPath == "/tmp/pending")
        #expect(state.persistedBookmark == nil)
    }

    @MainActor private func makeReader() -> Agent {
        var config = ChatConfigurationStore.load()
        config.warmModelsOnLoad = false
        config.autoGenerateChatTitles = false
        ChatConfigurationStore.save(config)
        let agent = Agent(
            name: "Folder reader \(UUID())", autonomousExec: AutonomousExecConfig(enabled: false)
        )
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    @MainActor private func makeSession(_ state: ChatFolderState, engine: FolderProbeEngine) -> ChatSession {
        let session = ChatSession(folderState: state)
        session.agentId = makeReader().id
        session.toolsDisabledForTestingOverride = false
        session.forceChatEngineRouteForTests = true
        session.selectedModel = "restore-probe"
        session.chatEngineFactory = { _ in engine }
        return session
    }

    @Test @MainActor func sendWaitsForAccessButNotIndexingAndStopDoesNotCancelRestore() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("slow")
            let resolve = AsyncStream<Void>.makeStream()
            let scan = AsyncStream<Void>.makeStream()
            defer {
                resolve.continuation.finish()
                scan.continuation.finish()
                try? FileManager.default.removeItem(at: root)
            }
            try "orchard-4821".write(to: root.appendingPathComponent("proof.txt"), atomically: true, encoding: .utf8)
            try "First turn guidance".write(to: root.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
            let service = FolderContextService.shared
            let state = ChatFolderState(prepare: { url in
                for await _ in resolve.stream {}
                return try service.initialContext(from: url)
            }, index: { initial in
                for await _ in scan.stream {}
                return await service.buildContext(from: initial.rootPath)
            })
            let engine = FolderProbeEngine()
            let session = makeSession(state, engine: engine)
            state.restore(bookmark: nil, path: root.path, reason: .sessionLoad)
            #expect(state.hasSelection && state.issue == .loading)
            session.send("Read proof.txt")
            try await waitUntil(timeout: .seconds(10)) { session.waitingForFolder }
            #expect(session.isSendActiveForComposer)
            let task = try #require(session.currentSendTaskForTesting)
            session.stop()
            await task.value
            #expect(!session.isSendActiveForComposer)
            #expect(state.issue == .loading)
            session.send("Read proof.txt again")
            try await waitUntil(timeout: .seconds(10)) { session.waitingForFolder }
            #expect(await engine.requests.isEmpty)
            resolve.continuation.finish()
            try await waitUntil(timeout: .seconds(15)) { !session.isSendActiveForComposer }
            #expect(state.context?.isIndexing == true)
            let requests = await engine.requests
            #expect(requests.count == 2)
            #expect(requests.first?.contains("First turn guidance") == true)
            #expect(requests.last?.contains("orchard-4821") == true)
            scan.continuation.finish()
            _ = await state.contextWaitingForRestore()
            #expect(state.context?.isIndexing == false)
        }
    }

    @Test @MainActor func failedSendShowsReasonAndNeverOffersPicker() async throws {
        try await ChatHistoryTestStorage.run {
            let state = ChatFolderState()
            let engine = FolderProbeEngine()
            let session = makeSession(state, engine: engine)
            let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            state.restore(bookmark: nil, path: missing.path, reason: .sessionLoad)
            session.send("Read proof.txt")
            try await waitUntil(timeout: .seconds(15)) { session.turns.last?.content == "Probe finished." }
            guard case .unavailable(let reason) = state.issue else {
                Issue.record("Expected an unavailable folder")
                return
            }
            let notice = try #require(session.turns.first { $0.modelContextExcluded && $0.content.contains(reason) })
            #expect(notice.content.contains(missing.lastPathComponent))
            let request = try #require(await engine.requests.first)
            #expect(request.contains("selected working folder is unavailable"))
            #expect(!request.contains(PromptWorkingFolderTool.attachFolderSteer))
            #expect(await engine.pickerExposed == false)
            let binding = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            let result = try await binding.withScope {
                try await ToolRegistry.shared.execute(name: "file_read", argumentsJSON: #"{"path":"proof.txt"}"#)
            }
            #expect(result.contains("unavailable") && !result.contains("Folder chip"))
            #expect(!result.contains("prompt_working_folder"))
            let envelope = try JSONSerialization.jsonObject(with: Data(result.utf8)) as? [String: Any]
            #expect(envelope?["retryable"] as? Bool == true)
        }
    }

    @Test @MainActor func originalPendingSelectionRecoversAtCallTimeOnly() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("late")
            defer { try? FileManager.default.removeItem(at: root) }
            try "late-root".write(to: root.appendingPathComponent("proof.txt"), atomically: true, encoding: .utf8)
            let agent = makeReader()
            let state = ChatFolderState()
            state.restore(bookmark: nil, path: root.path, reason: .sessionLoad)
            let binding = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            let stale = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            let scope = ToolExecutionScope(exposed: [])
            @MainActor func read() async throws -> String {
                binding.refresh(scope: scope, agentId: agent.id, toolsDisabled: false, forceCodeOnly: false)
                return try await binding.withScope {
                    try await ChatExecutionContext.$toolExecutionScope.withValue(scope) {
                        try await ToolRegistry.shared.execute(name: "file_read", argumentsJSON: #"{"path":"proof.txt"}"#)
                    }
                }
            }
            let pending = try await read()
            #expect(pending.contains("still loading") && !pending.contains("prompt_working_folder"))
            await state.waitForAccess()
            let result = try await read()
            #expect(scope.permits("file_read"))
            #expect(scope.modelVisibleSpecs.contains { $0.function.name == "file_read" })
            #expect(result.contains("late-root"))
            state.clearFolder(reason: .sessionReset)
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            stale.refresh(scope: scope, agentId: agent.id, toolsDisabled: false, forceCodeOnly: false)
            #expect(stale.root == nil)
        }
    }

    @Test @MainActor func retryAfterFolderReturnsUpdatesTheRunningChat() async throws {
        try await ChatHistoryTestStorage.run {
            let base = try makeRoot("return")
            defer { try? FileManager.default.removeItem(at: base) }
            let root = base.appendingPathComponent("offline", isDirectory: true)
            let state = ChatFolderState()
            let engine = FolderProbeEngine(recover: {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                try "available-again".write(to: root.appendingPathComponent("proof.txt"), atomically: true, encoding: .utf8)
                await state.refreshContext(reason: .accessRetry)
            })
            let session = makeSession(state, engine: engine)
            state.restore(bookmark: nil, path: root.path, reason: .sessionLoad)
            session.send("Read proof.txt")
            try await waitUntil(timeout: .seconds(15)) { session.turns.last?.content == "Probe finished." }
            let requests = await engine.requests
            #expect(requests.count == 3)
            #expect(requests.first?.contains("selected working folder is unavailable") == true)
            #expect(requests.last?.contains("available-again") == true)
            #expect(await engine.readExposed == [false, false, true])
            #expect(await engine.pickerExposed == false)
        }
    }

    /// End-to-end readiness with a REAL security-scoped bookmark: a send
    /// arriving while the restore is still resolving picks up the built
    /// folder context.
    @Test @MainActor func contextWaitingForRestoreReturnsBuiltContext() async throws {
        let root = try makeRoot("readiness")
        defer { try? FileManager.default.removeItem(at: root) }
        let bookmark: Data
        do {
            bookmark = try root.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            // Harness can't mint security-scoped bookmarks here; the
            // stale-bookmark variant above still pins the await semantics.
            return
        }

        let state = ChatFolderState()
        state.restore(bookmark: bookmark, path: root.path, reason: .sessionLoad)
        let context = await state.contextWaitingForRestore()

        #expect(
            context?.rootPath.standardizedFileURL.path == root.standardizedFileURL.path)
        #expect(state.hasActiveFolder)
        state.clearFolder(reason: .sessionReset)
    }
}

private actor FolderProbeEngine: ChatEngineProtocol {
    private(set) var requests: [String] = []
    private(set) var pickerExposed = false
    private(set) var readExposed: [Bool] = []
    private let recover: (@MainActor @Sendable () async throws -> Void)?

    init(recover: (@MainActor @Sendable () async throws -> Void)? = nil) {
        self.recover = recover
    }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        let tools = request.tools?.map(\.function.name) ?? []
        requests.append(request.messages.compactMap(\.content).joined(separator: "\n"))
        pickerExposed = pickerExposed || tools.contains(PromptWorkingFolderTool.toolName)
        readExposed.append(tools.contains("file_read"))
        let step = requests.count
        // Probe a guessed call while the folder is unavailable, then the
        // identical call after Refresh completes during the next model step.
        if step == 2 { try await recover?() }
        let read = recover != nil ? step <= 2 : step == 1 && tools.contains("file_read")
        return AsyncThrowingStream { stream in
            if read {
                stream.finish(throwing: ServiceToolInvocation(
                    toolName: "file_read", jsonArguments: #"{"path":"proof.txt"}"#, toolCallId: "probe-\(step)"))
            } else {
                stream.yield("Probe finished.")
                stream.finish()
            }
        }
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}

// MARK: - Local waitUntil (file-private to avoid colliding with other test files)

private func waitUntil(
    timeout: Duration,
    _ predicate: @MainActor @escaping () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "PerChatFolderIsolationTests", code: 1)
}
