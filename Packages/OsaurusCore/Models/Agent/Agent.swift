//
//  Agent.swift
//  osaurus
//
//  Defines an Agent - a customizable assistant configuration with its own
//  system prompt, tools, theme, and generation settings.
//

import Foundation

/// A quick action prompt template shown in the empty state
public struct AgentQuickAction: Codable, Identifiable, Sendable, Equatable {
    public let id: UUID
    public var icon: String
    public var text: String
    public var prompt: String
    /// Optional identifier of the bundle or template that installed this action.
    /// `nil` means the action is user-owned and must be preserved across template
    /// or bundle re-imports.
    public var source: String?

    public init(id: UUID = UUID(), icon: String, text: String, prompt: String, source: String? = nil) {
        self.id = id
        self.icon = icon
        self.text = text
        self.prompt = prompt
        self.source = source
    }

    /// Whether `other` has the same label and prompt, ignoring case and
    /// surrounding whitespace. Icons, ids, and sources don't count.
    func duplicates(_ other: AgentQuickAction) -> Bool {
        func key(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return key(text) == key(other.text) && key(prompt) == key(other.prompt)
    }

    /// `existing` unchanged (order and ids kept), followed by each of
    /// `incoming` it doesn't already have. `nil` existing (the built-in
    /// defaults) has no entries of its own.
    public static func appending(_ incoming: [AgentQuickAction], to existing: [AgentQuickAction]?) -> [AgentQuickAction] {
        var merged = existing ?? []
        for action in incoming where !merged.contains(where: { $0.duplicates(action) }) {
            merged.append(action)
        }
        return merged
    }

    /// Merge starters from a template or bundle import (`source`) into an agent's
    /// existing starters without wiping user-owned entries.
    ///
    /// - Entries whose `source != source` (including all user-owned entries where
    ///   `source == nil` and legacy entries decoded without a source) stay in
    ///   their original order with their original ids.
    /// - Entries previously installed by the same `source` are replaced by
    ///   `incoming` (stamped with `source`), skipping any incoming entry that
    ///   duplicates a preserved entry.
    public static func mergingImported(
        _ incoming: [AgentQuickAction],
        from source: String,
        into existing: [AgentQuickAction]?
    ) -> [AgentQuickAction] {
        let stamped = incoming.map { action -> AgentQuickAction in
            var copy = action
            copy.source = source
            return copy
        }
        guard let existing else {
            var deduplicated: [AgentQuickAction] = []
            for action in stamped where !deduplicated.contains(where: { $0.duplicates(action) }) {
                deduplicated.append(action)
            }
            return deduplicated
        }
        var preserved = existing.filter { $0.source != source }
        for action in stamped where !preserved.contains(where: { $0.duplicates(action) }) {
            preserved.append(action)
        }
        return preserved
    }

    /// Built-in chat quick actions. Localized at access time: defaults only
    /// appear in the UI as a read-only fallback when an agent has
    /// `chatQuickActions == nil`; they are never persisted unless the user
    /// explicitly customizes them.
    ///
    /// Built once and reused. This used to mint a fresh `UUID` per element on
    /// every access, and the chat empty state feeds it straight into a
    /// `ForEach` keyed on `id` — so every render gave every pill a new
    /// identity, tearing down and rebuilding each button (fresh `@State`) and
    /// re-measuring the whole wrapping layout. Stable ids make the diff a
    /// no-op, which is also what the original `static let` gave consumers.
    public static var defaultChatQuickActions: [AgentQuickAction] {
        QuickActionDefaults.shared.chat
    }

    fileprivate static func buildDefaultChatQuickActions() -> [AgentQuickAction] {
        [
            AgentQuickAction(icon: "lightbulb", text: L("Explain a concept"), prompt: L("Explain ")),
            AgentQuickAction(icon: "doc.text", text: L("Summarize text"), prompt: L("Summarize the following: ")),
            AgentQuickAction(
                icon: "chevron.left.forwardslash.chevron.right",
                text: L("Write code"),
                prompt: L("Write code that ")
            ),
            AgentQuickAction(icon: "pencil.line", text: L("Help me write"), prompt: L("Help me write ")),
        ]
    }

    /// Setup-oriented quick actions for the built-in Osaurus configuration
    /// agent (`Agent.defaultId`). These nudge the user toward the two flows
    /// unique to this agent — configuring Osaurus and asking how it works —
    /// instead of the generic chat prompts. Built once and reused, for the
    /// same identity-stability reason as `defaultChatQuickActions`.
    public static var defaultConfigurationQuickActions: [AgentQuickAction] {
        QuickActionDefaults.shared.configuration
    }

    /// The Architect's starting points: common workflows to build, and an
    /// open-ended one. Each prompt is a brief the user finishes.
    public static var architectQuickActions: [AgentQuickAction] {
        QuickActionDefaults.shared.architect
    }

    /// Starting points for an Architect chat that edits a saved workflow.
    /// Fixed ids keep the empty state's pills stable across renders.
    public static func architectEditQuickActions(workflowName name: String) -> [AgentQuickAction] {
        let ids = [
            "A7C1E7D0-0000-4000-8000-000000000001", "A7C1E7D0-0000-4000-8000-000000000002",
            "A7C1E7D0-0000-4000-8000-000000000003", "A7C1E7D0-0000-4000-8000-000000000004",
        ].compactMap(UUID.init(uuidString:))
        return [
            AgentQuickAction(
                id: ids[0], icon: "list.bullet.rectangle", text: L("Change what it asks for"),
                prompt: L("In \(name), change the form so it asks for ")),
            AgentQuickAction(
                id: ids[1], icon: "doc.text", text: L("Change what it gives back"),
                prompt: L("In \(name), change the result so it ")),
            AgentQuickAction(
                id: ids[2], icon: "cpu", text: L("Run it on another model"),
                prompt: L("In \(name), run the steps on ")),
            AgentQuickAction(
                id: ids[3], icon: "wand.and.stars", text: L("Something else…"),
                prompt: L("In \(name), ")),
        ]
    }

    fileprivate static func buildArchitectQuickActions() -> [AgentQuickAction] {
        [
            AgentQuickAction(
                icon: "text.bubble",
                text: L("Turn a brief into social posts"),
                prompt: L("Build a workflow that turns a short brief into social media posts for ")
            ),
            AgentQuickAction(
                icon: "checklist",
                text: L("Meeting notes to action items"),
                prompt: L("Build a workflow that turns meeting notes into a summary and action items with owners.")
            ),
            AgentQuickAction(
                icon: "envelope",
                text: L("Draft replies to emails"),
                prompt: L("Build a workflow that drafts a reply to an email I paste in, in my tone.")
            ),
            AgentQuickAction(
                icon: "wand.and.stars",
                text: L("Something else…"),
                prompt: L("Build a workflow that ")
            ),
        ]
    }

    fileprivate static func buildDefaultConfigurationQuickActions() -> [AgentQuickAction] {
        [
            AgentQuickAction(
                icon: "questionmark.circle",
                text: L("What can Osaurus do?"),
                prompt: L("What can Osaurus do? Give me a quick tour of its features.")
            ),
            AgentQuickAction(
                icon: "checklist",
                text: L("What's configured?"),
                prompt: L("What's currently configured in Osaurus?")
            ),
            AgentQuickAction(
                icon: "arrow.down.circle",
                text: L("Download a model"),
                prompt: L("Help me download a local model.")
            ),
            AgentQuickAction(
                icon: "cloud",
                text: L("Add a provider"),
                prompt: L("Help me add a cloud AI provider.")
            ),
            AgentQuickAction(
                icon: "person.2",
                text: L("Create an agent"),
                prompt: L("Help me create a new agent.")
            ),
            AgentQuickAction(
                icon: "point.3.connected.trianglepath.dotted",
                text: L("Delegate a task"),
                prompt: L("Delegate a task to one of my agents.")
            ),
        ]
    }

}

/// Short-lived cache for avatar-file existence probes.
///
/// The probe is a `stat` issued from SwiftUI body getters, once per row per
/// render. Entries expire after `ttl` so a file appearing or vanishing behind
/// the app's back is picked up without any explicit signal, and
/// `invalidateAll()` clears them immediately when the agent list changes —
/// the path by which avatars are actually added and removed.
public final class AvatarExistenceCache: @unchecked Sendable {
    public static let shared = AvatarExistenceCache()

    private let lock = NSLock()
    private var entries: [String: (exists: Bool, checkedAt: Date)] = [:]
    private let ttl: TimeInterval = 10

    private init() {}

    func exists(atPath path: String) -> Bool {
        let now = Date()
        lock.lock()
        if let entry = entries[path], now.timeIntervalSince(entry.checkedAt) < ttl {
            lock.unlock()
            return entry.exists
        }
        lock.unlock()

        let result = FileManager.default.fileExists(atPath: path)
        lock.lock()
        entries[path] = (result, now)
        lock.unlock()
        return result
    }

    /// Drop every entry. Called when the agent list changes.
    public func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Holds the built-in quick-action defaults so their element ids stay stable
/// for the lifetime of the process.
///
/// Identity stability is the point: the chat empty state renders these through
/// a `ForEach` keyed on `id`, so regenerating ids per access made SwiftUI
/// rebuild and re-measure every suggestion pill on every render. The localized
/// text is rebuilt only when the user changes system locale, which is the only
/// thing that can change it.
private final class QuickActionDefaults: @unchecked Sendable {
    static let shared = QuickActionDefaults()

    private let lock = NSLock()
    private var cachedChat: [AgentQuickAction]?
    private var cachedConfiguration: [AgentQuickAction]?
    private var cachedArchitect: [AgentQuickAction]?

    private init() {
        NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.cachedChat = nil
            self.cachedConfiguration = nil
            self.cachedArchitect = nil
            self.lock.unlock()
        }
    }

    var chat: [AgentQuickAction] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedChat { return cachedChat }
        let built = AgentQuickAction.buildDefaultChatQuickActions()
        cachedChat = built
        return built
    }

    var configuration: [AgentQuickAction] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedConfiguration { return cachedConfiguration }
        let built = AgentQuickAction.buildDefaultConfigurationQuickActions()
        cachedConfiguration = built
        return built
    }

    var architect: [AgentQuickAction] {
        lock.lock()
        defer { lock.unlock() }
        if let cachedArchitect { return cachedArchitect }
        let built = AgentQuickAction.buildArchitectQuickActions()
        cachedArchitect = built
        return built
    }
}

/// Controls whether tools are selected automatically via RAG or manually by the user
public enum ToolSelectionMode: String, Codable, Sendable {
    case auto
    case manual
}

/// A customizable assistant agent for ChatView
public struct Agent: Codable, Identifiable, Sendable, Equatable {
    /// Unique identifier for the agent
    public let id: UUID
    /// Display name of the agent
    public var name: String
    /// Brief, optional, user-authored description of what this agent does.
    public var description: String
    /// Routing summary generated in the background from `systemPrompt` when
    /// `description` is blank. Never shown as the user's own text; see
    /// `AgentDescriptionBackfill`.
    public var generatedDescription: String?
    /// `AgentDescriptionPolicy.promptHash` of the system prompt that
    /// `generatedDescription` was produced from, so a prompt edit invalidates it.
    public var generatedDescriptionPromptHash: String?
    /// What the orchestrator and every agent picker see: the user's text when
    /// present, otherwise the background-generated summary, otherwise "".
    public var routingDescription: String {
        let manual = AgentDescriptionPolicy.normalized(description)
        if !manual.isEmpty { return manual }
        return AgentDescriptionPolicy.normalized(generatedDescription ?? "")
    }
    /// System prompt prepended to all chat sessions with this agent
    public var systemPrompt: String
    /// The model set in the agent's configuration. Every chat with a custom
    /// agent runs on it: the chat picker is a fixed chip and a missing model
    /// fails the turn instead of falling back. Nil leaves the model to each
    /// chat. Read through `AgentManager.lockedModel(for:)`.
    public var defaultModel: String?
    /// Stored beside a set model as `true`, so an older Osaurus keeps the
    /// lock too. A record with a model and without this is from a build
    /// where every chat pick overwrote `defaultModel`; `AgentStore` moves
    /// that pick to `lastUsedModel`. Never decides anything itself.
    public var modelLocked: Bool?
    /// The last model picked in a chat with an agent that has none set. New
    /// chats open on it, and it never locks anything.
    public var lastUsedModel: String?
    /// Optional temperature override
    public var temperature: Float?
    /// Optional max tokens override
    public var maxTokens: Int?

