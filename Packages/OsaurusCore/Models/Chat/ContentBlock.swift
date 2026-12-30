//
//  ContentBlock.swift
//  osaurus
//
//  Unified content block model for flattened chat rendering.
//  Uses stored `id` for efficient diffing in NSDiffableDataSource.
//

import Foundation

// MARK: - Supporting Types

/// Position of a block within its turn (for styling)
enum BlockPosition: Equatable {
    case only, first, middle, last
}

/// A tool call with its result for grouped rendering
struct ToolCallItem: Equatable {
    let call: ToolCall
    let result: String?
    /// Settled observation without an actual remote execution verdict.
    var unobservedResult: RemoteToolStreamEnd? = nil
    /// How long the call took to finish (seconds), shown as "· 1.2s". Nil until
    /// measured / for calls whose duration wasn't recorded.
    var duration: TimeInterval? = nil
    /// Which occurrence of this exact call (name + canonical args) this is
    /// since the last user message, shown as "· ×N" when > 1. Computed from
    /// the transcript at block-build time (not read from `AgentTaskState`,
    /// whose counters reset on the NEXT `beginMessage` — a badge sourced
    /// there would vanish from history as soon as the next send began).
    /// A repeating loop should be VISIBLE, not just internally counted.
    var repeatCount: Int = 1
    /// Why the call ran without its approval card; shown as "Ran without
    /// asking". Nil when it asked or never needed to.
    var approvalSkip: ToolApprovalSkipReason? = nil

    static func == (lhs: ToolCallItem, rhs: ToolCallItem) -> Bool {
        lhs.call.id == rhs.call.id && lhs.call.type == rhs.call.type
            && lhs.call.function.name == rhs.call.function.name
            && lhs.call.function.arguments == rhs.call.function.arguments
            && lhs.result == rhs.result && lhs.duration == rhs.duration
            && lhs.repeatCount == rhs.repeatCount && lhs.unobservedResult == rhs.unobservedResult
            && lhs.approvalSkip == rhs.approvalSkip
    }
}

/// Which wait the typing indicator row stands for. See
/// `ContentBlockKind.typingIndicator`.
enum TypingIndicatorPhase: Equatable {
    /// The model has not finished producing output yet (load, prefill, or
    /// the first token is still pending).
    case generating
    /// This turn's request is waiting on a cold model load (weights are not
    /// resident yet). Scoped to the request's session, never a global load.
    /// `reloadCause` says why the model had left memory, when it had.
    case loadingModel(reloadCause: ModelUnloadCause? = nil)
    /// Output is complete but the run has not closed: the engine is draining
    /// its post-generation tail (cache store, allocator teardown) and the
    /// step's result (tool dispatch, stats, footer) lands only after it.
    case finishing
}

/// The kind/type of a content block
enum ContentBlockKind: Equatable {
    case header(role: MessageRole, agentName: String, isFirstInGroup: Bool)
    case paragraph(index: Int, text: String, isStreaming: Bool, role: MessageRole)
    case toolCallGroup(calls: [ToolCallItem])
    case thinking(index: Int, text: String, isStreaming: Bool, duration: TimeInterval?)
    /// Display-time rollup of a run of consecutive `.thinking`,
    /// `.toolCallGroup`, `.fileDiff` and `.pendingToolCall` blocks (possibly
    /// spanning consecutive assistant turns in an agent loop). Collapsed it renders as a single summary
    /// row; expanded it renders its children, whose own block ids keep
    /// per-item expansion working through the shared expandedIds set.
    /// Built only in `rollupActivityBlocks` — never stored in the block
    /// cache, mirroring `coalesceToolGroups`.
    case activityGroup(children: [ContentBlock])
    /// A topic the Orchestrator folded, in agent mode: one disclosure row in
    /// place of its turns. Expanded, the turns follow it as they were.
    /// Placed at display time (`FoldedTopicRows`).
    case foldedTopic(title: String, messages: Int, isSaving: Bool = false)
    /// Closes the open topic whose row has the id `topic`. Follows its turns.
    case topicEnd(topic: String)
    /// `responseTurnId` is the assistant turn that answered this message (the
    /// first assistant turn that follows it), used by the overflow menu's
    /// "Inspect response" to open that reply's request/response log. Nil when the
    /// message has no assistant reply yet.
    /// `envelope` is set when `text` is a machine-generated dispatch envelope
    /// (channel wrapper, delegation contract, …): the cell then renders
    /// `envelope.displayText` under a provenance badge row and hides Edit.
    /// `text` stays the raw stored content so equality and the edit fallback
    /// keep working on the real turn bytes.
    case userMessage(
        text: String,
        attachments: [Attachment],
        timestamp: Date,
        responseTurnId: UUID?,
        envelope: DispatchEnvelope?,
        author: ParticipantRef? = nil
    )
    case sharedArtifact(artifact: SharedArtifact)
    case pendingToolCall(toolName: String, argPreview: String?, argSize: Int)
    /// Generation benchmarks footer for a completed assistant turn.
    /// `unclosedReasoning` is true when vmlx's `GenerateCompletionInfo.unclosedReasoning`
    /// fires — model ended the stream still inside a `<think>` block (trapped
    /// thinking). Cell renderer surfaces a one-line "thinking didn't close"
    /// warning beside the tok/s chip when set.
    /// `modelLoad` is non-nil only when a cold container load happened inside
    /// this turn's TTFT window; it is shown beside the TTFT chip so a long wait
    /// is attributed to loading weights rather than read as a slow engine.
    /// `cachedInputTokens` is the provider-reported prompt-cache read count
    /// (OpenAI `cached_tokens`, Anthropic `cache_read_input_tokens`, Gemini
    /// `cachedContentTokenCount`, Router `cached_input_tokens`); shown as an
    /// "N cached" chip only when > 0 so uncached turns look exactly as before.
    case generationStats(
        ttft: TimeInterval?,
        tokensPerSecond: Double?,
        tokenCount: Int?,
        unclosedReasoning: Bool,
        modelLoad: TimeInterval?,
        cachedInputTokens: Int?,
        totalDuration: TimeInterval?
    )
    /// Bouncing-dots progress row. `.generating` while the model is still
    /// producing output (load / prefill / first token); `.finishing` once the
    /// engine's OUTPUT is complete but the run is still open — for local MLX
    /// that is vmlx's post-generation cache-store tail, during which Stop
    /// stays live and the input stays locked. The row carries a status label
    /// in that phase so the wait is never a blank assistant row.
    case typingIndicator(phase: TypingIndicatorPhase)
    case groupSpacer
    case chart(spec: ChartSpec)
    /// GitHub-style diff card rendered in place of the generic tool-call row
    /// for `file_write` / `file_edit` edits inside the selected folder.
    case fileDiff(diff: FileDiff)
    /// Footer row appended to every completed assistant turn.
    /// Replaces the hover-revealed copy/regenerate buttons that used to live in the header,
    /// so moving the mouse over the assistant transcript no longer triggers per-row reconfigures.
    /// `imageOnly` marks an image-generation result (content is just the rendered
    /// image), so Read-aloud and the overflow "…" Inspect — which have nothing to
    /// act on — are hidden. `timestamp` backs the overflow menu's "arrived at" header.
    /// `encryptedRequestId`: the router request id when the turn went end-to-end
    /// encrypted (its receipt state lives in `TEEVerificationCenter`).
    case assistantActions(turnId: UUID, imageOnly: Bool, timestamp: Date, encryptedRequestId: String?)
    /// Shown when the Osaurus Router billed a turn that produced no visible
    /// text (and no reasoning/tools). Surfaces the charge honestly with a Retry
    /// affordance instead of silently dropping the turn. `costMicro` is the raw
    /// micro-USD string; `status` is the router's terminal status.
    case emptyResponseNotice(turnId: UUID, outputTokens: Int, costMicro: String, status: String)
    /// A run that ended without an answer (not enough memory, model busy,
    /// output limit, …): what happened, Try Again, one remedy, and details.
    case runNotice(turnId: UUID, outcome: ChatRunOutcome)
    /// Divider marker at the LLM context-compaction boundary: everything above
    /// it is covered by the session's ConversationSummary in the OUTBOUND
    /// context (the visible turns are untouched). Expandable to read the
    /// summary text the model sees. Injected at display time in
    /// `ChatSession.rebuildVisibleBlocks` — never stored in the block cache.
    case compactionMarker(savedTokens: Int, modelName: String, summaryText: String)
    /// AI-suggested follow-up questions rendered as a tappable list beneath the
    /// last assistant turn. Injected at display time in
    /// `ChatSession.rebuildVisibleBlocks` (like `compactionMarker`) — never
    /// stored in the block cache, so it stays keyed to the live turn.
    case followUpSuggestions(turnId: UUID, suggestions: [String])
    /// A participant event in the conversation ("You allowed web_fetch for
    /// @alice"). Injected at display time from `ConversationEventLog`; never
    /// a turn, so no model reads it.
    case conversationEvent(id: UUID, text: String, icon: String, attentionId: UUID?)
    /// Where a first-run reply ran ("On this Mac · 42 tok/s"). Injected at
    /// display time from the turn's `runLocation`.
    case runLocation(turnId: UUID, text: String)
    /// The first run's cards and buttons under its latest authored line.
    /// Injected at display time from `OnboardingFirstRun`.
    case onboardingPanel(turnId: UUID, panel: OnboardingPanel)
    /// The Home widget card under the turn that proposed a workflow save.
    /// Injected at display time; the card reads the draft itself.
    case widgetOffer(turnId: UUID, draftID: UUID)

