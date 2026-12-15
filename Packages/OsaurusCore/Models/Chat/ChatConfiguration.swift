//
//  ChatConfiguration.swift
//  osaurus
//
//  Defines user-facing chat settings such as the global hotkey and system prompt.
//

import Carbon.HIToolbox
import Foundation

public struct Hotkey: Codable, Equatable, Sendable {
    /// Carbon virtual key code (e.g., kVK_ANSI_Semicolon)
    public let keyCode: UInt32
    /// Carbon-style modifier mask (cmdKey, optionKey, controlKey, shiftKey)
    public let carbonModifiers: UInt32
    /// Human-readable shortcut string (e.g., "⌘;")
    public let displayString: String

    public init(keyCode: UInt32, carbonModifiers: UInt32, displayString: String) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.displayString = displayString
    }

    /// The chat window's default global hotkey. ⌘; is "Check Document Now"
    /// in every app with a Spelling menu, so a global ⌘; took it away
    /// system-wide.
    public static let defaultChat = Hotkey(
        keyCode: UInt32(kVK_ANSI_Semicolon),
        carbonModifiers: UInt32(cmdKey) | UInt32(optionKey),
        displayString: "⌘⌥;"
    )

    /// The default before `defaultChat`; installs that never saved a chat
    /// configuration keep it.
    public static let legacyDefaultChat = Hotkey(
        keyCode: UInt32(kVK_ANSI_Semicolon),
        carbonModifiers: UInt32(cmdKey),
        displayString: "⌘;"
    )
}

/// Which default hotkey a never-saved chat configuration gets. The answer is
/// recorded the first time it is asked, so finishing onboarding later does
/// not move a fresh install's hotkey.
enum DefaultChatHotkeyPolicy {
    static let defaultsKey = "chatDefaultHotkeyGeneration"
    private static let legacy = "legacy"
    private static let current = "current"

    static func hotkey(defaults: UserDefaults = .standard) -> Hotkey {
        let generation: String
        if let recorded = defaults.string(forKey: defaultsKey) {
            generation = recorded
        } else {
            generation = OnboardingService.isFreshInstall(in: defaults) ? current : legacy
            defaults.set(generation, forKey: defaultsKey)
        }
        return generation == legacy ? .legacyDefaultChat : .defaultChat
    }
}

public struct ChatConfiguration: Codable, Equatable, Sendable {
    /// Default name baked into `ChatConfiguration.default.coreModelName`
    /// and used by the legacy-install backfill in
    /// `AppConfiguration.backfillFoundationCoreModelIfMissing`.
    /// Both call sites must reference this constant so they can
    /// never drift apart and re-trigger the 2026-04 schema-migration
    /// outage.
    public static let defaultCoreModelName = "foundation"

    /// Optional global hotkey to toggle chat overlay; nil disables the hotkey
    public var hotkey: Hotkey?
    /// Global system prompt prepended to every chat session (optional)
    public var systemPrompt: String
    /// Optional per-chat override for temperature (nil uses app default)
    public var temperature: Float?
    /// Optional per-chat override for maximum response tokens (nil uses app default)
    public var maxTokens: Int?
    /// Optional default context length for models with unknown limits (e.g. remote)
    ///
    /// A FALLBACK, not a cap: it applies only when neither the bundle nor the
    /// provider declares a window. It has no effect on a model that reports its
    /// own limit, which is every local bundle. Use `contextLengthCap` to
    /// actually constrain a model that does declare one.
    public var contextLength: Int?

    /// Optional user cap on the context window, in tokens. `nil` follows the
    /// model.
    ///
    /// Distinct from `contextLength` because that one is a fallback and cannot
    /// constrain anything: a user who lowered it saw no change on any local
    /// model, since bundle metadata is consulted first and wins.
    ///
    /// Applied as `min(cap, modelWindow)`. It can only ever LOWER the window —
    /// raising it past what the model declares is not a preference, it is a
    /// promise the weights cannot keep, and the result is garbage rather than
    /// more context. Lowering is a legitimate choice: a smaller window prefills
    /// faster and costs less KV per turn.
    ///
    /// Deliberately a separate field rather than a reinterpretation of
    /// `contextLength`. That one defaults to 128k, so treating it as a cap
    /// would silently clamp every longer-context model — a 222k Qwen would drop
    /// to 128k on update without anyone asking for it.
    public var contextLengthCap: Int?
    /// Optional per-chat override for top_p sampling (nil uses server default)
    public var topPOverride: Float?
    /// Optional per-chat limit on consecutive tool attempts (nil uses default)
    public var maxToolAttempts: Int?
    /// Default model for new chat sessions (nil uses first available)
    public var defaultModel: String?

