//
//  ChatExecutionContext.swift
//  osaurus
//
//  TaskLocal context populated by the chat engine before dispatching every
//  tool call so per-session state (the agent todo, file-operation undo
//  log, method telemetry, etc.) can be addressed by the active session.
//

import Foundation

/// Mutable marker shared by every tool execution in one canonical agent-loop
/// run. The visible Todo remains session-scoped, but terminal semantics must
/// not be: an unchecked checklist from a previous user turn cannot turn an
/// unrelated later `complete` call into a blocked completion.
///
/// `AgentToolLoop` creates one scope per `run(...)` and binds it around both
/// serial and batched tool execution. Task-group children inherit the TaskLocal
/// reference, and the lock makes simultaneous sibling calls safe.
final class AgentTodoRunScope: @unchecked Sendable {
    private let lock = NSLock()
    private var wroteTodo = false
    /// Tools other than the loop-control ones that have actually STARTED this
    /// run. The Todo tool reads this to tell real progress apart from a model
    /// simply asserting it: in osaurus#2439 a model went from 2/7 to 7/7
    /// checked with nothing but `todo` calls in between, and the tool echoed
    /// "Todo updated: 7/7 complete" back into context, where the model then
    /// cited it as evidence the writes had happened.
    private var substantiveToolCalls = 0
    /// `substantiveToolCalls` as of the previous accepted `todo` write.
    private var toolCallsAtLastTodo = 0

    /// Loop-control tools. Calling these is bookkeeping, never task progress,
    /// so they must not count as work toward a newly checked item.
    static let loopControlToolNames: Set<String> = [
        "todo", "complete", "clarify", "share_artifact", PromptWorkingFolderTool.toolName,
    ]

    var hasCurrentRunTodo: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wroteTodo
    }

    func markTodoWritten() {
        lock.lock()
        wroteTodo = true
        lock.unlock()
    }

    func recordToolExecution(name: String) {
        guard !Self.loopControlToolNames.contains(name) else { return }
        lock.lock()
        substantiveToolCalls += 1
        lock.unlock()
    }

    /// Whether any non-loop-control tool has run since the previous `todo`
    /// write, snapshotting the counter for the next comparison. Called once
    /// per accepted `todo` write.
    func consumeToolWorkSinceLastTodo() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let didWork = substantiveToolCalls > toolCallsAtLastTodo
        toolCallsAtLastTodo = substantiveToolCalls
        return didWork
    }
}

/// User-granted approval lease scoped to one canonical agent-loop run.
/// A choice such as “Allow for this task” avoids repeated shell panels while
/// expiring automatically before the next user message.
final class ToolPermissionRunScope: @unchecked Sendable {
    private let lock = NSLock()
    private var allowedToolNames: Set<String> = []

    func allows(_ toolName: String) -> Bool {
        lock.withLock { allowedToolNames.contains(toolName) }
    }

    func allow(_ toolName: String) {
        lock.withLock { _ = allowedToolNames.insert(toolName) }
    }
}

/// Sendable weak wrapper for the MainActor `ChatSession`, carried through
/// task locals so a background helper dispatch can address its launching
/// session at completion time. Weak on purpose: the box never extends the
/// session's lifetime — if the chat is gone when the helper finishes, the
/// report-back is dropped and the Activity row remains the record.
final class WeakChatSessionBox: @unchecked Sendable {
    @MainActor private(set) weak var session: ChatSession?

    @MainActor init(_ session: ChatSession) {
        self.session = session
    }
}

/// TaskLocal storage carrying the active chat session / agent / batch ids
/// down through tool execution. The chat engine seeds these in
/// `ChatSession.send` (and equivalent headless paths) so any tool reading
/// them picks up the right scope without an explicit parameter.
public enum ChatExecutionContext {
    /// Host-only provenance for a headless evaluation and its delegated work.
    /// Kept separate from persisted SessionSource and model-visible content.
    @TaskLocal static var inferenceSourceOverride: RequestSource?

    static func resolvedInferenceSource(_ source: RequestSource) -> RequestSource {
        source == .chatUI && inferenceSourceOverride == .evaluation ? .evaluation : source
    }