    /// Custom Equatable optimized for performance during streaming.
    /// Uses text length comparison as a cheap proxy for content change detection.
    static func == (lhs: ContentBlockKind, rhs: ContentBlockKind) -> Bool {
        switch (lhs, rhs) {
        case let (.header(lRole, lName, lFirst), .header(rRole, rName, rFirst)):
            return lRole == rRole && lName == rName && lFirst == rFirst

        case let (.paragraph(lIdx, lText, lStream, lRole), .paragraph(rIdx, rText, rStream, rRole)):
            // String equality already fast-paths shared storage. Avoid String.count's
            // grapheme walk without rejecting canonically equivalent Unicode strings
            // whose UTF-8 byte lengths differ.
            guard lIdx == rIdx && lStream == rStream && lRole == rRole else { return false }
            return lText == rText

        case let (.toolCallGroup(lCalls), .toolCallGroup(rCalls)):
            return lCalls == rCalls

        case let (.foldedTopic(lTitle, lMessages, lSaving), .foldedTopic(rTitle, rMessages, rSaving)):
            return lTitle == rTitle && lMessages == rMessages && lSaving == rSaving
        case let (.topicEnd(lTopic), .topicEnd(rTopic)):
            return lTopic == rTopic
        case let (.activityGroup(lChildren), .activityGroup(rChildren)):
            return lChildren == rChildren

        case let (.thinking(lIdx, lText, lStream, lDur), .thinking(rIdx, rText, rStream, rDur)):
            // Same optimization as paragraph
            guard lIdx == rIdx && lStream == rStream && lDur == rDur else { return false }
            return lText == rText

        case let (
            .userMessage(lText, lAttach, lTime, lResp, lEnv, lAuthor),
            .userMessage(rText, rAttach, rTime, rResp, rEnv, rAuthor)
        ):
            guard lTime == rTime && lResp == rResp && lAuthor == rAuthor else { return false }
            guard lAttach.count == rAttach.count else { return false }
            return lText == rText && lAttach == rAttach && lEnv == rEnv

        case let (.sharedArtifact(lArt), .sharedArtifact(rArt)):
            return lArt == rArt

        case let (.pendingToolCall(lName, _, lSize), .pendingToolCall(rName, _, rSize)):
            return lName == rName && lSize == rSize

        case let (
            .generationStats(lTtft, lTps, lCount, lUnclosed, lLoad, lCached, lTotal),
            .generationStats(rTtft, rTps, rCount, rUnclosed, rLoad, rCached, rTotal)
        ):
            // `modelLoad` / `cachedInputTokens` participate: this equality
            // decides whether the cell re-renders, so omitting them would leave
            // a stale (or missing) chip on screen when only that value changed.
            return lTtft == rTtft && lTps == rTps && lCount == rCount
                && lUnclosed == rUnclosed && lLoad == rLoad && lCached == rCached
                && lTotal == rTotal

        case let (.typingIndicator(lPhase), .typingIndicator(rPhase)):
            // The phase decides the label the cell shows; a change must
            // reconfigure the (reused) cell.
            return lPhase == rPhase

        case (.groupSpacer, .groupSpacer):
            return true

        case let (.chart(lSpec), .chart(rSpec)):
            return lSpec == rSpec

        case let (.fileDiff(lDiff), .fileDiff(rDiff)):
            return lDiff == rDiff

        case let (
            .assistantActions(lId, lImageOnly, lTime, lEncrypted),
            .assistantActions(rId, rImageOnly, rTime, rEncrypted)
        ):
            return lId == rId && lImageOnly == rImageOnly && lTime == rTime && lEncrypted == rEncrypted

        case let (
            .emptyResponseNotice(lId, lTokens, lCost, lStatus),
            .emptyResponseNotice(rId, rTokens, rCost, rStatus)
        ):
            return lId == rId && lTokens == rTokens && lCost == rCost && lStatus == rStatus

        case let (.runNotice(lId, lOutcome), .runNotice(rId, rOutcome)):
            return lId == rId && lOutcome == rOutcome

        case let (
            .compactionMarker(lSaved, lModel, lText),
            .compactionMarker(rSaved, rModel, rText)
        ):
            guard lSaved == rSaved && lModel == rModel else { return false }
            return lText == rText

        case let (.followUpSuggestions(lId, lSugg), .followUpSuggestions(rId, rSugg)):
            return lId == rId && lSugg == rSugg

        case let (.conversationEvent(lId, lText, lIcon, lAttention), .conversationEvent(rId, rText, rIcon, rAttention)):
            return lId == rId && lText == rText && lIcon == rIcon && lAttention == rAttention

        case let (.runLocation(lId, lText), .runLocation(rId, rText)):
            return lId == rId && lText == rText

        case let (.onboardingPanel(lId, lPanel), .onboardingPanel(rId, rPanel)):
            return lId == rId && lPanel == rPanel

        case let (.widgetOffer(lId, lDraft), .widgetOffer(rId, rDraft)):
            return lId == rId && lDraft == rDraft

        default:
            return false
        }
    }
}

// MARK: - ContentBlock

/// A single content block in the flattened chat view.
struct ContentBlock: Identifiable, Equatable, Hashable {
    let id: String
    let turnId: UUID
    let kind: ContentBlockKind
    var position: BlockPosition
    /// Correlated to this block's own turn; global/background inference
    /// must never supply another chat's prompt-processing percentage.
    var prefillProgress: PrefillProgressState? = nil

    var role: MessageRole {
        switch kind {
        case let .header(role, _, _): return role
        case let .paragraph(_, _, _, role): return role
        case .toolCallGroup, .thinking, .activityGroup, .foldedTopic, .topicEnd, .sharedArtifact, .pendingToolCall,
            .generationStats, .typingIndicator, .groupSpacer, .chart, .assistantActions,
            .emptyResponseNotice, .runNotice, .fileDiff, .compactionMarker, .followUpSuggestions,
            .conversationEvent, .runLocation, .onboardingPanel, .widgetOffer:
            return .assistant
        case .userMessage: return .user
        }
    }

    static func == (lhs: ContentBlock, rhs: ContentBlock) -> Bool {
        // Check id first (cheapest), then position, then kind (most expensive)
        lhs.id == rhs.id && lhs.position == rhs.position && lhs.kind == rhs.kind
            && lhs.prefillProgress == rhs.prefillProgress
    }

    /// Hash on `id` only — used by NSDiffableDataSource for item identity.
    /// Content equality is handled separately by the Equatable conformance.
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    func withPosition(_ newPosition: BlockPosition) -> ContentBlock {
        ContentBlock(id: id, turnId: turnId, kind: kind, position: newPosition, prefillProgress: prefillProgress)
    }

    /// Raw text the find bar (Cmd+F) highlighter scans for this block, or
    /// nil for block kinds that never paint search matches. Must stay in
    /// sync with the cell layer's `setSearchHighlight` call sites so the
    /// per-turn occurrence indices computed from turn content line up with
    /// the blocks that render them.
    var searchableText: String? {
        switch kind {
        case let .paragraph(_, text, _, role) where role == .user || role == .assistant:
            return text
        case let .userMessage(text, _, _, _, envelope, _):
            // The displayed text, not the raw envelope, so find-bar
            // occurrence indices line up with what the bubble paints.
            return envelope?.displayText ?? text
        default:
            return nil
        }
    }

    /// True when a disclosure toggle with this id is rendered by this block:
    /// the block itself, a tool call id inside its group, or either nested in
    /// an activity rollup. Used by the table coordinator to map a toggled id
    /// back to the row that must re-measure.
    func rendersToggleId(_ toggleId: String) -> Bool {
        if id == toggleId { return true }
        switch kind {
        case let .toolCallGroup(calls):
            return calls.contains { $0.call.id == toggleId }
        case let .activityGroup(children):
            return children.contains { $0.rendersToggleId(toggleId) }
        default:
            return false
        }
    }

    // MARK: - Factory Methods