    /// Optional advanced generation defaults for this custom agent.
    public var generationSettings: AgentGenerationSettings?
    /// Per-agent chat quick actions (the Action Bar). nil = use defaults,
    /// non-empty = custom list. Empty is how builds before
    /// `chatQuickActionsHidden` stored a hidden bar. Read through
    /// `actionBarQuickActions(defaults:)`.
    public var chatQuickActions: [AgentQuickAction]?
    /// The Action Bar is switched off. Hiding keeps `chatQuickActions`, so
    /// switching it back on restores the agent's own list.
    public var chatQuickActionsHidden: Bool?
    /// User-authored override for the chat empty-state greeting line.
    /// `nil` (or empty after trim) renders the existing time-of-day
    /// default ("Good morning" / "Hello"). Only applied when generative
    /// greetings resolve to OFF for this agent — when AI is generating,
    /// the produced greeting wins.
    public var chatGreeting: String?
    /// User-authored override for the chat empty-state subtitle.
    /// `nil` (or empty after trim) renders the localized default
    /// ("How can I help you today?"). Same gating as `chatGreeting`.
    public var chatSubtitle: String?
    /// Whether this is a built-in agent (cannot be deleted)
    public let isBuiltIn: Bool
    /// When the agent was created
    public let createdAt: Date
    /// When the agent was last modified
    public var updatedAt: Date
    /// Derivation index for the agent's cryptographic identity (nil = no address yet)
    public var agentIndex: UInt32?
    /// Derived cryptographic address for this agent (nil = no address yet)
    public var agentAddress: String?
    /// Device scope the address was minted under (the minting device's
    /// `DeviceKey` ID). Selects the device-scoped v2 derivation so agents on
    /// different devices that share one master get disjoint addresses.
    /// `nil` = legacy v1 (master-global) derivation; every agent created
    /// before device scoping decodes as v1 and keeps its address.
    public var agentDeviceScope: String?
    /// Controls the agent's ability to run arbitrary commands in the sandbox.
    /// `nil` is an unconfigured custom agent and resolves default-on when a
    /// sandbox backend is available; `enabled: false` is an explicit opt-out.
    /// The built-in Default agent is always hard-off at effective resolution.
    public var autonomousExec: AutonomousExecConfig?
    /// Claude Code options, consulted when `runtime` is a Claude Code harness.
    /// Nil = defaults (agent mode, read-only tools).
    public var claudeCode: ClaudeCodeAgentConfig?
    /// Which loop runs this agent's chats. Nil = Osaurus's built-in loop.
    public var runtime: AgentRuntime?
    /// What happens when a teammate, invite-link peer or another person's
    /// agent driving this shared agent reaches an `.ask` tool. Nil = deny
    /// (the caller cannot answer the card); Ask Me parks the run for the
    /// owner (`OwnerApprovalService`).
    public var sharedToolApproval: SharedToolApprovalPolicy?
    /// Per-agent plugin instruction overrides keyed by plugin ID
    public var pluginInstructions: [String: String]?
    /// Controls whether tools are selected automatically (RAG preflight) or manually by the user
    public var toolSelectionMode: ToolSelectionMode?
    /// Tool names explicitly selected by the user when toolSelectionMode is .manual
    public var manualToolNames: [String]?
    /// Skills this agent may see and load, by name (matched like
    /// `SkillManager.skills(named:)`: display name or slug). `nil` means
    /// every skill, which is what agents created before the allow-list get.
    public var skillNames: [String]?
    /// Whether this agent may use tools / preflight context. Default true.
    /// Positive polarity (matches `AgentSettings.*Enabled`); the legacy
    /// negative `disableTools` key is read on decode for back-compat.
    public var toolsEnabled: Bool
    /// Whether memory is injected into prompts and recorded for this agent.
    /// Default true. Legacy negative `disableMemory` key read on decode.
    public var memoryEnabled: Bool
    /// Optional mascot avatar identifier. nil falls back
    /// to the agent name's first letter monogram in the UI
    public var avatar: String?
    /// Filename of a user-supplied custom avatar image, stored under
    /// `OsaurusPaths.agents()/avatars/`. When set, takes precedence over
    /// `avatar` in the avatar UI. nil = no custom image.
    public var customAvatarFilename: String?
    /// auto-speak assistant turns after streaming. overrides per-chat toggle.
    public var autoSpeak: Bool?
    /// per-agent voice override for the active TTS engine. nil = use global voice.
    public var ttsVoice: String?
    /// Opt-in feature settings (Agent DB + self-scheduling). Agents created before
    /// the feature shipped decode with `.defaultDisabled`, leaving the surface dormant.
    public var settings: AgentSettings
    /// User-defined position. `nil` falls to the end, sorted alphabetically.
    public var order: Int?
    /// Security-scoped bookmark (created on this machine) for the agent's
    /// working folder — the ONE host folder this agent works inside. Sticky:
    /// the composer folder chip and the agent editor both write it, so it
    /// survives relaunch and follows the agent into
    /// - every fresh chat opened for this agent (a project's own folder
    ///   still wins for chats started inside that project),
    /// - every background dispatch that names no folder of its own
    ///   (schedules/watchers without a folder, self-schedules, delegation,
    ///   channels, `/agents/{id}/dispatch`), and
    /// - authenticated remote agent runs (Secure Channel, agent-scoped),
    ///   which get host file tools (`file_read`/`file_write`/`file_edit`)
    ///   confined to this folder — shell/git stay denied.
    /// `nil` means no working folder: chats start folder-less and remote runs
    /// fall back to sandbox-only tools. The bookmark is machine-local (it
    /// lives on the agent's own host); a paired caller never sees it.
    /// Persisted JSON key is `workingFolderBookmark`; the pre-rename
    /// `hostWorkspaceBookmark` key is still decoded (see `init(from:)`).
    public var workingFolderBookmark: Data?
    /// Human-readable path of `workingFolderBookmark` for display. Advisory
    /// only — the bookmark is the source of truth for access; this can go
    /// stale if the folder is moved/renamed. It is also the plain-path
    /// fallback when the bookmark no longer resolves (the app is not
    /// App-Sandboxed, so a readable path works without a scope).
    public var workingFolderPath: String?
    /// Name of the agent template this agent was created from (Use
    /// Template, or an orchestrator apply based on a template). Display
    /// provenance only; the template may have been renamed or deleted since.
    /// Carried over by Duplicate.
    public var sourceTemplateName: String?
    /// Id of that template, so Save as Template on this agent saves a new
    /// version of the same template instead of a fork.
    public var sourceTemplateID: UUID?
    /// Set on agents a Claude plugin installed (`agents/*.md` without a
    /// schedule), so updating or uninstalling the plugin replaces or
    /// removes them.
    public var pluginId: String?

    public init(
        id: UUID = UUID(),
        name: String,
        description: String = "",
        generatedDescription: String? = nil,
        generatedDescriptionPromptHash: String? = nil,
        systemPrompt: String = "",
        defaultModel: String? = nil,
        modelLocked: Bool? = nil,
        lastUsedModel: String? = nil,
        temperature: Float? = nil,
        maxTokens: Int? = nil,
        generationSettings: AgentGenerationSettings? = nil,
        chatQuickActions: [AgentQuickAction]? = nil,
        chatQuickActionsHidden: Bool? = nil,
        chatGreeting: String? = nil,
        chatSubtitle: String? = nil,
        isBuiltIn: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        agentIndex: UInt32? = nil,
        agentAddress: String? = nil,
        agentDeviceScope: String? = nil,
        autonomousExec: AutonomousExecConfig? = nil,
        claudeCode: ClaudeCodeAgentConfig? = nil,
        runtime: AgentRuntime? = nil,
        sharedToolApproval: SharedToolApprovalPolicy? = nil,
        pluginInstructions: [String: String]? = nil,
        toolSelectionMode: ToolSelectionMode? = nil,
        manualToolNames: [String]? = nil,
        skillNames: [String]? = nil,
        toolsEnabled: Bool = true,
        memoryEnabled: Bool = true,
        avatar: String? = nil,
        customAvatarFilename: String? = nil,
        autoSpeak: Bool? = nil,
        ttsVoice: String? = nil,
        settings: AgentSettings = .defaultDisabled,
        order: Int? = nil,
        workingFolderBookmark: Data? = nil,
        workingFolderPath: String? = nil,
        sourceTemplateName: String? = nil,
        sourceTemplateID: UUID? = nil,
        pluginId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.generatedDescription = generatedDescription
        self.generatedDescriptionPromptHash = generatedDescriptionPromptHash
        self.systemPrompt = systemPrompt
        self.defaultModel = defaultModel
        self.modelLocked = modelLocked
        self.lastUsedModel = lastUsedModel
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.generationSettings = generationSettings
        self.chatQuickActions = chatQuickActions
        self.chatQuickActionsHidden = chatQuickActionsHidden
        self.chatGreeting = chatGreeting
        self.chatSubtitle = chatSubtitle
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.agentIndex = agentIndex
        self.agentAddress = agentAddress
        self.agentDeviceScope = agentDeviceScope
        self.autonomousExec = autonomousExec
        self.claudeCode = claudeCode
        self.runtime = runtime
        self.sharedToolApproval = sharedToolApproval
        self.pluginInstructions = pluginInstructions
        self.toolSelectionMode = toolSelectionMode
        self.manualToolNames = manualToolNames
        self.skillNames = skillNames
        self.toolsEnabled = toolsEnabled
        self.memoryEnabled = memoryEnabled
        self.avatar = avatar
        self.customAvatarFilename = customAvatarFilename
        self.autoSpeak = autoSpeak
        self.ttsVoice = ttsVoice
        self.settings = settings
        self.order = order
        self.workingFolderBookmark = workingFolderBookmark
        self.workingFolderPath = workingFolderPath
        self.sourceTemplateName = sourceTemplateName
        self.sourceTemplateID = sourceTemplateID
        self.pluginId = pluginId
    }

    // MARK: - Action Bar

    /// The Action Bar is switched off, by the flag or by a list saved empty
    /// before the flag existed.
    public var isActionBarHidden: Bool {
        chatQuickActionsHidden == true || chatQuickActions?.isEmpty == true
    }

    /// The agent's own Action Bar entries; nil while it shows the defaults.
    public var ownQuickActions: [AgentQuickAction]? {
        guard let chatQuickActions, !chatQuickActions.isEmpty else { return nil }
        return chatQuickActions
    }

    /// What the Action Bar shows: nothing when hidden, else the agent's own
    /// list, else `defaults`.
    public func actionBarQuickActions(defaults: [AgentQuickAction]) -> [AgentQuickAction] {
        isActionBarHidden ? [] : (chatQuickActions ?? defaults)
    }