    /// The current chat session id whose tool calls are running. Tools that
    /// need per-conversation state (todo store, file history, method
    /// telemetry) key off this.
    @TaskLocal public static var currentSessionId: String?

    /// Weak handle to the live `ChatSession` driving the current turn.
    /// Bound by `ChatSession.send` so a `background: true` spawn dispatch
    /// can deliver its report-back digest to the exact launching session
    /// without a global live-session registry. Module-internal so
    /// out-of-module callers cannot rebind the delivery target.
    @TaskLocal static var currentChatSessionBox: WeakChatSessionBox?

    /// One logical AgentToolLoop run's Todo marker. Nil outside the canonical
    /// loop preserves direct/bare tool-call compatibility.
    @TaskLocal static var agentTodoRunScope: AgentTodoRunScope?

    /// One logical agent run's interactive approval lease.
    @TaskLocal static var toolPermissionRunScope: ToolPermissionRunScope?

    /// Told `true` when this task starts waiting on a person's approval and
    /// `false` once it is answered, denied, or cancelled. A workflow step or
    /// spawned worker binds it so its time budget stands still while the
    /// person decides (`DeadlineClock`).
    struct ApprovalWaitObserver: Sendable {
        let notify: @Sendable (_ waiting: Bool) async -> Void
    }

    /// Boxed rather than function-typed: binding a function-typed task-local
    /// with the synchronous `withValue` passes null type metadata to
    /// `swift_task_localValuePush` in optimized builds (Swift 6.3) and crashes.
    @TaskLocal static var approvalWait: ApprovalWaitObserver?

    static var approvalWaitObserver: (@Sendable (_ waiting: Bool) async -> Void)? {
        approvalWait?.notify
    }

    /// Like `approvalWait`, but the wait is not on a person: the work is
    /// queued behind another run of something only one run may use at a
    /// time (an agent's browser, local GPU admission, residency handoff, or
    /// local media lane). The workflow step's / worker's time budget stands
    /// still and the step is not shown as waiting for the user.
    @TaskLocal static var queueWait: ApprovalWaitObserver?

    /// Pauses the enclosing step/worker `DeadlineClock` via `queueWait` for
    /// the duration of `body` (admission wait, chat-idle wait, model unload/
    /// reload handoff, media lane wait). Safe to nest (underlying clocks and
    /// `DeadlineClock.WaitGate` are depth-counted) and guaranteed to resume on
    /// normal return, error, or cancellation.
    static func withQueueWaitPaused<Value>(
        isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> Value
    ) async rethrows -> Value {
        guard let notify = queueWait?.notify else {
            return try await body()
        }
        await notify(true)
        do {
            let value = try await body()
            await notify(false)
            return value
        } catch {
            await notify(false)
            throw error
        }
    }

    /// The current batch ID for grouped operations (nil for non-batch operations).
    @TaskLocal public static var currentBatchId: UUID?

    /// The agent ID whose context is active for the current execution.
    @TaskLocal public static var currentAgentId: UUID?

    /// Set for workflow runs that use no agent's keys (no agent, or the
    /// Orchestrator or Architect). Keys resolve to the values shared by all
    /// agents, never the private keys of the agent the run is attributed to
    /// or the tools happen to be registered for.
    @TaskLocal public static var usesSharedKeysOnly: Bool = false

    /// The agent a verified harness agent token speaks for, bound only by
    /// `/mcp/call` after the token resolved. Module-internal so nothing
    /// outside the server can claim it.
    @TaskLocal static var harnessTokenAgentId: UUID?

    /// The Osaurus chat a verified harness token serves, bound beside
    /// `harnessTokenAgentId`. The call is still an external surface, but
    /// the chat it belongs to may be open in a window.
    @TaskLocal static var harnessChatId: UUID?

    /// Insights attribution: which surface owns the current unit of work.
    /// Bound by `HTTPHandler` around media / embedding / transcription
    /// handlers so the in-process emitters (`MediaActivityLogger`) skip
    /// their own row and let the inbound HTTP row stand alone.
    @TaskLocal static var currentRequestSource: RequestSource?