    static func header(
        turnId: UUID,
        role: MessageRole,
        agentName: String,
        isFirstInGroup: Bool,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "header-\(turnId.uuidString)",
            turnId: turnId,
            kind: .header(role: role, agentName: agentName, isFirstInGroup: isFirstInGroup),
            position: position
        )
    }

    static func paragraph(
        turnId: UUID,
        index: Int,
        text: String,
        isStreaming: Bool,
        role: MessageRole,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "para-\(turnId.uuidString)-\(index)",
            turnId: turnId,
            kind: .paragraph(index: index, text: text, isStreaming: isStreaming, role: role),
            position: position
        )
    }

    static func toolCallGroup(turnId: UUID, calls: [ToolCallItem], position: BlockPosition) -> ContentBlock {
        ContentBlock(
            id: "toolgroup-\(turnId.uuidString)",
            turnId: turnId,
            kind: .toolCallGroup(calls: calls),
            position: position
        )
    }

    /// Display-only tool-call group for remote-agent (Mode 2) activity. Reuses
    /// the `.toolCallGroup` kind (same rendering / height / caching), but with a
    /// distinct id so it can never collide with a turn's real tool group in the
    /// table/diff (it never coexists in Mode 2 — the client runs no tools — but
    /// the id space stays unambiguous regardless).
    static func remoteToolActivityGroup(turnId: UUID, calls: [ToolCallItem], position: BlockPosition)
        -> ContentBlock
    {
        ContentBlock(
            id: "remote-toolgroup-\(turnId.uuidString)",
            turnId: turnId,
            kind: .toolCallGroup(calls: calls),
            position: position
        )
    }

    /// Stable id for an activity rollup, derived from its first child so the
    /// id survives streaming appends to the end of the run. Shared by the
    /// rollup pass and ChatView's streaming-expansion logic.
    static func activityGroupId(firstChildId: String) -> String {
        "activity-\(firstChildId)"
    }

    /// Wraps a non-empty run of consecutive thinking / tool-call blocks.
    static func activityGroup(children: [ContentBlock]) -> ContentBlock {
        ContentBlock(
            id: activityGroupId(firstChildId: children[0].id),
            turnId: children[0].turnId,
            kind: .activityGroup(children: children),
            position: children[0].position
        )
    }

    /// Stable id for a turn's thinking block. Shared by the factory and the
    /// reasoning-only auto-expand seeding so the two never drift apart.
    static func thinkingBlockId(turnId: UUID, index: Int = 0) -> String {
        "think-\(turnId.uuidString)-\(index)"
    }

    static func thinking(
        turnId: UUID,
        index: Int,
        text: String,
        isStreaming: Bool,
        duration: TimeInterval?,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: thinkingBlockId(turnId: turnId, index: index),
            turnId: turnId,
            kind: .thinking(index: index, text: text, isStreaming: isStreaming, duration: duration),
            position: position
        )
    }

    static func userMessage(
        turnId: UUID,
        text: String,
        attachments: [Attachment],
        timestamp: Date,
        responseTurnId: UUID?,
        envelope: DispatchEnvelope? = nil,
        author: ParticipantRef? = nil,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "usermsg-\(turnId.uuidString)",
            turnId: turnId,
            kind: .userMessage(
                text: text,
                attachments: attachments,
                timestamp: timestamp,
                responseTurnId: responseTurnId,
                envelope: envelope,
                author: author
            ),
            position: position
        )
    }

    static func pendingToolCall(
        turnId: UUID,
        toolName: String,
        argPreview: String?,
        argSize: Int,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "pending-tool-\(turnId.uuidString)",
            turnId: turnId,
            kind: .pendingToolCall(toolName: toolName, argPreview: argPreview, argSize: argSize),
            position: position
        )
    }

    /// The block id is phase-independent so the generating → finishing flip
    /// reconfigures the existing cell instead of inserting a new row.
    static func typingIndicator(
        turnId: UUID,
        phase: TypingIndicatorPhase = .generating,
        prefillProgress: PrefillProgressState? = nil,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "typing-\(turnId.uuidString)",
            turnId: turnId,
            kind: .typingIndicator(phase: phase),
            position: position,
            prefillProgress: phase == .generating ? prefillProgress : nil
        )
    }

    static func sharedArtifact(turnId: UUID, artifact: SharedArtifact, position: BlockPosition) -> ContentBlock {
        ContentBlock(
            id: "artifact-\(turnId.uuidString)-\(artifact.id)",
            turnId: turnId,
            kind: .sharedArtifact(artifact: artifact),
            position: position
        )
    }

    static func generationStats(
        turnId: UUID,
        ttft: TimeInterval?,
        tokensPerSecond: Double?,
        tokenCount: Int?,
        unclosedReasoning: Bool = false,
        modelLoad: TimeInterval? = nil,
        cachedInputTokens: Int? = nil,
        totalDuration: TimeInterval? = nil,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "stats-\(turnId.uuidString)",
            turnId: turnId,
            kind: .generationStats(
                ttft: ttft,
                tokensPerSecond: tokensPerSecond,
                tokenCount: tokenCount,
                unclosedReasoning: unclosedReasoning,
                modelLoad: modelLoad,
                cachedInputTokens: cachedInputTokens,
                totalDuration: totalDuration
            ),
            position: position
        )
    }

    static func groupSpacer(afterTurnId: UUID, associatedWithTurnId: UUID? = nil) -> ContentBlock {
        let turnId = associatedWithTurnId ?? afterTurnId
        return ContentBlock(id: "spacer-\(afterTurnId.uuidString)", turnId: turnId, kind: .groupSpacer, position: .only)
    }

    static func assistantActions(
        turnId: UUID,
        imageOnly: Bool,
        timestamp: Date,
        encryptedRequestId: String? = nil,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "actions-\(turnId.uuidString)",
            turnId: turnId,
            kind: .assistantActions(
                turnId: turnId,
                imageOnly: imageOnly,
                timestamp: timestamp,
                encryptedRequestId: encryptedRequestId
            ),
            position: position
        )
    }

    static func chart(turnId: UUID, spec: ChartSpec, position: BlockPosition) -> ContentBlock {
        ContentBlock(
            id: "chart-\(turnId.uuidString)",
            turnId: turnId,
            kind: .chart(spec: spec),
            position: position
        )
    }

    static func fileDiff(
        turnId: UUID,
        callId: String,
        diff: FileDiff,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: fileDiffIdPrefix + callId,
            turnId: turnId,
            kind: .fileDiff(diff: diff),
            position: position
        )
    }

    /// Compaction-boundary divider. Keyed on the summary id so a re-compaction
    /// (new summary covering more turns) moves/re-renders it; `turnId` is the
    /// last covered turn, anchoring the marker right below the covered span.
    static func compactionMarker(
        summary: ConversationSummary,
        afterTurnId: UUID
    ) -> ContentBlock {
        ContentBlock(
            id: "compaction-\(summary.id.uuidString)",
            turnId: afterTurnId,
            kind: .compactionMarker(
                savedTokens: summary.savedTokensEstimate,
                modelName: summary.modelIdentifier,
                summaryText: summary.summaryText
            ),
            position: .only
        )
    }

    static func conversationEvent(_ event: ConversationEvent, beforeTurnId: UUID) -> ContentBlock {
        ContentBlock(
            id: "event-\(event.id.uuidString)",
            turnId: beforeTurnId,
            kind: .conversationEvent(
                id: event.id, text: event.text, icon: event.icon, attentionId: event.attentionId
            ),
            position: .only
        )
    }

    static func runLocation(turnId: UUID, text: String) -> ContentBlock {
        ContentBlock(
            id: "runlocation-\(turnId.uuidString)",
            turnId: turnId,
            kind: .runLocation(turnId: turnId, text: text),
            position: .only
        )
    }

    static func onboardingPanel(turnId: UUID, panel: OnboardingPanel) -> ContentBlock {
        ContentBlock(
            id: "onboarding-\(turnId.uuidString)",
            turnId: turnId,
            kind: .onboardingPanel(turnId: turnId, panel: panel),
            position: .only
        )
    }

    static func widgetOffer(turnId: UUID, draftID: UUID) -> ContentBlock {
        ContentBlock(
            id: "widgetoffer-\(turnId.uuidString)",
            turnId: turnId,
            kind: .widgetOffer(turnId: turnId, draftID: draftID),
            position: .only
        )
    }

    static func followUpSuggestions(
        turnId: UUID,
        suggestions: [String]
    ) -> ContentBlock {
        ContentBlock(
            id: "followups-\(turnId.uuidString)",
            turnId: turnId,
            kind: .followUpSuggestions(turnId: turnId, suggestions: suggestions),
            position: .only
        )
    }

    static func emptyResponseNotice(
        turnId: UUID,
        billing: RouterBillingSummary,
        position: BlockPosition
    ) -> ContentBlock {
        ContentBlock(
            id: "empty-notice-\(turnId.uuidString)",
            turnId: turnId,
            kind: .emptyResponseNotice(
                turnId: turnId,
                outputTokens: billing.outputTokens,
                costMicro: billing.costMicro,
                status: billing.status
            ),
            position: position
        )
    }

    static func runNotice(turnId: UUID, outcome: ChatRunOutcome, position: BlockPosition) -> ContentBlock {
        ContentBlock(
            id: "run-notice-\(turnId.uuidString)",
            turnId: turnId,
            kind: .runNotice(turnId: turnId, outcome: outcome),
            position: position
        )
    }
}

// MARK: - Block Generation

