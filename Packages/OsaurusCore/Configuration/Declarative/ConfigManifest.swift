//
//  ConfigManifest.swift
//  osaurus
//
//  The single source of truth for the declarative configuration schema.
//  Every key of `OsaurusConfigDocument` is declared here exactly once,
//  with its type, example value, documentation comment, and (where
//  applicable) allowed values. Everything else derives from this table:
//
//   * `ConfigYAML` strict validation (`knownKeys`, list item required
//     keys, freeform-map value checks) — the enforced schema.
//   * `ConfigSchemaReference.text` — the model-facing YAML reference.
//   * `ConfigManifest.jsonSchema()` — a machine-readable JSON Schema for
//     the CLI / CI (`osaurus config schema --format json`,
//     `GET /admin/config/schema`).
//   * `ConfigDeclarativeDomain` search keywords — capability discovery.
//   * `ConfigManifest.exampleDocumentYAML` — a decodable document built
//     from the examples, pinned by tests so the manifest can never
//     drift from the Codable structs in either direction.
//
//  Adding a key to the document model means adding it HERE plus the
//  Codable field; the schema text, validation, and JSON schema follow
//  automatically.
//

import Foundation

// MARK: - Value specs

/// Scalar leaf type. Drives the JSON Schema `type` and documentation.
public enum ConfigScalarType: String, Sendable {
    case boolean
    case integer
    case number
    case string

    var jsonType: String {
        switch self {
        case .boolean: return "boolean"
        case .integer: return "integer"
        case .number: return "number"
        case .string: return "string"
        }
    }
}

/// Recursive shape of a document value.
public indirect enum ConfigValueSpec: Sendable {
    /// Scalar leaf. `example` is rendered verbatim in the schema
    /// reference. `allowed` enumerates legal values (JSON Schema enum).
    /// `nullable` marks keys where an explicit `null` clears an override.
    case scalar(ConfigScalarType, example: String, allowed: [String]? = nil, nullable: Bool = false)
    /// A list of scalars (`models`, `plugins`, ranking, UUID lists).
    case scalarList(ConfigScalarType, example: [String])
    case nullableScalarList(ConfigScalarType, example: [String])
    /// Fixed-key mapping — unknown keys are validation errors.
    case mapping([ConfigKeySpec])
    case nullableMapping([ConfigKeySpec])
    /// An object whose values may be arbitrary JSON, including nested nulls and arrays.
    case jsonObject(nullable: Bool)
    /// A list of fixed-key mappings. Items match existing entities by
    /// `requiredKey` (case-insensitive), which every item must carry.
    case entityList([ConfigKeySpec], requiredKey: String)
    /// Free-form map of user-chosen keys to scalars (`tools.enabled`).
    /// `allowedValues` constrains the VALUES (e.g. auto | ask | deny).
    case freeformMap(
        ConfigScalarType, allowedValues: [String]? = nil,
        exampleKey: String, exampleValue: String)
}

/// One named key inside a mapping / entity item.
public struct ConfigKeySpec: Sendable {
    public let key: String
    public let value: ConfigValueSpec
    /// Trailing comment on the key's first rendered line.
    public let comment: String?
    /// Continuation comment lines, rendered aligned under `comment`.
    public let moreComments: [String]

    public init(
        _ key: String, _ value: ConfigValueSpec,
        comment: String? = nil, moreComments: [String] = []
    ) {
        self.key = key
        self.value = value
        self.comment = comment
        self.moreComments = moreComments
    }
}

/// A retired top-level section still accepted on input.
public struct ConfigLegacySectionSpec: Sendable {
    public let name: String
    public let value: ConfigValueSpec
}

/// One top-level document section.
public struct ConfigSectionSpec: Sendable {
    public let id: ConfigSectionID
    /// Trailing comment on the section header line.
    public let comment: String?
    public let value: ConfigValueSpec

    public init(_ id: ConfigSectionID, comment: String? = nil, value: ConfigValueSpec) {
        self.id = id
        self.comment = comment
        self.value = value
    }
}

// MARK: - Manifest

public enum ConfigManifest {

    /// Supported document schema version.
    public static let version = 1