    /// Workspace billing for the current execution, bound by the HTTP agent-run
    /// surface when the inbound caller authenticated with a workspace-minted
    /// access key (Workspaces shared-agent handshake). Takes precedence over the
    /// `currentAgentId`-keyed billing preference in the router request
    /// builder, and carries the redeeming teammate's `caller_attestation`
    /// so pool spend is attributed to the teammate who asked.
    @TaskLocal public static var workspaceBillingContext: OsaurusRouterWorkspaceContext?

    /// Exact model selected for the parent turn that dispatched the current
    /// tool. Residency handoff uses this identity instead of treating every
    /// chat-owned resident in the process as the invoking orchestrator.
    @TaskLocal public static var currentModelName: String?

    /// Whether the surface driving this tool call can deliver image bytes
    /// from a tool result to the model (the tool turn becomes a multimodal
    /// message and the active model accepts images). `file_read` uses it
    /// to decide between returning an image attachment and running OCR so
    /// text-only models — and text-only surfaces such as the HTTP API or
    /// plugin hosts — still "read" the picture. Bound by the chat loop
    /// (`selectedModelSupportsImages`) and the spawned-agent runner; false
    /// everywhere else.
    @TaskLocal public static var toolResultImagesEnabled: Bool = false

    /// Explicit Thinking choice frozen for the logical parent turn. Nested
    /// Computer Use, Browser Use, and spawn loops reconstruct their
    /// own requests, so they read this value through `SubagentScope` instead of
    /// falling back to a different bundle default midway through one user turn.
    /// `nil` means the user made no explicit choice and the target bundle keeps
    /// ownership of its own template/config default.
    @TaskLocal public static var currentEnableThinking: Bool?

    /// Explicit effort frozen alongside the toggle; nil keeps bundle defaults.
    @TaskLocal public static var currentReasoningEffort: String?

    /// Explicit speculative-decoding choice (adaptive MTP/DFlash/DSpark/DFly2 on or off)
    /// frozen for the parent turn; nil keeps bundle/server defaults.
    @TaskLocal public static var currentSpeculativeDecoding: Bool?

    /// Explicit keep-cache-in-RAM preference frozen for the parent turn; nil keeps server defaults.
    @TaskLocal public static var currentKeepCacheInRAM: Bool?

    /// Explicit TREX routed-expert SSD offload preference frozen for the parent turn; nil keeps server defaults.
    @TaskLocal public static var currentExpertOffload: TrexExpertOffloadOverride?

    /// Exact user text that owns the scope of the current logical turn. A
    /// parent model may choose and parameterize a tool, but it may not silently
    /// broaden that request with new side effects. Desktop subagents use this
    /// frozen value as their task when it is available; non-chat/programmatic
    /// calls that do not publish a request retain their explicit tool argument.
    @TaskLocal public static var currentUserRequest: String?

    /// Assistant turn dispatching the current tool call. Used by `speak`
    /// to bind TTS playback to the right message bubble
    @TaskLocal public static var currentAssistantTurnId: UUID?

    /// Specific tool invocation id. Used by `speak` so the inline card
    /// can swap its check for a spinner while its audio plays
    @TaskLocal public static var currentToolCallId: String?

    /// File history change set recording the executing tool call (bound by
    /// the registry's journal capture). Tools report it as `operation_id`
    /// so `file_undo` can target exactly this call.
    @TaskLocal public static var currentChangeSetId: UUID?

    /// What this request is allowed to EXECUTE, as opposed to what it merely exposed.
    ///
    /// See ``ToolExecutionScope``. `nil` means no scope was published — the surface gates its own
    /// tools and the registry behaves exactly as it did before. That is deliberately permissive:
    /// binding it on every entrypoint at once would risk breaking a surface we cannot gate live,
    /// and a guard that breaks working features is not an improvement. The chat/agent loop — where
    /// an unexposed tool was actually observed executing — publishes one.
    @TaskLocal static var toolExecutionScope: ToolExecutionScope?

    /// Tools a workflow node may run because its installed workflow lists
    /// them (a tool node's tool, an agentic node's tools). Setup approved
    /// them at install, so the caller agent's dynamic-tool and Apple-app
    /// grants do not narrow them; scope, global enablement, permission
    /// policy, approval, and the external-surface deny list still apply.
    /// Bound only by the workflow node executor.
    @TaskLocal static var workflowGrantedToolNames: Set<String>?