extension ContentBlock {
    static func generateBlocks(
        from turns: [ChatTurn],
        streamingTurnId: UUID?,
        // The last turn while its RUN is still open, independent of whether
        // the model's output has finished. `streamingTurnId` goes nil the
        // moment the engine reports output complete (so the cursor stops at
        // the last letter and the live-content path ends), but for local MLX
        // the stream itself stays open for the post-generation cache-store
        // tail — and a tool-call step's parsed invocation only arrives at
        // that stream's end. Progress affordances (pending tool chip, typing
        // indicator) key off this id so the tail never renders as a blank
        // assistant row under a live Stop button. Nil for finished threads.
        activeTurnId: UUID? = nil,
        agentName: String,
        previousTurn: ChatTurn? = nil,
        // `requestedAt ?? createdAt` of the first assistant turn in `previousTurn`'s group,
        // for suffix regenerations whose response began before `turns[0]`.
        // Anchors the footer's total response time. Ignored unless
        // `previousTurn` is an assistant turn.
        previousGroupStartedAt: Date? = nil,
        // Gates the marker-less watcher envelope parse (see `DispatchEnvelope`).
        // `.chat` for callers that never render dispatched sessions.
        sessionSource: SessionSource = .chat,
        // callId → occurrence ordinal for the "×N" repeat badge, computed by
        // `BlockMemoizer` over the FULL transcript (this function may only be
        // given a suffix of it on the incremental paths). Nil (tests, other
        // callers) renders every call unbadged.
        repeatCounts: [String: Int]? = nil
    ) -> [ContentBlock] {
        var blocks: [ContentBlock] = []
        var previousRole: MessageRole? = previousTurn?.role

        // The known-files index scans (and JSON-parses) every file_read result
        // in `turns`. Build it at most once per call, and only when a file-edit
        // card actually needs to infer its path — rebuilding it per edit call
        // made full rebuilds O(edits × reads × payload) on the main actor.
        var knownFilesCache: [(path: String, content: String)]?
        func cachedKnownFiles() -> [(path: String, content: String)] {
            if let cached = knownFilesCache { return cached }
            let built = Self.knownFileContents(in: turns)
            knownFilesCache = built
            return built
        }
        var previousTurnId: UUID? = previousTurn?.id
        // Start of the assistant group being built: the first assistant turn
        // after the user message. A tool-calling response spans several
        // assistant turns, and the footer's total time covers all of them.
        var groupStartedAt: Date? = previousTurn?.role == .assistant ? previousGroupStartedAt : nil

        let filteredTurns = turns.filter { $0.role != .tool }

        for (index, turn) in filteredTurns.enumerated() {
            let isStreaming = turn.id == streamingTurnId
            // Run still open for this turn (streaming, or output complete
            // and waiting on the engine tail). Drives the progress rows only;
            // cursor / stats / footer stay on `isStreaming`.
            let isActive = isStreaming || turn.id == activeTurnId
            let nextRole: MessageRole? =
                index + 1 < filteredTurns.count
                ? filteredTurns[index + 1].role : nil
            let isLastInGroup = nextRole != turn.role
            // User messages always start a new group (each is distinct input).
            // Assistant messages group consecutive turns (continuing responses).
            let isFirstInGroup = turn.role != previousRole || turn.role == .user
            if isFirstInGroup {
                groupStartedAt = turn.role == .assistant ? (turn.requestedAt ?? turn.createdAt) : nil
            } else if let requestedAt = turn.requestedAt {
                // A new run joined an existing group (Regenerate / retry on a
                // later tool-calling step keeps the earlier steps): time from
                // its own keypress, not the original send.
                groupStartedAt = requestedAt
            }

            if isFirstInGroup, let prevId = previousTurnId {
                // Use the previous turn ID for the stable block ID (referencing the gap)
                // BUT associate it with the current turn ID so it gets regenerated/included with the current turn during incremental updates
                blocks.append(.groupSpacer(afterTurnId: prevId, associatedWithTurnId: turn.id))
            }

            // User messages are emitted as a single unified block
            if turn.role == .user {
                // The reply this message produced = the first assistant turn
                // that follows it (the direct response to this message). Nil
                // until a reply exists. Powers the overflow menu's "Inspect
                // response". Deliberately the *first* reply turn, not the last
                // of the group: the incremental block cache only ever rebuilds
                // this block while the first reply turn is the sole one present,
                // so keying on the first turn stays consistent between live
                // streaming and a full rebuild on chat reopen.
                let next = index + 1
                let responseTurnId: UUID? =
                    next < filteredTurns.count && filteredTurns[next].role == .assistant
                    ? filteredTurns[next].id : nil
                blocks.append(
                    .userMessage(
                        turnId: turn.id,
                        text: turn.content,
                        attachments: turn.attachments,
                        timestamp: turn.createdAt,
                        responseTurnId: responseTurnId,
                        // Memoized on the turn: one parse per turn, not per tick.
                        envelope: turn.dispatchEnvelope(sessionSource: sessionSource),
                        author: turn.author,
                        position: .only
                    )
                )
                previousRole = turn.role
                previousTurnId = turn.id
                continue
            }

            var turnBlocks: [ContentBlock] = []

            if isFirstInGroup {
                turnBlocks.append(
                    .header(
                        turnId: turn.id,
                        role: turn.role,
                        agentName: agentName,
                        isFirstInGroup: true,
                        position: .first
                    )
                )
            }

            // A finished turn that ended on an outcome shows the notice in
            // place of the outcome sentence its content carries for the model.
            let runOutcome = isActive || turn.role != .assistant ? nil : turn.runOutcome
            let noticeFreeContent = runOutcome?.contentRemovingTitle(turn.visibleContent)
            let hasVisibleContent =
                !(noticeFreeContent ?? turn.visibleContent).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasRenderableThinking = turn.hasRenderableThinking
            let hasSharedArtifacts = !turn.sharedArtifacts.isEmpty

            if hasRenderableThinking {
                turnBlocks.append(
                    .thinking(
                        turnId: turn.id,
                        index: 0,
                        text: turn.thinking,
                        isStreaming: isStreaming && turn.isReasoningActive,
                        duration: turn.thinkingDuration,
                        position: .middle
                    )
                )
            }

            // Mode 2 remote-agent tool activity, rendered above the answer so it
            // reads chronologically ("called these tools, then replied"). Each
            // row is reconstructed from sanitized traces: a missing result keeps
            // it shimmering ("running"), a failure envelope turns it red, any
            // other result marks it done. Agent-loop control tools (todo /
            // complete / clarify) are filtered to match local behavior.
            if turn.hasRemoteToolActivity {
                let remoteItems =
                    turn.remoteToolActivity
                    .filter { !Self.isAgentLoopToolName($0.function.name) }
                    .map { call in
                        ToolCallItem(
                            call: call,
                            result: turn.remoteToolResults[call.id],
                            unobservedResult: turn.remoteToolUnobservedResults[call.id],
                            duration: turn.toolCallDurations[call.id]
                        )
                    }
                if !remoteItems.isEmpty {
                    turnBlocks.append(
                        .remoteToolActivityGroup(turnId: turn.id, calls: remoteItems, position: .middle)
                    )
                }
            }

            if hasVisibleContent {
                // during streaming, skip the regex-based metadata strip (O(n) on every sync).
                // visibleContent is used for the final render once streaming ends.
                let text = isStreaming ? turn.content : (noticeFreeContent ?? turn.visibleContent)
                let chartBlocks = Self.extractChartBlocks(
                    from: text,
                    turnId: turn.id,
                    isStreaming: isStreaming && turn.pendingToolName == nil,
                    role: turn.role
                )
                turnBlocks.append(contentsOf: chartBlocks)
            }

            if hasSharedArtifacts {
                for artifact in turn.sharedArtifacts {
                    turnBlocks.append(.sharedArtifact(turnId: turn.id, artifact: artifact, position: .middle))
                }
            }

            // Run still open, no committed result yet (no tool calls, no
            // pending chip, no remote tool rows) → a progress row is the only
            // thing telling the user the turn is alive.
            let needsProgressRow =
                isActive && (turn.toolCalls ?? []).isEmpty && turn.pendingToolName == nil
                && !turn.hasRemoteToolActivity
            if needsProgressRow && !hasVisibleContent && !hasRenderableThinking
                && !hasSharedArtifacts
            {
                // During prefill (no content/thinking/tools yet), show the typing
                // indicator so the interface doesn't appear frozen. Skipped once a
                // Mode 2 remote tool is running — the running tool chip already
                // signals progress, so a typing indicator on top would be noise.
                // Deliberately no "Thinking" placeholder here: the model hasn't
                // produced reasoning yet, so labeling load/prefill as thinking
                // misstates the phase. The real thinking block above appears on
                // the first reasoning delta via `hasRenderableThinking`.
                //
                // Same row, `.finishing` phase, once output is complete but the
                // run is still draining the engine tail (`isActive` without
                // `isStreaming`) — the turn produced nothing visible (yet) and
                // would otherwise render as a header with nothing under it.
                turnBlocks.append(
                    .typingIndicator(
                        turnId: turn.id,
                        phase: !isStreaming
                            ? .finishing
                            : (turn.isLoadingModel && turn.prefillProgress == nil
                                ? .loadingModel(reloadCause: turn.modelReloadCause) : .generating),
                        prefillProgress: turn.prefillProgress,
                        position: .middle
                    )
                )
            } else if needsProgressRow && !isStreaming {
                // Output complete, content/thinking already painted, run still
                // open on the engine tail. The cursor has stopped at the last
                // letter (that contract is unchanged) but Stop is still live
                // and the input is still locked — say why, in place of the
                // stats/footer that land only when the stream closes.
                turnBlocks.append(
                    .typingIndicator(turnId: turn.id, phase: .finishing, position: .middle)
                )
            }

            // The empty-turn notices below describe a FINISHED turn, so they
            // wait for the run to close (`!isActive`), not just for output to
            // complete — the finishing row above owns the in-between.
            if runOutcome != nil {
                // The run notice below says what happened.
            } else if !isActive && !hasVisibleContent && !hasRenderableThinking
                && !hasSharedArtifacts && (turn.toolCalls ?? []).isEmpty && turn.pendingToolName == nil
                && !turn.hasRemoteToolActivity,
                let billing = turn.routerBilling
            {
                // The router billed this turn but it produced no visible text,
                // reasoning, or tools. Surface the charge with a Retry instead
                // of the generic "no text" line.
                turnBlocks.append(
                    .emptyResponseNotice(turnId: turn.id, billing: billing, position: .middle)
                )
            } else if !isActive && !hasVisibleContent
                && !hasSharedArtifacts && (turn.toolCalls ?? []).isEmpty && turn.pendingToolName == nil
                && !turn.hasRemoteToolActivity
                && turn.terminalStopReason == "cancelled"
            {
                // The persistence layer records the interruption
                // (terminal_stop_reason = cancelled), but a cancelled turn
                // with no visible answer used to emit NO block at all — or,
                // when reasoning had streamed, only the thinking block. The
                // recorded outcome was invisible: an empty assistant row
                // indistinguishable from in-flight or quietly complete
                // (issue #2510). Render what the record says happened.
                turnBlocks.append(
                    .paragraph(
                        turnId: turn.id,
                        index: 0,
                        text: String(
                            localized: "Interrupted — stopped before a response was produced.",
                            bundle: .module),
                        isStreaming: false,
                        role: turn.role,
                        position: .middle
                    )
                )
            } else if !isActive && !hasVisibleContent && !hasRenderableThinking
                && !hasSharedArtifacts && (turn.toolCalls ?? []).isEmpty && turn.pendingToolName == nil
                && !turn.hasRemoteToolActivity
                && (turn.generationTokenCount != nil || turn.generationTokensPerSecond != nil)
            {
                turnBlocks.append(
                    .paragraph(
                        turnId: turn.id,
                        index: 0,
                        text: "No visible text was produced.",
                        isStreaming: false,
                        role: turn.role,
                        position: .middle
                    )
                )
            }

            if let toolCalls = turn.toolCalls, !toolCalls.isEmpty {
                var regularItems: [ToolCallItem] = []

                // Flush queued chip items so the next specialised block
                // (artifact card, chart, clarify Q) lands in original
                // call order rather than after a trailing tool group.
                func flushRegularItems() {
                    guard !regularItems.isEmpty else { return }
                    let group = ContentBlock.toolCallGroup(turnId: turn.id, calls: regularItems, position: .middle)
                    // A file card or artifact between two calls splits the
                    // turn's tools into several groups. Later ones need their
                    // own id, or the table drops them as duplicates.
                    let isFirst = !turnBlocks.contains { $0.id == group.id }
                    turnBlocks.append(
                        isFirst
                            ? group
                            : ContentBlock(
                                id: "\(group.id)-\(regularItems[0].call.id)", turnId: turn.id,
                                kind: group.kind, position: .middle))
                    regularItems = []
                }

                for call in toolCalls {
                    // Agent-loop tools (`todo`, `complete`, `clarify`)
                    // already drive first-class inline UI — the todo
                    // checklist banner, the completion banner, and the
                    // bottom-pinned clarify overlay. Rendering them as
                    // generic tool chips on top of that would show the
                    // same call twice. `clarify` is the one exception:
                    // its overlay dismisses on submit, so without an
                    // inline trace the answered question vanishes from
                    // scroll-back. Emit a styled paragraph for it so
                    // the Q&A pair stays readable; the user's answer
                    // renders as the next user bubble below.
                    if Self.isAgentLoopToolName(call.function.name) {
                        if call.function.name == "clarify",
                            let block = Self.makeClarifyQuestionBlock(turnId: turn.id, call: call)
                        {
                            flushRegularItems()
                            turnBlocks.append(block)
                        }
                        continue
                    }

                    let result = turn.toolResults[call.id]
                    if Self.isArtifactRenderingToolName(call.function.name),
                        let result,
                        let artifact = Self.parseSharedArtifactFromResult(result)
                    {
                        flushRegularItems()
                        turnBlocks.append(.sharedArtifact(turnId: turn.id, artifact: artifact, position: .middle))
                    } else if call.function.name == "render_chart",
                        let result,
                        let spec = Self.parseChartSpecFromResult(result)
                    {
                        flushRegularItems()
                        turnBlocks.append(.chart(turnId: turn.id, spec: spec.normalized, position: .middle))
                    } else if FileDiff.diffProducingToolNames.contains(call.function.name),
                        let result,
                        let diff = FileDiff.from(toolResult: result)
                    {
                        // Completed file write: keep the tool row (it flips to
                        // past tense, "Wrote a file…") with the diff card below
                        // it. The row persisted through the pending and running
                        // phases, so removing it at completion read as a
                        // flicker; the card alone also lost the duration badge.
                        regularItems.append(
                            ToolCallItem(
                                call: call, result: result,
                                duration: turn.toolCallDurations[call.id],
                                repeatCount: repeatCounts?[call.id] ?? 1,
                                approvalSkip: turn.toolCallApprovalSkips[call.id])
                        )
                        flushRegularItems()
                        turnBlocks.append(
                            .fileDiff(turnId: turn.id, callId: call.id, diff: diff, position: .middle)
                        )
                    } else if FileDiff.diffProducingToolNames.contains(call.function.name),
                        let result,
                        ToolEnvelope.successPayload(result) == nil,
                        let preview = FileDiff.streamingPreview(
                            toolName: call.function.name,
                            partialArgs: call.function.arguments,
                            isStreaming: false,
                            fallbackPath: FileDiff.inferredEditPath(
                                partialArgs: call.function.arguments,
                                knownFiles: cachedKnownFiles()
                            )
                        )
                    {
                        // FAILED file write: the streamed content was never
                        // applied, but discarding it with the error made the
                        // card the user just watched stream vanish. Keep the
                        // failed row (error in the title + expandable envelope)
                        // with the content as a "preview"-badged card below.
                        regularItems.append(
                            ToolCallItem(
                                call: call, result: result,
                                duration: turn.toolCallDurations[call.id],
                                repeatCount: repeatCounts?[call.id] ?? 1,
                                approvalSkip: turn.toolCallApprovalSkips[call.id])
                        )
                        flushRegularItems()
                        turnBlocks.append(
                            .fileDiff(turnId: turn.id, callId: call.id, diff: preview, position: .middle)
                        )
                    } else if isStreaming,
                        result == nil,
                        FileDiff.diffProducingToolNames.contains(call.function.name),
                        let preview = FileDiff.streamingPreview(
                            toolName: call.function.name,
                            partialArgs: call.function.arguments,
                            fallbackPath: FileDiff.inferredEditPath(
                                partialArgs: call.function.arguments,
                                knownFiles: cachedKnownFiles()
                            )
                        )
                    {
                        // File write currently EXECUTING: the streamed preview
                        // state was cleared when the call was parsed, but the
                        // result (with the real diff) hasn't landed yet. Keep
                        // the running tool row (shimmer continuity from the
                        // pending chip) with the preview card below it — the
                        // real diff replaces the card under the same block id
                        // when the result lands.
                        regularItems.append(
                            ToolCallItem(
                                call: call, result: nil, duration: nil,
                                repeatCount: repeatCounts?[call.id] ?? 1)
                        )
                        flushRegularItems()
                        turnBlocks.append(
                            .fileDiff(turnId: turn.id, callId: call.id, diff: preview, position: .middle)
                        )
                    } else {
                        regularItems.append(
                            ToolCallItem(
                                call: call, result: result,
                                duration: turn.toolCallDurations[call.id],
                                repeatCount: repeatCounts?[call.id] ?? 1,
                                approvalSkip: turn.toolCallApprovalSkips[call.id])
                        )
                    }
                }
                flushRegularItems()
            }

            if isActive, let pendingName = turn.pendingToolName {
                // File-writing tools stream their whole file through the call
                // arguments. Render a live diff card that grows with the code
                // instead of the generic pending chip, so the finished card
                // doesn't land as one jarring dump. Falls back to the chip
                // until the content field starts streaming.
                // The shimmer chip stays up for the whole pending phase —
                // the growing diff preview renders BELOW it rather than
                // replacing it, so the "working" signal never blinks out.
                // Keyed on `isActive`, not `isStreaming`: a local model's
                // parsed call is only thrown at stream END, which for MLX is
                // after the post-generation cache-store tail. The chip must
                // survive the output-complete flip or the turn shows nothing
                // for that whole tail.
                turnBlocks.append(
                    .pendingToolCall(
                        turnId: turn.id,
                        toolName: pendingName,
                        argPreview: turn.pendingToolArgPreview,
                        argSize: turn.pendingToolArgSize,
                        position: .middle
                    )
                )
                if let partialArgs = turn.pendingToolArgFull,
                    let preview = FileDiff.streamingPreview(
                        toolName: pendingName,
                        partialArgs: partialArgs,
                        fallbackPath: FileDiff.inferredEditPath(
                            partialArgs: partialArgs,
                            knownFiles: cachedKnownFiles()
                        )
                    )
                {
                    turnBlocks.append(
                        .fileDiff(
                            turnId: turn.id,
                            callId: "pending-\(turn.id.uuidString)",
                            diff: preview,
                            position: .middle
                        )
                    )
                }
            }

            if let runOutcome {
                turnBlocks.append(.runNotice(turnId: turn.id, outcome: runOutcome, position: .middle))
            }

            // A turn whose run is still open with a pending or committed tool
            // call IS an intermediate tool-calling turn — before dispatch its
            // preview lives in `pendingToolName`, and once `willProcessCall`
            // materialises `toolCalls` the tool is actively executing while
            // Stop remains active. Suppress stats/actions until either the
            // next assistant turn supersedes it or the run actually closes.
            let isPendingIntermediateStep =
                isActive && (turn.pendingToolName != nil || !(turn.toolCalls ?? []).isEmpty)

            // Wall-clock from the keypress to the moment the run ended: model
            // load, prefill, every tool step, approval prompts and the local
            // cache-store tail all included. Withheld while the run is still
            // open so the chip lands once, final.
            let totalDuration: TimeInterval? = {
                guard turn.role == .assistant, !isActive, let start = groupStartedAt,
                    let end = turn.completedAt ?? turn.lastOutputAt
                else { return nil }
                let elapsed = end.timeIntervalSince(start)
                return elapsed >= 0.05 ? elapsed : nil
            }()

            // stats must be shown only on the final turn (intermediate tool calling turns should not display them)
            if !isStreaming && !isPendingIntermediateStep && turn.role == .assistant && isLastInGroup,
                turn.timeToFirstToken != nil || turn.generationTokensPerSecond != nil
                    || (totalDuration != nil && turn.lastOutputAt != nil)
            {
                turnBlocks.append(
                    .generationStats(
                        turnId: turn.id,
                        ttft: turn.timeToFirstToken,
                        tokensPerSecond: turn.generationTokensPerSecond,
                        tokenCount: turn.generationTokenCount,
                        unclosedReasoning: turn.unclosedReasoning,
                        modelLoad: turn.modelLoadSeconds,
                        cachedInputTokens: turn.effectiveCachedInputTokens,
                        totalDuration: totalDuration,
                        position: .middle
                    )
                )
            }

            // copy/regenerate bar pinned to the bottom of the final completed assistant
            // turn in a consecutive assistant group — intermediate tool-calling turns in
            // an agent loop don't get their own footer.
            if !isStreaming && !isPendingIntermediateStep && turn.role == .assistant && isLastInGroup,
                hasVisibleContent || hasRenderableThinking || hasSharedArtifacts || !(turn.toolCalls ?? []).isEmpty
            {
                // An image-generation reply renders as just the produced image, so
                // Read-aloud (nothing to speak) and the overflow Inspect (no request
                // log) are hidden — only Copy and Regenerate stay.
                let imageOnly =
                    hasVisibleContent && !hasRenderableThinking
                    && (turn.toolCalls ?? []).isEmpty
                    && Self.isImageOnlyContent(turn.visibleContent)
                turnBlocks.append(
                    .assistantActions(
                        turnId: turn.id,
                        imageOnly: imageOnly,
                        timestamp: turn.createdAt,
                        encryptedRequestId: turn.routerBilling.flatMap {
                            $0.privacyLevel == .e2ee ? ($0.requestId ?? "") : nil
                        },
                        position: .last
                    )
                )
            }

            blocks.append(contentsOf: assignPositions(to: turnBlocks))
            previousRole = turn.role
            previousTurnId = turn.id
        }

        // NOTE: coalescing of adjacent tool groups is applied at the display
        // chokepoint (`BlockMemoizer.limited`), not here, so the incremental
        // block cache keeps stable per-turn group ids while the view still sees
        // a single stitched timeline (including across the incremental seam).
        return blocks
    }

