//
//  SessionToolState.swift
//  osaurus
//
//  Per-session record of the tools the agent is holding (always-loaded
//  baseline snapshot + every tool loaded mid-session via `capabilities_load`)
//  plus the frozen enabled-capabilities manifest. Keeps the rendered system
//  prompt + `<tools>` block byte-stable across turns to maximize KV-cache
//  reuse.
//

import Foundation

/// Per-session record of every tool the agent has loaded mid-session via
/// `capabilities_load`, the first-turn always-loaded snapshot, and the frozen
/// enabled-capabilities manifest. Stored on the chat window state (per
/// `sessionId`) and on the work session (per `issue.id`) so subsequent compose
/// calls feed the model the same tool union and the same static prompt prefix.
struct SessionToolState: Sendable {
    var loadedToolNames: LoadedTools
    /// Snapshot of always-loaded tool names from the FIRST compose of this
    /// session. On subsequent composes the resolver intersects the live
    /// always-loaded set against this snapshot so a tool that registers
    /// mid-session (e.g. sandbox_exec coming online a few seconds late)
    /// does NOT silently appear in turn 2's schema. Toolsets must stay
    /// stable mid-conversation — changing them breaks prompt caching and
    /// disorients the model. New tools only enter via the explicit
    /// `capabilities_load` path (which writes loadedToolNames).
    /// `nil` means "no snapshot yet" — the next compose will record one.
    var initialAlwaysLoadedNames: LoadedTools?
    /// Exact canonical tool specifications exposed by the first compose of
    /// this session. Freezing names alone is insufficient: some registered
    /// tools derive their JSON schema from asynchronously discovered runtime
    /// state (for example, the available web-search categories). A name can
    /// therefore remain stable while its parameters change, invalidating the
    /// tokenizer prefix and forcing a full prefill. Subsequent composes reuse
    /// these payloads for tools that remain visible; an explicit
    /// `capabilities_load` is still allowed to replace a compact bootstrap
    /// spec with the live full contract.
    var initialToolSpecs: [Tool]?
    /// Compact signature of the (executionMode, toolSelectionMode) that
    /// captured this state. The send path compares the live signature on
    /// every turn and invalidates on a flip, so dynamically-loaded tools
    /// from one mode cannot leak into another. `nil` only for legacy
    /// entries created before this field existed.
    var sessionFingerprint: String?
    /// Rendered enabled-capabilities manifest captured on the FIRST compose.
    /// Echoed back on turn 2+ via `ComposeRequest.frozenManifest` so the
    /// static system-prompt prefix stays byte-identical across the session
    /// (KV-cache reuse). `nil` means "no snapshot yet" — the next compose
    /// renders one fresh.
    var frozenManifest: String?
    /// Rendered SOUL.md content captured on the FIRST compose. Echoed back on
    /// turn 2+ via `ComposeRequest.frozenSoul` so a mid-session `SOUL.md`
    /// edit doesn't rewrite the static prefix — its own contract already says
    /// "edits apply on the next session", so freezing is semantically correct
    /// and keeps the cached prefix byte-stable. `nil` means "no snapshot yet"
    /// (or no SOUL content) — the next compose reads it fresh.
    var frozenSoul: String?
    /// Frozen per-user-message memory prefixes for surfaces whose history is
    /// client-owned (HTTP `/agents/{id}/run`, plugin host). Keyed by
    /// content-hash + occurrence of the ORIGINAL user message (see
    /// `SystemPromptComposer.applyFrozenMemoryPrefixes`); the value is the
    /// exact prefix bytes injected when that message was the latest. Later
    /// requests replay the prefix onto the matching history message so the
    /// wire bytes stay monotonic and the paged KV cache reuses the prior
    /// exchange. The chat surface doesn't use this — it freezes prefixes
    /// directly on its own `ChatTurn`s.
    var frozenUserPrefixes: [String: String] = [:]
    /// Frozen explicit workspace mode from a delegated dispatch (e.g. `.code`)
    /// so `continue:` reattaches in this process keep the turn-1 tool surface
    /// and prompt prefix. Survives fingerprint flips (it belongs to the
    /// session, not to an execution mode); across relaunches the persisted
    /// `ChatSessionData.delegationWorkspaceMode` carries it.
    var delegationWorkspaceMode: DelegationWorkspaceMode? = nil

    init(
        loadedToolNames: LoadedTools = [],
        initialAlwaysLoadedNames: LoadedTools? = nil,
        initialToolSpecs: [Tool]? = nil,
        sessionFingerprint: String? = nil,
        frozenManifest: String? = nil,
        frozenSoul: String? = nil,
        frozenUserPrefixes: [String: String] = [:],
        delegationWorkspaceMode: DelegationWorkspaceMode? = nil
    ) {
        self.loadedToolNames = loadedToolNames
        self.initialAlwaysLoadedNames = initialAlwaysLoadedNames
        self.initialToolSpecs = initialToolSpecs
        self.sessionFingerprint = sessionFingerprint
        self.frozenManifest = frozenManifest
        self.frozenSoul = frozenSoul
        self.frozenUserPrefixes = frozenUserPrefixes
        self.delegationWorkspaceMode = delegationWorkspaceMode
    }