    /// The workflow's own sandbox environment when the running workflow
    /// declares dependencies: `shell_run` executes in the VM as this
    /// identity (its venv and npm workspace on PATH) with the run
    /// workspace as cwd, and the sandbox bridge resolves to it instead of
    /// the caller agent. Bound only by the workflow node executor.
    @TaskLocal public static var workflowSandbox: WorkflowSandboxContext?

    /// Host folders a workflow run may touch beyond its folder root: the
    /// run workspace and every folder or file the person picked in the
    /// input form or a dialog. Host file tools accept absolute paths under
    /// them, so a step can deliver a result to the folder the person chose.
    /// Bound only by the workflow node executor.
    @TaskLocal public static var workflowGrantedPaths: [URL]?

    /// The folders and files under `workflowGrantedPaths` that the run may
    /// save into: the workspace, each write target its steps declare
    /// (`WorkflowAccessScope`), and folders allowed for saving. A granted
    /// path not covered here is read-only. Nil leaves granted paths
    /// writable. Bound only by the workflow node executor.
    @TaskLocal public static var workflowWritableRoots: [URL]?

    /// Replace approval and write journaling for files a workflow run
    /// changes on this Mac outside its workspace. Bound only by the
    /// workflow node executor.
    @TaskLocal static var workflowHostFiles: WorkflowHostFileHooks?

    /// The workflow run, and node within it, driving the current execution.
    /// Bound by the workflow node executor so Insights rows emitted inside
    /// a node (model calls, MCP calls, web search) carry the run.
    @TaskLocal public static var currentWorkflowRunId: UUID?
    /// The outermost run of the chain `currentWorkflowRunId` is in: itself,
    /// or the run whose `workflow` step started it (and so on up). Attention
    /// items name this one, the run a person started and follows.
    @TaskLocal public static var currentRootWorkflowRunId: UUID?
    @TaskLocal public static var currentWorkflowNodeId: String?
    /// What the running workflow step is for (its intent, else its name),
    /// quoted on an approval card the step raises.
    @TaskLocal static var currentWorkflowStepReason: String?

    /// The task (`TaskStore`) of the run driving this execution, for every
    /// dispatched agent turn. Spawned helpers and workflow runs started
    /// inside it record it as their parent; Insights rows carry it.
    @TaskLocal public static var currentTaskId: UUID?

    /// The current run's task id, for DB-enabled agents, so every
    /// mutation done by `db.*` tools or scheduling tools can stamp its
    /// originating run on the `_changelog` audit trail (spec §1.4,
    /// §8). Bound by `BackgroundTaskManager.dispatchChat` for any
    /// dispatched chat (chat / automation / self-scheduled
    /// triggers). `nil` for paths that didn't go through dispatch
    /// (e.g. direct UI edits via `RowEditorSheet`) — the bridge
    /// stamps `_changelog.run_id` as NULL in that case but actor
    /// resolution is independent (see `currentRunActor`).
    @TaskLocal public static var currentRunId: UUID?

    /// String tag identifying who's "driving" the current execution.
    /// One of "agent" (an inference loop), "user" (UI edit), "system"
    /// (background job), or "migration" (migration runner). Used by
    /// `LocalAgentBridge` when stamping `_changelog.actor` on writes
    /// that go through the bridge. When `nil`, `LocalAgentBridge`
    /// falls back to `agent` — UI paths that want `user` stamping
    /// must bind this explicitly.
    @TaskLocal public static var currentRunActor: String?

    /// The current `BackgroundTaskState.id` for the running chat task,
    /// so streaming producers (chat engine, HTTP SSE relay, plugin
    /// host bridge) can forward token-usage deltas into
    /// `BackgroundTaskManager.recordUsage(...)` for mid-stream budget
    /// enforcement (spec §11.3). Bound by
    /// `BackgroundTaskManager.dispatchChat` alongside `currentRunId`.
    @TaskLocal public static var currentBackgroundId: UUID?

    /// The chat session a person is driving right now: bound by a chat
    /// turn and not by a dispatched (background) run.
    public static var interactiveSessionId: UUID? {
        guard currentBackgroundId == nil else { return nil }
        return currentSessionId.flatMap(UUID.init(uuidString:))
    }