    /// Merge directly-adjacent `.toolCallGroup` blocks into one. The agent loop
    /// emits one tool call per assistant turn, so a run of tool calls becomes a
    /// run of single-call group blocks; coalescing them lets the UI render the
    /// whole run as a single connected timeline (rail + nodes) instead of N
    /// disconnected lone nodes. Anything else between two groups (thinking, a
    /// chart/artifact, the final answer) breaks the run, as intended. The merged
    /// block keeps the first group's id/turnId so diffing stays stable.
    ///
    /// Applied to the array handed to the view (not the cache) so that the
    /// memoizer's prefix/suffix incremental regeneration — which stores per-turn
    /// group blocks — still renders consecutive calls as one connected rail the
    /// moment the second call appears.
    static func coalesceToolGroups(_ blocks: [ContentBlock]) -> [ContentBlock] {
        var result: [ContentBlock] = []
        result.reserveCapacity(blocks.count)
        for block in blocks {
            if case let .toolCallGroup(calls) = block.kind,
                let prev = result.last,
                case let .toolCallGroup(prevCalls) = prev.kind
            {
                result[result.count - 1] = ContentBlock(
                    id: prev.id, turnId: prev.turnId,
                    kind: .toolCallGroup(calls: prevCalls + calls), position: prev.position)
            } else {
                result.append(block)
            }
        }
        return result
    }