    /// Adds `incoming` after the agent's own actions, skipping any it
    /// already has. Never removes, reorders, or changes an existing one, and
    /// keeps a hidden bar hidden. Returns how many were added.
    @discardableResult
    public mutating func appendQuickActions(_ incoming: [AgentQuickAction]) -> Int {
        let hidden = isActionBarHidden
        let before = ownQuickActions
        let merged = AgentQuickAction.appending(incoming, to: before)
        let added = merged.count - (before?.count ?? 0)
        guard added > 0 else { return 0 }
        chatQuickActions = merged
        if hidden { chatQuickActionsHidden = true }
        return added
    }

    // MARK: - Cryptographic identity

    /// Where this agent's child key sits under the master, or `nil` when the
    /// agent has no derived identity yet. Every derivation / signing site
    /// must use this (via `AgentKey.derive(masterKey:path:)`) so legacy v1
    /// and device-scoped v2 agents both re-derive the key their persisted
    /// `agentAddress` was minted from.
    public var agentKeyPath: AgentKeyPath? {
        guard let agentIndex else { return nil }
        return AgentKeyPath(index: agentIndex, deviceScope: agentDeviceScope)
    }

    // MARK: - Custom avatar resolution

    /// Absolute URL of the custom avatar image, if one is set and the file
    /// exists on disk. Returns nil when no custom avatar is configured or
    /// the file has been removed out from under us.
    ///
    /// Read from SwiftUI body getters — once per chat tab, sidebar row and
    /// picker entry, on every render — and the existence probe is a `stat`.
    /// On a slow or networked models volume that per-row syscall was enough to
    /// trip the hang watchdog, so the answer is cached. `AvatarExistenceCache`
    /// holds it briefly and is cleared whenever the agent list changes, which
    /// is when an avatar is added or removed, so a newly set avatar still
    /// appears immediately.
    ///
    /// The filename component is appended with `isDirectory: false`. Without
    /// it, Foundation probes the filesystem (`getattrlist`) on every call to
    /// decide whether to add a trailing slash — an uncached, blocking syscall
    /// that bypassed `AvatarExistenceCache` and hung the main thread.
    public var customAvatarURL: URL? {
        guard let name = customAvatarFilename, !name.isEmpty else { return nil }
        let url = OsaurusPaths.agents()
            .appendingPathComponent("avatars", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
        return AvatarExistenceCache.shared.exists(atPath: url.path) ? url : nil
    }

    // MARK: - Localized Display Helpers

    /// Display name for UI rendering. Built-in agents (currently only the
    /// Default agent) resolve their English `name` through the localization
    /// catalog so the sidebar, pickers, menus, etc. render in the user's
    /// language. User-created agents always render their stored name verbatim.
    /// Read from SwiftUI body getters once per tab, row and picker entry, so
    /// the catalog lookup is memoized. Built-in names are a fixed set, which
    /// is what makes caching them safe.
    public var displayName: String {
        isBuiltIn ? LCached(name) : name
    }

    /// Display purpose without turning a generated summary into authored text.
    /// Built-in authored descriptions follow the same localization as `displayName`.
    public var displayDescription: String {
        if AgentDescriptionPolicy.normalized(description).isEmpty { return routingDescription }
        return isBuiltIn ? LCached(description) : description
    }

    // MARK: - Built-in Agents

    /// Well-known UUID for the default Osaurus agent
    public static let defaultId = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Check whether an agent ID string refers to the default (built-in) agent.
    /// The default agent is in-memory only and is never persisted as an
    /// `Agent.json`; its user-editable settings live in
    /// `DefaultAgentConfiguration` (Settings → Chat).
    public static func isDefaultAgentId(_ id: String) -> Bool {
        id == defaultId.uuidString
    }

    /// Custom display name for the built-in Orchestrator agent, mirrored
    /// from `DefaultAgentConfiguration.displayName` by
    /// `DefaultAgentConfigurationStore` on every load/save. Kept as a
    /// nonisolated static so the value-type `default` accessor can read
    /// it from any context; writes only happen on the main actor
    /// (the store is `@MainActor`), so reads never race a write.
    nonisolated(unsafe) public static var defaultAgentNameOverride: String?
    /// Custom mascot / avatar image for the Orchestrator, mirrored the
    /// same way from `DefaultAgentConfiguration`.
    nonisolated(unsafe) public static var defaultAgentAvatarOverride: String?
    nonisolated(unsafe) public static var defaultAgentCustomAvatarFilename: String?

    /// Stock mascots for the built-ins, used when no override is set.
    public static let defaultAgentStockAvatar = "green"
    public static let architectStockAvatar = "blue"

    /// The default agent — the built-in Orchestrator that configures
    /// Osaurus and delegates work. Renders as "Osaurus" with the green
    /// dino unless the user set a custom name or avatar in Settings →
    /// Orchestrator.
    public static var `default`: Agent {
        Agent(
            id: defaultId,
            name: defaultAgentNameOverride ?? "Osaurus",
            description: L("Configures Osaurus settings and manages agents. Use for app setup; general tasks can stay in the current chat."),
            systemPrompt: "",
            defaultModel: nil,
            temperature: nil,
            maxTokens: nil,
            isBuiltIn: true,
            createdAt: Date.distantPast,
            updatedAt: Date.distantPast,
            avatar: defaultAgentAvatarOverride ?? defaultAgentStockAvatar,
            customAvatarFilename: defaultAgentCustomAvatarFilename
        )
    }

    /// Well-known UUID for the Architect, the built-in workflow designer.
    public static let architectId = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    /// Custom identity for the Architect, mirrored from
    /// `ArchitectConfiguration` by `ArchitectConfigurationStore`.
    nonisolated(unsafe) public static var architectNameOverride: String?
    nonisolated(unsafe) public static var architectAvatarOverride: String?
    nonisolated(unsafe) public static var architectCustomAvatarFilename: String?

    /// The Architect designs, tests, and saves workflow templates. Its
    /// persona and tools are fixed (`ArchitectSystemPromptBuilder`,
    /// `ToolRegistry.architectAllowedToolNames`); its name, avatar, extra
    /// instructions, and model are settings (`ArchitectConfigurationStore`).
    /// Tools on, memory off, no sandbox, no follow-up suggestions (its turns
    /// end on its own questions and forms, which a suggested reply would
    /// compete with).
    public static var architect: Agent {
        var settings = AgentSettings.defaultDisabled
        settings.followUp.enabled = false
        return Agent(
            id: architectId,
            name: architectNameOverride ?? "Architect",
            description: L("Designs, tests, and saves workflow templates."),
            systemPrompt: "",
            chatQuickActions: AgentQuickAction.architectQuickActions,
            isBuiltIn: true,
            createdAt: Date.distantPast,
            updatedAt: Date.distantPast,
            autonomousExec: AutonomousExecConfig(enabled: false),
            toolSelectionMode: .auto,
            toolsEnabled: true,
            memoryEnabled: false,
            avatar: architectAvatarOverride ?? architectStockAvatar,
            customAvatarFilename: architectCustomAvatarFilename,
            settings: settings
        )
    }

    /// All built-in agents
    public static var builtInAgents: [Agent] {
        [.default, .architect]
    }

    /// Well-known UUID for the Configurator, the hidden built-in that
    /// explains and changes Osaurus's own settings.
    public static let configuratorId = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!

    /// The Configurator. Never in `builtInAgents`, `AgentStore`, a picker,
    /// the sidebar, or an external surface: the Orchestrator reaches it only
    /// through `configurator_handoff`. Its persona and tools are fixed
    /// (`ConfiguratorSystemPromptBuilder`, `ToolRegistry.configuratorAllowedToolNames`);
    /// extra instructions, model, and temperature are settings
    /// (`ConfiguratorConfigurationStore`).
    public static var configurator: Agent {
        Agent(
            id: configuratorId,
            name: "Configurator",
            description: "Explains and changes Osaurus settings.",
            systemPrompt: "",
            isBuiltIn: true,
            createdAt: Date.distantPast,
            updatedAt: Date.distantPast,
            autonomousExec: AutonomousExecConfig(enabled: false),
            toolSelectionMode: .auto,
            toolsEnabled: true,
            memoryEnabled: false,
            avatar: defaultAgentStockAvatar,
            settings: .defaultDisabled
        )
    }

    /// Well-known UUID for the Onboarding agent, the hidden built-in that
    /// owns the first-run walkthrough inside the Orchestrator's chat. It has
    /// no settings and runs on the Orchestrator's model.
    public static let onboardingId = UUID(uuidString: "00000000-0000-0000-0000-000000000008")!

    /// Built-in agents that only run behind a handoff, a wrapper workflow,
    /// or the first-run walkthrough. They have no chat of their own and
    /// never appear in agent lists.
    /// Stored once: the sidebar checks every chat against this set on each
    /// render, so rebuilding it per call stalled the main thread.
    public static let hiddenBuiltInAgentIds: Set<UUID> =
        Set([configuratorId, onboardingId]).union(BuiltInWorker.allCases.map(\.agentId))

    public static func isHiddenBuiltIn(_ id: UUID?) -> Bool {
        guard let id else { return false }
        return hiddenBuiltInAgentIds.contains(id)
    }
}

// MARK: - Decodable Migration

extension Agent {
    /// Legacy negative-polarity keys read for back-compat when the new
    /// positive `toolsEnabled` / `memoryEnabled` keys are absent.
    private enum LegacyCodingKeys: String, CodingKey {
        case disableTools
        case disableMemory
        /// Pre-rename keys for `workingFolderBookmark` / `workingFolderPath`.
        /// Read when the new keys are absent so an agent's folder grant
        /// survives the rename; never written (re-save emits the new keys).
        case hostWorkspaceBookmark
        case hostWorkspacePath
    }