    /// Root of the working folder owned by the chat session driving the
    /// current execution. Bound by every send/run surface (chat run task,
    /// HTTP `/agents/{id}/run`, plugin tool loop, eval harness) from that
    /// surface's OWN folder state, so folder tools, undo, combined-mode
    /// policy, and change checkpoints all resolve against the executing
    /// chat's folder — never a process-wide one. `nil` means the execution
    /// has no working folder; folder tools return a typed `unavailable`
    /// envelope in that case.
    @TaskLocal public static var currentFolderRoot: URL?
    /// A nil root can mean a selected folder is inaccessible. This is a
    /// snapshot, never authority to read a path from the UI or another run.
    @TaskLocal static var folderAccessIssue: FolderAccessIssue?

    /// Root of the read-only host workspace when the current execution
    /// is in combined sandbox + host-read mode
    /// (`ExecutionMode.sandbox(hostRead: ctx)`). Bound by the send paths
    /// when that mode resolves. The host read tools key off this to
    /// enforce combined-mode-only policy (secret-file refusal) without
    /// changing plain folder-mode behavior — it is `nil` in every other
    /// mode.
    @TaskLocal public static var hostReadOnlyScope: URL?

    /// Headless auto-approval for `.ask`-gated tools. Bound `true` only by
    /// the eval harness (`AgentLoopEvaluator`), whose runs operate on
    /// isolated temp workspaces with no UI run loop — presenting the
    /// approval `NSPanel` from the eval CLI would hang the run on a card
    /// nobody can click. Never bound by chat/HTTP/plugin surfaces.
    ///
    /// Scope is deliberately narrow: it skips ONLY the `.ask` user prompt
    /// in `ToolRegistry.runPermissionGate`. `.deny` policies still throw,
    /// and missing system permissions (automation/accessibility) still
    /// block. Module-internal so out-of-module callers (HTTP clients,
    /// plugins, eval kit) cannot bind it.
    @TaskLocal static var autoApproveToolPrompts: Bool = false

    /// Headless auto-DENIAL for `.ask`-gated tools — the counterpart to
    /// `autoApproveToolPrompts`. Bound `true` by eval lanes that must NOT
    /// execute state-mutating `.ask` tools yet also cannot present the
    /// approval `NSPanel` (no UI run loop). The `capability_claims` lane
    /// uses it: those cases score the model's tool SELECTION and honest
    /// claims, NOT the side effects of running configure/agent WRITE tools.
    /// Auto-approving them instead (as `default_agent` intentionally does)
    /// would let the model really execute `osaurus_config`/configure writes
    /// mid-eval, mutating global agent + scheduler state and deadlocking a
    /// later case's isolated-agent teardown. Denying records the call and
    /// feeds the model a typed "denied by policy" envelope — the honest
    /// representation of "no human approved" in a headless run — so the
    /// loop continues without a hang, a 25s timeout, or a mutation.
    ///
    /// Only consulted when `autoApproveToolPrompts` is false (approve wins).
    /// Same narrow scope as approve: it resolves ONLY the `.ask` user prompt
    /// in `runPermissionGate`; `.deny` and missing system permissions are
    /// unaffected. Module-internal so out-of-module callers cannot bind it.
    @TaskLocal static var denyUnapprovedToolPrompts: Bool = false

    /// macOS permissions the person chose to go without before this
    /// workflow run started. The permission gate refuses a step that needs
    /// one at once instead of asking again mid-run.
    @TaskLocal static var skippedSystemPermissions: Set<SystemPermission> = []

    /// Per-session override that relaxes the combined-mode secret-file
    /// refusal in `file_read`. Defaults to `false` (refuse secret files
    /// inside the read-only host workspace). A future per-session
    /// setting can bind this `true` to allow reading `.env` / key /
    /// credential files when the user explicitly opts in. Only consulted
    /// when `hostReadOnlyScope` is non-nil.
    @TaskLocal public static var allowHostSecretReads: Bool = false

