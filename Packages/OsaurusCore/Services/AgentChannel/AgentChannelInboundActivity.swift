//
//  AgentChannelInboundActivity.swift
//  osaurus
//
//  Per-event inbound stage telemetry for Agent Channel receive transports.
//
//  Transport health answers "is the connection alive"; this answers "what
//  happened to the message I just sent". Each inbound provider event leaves a
//  short trail of stage records (received → stored → dispatched → replied, or
//  the rejection/suppression reason at the boundary that stopped it) so the
//  settings UI can point at the exact failing stage instead of a generic
//  "connected" status. Records carry provider event ids and machine reasons
//  only — never message content, sender text, or secrets.
//

import Foundation

enum AgentChannelInboundActivityStage: String, Codable, CaseIterable, Sendable {
    /// The transport received a provider event envelope.
    case received
    /// Normalization or authorization refused the event before storage.
    case rejected
    /// The message was verified and stored; dispatch decision pending.
    case stored
    /// The relay declined to start an agent turn (reason attached).
    case dispatchSuppressed = "dispatch_suppressed"
    /// The message was handed to the configured agent.
    case dispatched
    /// The agent produced a reply but auto-reply is off, so it stays local.
    case agentReplied = "agent_replied"
    /// The agent's reply was posted back to the channel.
    case replySent = "reply_sent"
    /// Dispatch, the agent turn, or the reply post failed.
    case failed
}

struct AgentChannelInboundActivityEvent: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let connectionId: String
    let providerEventId: String
    let stage: AgentChannelInboundActivityStage
    let reason: String?
    let recordedAt: Date

    init(
        connectionId: String,
        providerEventId: String,
        stage: AgentChannelInboundActivityStage,
        reason: String? = nil,
        recordedAt: Date = Date()
    ) {
        self.id = UUID()
        self.connectionId = AgentChannelConnection.normalizedId(connectionId)
        self.providerEventId = providerEventId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.stage = stage
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reason = (trimmedReason?.isEmpty ?? true) ? nil : trimmedReason
        self.recordedAt = recordedAt
    }
}

/// In-memory ring of recent inbound stage records per connection. Session
/// scoped by design, like `AgentChannelTransportHealthCenter`.
actor AgentChannelInboundActivityCenter {
    static let shared = AgentChannelInboundActivityCenter(healthCenter: .shared)
    static let maxEventsPerConnection = 100

    private var eventsByConnection: [String: [AgentChannelInboundActivityEvent]] = [:]
    /// Told when a message arrives, so the channel can show when it last
    /// heard something after a relaunch.
    private let healthCenter: AgentChannelTransportHealthCenter?

    init(healthCenter: AgentChannelTransportHealthCenter? = nil) {
        self.healthCenter = healthCenter
    }

    @discardableResult
    func record(
        connectionId: String,
        providerEventId: String,
        stage: AgentChannelInboundActivityStage,
        reason: String? = nil,
        at recordedAt: Date = Date()
    ) -> AgentChannelInboundActivityEvent {
        let event = AgentChannelInboundActivityEvent(
            connectionId: connectionId,
            providerEventId: providerEventId,
            stage: stage,
            reason: reason,
            recordedAt: recordedAt
        )
        var rows = eventsByConnection[event.connectionId] ?? []
        rows.append(event)
        if rows.count > Self.maxEventsPerConnection {
            rows.removeFirst(rows.count - Self.maxEventsPerConnection)
        }
        eventsByConnection[event.connectionId] = rows
        if stage == .received, let healthCenter {
            let connectionId = event.connectionId
            Task { await healthCenter.noteMessageReceived(connectionId: connectionId, at: recordedAt) }
        }
        return event
    }

    /// Newest-first recent records for a connection.
    func recent(connectionId: String, limit: Int = 20) -> [AgentChannelInboundActivityEvent] {
        let normalized = AgentChannelConnection.normalizedId(connectionId)
        let rows = eventsByConnection[normalized] ?? []
        return Array(rows.suffix(max(0, limit)).reversed())
    }

    /// Records newer than `since`, oldest first. Used by the settings
    /// verifier to watch a fresh test message travel through the stages.
    func events(connectionId: String, since: Date) -> [AgentChannelInboundActivityEvent] {
        let normalized = AgentChannelConnection.normalizedId(connectionId)
        return (eventsByConnection[normalized] ?? []).filter { $0.recordedAt > since }
    }

    func clear(connectionId: String) {
        eventsByConnection.removeValue(forKey: AgentChannelConnection.normalizedId(connectionId))
    }
}

/// Pure stage/reason → user-facing text mapping so the settings UI and the
/// verifier report actionable recovery steps instead of machine codes.
enum AgentChannelInboundActivityPresentation {
    static func label(for stage: AgentChannelInboundActivityStage) -> String {
        switch stage {
        case .received:
            return L("Event received")
        case .rejected:
            return L("Rejected before storage")
        case .stored:
            return L("Stored")
        case .dispatchSuppressed:
            return L("Not sent to an agent")
        case .dispatched:
            return L("Sent to the agent")
        case .agentReplied:
            return L("Agent replied (auto-reply off)")
        case .replySent:
            return L("Reply posted to the channel")
        case .failed:
            return L("Failed")
        }
    }