    /// Custom decoder that provides default values for fields added after the initial release,
    /// ensuring older persisted JSON files remain loadable.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        generatedDescription = try c.decodeIfPresent(String.self, forKey: .generatedDescription)
        generatedDescriptionPromptHash = try c.decodeIfPresent(
            String.self, forKey: .generatedDescriptionPromptHash)
        systemPrompt = try c.decode(String.self, forKey: .systemPrompt)
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel)
        modelLocked = try c.decodeIfPresent(Bool.self, forKey: .modelLocked)
        lastUsedModel = try c.decodeIfPresent(String.self, forKey: .lastUsedModel)
        temperature = try c.decodeIfPresent(Float.self, forKey: .temperature)
        maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
        generationSettings = try c.decodeIfPresent(AgentGenerationSettings.self, forKey: .generationSettings)
        chatQuickActions = try c.decodeIfPresent([AgentQuickAction].self, forKey: .chatQuickActions)
        chatQuickActionsHidden = try c.decodeIfPresent(Bool.self, forKey: .chatQuickActionsHidden)
        chatGreeting = try c.decodeIfPresent(String.self, forKey: .chatGreeting)
        chatSubtitle = try c.decodeIfPresent(String.self, forKey: .chatSubtitle)
        isBuiltIn = try c.decode(Bool.self, forKey: .isBuiltIn)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        agentIndex = try c.decodeIfPresent(UInt32.self, forKey: .agentIndex)
        agentAddress = try c.decodeIfPresent(String.self, forKey: .agentAddress)
        // Added with device-scoped (v2) derivation; absent for every agent
        // minted before it, which is exactly the legacy v1 signal.
        agentDeviceScope = try c.decodeIfPresent(String.self, forKey: .agentDeviceScope)
        autonomousExec = try c.decodeIfPresent(AutonomousExecConfig.self, forKey: .autonomousExec)
        // Added after initial release; absent in older agent JSON.
        claudeCode = try c.decodeIfPresent(ClaudeCodeAgentConfig.self, forKey: .claudeCode)
        runtime = try? c.decodeIfPresent(AgentRuntime.self, forKey: .runtime)
        sharedToolApproval = try? c.decodeIfPresent(SharedToolApprovalPolicy.self, forKey: .sharedToolApproval)
        pluginInstructions = try c.decodeIfPresent([String: String].self, forKey: .pluginInstructions)
        toolSelectionMode = try c.decodeIfPresent(ToolSelectionMode.self, forKey: .toolSelectionMode)
        manualToolNames = try c.decodeIfPresent([String].self, forKey: .manualToolNames)
        // Legacy `manualSkillNames` keys are intentionally ignored; the
        // allow-list uses its own key so those stale lists stay dead.
        skillNames = try c.decodeIfPresent([String].self, forKey: .skillNames)
        // Positive polarity (`toolsEnabled` / `memoryEnabled`, default true).
        // Older agent JSON only has the negative `disableTools` /
        // `disableMemory` keys; read those from a legacy container and
        // invert when the new keys are absent so existing agents migrate
        // losslessly.
        let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
        if let toolsEnabledValue = try c.decodeIfPresent(Bool.self, forKey: .toolsEnabled) {
            toolsEnabled = toolsEnabledValue
        } else {
            toolsEnabled = !(try legacy.decodeIfPresent(Bool.self, forKey: .disableTools) ?? false)
        }
        if let memoryEnabledValue = try c.decodeIfPresent(Bool.self, forKey: .memoryEnabled) {
            memoryEnabled = memoryEnabledValue
        } else {
            memoryEnabled = !(try legacy.decodeIfPresent(Bool.self, forKey: .disableMemory) ?? false)
        }
        avatar = try c.decodeIfPresent(String.self, forKey: .avatar)
        customAvatarFilename = try c.decodeIfPresent(String.self, forKey: .customAvatarFilename)
        autoSpeak = try c.decodeIfPresent(Bool.self, forKey: .autoSpeak)
        ttsVoice = try c.decodeIfPresent(String.self, forKey: .ttsVoice)
        settings = try c.decodeIfPresent(AgentSettings.self, forKey: .settings) ?? .defaultDisabled
        order = try c.decodeIfPresent(Int.self, forKey: .order)
        // Added after initial release; absent in older agent JSON. Renamed
        // from `hostWorkspace*` once the folder became the agent-wide sticky
        // working folder; fall back to the legacy keys so the grant persists
        // across the rename.
        workingFolderBookmark =
            try c.decodeIfPresent(Data.self, forKey: .workingFolderBookmark)
            ?? legacy.decodeIfPresent(Data.self, forKey: .hostWorkspaceBookmark)
        workingFolderPath =
            try c.decodeIfPresent(String.self, forKey: .workingFolderPath)
            ?? legacy.decodeIfPresent(String.self, forKey: .hostWorkspacePath)
        sourceTemplateName = try c.decodeIfPresent(String.self, forKey: .sourceTemplateName)
        sourceTemplateID = try c.decodeIfPresent(UUID.self, forKey: .sourceTemplateID)
        pluginId = try c.decodeIfPresent(String.self, forKey: .pluginId)
    }
}

// MARK: - Claude Code Configuration

/// Per-agent behavior for the Claude Code harness runtime.
///
/// Only consulted when the agent's runtime is a Claude Code harness; agents on
/// the built-in loop or another harness ignore it entirely.
public struct ClaudeCodeAgentConfig: Codable, Sendable, Equatable, Hashable {
    /// Whether Claude Code runs its own agent loop and tools, or is reduced to
    /// a plain text generator.
    ///
    /// Note that `.textOnly` means *no tools at all*, not "Osaurus's tools
    /// instead": `claude -p` only accepts tool definitions over MCP, never as
    /// OpenAI-style schemas, so Osaurus's tools cannot be forwarded to it.
    public var mode: ClaudeCodeMode
    /// Agent mode: auto-approve the file-writing built-ins (`Edit`, `Write`,
    /// `NotebookEdit`). Defaults `false` — a run starts read-only and the user
    /// opts into mutation explicitly.
    public var allowWrites: Bool
    /// Agent mode: auto-approve `Bash`. Defaults `false`. Note this is *not*
    /// the Osaurus sandbox — Claude Code's shell runs unconfined on the host
    /// under the user's own account.
    public var allowShell: Bool
    /// Agent mode: attach the Osaurus tools this agent's own settings allow
    /// (`HarnessToolSurface`) over MCP. Defaults `true`; they only work while
    /// the Osaurus server is up.
    public var osaurusTools: Bool
    /// Nested under `osaurusTools`: also expose the Osaurus tools that
    /// *change* configuration (agents, providers, models, plugins). Defaults
    /// `false`, so the grant starts read-only like every other switch here.
    public var allowOsaurusConfigWrites: Bool
    /// `--model` value: an alias (`sonnet`, `opus`, `fable`, `haiku`) or a
    /// full model id. Nil = `sonnet`.
    public var model: String?
    /// `--effort` value (`ClaudeCodeEffort`). Nil = the CLI's per-model default.
    public var effort: String?

    public init(
        mode: ClaudeCodeMode = .agent,
        allowWrites: Bool = false,
        allowShell: Bool = false,
        osaurusTools: Bool = true,
        allowOsaurusConfigWrites: Bool = false,
        model: String? = nil,
        effort: String? = nil
    ) {
        self.mode = mode
        self.allowWrites = allowWrites
        self.allowShell = allowShell
        self.osaurusTools = osaurusTools
        self.allowOsaurusConfigWrites = allowOsaurusConfigWrites
        self.model = model
        self.effort = effort
    }

    public static let `default` = ClaudeCodeAgentConfig()

    /// The `--model` value to launch with.
    public var resolvedModel: String {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? ClaudeCodeModel.sonnet.rawValue : trimmed
    }

    /// The `--effort` value to launch with, or nil to leave the CLI default.
    public var resolvedEffort: ClaudeCodeEffort? {
        effort.flatMap { ClaudeCodeEffort(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    private enum CodingKeys: String, CodingKey {
        case mode, allowWrites, allowShell, osaurusTools, allowOsaurusConfigWrites, model, effort
    }

    /// Custom decode so a missing key — or a `mode` written by a future build
    /// that added a case — falls back to the safe defaults instead of failing
    /// the whole agent decode and losing the user's agent.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let decoded = try? c.decodeIfPresent(ClaudeCodeMode.self, forKey: .mode) {
            mode = decoded ?? .agent
        } else {
            mode = .agent
        }
        allowWrites = try c.decodeIfPresent(Bool.self, forKey: .allowWrites) ?? false
        allowShell = try c.decodeIfPresent(Bool.self, forKey: .allowShell) ?? false
        // The older `allowOsaurusTools` key is not read: its `false` meant
        // "no inspect/help", not "no agent tools".
        osaurusTools = try c.decodeIfPresent(Bool.self, forKey: .osaurusTools) ?? true
        allowOsaurusConfigWrites =
            try c.decodeIfPresent(Bool.self, forKey: .allowOsaurusConfigWrites) ?? false
        model = try c.decodeIfPresent(String.self, forKey: .model)
        effort = try? c.decodeIfPresent(String.self, forKey: .effort)
    }
}

// MARK: - Autonomous Exec Configuration

public struct AutonomousExecConfig: Codable, Sendable, Equatable {
    /// Whether the agent's sandbox (autonomous code execution) is on. The
    /// *effective* default is resolved in
    /// `AgentManager.effectiveAutonomousExec`, not by this struct: unconfigured
    /// custom agents default ON on supported hosts, explicit false remains
    /// OFF, and the built-in Default agent is always OFF. This field's own
    /// default below stays `false` as a neutral mutation base.
    public var enabled: Bool
    public var maxCommandsPerTurn: Int
    public var pluginCreate: Bool
    /// Whether the sandbox VM gets outbound network. Defaults `true`
    /// (egress on) so a first-time user's sandbox can fetch packages and
    /// live data without an extra opt-in. Set `false` to cut the network
    /// leg of the agent-as-bridge exfiltration path. Honored at VM boot.
    public var sandboxNetworkEnabled: Bool
    /// Optional egress domain allowlist. When non-empty (and
    /// `sandboxNetworkEnabled` is on), the sandbox boots on a host-only
    /// network and outbound traffic is forced through the host's
    /// filtering proxy — only these exact / `*.wildcard` domains (plus
    /// domains declared by the agent's installed plugins) may connect.
    /// Empty / `nil` keeps today's explicit unrestricted mode. Resolved
    /// at VM boot by `SandboxEgressPolicy.mode`.
    public var sandboxAllowedDomains: [String]?
    /// Whether the agent may run detached background jobs. Gates both
    /// `sandbox_exec(background:true)` and the `sandbox_process` tool
    /// (poll/wait/kill). Defaults `false` to keep the sandbox tool surface
    /// lean — the model isn't shown background affordances it can't reliably
    /// manage. Opt in for dev-server / watcher iteration loops.
    public var backgroundProcessEnabled: Bool
    /// Whether code in the agent's sandbox may call Osaurus back through
    /// the host bridge to run model completions, start agent tasks, or
    /// register plugins (`osaurus-host inference`, `agent dispatch`,
    /// `plugin create`). Defaults `false`: a command, or a prompt it read,
    /// could otherwise spend model time, start unattended tasks, or add
    /// tools without the approval the in-app tool asks for.
    public var hostServicesEnabled: Bool

    public static let `default` = AutonomousExecConfig(
        enabled: false,
        maxCommandsPerTurn: 10,
        pluginCreate: true,
        sandboxNetworkEnabled: true,
        backgroundProcessEnabled: false
    )

    public init(
        enabled: Bool = false,
        maxCommandsPerTurn: Int = 10,
        pluginCreate: Bool = true,
        sandboxNetworkEnabled: Bool = true,
        sandboxAllowedDomains: [String]? = nil,
        backgroundProcessEnabled: Bool = false,
        hostServicesEnabled: Bool = false
    ) {
        self.enabled = enabled
        self.maxCommandsPerTurn = maxCommandsPerTurn
        self.pluginCreate = pluginCreate
        self.sandboxNetworkEnabled = sandboxNetworkEnabled
        self.sandboxAllowedDomains = sandboxAllowedDomains
        self.backgroundProcessEnabled = backgroundProcessEnabled
        self.hostServicesEnabled = hostServicesEnabled
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, maxCommandsPerTurn, pluginCreate
        case sandboxNetworkEnabled
        case sandboxAllowedDomains
        case backgroundProcessEnabled
        case hostServicesEnabled
    }

    // Custom decode so agents persisted before these fields existed keep
    // loading: missing keys fall back to the safe defaults (egress on)
    // rather than failing the whole agent decode. Legacy keys may still be
    // present in older agent JSON (`commandTimeout`, and the combined-mode
    // `allowHostSecretReads` / `allowHostFolderWrites` grants removed with
    // combined mode); keyed decoding ignores them harmlessly.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        maxCommandsPerTurn = try c.decodeIfPresent(Int.self, forKey: .maxCommandsPerTurn) ?? 10
        pluginCreate = try c.decodeIfPresent(Bool.self, forKey: .pluginCreate) ?? true
        sandboxNetworkEnabled = try c.decodeIfPresent(Bool.self, forKey: .sandboxNetworkEnabled) ?? true
        sandboxAllowedDomains = try c.decodeIfPresent([String].self, forKey: .sandboxAllowedDomains)
        backgroundProcessEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .backgroundProcessEnabled) ?? false
        hostServicesEnabled = try c.decodeIfPresent(Bool.self, forKey: .hostServicesEnabled) ?? false
    }
}

// MARK: - Resolved Agent Capabilities

/// The fully-resolved, positive-polarity view of an agent's capability
/// flags after default-agent overrides and the global memory switch are
/// applied. Produced by `AgentManager.effectiveCapabilities(for:)` and
/// consumed by `AgentConfigSnapshot` so every gate reads one struct
/// instead of calling a handful of `effective*` accessors.
public struct AgentCapabilities: Sendable, Equatable {
    /// Canonical tool-facing projection of the shared capability value.
    /// Memory injection and ambient screen capture do not grant tools; changing
    /// either must not discard the session's frozen tool catalog.
    var toolExposureIdentity: Self {
        var identity = self
        identity.memoryEnabled = false
        identity.screenContextEnabled = false
        return identity
    }

