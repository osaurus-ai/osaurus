//
//  SessionSource.swift
//  osaurus
//
//  Origin of a persisted chat session. Lets the sidebar (and any
//  programmatic consumer) distinguish between user-driven chats,
//  plugin-initiated work, HTTP API callers, and scheduled / watched
//  background tasks.
//

import Foundation

public enum SessionSource: String, Codable, CaseIterable, Sendable {
    /// User-initiated chat from the in-app UI.
    case chat
    /// Plugin host API (`dispatch`, `complete`, `complete_stream`).
    case plugin
    /// External HTTP caller (e.g. `/v1/chat/completions`, `/v1/messages`).
    case http
    /// Verified inbound message from an Agent Channel provider.
    case channel
    /// Legacy: schedule-started sessions. New ones persist as `.automation`;
    /// still bound at runtime via `runtimeSource(automationKind:)`.
    case schedule
    /// Legacy: folder-started sessions (see `schedule`).
    case watcher
    /// Legacy: webhook-started sessions (see `schedule`).
    case webhook
    /// Legacy: email-started sessions (see `schedule`).
    case email
    /// Any automation-started session. The trigger kind is persisted beside
    /// it (`ChatSessionData.automationKind`).
    case automation
    /// Self-scheduled wake-up (spec §4.2 / §9). The agent itself
    /// asked to be woken by calling `schedule_next_run`; its owned
    /// schedule automation (`SelfScheduleAutomations`) dispatched this
    /// turn. Distinct from automation-started sessions so the audit
    /// trail can tell them apart.
    case selfSchedule = "self_schedule"
    /// Conversation imported from another assistant's export
    /// (ChatGPT, Claude, generic JSON). Continues as a normal chat;
    /// the source tag keeps provenance visible in the sidebar.
    case imported
    /// True agent delegation: a workflow agent step (a custom agent's or the
    /// Orchestrator's `run_workflow` hand-off included) dispatched a real headless chat session that runs
    /// under the TARGET agent's own settings and persists in its chat
    /// history. One fresh session per delegation call.
    case delegation
    /// A shared agent run served by THIS instance for a workspace teammate
    /// (`/agents/{id}/run` authenticated with a workspace-minted key). The
    /// conversation is the teammate's; the host keeps a local, read-only
    /// copy under the shared agent tagged with the caller.
    case workspace
}

// MARK: - Runtime provenance

extension SessionSource {
    /// The source a run binds as `ChatExecutionContext.currentSessionSource`.
    /// Automation sessions persist as `.automation` plus the trigger kind;
    /// tool and publish gates keep seeing the trigger-specific source
    /// (`.schedule`, `.watcher`, …) they always keyed on.
    public func runtimeSource(automationKind: EventSourceKind?) -> SessionSource {
        guard self == .automation, let automationKind else { return self }
        return automationKind.sessionSource
    }
}

// MARK: - UI Helpers

/// Shared formatting used by the sidebar source badge, the toast header
/// subtitle, and the Activity row subtitle. Keeping these in one place
/// guarantees the audit dimension reads identically across every surface.
extension SessionSource {

    /// Short clause that follows the status / timestamp ("via Telegram",
    /// "scheduled", etc.). `nil` for user-driven chat sessions, which need
    /// no decoration.
    ///
    /// `pluginDisplayName` is supplied by the caller so this helper stays
    /// free of `@MainActor` plugin-manager lookups; pass `nil` to fall
    /// back to a generic "via plugin" label.
    public func originLabel(pluginDisplayName: String? = nil) -> String? {
        switch self {
        case .chat:
            return nil
        case .plugin:
            if let pluginDisplayName, !pluginDisplayName.isEmpty {
                return "via \(pluginDisplayName)"
            }
            return "via plugin"
        case .http:
            return "via API"
        case .channel:
            return "via channel"
        case .schedule:
            return "scheduled"
        case .watcher:
            return "watcher"
        case .webhook:
            return "via webhook"
        case .email:
            return "via email"
        case .automation:
            return "via automation"
        case .selfSchedule:
            return "self-scheduled"
        case .imported:
            return "imported"
        case .delegation:
            return "delegated"
        case .workspace:
            return "via workspace"
        }
    }

