//
//  DelegatedWorkingFolderTests.swift
//  OsaurusCoreTests — Agent delegation
//
//  Issue #2703: "the orchestrator can't save files through agents". A
//  delegated child is a REAL chat session of the target agent, so its file
//  access is the target agent's configured Working Folder — the launcher's
//  own chat folder is never inherited. This suite pins the whole chain so
//  a "save X to disk" delegation can actually complete:
//
//    • a folder-less `.delegation` dispatch for an agent WITH a Working
//      Folder mounts that folder as a dispatch target, resolves to
//      `.hostFolder`, binds the turn root, and composes a schema that
//      carries the host WRITE tools (`file_write` / `file_edit`) while the
//      structural strips (spawn tools + `clarify`) still apply;
//    • the same dispatch for an agent WITHOUT a Working Folder composes no
//      host file tools at all — the child cannot write to disk;
//    • the child-side delivery contract names the folder and steers file
//      output to it (and stays folder-less / remote otherwise);
//    • the orchestrator-side spawn guidance advertises which listed agents
//      have a working folder, from the same `AgentManager.workingFolder`
//      source of truth the dispatch fallback reads.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct DelegatedWorkingFolderTests {

    // MARK: - Helpers

    private func makeAgent() -> Agent {
        Agent(
            name: "Writer-\(UUID().uuidString.prefix(6))",
            systemPrompt: "Writes reports",
            agentAddress: "test-delegated-folder-\(UUID().uuidString)",
            autonomousExec: AutonomousExecConfig(enabled: false)
        )
    }

    /// Run `body` with freshly added agents under isolated chat-history
    /// storage AND a sandboxed delegation store. `AgentManager.add` appends
    /// every new agent to the Default spawn pool (`registerInDefaultSpawnPool`)
    /// and `delete` prunes it, so without the store sandbox these writes race
    /// the pool assertions in `OrchestratorSpawnDefaultsTests`. Cleanup is
    /// AWAITED (not a fire-and-forget `defer { Task {…} }`) for the same
    /// reason.
    ///
    /// Lock order is the canonical Storage → Sandbox (both taken by
    /// `ChatHistoryTestStorage.run`) → SubagentStore innermost. Taking the
    /// store lease outermost deadlocked the whole suite against
    /// `OrchestratorSpawnDefaultsTests` / `SpawnPermissionGateTests`, which
    /// nest it canonically: each side held one lock and waited on the other,
    /// and every later storage-locked test queued behind them forever.
    private func withAgents(
        _ count: Int,
        _ body: @MainActor ([Agent]) async throws -> Void
    ) async throws {
        try await ChatHistoryTestStorage.run {
            let lease = await acquireSubagentStoreSandbox("delegated-working-folder")
            defer { lease.release() }
            let agents = (0..<count).map { _ in makeAgent() }
            for agent in agents { AgentManager.shared.add(agent) }
            var thrown: Error?
            do {
                try await body(agents)
            } catch {
                thrown = error
            }
            for agent in agents { _ = await AgentManager.shared.delete(id: agent.id) }
            if let thrown { throw thrown }
        }
    }

    private func makeFolder(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
            "osaurus-delegated-folder-\(label)-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func sameFolder(_ a: URL?, _ b: URL) -> Bool {
        a?.standardizedFileURL.resolvingSymlinksInPath().path
            == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static let hostWriteTools: Set<String> = ["file_write", "file_edit"]

    // MARK: - Dispatch → host-folder mode → writable schema

    @Test("a delegated child of an agent with a Working Folder can write files there")
    func delegatedChildMountsAgentWorkingFolderWithWriteTools() async throws {
        let dir = try makeFolder("writable")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withAgents(1) { agents in
            let agent = agents[0]
            AgentManager.shared.updateWorkingFolder(for: agent.id, bookmark: nil, path: dir.path)

            // Exactly the request `AgentDelegationDispatcher.run` builds: no
            // folder of its own (the launcher's folder is never threaded).
            let request = DispatchRequest(prompt: "save the report", agentId: agent.id, source: .delegation)
            #expect(request.folderBookmark == nil && request.folderPath == nil)
            #expect(BackgroundTaskManager.resolveDispatchFolder(for: request)?.path == dir.path)

            let context = BackgroundTaskManager.shared.makeContextForTesting(request)
            let failure = await context.activateFolderContextIfNeeded()
            #expect(failure == nil, "a readable agent folder must mount without a preamble")
            let session = context.chatSession
            defer { session.folderState.clearFolder(reason: .sessionReset) }
            #expect(sameFolder(session.folderState.rootPath, dir))
            #expect(session.folderContextFromDispatchBookmark)

            // Execution mode: the agent folder wins even for a sandbox-default
            // agent (dispatch folders have no interactive sandbox toggle).
            let mode = session.resolveExecutionModeForSend(agentId: agent.id, autonomousEnabled: false)
            #expect(mode.usesHostFolderTools)
            #expect(sameFolder(mode.folderContext?.rootPath, dir))
            let sandboxDefault = session.resolveExecutionModeForSend(
                agentId: agent.id, autonomousEnabled: true)
            #expect(sandboxDefault.usesHostFolderTools)

            // Turn root binding is the folder, not nil.
            let root = ChatSession.turnFolderRoot(
                sandboxEnabled: true,
                folderFromDispatch: session.folderContextFromDispatchBookmark,
                folderRoot: session.folderState.rootPath
            )
            #expect(sameFolder(root, dir))

            // Composed schema for the delegated session: host WRITE tools are
            // present (registered `.auto`, so no approval card strands the
            // headless child); the structural strips still hold.
            let tools = await ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
                SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: mode)
            }
            let names = Set(tools.map { $0.function.name })
            #expect(
                names.isSuperset(of: Self.hostWriteTools),
                "delegated child must carry the host write tools; missing: \(Self.hostWriteTools.subtracting(names))"
            )
            #expect(names.contains("file_read"))
            #expect(names.isDisjoint(with: Set(SubagentCapabilityRegistry.spawn.toolNames)))
            #expect(!names.contains("clarify"))
            #expect(FileWriteTool().defaultPermissionPolicy == .auto, "file_write must not gate a headless child")
            #expect(FileEditTool().defaultPermissionPolicy == .auto, "file_edit must not gate a headless child")
        }
    }

    @Test("a delegated child of an agent without a Working Folder has no host file tools")
    func delegatedChildWithoutAgentFolderCannotWrite() async throws {
        try await withAgents(1) { agents in
            let agent = agents[0]
            let request = DispatchRequest(prompt: "save the report", agentId: agent.id, source: .delegation)
            #expect(BackgroundTaskManager.resolveDispatchFolder(for: request) == nil)

            let context = BackgroundTaskManager.shared.makeContextForTesting(request)
            let failure = await context.activateFolderContextIfNeeded()
            #expect(failure == nil)
            let session = context.chatSession
            #expect(!session.folderState.hasActiveFolder)
            #expect(!session.folderContextFromDispatchBookmark)

            let mode = session.resolveExecutionModeForSend(agentId: agent.id, autonomousEnabled: false)
            #expect(!mode.usesHostFolderTools)

            let tools = await ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
                SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: mode)
            }
            let names = Set(tools.map { $0.function.name })
            #expect(names.isDisjoint(with: Self.hostWriteTools), "no folder → no host write tools: \(names)")
            #expect(names.contains("share_artifact"), "artifacts remain the folder-less delivery path")
        }
    }

    @Test("clearing the agent's Working Folder takes the write tools away from the next delegation")
    func clearingAgentFolderRemovesWriteAccess() async throws {
        let dir = try makeFolder("cleared")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withAgents(1) { agents in
            let agent = agents[0]
            AgentManager.shared.updateWorkingFolder(for: agent.id, bookmark: nil, path: dir.path)
            let request = DispatchRequest(prompt: "go", agentId: agent.id, source: .delegation)
            #expect(BackgroundTaskManager.resolveDispatchFolder(for: request) != nil)

            AgentManager.shared.clearWorkingFolder(for: agent.id)
            #expect(BackgroundTaskManager.resolveDispatchFolder(for: request) == nil)
            let context = BackgroundTaskManager.shared.makeContextForTesting(request)
            _ = await context.activateFolderContextIfNeeded()
            #expect(!context.chatSession.folderState.hasActiveFolder)
        }
    }

    // MARK: - Child-side delivery contract

    @Test("the delivery contract names the child's working folder and routes file output to it")
    func deliveryContractIsFolderAware() {
        let input = "Write the Q3 report and save it as reports/q3.md."
        let folder = "/Users/probe/Documents/Reports"

        let withFolder = AgentDelegationDispatcher.delegatedPrompt(
            input: input, workingFolderPath: folder)
        #expect(withFolder.hasPrefix(input))
        #expect(withFolder.contains("[Delegated task]"))
        #expect(withFolder.contains("ONLY your final message"))
        #expect(withFolder.contains("Your working folder is `\(folder)`"))
        #expect(withFolder.contains("`file_write` / `file_edit`"))
        #expect(withFolder.contains("exact relative paths you wrote"))
        #expect(withFolder.contains("Never write outside the working folder"))
        // `share_artifact` is demoted to "return to requester", not the
        // default file path — otherwise the child ignores the folder.
        #expect(withFolder.contains("Use `share_artifact` only when"))
        #expect(!withFolder.contains("Only when `share_artifact` is unavailable"))

        // Folder-less child: the artifact-first contract is unchanged.
        let withoutFolder = AgentDelegationDispatcher.delegatedPrompt(input: input)
        #expect(withoutFolder == input + "\n\n" + AgentDelegationDispatcher.deliveryContract)
        #expect(!withoutFolder.contains("working folder"))
        let blank = AgentDelegationDispatcher.delegatedPrompt(input: input, workingFolderPath: "")
        #expect(blank == withoutFolder)

        // Workspace (remote) child: the host owns its folder; the remote
        // contract wins even if a caller passes a local path.
        let remote = AgentDelegationDispatcher.delegatedPrompt(
            input: input, remote: true, workingFolderPath: folder)
        #expect(remote == input + "\n\n" + AgentDelegationDispatcher.remoteDeliveryContract)
        #expect(!remote.contains(folder))
    }

    @Test("the dispatcher mounts the target agent's folder, else the launcher's, never the caller's live root")
    func dispatcherSourceResolvesTargetThenLauncherFolder() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()  // AgentDelegation/
                .deletingLastPathComponent()  // Tests/
                .deletingLastPathComponent()  // OsaurusCore/
                .appendingPathComponent("Services/AgentDelegation/AgentDelegationDispatcher.swift"),
            encoding: .utf8
        )
        // Target agent's own folder is looked up; the launcher's folder is
        // the explicit fallback (`resolveChildWorkingFolder`), and the
        // request carries exactly the resolved folder so the contract and
        // the mount never disagree.
        #expect(source.contains("AgentManager.shared.workingFolder(for: agentId)"))
        #expect(source.contains("launcherFolder: launcherWorkingFolder"))
        #expect(source.contains("workingFolderPath: childFolder.folder?.path"))
        #expect(source.contains("folderPath: target.isWorkspace ? nil : childFolder.folder?.path"))
        // Never the caller's live task-local root (that is the Orchestrator's
        // own read-only view, not a folder the child may write to).
        #expect(!source.contains("ChatExecutionContext.currentFolderRoot"))

        // The pure resolver: target wins, launcher is the fallback, and a
        // path-less/bookmark-less target does not shadow the launcher.
        let target = DelegatedWorkingFolder(bookmark: nil, path: "/tmp/target")
        let launcher = DelegatedWorkingFolder(bookmark: nil, path: "/tmp/launcher")
        let own = AgentDelegationDispatcher.resolveChildWorkingFolder(targetFolder: target, launcherFolder: launcher)
        #expect(own.folder?.path == "/tmp/target")
        #expect(!own.inherited)
        let inherited = AgentDelegationDispatcher.resolveChildWorkingFolder(targetFolder: nil, launcherFolder: launcher)
        #expect(inherited.folder?.path == "/tmp/launcher")
        #expect(inherited.inherited)
        let empty = AgentDelegationDispatcher.resolveChildWorkingFolder(
            targetFolder: DelegatedWorkingFolder(bookmark: nil, path: ""), launcherFolder: nil)
        #expect(empty.folder == nil)
    }

    // MARK: - Workflow agent steps (`run_workflow` wrappers)

    @Test("a workflow agent step hands the launcher's folder to the dispatcher")
    func agentStepSourcePassesLauncherFolder() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()  // AgentDelegation/
                .deletingLastPathComponent()  // Tests/
                .deletingLastPathComponent()  // OsaurusCore/
                .appendingPathComponent("Services/Workflow/AgentNodeExecutor.swift"),
            encoding: .utf8
        )
        #expect(source.contains("launcherWorkingFolder(for: context.caller)"))
        #expect(source.contains("launcherWorkingFolder: launcherFolder"))
    }

    @Test("The Orchestrator's restored folder survives child scope changes; sandbox never inherits it")
    func chatViewAwaitsFolderRestoreForOrchestrator() async throws {
        let root = try makeFolder("parent")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = ChatFolderState()
        state.restore(bookmark: nil, path: root.path, reason: .sessionLoad)
        let sandbox = ChatFolderBinding(state: state, sandboxEnabled: true, fromDispatch: false)
        await state.waitForAccess()
        let parent = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
        let dispatch = ChatFolderBinding(state: state, sandboxEnabled: true, fromDispatch: true)
        sandbox.refresh(scope: ToolExecutionScope(exposed: []), agentId: Agent.defaultId,
                        toolsDisabled: false, forceCodeOnly: false)
        await parent.withScope {
            let caller = await WorkflowToolCall.caller(kind: .orchestrator)
            #expect(caller.folderPath == root.path)
            await sandbox.withScope {
                #expect(ChatExecutionContext.currentFolderRoot == nil)
                #expect(!ChatExecutionContext.hostFolderIsDispatchTarget)
            }
            await dispatch.withScope {
                #expect(ChatExecutionContext.hostFolderIsDispatchTarget)
                #expect(sameFolder(ChatExecutionContext.currentFolderRoot, root))
            }
            state.clearFolder(reason: .sessionReset)
            await Task.yield()
            #expect(sameFolder(ChatExecutionContext.currentFolderRoot, root))
            #expect(!ChatExecutionContext.hostFolderIsDispatchTarget)
        }
    }

    @Test("an agent step's launcher folder: active chat folder first, else agent record, never for someone else's run")
    func agentStepLauncherFolderResolution() {
        let agentID = UUID()
        let bookmark = Data([0x1])
        let records: [UUID: (bookmark: Data?, path: String?)] = [
            agentID: (bookmark, "/tmp/agent"),
            Agent.defaultId: (nil, "/tmp/orchestrator"),
        ]
        let lookup: (UUID) -> (bookmark: Data?, path: String?)? = { records[$0] }

        // Active chat folder beats global agent folder when they differ.
        var caller = WorkflowCaller(kind: .agent, agentID: agentID, folderPath: "/tmp/chat")
        #expect(
            AgentNodeExecutor.launcherWorkingFolder(for: caller, agentFolder: lookup)
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/chat"))

        // When the active chat folder matches the saved agent folder, reuse its bookmark.
        let matchingCaller = WorkflowCaller(kind: .agent, agentID: agentID, folderPath: "/tmp/agent")
        #expect(
            AgentNodeExecutor.launcherWorkingFolder(for: matchingCaller, agentFolder: lookup)
                == DelegatedWorkingFolder(bookmark: bookmark, path: "/tmp/agent"))

        // Active chat folder on the Orchestrator beats the global Orchestrator folder.
        let orchestratorWithChatFolder = WorkflowCaller(kind: .orchestrator, folderPath: "/tmp/chat-orch")
        #expect(
            AgentNodeExecutor.launcherWorkingFolder(for: orchestratorWithChatFolder, agentFolder: lookup)
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/chat-orch"))

        // Without a per-chat folder, fall back to the agent/Orchestrator's global folder.
        let orchestrator = WorkflowCaller(kind: .orchestrator)
        #expect(
            AgentNodeExecutor.launcherWorkingFolder(for: orchestrator, agentFolder: lookup)
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/orchestrator"))

        let agentFallback = WorkflowCaller(kind: .agent, agentID: agentID, folderPath: nil)
        #expect(
            AgentNodeExecutor.launcherWorkingFolder(for: agentFallback, agentFolder: lookup)
                == DelegatedWorkingFolder(bookmark: bookmark, path: "/tmp/agent"))

        let blank = WorkflowCaller(kind: .agent, agentID: UUID(), folderPath: "")
        #expect(AgentNodeExecutor.launcherWorkingFolder(for: blank, agentFolder: { _ in (nil, "") }) == nil)

        caller.onBehalfOf = Participant(kind: .teammate, handle: "rex-42", wallet: "0xabc")
        #expect(AgentNodeExecutor.launcherWorkingFolder(for: caller, agentFolder: lookup) == nil)
    }

    @Test("a run from outside the app never gets the Orchestrator's folder unless it names an agent or folder")
    func externalRunLauncherFolderResolution() {
        let runAs = UUID()
        let records: [UUID: (bookmark: Data?, path: String?)] = [
            runAs: (nil, "/tmp/run-as"),
            Agent.defaultId: (nil, "/tmp/orchestrator"),
        ]
        func folder(_ caller: WorkflowCaller) -> DelegatedWorkingFolder? {
            AgentNodeExecutor.launcherWorkingFolder(for: caller, agentFolder: { records[$0] })
        }

        let webhook = OsaurusEvent(
            name: "Hook", source: .webhook(WebhookSourceConfig()),
            action: .workflow(WorkflowEventAction(workflowID: UUID())))
        let fired = WorkflowRunWorker.workflowCaller(
            event: webhook, occurrence: EventOccurrence(eventId: webhook.id, payload: .null, isExternal: true))
        #expect(folder(fired) == nil)
        // A `workflow` step's sub-run is no longer an event, but still external.
        #expect(folder(fired.nested(parentRunID: UUID(), parentWorkflowID: UUID())) == nil)
        #expect(folder(WorkflowCaller(kind: .event, isExternalSurface: true, folderPath: "")) == nil)

        // What the owner set on the automation still counts.
        #expect(
            folder(WorkflowCaller(kind: .event, agentID: runAs, isExternalSurface: true))
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/run-as"))
        #expect(
            folder(WorkflowCaller(kind: .event, isExternalSurface: true, folderPath: "/tmp/chosen"))
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/chosen"))

        // The owner's own schedule keeps the Orchestrator's folder.
        #expect(
            folder(WorkflowCaller(kind: .event, isUnattendedDispatch: true))
                == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/orchestrator"))
    }

    @Test("spawn_agent launcher folder prefers active chat folder over global agent folder")
    func spawnAgentLauncherFolderResolution() {
        let bookmark = Data([0x9, 0xA])
        let agentFolder: (bookmark: Data?, path: String?) = (bookmark, "/tmp/global-agent")

        // Active chat folder beats the global agent folder.
        #expect(
            TextSubagentKind.resolveLauncherWorkingFolder(
                activeChatFolder: URL(fileURLWithPath: "/tmp/per-chat"),
                agentFolder: agentFolder
            ) == DelegatedWorkingFolder(bookmark: nil, path: "/tmp/per-chat"))

        // Matching standardized path reuses the saved security-scoped bookmark.
        #expect(
            TextSubagentKind.resolveLauncherWorkingFolder(
                activeChatFolder: URL(fileURLWithPath: "/tmp/global-agent/"),
                agentFolder: agentFolder
            ) == DelegatedWorkingFolder(bookmark: bookmark, path: "/tmp/global-agent"))

        // Nil active chat folder falls back to the agent's saved folder.
        #expect(
            TextSubagentKind.resolveLauncherWorkingFolder(
                activeChatFolder: nil,
                agentFolder: agentFolder
            ) == DelegatedWorkingFolder(bookmark: bookmark, path: "/tmp/global-agent"))

        // Empty on both sides returns nil.
        #expect(
            TextSubagentKind.resolveLauncherWorkingFolder(
                activeChatFolder: nil,
                agentFolder: (nil, "  ")
            ) == nil)
    }

    @Test("DelegationWorkspaceMode parses valid/empty values and rejects unknown values")
    func delegationWorkspaceModeParsing() {
        #expect(DelegationWorkspaceMode.parse(nil) == .none)
        #expect(DelegationWorkspaceMode.parse("") == .none)
        #expect(DelegationWorkspaceMode.parse("   ") == .none)
        #expect(DelegationWorkspaceMode.parse("{{input.mode}}") == .none)
        #expect(DelegationWorkspaceMode.parse("code") == .valid(.code))
        #expect(DelegationWorkspaceMode.parse(" CODE ") == .valid(.code))
        #expect(DelegationWorkspaceMode.parse("docs") == .invalid("docs"))
    }

    @Test("code-mode working folder delivery contract instructs scaffolding and verification in place")
    func codeModeWorkingFolderDeliveryContract() {
        let normal = AgentDelegationDispatcher.workingFolderDeliveryContract(folderPath: "/tmp/proj")
        #expect(normal.contains("/tmp/proj"))
        #expect(!normal.contains("(code mode)"))

        let code = AgentDelegationDispatcher.workingFolderDeliveryContract(
            folderPath: "/tmp/proj", workspaceMode: .code)
        #expect(code.contains("/tmp/proj"))
        #expect(code.contains("(code mode)"))
        #expect(code.contains("file_write"))
        #expect(code.contains("shell_run"))
        #expect(code.contains("share_artifact"))

        let prompt = AgentDelegationDispatcher.delegatedPrompt(
            input: "Build a Go CLI", workingFolderPath: "/tmp/proj", workspaceMode: .code)
        #expect(prompt.contains("(code mode)"))
        #expect(prompt.contains("Build a Go CLI"))
    }

    @Test("delegationWorkspaceMode persists across continue: reattach for KV-cache prefix stability")
    func delegationWorkspaceModeSticksAcrossContinueReattach() async throws {
        let dir = try makeFolder("sticky-code-mode")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withAgents(1) { agents in
            let agent = agents[0]
            let request = DispatchRequest(
                prompt: "Scaffold a new app",
                agentId: agent.id,
                folderPath: dir.path,
                source: .delegation,
                delegationWorkspaceMode: .code
            )
            let context = BackgroundTaskManager.shared.makeContextForTesting(request)
            await context.prepare()
            defer { context.chatSession.folderState.clearFolder(reason: .sessionReset) }

            #expect(context.chatSession.delegationWorkspaceMode == .code)
            let sessionId = try #require(context.chatSession.sessionId)
            let stored = await SessionToolStateStore.shared.delegationWorkspaceMode(for: sessionId.uuidString)
            #expect(stored == .code)

            // Simulate a follow-up `continue:` reattach where `delegationWorkspaceMode` is not re-sent
            // and the session is reconstructed fresh from persisted ChatSessionData.
            let reloadedData = ChatSessionData(
                id: sessionId,
                title: "Sticky Code Mode",
                createdAt: Date(),
                updatedAt: Date(),
                selectedModel: nil,
                turns: [],
                agentId: agent.id,
                source: .delegation
            )
            let reattached = ExecutionContext(
                reattaching: reloadedData,
                folderPath: dir.path,
                delegationWorkspaceMode: nil
            )
            await reattached.prepare()
            defer { reattached.chatSession.folderState.clearFolder(reason: .sessionReset) }
            #expect(
                reattached.chatSession.delegationWorkspaceMode == .code,
                "continue: must preserve turn-1 delegationWorkspaceMode so the tool schema prefix stays byte-stable")
        }
    }

    @Test("a fingerprint flip keeps the session's delegation workspace mode")
    func fingerprintFlipKeepsDelegationWorkspaceMode() async {
        let store = SessionToolStateStore()
        let key = UUID().uuidString
        await store.setDelegationWorkspaceMode(.code, for: key)
        await store.setInitial(key, alwaysLoadedNames: [], fingerprint: "host@a+code|auto|agent")
        let flipped = await store.invalidateIfFingerprintChanged(key, liveFingerprint: "sandbox|auto|agent")
        #expect(flipped)
        #expect(await store.delegationWorkspaceMode(for: key) == .code)
        #expect(await store.get(key)?.initialToolSpecs == nil, "the flip still re-freezes the baseline")
    }

    @Test("the delegation workspace mode round-trips on the session record and its sync data")
    func delegationWorkspaceModePersists() throws {
        var data = ChatSessionData(id: UUID(), title: "Worker", turns: [], source: .delegation)
        data.delegationWorkspaceMode = .code
        let decoded = try JSONDecoder().decode(ChatSessionData.self, from: JSONEncoder().encode(data))
        #expect(decoded.delegationWorkspaceMode == .code)
        var modeless = data
        modeless.delegationWorkspaceMode = nil
        #expect(data.sameListRow(as: data))
        #expect(!data.sameListRow(as: modeless))

        #expect(SyncConversationMapper.sessionOwnedKeys.contains("delegationWorkspaceMode"))
        let appData = try SyncConversationMapper.sessionAppData(for: data)
        let object = try #require(try JSONSerialization.jsonObject(with: appData) as? [String: Any])
        #expect(object["delegationWorkspaceMode"] as? String == "code")

        var unknown = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as? [String: Any])
        unknown["delegationWorkspaceMode"] = "docs"
        let tolerant = try JSONDecoder().decode(
            ChatSessionData.self, from: JSONSerialization.data(withJSONObject: unknown))
        #expect(tolerant.delegationWorkspaceMode == nil, "an unknown mode from a newer client decodes as none")
    }

    @Test("continue: after a relaunch keeps the persisted turn-1 mode and ignores a different one")
    func continueKeepsPersistedTurnOneMode() async throws {
        let dir = try makeFolder("persisted-code-mode")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withAgents(1) { agents in
            let agent = agents[0]
            func persisted(_ mode: DelegationWorkspaceMode?) -> ChatSessionData {
                var data = ChatSessionData(
                    id: UUID(), title: "Worker", turns: [ChatTurnData(role: .user, content: "Scaffold")],
                    agentId: agent.id, source: .delegation)
                data.delegationWorkspaceMode = mode
                return data
            }

            // Relaunch: no in-memory store entry, the record carries `.code`.
            let coded = persisted(.code)
            let resumed = ExecutionContext(reattaching: coded, folderPath: dir.path, delegationWorkspaceMode: nil)
            await resumed.prepare()
            defer { resumed.chatSession.folderState.clearFolder(reason: .sessionReset) }
            #expect(resumed.chatSession.delegationWorkspaceMode == .code)
            #expect(await SessionToolStateStore.shared.delegationWorkspaceMode(for: coded.id.uuidString) == .code)
            #expect(resumed.chatSession.toSessionData().delegationWorkspaceMode == .code)

            // Turn 1 ran without a mode: a `continue:` asking for `.code` keeps it off.
            let auto = persisted(nil)
            let switched = ExecutionContext(reattaching: auto, folderPath: dir.path, delegationWorkspaceMode: .code)
            await switched.prepare()
            defer { switched.chatSession.folderState.clearFolder(reason: .sessionReset) }
            #expect(switched.chatSession.delegationWorkspaceMode == nil)
            #expect(await SessionToolStateStore.shared.delegationWorkspaceMode(for: auto.id.uuidString) == nil)
        }
    }

    @Test("code mode with no working folder gets the sandbox contract")
    func codeModeWithoutFolderGetsSandboxContract() {
        let sandbox = AgentDelegationDispatcher.delegatedPrompt(input: "Scaffold an app", workspaceMode: .code)
        #expect(sandbox.hasSuffix(AgentDelegationDispatcher.sandboxCodeDeliveryContract))
        #expect(sandbox.contains("share each file they need with `share_artifact`"))
        let standard = AgentDelegationDispatcher.delegatedPrompt(input: "Summarize")
        #expect(standard.hasSuffix(AgentDelegationDispatcher.deliveryContract))
        let folder = AgentDelegationDispatcher.delegatedPrompt(
            input: "Scaffold an app", workingFolderPath: "/tmp/proj", workspaceMode: .code)
        #expect(!folder.contains(AgentDelegationDispatcher.sandboxCodeDeliveryContract))
        #expect(folder.contains("/tmp/proj"))
    }

    @Test("a read-only working folder gets a contract that never asks for writes, in either mode")
    func readOnlyFolderGetsReadOnlyContract() {
        let codeMode = AgentDelegationDispatcher.workingFolderDeliveryContract(
            folderPath: "/tmp/proj", workspaceMode: .code, folderReadOnly: true)
        let standard = AgentDelegationDispatcher.workingFolderDeliveryContract(
            folderPath: "/tmp/proj", folderReadOnly: true)
        #expect(codeMode == standard)
        #expect(codeMode.contains("`/tmp/proj` (read only)"))
        #expect(!codeMode.contains("(code mode)"))
        for writer in ["file_write", "file_edit", "shell_run", "share_artifact"] {
            #expect(!codeMode.contains(writer))
        }

        let prompt = AgentDelegationDispatcher.delegatedPrompt(
            input: "Review the parser", workingFolderPath: "/tmp/proj", workspaceMode: .code, folderReadOnly: true)
        #expect(prompt.contains("(read only)"))
        #expect(!prompt.contains("(code mode)"))
    }

    @Test("the dispatcher reads the target agent's read-only setting for the contract")
    func dispatcherPassesReadOnlyToContract() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Services/AgentDelegation/AgentDelegationDispatcher.swift"),
            encoding: .utf8
        )
        #expect(source.contains("ToolRegistry.agentHasReadOnlyWorkingFolder(agentId)"))
        #expect(source.contains("folderReadOnly: childFolderReadOnly"))
    }

    @Test("a folder-less agent handed the Orchestrator's folder can write there")
    func inheritedOrchestratorFolderMountsWithWriteTools() async throws {
        let dir = try makeFolder("inherited")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await withAgents(1) { agents in
            let agent = agents[0]
            let launcher = AgentNodeExecutor.launcherWorkingFolder(
                for: WorkflowCaller(kind: .orchestrator), agentFolder: { _ in (nil, dir.path) })
            let child = AgentDelegationDispatcher.resolveChildWorkingFolder(
                targetFolder: AgentManager.shared.workingFolder(for: agent.id).map {
                    DelegatedWorkingFolder(bookmark: $0.bookmark, path: $0.path)
                },
                launcherFolder: launcher)
            #expect(child.inherited)

            let request = DispatchRequest(
                prompt: "save the report", agentId: agent.id, folderPath: child.folder?.path,
                folderBookmark: child.folder?.bookmark, source: .delegation)
            let context = BackgroundTaskManager.shared.makeContextForTesting(request)
            let failure = await context.activateFolderContextIfNeeded()
            #expect(failure == nil)
            let session = context.chatSession
            defer { session.folderState.clearFolder(reason: .sessionReset) }
            #expect(sameFolder(session.folderState.rootPath, dir))

            let mode = session.resolveExecutionModeForSend(agentId: agent.id, autonomousEnabled: true)
            #expect(mode.usesHostFolderTools, "the inherited folder wins over a sandbox-default agent")
            let tools = await ChatExecutionContext.$currentSessionSource.withValue(.delegation) {
                SystemPromptComposer.resolveTools(agentId: agent.id, executionMode: mode)
            }
            let names = Set(tools.map { $0.function.name })
            #expect(names.isSuperset(of: Self.hostWriteTools), "missing: \(Self.hostWriteTools.subtracting(names))")
        }
    }

    // MARK: - Orchestrator-side guidance

    private func descriptor(_ name: String, folder: String?) -> SpawnAgentDescriptor {
        SpawnAgentDescriptor(
            id: UUID(),
            name: name,
            description: nil,
            modelId: "local/model",
            isLocal: true,
            providerName: nil,
            workingFolderPath: folder
        )
    }

    @Test("delegation guidance lists each agent's own folder and names who can write to disk")
    func delegationGuidanceAdvertisesWorkingFolders() {
        let writer = descriptor("Writer", folder: "/Users/probe/Reports")
        let reader = descriptor("Reader", folder: nil)
        let text = SystemPromptTemplates.delegationGuidance(agents: [writer, reader])

        #expect(text.contains("own folder: /Users/probe/Reports"))
        #expect(text.contains("Writer work in their own folder"))
        // The child IS the agent, with its own tools (only `run_workflow`
        // and `clarify` are removed) — no "audited subset" contract.
        #expect(text.contains("Agents run with their own enabled tools"))
        #expect(!text.contains("Target-agent workers receive only their enabled tools"))
        #expect(text.contains("`share_artifact`"))

        // Without a launcher folder and no agent folder: nobody can write.
        let noneHaveFolders = SystemPromptTemplates.delegationGuidance(agents: [reader])
        #expect(noneHaveFolders.contains("cannot write files to disk"))
        #expect(!noneHaveFolders.contains("own folder: "))

        // With a launcher folder, folder-less agents inherit it.
        let inherited = SystemPromptTemplates.delegationGuidance(
            agents: [reader], launcherHasFolder: true)
        #expect(inherited.contains("work in YOUR working folder"))
        #expect(inherited.contains("save deliverables"))
        #expect(!inherited.contains("cannot write files to disk"))
    }

    @Test("the descriptor's working folder comes from AgentManager.workingFolder, the dispatch fallback's source")
    func descriptorReadsTheAgentWorkingFolder() async throws {
        try await withAgents(2) { agents in
            let agent = agents[0]
            let bare = agents[1]
            AgentManager.shared.updateWorkingFolder(
                for: agent.id, bookmark: Data([0xA]), path: "/Users/probe/agent-folder")

            let snapshot = SpawnDescriptors.resolveForPreview(
                agentIDs: [agent.id, bare.id],
                launcherModelOverride: nil
            )
            let byId = Dictionary(
                uniqueKeysWithValues: snapshot.agentTargets.map { ($0.descriptor.id, $0.descriptor) })
            #expect(byId[agent.id]?.workingFolderPath == "/Users/probe/agent-folder")
            #expect(byId[bare.id]?.workingFolderPath == nil)

            // Clearing the folder clears the advertised path on the next
            // resolve — prompt and runtime move together.
            AgentManager.shared.clearWorkingFolder(for: agent.id)
            let cleared = SpawnDescriptors.resolveForPreview(
                agentIDs: [agent.id], launcherModelOverride: nil)
            #expect(cleared.agentTargets.first?.descriptor.workingFolderPath == nil)
        }
    }

    @Test("a blank working folder path normalizes to nil on the descriptor")
    func blankFolderPathIsNil() {
        #expect(descriptor("x", folder: "").workingFolderPath == nil)
        #expect(descriptor("x", folder: nil).workingFolderPath == nil)
        #expect(descriptor("x", folder: "/a").workingFolderPath == "/a")
    }
}