    /// Tools / preflight context are available to the model.
    public var toolsEnabled: Bool
    /// Memory is injected into prompts and recorded (per-agent AND global).
    public var memoryEnabled: Bool
    /// Agent DB feature (spec §5.5).
    public var dbEnabled: Bool
    /// `render_chart` tool exposed to the model.
    public var renderChartEnabled: Bool
    /// `speak` (voice output) tool exposed to the model.
    public var speakEnabled: Bool
    /// `search_memory` recall tool exposed to the model. Independent of
    /// `memoryEnabled`, which gates injection + recording.
    public var searchMemoryEnabled: Bool
    /// `web_search` (native search cascade) exposed to the model. Default on;
    /// its dynamic sibling `search_and_extract` shares this gate.
    public var webSearchEnabled: Bool
    /// Self-scheduling tools (`schedule_next_run` / `cancel_next_run` /
    /// `notify`) exposed to the model.
    public var selfSchedulingEnabled: Bool
    /// Computer Use (`computer_use` entry tool) exposed to the model.
    public var computerUseEnabled: Bool
    /// Resolved screen-context injection for this agent. A child of Computer
    /// Use: `computerUseEnabled && AgentSettings.screenContextEnabled`, so it
    /// is always false when Computer Use is off (including the Default agent).
    public var screenContextEnabled: Bool
    /// Browser Use (`browser_use` entry tool) exposed to the model. Custom
    /// agents opt in per-agent (`AgentSettings.browserUseEnabled`); the
    /// built-in Default agent never receives Browser Use.
    public var browserUseEnabled: Bool
    /// Spawn (`spawn`) exposed to the model — per-agent opt-in.
    public var spawnDelegationEnabled: Bool
    /// Image (`image`) exposed to the model — per-agent opt-in, split from
    /// `spawnDelegationEnabled` so an agent can spawn without image (or vice
    /// versa).
    public var imageEnabled: Bool
    /// Video (`video`) exposed to the model — per-agent opt-in.
    public var videoEnabled: Bool
    /// Stable IDs of agents this agent may delegate to. Empty → no local
    /// delegation targets. The Default agent
    /// ignores this and uses the global
    /// `SubagentConfiguration.spawnableAgentIDs` pool instead.
    public var spawnableAgentIDs: [UUID]
    /// Transitional in-memory payload for callers constructing a capability
    /// snapshot from legacy settings. It is never an authorization key.
    var legacySpawnableAgentNames: [String]
    /// Shared workspace agents this agent may delegate to.
    /// Empty → no workspace targets. The Default agent ignores this and uses
    /// the global `SubagentConfiguration.spawnableWorkspaceAgents` pool.
    public var spawnableWorkspaceAgents: [WorkspaceAgentRef]
    /// Knowledge tools (`search_knowledge` / `read_knowledge` /
    /// `list_knowledge`) exposed to the model — per-agent opt-in.
    public var knowledgeEnabled: Bool
    /// Knowledge collections this agent may search/read. Scoping is
    /// enforced at tool execution time (not just schema stripping), so an
    /// agent can never reach a collection it wasn't granted. Empty → the
    /// knowledge tools stay hidden (nothing to search).
    public var knowledgeCollectionIds: [UUID]
    /// DEPRECATED and inert. Gated `propose_knowledge_update`, removed with
    /// the proposal architecture. Kept so existing agent JSON still decodes;
    /// nothing reads it, and writing follows the collection grant instead.
    public var knowledgeCuratorEnabled: Bool
    /// Built-in Apple app tool families (Calendar, Reminders, Mail, …) this
    /// agent may use. Custom agents opt in per app; the Default agent is
    /// always empty (it configures these on other agents via `osaurus_config`
    /// rather than calling them itself).
    public var enabledAppleApps: Set<AppleApp>
    /// `calculate` (exact arithmetic) exposed to the model — per-agent opt-in.
    public var calculatorEnabled: Bool
    /// `detect_pii` / `redact_file` in host-folder chats — per-agent opt-in.
    public var redactionToolsEnabled: Bool
    /// `todo` + `complete` exposed to the model. Default on; the pair is one
    /// switch because `todo` without `complete` cannot close tracked work.
    public var taskChecklistEnabled: Bool
    /// `clarify` exposed to the model. Default on.
    public var clarifyEnabled: Bool
    /// `share_artifact` exposed to the model. Default on.
    public var artifactsEnabled: Bool
    /// The prompt's skill list and `add_skill`. Per-agent opt-in; skill
    /// search, load and slash commands do not depend on it.
    public var skillsEnabled: Bool

    public init(
        toolsEnabled: Bool,
        memoryEnabled: Bool,
        dbEnabled: Bool,
        renderChartEnabled: Bool,
        speakEnabled: Bool,
        searchMemoryEnabled: Bool,
        webSearchEnabled: Bool = true,
        selfSchedulingEnabled: Bool,
        computerUseEnabled: Bool = false,
        screenContextEnabled: Bool = false,
        browserUseEnabled: Bool = false,
        spawnDelegationEnabled: Bool = false,
        imageEnabled: Bool = false,
        videoEnabled: Bool = false,
        spawnableAgentIDs: [UUID] = [],
        spawnableAgentNames: [String] = [],
        spawnableWorkspaceAgents: [WorkspaceAgentRef] = [],
        knowledgeEnabled: Bool = false,
        knowledgeCollectionIds: [UUID] = [],
        knowledgeCuratorEnabled: Bool = false,
        enabledAppleApps: Set<AppleApp> = [],
        calculatorEnabled: Bool = false,
        redactionToolsEnabled: Bool = false,
        taskChecklistEnabled: Bool = true,
        clarifyEnabled: Bool = true,
        artifactsEnabled: Bool = true,
        skillsEnabled: Bool = false
    ) {
        self.toolsEnabled = toolsEnabled
        self.memoryEnabled = memoryEnabled
        self.dbEnabled = dbEnabled
        self.renderChartEnabled = renderChartEnabled
        self.speakEnabled = speakEnabled
        self.searchMemoryEnabled = searchMemoryEnabled
        self.webSearchEnabled = webSearchEnabled
        self.selfSchedulingEnabled = selfSchedulingEnabled
        self.computerUseEnabled = computerUseEnabled
        self.screenContextEnabled = screenContextEnabled
        self.browserUseEnabled = browserUseEnabled
        self.spawnDelegationEnabled = spawnDelegationEnabled
        self.imageEnabled = imageEnabled
        self.videoEnabled = videoEnabled
        self.spawnableAgentIDs = SpawnableAgentIdentity.normalizedIDs(spawnableAgentIDs)
        self.legacySpawnableAgentNames = spawnableAgentNames
        self.spawnableWorkspaceAgents = spawnableWorkspaceAgents
        self.knowledgeEnabled = knowledgeEnabled
        self.knowledgeCollectionIds = knowledgeCollectionIds
        self.knowledgeCuratorEnabled = knowledgeCuratorEnabled
        self.enabledAppleApps = enabledAppleApps
        self.calculatorEnabled = calculatorEnabled
        self.redactionToolsEnabled = redactionToolsEnabled
        self.taskChecklistEnabled = taskChecklistEnabled
        self.clarifyEnabled = clarifyEnabled
        self.artifactsEnabled = artifactsEnabled
        self.skillsEnabled = skillsEnabled
    }
}

// Agent-as-JSON export/import was removed: the share-deeplink flow
// (`AgentInvite`) covers cross-device sharing and the in-grid Duplicate
// action covers local copies. The JSON export couldn't carry memories,
// schedules, watchers, paired remote keys, or the sandbox container, so
// keeping it would have advertised a backup story it couldn't deliver.

// MARK: - Agent Settings (Agent DB + Self-Scheduling)

/// Operating mode for the agent's self-scheduling bounds. Picking a mode writes
/// the matching field defaults from `AgentScheduleSettings.defaults(for:)`; the
/// user can still override individual fields afterwards (see spec §13).
public enum AgentScheduleMode: String, Codable, Sendable, CaseIterable {
    case ambient
    case reactive
    case project
    case manual
}

/// Host-enforced bounds on agent self-scheduling. The agent cannot exceed any
/// of these; `LocalAgentBridge.scheduleNextRun` clamps and reports back. Stored
/// as part of `Agent.settings` so the bounds are exportable config (transient
/// pause state lives separately in `scheduler.sqlite.agent_pause`, per spec §4.1).
public struct AgentScheduleSettings: Codable, Sendable, Equatable {
    /// Furthest the agent may schedule into the future, in seconds.
    public var maxHorizonSeconds: Int
    /// Minimum gap between an agent's self-scheduled runs, in seconds.
    public var minIntervalSeconds: Int
    /// Rolling 24h cap on executed self-scheduled runs.
    public var dailyRunCap: Int
    /// Minute-of-day (0..1439) when quiet hours begin. `nil` = no quiet hours.
    public var quietHoursStart: Int?
    /// Minute-of-day (0..1439) when quiet hours end. `nil` = no quiet hours.
    public var quietHoursEnd: Int?
    /// Bitmask of days the agent may self-schedule on. Sun=1, Mon=2 ... Sat=64. 127 = all days.
    public var allowedDaysMask: Int
    /// Mode preset this bounds set was derived from (UI affordance, not enforcement).
    public var mode: AgentScheduleMode

    public init(
        maxHorizonSeconds: Int,
        minIntervalSeconds: Int,
        dailyRunCap: Int,
        quietHoursStart: Int? = nil,
        quietHoursEnd: Int? = nil,
        allowedDaysMask: Int = 127,
        mode: AgentScheduleMode
    ) {
        self.maxHorizonSeconds = maxHorizonSeconds
        self.minIntervalSeconds = minIntervalSeconds
        self.dailyRunCap = dailyRunCap
        self.quietHoursStart = quietHoursStart
        self.quietHoursEnd = quietHoursEnd
        self.allowedDaysMask = allowedDaysMask
        self.mode = mode
    }

    /// Defaults per spec §13 mode preset table. Picking a mode in UI writes these
    /// into `Agent.settings.schedule`; individual fields can be overridden after.
    public static func defaults(for mode: AgentScheduleMode) -> AgentScheduleSettings {
        switch mode {
        case .ambient:
            return AgentScheduleSettings(
                maxHorizonSeconds: 7 * 24 * 3600,
                minIntervalSeconds: 3600,
                dailyRunCap: 6,
                quietHoursStart: 22 * 60,
                quietHoursEnd: 7 * 60,
                allowedDaysMask: 127,
                mode: .ambient
            )
        case .reactive:
            return AgentScheduleSettings(
                maxHorizonSeconds: 24 * 3600,
                minIntervalSeconds: 5 * 60,
                dailyRunCap: 48,
                quietHoursStart: nil,
                quietHoursEnd: nil,
                allowedDaysMask: 127,
                mode: .reactive
            )
        case .project:
            return AgentScheduleSettings(
                maxHorizonSeconds: 30 * 24 * 3600,
                minIntervalSeconds: 3600,
                dailyRunCap: 4,
                quietHoursStart: 22 * 60,
                quietHoursEnd: 7 * 60,
                allowedDaysMask: 127,
                mode: .project
            )
        case .manual:
            return AgentScheduleSettings(
                maxHorizonSeconds: 7 * 24 * 3600,
                minIntervalSeconds: 15 * 60,
                dailyRunCap: 0,
                quietHoursStart: nil,
                quietHoursEnd: nil,
                allowedDaysMask: 127,
                mode: .manual
            )
        }
    }
}