    /// Call id a file-change block was built for.
    private static let fileDiffIdPrefix = "filediff-"
    private var fileDiffCallId: Substring? {
        guard case .fileDiff = kind, id.hasPrefix(Self.fileDiffIdPrefix) else { return nil }
        return id.dropFirst(Self.fileDiffIdPrefix.count)
    }

    /// Shows one file write as one row. The blocks for a write are a tool row
    /// (or the pending row) followed by its file row; the file row already
    /// names the file and shows its state, so the first one is dropped and its
    /// duration, repeat count and approval note move to the file row.
    ///
    /// A failed write and a dry run keep both rows: the tool row is the only
    /// place their result can be read.
    ///
    /// Display-time only, like `coalesceToolGroups`: the cached blocks keep
    /// both rows, so per-turn regeneration is unaffected.
    static func foldFileWrites(_ blocks: [ContentBlock]) -> [ContentBlock] {
        var result: [ContentBlock] = []
        result.reserveCapacity(blocks.count)
        for block in blocks {
            guard case .fileDiff(var diff) = block.kind, let callId = block.fileDiffCallId,
                diff.isStreamingPreview || !diff.isPreview, let previous = result.last
            else {
                result.append(block)
                continue
            }
            switch previous.kind {
            case .pendingToolCall where diff.isStreamingPreview && previous.turnId == block.turnId:
                result.removeLast()
                result.append(block)
            case let .toolCallGroup(calls):
                guard let call = calls.last, call.call.id == callId else {
                    result.append(block)
                    continue
                }
                result.removeLast()
                if calls.count > 1 {
                    result.append(
                        ContentBlock(
                            id: previous.id, turnId: previous.turnId,
                            kind: .toolCallGroup(calls: Array(calls.dropLast())), position: previous.position))
                }
                diff.duration = call.duration
                diff.repeatCount = call.repeatCount
                diff.approvalSkip = call.approvalSkip
                result.append(
                    ContentBlock(id: block.id, turnId: block.turnId, kind: .fileDiff(diff: diff), position: block.position))
            default:
                result.append(block)
            }
        }
        return result
    }

    /// Steps a run of activity blocks represents: each thinking segment, tool
    /// call and file change counts as one. A failed write keeps its tool row
    /// and its file row, and still counts once. Drives the rollup threshold
    /// and the group's step count.
    static func activityStepCount(of children: [ContentBlock]) -> Int {
        var steps = 0
        for (index, child) in children.enumerated() {
            switch child.kind {
            case .thinking, .pendingToolCall: steps += 1
            case let .toolCallGroup(calls): steps += calls.count
            case .fileDiff:
                if index > 0, case let .toolCallGroup(calls) = children[index - 1].kind,
                    let callId = child.fileDiffCallId, calls.last?.call.id == String(callId)
                {
                    continue
                }
                steps += 1
            default: break
            }
        }
        return steps
    }