    /// Actionable recovery guidance for a machine reason, or nil when the
    /// stage is self-explanatory.
    static func guidance(stage: AgentChannelInboundActivityStage, reason: String?) -> String? {
        switch reason {
        case "pending_approval":
            return L(
                "This workflow is waiting for your approval. Press Allow for it under Prove it in the channel settings, then run the workflow again."
            )
        case "sender_not_allowlisted", "sender_not_authorized":
            return L("The sender is not in the Authorized Senders list. Add them in the channel settings.")
        case "channel_not_readable", "room_not_allowlisted":
            return L("The channel is not in the readable allowlist. Enable Read for it in the channel settings.")
        case "team_not_allowlisted", "space_not_allowlisted":
            return L("The workspace is not allowlisted. Select it in the channel settings and save.")
        case "bot_identity_unknown":
            return L("Osaurus has not confirmed the bot identity yet. Run Test Connection once.")
        case "own_message", "self_message":
            return L("Osaurus ignores the bot's own messages.")
        case "duplicate_event", "duplicate_event_acknowledge_without_dispatch",
             "duplicate_message_acknowledge_without_dispatch":
            return L("This event was already processed; the provider redelivered it.")
        case "not_a_channel_message", "update_has_no_message":
            return L("The event was not a plain channel message (edits, joins, and system events are ignored).")
        case "empty_message_content":
            return L("The message had no readable text (stickers and media-only messages are ignored).")
        case "message_too_long":
            return L("The message exceeded the maximum inbound length and was ignored.")
        case "self_message_denied":
            return L("Messages sent from your own account are ignored (Ignore Self Messages in Advanced settings).")
        case "bot_message_denied":
            return L("Messages from bot accounts are ignored (see Advanced settings).")
        case "inbound_sender_missing":
            return L("Telegram did not include a sender for this message, so it cannot be authorized.")
        case "undecodable_envelope":
            return L("The provider sent an envelope Osaurus could not decode.")
        case "mention_required":
            return L("Mentions are required to start a conversation. Mention the bot user (not the Osaurus agent name) in your message.")
        case "no_event_configured", "inbound_dispatch_disabled", "inbound_dispatch_not_configured":
            return L("Nobody answers this channel yet. Open Routing in this channel and press Add Rule to choose who answers.")
        case "no_event_for_room":
            return L("No rule answers in this room. In Routing, add the room to a rule, or set a rule's Where to Any room.")
        case "agent_unavailable", "agent_not_selected", "inbound_agent_unavailable":
            return L("The rule's agent no longer exists. Edit the rule in Routing and choose another agent.")
        case "disabled":
            return L("The matching rule is turned off. Turn it on in Routing.")
        case let value? where value.hasPrefix("filtered:"):
            return L("The message did not pass the rule's filter.")
        case let value? where value.hasPrefix("duplicate_of:"):
            return L("This message was already answered.")
        case let value? where EventTargetProblem(rawValue: value) != nil:
            return EventTargetProblem(rawValue: value)?.message
        case "workflow_unavailable":
            return L("The rule's workflow is no longer installed. Edit the rule in Routing and choose another one.")
        case "conversation_busy":
            return L("The agent was still replying in this conversation, so this message was skipped. Send it again once the agent replies.")
        case "conversation_queue_full":
            return L("Too many messages are waiting for this conversation's current turn to finish. Send this one again once the agent replies.")
        case "invalid_dispatch_payload":
            return L("The message had no usable content to dispatch.")
        case "no_event_matched", "no_route_matched":
            return L("No rule answered this message: it did not start with a rule's name and no rule covers this room. Check the rules in Routing.")
        case "auto_reply_disabled":
            return L("The reply stayed in Osaurus because the rule's Replies is not set to Automatically. Change it in Routing to post replies back.")
        case "global_writes_disabled":
            return L("The reply stayed in Osaurus because sending is paused. Turn on Allow Agents to Send Messages in Channels to post replies back.")
        case "rate_limited":
            return L("Inbound handling is rate limited right now. Wait a moment and try again.")
        default:
            if stage == .dispatched, let reason, !reason.isEmpty {
                return reason
            }
            if stage == .failed, let reason, !reason.isEmpty {
                return reason
            }
            return nil
        }
    }

    /// Human-readable dispatch detail recorded alongside the `dispatched`
    /// stage: which agent was picked and which routing rule picked it.
    @MainActor
    static func dispatchReason(agentId: UUID, rule: String) -> String {
        dispatchReason(target: .local(agentId), rule: rule)
    }

    @MainActor
    static func dispatchReason(target: AgentDispatchTarget, rule: String) -> String {
        let agentName: String
        switch target {
        case .local(let id):
            agentName = AgentManager.shared.agent(for: id)?.displayName ?? L("Unknown agent")
        case .workspace(let ref):
            let name = AgentTargetResolver.displayName(for: ref)
            if let workspace = AgentTargetResolver.workspaceName(for: ref) {
                agentName = L("\(name) (workspace agent · \(workspace))")
            } else {
                agentName = L("\(name) (workspace agent)")
            }
        }
        switch rule {
        case "default":
            return L("Routed to \(agentName) (automation for any room)")
        case let value where value.hasPrefix("alias:"):
            let alias = String(value.dropFirst("alias:".count))
            return L("Routed to \(agentName) (name \"\(alias)\")")
        case let value where value.hasPrefix("room:"):
            return L("Routed to \(agentName) (automation for this room)")
        default:
            return L("Routed to \(agentName)")
        }
    }

    static func firedReason(eventNames: [String]) -> String {
        L("Fired \(eventNames.joined(separator: ", "))")
    }
}