    // MARK: - Core Model Settings
    /// Provider for the shared core model. Empty / nil means a
    /// local model (Apple Foundation, MLX) — only set this when
    /// the user has selected a remote model like
    /// `"anthropic/claude-haiku-4-5"`.
    public var coreModelProvider: String?
    /// Name of the shared core model. Defaults to `"foundation"`
    /// (Apple's on-device Language Model on macOS 26+) so that
    /// memory consolidation and the transcription cleanup path all work
    /// out of the box without the user needing to configure an API key.
    public var coreModelName: String?

    /// Full model identifier for routing, or nil when no core model is configured.
    public var coreModelIdentifier: String? {
        guard let name = coreModelName, !name.isEmpty else { return nil }
        if let provider = coreModelProvider, !provider.isEmpty {
            return "\(provider)/\(name)"
        }
        return name
    }

    // MARK: - Context Compaction Model Settings
    /// Provider for the context-compaction model (same split/join contract
    /// as `coreModelProvider`). Nil for local/Foundation models.
    public var compactionModelProvider: String?
    /// Name of the model that runs LLM context compaction (conversation
    /// summarization when a chat outgrows the context window). When unset,
    /// compaction uses the chat's current model
    /// (`ContextCompactionService.effectiveModelIdentifier`).
    public var compactionModelName: String?

    /// Full compaction-model identifier for routing, or nil when unset.
    public var compactionModelIdentifier: String? {
        guard let name = compactionModelName, !name.isEmpty else { return nil }
        if let provider = compactionModelProvider, !provider.isEmpty {
            return "\(provider)/\(name)"
        }
        return name
    }

    // MARK: - Clipboard Settings
    /// When true, Osaurus will monitor the clipboard for new text content to offer as context.
    public var enableClipboardMonitoring: Bool

    // MARK: - Model Warm-Up (retired)
    /// No longer has any effect: chat model loading is lazy (selecting a
    /// model records the choice; the first Send loads it and prefills the
    /// real request). Retained only so existing configuration files keep
    /// decoding; absent, `true` and `false` all authorize nothing.
    public var warmModelsOnLoad: Bool

    // MARK: - Auto-Generated Chat Titles
    /// When true, the first completed exchange of a new chat triggers a
    /// background Core Model call that replaces the first-message preview
    /// title with a short generated summary (see `ChatTitleService`).
    /// Default on.
    public var autoGenerateChatTitles: Bool

    // MARK: - Follow-Up Suggestions
    /// Master switch for AI-generated follow-up questions after a completed
    /// turn (rendered as clickable rows above the composer; see
    /// `FollowUpSuggestionService`). When on, follow-ups generate for every
    /// chat; per-agent tweaks to the prompt / rules / model live in
    /// `AgentSettings.followUp` but only take effect while this is on.
    /// Default on, like `autoGenerateChatTitles`.
    public var generateFollowUpSuggestions: Bool

    // MARK: - File History
    /// How long per-chat file change history (the undo journal) is kept.
    /// Default keeps it until the chat is deleted, with no size cap.
    public var fileHistoryRetention: FileHistoryRetention