    /// Files a finished run changed, for the collapsed row's summary.
    struct ActivityFileSummary: Equatable {
        /// Set when exactly one file changed.
        var fileName: String?
        var fileCount: Int
        var added: Int
        var removed: Int
    }

    static func activityFileSummary(of children: [ContentBlock]) -> ActivityFileSummary? {
        var paths: Set<String> = []
        var summary = ActivityFileSummary(fileName: nil, fileCount: 0, added: 0, removed: 0)
        for child in children {
            guard case let .fileDiff(diff) = child.kind, !diff.isPreview, !diff.isStreamingPreview else { continue }
            paths.insert(diff.path)
            summary.fileName = diff.fileName
            summary.added += diff.addedCount
            summary.removed += diff.removedCount
        }
        guard !paths.isEmpty else { return nil }
        summary.fileCount = paths.count
        if paths.count > 1 || summary.fileName?.isEmpty == true { summary.fileName = nil }
        return summary
    }

    /// Whether this activity row is still working. Unresolved tool calls only
    /// count while the table streams, so a saved chat holding a call that
    /// never resolved stays still.
    func isLiveActivity(isStreaming: Bool) -> Bool {
        switch kind {
        case let .thinking(_, _, streaming, _): return streaming
        case .pendingToolCall: return true
        case let .fileDiff(diff): return diff.isStreamingPreview
        case let .toolCallGroup(calls):
            return isStreaming && calls.contains { $0.result == nil && $0.unobservedResult == nil }
        default: return false
        }
    }

    /// What the run is doing now ("Writing index.html"), or nil once every
    /// step has finished.
    static func liveActivityTitle(of children: [ContentBlock], isStreaming: Bool) -> String? {
        guard let child = children.last(where: { $0.isLiveActivity(isStreaming: isStreaming) }) else { return nil }
        switch child.kind {
        case .thinking:
            return L("Thinking")
        case let .pendingToolCall(toolName, _, argSize):
            return ToolDisplayName.friendly(for: toolName, running: true, pendingBytes: argSize)
        case let .fileDiff(diff):
            return diff.liveTitle
        case let .toolCallGroup(calls):
            guard let call = calls.last(where: { $0.result == nil && $0.unobservedResult == nil }) else { return nil }
            return ToolDisplayName.friendly(
                for: call.call.function.name, running: true, arguments: call.call.function.arguments)
        default:
            return nil
        }
    }

    /// Rolls up every run of consecutive activity blocks (thinking, tool
    /// calls, file changes and the pending call) totalling ≥2 steps into a
    /// single `.activityGroup`, so agent loops (thought → tool → edit …)
    /// collapse to one summary row instead of stacking N disclosure rows. The
    /// threshold counts steps, not blocks: `coalesceToolGroups` has already
    /// merged an entire tool run into one block, so a lone group carrying many
    /// calls (the shape loaded chats take) must still roll up. Anything a
    /// person reads (a paragraph, chart, artifact, notice) breaks the run. A
    /// single step is left bare — hiding one row behind a group adds a click
    /// for no space savings.
    ///
    /// Applied at the display chokepoint (`BlockMemoizer.limited`), after
    /// `coalesceToolGroups` and `foldFileWrites`, and never stored in the
    /// cache, so incremental regeneration keeps stable per-turn ids.
    static func rollupActivityBlocks(_ blocks: [ContentBlock]) -> [ContentBlock] {
        var result: [ContentBlock] = []
        result.reserveCapacity(blocks.count)
        var run: [ContentBlock] = []

        func flushRun() {
            if activityStepCount(of: run) >= 2 {
                result.append(.activityGroup(children: run))
            } else {
                result.append(contentsOf: run)
            }
            run = []
        }

        for block in blocks {
            switch block.kind {
            case .thinking, .toolCallGroup, .fileDiff, .pendingToolCall:
                run.append(block)
            default:
                flushRun()
                result.append(block)
            }
        }
        flushRun()
        return result
    }

    /// Id of the activity group containing the given child block id in the
    /// displayed block array, or nil when the child renders bare. Used by
    /// ChatView's streaming expansion to open the enclosing rollup alongside
    /// the live thinking block.
    static func enclosingActivityGroupId(forChildId childId: String, in blocks: [ContentBlock]) -> String? {
        for block in blocks {
            if case let .activityGroup(children) = block.kind,
                children.contains(where: { $0.id == childId })
            {
                return block.id
            }
        }
        return nil
    }

    /// Largest `file_read` result (UTF-8 bytes) `knownFileContents` will
    /// JSON-parse. Bigger reads are left out of the index; an edit against
    /// them just keeps its placeholder card name until `path` streams.
    static let knownFileParseByteLimit = 1_048_576

    /// Per-entry character cap for `knownFileContents`.
    static let knownFileContentCap = 262_144

    /// Reconstructs a SharedArtifact from an enriched share_artifact tool result.
    /// Contents of every file the conversation has seen, keyed by path —
    /// `file_read` result text (line-number display prefixes stripped) and
    /// `file_write` argument content, latest version per path. Feeds
    /// `FileDiff.inferredEditPath`, which matches a streaming edit's
    /// `old_string` against these to name the card before its `path`
    /// argument streams.
    static func knownFileContents(in turns: [ChatTurn]) -> [(path: String, content: String)] {
        var latest: [String: String] = [:]
        for turn in turns {
            guard let calls = turn.toolCalls else { continue }
            for call in calls {
                switch call.function.name {
                case "file_read", "sandbox_read_file":
                    guard let result = turn.toolResults[call.id],
                        // Skip oversized reads before the full JSON parse:
                        // only a 256KB prefix is kept below anyway, and
                        // parsing multi-MB envelopes here hung the main thread.
                        result.utf8.count <= knownFileParseByteLimit,
                        let payload = ToolEnvelope.successPayload(result) as? [String: Any],
                        (payload["kind"] as? String) != "directory",
                        // Image and workbook envelopes carry descriptive
                        // text, not file bytes — never ground a diff on them.
                        (payload["kind"] as? String) != "image",
                        (payload["kind"] as? String) != "workbook",
                        (payload["source"] as? String) != "ocr_text",
                        let path = payload["path"] as? String, !path.isEmpty,
                        let text = payload["text"] as? String
                    else { continue }
                    // Cap BEFORE any per-line work: splitting a large payload
                    // on the main actor hung the UI for seconds
                    // (APPLE-MACOS-2YA). Only the capped prefix is ever
                    // returned, so nothing is lost.
                    var capped = text.prefix(knownFileContentCap)
                    let content: String
                    if payload["line_format"] == nil {
                        content = String(capped)
                    } else {
                        // Drop a line cut mid-way by the cap so a truncated
                        // `<line number>|` prefix is never kept as content.
                        if capped.endIndex < text.endIndex, let lastNewline = capped.lastIndex(of: "\n") {
                            capped = capped[..<lastNewline]
                        }
                        // Reads render each line as `<line number>|<content>`;
                        // strip the display prefix so excerpts match raw bytes.
                        content = String(capped).components(separatedBy: "\n")
                            .map { line -> Substring in
                                guard let bar = line.firstIndex(of: "|") else { return line[...] }
                                return line[line.index(after: bar)...]
                            }
                            .joined(separator: "\n")
                    }
                    latest[path] = content
                case "file_write", "sandbox_write_file":
                    guard let data = call.function.arguments.data(using: .utf8),
                        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                        let path = (obj["path"] as? String), !path.isEmpty,
                        let content = obj["content"] as? String
                    else { continue }
                    // Appends only add bytes; overwrites replace them. Entries
                    // stay within the cap so repeated appends can't grow them.
                    if (obj["mode"] as? String) == "append" {
                        let base = latest[path] ?? ""
                        latest[path] = String((base + content.prefix(knownFileContentCap)).prefix(knownFileContentCap))
                    } else {
                        latest[path] = String(content.prefix(knownFileContentCap))
                    }
                default:
                    continue
                }
            }
        }
        // This index is rebuilt on the streaming UI tick and matched with
        // `String.contains` — cap each entry so a huge file_read (up to 5MB)
        // can't turn the tick into a main-thread scan. An excerpt past the
        // cap just leaves the card on its placeholder.
        return latest.map { (path: $0.key, content: String($0.value.prefix(knownFileContentCap))) }
    }

    private static func parseSharedArtifactFromResult(_ result: String) -> SharedArtifact? {
        SharedArtifact.fromEnrichedToolResult(result)
    }

    private static func isArtifactRenderingToolName(_ name: String) -> Bool {
        name == "share_artifact" || NativeImageToolArtifactBridge.isNativeImageTool(name)
    }