    /// Origin clause for a row served for a remote caller that names them:
    /// "for Alice · Workspace" for a workspace teammate, "for Alice · Shared"
    /// for an invite-link peer (no workspace). Falls back to the plain
    /// origin label.
    public func originLabel(workspace: WorkspaceSessionContext?) -> String? {
        if self == .workspace, let workspace, let caller = workspace.callerLabel {
            return workspace.isDirectShare ? "for \(caller) · Shared" : "for \(caller) · Workspace"
        }
        return originLabel()
    }

    /// SF Symbol used by the sidebar source badge.
    public var iconName: String {
        switch self {
        case .chat: return "bubble.left.fill"
        case .plugin: return "puzzlepiece.extension.fill"
        case .http: return "network"
        case .channel: return "bubble.left.and.bubble.right.fill"
        case .schedule: return "clock.fill"
        case .watcher: return "eye.fill"
        case .webhook: return "link"
        case .email: return "envelope.fill"
        case .automation: return "bolt.fill"
        case .selfSchedule: return "alarm.fill"
        case .imported: return "square.and.arrow.down.fill"
        case .delegation: return "arrow.triangle.branch"
        case .workspace: return "rectangle.3.group.fill"
        }
    }

    /// Short, human-readable label used in filter chips ("All / Chat / …").
    public var shortLabel: String {
        switch self {
        case .chat: return "Chat"
        case .plugin: return "Plugin"
        case .http: return "API"
        case .channel: return "Channel"
        case .schedule: return "Schedule"
        case .watcher: return "Watcher"
        case .webhook: return "Webhook"
        case .email: return "Email"
        case .automation: return "Automation"
        case .selfSchedule: return "Self-scheduled"
        case .imported: return "Imported"
        case .delegation: return "Orchestrator"
        case .workspace: return "Workspace"
        }
    }
}

// MARK: - Plugin Display Name

/// Resolves a user-facing label for a plugin id. Falls back to the raw id
/// (or the suffix of `sandbox:<user>` pseudo-ids used by the bridge).
///
/// Lives next to `SessionSource` so the toast / Activity section / sidebar can share
/// one canonical implementation instead of three near-identical copies.
@MainActor
public enum PluginDisplayNameResolver {
    public static func displayName(for pluginId: String) -> String {
        if let manifestName = PluginManager.shared.loadedPlugin(for: pluginId)?
            .plugin.manifest.name,
            !manifestName.isEmpty
        {
            return manifestName
        }
        if pluginId.hasPrefix("sandbox:") {
            return String(pluginId.dropFirst("sandbox:".count))
        }
        return pluginId
    }
}

// MARK: - Inference provenance

extension SessionSource {
    /// How the inference layer should label requests from this session.
    ///
    /// `ChatSession` used to hand every engine `.chatUI` regardless of where the
    /// session actually came from, so a cron fire, a file-watcher trigger and an
    /// agent self-wake all reached `ModelRuntime` claiming to be the user typing
    /// in the chat window. Two things depended on that lie being true, and both
    /// were wrong for headless runs: which loads are allowed to evict a resident
    /// model, and which models get their idle-unload accelerated when a chat
    /// window closes.
    var inferenceSource: RequestSource {
        switch self {
        // Imported sessions only reach inference when the user continues
        // them in the chat window, so they carry chat-UI intent.
        //
        // Delegated sessions carry chat-UI residency intent: the orchestrating
        // chat turn is synchronously (or via report-back) waiting on them,
        // and the parent's `ChatResidencyHandoff` restore must be able to
        // reclaim the helper's model afterwards — chat-owned residency is
        // exactly the class that restore may evict; a `.scheduled` owner
        // would be protected and block the parent's reload.
        // Headless evaluations preserve this ownership class for handoff,
        // while carrying their own configured idle policy through children.
        case .chat, .imported, .delegation:
            return ChatExecutionContext.resolvedInferenceSource(.chatUI)
        // A teammate's run arrives over the same authenticated HTTP surface
        // as any API caller and carries no chat-window residency intent.
        case .http, .workspace: return .httpAPI
        case .plugin: return .plugin
        case .channel: return .channel
        case .schedule: return .schedule
        case .watcher: return .watcher
        case .webhook: return .webhook
        case .email: return .email
        case .automation: return .automation
        case .selfSchedule: return .selfSchedule
        }
    }
}