/// Per-agent quota / safety limits (spec §11.3). Storage limit applies to
/// the per-agent SQLite database file; run token + USD ceilings apply
/// per `agent_runs` row and cause the dispatcher to cancel the run when
/// exceeded mid-stream.
///
/// Every field has a sentinel "off" value (`0` or `nil`) so the host can
/// honor "no limit" without a separate enabled flag, and so back-compat
/// decoding can populate this struct without forcing a value choice on
/// existing agents.
public struct AgentLimitsSettings: Codable, Sendable, Equatable {
    /// Hard cap on `db.sqlite` size in bytes. `0` disables the check.
    /// Default = 100 MB, which is generous enough that a healthy agent
    /// won't hit it but small enough that a runaway agent gets stopped
    /// before chewing the user's disk.
    public var storageBytesLimit: Int
    /// Soft warning threshold as a percentage of `storageBytesLimit`
    /// (0..100). At/above this the UI shows a "running low" warning but
    /// writes still succeed.
    public var storageWarnPercent: Int
    /// Hard token ceiling for a single run (sum of `tokens_in + tokens_out`
    /// in `agent_runs`). `nil` disables.
    public var runTokensLimit: Int?
    /// Hard USD ceiling for a single run (`cost_usd` in `agent_runs`).
    /// `nil` disables.
    public var runCostUSDLimit: Double?

    public init(
        storageBytesLimit: Int = 100 * 1024 * 1024,
        storageWarnPercent: Int = 80,
        runTokensLimit: Int? = nil,
        runCostUSDLimit: Double? = nil
    ) {
        self.storageBytesLimit = storageBytesLimit
        self.storageWarnPercent = storageWarnPercent
        self.runTokensLimit = runTokensLimit
        self.runCostUSDLimit = runCostUSDLimit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        storageBytesLimit = try c.decodeIfPresent(Int.self, forKey: .storageBytesLimit) ?? (100 * 1024 * 1024)
        storageWarnPercent = try c.decodeIfPresent(Int.self, forKey: .storageWarnPercent) ?? 80
        runTokensLimit = try c.decodeIfPresent(Int.self, forKey: .runTokensLimit)
        runCostUSDLimit = try c.decodeIfPresent(Double.self, forKey: .runCostUSDLimit)
    }

    /// Default limits used by `AgentSettings.defaultDisabled` and by any
    /// agent loaded from JSON that predates this field.
    public static var defaults: AgentLimitsSettings { AgentLimitsSettings() }
}

/// Per-agent customization of the follow-up suggestions feature. The global
/// `ChatConfiguration.generateFollowUpSuggestions` switch turns the feature
/// on; `enabled` lets an agent opt its own chats out of it, and `model`
/// shapes the follow-ups it does produce.
///
/// Deliberately model-only: a per-agent *system prompt* for follow-ups is not
/// offered because a distinct prompt prefill on the resident chat model would
/// evict that model's cached prefix and bust KV cache for the next real turn.
/// The model override sidesteps this entirely by routing generation to a
/// SEPARATE model (e.g. a small-model cluster), leaving the chat model's cache
/// untouched. `.empty` means "use the shared core model".
public struct AgentFollowUpConfig: Codable, Sendable, Equatable {
    /// Whether this agent's chats show follow-up suggestions while the global
    /// switch is on. Off for agents whose turns end on their own question or
    /// form (the Architect), where a suggested reply would compete with it.
    public var enabled: Bool

    /// Optional model-override identifier (same string form as an agent's
    /// default model, e.g. `"llama-3.2-3b"` or `"anthropic/claude-haiku-4-5"`).
    /// When non-empty, this agent's follow-ups generate on this model instead
    /// of the shared core model — the request's "offload to a cluster of small
    /// models" case. Empty falls back to the global core model, then the chat
    /// model.
    public var model: String

    /// Routing identifier, or nil when unset (empty).
    public var modelIdentifier: String? {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public init(enabled: Bool = true, model: String = "") {
        self.enabled = enabled
        self.model = model
    }

    public static var empty: AgentFollowUpConfig { AgentFollowUpConfig() }

    private enum CodingKeys: String, CodingKey { case enabled, model }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Agents saved before the switch existed keep showing follow-ups.
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
    }
}

/// Top-level opt-in feature settings for an agent. Currently bundles the DB
/// toggle (spec §5.5), self-scheduling bounds (spec §4.1, §9, §13), and the
/// Phase 4 storage / cost limits (spec §11.3). New agent-wide opt-in
/// features should add fields here so a single migration surface stays
/// consolidated.
public struct AgentSettings: Codable, Sendable, Equatable {
    /// Opt-in display of existing measured response statistics in this agent's chats.
    public var showResponseMetrics: Bool
    /// Per-agent SQLite database opt-in (spec §5.5.1). When false, db.* tools
    /// are stripped from the model's tool list, the onboarding prompt + schema
    /// snapshot are not injected, and the DB tabs in the detail view are hidden.
    /// The on-disk `db.sqlite` is preserved on toggle-off; "Delete agent data"
    /// is the only path that removes it.
    public var dbEnabled: Bool
    /// Self-scheduling bounds. Always present so the UI never has to disambiguate
    /// "schedule disabled" vs "schedule with default bounds"; `mode = .manual`
    /// (dailyRunCap = 0) is the off state.
    public var schedule: AgentScheduleSettings
    /// Storage quota + per-run cost ceilings (Phase 4).
    public var limits: AgentLimitsSettings
    /// Per-agent opt-in for the `render_chart` tool. Default off — the
    /// tool is registered as a built-in but stripped from the model's
    /// schema unless the user enables it, keeping the always-loaded tool
    /// count + token cost low for agents that never visualize data.
    public var renderChartEnabled: Bool
    /// Per-agent opt-in for the `speak` (voice output) tool. Default off;
    /// stripped from the schema unless enabled.
    public var speakEnabled: Bool
    /// Per-agent opt-in for the `search_memory` recall tool. Independent
    /// of the "Disable Memory" switch (which gates memory injection +
    /// recording): this flag only controls whether the model can recall
    /// memory mid-session via the tool. Default off.
    public var searchMemoryEnabled: Bool
    /// Per-agent gate for the native `web_search` tool (and its dynamic
    /// sibling `search_and_extract`). Default ON: search works out of the box
    /// via the free providers, so agents get it unless explicitly switched off.
    public var webSearchEnabled: Bool
    /// Per-agent follow-up suggestions: an opt-out and a model override for
    /// cheaper / faster generation. Only takes effect while the GLOBAL
    /// `ChatConfiguration.generateFollowUpSuggestions` switch is on — an agent
    /// can turn follow-ups off for its chats, never on past the global switch.
    /// `.empty` means "on, using the shared core model".
    public var followUp: AgentFollowUpConfig
    /// Per-agent opt-in for the self-scheduling tools (`schedule_next_run`,
    /// `cancel_next_run`, `notify`). Decoupled from the schedule-mode picker
    /// (`schedule.mode`): the mode only sets the host-enforced bounds, while
    /// this flag governs whether those tools are exposed to the model at all.
    /// Default off so a fresh agent never carries the scheduler trio in its
    /// always-loaded schema.
    public var selfSchedulingEnabled: Bool
    /// Per-agent opt-in for the Computer Use feature (the `computer_use`
    /// entry tool that drives macOS apps via the accessibility harness).
    /// Default off; gated authoritatively in `resolveTools` (stripped in
    /// BOTH auto and manual mode unless enabled). Only available on custom
    /// agents — the built-in Default agent cannot enable it.
    public var computerUseEnabled: Bool
    /// Per-agent autonomy ceiling for Computer Use (PR2). A structured hard
    /// cap merged strictest-wins on top of the user's global/per-app policy,
    /// so an agent can be held stricter than the user's default but never
    /// looser. `nil` means "no ceiling" (the user policy applies as-is).
    /// This is the spec's "SOUL.md ceiling" expressed as settings rather
    /// than parsed prose.
    public var computerUseCeiling: AutonomyCeiling?
    /// Per-agent screen-context injection, nested under Computer Use. Defaults
    /// `true`, so enabling Computer Use also turns on ambient screen context
    /// unless the user opts out here. The *effective* value is gated by
    /// `computerUseEnabled` (see `AgentManager.effectiveCapabilities`), so it is
    /// inert while Computer Use is off — including the Default agent.
    public var screenContextEnabled: Bool
    /// Per-agent opt-in for Browser Use (the `browser_use` entry tool that
    /// drives an isolated per-agent WebKit session). Default off; gated
    /// authoritatively in `resolveTools` (stripped in BOTH auto and manual
    /// mode unless enabled). Browser Use is custom-agent-only; the built-in
    /// Default agent never receives this capability.
    public var browserUseEnabled: Bool
    /// Per-agent opt-in for the `spawn` tool. Default off; gated
    /// authoritatively in `resolveTools` (stripped unless enabled AND the agent
    /// has at least one spawnable agent or model). Custom agents resolve their
    /// own pool, notes, permissions, worker-tool access, and budgets; global
    /// engine and RAM-safety ceilings still apply to every local launch.
    public var spawnDelegationEnabled: Bool
    /// Per-agent opt-in for the `image` tool (generate + edit). Default off;
    /// split from `spawnDelegationEnabled` so an agent can spawn without image.
    /// The Default agent ignores this and uses the global image enable in
    /// `SubagentConfiguration`.
    public var imageEnabled: Bool
    /// Per-agent opt-in for billable remote video generation.
    public var videoEnabled: Bool
    /// Stable IDs of agents this agent may delegate to (per-agent allow-list).
    /// Empty → no local delegation targets. The
    /// Default agent ignores this and uses the global pool in
    /// `SubagentConfiguration`.
    public var spawnableAgentIDs: [UUID]
    /// Decode-only compatibility payload for pre-UUID agent JSON. Runtime
    /// authorization never matches this list directly.
    var legacySpawnableAgentNames: [String]
    /// Teammates' shared workspace agents this agent may delegate to over the
    /// relay (per-agent allow-list, by durable
    /// `(workspaceId, agentAddress)`). Opt-in, empty by default. The Default
    /// agent ignores this and uses `SubagentConfiguration
    /// .spawnableWorkspaceAgents`. Durable configuration only — live presence
    /// is probed at spawn time and never edits this list.
    public var spawnableWorkspaceAgents: [WorkspaceAgentRef]
    /// Per-agent backend-qualified image-generation model. Bare legacy ids
    /// migrate to local targets during decode.
    public var imageGenerationTarget: MediaModelTarget?
    public var imageGenerationModelId: String? {
        get { imageGenerationTarget?.modelID }
        set {
            let trimmed = newValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            imageGenerationTarget = trimmed.flatMap { $0.isEmpty ? nil : $0 }.map {
                MediaModelTarget(backend: .local, modelID: $0)
            }
        }
    }
    /// Per-agent image-edit model bundle id (`nil` → resolve to the first ready
    /// image-edit model at run time). The Default agent uses the global
    /// `SubagentConfiguration.defaultImageEditModelId` instead.
    public var imageEditModelId: String?
    public var textToVideoTarget: MediaModelTarget?
    public var imageToVideoTarget: MediaModelTarget?
    /// Per-agent permission policies for the delegation subagents (`spawn`,
    /// `image`), keyed by capability id. A kind absent from the map resolves to
    /// the safe `.ask` default. The Default agent uses the global
    /// `SubagentConfiguration.permissionDefaults` instead.
    public var subagentPermissions: SubagentPermissionDefaults
    /// Per-agent budgets for `spawn` jobs (token / turn / wall-clock caps). The
    /// Default agent uses the global `SubagentConfiguration.budgets` instead.
    public var subagentBudgets: SubagentBudgets
    /// Per-agent model override for subagent kinds, keyed by capability id
    /// (`"computer_use"`, `"spawn"`). An entry supersedes the
    /// kind's default model source (the parent agent's model for computer_use;
    /// the chosen agent's model for spawn); an absent entry
    /// means "inherit". Stored as a generic `[capabilityId: modelId]` map — like
    /// `subagentPermissions` — so a new kind needs no new field. The Default
    /// agent uses the global `SubagentConfiguration.subagentModelOverrides`.
    public var subagentModelOverrides: [String: String]
    /// Per-agent opt-in for the knowledge tools (`search_knowledge` /
    /// `read_knowledge` / `list_knowledge`). Default off; like the other
    /// gated built-ins the tools stay registered but are stripped from the
    /// model's schema unless enabled AND at least one collection is granted.
    public var knowledgeEnabled: Bool
    /// Knowledge collections this agent may search/read (per-agent
    /// allow-list of `KnowledgeCollection` ids). Scope is enforced at tool
    /// execution time, so the grant list — not the schema — is the
    /// security boundary. Empty → the knowledge tools stay hidden.
    public var knowledgeCollectionIds: [UUID]
    /// DEPRECATED and inert. Gated `propose_knowledge_update`, removed with
    /// the proposal architecture. Kept so existing agent JSON still decodes;
    /// nothing reads it, and writing follows the collection grant instead.
    public var knowledgeCuratorEnabled: Bool
    /// Per-agent opt-in for the built-in Apple app tools (Calendar,
    /// Reminders, Contacts, Notes, Mail, Messages, Maps, Music,
    /// Shortcuts). Empty by default; each enabled app gates its
    /// `AppleApp.toolNames` into the model-visible schema. The Default agent
    /// ignores this (it never calls Apple tools directly).
    public var enabledAppleApps: Set<AppleApp>
    /// Installed workflows (`InstalledWorkflow.id`) this agent may call.
    /// Each one is its own tool in the agent's tool list. Default empty.
    public var enabledWorkflowIDs: [UUID] = []
    /// Code Mode: every chat with this agent starts on the lean coding tool
    /// surface with the coding contract, in a folder (even an empty one) and
    /// in the sandbox. Nil means the user never chose; it resolves through
    /// `Agent.codeModeOn` (on for the Builder teammate, off otherwise), so a
    /// choice either way sticks.
    public var codeModeEnabled: Bool? = nil
    /// Per-agent opt-in for the `calculate` tool. Default off: agents whose
    /// job involves numbers (finance, budgets, data analysis) enable it.
    public var calculatorEnabled: Bool
    /// Per-agent opt-in for `detect_pii` / `redact_file` in host-folder
    /// chats. Default off.
    public var redactionToolsEnabled: Bool
    /// Per-agent gate for the `todo` checklist and its `complete` closer.
    /// Default on.
    public var taskChecklistEnabled: Bool
    /// Per-agent gate for `clarify`. Default on.
    public var clarifyEnabled: Bool
    /// Per-agent gate for `share_artifact`. Default on.
    public var artifactsEnabled: Bool
    /// Per-agent opt-in: the prompt lists the agent's skills and it may add
    /// skills from the catalog. Default off; off, skills are still found and
    /// loaded on demand. `Agent.skillNames` narrows which skills either way.
    public var skillsEnabled: Bool
    /// The agent's working folder is read only: the agent can read and
    /// search it, and no tool writes, edits, copies, undoes, redacts, or
    /// runs a command there. Default off.
    public var workingFolderReadOnly: Bool = false
    /// Whether this agent's `.ask` tools show the approval card. Default
    /// `.useGlobal` follows the Auto-Allow All Tool Calls switch. Resolved by
    /// `ToolApprovalResolver`; never applies inside a workflow run.
    public var toolApprovalMode: AgentToolApprovalMode = .useGlobal
    /// Per-tool policy overrides for this agent, replacing the global
    /// Auto / Ask / Deny for its own chats. A global Deny still wins.
    public var toolPolicies: [String: ToolPermissionPolicy] = [:]