    /// Every section, in canonical render order. This table IS the schema.
    /// Server runtime settings were removed in scope reduction 2 and live in
    /// the Settings UI only, as does everything on the Chat and General
    /// pages that `chat` / `app` do not list.
    public static let sections: [ConfigSectionSpec] = [
        ConfigSectionSpec(
            .memory,
            comment: "cross-chat conversation memory — NOT the server prompt/KV cache (prompt-cache toggles live in Settings → Server, not here)",
            value: .mapping([
                ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                ConfigKeySpec(
                    "budget_tokens", .scalar(.integer, example: "1000"),
                    comment: "100..4000"),
                ConfigKeySpec(
                    "retention_days", .scalar(.integer, example: "180"),
                    comment: "0..3650 (0 = forever)"),
            ])),

        ConfigSectionSpec(
            .harnessRuntimes,
            comment: "external agent harnesses an agent can run on (Settings → Agent Runtimes)",
            value: .entityList(
                [
                    ConfigKeySpec(
                        "name", .scalar(.string, example: "Spotlight"),
                        comment: "agents name it in `runtime`; \"builtin\" is reserved"),
                    ConfigKeySpec(
                        "kind",
                        .scalar(.string, example: "pi_rpc", allowed: ConfigHarness.kindKeys),
                        comment: "claude_code | pi_rpc; required to create;",
                        moreComments: ["immutable after"]),
                    ConfigKeySpec(
                        "executable", .scalar(.string, example: "~/.local/bin/spotlight"),
                        comment: "command on PATH or a path; launching it is",
                        moreComments: ["HIGH RISK (runs a local program)"]),
                    ConfigKeySpec(
                        "arguments", .scalarList(.string, example: ["--mode", "rpc", "--session-id", "\"{chat_id}\""]),
                        comment: "replaces the list; {chat_id} {agent_id} {cwd}",
                        moreComments: ["{system_prompt_file} are filled per launch"]),
                    ConfigKeySpec(
                        "environment",
                        .freeformMap(.string, exampleKey: "PI_LOG_LEVEL", exampleValue: "info"),
                        comment: "plain values only (exported; never secrets);",
                        moreComments: ["merge; OSAURUS_* variables always win"]),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .defaultAgent,
            comment: "the built-in Default agent (the Orchestrator)",
            value: .mapping([
                ConfigKeySpec(
                    "name", .scalar(.string, example: "null", nullable: true),
                    comment: "renames the Default agent; null = \"Osaurus\" (switching agents is new_chat_agent)"),
                ConfigKeySpec(
                    "model", .scalar(.string, example: "null", nullable: true),
                    comment: "\"foundation\", local id, or \"<provider>/<model>\"",
                    moreComments: [
                        "(cloud ids need the provider prefix, e.g.",
                        "\"anthropic/claude-x\"; a bare cloud id is",
                        "auto-prefixed when unambiguous)",
                    ]),
                ConfigKeySpec(
                    "temperature", .scalar(.number, example: "null", nullable: true),
                    comment: "0..2 or null"),
                ConfigKeySpec("max_tokens", .scalar(.integer, example: "null", nullable: true)),
                ConfigKeySpec(
                    "system_prompt", .scalar(.string, example: "\"\""),
                    comment: "the persona"),
                ConfigKeySpec(
                    "runtime", .scalar(.string, example: "builtin"),
                    comment: "\"builtin\" or a harness_runtimes name"),
                ConfigKeySpec(
                    "claude_code", .mapping(ConfigManifest.claudeCodeKeys(includeConfigWrites: true)),
                    comment: "used when runtime is a claude_code harness"),
            ])),

        ConfigSectionSpec(
            .configurator,
            comment: "the built-in helper behind Osaurus questions and settings changes (Settings → Agents → Configurator; its name is fixed)",
            value: .mapping([
                ConfigKeySpec(
                    "model", .scalar(.string, example: "null", nullable: true),
                    comment: "same format as default_agent.model",
                    moreComments: ["null = use the Orchestrator's model"]),
                ConfigKeySpec(
                    "temperature", .scalar(.number, example: "null", nullable: true),
                    comment: "0..2 or null (the model's own default)"),
                ConfigKeySpec(
                    "system_prompt", .scalar(.string, example: "\"\""),
                    comment: "extra instructions after the built-in ones"),
            ])),

        ConfigSectionSpec(
            .activeAgent,
            comment: "which agent NEW chats open with: \"default\" or a custom agent's name (legacy key: active_agent)",
            value: .scalar(.string, example: "default")),

        ConfigSectionSpec(
            .modelDefaults,
            comment: "model roles from Models → Model Defaults (the chat's own model is per agent: default_agent.model / agents[].model)",
            value: .mapping([
                ConfigKeySpec(
                    "core_model", .scalar(.string, example: "foundation", nullable: true),
                    comment: "memory, chat titles, follow-ups, transcription cleanup; same format as default_agent.model",
                    moreComments: ["null = use the chat's model"]),
                ConfigKeySpec(
                    "compaction_model", .scalar(.string, example: "null", nullable: true),
                    comment: "summarizes older messages near the context limit",
                    moreComments: ["null = use the chat's model"]),
            ])),

        ConfigSectionSpec(
            .chat,
            comment: "everyday Chat page switches, plus the global context window cap (Top P and Max Tool Attempts stay in Settings)",
            value: .mapping([
                ConfigKeySpec(
                    "smooth_streaming", .scalar(.boolean, example: "true"),
                    comment: "pace the visible reveal evenly"),
                ConfigKeySpec(
                    "group_activity", .scalar(.boolean, example: "true"),
                    comment: "Group Thinking & Tool Activity into one \"Worked for …\" row"),
                ConfigKeySpec(
                    "expand_thinking", .scalar(.boolean, example: "false"),
                    comment: "Expand Thinking While Streaming"),
                ConfigKeySpec(
                    "spell_check", .scalar(.boolean, example: "false"),
                    comment: "Check Spelling While Typing"),
                ConfigKeySpec(
                    "auto_titles", .scalar(.boolean, example: "true"),
                    comment: "Automatically Name Chats"),
                ConfigKeySpec(
                    "follow_up_suggestions", .scalar(.boolean, example: "true"),
                    comment: "Suggest Follow-Up Questions"),
                ConfigKeySpec(
                    "clipboard_monitoring", .scalar(.boolean, example: "true"),
                    comment: "offer copied text when the hotkey opens chat"),
                ConfigKeySpec(
                    "keep_mac_awake", .scalar(.boolean, example: "true"),
                    comment: "Keep Mac Awake While Agents Run"),
                ConfigKeySpec(
                    "context_length_cap", .scalar(.integer, example: "null", nullable: true),
                    comment: "global Context Window Cap in tokens; null follows each model",
                    moreComments: [
                        "2048...4194304; only lowers a model's window",
                        "a custom agent can set a lower cap in generation_settings.context_length_cap",
                    ]),
            ])),

        ConfigSectionSpec(
            .app,
            comment: "app basics from Settings → General (dock icon, updates, and reset stay in Settings)",
            value: .mapping([
                ConfigKeySpec(
                    "hotkey", .scalar(.string, example: "\"cmd+;\"", nullable: true),
                    comment: "Global Hotkey: cmd/shift/option/ctrl + one key, e.g. \"cmd+shift+o\"",
                    moreComments: ["null = no hotkey"]),
                ConfigKeySpec("start_at_login", .scalar(.boolean, example: "false")),
                ConfigKeySpec(
                    "show_notifications", .scalar(.boolean, example: "true"),
                    comment: "toasts for background tasks and events"),
            ])),

        ConfigSectionSpec(
            .agents,
            comment: "custom agents (never the Default agent)",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "Research Agent")),
                    ConfigKeySpec(
                        "template", .scalar(.string, example: "researcher", nullable: true),
                        comment: "optional starter: coder | researcher | writer | assistant | productivity",
                        moreComments: ["(fills system_prompt when omitted; missing description is generated by the core model before plan/apply)"]),
                    ConfigKeySpec(
                        "description", .scalar(.string, example: "Researches sources for questions requiring evidence and citations."),
                        comment: "required on create; one line, 1..160 characters and at most 1024 UTF-8 bytes"),
                    ConfigKeySpec("system_prompt", .scalar(.string, example: "\"\"")),
                    ConfigKeySpec(
                        "avatar", .scalar(.string, example: "green"),
                        comment: "mascot: " + AgentMascot.allCases.map(\.rawValue).joined(separator: " | ")
                            + "; \"\" = the name's initial"),
                    ConfigKeySpec(
                        "model", .scalar(.string, example: "null", nullable: true),
                        comment: "same format as default_agent.model; omitted = the Orchestrator's model"),
                    ConfigKeySpec(
                        "model_locked", .scalar(.boolean, example: "false"),
                        comment: "true: chats always run on model, the chat picker is fixed,",
                        moreComments: ["and a missing model fails instead of falling back"]),
                    ConfigKeySpec(
                        "temperature", .scalar(.number, example: "null", nullable: true),
                        comment: "0..2"),
                    ConfigKeySpec(
                        "max_tokens", .scalar(.integer, example: "null", nullable: true)),
                    ConfigKeySpec("show_response_metrics", .scalar(.boolean, example: "false")),
                    ConfigKeySpec(
                        "follow_up_suggestions", .scalar(.boolean, example: "true"),
                        comment: "false hides follow-up suggestions in this agent's chats; chat.follow_up_suggestions still gates all agents"),
                    ConfigKeySpec(
                        "quick_actions",
                        .entityList(
                            [
                                ConfigKeySpec(
                                    "label", .scalar(.string, example: "Plan My Meals"),
                                    comment: "button text, 1-4 words, Title Case"),
                                ConfigKeySpec(
                                    "prompt", .scalar(.string, example: "Plan my meals for the next 7 days."),
                                    comment: "fills the composer when tapped"),
                                ConfigKeySpec(
                                    "icon", .scalar(.string, example: "fork.knife"),
                                    comment: "SF Symbol; one not in the symbol catalog becomes sparkles"),
                            ], requiredKey: "label"),
                        comment: "Action Bar starters. From chat: ADD ONLY, at most 4 per apply and 8 per agent;",
                        moreComments: [
                            "duplicates skipped, nothing removed or replaced (removing is General → Action Bar).",
                            "Other callers set the list exactly; [] restores the defaults.",
                        ]),
                    ConfigKeySpec(
                        "generation_settings", .nullableMapping(agentGenerationKeys),
                        comment: "replaces advanced overrides; absent preserves, null clears"),
                    ConfigKeySpec(
                        "capabilities",
                        .mapping([
                            ConfigKeySpec("tools_enabled", .scalar(.boolean, example: "true")),
                            ConfigKeySpec("memory_enabled", .scalar(.boolean, example: "true")),
                            ConfigKeySpec(
                                "search_memory_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "web_search_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "knowledge_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "knowledge_collection_ids",
                                .scalarList(.string, example: []),
                                comment: "UUIDs; needed for knowledge tools"),
                            ConfigKeySpec("db_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "self_scheduling_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "computer_use_enabled", .scalar(.boolean, example: "false"),
                                comment: "HIGH RISK"),
                            ConfigKeySpec(
                                "browser_use_enabled", .scalar(.boolean, example: "false"),
                                comment: "HIGH RISK"),
                            ConfigKeySpec(
                                "image_enabled", .scalar(.boolean, example: "false"),
                                comment: "image generation/editing (needs an installed image model)"),
                            ConfigKeySpec("speak_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "render_chart_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec(
                                "calculator_enabled", .scalar(.boolean, example: "false"),
                                comment: "exact arithmetic tool; enable for agents that work with numbers",
                                moreComments: ["(finance, budgets, invoices, data analysis, unit conversions)"]),
                            ConfigKeySpec(
                                "redaction_tools_enabled", .scalar(.boolean, example: "false"),
                                comment: "detect_pii + redact_file in host-folder chats (PII scrubbing)"),
                            ConfigKeySpec(
                                "task_checklist_enabled", .scalar(.boolean, example: "true"),
                                comment: "todo checklist + complete; default on"),
                            ConfigKeySpec(
                                "clarify_enabled", .scalar(.boolean, example: "true"),
                                comment: "ask the user a question mid-task; default on"),
                            ConfigKeySpec(
                                "artifacts_enabled", .scalar(.boolean, example: "true"),
                                comment: "share_artifact file cards in chat; default on"),
                            ConfigKeySpec(
                                "skills_enabled", .scalar(.boolean, example: "false"),
                                comment: "skills listed in the prompt + add_skill from the catalog; default off",
                                moreComments: ["(off: skills are still found and loaded on demand)"]),
                            ConfigKeySpec(
                                "code_mode_enabled", .scalar(.boolean, example: "false"),
                                comment: "Code Mode: chats start on the lean coding setup, in the folder or sandbox",
                                moreComments: ["(default on for the Builder teammate, off otherwise)"]),
                            ConfigKeySpec(
                                "relay_enabled", .scalar(.boolean, example: "false"),
                                comment: "remote access: the agent relay forwards to this agent",
                                moreComments: ["(HIGH RISK: reachable from outside)"]),
                            ConfigKeySpec(
                                "apple_apps", .scalarList(.string, example: ["calendar", "reminders"]),
                                comment: "built-in Apple app tools this agent may use; list REPLACES the set",
                                moreComments: [
                                    "(calendar | reminders | contacts | notes | mail | messages |",
                                    " maps | music | shortcuts; [] disables all;",
                                    " macOS asks the user for the app's permission on first use)",
                                ]),
                        ]),
                        comment: "only provided keys change"),
                    ConfigKeySpec(
                        "tools",
                        .mapping([
                            ConfigKeySpec(
                                "mode", .scalar(.string, example: "manual", allowed: ["auto", "manual"]),
                                comment: "auto = RAG-picked, manual = only `enabled`"),
                            ConfigKeySpec(
                                "enabled", .scalarList(.string, example: ["get_current_time", "web_search"]),
                                comment: "tool names; MCP/plugin tools go under mcp_servers / plugins"),
                            ConfigKeySpec(
                                "policies",
                                .freeformMap(
                                    .string, allowedValues: ["auto", "ask", "deny", "default"],
                                    exampleKey: "file_write", exampleValue: "ask"),
                                comment: "this agent's own policy per tool; default clears it;",
                                moreComments: ["a global deny still wins (auto is HIGH RISK)"]),
                        ]),
                        comment: "per-agent tool selection and policies"),
                    ConfigKeySpec(
                        "mcp_servers",
                        .mapping([
                            ConfigKeySpec("enabled", .scalarList(.string, example: [])),
                            ConfigKeySpec("disabled", .scalarList(.string, example: [])),
                        ]),
                        comment: "MCP server NAMES; enabled adds all its tools, disabled removes them"),
                    ConfigKeySpec(
                        "plugins",
                        .mapping([
                            ConfigKeySpec("enabled", .scalarList(.string, example: [])),
                            ConfigKeySpec("disabled", .scalarList(.string, example: [])),
                        ]),
                        comment: "plugin registry ids; same semantics as mcp_servers"),
                    ConfigKeySpec(
                        "skills", .scalarList(.string, example: ["code-review"]),
                        comment: "skill allow-list by name or slug; the list REPLACES the set;",
                        moreComments: ["null = every installed skill (the default); [] = none"]),
                    ConfigKeySpec(
                        "plugin_instructions",
                        .freeformMap(.string, exampleKey: "osaurus.notes", exampleValue: "\"\""),
                        comment: "plugin id -> extra instructions for that plugin's tools"),
                    ConfigKeySpec(
                        "sandbox",
                        .mapping([
                            ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                            ConfigKeySpec(
                                "network_enabled", .scalar(.boolean, example: "true"),
                                comment: "outbound network for this agent's sandbox commands"),
                            ConfigKeySpec(
                                "allowed_domains", .scalarList(.string, example: []),
                                comment: "egress allowlist; empty = unrestricted"),
                            ConfigKeySpec("max_commands_per_turn", .scalar(.integer, example: "10")),
                            ConfigKeySpec(
                                "background_process_enabled", .scalar(.boolean, example: "false")),
                            ConfigKeySpec("plugin_create", .scalar(.boolean, example: "true")),
                        ]),
                        comment: "autonomous code execution sandbox"),
                    ConfigKeySpec(
                        "subagents",
                        .mapping([
                            ConfigKeySpec(
                                "enabled", .scalar(.boolean, example: "false"),
                                comment: "exposes spawn tools to this agent"),
                            ConfigKeySpec(
                                "agents", .scalarList(.string, example: []),
                                comment: "agent NAMES this agent may spawn"),
                            ConfigKeySpec(
                                "models", .scalarList(.string, example: []),
                                comment: "deprecated, ignored: spawning by model id was removed"),
                        ]),
                        comment: "per-agent delegation (Default agent uses `delegation`)"),
                    ConfigKeySpec(
                        "orchestrator_spawnable", .scalar(.boolean, example: "true"),
                        comment: "creation only: false keeps a new agent out of the",
                        moreComments: ["Orchestrator's delegation list; ignored when patching"]),
                    ConfigKeySpec(
                        "working_folder", .scalar(.string, example: "null", nullable: true),
                        comment: "folder PATH hint; attached when it exists locally,",
                        moreComments: ["otherwise the apply asks the user to pick it"]),
                    ConfigKeySpec(
                        "working_folder_read_only", .scalar(.boolean, example: "false"),
                        comment: "true: the agent reads and searches its folder but never",
                        moreComments: ["writes, edits, copies, undoes, redacts, or runs commands there"]),
                    ConfigKeySpec(
                        "source_template", .scalar(.string, example: "\"\""),
                        comment: "provenance: agent template this agent came from"),
                    ConfigKeySpec(
                        "workflows", .scalarList(.string, example: []),
                        comment: "installed workflow NAMES this agent may call (as workflow_<slug> tools);",
                        moreComments: ["list REPLACES the set; [] turns them off; installing stays in Main window → Workflows"]),
                    ConfigKeySpec(
                        "runtime", .scalar(.string, example: "builtin"),
                        comment: "\"builtin\" or a harness_runtimes name; a harness",
                        moreComments: ["runs this agent's chats (HIGH RISK: local program)"]),
                    ConfigKeySpec(
                        "claude_code", .mapping(ConfigManifest.claudeCodeKeys(includeConfigWrites: false)),
                        comment: "used when runtime is a claude_code harness"),
                    ConfigKeySpec(
                        "shared_tool_approval",
                        .mapping([
                            ConfigKeySpec(
                                "mode", .scalar(.string, example: "deny", allowed: ["deny", "ask_owner"]),
                                comment: "deny | ask_owner"),
                            ConfigKeySpec(
                                "timeout_seconds", .scalar(.integer, example: "600"),
                                comment: "30..86400; declined when the owner doesn't answer"),
                        ]),
                        comment: "a teammate / remote caller hits an ask tool on this shared agent:",
                        moreComments: ["deny fails the call; ask_owner waits for your approval"]),
                    ConfigKeySpec(
                        "tool_approvals",
                        .scalar(.string, example: "use_global", allowed: AgentToolApprovalMode.allCases.map(\.rawValue)),
                        comment: "approval cards for this agent's ask tools: use_global follows",
                        moreComments: [
                            "Auto-Allow All Tool Calls; ask always shows them; never_ask skips them",
                            "(HIGH RISK; deny, send/delete, config changes, delegation still ask)",
                        ]),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .tools,
            comment: "global tool enablement / permission policies",
            value: .mapping([
                ConfigKeySpec(
                    "enabled",
                    .freeformMap(.boolean, exampleKey: "web_search", exampleValue: "true")),
                ConfigKeySpec(
                    "policies",
                    .freeformMap(
                        .string, allowedValues: ["auto", "ask", "deny"],
                        exampleKey: "file_write", exampleValue: "ask"),
                    comment: "auto | ask | deny (auto is HIGH RISK)"),
            ])),

        ConfigSectionSpec(
            .delegation,
            comment: "Orchestrator delegation: who it may spawn, permission, worker limits",
            value: .mapping([
                ConfigKeySpec("local_text_enabled", .scalar(.boolean, example: "true")),
                ConfigKeySpec(
                    "spawnable_agents", .scalarList(.string, example: []),
                    comment: "custom agent NAMES the Orchestrator may spawn;",
                    moreComments: [
                        "REPLACES the whole pool: list every agent to keep;",
                        "[] empties it (HIGH RISK: no hand-offs)",
                    ]),
                ConfigKeySpec(
                    "spawnable_workspace_agents", .scalarList(.string, example: []),
                    comment: "teammates' shared agents as Name@Workspace or",
                    moreComments: ["<workspace_id>:<0x-address>; replaces the pool"]),
                ConfigKeySpec(
                    "workspace_auto_join",
                    .freeformMap(.boolean, exampleKey: "<workspace name or id>", exampleValue: "true"),
                    comment: "false stops that workspace's shared agents joining",
                    moreComments: ["the pool (default true); merge"]),
                ConfigKeySpec(
                    "permission_defaults",
                    .freeformMap(
                        .string, allowedValues: ConfigAppBehaviorEnums.permissionPolicies,
                        exampleKey: "spawn", exampleValue: "always_allow"),
                    comment: "kind id (spawn | spawn_workspace | image | video |",
                    moreComments: [
                        "computer_use | browser_use) -> ask |",
                        "deny | always_allow; merge",
                    ]),
                ConfigKeySpec(
                    "budget_max_tokens", .scalar(.integer, example: "8192"),
                    comment: "256..65536 per worker turn"),
                ConfigKeySpec(
                    "budget_max_turns", .scalar(.integer, example: "24"),
                    comment: "1..100 tool-call rounds per worker"),
                ConfigKeySpec(
                    "budget_max_seconds", .scalar(.integer, example: "900"),
                    comment: "15..3600"),
                ConfigKeySpec(
                    "budget_max_parallel_spawns", .scalar(.integer, example: "3"),
                    comment: "1..32 local workers at once (mirrors Server Concurrent Sessions)"),
                ConfigKeySpec(
                    "budget_max_remote_parallel_spawns", .scalar(.integer, example: "8"),
                    comment: "1..32 remote workers at once (independent of local capacity)"),
                ConfigKeySpec(
                    "ram_safety_preflight", .scalar(.boolean, example: "true"),
                    comment: "false skips the RAM preflight (HIGH RISK)"),
                ConfigKeySpec(
                    "coexistence_enabled", .scalar(.boolean, example: "false"),
                    comment: "legacy compatibility key; no effect (local_text_enabled=false keeps parent loaded)"),
                ConfigKeySpec(
                    "helpers",
                    .freeformMap(.boolean, exampleKey: "computer", exampleValue: "false"),
                    comment: "built-in helper (" + ConfigAppBehaviorEnums.helperIds.joined(separator: " | ")
                        + ") -> on/off; merge"),
                ConfigKeySpec(
                    "confirm_before_delegating", .scalar(.boolean, example: "false"),
                    comment: "each run_workflow hand-off waits for the user in the chat"),
                ConfigKeySpec(
                    "save_decisions", .scalar(.boolean, example: "true"),
                    comment: "keep the user's answers in a local file for training"),
            ])),

        ConfigSectionSpec(
            .commands,
            comment: "user template slash commands (built-ins stay)",
            value: .entityList(
                [
                    ConfigKeySpec(
                        "name", .scalar(.string, example: "summarize"),
                        comment: "invoke as /name"),
                    ConfigKeySpec("description", .scalar(.string, example: "\"\"")),
                    ConfigKeySpec(
                        "icon", .scalar(.string, example: "text.bubble"),
                        comment: "SF Symbol name"),
                    ConfigKeySpec(
                        "template",
                        .scalar(.string, example: "Summarize the conversation so far."),
                        comment: "prompt text; required to create"),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .knowledgeCollections,
            comment: "knowledge collection registry (documents are content)",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "Team Docs")),
                    ConfigKeySpec(
                        "folder_path", .scalar(.string, example: "~/Documents/TeamDocs"),
                        comment: "existing directory; ~ expands; required to",
                        moreComments: ["create; immutable after (recreate to move)"]),
                    ConfigKeySpec("summary", .scalar(.string, example: "\"\"")),
                    ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                    ConfigKeySpec(
                        "include_globs", .scalarList(.string, example: []),
                        comment: "replaces the list"),
                    ConfigKeySpec(
                        "exclude_globs", .scalarList(.string, example: []),
                        comment: "replaces the list"),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .channels,
            comment: "channels: what each receives (allowlists), who answers (routing), what it sends (write_*, posting)",
            value: .mapping([
                ConfigKeySpec(
                    "write_enabled", .scalar(.boolean, example: "true"),
                    comment: "global kill switch over EVERY channel send;",
                    moreComments: ["re-enabling is HIGH RISK"]),
                ConfigKeySpec(
                    "discord",
                    .mapping(
                        ConfigManifestChannelExtras.platformKeys(
                            spaceComment: "configured guild ids;",
                            includeBotTokenRef: true,
                            accountIdExample: "discord-<id>"))),
                ConfigKeySpec(
                    "slack",
                    .mapping(
                        ConfigManifestChannelExtras.platformKeys(
                            spaceComment: "configured team ids;",
                            includeBotTokenRef: true,
                            includeAppTokenRef: true,
                            accountIdExample: "slack-<team id>"))),
                ConfigKeySpec(
                    "telegram",
                    .mapping(
                        ConfigManifestChannelExtras.platformKeys(
                            spaceComment: nil,
                            includeBotTokenRef: true,
                            accountIdExample: "telegram-<id>"))),
                ConfigKeySpec(
                    "imessage",
                    .mapping(ConfigManifestChannelExtras.platformKeys(spaceComment: nil))),
                ConfigKeySpec(
                    "whatsapp",
                    .mapping(ConfigManifestChannelExtras.platformKeys(spaceComment: nil))),
                ConfigKeySpec("email", .mapping(ConfigManifestChannelExtras.emailKeys)),
                ConfigKeySpec(
                    "connections",
                    .entityList(
                        [
                            ConfigKeySpec(
                                "connection", .scalar(.string, example: "Ops bridge"),
                                comment: "n8n / custom HTTP connection name or id"),
                            ConfigManifestChannelExtras.routingKey,
                        ],
                        requiredKey: "connection"),
                    comment: "routing for n8n / custom HTTP connections (created in Settings)"),
            ])),

        ConfigSectionSpec(
            .mcpServers,
            comment: "user-added MCP servers (plugin-owned stay put)",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "GitHub")),
                    ConfigKeySpec(
                        "transport",
                        .scalar(
                            .string, example: "http",
                            allowed: ["http", "stdio"]),
                        comment: "http | stdio; immutable after create;",
                        moreComments: ["stdio launches a local process (HIGH RISK)"]),
                    ConfigKeySpec(
                        "url", .scalar(.string, example: "https://api.example.com/mcp"),
                        comment: "http transport only"),
                    ConfigKeySpec(
                        "auth",
                        .scalar(
                            .string, example: "none",
                            allowed: ["none", "bearer", "oauth"]),
                        comment: "none | bearer | oauth (http only;",
                        moreComments: ["finish auth in Settings)"]),
                    ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                    ConfigKeySpec(
                        "command", .scalar(.string, example: "\"\""),
                        comment: "stdio executable; required to create stdio"),
                    ConfigKeySpec(
                        "args", .scalarList(.string, example: []),
                        comment: "replaces the list"),
                    ConfigKeySpec(
                        "env",
                        .freeformMap(.string, exampleKey: "NODE_ENV", exampleValue: "production"),
                        comment: "plain env only; secret values are set in",
                        moreComments: ["Settings and never appear here; merge"]),
                    ConfigKeySpec(
                        "working_directory", .scalar(.string, example: "\"\""),
                        comment: "stdio cwd; \"\" = default"),
                    ConfigKeySpec(
                        "execution_host",
                        .scalar(
                            .string, example: "sandbox",
                            allowed: ["sandbox", "host"]),
                        comment: "sandbox | host (host is HIGH RISK)"),
                    ConfigKeySpec(
                        "token_ref", .scalar(.string, example: "env:MCP_BEARER_TOKEN"),
                        comment: "write-only (http): env:VAR or",
                        moreComments: [
                            "keychain:service/account; the bearer token is",
                            "read from there at apply and stored in the",
                            "Keychain — never exported",
                        ]),
                    ConfigKeySpec(
                        "secret_env_refs",
                        .freeformMap(.string, exampleKey: "API_TOKEN", exampleValue: "env:MY_TOKEN"),
                        comment: "write-only (stdio): env KEY -> secret ref;",
                        moreComments: [
                            "values are read at apply and stored in the",
                            "Keychain; keys become secret env — never exported",
                        ]),
                    ConfigKeySpec(
                        "secret_header_refs",
                        .freeformMap(.string, exampleKey: "X-API-Key", exampleValue: "keychain:com.example/api-key"),
                        comment: "write-only (http): request header -> secret ref;",
                        moreComments: [
                            "values are read at apply and stored in the",
                            "Keychain; headers become secret headers — never exported",
                        ]),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .models,
            comment: "desired installed local MLX models (HF repo ids) — listing an id that isn't installed STARTS its download; hiding a model from the API is Settings → Server, not this list",
            value: .scalarList(.string, example: ["mlx-community/Qwen2.5-7B-Instruct-4bit"])),