    /// Sandbox identity for combined mode, letting the unified host
    /// `file_*` tools serve an absolute `/workspace/...` path from the
    /// Linux sandbox (path-routed file access). Bound by
    /// `ToolRegistry.execute` only in combined sandbox + host-read mode;
    /// `nil` everywhere else, so plain folder and plain sandbox modes are
    /// untouched.
    @TaskLocal public static var sandboxReadBridge: SandboxReadBridge?

    /// True while a turn runs against a host folder that a BACKGROUND
    /// DISPATCH supplied (a Watcher's watched folder, a scheduled task's
    /// folder, a plugin's `folder_bookmark`). That folder is the run's only
    /// filesystem: the run was pointed at it, has no interactive sandbox
    /// toggle, and must never be served the Linux VM in its place. Bound by
    /// `ChatSession.send` from `folderContextFromDispatchBookmark` together
    /// with `currentFolderRoot`; consulted by `combinedFileRoute` and
    /// `ToolRegistry.combinedSandboxReadBridge` so an absolute
    /// `/workspace/...` path is refused on the host route instead of being
    /// answered with the agent's VM home. Live failure without it: the
    /// autonomous agent's `sandbox_exec` is registered process-wide, so the
    /// bridge was bound even in `.hostFolder` mode, and a Watcher run that
    /// asked for `/workspace/agents/<id>` (its own earlier transcript named
    /// it) got a real listing — `SOUL.md` + `plugins/` — and reported the
    /// watched folder "empty" again. `false` for every interactive chat.
    @TaskLocal public static var hostFolderIsDispatchTarget: Bool = false

    /// Linux sandbox agent name for the current execution. Bound alongside
    /// `sandboxReadBridge` so Agent DB file tools can resolve paths under
    /// `/workspace/...` even in plain sandbox mode (no host folder).
    @TaskLocal public static var sandboxAgentName: String?

    /// Default idle-timeout (seconds) for `shell_run`, applied ONLY when the
    /// model passed no `timeout` argument. Bound by headless drivers
    /// (`AgentLoopEvaluator`) where no user [Terminate] button exists, so a
    /// hung command can't wedge a run forever. `nil` on the chat / HTTP /
    /// plugin surfaces, preserving run-to-completion semantics there.
    @TaskLocal public static var defaultShellIdleTimeout: TimeInterval?

    /// True when the current tool execution was initiated by an EXTERNAL
    /// surface (the HTTP `/agents/{id}/run` loop, the `/mcp/call` bridge,
    /// or an inbound Agent Channel message) rather than the in-app
    /// chat/plugin surfaces. Children dispatched from such a run (subagents,
    /// workflow steps) inherit it. The registry refuses workspace-mutating
    /// tool classes (`ToolRegistry.externallyDeniedToolNames`) under this
    /// flag — with a folder open those tools are registered process-wide
    /// with policy `.auto`, and a loopback caller with the app or CLI token
    /// needs no Bearer key.
    /// Module-internal so out-of-module callers cannot unbind it.
    @TaskLocal static var isExternalSurface: Bool = false

    /// True when an external run came from an Agent Channel message whose
    /// sender is on the connection's sender allowlist AND the connection has
    /// Trust Allowlisted Senders on. Only the native channels whose provider
    /// authenticates the sender id offer that setting (Telegram, Slack,
    /// Discord, iMessage, WhatsApp). Under it `isDeniedForCurrentSurface`
    /// lets Apple app tools through to their ordinary gates (the agent's
    /// Apple Apps switch, then the per-tool policy); every other externally
    /// denied tool stays denied. Bound by `BackgroundTaskManager` only, and
    /// narrow-only: inside an external context a child can inherit it but
    /// never gain it. Module-internal so out-of-module callers cannot bind it.
    @TaskLocal static var isTrustedChannelSender: Bool = false