    /// Canonical fingerprint string for a (mode, toolSelectionMode, agent)
    /// triple. Centralised so the read and write sides cannot drift in shape.
    /// The folder ROOT is part of the identity: folders are per chat
    /// session now, and switching this chat's folder (or restoring a
    /// session against a different root) must invalidate cached tool
    /// state — the composed folder sections and git-tool availability
    /// both depend on which root is mounted, and a stale entry from the
    /// old root would silently keep composing against it.
    ///
    /// The AGENT is part of the identity too: the baseline schema is
    /// per-agent (`SystemPromptComposer.resolveTools` strips the configure
    /// trio from every custom agent and grants it only to the Default
    /// agent), so the first-turn always-loaded snapshot is only valid for
    /// the agent that produced it. Before the agent joined the fingerprint
    /// a chat started under a custom agent and switched to the
    /// Orchestrator chip kept the custom agent's frozen names: the
    /// Orchestrator addendum told the model to ALWAYS call `osaurus_help`
    /// while the frozen filter kept `osaurus_help` out of the schema — and
    /// the scope refused every call with `tool_not_found`. `agentId` is
    /// optional only for legacy callers / tests that reason about the mode
    /// components alone; every live surface passes it.
    ///
    /// `orchestratorConfig` (Default agent only) carries the Orchestrator's
    /// configuration generation, the workflow-routing setting, and the latest
    /// configuration-history sequence, so a reloaded `default-agent.json`, a
    /// routing flip, or any recorded configuration change re-freezes the schema.
    ///
    /// The host-folder component also carries the effective code-only
    /// classification (`+code`): the lean surface defers tools that only the
    /// frozen baseline re-adds, so a Refresh that turns a code-only folder
    /// into a mixed one (or back) must re-freeze once instead of keeping the
    /// turn-1 surface. `forceCodeOnly` is the agent's Code Mode or the
    /// session-sticky delegated `mode: "code"`, so a forced worker does not
    /// re-freeze when its own scaffold makes the folder look like code, and
    /// flipping Code Mode re-freezes once. Code Mode sandbox runs carry
    /// `+code` too, since they defer the web tools.
    static func fingerprint(
        executionMode: ExecutionMode,
        toolMode: ToolSelectionMode,
        agentId: UUID? = nil,
        orchestratorConfig: String? = nil,
        forceCodeOnly: Bool = false
    ) -> String {
        let modeTag: String
        switch executionMode {
        case .hostFolder(let context):
            let codeOnly = context.isCodeOnlyWorkspace || forceCodeOnly
            modeTag = "host@\(folderIdentity(context))" + (codeOnly ? "+code" : "")
        case .sandbox:
            modeTag = "sandbox" + (forceCodeOnly && toolMode != .manual ? "+code" : "")
        case .none: modeTag = "none"
        }
        var fingerprint = "\(modeTag)/\(toolMode.rawValue)"
        if let agentId {
            fingerprint += "/\(agentComponentPrefix)\(agentId.uuidString)"
        }
        if let orchestratorConfig {
            fingerprint += "/\(orchestratorConfig)"
        }
        return fingerprint
    }

    @MainActor
    static func orchestratorConfigComponent() -> String {
        "cfg:\(DefaultAgentConfigurationStore.generation)"
            + "/ver:\(ConfigHistoryRecorder.latestSequence.map(String.init) ?? "-")"
    }

    /// Marker that introduces the agent component of a fingerprint. Kept
    /// distinct from the mode/toolMode components so the store can tell an
    /// agent switch apart from a mode flip (the two invalidate differently:
    /// a mode flip carries mode-independent dynamic loads across, an agent
    /// switch must not — the new agent may never have been granted them).
    static let agentComponentPrefix = "agent:"

    /// The agent component of a fingerprint produced by `fingerprint(...)`,
    /// or nil for a legacy fingerprint that carries none.
    static func agentComponent(of fingerprint: String) -> String? {
        fingerprint.split(separator: "/")
            .first { $0.hasPrefix(agentComponentPrefix) }
            .map(String.init)
    }

    /// Stable, non-sensitive identity for a mounted folder: a short hash of
    /// the standardized root path (the raw path never enters logs that print
    /// fingerprints).
    private static func folderIdentity(_ context: FolderContext) -> String {
        let path = context.rootPath.standardizedFileURL.path
        // FNV-1a rather than `Hasher` — Swift's Hasher is randomly seeded
        // per process, and this identity must be stable across composes.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x1_0000_01b3
        }
        return String(format: "%016llx", hash)
    }
}