        ConfigSectionSpec(
            .plugins,
            comment: "desired installed plugins (registry ids)",
            value: .scalarList(.string, example: ["osaurus.weather"])),

        ConfigSectionSpec(
            .providers,
            comment: "cloud LLM providers",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "Anthropic")),
                    ConfigKeySpec(
                        "provider",
                        .scalar(
                            .string, example: "anthropic",
                            allowed: [
                                "anthropic", "openai", "codex_oauth", "azure_openai",
                                "google", "xai", "deepseek", "openrouter",
                                "ollama", "custom", "osaurus_agent",
                            ]),
                        comment: "anthropic | openai | codex_oauth | azure_openai |",
                        moreComments: [
                            "google | xai | deepseek | openrouter |",
                            "ollama | custom | osaurus_agent",
                            "required to create; immutable after",
                        ]),
                    ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                    ConfigKeySpec("auto_connect", .scalar(.boolean, example: "true")),
                    ConfigKeySpec(
                        "set_api_key", .scalar(.boolean, example: "true"),
                        comment: "request flag: opens the secure credential",
                        moreComments: [
                            "sheet during apply to set/rotate the key,",
                            "even when credentials already exist.",
                            "Never exported; secrets never in YAML.",
                        ]),
                    ConfigKeySpec(
                        "api_key_ref", .scalar(.string, example: "env:ANTHROPIC_API_KEY"),
                        comment: "write-only: env:VAR or keychain:service/account;",
                        moreComments: [
                            "the key is read from there at apply and stored",
                            "in the Keychain — never exported. Non-interactive",
                            "alternative to set_api_key (use one, not both).",
                        ]),
                    ConfigKeySpec(
                        "host", .scalar(.string, example: "api.anthropic.com"),
                        comment: "create-only: changing an existing provider's",
                        moreComments: [
                            "endpoint under a stored credential is refused —",
                            "the user edits it in Settings → Providers",
                        ]),
                    ConfigKeySpec(
                        "protocol",
                        .scalar(
                            .string, example: "https",
                            allowed: ["http", "https"]),
                        comment: "create-only"),
                    ConfigKeySpec(
                        "port", .scalar(.integer, example: "null", nullable: true),
                        comment: "create-only; null = protocol default"),
                    ConfigKeySpec(
                        "base_path", .scalar(.string, example: "/v1"),
                        comment: "create-only"),
                    ConfigKeySpec(
                        "timeout_seconds", .scalar(.number, example: "60"),
                        comment: "1..600"),
                    ConfigKeySpec("disable_timeout", .scalar(.boolean, example: "false")),
                    ConfigKeySpec(
                        "manual_model_ids", .scalarList(.string, example: []),
                        comment: "pinned model ids (Azure deployments);",
                        moreComments: ["replaces the list"]),
                ],
                requiredKey: "name")),

        ConfigSectionSpec(
            .searchProviders,
            value: .mapping([
                ConfigKeySpec(
                    "ranking",
                    .scalarList(.string, example: ["tavily", "ddg_scrape"]),
                    comment: "fallback order, first = primary"),
                ConfigKeySpec(
                    "providers",
                    .entityList(
                        [
                            ConfigKeySpec(
                                "id", .scalar(.string, example: "tavily"),
                                comment: "keyed providers need the API key in Settings"),
                            ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                        ],
                        requiredKey: "id")),
            ])),

        ConfigSectionSpec(
            .automations,
            comment: "automations: a trigger (schedule, folder, webhook, rss, sse, run_failed, app, mac_app) that runs an installed workflow, one tool-less model answer (instructions alone), or a CUSTOM agent for tool work; channel messages are channels.<platform>.routing",
            value: .entityList(ConfigManifestEventKeys.itemKeys, requiredKey: "name")),
    ]

    /// Pre-automations sections still accepted on input (translated to
    /// `automations:` before planning). Validated like any section; never
    /// rendered in the schema reference, JSON schema, or example.
    static let legacySections: [ConfigLegacySectionSpec] = [
        ConfigLegacySectionSpec(
            name: "events",
            value: .entityList(ConfigManifestEventKeys.itemKeys, requiredKey: "name")),
        ConfigLegacySectionSpec(
            name: "schedules",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "Morning news")),
                    ConfigKeySpec(
                        "agent", .scalar(.string, example: "Research Agent"),
                        comment:
                            "custom agent name (never \"default\"), or a shared workspace agent as <workspaceId>:<0x-address>"
                    ),
                    ConfigKeySpec(
                        "instructions", .scalar(.string, example: "Summarize the news.")),
                    ConfigKeySpec(
                        "frequency",
                        .scalar(
                            .string, example: "daily",
                            allowed: [
                                "once", "every_n_minutes", "hourly", "daily",
                                "weekly", "monthly", "yearly", "cron",
                            ]),
                        comment: "once | every_n_minutes | hourly | daily |",
                        moreComments: ["weekly | monthly | yearly | cron"]),
                    ConfigKeySpec(
                        "frequency_value", .scalar(.string, example: "null", nullable: true),
                        comment: "once: ISO8601; every_n_minutes: >=5;",
                        moreComments: [
                            "weekly: MON..SUN; monthly: 1..28;",
                            "yearly: MM-DD; cron: expression",
                        ]),
                    ConfigKeySpec(
                        "frequency_time_of_day", .scalar(.string, example: "\"08:00\""),
                        comment: "HH:mm for daily/weekly/monthly/yearly"),
                    ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                ],
                requiredKey: "name")),

        ConfigLegacySectionSpec(
            name: "watchers",
            value: .entityList(
                [
                    ConfigKeySpec("name", .scalar(.string, example: "Downloads sorter")),
                    ConfigKeySpec(
                        "agent", .scalar(.string, example: "Research Agent"),
                        comment: "custom agent name, or a shared workspace agent as <workspaceId>:<0x-address>"
                    ),
                    ConfigKeySpec(
                        "instructions", .scalar(.string, example: "Organize new files.")),
                    ConfigKeySpec(
                        "path", .scalar(.string, example: "~/Downloads"),
                        comment: "existing directory; ~ expands"),
                    ConfigKeySpec("recursive", .scalar(.boolean, example: "false")),
                    ConfigKeySpec(
                        "responsiveness",
                        .scalar(
                            .string, example: "balanced",
                            allowed: [
                                "fast", "balanced", "patient", "relaxed",
                                "deferred", "extended",
                            ]),
                        comment: "fast | balanced | patient | relaxed |",
                        moreComments: ["deferred | extended"]),
                    ConfigKeySpec("enabled", .scalar(.boolean, example: "true")),
                ],
                requiredKey: "name")),
    ]

    /// Retired `channels.<platform>` keys still accepted on input
    /// (translated to the platform's default `automations:` entry).
    static let legacyChannelPlatformKeys: Set<String> = [
        "inbound_enabled", "inbound_agent", "require_mention", "continue_threads", "auto_reply_enabled",
    ]

    static func claudeCodeKeys(includeConfigWrites: Bool) -> [ConfigKeySpec] {
        var keys = [
            ConfigKeySpec(
                "model", .scalar(.string, example: "sonnet"),
                comment: "sonnet | opus | fable | haiku | a full model id"),
            ConfigKeySpec(
                "effort", .scalar(.string, example: "default", allowed: ConfigHarness.effortKeys),
                comment: "default | low | medium | high | xhigh | max"),
            ConfigKeySpec(
                "mode", .scalar(.string, example: "agent", allowed: ConfigHarness.modeKeys),
                comment: "agent | text_only"),
            ConfigKeySpec(
                "allow_writes", .scalar(.boolean, example: "false"),
                comment: "file edits, limited to the chat folder"),
            ConfigKeySpec(
                "allow_shell", .scalar(.boolean, example: "false"),
                comment: "HIGH RISK: unconfined shell on this Mac"),
            ConfigKeySpec(
                "osaurus_tools", .scalar(.boolean, example: "true"),
                comment: "this agent's Osaurus tools over MCP"),
        ]
        if includeConfigWrites {
            keys.append(
                ConfigKeySpec(
                    "allow_osaurus_config_writes", .scalar(.boolean, example: "false"),
                    comment: "HIGH RISK: osaurus_config (Default agent only)"))
        }
        return keys
    }

    private static let agentGenerationKeys: [ConfigKeySpec] = [
        ConfigKeySpec("top_p", .scalar(.number, example: "null", nullable: true)),
        ConfigKeySpec("top_k", .scalar(.integer, example: "null", nullable: true)),
        ConfigKeySpec("min_p", .scalar(.number, example: "null", nullable: true)),
        ConfigKeySpec("repetition_penalty", .scalar(.number, example: "null", nullable: true)),
        ConfigKeySpec("frequency_penalty", .scalar(.number, example: "null", nullable: true)),
        ConfigKeySpec("presence_penalty", .scalar(.number, example: "null", nullable: true)),
        ConfigKeySpec("seed", .scalar(.integer, example: "null", nullable: true)),
        ConfigKeySpec("stop", .nullableScalarList(.string, example: [])),
        ConfigKeySpec("enable_thinking", .scalar(.boolean, example: "null", nullable: true)),
        ConfigKeySpec("reasoning_effort", .scalar(.string, example: "null", nullable: true)),
        ConfigKeySpec("template_kwargs", .jsonObject(nullable: true)),
        ConfigKeySpec("speculative_decoding", .scalar(.boolean, example: "null", nullable: true)),
        ConfigKeySpec(
            "keep_cache_in_ram", .scalar(.boolean, example: "null", nullable: true),
            comment: "host-only: null inherits Server, false uses SSD cache, true keeps KV cache in RAM"
        ),
        ConfigKeySpec(
            "expert_offload_mode", .scalar(.string, example: "null", nullable: true),
            comment: "host-only TREX MoE expert SSD offload: null inherits Server, auto/off/on"
        ),
        ConfigKeySpec(
            "expert_offload_percent", .scalar(.integer, example: "null", nullable: true),
            comment: "host-only TREX routed expert SSD offload percentage (0...100) when expert_offload_mode is on"
        ),
        ConfigKeySpec(
            "context_length_cap", .scalar(.integer, example: "null", nullable: true),
            comment: "per-agent context window cap in tokens; null inherits",
            moreComments: [
                "2048...4194304",
                "effective window is min(this, chat.context_length_cap, the model window)",
            ]),
    ]

    // MARK: - Derived: strict validation tables

    /// Keys allowed in each mapping of the document, addressed by a
    /// dotted path (`""` = root, `"agents[]"` = one agents item, ...).
    public static let knownKeys: [String: Set<String>] = {
        var out: [String: Set<String>] = [
            "": Set(sections.map { $0.id.rawValue } + legacySections.map(\.name) + ["version"])
        ]
        for section in sections {
            collectKnownKeys(path: section.id.rawValue, value: section.value, into: &out)
        }
        for section in legacySections {
            collectKnownKeys(path: section.name, value: section.value, into: &out)
        }
        for platform in ConfigChannelPlatform.allCases {
            out["channels.\(platform.rawValue)", default: []].formUnion(legacyChannelPlatformKeys)
        }
        for path in out.keys where path.hasSuffix(".claude_code") {
            out[path]?.formUnion(AgentClaudeCodeEntry.importAliases.keys)
        }
        return out
    }()

    private static func collectKnownKeys(
        path: String, value: ConfigValueSpec, into out: inout [String: Set<String>]
    ) {
        switch value {
        case .scalar, .scalarList, .nullableScalarList, .freeformMap, .jsonObject:
            return
        case .mapping(let keys), .nullableMapping(let keys):
            out[path] = Set(keys.map { $0.key })
            for key in keys {
                collectKnownKeys(path: "\(path).\(key.key)", value: key.value, into: &out)
            }
        case .entityList(let keys, _):
            out["\(path)[]"] = Set(keys.map { $0.key })
            for key in keys {
                collectKnownKeys(path: "\(path)[].\(key.key)", value: key.value, into: &out)
            }
        }
    }

    /// List paths whose items must each carry the given required key.
    public static let listItemRequiredKey: [String: String] = {
        var out: [String: String] = [:]
        for section in sections {
            collectRequiredKeys(path: section.id.rawValue, value: section.value, into: &out)
        }
        for section in legacySections {
            collectRequiredKeys(path: section.name, value: section.value, into: &out)
        }
        return out
    }()

    private static func collectRequiredKeys(
        path: String, value: ConfigValueSpec, into out: inout [String: String]
    ) {
        switch value {
        case .scalar, .scalarList, .nullableScalarList, .freeformMap, .jsonObject:
            return
        case .mapping(let keys), .nullableMapping(let keys):
            for key in keys {
                collectRequiredKeys(path: "\(path).\(key.key)", value: key.value, into: &out)
            }
        case .entityList(let keys, let requiredKey):
            out[path] = requiredKey
            for key in keys {
                collectRequiredKeys(path: "\(path)[].\(key.key)", value: key.value, into: &out)
            }
        }
    }

    /// Freeform-map value constraints, addressed by the dotted path of the
    /// freeform key (e.g. `"tools.policies"` -> auto | ask | deny).
    public static let freeformValueConstraints: [String: [String]] = {
        var out: [String: [String]] = [:]
        for section in sections {
            collectFreeformConstraints(path: section.id.rawValue, value: section.value, into: &out)
        }
        return out
    }()

    private static func collectFreeformConstraints(
        path: String, value: ConfigValueSpec, into out: inout [String: [String]]
    ) {
        switch value {
        case .scalar, .scalarList, .nullableScalarList, .jsonObject:
            return
        case .freeformMap(_, let allowedValues, _, _):
            if let allowedValues { out[path] = allowedValues }
        case .mapping(let keys), .nullableMapping(let keys):
            for key in keys {
                collectFreeformConstraints(
                    path: "\(path).\(key.key)", value: key.value, into: &out)
            }
        case .entityList(let keys, _):
            for key in keys {
                collectFreeformConstraints(
                    path: "\(path)[].\(key.key)", value: key.value, into: &out)
            }
        }
    }

    /// Spec lookup for the generic validation walk: dotted path -> spec.
    /// Top-level section values live under their raw section name.
    static let sectionValueByName: [String: ConfigValueSpec] = {
        var out: [String: ConfigValueSpec] = [:]
        for section in sections { out[section.id.rawValue] = section.value }
        for section in legacySections { out[section.name] = section.value }
        return out
    }()

    // MARK: - Derived: JSON Schema

    /// Machine-readable JSON Schema (draft-07 subset) for the document.
    /// Used by `osaurus config schema --format json`,
    /// `GET /admin/config/schema`, and CI validation of stored templates.
    public static func jsonSchema() -> [String: Any] {
        var properties: [String: Any] = [
            "version": [
                "type": "integer",
                "const": version,
                "description": "Schema version. Currently always \(version).",
            ] as [String: Any]
        ]
        for section in sections {
            var schema = jsonSchema(for: section.value)
            if let comment = section.comment {
                schema["description"] = comment
            }
            properties[section.id.rawValue] = schema
        }
        return [
            "$schema": "http://json-schema.org/draft-07/schema#",
            "title": "Osaurus declarative configuration",
            "description":
                "Merge-by-default: absent keys stay untouched; explicit null clears an "
                + "override. Entities match by name (case-insensitive). Secrets never "
                + "appear in the document.",
            "type": "object",
            "additionalProperties": false,
            "properties": properties,
        ]
    }

    private static func jsonSchema(for value: ConfigValueSpec) -> [String: Any] {
        switch value {
        case .scalar(let type, _, let allowed, let nullable):
            var schema: [String: Any] =
                nullable
                ? ["type": [type.jsonType, "null"]]
                : ["type": type.jsonType]
            if let allowed { schema["enum"] = nullable ? allowed + [NSNull()] : allowed }
            return schema
        case .scalarList(let type, _):
            return [
                "type": "array",
                "items": ["type": type.jsonType],
            ]
        case .nullableScalarList(let type, _):
            return ["type": ["array", "null"], "items": ["type": type.jsonType]]
        case .jsonObject(let nullable):
            return ["type": nullable ? ["object", "null"] : ["object"], "additionalProperties": true]
        case .nullableMapping(let keys):
            var schema = jsonSchema(for: .mapping(keys))
            schema["type"] = ["object", "null"]
            return schema
        case .mapping(let keys):
            var properties: [String: Any] = [:]
            for key in keys {
                var schema = jsonSchema(for: key.value)
                if let comment = documentation(for: key) {
                    schema["description"] = comment
                }
                properties[key.key] = schema
            }
            return [
                "type": "object",
                "additionalProperties": false,
                "properties": properties,
            ]
        case .entityList(let keys, let requiredKey):
            var properties: [String: Any] = [:]
            for key in keys {
                var schema = jsonSchema(for: key.value)
                if let comment = documentation(for: key) {
                    schema["description"] = comment
                }
                properties[key.key] = schema
            }
            return [
                "type": "array",
                "items": [
                    "type": "object",
                    "additionalProperties": false,
                    "required": [requiredKey],
                    "properties": properties,
                ] as [String: Any],
            ]
        case .freeformMap(let type, let allowedValues, _, _):
            var valueSchema: [String: Any] = ["type": type.jsonType]
            if let allowedValues { valueSchema["enum"] = allowedValues }
            return [
                "type": "object",
                "additionalProperties": valueSchema,
            ]
        }
    }

    private static func documentation(for key: ConfigKeySpec) -> String? {
        var parts: [String] = []
        if let comment = key.comment { parts.append(comment) }
        parts.append(contentsOf: key.moreComments)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    // MARK: - Derived: schema reference text

    /// Column at which trailing comments start in the rendered reference.
    private static let commentColumn = 29

    /// The YAML sections of the model-facing schema reference, rendered
    /// from the specs. `ConfigSchemaReference` wraps this in the prose
    /// preamble / footer.
    public static func renderedSchemaSections(only filter: Set<ConfigSectionID>? = nil) -> String {
        var lines: [String] = ["version: \(version)"]
        for section in sections {
            if let filter, !filter.contains(section.id) { continue }
            lines.append("")
            lines.append(contentsOf: renderSection(section))
        }
        return lines.joined(separator: "\n")
    }

    /// A decodable example document built from the same specs — pinned by
    /// tests so every manifest key round-trips through `ConfigYAML.decode`
    /// (a manifest key with no Codable field, or a typo'd example, fails
    /// the suite instead of shipping).
    public static func exampleDocumentYAML() -> String {
        renderedSchemaSections()
    }

    private static func renderSection(_ section: ConfigSectionSpec) -> [String] {
        switch section.value {
        case .scalar(_, let example, _, _):
            return [
                withComment(
                    "\(section.id.rawValue): \(example)", comment: section.comment,
                    moreComments: [])
            ]
        case .scalarList(_, let example), .nullableScalarList(_, let example):
            var lines = [withComment("\(section.id.rawValue):", comment: section.comment, moreComments: [])]
            for item in example {
                lines.append("  - \(item)")
            }
            return lines
        case .mapping(let keys), .nullableMapping(let keys):
            var lines = [withComment("\(section.id.rawValue):", comment: section.comment, moreComments: [])]
            for key in keys {
                lines.append(contentsOf: renderKey(key, indent: 2, listItemHead: false))
            }
            return lines
        case .entityList(let keys, _):
            var lines = [withComment("\(section.id.rawValue):", comment: section.comment, moreComments: [])]
            lines.append(contentsOf: renderEntityItem(keys, indent: 2))
            return lines
        case .jsonObject:
            return ["\(section.id.rawValue): {}"]
        case .freeformMap:
            return [withComment("\(section.id.rawValue):", comment: section.comment, moreComments: [])]
        }
    }

    private static func renderEntityItem(_ keys: [ConfigKeySpec], indent: Int) -> [String] {
        var lines: [String] = []
        for (index, key) in keys.enumerated() {
            let head = index == 0
            lines.append(
                contentsOf: renderKey(
                    key, indent: head ? indent : indent + 2, listItemHead: head))
        }
        return lines
    }

    private static func renderKey(
        _ key: ConfigKeySpec, indent: Int, listItemHead: Bool
    ) -> [String] {
        let pad = String(repeating: " ", count: indent)
        let prefix = listItemHead ? "- " : ""
        switch key.value {
        case .scalar(_, let example, _, _):
            return [
                withComment(
                    "\(pad)\(prefix)\(key.key): \(example)",
                    comment: key.comment, moreComments: key.moreComments)
            ]
        case .scalarList(_, let example), .nullableScalarList(_, let example):
            if example.isEmpty {
                return [
                    withComment(
                        "\(pad)\(prefix)\(key.key): []",
                        comment: key.comment, moreComments: key.moreComments)
                ]
            }
            let inline = example.joined(separator: ", ")
            return [
                withComment(
                    "\(pad)\(prefix)\(key.key): [\(inline)]",
                    comment: key.comment, moreComments: key.moreComments)
            ]
        case .mapping(let keys), .nullableMapping(let keys):
            var lines = [
                withComment(
                    "\(pad)\(prefix)\(key.key):",
                    comment: key.comment, moreComments: key.moreComments)
            ]
            for child in keys {
                lines.append(
                    contentsOf: renderKey(
                        child, indent: indent + (listItemHead ? 4 : 2), listItemHead: false))
            }
            return lines
        case .entityList(let keys, _):
            var lines = [
                withComment(
                    "\(pad)\(prefix)\(key.key):",
                    comment: key.comment, moreComments: key.moreComments)
            ]
            lines.append(contentsOf: renderEntityItem(keys, indent: indent + 2))
            return lines
        case .jsonObject:
            return [withComment("\(pad)\(prefix)\(key.key): {}", comment: key.comment, moreComments: key.moreComments)]
        case .freeformMap(_, _, let exampleKey, let exampleValue):
            var lines = [
                withComment(
                    "\(pad)\(prefix)\(key.key):",
                    comment: key.comment, moreComments: key.moreComments)
            ]
            lines.append("\(pad)  \(exampleKey): \(exampleValue)")
            return lines
        }
    }

    private static func withComment(
        _ line: String, comment: String?, moreComments: [String]
    ) -> String {
        guard let comment else { return line }
        let padded: String
        if line.count + 2 <= commentColumn {
            padded = line + String(repeating: " ", count: commentColumn - line.count)
        } else {
            padded = line + "  "
        }
        var out = padded + "# " + comment
        let continuationPad = String(repeating: " ", count: max(padded.count, commentColumn))
        for extra in moreComments {
            out += "\n" + continuationPad + "# " + extra
        }
        return out
    }

    // MARK: - Derived: discovery keywords

    /// Search keywords derived from the schema itself (section names and
    /// key names, humanized) — merged with the hand-written user-language
    /// phrases in `ConfigDeclarativeDomain` for capability discovery.
    public static func derivedSearchKeywords() -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let phrase = raw.replacingOccurrences(of: "_", with: " ")
            guard seen.insert(phrase).inserted else { return }
            out.append(phrase)
        }
        for section in sections {
            add(section.id.rawValue)
            collectKeywords(value: section.value, add: add)
        }
        return out
    }

    private static func collectKeywords(value: ConfigValueSpec, add: (String) -> Void) {
        switch value {
        case .scalar, .scalarList, .nullableScalarList, .freeformMap, .jsonObject:
            return
        case .mapping(let keys), .nullableMapping(let keys), .entityList(let keys, _):
            for key in keys {
                add(key.key)
                collectKeywords(value: key.value, add: add)
            }
        }
    }
}