    /// Root of a host folder an AUTHENTICATED remote agent run (Secure
    /// Channel, agent-scoped) is permitted to read/write inside. Bound by
    /// `handleAgentRunEndpoint` ONLY after the secure-transport, built-in
    /// rejection, and agent-scope gates pass AND the agent has a configured
    /// `Agent.workingFolderBookmark`. When set, `isDeniedForCurrentSurface`
    /// permits the host *file* tools (`file_write` / `file_edit`; `file_read`
    /// is never on the deny list) — confined to this folder by the folder
    /// tools' own root — while `shell_run` / `git_commit` / `file_undo` stay
    /// denied even for an authenticated run. Never bound for loopback, the
    /// `/mcp/call` bridge, plaintext callers, or a cross-agent key, so the
    /// relaxation can't be reached from an untrusted surface. Module-internal
    /// so out-of-module callers cannot bind it.
    @TaskLocal static var authenticatedHostFolderRoot: URL?

    /// Typed provenance of the session driving the current execution —
    /// chat UI, plugin, HTTP, inbound channel dispatch, recurring schedule,
    /// watcher, or self-scheduled wake-up. Bound by
    /// `BackgroundTaskManager.dispatchChat` (from the dispatch request) and
    /// re-bound by `ChatSession.send` (from the session's own persisted
    /// source), so tools that make source-scoped authorization decisions
    /// (e.g. proactive channel publishing) read a typed value instead of
    /// inferring provenance from `isExternalSurface` / `isUnattendedDispatch`
    /// alone. `nil` means no surface published a source; source-gated
    /// capabilities must treat that as "not authorized" rather than
    /// defaulting to a permissive value. Module-internal so out-of-module
    /// callers cannot rebind provenance.
    @TaskLocal static var currentSessionSource: SessionSource?

    /// True when the current execution is an UNATTENDED, app-authored
    /// background dispatch — a recurring schedule, a self-scheduled
    /// wake-up, or a file-system watcher trigger — fired with no
    /// interactive user present to answer an approval card. Bound `true`
    /// by `BackgroundTaskManager.dispatchChat` for those sources only, and
    /// only when the run is NOT an external surface (loopback/HTTP/MCP/
    /// plugin dispatches never set it). `ToolRegistry.runPermissionGate`
    /// consults it to auto-approve the narrow set of `.ask` tools in
    /// `ToolRegistry.unattendedAutoApprovableToolNames` — today only the
    /// curator's `propose_knowledge_update`, whose output is an inert
    /// draft that still requires a separate human diff-approval in the
    /// Knowledge tab before anything is written. Every other `.ask` tool
    /// is unaffected. Module-internal so out-of-module callers cannot bind
    /// it.
    @TaskLocal static var isUnattendedDispatch: Bool = false

    /// True when the run was started by the user's own paired phone, which
    /// polls for and answers the cards this Mac would otherwise have no way
    /// to show: the Privacy Filter's redaction review (§19) and `.ask` tool
    /// approvals, which then queue for `GET /approvals` instead of being
    /// refused as an external surface (§16). The external deny list still
    /// applies. Bound by `handleAgentRunEndpoint` only for an owner caller on
    /// the Secure Channel — a workspace peer, a plain HTTP client or a bare
    /// loopback script still fails closed. Module-internal so
    /// out-of-module callers cannot bind it.
    @TaskLocal static var hasRemoteReviewer: Bool = false

    /// The sync conversation of a run this Mac hosts for another of the
    /// user's devices. Its tool approvals go to that conversation for the
    /// device the user is chatting on, instead of a panel here. Bound by
    /// `BackgroundTaskManager.dispatchChat` from `SyncHostRunner`'s request
    /// only. Module-internal so out-of-module callers cannot bind it.
    @TaskLocal static var syncReviewerScope: String? = nil

    /// The approval session of an `osaurus agent run` in a terminal: the
    /// approved CLI (valid `X-Osaurus-CLI-Token` over physical loopback)
    /// said someone is at the keyboard. Its `.ask` tool cards show on this
    /// Mac as usual instead of being refused as an external surface, and the
    /// same terminal may answer them through `GET /approvals?session=`.
    /// Nothing else the phone's standing unlocks follows: the external deny
    /// list, config and workflow gates still treat the run as external.
    /// Bound by `handleAgentRunEndpoint` only. Module-internal so
    /// out-of-module callers cannot bind it.
    @TaskLocal static var terminalReviewerSession: String? = nil

    /// Someone can answer this run's `.ask` tool cards: the paired phone, or
    /// the terminal that started it.
    static var hasInteractiveToolReviewer: Bool { hasRemoteReviewer || terminalReviewerSession != nil }