    /// Parses a ChartSpec from a render_chart tool result marker.
    /// Accepts both the legacy raw marker block and the new envelope shape
    /// where the marker block lives inside `result.text`.
    private static func parseChartSpecFromResult(_ result: String) -> ChartSpec? {
        let source: String
        if let payload = ToolEnvelope.successPayload(result) as? [String: Any],
            let text = payload["text"] as? String
        {
            source = text
        } else {
            source = result
        }
        guard let start = source.range(of: "---CHART_START---\n"),
            let end = source.range(of: "\n---CHART_END---")
        else { return nil }
        let json = String(source[start.upperBound ..< end.lowerBound])
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ChartSpec.self, from: data)
    }

    /// Splits text into paragraph and chart blocks by detecting ```chart fenced blocks.
    /// During streaming, incomplete fences (no closing ```) are left as plain paragraphs
    /// and re-evaluated on the next sync once the closing fence arrives.
    private static func extractChartBlocks(
        from text: String,
        turnId: UUID,
        isStreaming: Bool,
        role: MessageRole
    ) -> [ContentBlock] {
        let fence = "```chart"
        guard text.contains(fence) else {
            return [
                .paragraph(
                    turnId: turnId,
                    index: 0,
                    text: text,
                    isStreaming: isStreaming,
                    role: role,
                    position: .middle
                )
            ]
        }

        var blocks: [ContentBlock] = []
        var remaining = text
        var paraIndex = 0

        while let fenceStart = remaining.range(of: fence) {
            let before = String(remaining[..<fenceStart.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !before.isEmpty {
                blocks.append(
                    .paragraph(
                        turnId: turnId,
                        index: paraIndex,
                        text: before,
                        isStreaming: false,
                        role: role,
                        position: .middle
                    )
                )
                paraIndex += 1
            }

            let afterFence = remaining[fenceStart.upperBound...]
            if let closeRange = afterFence.range(of: "```") {
                let json = String(afterFence[..<closeRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                remaining = String(afterFence[closeRange.upperBound...])

                if let data = json.data(using: .utf8),
                    let spec = try? JSONDecoder().decode(ChartSpec.self, from: data)
                {
                    blocks.append(.chart(turnId: turnId, spec: spec.normalized, position: .middle))
                } else {
                    // Malformed JSON — show as readable code block so user can see what was emitted
                    let errText = "⚠️ Could not render chart — invalid spec:\n```\n\(json)\n```"
                    blocks.append(
                        .paragraph(
                            turnId: turnId,
                            index: paraIndex,
                            text: errText,
                            isStreaming: false,
                            role: role,
                            position: .middle
                        )
                    )
                    paraIndex += 1
                }
            } else {
                // No closing fence yet — streaming in progress; leave as plain text for now
                let partialText = fence + String(afterFence)
                blocks.append(
                    .paragraph(
                        turnId: turnId,
                        index: paraIndex,
                        text: partialText,
                        isStreaming: isStreaming,
                        role: role,
                        position: .middle
                    )
                )
                paraIndex += 1
                remaining = ""
                break
            }
        }

        let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty {
            blocks.append(
                .paragraph(
                    turnId: turnId,
                    index: paraIndex,
                    text: tail,
                    isStreaming: isStreaming,
                    role: role,
                    position: .middle
                )
            )
        }

        return blocks.isEmpty
            ? [
                .paragraph(
                    turnId: turnId,
                    index: 0,
                    text: text,
                    isStreaming: isStreaming,
                    role: role,
                    position: .middle
                )
            ]
            : blocks
    }

    /// Stable id prefix for clarify-question paragraph blocks (see
    /// `makeClarifyQuestionBlock`). Renderers use `isClarifyQuestion`
    /// to special-case their chrome — keep the prefix and the check
    /// in lockstep.
    private static let clarifyQuestionIdPrefix = "clarifyq-"

    /// True when this block is the inline "Asked: …" scrollback
    /// paragraph generated for a `clarify` tool call.
    public var isClarifyQuestion: Bool {
        id.hasPrefix(Self.clarifyQuestionIdPrefix)
    }

    /// Build the inline "Asked: …" paragraph block for a `clarify`
    /// tool call. Returns nil when the arguments don't decode to a
    /// usable question (matches what the overlay would have skipped).
    /// Reuses the paragraph kind so the existing markdown renderer
    /// handles it without a dedicated block type — the blockquote +
    /// bold prefix gives the question its own visual weight inside
    /// the assistant turn.
    private static func makeClarifyQuestionBlock(turnId: UUID, call: ToolCall) -> ContentBlock? {
        guard let payload = ClarifyTool.parse(argumentsJSON: call.function.arguments) else {
            return nil
        }
        return ContentBlock(
            // Key on the call id so multiple clarifies in one turn
            // (rare, but legal) each get a distinct stable block id.
            id: "\(clarifyQuestionIdPrefix)\(turnId.uuidString)-\(call.id)",
            turnId: turnId,
            kind: .paragraph(
                index: -1,
                text: "> **Asked:** \(payload.question)",
                isStreaming: false,
                role: .assistant
            ),
            position: .middle
        )
    }

    /// Tools whose results are surfaced through dedicated inline UI
    /// (todo banner, completion banner, clarify overlay) rather than
    /// the generic tool-call chip group, plus the Orchestrator's retired
    /// `state` call, which saved chats still carry and is never shown.
    /// Centralized so the chip filter and any other render-time skip stay
    /// in lockstep.
    private static let agentLoopToolNames: Set<String> = ["todo", "complete", "clarify", "state"]

    static func isAgentLoopToolName(_ name: String) -> Bool {
        agentLoopToolNames.contains(name)
    }

    /// True when the trimmed content is nothing but one or more standalone
    /// markdown images — the shape an image-generation reply takes. Used to
    /// drop the Insights / Read-aloud footer actions, which have nothing to
    /// act on for a pure-image turn.
    private static let standaloneImageLineRegex = try? NSRegularExpression(
        pattern: #"^!\[[^\]]*\]\([^)]+\)$"#
    )

    static func isImageOnlyContent(_ content: String) -> Bool {
        guard let regex = standaloneImageLineRegex else { return false }
        let lines =
            content
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        return lines.allSatisfy { line in
            let range = NSRange(line.startIndex ..< line.endIndex, in: line)
            return regex.firstMatch(in: line, range: range) != nil
        }
    }

    /// Chat-settings toggle gating `rollupActivityBlocks`. Default off —
    /// opt-in like "Expand Thinking While Streaming". Read per display
    /// rebuild, served from a memo that the toggle's change notification
    /// clears, so flipping it still applies to open chats without relaunch.
    enum ActivityRollupSetting {
        static let defaultsKey = "chatActivityRollupEnabled"

        /// Memoized value plus the observers that clear it.
        ///
        /// This is read once per display rebuild, which during streaming means
        /// several times a second on the main thread. The `UserDefaults` read
        /// is not free: when cfprefsd is busy it blocks on an XPC round-trip,
        /// which showed up as main-thread hangs on the streaming path. The
        /// memo holds the value between changes instead.
        ///
        /// It cannot go stale: the toggle is the only writer, and both the
        /// app's own change notification and the system-wide
        /// `UserDefaults.didChangeNotification` clear the memo, so the next
        /// read re-reads `UserDefaults`.
        private static let lock = NSLock()
        nonisolated(unsafe) private static var memo: Bool?
        nonisolated(unsafe) private static var observersInstalled = false

        static var isEnabled: Bool {
            lock.lock()
            defer { lock.unlock() }
            installObserversLocked()
            if let memo { return memo }
            // Default ON: absent key reads as enabled, so only an explicit
            // user opt-out (stored false) disables the rollup.
            let value =
                UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true
            memo = value
            return value
        }

        /// Drop the memo so the next read hits `UserDefaults` again.
        static func invalidate() {
            lock.lock()
            memo = nil
            lock.unlock()
        }

        private static func installObserversLocked() {
            guard !observersInstalled else { return }
            observersInstalled = true
            let center = NotificationCenter.default
            for name in [
                ContentBlock.activityRollupSettingChanged,
                UserDefaults.didChangeNotification,
            ] {
                center.addObserver(
                    forName: name, object: nil, queue: nil
                ) { _ in
                    invalidate()
                }
            }
        }
    }

    /// Posted by Chat settings when the rollup toggle flips, so open chat
    /// sessions rebuild their visible blocks with the new grouping.
    static let activityRollupSettingChanged = Notification.Name("activityRollupSettingChanged")

    private static func assignPositions(to blocks: [ContentBlock]) -> [ContentBlock] {
        guard !blocks.isEmpty else { return blocks }
        return blocks.enumerated().map { index, block in
            let position: BlockPosition =
                blocks.count == 1 ? .only : (index == 0 ? .first : (index == blocks.count - 1 ? .last : .middle))
            return block.withPosition(position)
        }
    }

}


extension ContentBlock {
    /// The table and inspector both hide normal benchmark rows; their metadata
    /// belongs in the action overflow. Only the actual reasoning warning stays,
    /// unless the agent opted into Show Response Metrics.
    static func tablePresentationBlocks(
        _ blocks: [ContentBlock], showResponseMetrics: Bool = false
    ) -> [ContentBlock] {
        blocks.filter { block in
            if case let .generationStats(_, _, _, unclosed, _, _, _) = block.kind {
                return showResponseMetrics || unclosed
            }
            return true
        }
    }
}