    public init(
        dbEnabled: Bool,
        schedule: AgentScheduleSettings,
        limits: AgentLimitsSettings = .defaults,
        showResponseMetrics: Bool = false,
        renderChartEnabled: Bool = false,
        speakEnabled: Bool = false,
        searchMemoryEnabled: Bool = false,
        webSearchEnabled: Bool = true,
        followUp: AgentFollowUpConfig = .empty,
        selfSchedulingEnabled: Bool = false,
        computerUseEnabled: Bool = false,
        computerUseCeiling: AutonomyCeiling? = nil,
        screenContextEnabled: Bool = true,
        browserUseEnabled: Bool = false,
        spawnDelegationEnabled: Bool = false,
        imageEnabled: Bool = false,
        videoEnabled: Bool = false,
        spawnableAgentIDs: [UUID] = [],
        spawnableAgentNames: [String] = [],
        imageGenerationModelId: String? = nil,
        imageGenerationTarget: MediaModelTarget? = nil,
        imageEditModelId: String? = nil,
        textToVideoTarget: MediaModelTarget? = nil,
        imageToVideoTarget: MediaModelTarget? = nil,
        subagentPermissions: SubagentPermissionDefaults = SubagentPermissionDefaults(),
        subagentBudgets: SubagentBudgets = SubagentBudgets(),
        subagentModelOverrides: [String: String] = [:],
        knowledgeEnabled: Bool = false,
        knowledgeCollectionIds: [UUID] = [],
        knowledgeCuratorEnabled: Bool = false,
        spawnableWorkspaceAgents: [WorkspaceAgentRef] = [],
        enabledAppleApps: Set<AppleApp> = [],
        calculatorEnabled: Bool = false,
        redactionToolsEnabled: Bool = false,
        taskChecklistEnabled: Bool = true,
        clarifyEnabled: Bool = true,
        artifactsEnabled: Bool = true,
        skillsEnabled: Bool = false,
        workingFolderReadOnly: Bool = false,
        toolApprovalMode: AgentToolApprovalMode = .useGlobal,
        toolPolicies: [String: ToolPermissionPolicy] = [:]
    ) {
        self.dbEnabled = dbEnabled
        self.schedule = schedule
        self.limits = limits
        self.workingFolderReadOnly = workingFolderReadOnly
        self.toolApprovalMode = toolApprovalMode
        self.toolPolicies = toolPolicies
        self.showResponseMetrics = showResponseMetrics
        self.renderChartEnabled = renderChartEnabled
        self.speakEnabled = speakEnabled
        self.searchMemoryEnabled = searchMemoryEnabled
        self.webSearchEnabled = webSearchEnabled
        self.followUp = followUp
        self.selfSchedulingEnabled = selfSchedulingEnabled
        self.computerUseEnabled = computerUseEnabled
        self.computerUseCeiling = computerUseCeiling
        self.screenContextEnabled = screenContextEnabled
        self.browserUseEnabled = browserUseEnabled
        self.spawnDelegationEnabled = spawnDelegationEnabled
        self.imageEnabled = imageEnabled
        self.videoEnabled = videoEnabled
        self.spawnableAgentIDs = SpawnableAgentIdentity.normalizedIDs(spawnableAgentIDs)
        self.legacySpawnableAgentNames = spawnableAgentNames
        self.imageGenerationTarget =
            imageGenerationTarget.flatMap { $0.isValid ? $0 : nil }
            ?? imageGenerationModelId.map {
                MediaModelTarget(backend: .local, modelID: $0)
            }
        self.imageEditModelId = imageEditModelId
        self.textToVideoTarget = textToVideoTarget.flatMap { $0.isValid ? $0 : nil }
        self.imageToVideoTarget = imageToVideoTarget.flatMap { $0.isValid ? $0 : nil }
        self.subagentPermissions = subagentPermissions
        self.subagentBudgets = subagentBudgets
        self.subagentModelOverrides = subagentModelOverrides
        self.knowledgeEnabled = knowledgeEnabled
        self.knowledgeCollectionIds = knowledgeCollectionIds
        self.knowledgeCuratorEnabled = knowledgeCuratorEnabled
        self.spawnableWorkspaceAgents = SubagentConfiguration.normalizedWorkspaceAgents(spawnableWorkspaceAgents)
        self.enabledAppleApps = enabledAppleApps
        self.calculatorEnabled = calculatorEnabled
        self.redactionToolsEnabled = redactionToolsEnabled
        self.taskChecklistEnabled = taskChecklistEnabled
        self.clarifyEnabled = clarifyEnabled
        self.artifactsEnabled = artifactsEnabled
        self.skillsEnabled = skillsEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        dbEnabled = try c.decodeIfPresent(Bool.self, forKey: .dbEnabled) ?? false
        showResponseMetrics = try c.decodeIfPresent(Bool.self, forKey: .showResponseMetrics) ?? false
        schedule =
            try c.decodeIfPresent(AgentScheduleSettings.self, forKey: .schedule)
            ?? AgentScheduleSettings.defaults(for: .ambient)
        limits = try c.decodeIfPresent(AgentLimitsSettings.self, forKey: .limits) ?? .defaults
        renderChartEnabled = try c.decodeIfPresent(Bool.self, forKey: .renderChartEnabled) ?? false
        speakEnabled = try c.decodeIfPresent(Bool.self, forKey: .speakEnabled) ?? false
        searchMemoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .searchMemoryEnabled) ?? false
        // Default ON (unlike the other gates): native search replaces the
        // osaurus.search plugin and free providers work with zero config.
        webSearchEnabled = try c.decodeIfPresent(Bool.self, forKey: .webSearchEnabled) ?? true
        // Agents written before this shipped decode to `.empty` (built-in
        // prompt + shared core model); the global switch still gates whether
        // any of it runs.
        followUp = try c.decodeIfPresent(AgentFollowUpConfig.self, forKey: .followUp) ?? .empty
        // Default off (consistent with the other built-in tool gates). Existing
        // agents that relied on self-scheduling must re-enable it explicitly.
        selfSchedulingEnabled = try c.decodeIfPresent(Bool.self, forKey: .selfSchedulingEnabled) ?? false
        // Default off; back-compat for agents that predate the feature.
        computerUseEnabled = try c.decodeIfPresent(Bool.self, forKey: .computerUseEnabled) ?? false
        // Default true so an agent with Computer Use on gets ambient screen
        // context unless explicitly turned off. Older agent JSON predates the
        // flag (the feature was global), so missing decodes to on.
        screenContextEnabled = try c.decodeIfPresent(Bool.self, forKey: .screenContextEnabled) ?? true
        // Default off; back-compat for agents that predate native Browser Use.
        browserUseEnabled = try c.decodeIfPresent(Bool.self, forKey: .browserUseEnabled) ?? false
        spawnDelegationEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .spawnDelegationEnabled) ?? false
        // Default off; spawn/image delegation is pre-release so there is no
        // legacy shape to migrate (image was previously gated by the shared
        // spawn flag, which stays the spawn-only enable now).
        imageEnabled = try c.decodeIfPresent(Bool.self, forKey: .imageEnabled) ?? false
        videoEnabled = try c.decodeIfPresent(Bool.self, forKey: .videoEnabled) ?? false
        spawnableAgentIDs =
            (try? c.decodeIfPresent([UUID].self, forKey: .spawnableAgentIDs)) ?? []
        legacySpawnableAgentNames =
            (try? c.decodeIfPresent([String].self, forKey: .spawnableAgentNames)) ?? []
        // Optional; absent means no ceiling (user policy applies as-is).
        computerUseCeiling = try c.decodeIfPresent(
            AutonomyCeiling.self,
            forKey: .computerUseCeiling
        )
        // Per-agent image models / permissions / budgets. All optional with safe
        // defaults; a malformed value must never discard the whole agent decode,
        // so the struct-typed fields use `try?` (the same lenient approach as
        // `SubagentConfiguration`).
        let decodedImageTarget =
            try? c.decodeIfPresent(MediaModelTarget.self, forKey: .imageGenerationTarget)
        let legacyImageModelID =
            try c.decodeIfPresent(String.self, forKey: .imageGenerationModelId)
        imageGenerationTarget = decodedImageTarget ?? legacyImageModelID.map {
            MediaModelTarget(backend: .local, modelID: $0)
        }
        imageEditModelId = try c.decodeIfPresent(String.self, forKey: .imageEditModelId)
        textToVideoTarget =
            try? c.decodeIfPresent(MediaModelTarget.self, forKey: .textToVideoTarget)
        imageToVideoTarget =
            try? c.decodeIfPresent(MediaModelTarget.self, forKey: .imageToVideoTarget)
        subagentPermissions =
            (try? c.decodeIfPresent(SubagentPermissionDefaults.self, forKey: .subagentPermissions))
            ?? SubagentPermissionDefaults()
        // Only unmarked legacy records adopt the new worker defaults. Once
        // saved by this version, an explicit 2048 / 2 / 120 choice must
        // survive reload just like any other user-chosen budget.
        let decodedBudgets =
            (try? c.decodeIfPresent(SubagentBudgets.self, forKey: .subagentBudgets))
            ?? SubagentBudgets()
        let budgetDefaultsMigrated =
            (try? c.decodeIfPresent(Bool.self, forKey: .subagentBudgetDefaultsMigrated))
            ?? false
        subagentBudgets = budgetDefaultsMigrated
            ? decodedBudgets : decodedBudgets.migratingLegacyDefaults
        // Normalize on decode (trim values, drop blanks) so the per-agent stored
        // shape matches the global `SubagentConfiguration.subagentModelOverrides`
        // — a cleared picker round-trips as "no override", never an empty-string
        // model id. The lenient `try?` keeps a malformed map from discarding the
        // rest of the settings.
        subagentModelOverrides = Self.normalizedModelOverrides(
            (try? c.decodeIfPresent([String: String].self, forKey: .subagentModelOverrides)) ?? [:]
        )
        // Knowledge opt-in + grants. Default off; lenient (`try?`) so a
        // malformed grant list never discards the rest of the settings.
        knowledgeEnabled = try c.decodeIfPresent(Bool.self, forKey: .knowledgeEnabled) ?? false
        knowledgeCollectionIds =
            (try? c.decodeIfPresent([UUID].self, forKey: .knowledgeCollectionIds)) ?? []
        knowledgeCuratorEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .knowledgeCuratorEnabled) ?? false
        // Absent for every agent written before workspace spawn targets
        // existed; lenient so a malformed ref never discards the settings.
        spawnableWorkspaceAgents = SubagentConfiguration.normalizedWorkspaceAgents(
            (try? c.decodeIfPresent([WorkspaceAgentRef].self, forKey: .spawnableWorkspaceAgents)) ?? []
        )
        // Built-in Apple apps: absent for every agent written before they
        // shipped → empty (off). Unknown names (a removed app) are dropped
        // rather than failing the decode.
        let rawAppleApps = (try? c.decodeIfPresent([String].self, forKey: .enabledAppleApps)) ?? []
        enabledAppleApps = Set(rawAppleApps.compactMap(AppleApp.init(rawValue:)))
        enabledWorkflowIDs = (try? c.decodeIfPresent([UUID].self, forKey: .enabledWorkflowIDs)) ?? []
        codeModeEnabled = try? c.decodeIfPresent(Bool.self, forKey: .codeModeEnabled)
        // Specialist tools decode to off for agents written before the
        // toggles existed; the agent-loop tools keep their always-on past.
        calculatorEnabled = try c.decodeIfPresent(Bool.self, forKey: .calculatorEnabled) ?? false
        redactionToolsEnabled = try c.decodeIfPresent(Bool.self, forKey: .redactionToolsEnabled) ?? false
        taskChecklistEnabled = try c.decodeIfPresent(Bool.self, forKey: .taskChecklistEnabled) ?? true
        clarifyEnabled = try c.decodeIfPresent(Bool.self, forKey: .clarifyEnabled) ?? true
        artifactsEnabled = try c.decodeIfPresent(Bool.self, forKey: .artifactsEnabled) ?? true
        skillsEnabled = try c.decodeIfPresent(Bool.self, forKey: .skillsEnabled) ?? false
        workingFolderReadOnly = try c.decodeIfPresent(Bool.self, forKey: .workingFolderReadOnly) ?? false
        // Lenient: an unknown mode or policy falls back to the default rather
        // than discarding the agent, and never to a looser value.
        toolApprovalMode =
            (try? c.decodeIfPresent(AgentToolApprovalMode.self, forKey: .toolApprovalMode)) ?? .useGlobal
        let rawPolicies = (try? c.decodeIfPresent([String: String].self, forKey: .toolPolicies)) ?? [:]
        toolPolicies = rawPolicies.compactMapValues(ToolPermissionPolicy.init(rawValue:))
    }

    /// Trim values and drop blank entries so a cleared override (empty string)
    /// round-trips as "no override" instead of an empty-string model id. Mirrors
    /// `SubagentConfiguration.normalizedModelOverrides` so the per-agent and
    /// global stored shapes agree.
    private static func normalizedModelOverrides(_ value: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, raw) in value {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { result[key] = trimmed }
        }
        return result
    }

    /// Convert a legacy display-name allow-list to stable identity only when a
    /// name has exactly one current match. Case-colliding names fail closed.
    func migratingLegacySpawnableAgents(using agents: [Agent]) -> AgentSettings {
        var migrated = self
        migrated.spawnableAgentIDs = SpawnableAgentIdentity.migratedIDs(
            ids: spawnableAgentIDs,
            legacyNames: legacySpawnableAgentNames,
            agents: agents
        )
        migrated.legacySpawnableAgentNames = []
        return migrated
    }

    private enum CodingKeys: String, CodingKey {
        case dbEnabled
        case showResponseMetrics
        case schedule
        case limits
        case renderChartEnabled
        case speakEnabled
        case searchMemoryEnabled
        case webSearchEnabled
        case followUp
        case selfSchedulingEnabled
        case computerUseEnabled
        case computerUseCeiling
        case screenContextEnabled
        case browserUseEnabled
        case spawnDelegationEnabled
        case imageEnabled
        case videoEnabled
        case spawnableAgentIDs
        /// Legacy decode-only key.
        case spawnableAgentNames
        case imageGenerationTarget
        /// Legacy decode-only key.
        case imageGenerationModelId
        case imageEditModelId
        case textToVideoTarget
        case imageToVideoTarget
        case subagentPermissions
        case subagentBudgets
        case subagentBudgetDefaultsMigrated
        case subagentModelOverrides
        case knowledgeEnabled
        case knowledgeCollectionIds
        case knowledgeCuratorEnabled
        case spawnableWorkspaceAgents
        case enabledAppleApps
        case enabledWorkflowIDs
        case codeModeEnabled
        case calculatorEnabled
        case redactionToolsEnabled
        case taskChecklistEnabled
        case clarifyEnabled
        case artifactsEnabled
        case skillsEnabled
        case workingFolderReadOnly
        case toolApprovalMode
        case toolPolicies
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dbEnabled, forKey: .dbEnabled)
        try c.encode(showResponseMetrics, forKey: .showResponseMetrics)
        try c.encode(schedule, forKey: .schedule)
        try c.encode(limits, forKey: .limits)
        try c.encode(renderChartEnabled, forKey: .renderChartEnabled)
        try c.encode(speakEnabled, forKey: .speakEnabled)
        try c.encode(searchMemoryEnabled, forKey: .searchMemoryEnabled)
        try c.encode(webSearchEnabled, forKey: .webSearchEnabled)
        try c.encode(followUp, forKey: .followUp)
        try c.encode(selfSchedulingEnabled, forKey: .selfSchedulingEnabled)
        try c.encode(computerUseEnabled, forKey: .computerUseEnabled)
        try c.encodeIfPresent(computerUseCeiling, forKey: .computerUseCeiling)
        try c.encode(screenContextEnabled, forKey: .screenContextEnabled)
        try c.encode(browserUseEnabled, forKey: .browserUseEnabled)
        try c.encode(spawnDelegationEnabled, forKey: .spawnDelegationEnabled)
        try c.encode(imageEnabled, forKey: .imageEnabled)
        try c.encode(videoEnabled, forKey: .videoEnabled)
        try c.encode(
            SpawnableAgentIdentity.normalizedIDs(spawnableAgentIDs),
            forKey: .spawnableAgentIDs
        )
        try c.encodeIfPresent(imageGenerationTarget, forKey: .imageGenerationTarget)
        try c.encodeIfPresent(imageEditModelId, forKey: .imageEditModelId)
        try c.encodeIfPresent(textToVideoTarget, forKey: .textToVideoTarget)
        try c.encodeIfPresent(imageToVideoTarget, forKey: .imageToVideoTarget)
        try c.encode(subagentPermissions, forKey: .subagentPermissions)
        try c.encode(subagentBudgets, forKey: .subagentBudgets)
        // New settings are explicit; decoded settings have already completed
        // legacy reconciliation. Persist that fact on every normal agent save.
        try c.encode(true, forKey: .subagentBudgetDefaultsMigrated)
        try c.encode(subagentModelOverrides, forKey: .subagentModelOverrides)
        try c.encode(knowledgeEnabled, forKey: .knowledgeEnabled)
        try c.encode(knowledgeCollectionIds, forKey: .knowledgeCollectionIds)
        try c.encode(knowledgeCuratorEnabled, forKey: .knowledgeCuratorEnabled)
        if !spawnableWorkspaceAgents.isEmpty {
            try c.encode(spawnableWorkspaceAgents, forKey: .spawnableWorkspaceAgents)
        }
        // Sorted for a stable on-disk shape.
        try c.encode(AppleApp.sorted(enabledAppleApps).map(\.rawValue), forKey: .enabledAppleApps)
        if !enabledWorkflowIDs.isEmpty {
            try c.encode(enabledWorkflowIDs, forKey: .enabledWorkflowIDs)
        }
        try c.encodeIfPresent(codeModeEnabled, forKey: .codeModeEnabled)
        try c.encode(calculatorEnabled, forKey: .calculatorEnabled)
        try c.encode(redactionToolsEnabled, forKey: .redactionToolsEnabled)
        try c.encode(taskChecklistEnabled, forKey: .taskChecklistEnabled)
        try c.encode(clarifyEnabled, forKey: .clarifyEnabled)
        try c.encode(artifactsEnabled, forKey: .artifactsEnabled)
        try c.encode(skillsEnabled, forKey: .skillsEnabled)
        if workingFolderReadOnly { try c.encode(workingFolderReadOnly, forKey: .workingFolderReadOnly) }
        if toolApprovalMode != .useGlobal { try c.encode(toolApprovalMode, forKey: .toolApprovalMode) }
        if !toolPolicies.isEmpty { try c.encode(toolPolicies, forKey: .toolPolicies) }
    }

    /// Default settings for newly created agents (and for back-compat decoding of
    /// older Agent JSON files that predate this field).
    public static var defaultDisabled: AgentSettings {
        AgentSettings(
            dbEnabled: false,
            schedule: AgentScheduleSettings.defaults(for: .ambient),
            limits: .defaults,
            renderChartEnabled: false,
            speakEnabled: false,
            searchMemoryEnabled: false,
            webSearchEnabled: true,
            followUp: .empty,
            selfSchedulingEnabled: false,
            computerUseEnabled: false,
            screenContextEnabled: true
        )
    }
}