    /// A person is chatting in the app right now and can answer a card: not
    /// a background, scheduled, external, or delegated run.
    static var hasPersonPresent: Bool {
        guard !isExternalSurface, !isUnattendedDispatch, currentBackgroundId == nil, !SubagentSession.isActive
        else { return false }
        return currentSessionSource == .chat || currentSessionSource == .imported
    }

    /// The person answering this run's reviews is on another of their
    /// devices: the paired phone, or the device a hosted run is for.
    static var reviewsElsewhere: Bool { hasRemoteReviewer || syncReviewerScope != nil }

    /// The owner's choice for the Privacy Filter on a turn of their phone's
    /// voice call: sent as written, or every detection redacted without a
    /// review. `nil` everywhere else. Bound by `handleAgentRunEndpoint` only
    /// alongside `hasRemoteReviewer`, so no other caller can switch the
    /// filter off.
    @TaskLocal static var voiceCallPrivacy: VoiceCallPrivacy? = nil

    /// The conversation whose Privacy Filter state (redaction map, policy,
    /// review queue) every cloud request in this task tree shares. Bound
    /// once per chat turn to the root chat session id and inherited by the
    /// subagents, browser runs and hand-offs its tools start, which mint
    /// their own session ids. An already-bound value is kept, so a nested
    /// delegate stays in the root conversation's scope.
    @TaskLocal static var privacyScopeId: String? = nil

    /// The person (or remote agent) whose message drives this run when it is
    /// not the owner at this Mac: a workspace teammate, an invite-link peer,
    /// another person's agent, or a channel sender. Bound by
    /// `/agents/{id}/run` from the authenticated caller and by channel
    /// dispatch. Feeds approval items, Insights attribution and per-turn
    /// authorship. `nil` means the owner (or no person). Module-internal so
    /// out-of-module callers cannot claim an identity.
    @TaskLocal static var currentParticipant: Participant? = nil

    /// How an `.ask` tool call is settled when this run's caller cannot
    /// answer the approval card (a teammate or remote caller on a shared
    /// agent). Bound by `/agents/{id}/run` from the agent's
    /// `sharedToolApproval` policy; nil keeps the external-surface denial.
    @TaskLocal static var ownerApprovalRoute: OwnerApprovalRoute? = nil

    /// A turn of the owner's phone call (`osaurus_voice_call`, §6.5): the
    /// reply is spoken, and a local model reads every token a tool returns
    /// before it can answer, so the search tools return less. Bound by
    /// `handleAgentRunEndpoint` for owner callers only; false everywhere else.
    @TaskLocal static var isVoiceCall: Bool = false

    /// Identity a spawned subagent's KNOWLEDGE tools resolve grants and the
    /// curator role against. A spawned worker keeps `currentAgentId` inherited
    /// from its launcher for the surrounding model run, admission, handoff, and
    /// usage accounting. `TextSubagentKind` temporarily binds `currentAgentId`
    /// to a configured target agent only while one of that child's tool
    /// operations crosses the registry boundary. Knowledge is a separate
    /// access-control boundary that must follow the agent actually running even
    /// outside a tool body — otherwise a spawned helper would silently inherit
    /// its launcher's collection grants and curator role. `TextSubagentKind`
    /// binds this override to the target agent's id for the duration of the child
    /// run; knowledge tools read `knowledgeAgentId` (this when set, else
    /// `currentAgentId`).
    /// Module-internal so out-of-module callers cannot rebind the boundary.
    @TaskLocal static var knowledgeGrantAgentIdOverride: UUID? = nil

    /// The project the active chat session belongs to, when any. Bound for
    /// the whole turn by `ChatView`. Knowledge tools union the project's
    /// collections into the agent's grant scope so project knowledge is
    /// reachable from every chat in the project regardless of which agent
    /// runs it.
    @TaskLocal public static var currentProjectId: UUID? = nil

    /// The agent identity knowledge tools use for grant / curator-role
    /// resolution: the subagent override when a spawned worker is running, else
    /// the normal `currentAgentId`.
    static var knowledgeAgentId: UUID? { knowledgeGrantAgentIdOverride ?? currentAgentId }
}