    public init(
        hotkey: Hotkey?,
        systemPrompt: String,
        temperature: Float? = nil,
        maxTokens: Int? = nil,
        contextLength: Int? = nil,
        contextLengthCap: Int? = nil,
        topPOverride: Float? = nil,
        maxToolAttempts: Int? = nil,
        defaultModel: String? = nil,
        coreModelProvider: String? = nil,
        coreModelName: String? = nil,
        compactionModelProvider: String? = nil,
        compactionModelName: String? = nil,
        enableClipboardMonitoring: Bool = true,
        warmModelsOnLoad: Bool = true,
        autoGenerateChatTitles: Bool = true,
        generateFollowUpSuggestions: Bool = true,
        fileHistoryRetention: FileHistoryRetention = .keepUntilChatDeleted
    ) {
        self.hotkey = hotkey
        self.systemPrompt = systemPrompt
        self.temperature = temperature
        self.maxTokens = maxTokens
        self.contextLength = contextLength
        self.contextLengthCap = contextLengthCap
        self.topPOverride = topPOverride
        self.maxToolAttempts = maxToolAttempts
        self.defaultModel = defaultModel
        self.coreModelProvider = coreModelProvider
        self.coreModelName = coreModelName
        self.compactionModelProvider = compactionModelProvider
        self.compactionModelName = compactionModelName
        self.enableClipboardMonitoring = enableClipboardMonitoring
        self.warmModelsOnLoad = warmModelsOnLoad
        self.autoGenerateChatTitles = autoGenerateChatTitles
        self.generateFollowUpSuggestions = generateFollowUpSuggestions
        self.fileHistoryRetention = fileHistoryRetention
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hotkey = try container.decodeIfPresent(Hotkey.self, forKey: .hotkey)
        systemPrompt = try container.decode(String.self, forKey: .systemPrompt)
        temperature = try container.decodeIfPresent(Float.self, forKey: .temperature)
        maxTokens = try container.decodeIfPresent(Int.self, forKey: .maxTokens)
        contextLength = try container.decodeIfPresent(Int.self, forKey: .contextLength)
        contextLengthCap = try container.decodeIfPresent(Int.self, forKey: .contextLengthCap)
        topPOverride = try container.decodeIfPresent(Float.self, forKey: .topPOverride)
        maxToolAttempts = try container.decodeIfPresent(Int.self, forKey: .maxToolAttempts)
        defaultModel = try container.decodeIfPresent(String.self, forKey: .defaultModel)
        coreModelProvider = try container.decodeIfPresent(String.self, forKey: .coreModelProvider)
        coreModelName = try container.decodeIfPresent(String.self, forKey: .coreModelName)
        compactionModelProvider = try container.decodeIfPresent(
            String.self, forKey: .compactionModelProvider)
        compactionModelName = try container.decodeIfPresent(
            String.self, forKey: .compactionModelName)
        enableClipboardMonitoring = try container.decodeIfPresent(Bool.self, forKey: .enableClipboardMonitoring) ?? true
        warmModelsOnLoad = try container.decodeIfPresent(Bool.self, forKey: .warmModelsOnLoad) ?? true
        autoGenerateChatTitles =
            try container.decodeIfPresent(Bool.self, forKey: .autoGenerateChatTitles) ?? true
        generateFollowUpSuggestions =
            try container.decodeIfPresent(Bool.self, forKey: .generateFollowUpSuggestions) ?? true
        fileHistoryRetention =
            try container.decodeIfPresent(FileHistoryRetention.self, forKey: .fileHistoryRetention)
            ?? .keepUntilChatDeleted
    }

    public static var `default`: ChatConfiguration {
        ChatConfiguration(
            hotkey: .defaultChat,
            systemPrompt: "",
            temperature: nil,
            maxTokens: nil,
            contextLength: 128000,
            topPOverride: nil,
            maxToolAttempts: 30,
            // Out-of-box core model: Apple Foundation when this Mac can
            // actually run it (macOS 26+ with Apple Intelligence). On
            // older systems / Intel, leave the core model unset and let
            // `CoreModelService` fall back to the active chat model —
            // shipping `"foundation"` here was the root cause of
            // GitHub issue #823. The literal name is centralised in
            // `defaultCoreModelName` so the legacy-install backfill in
            // `AppConfiguration` picks exactly the same value.
            coreModelProvider: nil,
            coreModelName: defaultCoreModelNameIfAvailable,
            enableClipboardMonitoring: true,
            warmModelsOnLoad: true,
            autoGenerateChatTitles: true
        )
    }

    /// `defaultCoreModelName` gated by runtime Foundation availability.
    /// Returns `nil` on any Mac where `FoundationModelService` can't
    /// actually serve the model, keeping the data layer honest so the
    /// chat-model fallback (and the AppConfiguration cleanup migration)
    /// don't have to chase the silent-invalid-default state.
    public static var defaultCoreModelNameIfAvailable: String? {
        FoundationModelService.isDefaultModelAvailable() ? defaultCoreModelName : nil
    }
}
