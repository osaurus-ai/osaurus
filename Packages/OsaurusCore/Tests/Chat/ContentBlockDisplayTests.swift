import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ContentBlockDisplayTests {
    @Test
    func assistantVisibleContent_hidesGeminiMetadata() {
        let assistant = ChatTurn(
            role: .assistant,
            content: "\u{200B}ts:CiQabcDEF123+/=_\u{200B}Dependencies installed."
        )

        #expect(assistant.visibleContent == "Dependencies installed.")
    }

    @Test
    func assistantVisibleContent_hidesCallEndMarker() {
        let assistant = ChatTurn(role: .assistant, content: "Have a great day! [end call]")
        #expect(assistant.visibleContent == "Have a great day!")
        let user = ChatTurn(role: .user, content: "what does [end call] do?")
        #expect(user.visibleContent == "what does [end call] do?")
    }

    @Test
    func assistantParagraphs_useVisibleContent() {
        let assistant = ChatTurn(
            role: .assistant,
            content: "\u{200B}ts:CiQabcDEF123+/=_\u{200B}Dependencies installed."
        )

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let paragraphText = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }.first

        #expect(paragraphText == "Dependencies installed.")
    }

    @Test
    func assistantWhitespaceOnlyCompletion_rendersFallbackInsteadOfBlankParagraph() {
        let assistant = ChatTurn(role: .assistant, content: "\n\n\n")
        assistant.generationTokenCount = 32
        assistant.generationTokensPerSecond = 19.5

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let paragraphTexts = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }

        #expect(paragraphTexts == ["No visible text was produced."])
    }

    @Test
    func assistantReasoningOnlyCompletion_rendersThinkingNotBlankFallback() {
        let assistant = ChatTurn(role: .assistant, content: "\n\n")
        assistant.thinking = "The user greeted us."
        assistant.generationTokenCount = 12

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let thinkingText = blocks.compactMap { block -> String? in
            guard case let .thinking(_, text, _, _) = block.kind else { return nil }
            return text
        }.first
        let paragraphTexts = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }

        #expect(thinkingText == "The user greeted us.")
        #expect(paragraphTexts.isEmpty)
    }

    @Test
    func assistantReasoningOnlyCompletion_keepsAssistantActionsAvailable() {
        let assistant = ChatTurn(role: .assistant, content: "\n")
        assistant.thinking = "Reasoning transcript"
        assistant.generationTokenCount = 8

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let hasActions = blocks.contains { block in
            if case .assistantActions = block.kind { return true }
            return false
        }

        #expect(hasActions)
    }

    @Test
    func billedBlankCompletion_rendersEmptyResponseNoticeInsteadOfFallback() {
        let assistant = ChatTurn(role: .assistant, content: "\n\n")
        assistant.generationTokenCount = 3
        assistant.routerBilling = RouterBillingSummary(
            costMicro: "1234",
            status: "completed",
            tokenSource: "provider",
            inputTokens: 11,
            outputTokens: 3
        )

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let notice = blocks.compactMap { block -> (Int, String, String)? in
            guard case let .emptyResponseNotice(_, tokens, cost, status) = block.kind else { return nil }
            return (tokens, cost, status)
        }.first
        let paragraphTexts = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }

        #expect(notice?.0 == 3)
        #expect(notice?.1 == "1234")
        #expect(notice?.2 == "completed")
        // The notice replaces the generic "No visible text was produced." line.
        #expect(paragraphTexts.isEmpty)
    }

    @Test
    func billedTurnWithVisibleContent_rendersContentNotNotice() {
        let assistant = ChatTurn(role: .assistant, content: "Here is your answer.")
        assistant.routerBilling = RouterBillingSummary(
            costMicro: "500",
            status: "completed",
            tokenSource: "provider",
            inputTokens: 8,
            outputTokens: 5
        )

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let hasNotice = blocks.contains { if case .emptyResponseNotice = $0.kind { return true } else { return false } }
        let paragraphText = blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }.first

        #expect(!hasNotice)
        #expect(paragraphText == "Here is your answer.")
    }

    @Test
    func userVisibleContent_preservesOriginalText() {
        let user = ChatTurn(role: .user, content: "ts:debug-token should stay visible for user content")

        #expect(user.visibleContent == "ts:debug-token should stay visible for user content")
    }

    @Test
    func userParagraphs_preserveOriginalText() {
        let user = ChatTurn(role: .user, content: "ts:debug-token should stay visible for user content")

        let blocks = ContentBlock.generateBlocks(
            from: [user],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let userText = blocks.compactMap { block -> String? in
            guard case let .userMessage(text, _, _, _, _, _, _) = block.kind else { return nil }
            return text
        }.first

        #expect(userText == "ts:debug-token should stay visible for user content")
    }

    @Test
    func imageGenerateToolResult_rendersSharedArtifactCard() throws {
        let assistant = ChatTurn(role: .assistant, content: "")
        let call = ToolCall(
            id: "call_image_1",
            type: "function",
            function: ToolCallFunction(name: "image", arguments: #"{"prompt":"green apple"}"#)
        )
        assistant.toolCalls = [call]
        assistant.toolResults[call.id] = ToolEnvelope.success(
            tool: "image",
            text: try Self.enrichedArtifactMarker(
                filename: "green-apple.png",
                mimeType: "image/png",
                hostPath: "/tmp/green-apple.png",
                contextId: "chat-context"
            )
        )

        let blocks = ContentBlock.generateBlocks(
            from: [assistant],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let artifact = blocks.compactMap { block -> SharedArtifact? in
            guard case let .sharedArtifact(artifact) = block.kind else { return nil }
            return artifact
        }.first

        #expect(artifact?.filename == "green-apple.png")
        #expect(artifact?.mimeType == "image/png")
        #expect(artifact?.hostPath == "/tmp/green-apple.png")
    }

    @Test
    func rollupActivity_groupsConsecutiveThinkingAndToolRuns() {
        let turn1 = UUID()
        let turn2 = UUID()
        let thinking = ContentBlock.thinking(
            turnId: turn1, index: 0, text: "reasoning", isStreaming: false,
            duration: 1.2, position: .middle
        )
        let tools = ContentBlock.toolCallGroup(
            turnId: turn2, calls: [Self.toolCallItem(id: "call-1")], position: .middle
        )
        let answer = ContentBlock.paragraph(
            turnId: turn2, index: 0, text: "answer", isStreaming: false,
            role: .assistant, position: .last
        )

        let rolled = ContentBlock.rollupActivityBlocks([thinking, tools, answer])

        #expect(rolled.count == 2)
        guard case let .activityGroup(children) = rolled[0].kind else {
            Issue.record("expected leading activityGroup, got \(rolled[0].kind)")
            return
        }
        #expect(children.map(\.id) == [thinking.id, tools.id])
        #expect(rolled[0].id == ContentBlock.activityGroupId(firstChildId: thinking.id))
        #expect(rolled[0].turnId == turn1)
        #expect(rolled[1].id == answer.id)
        #expect(
            ContentBlock.enclosingActivityGroupId(forChildId: thinking.id, in: rolled)
                == rolled[0].id
        )
    }

    @Test
    func rollupActivity_leavesSingleBlocksAndOtherKindsBare() {
        let turnId = UUID()
        let thinking = ContentBlock.thinking(
            turnId: turnId, index: 0, text: "reasoning", isStreaming: true,
            duration: nil, position: .middle
        )
        let answer = ContentBlock.paragraph(
            turnId: turnId, index: 0, text: "answer", isStreaming: false,
            role: .assistant, position: .last
        )

        let rolled = ContentBlock.rollupActivityBlocks([thinking, answer])

        #expect(rolled.map(\.id) == [thinking.id, answer.id])
        #expect(ContentBlock.enclosingActivityGroupId(forChildId: thinking.id, in: rolled) == nil)
    }

    @Test
    func rollupActivity_groupsLoneToolGroupByStepCount() {
        // Loaded chats coalesce a whole tool run into one block; the rollup
        // threshold counts steps, so a lone multi-call group still rolls up
        // while a lone single-call group stays bare.
        let turnId = UUID()
        let multi = ContentBlock.toolCallGroup(
            turnId: turnId,
            calls: [Self.toolCallItem(id: "call-1"), Self.toolCallItem(id: "call-2")],
            position: .middle
        )
        let single = ContentBlock.toolCallGroup(
            turnId: turnId, calls: [Self.toolCallItem(id: "call-3")], position: .middle
        )
        let answer = ContentBlock.paragraph(
            turnId: turnId, index: 0, text: "answer", isStreaming: false,
            role: .assistant, position: .last
        )

        let rolledMulti = ContentBlock.rollupActivityBlocks([multi, answer])
        guard case .activityGroup = rolledMulti[0].kind else {
            Issue.record("expected multi-call group to roll up, got \(rolledMulti[0].kind)")
            return
        }

        let rolledSingle = ContentBlock.rollupActivityBlocks([single, answer])
        #expect(rolledSingle.map(\.id) == [single.id, answer.id])
    }

    // MARK: - File writes in the activity row

    private static func diff(
        _ path: String, added: Int = 1, preview: Bool = false, streaming: Bool = false
    ) -> FileDiff {
        let patch = "@@ -0,0 +1,\(added) @@\n" + (0 ..< added).map { "+line \($0)" }.joined(separator: "\n")
        var diff = FileDiff.fromUnifiedDiff(patch, path: path, isPreview: preview)
        diff.isStreamingPreview = streaming
        return diff
    }

    private static func diffBlock(_ callId: String, turn: UUID, _ diff: FileDiff) -> ContentBlock {
        ContentBlock.fileDiff(turnId: turn, callId: callId, diff: diff, position: .middle)
    }

    @Test
    func foldFileWrites_replacesTheToolRowAndKeepsItsFacts() {
        let turn = UUID()
        var write = Self.toolCallItem(id: "w")
        write.duration = 2
        let tools = ContentBlock.toolCallGroup(
            turnId: turn, calls: [Self.toolCallItem(id: "a"), write], position: .middle)
        let folded = ContentBlock.foldFileWrites([tools, Self.diffBlock("w", turn: turn, Self.diff("site/index.html"))])

        #expect(folded.count == 2)
        guard case let .toolCallGroup(calls) = folded[0].kind, case let .fileDiff(diff) = folded[1].kind else {
            Issue.record("expected the other call, then the file row")
            return
        }
        #expect(folded[0].id == tools.id)
        #expect(calls.map(\.call.id) == ["a"])
        #expect(diff.duration == 2)
        #expect(ContentBlock.activityStepCount(of: folded) == 2)
    }

    @Test
    func foldFileWrites_keepsTheResultOfAFailedWrite() {
        let turn = UUID()
        let tools = ContentBlock.toolCallGroup(turnId: turn, calls: [Self.toolCallItem(id: "w")], position: .middle)
        let blocks = [tools, Self.diffBlock("w", turn: turn, Self.diff("index.html", preview: true))]

        #expect(ContentBlock.foldFileWrites(blocks) == blocks)
        #expect(ContentBlock.activityStepCount(of: blocks) == 1, "one write, shown in two rows")
    }

    @Test
    func foldFileWrites_replacesThePendingRowWhileContentStreams() {
        let turn = UUID()
        let pending = ContentBlock.pendingToolCall(
            turnId: turn, toolName: "file_write", argPreview: nil, argSize: 40, position: .middle)
        let streaming = Self.diffBlock("pending-\(turn)", turn: turn, Self.diff("index.html", streaming: true))

        #expect(ContentBlock.foldFileWrites([pending, streaming]).map(\.id) == [streaming.id])
        #expect(ContentBlock.foldFileWrites([pending]).map(\.id) == [pending.id])
    }

    @Test
    func rollupActivity_absorbsFileChangesAndThePendingCall() {
        let turn = UUID()
        let thinking = ContentBlock.thinking(
            turnId: turn, index: 0, text: "plan", isStreaming: false, duration: 1, position: .middle)
        let pending = ContentBlock.pendingToolCall(
            turnId: turn, toolName: "web_search", argPreview: nil, argSize: 0, position: .middle)
        let rolled = ContentBlock.rollupActivityBlocks([
            thinking, Self.diffBlock("w", turn: turn, Self.diff("index.html")), pending,
        ])

        #expect(rolled.count == 1)
        guard case let .activityGroup(children) = rolled.first?.kind else {
            Issue.record("expected one activity group")
            return
        }
        #expect(ContentBlock.activityStepCount(of: children) == 3)
        #expect(NativeActivityGroupView.totalDuration(of: children) == 1)
    }

    @Test
    func activityFileSummary_namesOneFileAndCountsSeveral() {
        let turn = UUID()
        let first = Self.diffBlock("1", turn: turn, Self.diff("site/index.html", added: 3))
        let again = Self.diffBlock("2", turn: turn, Self.diff("site/index.html", added: 2))
        let other = Self.diffBlock("3", turn: turn, Self.diff("site/style.css", added: 4))
        let failed = Self.diffBlock("4", turn: turn, Self.diff("site/app.js", added: 9, preview: true))

        let one = ContentBlock.activityFileSummary(of: [first, again, failed])
        #expect(one == .init(fileName: "index.html", fileCount: 1, added: 5, removed: 0))
        let two = ContentBlock.activityFileSummary(of: [first, again, other])
        #expect(two == .init(fileName: nil, fileCount: 2, added: 9, removed: 0))
        #expect(ContentBlock.activityFileSummary(of: [failed]) == nil)
    }

    @Test
    func liveActivityTitle_followsTheLastRunningStep() {
        let turn = UUID()
        let done = ContentBlock.thinking(
            turnId: turn, index: 0, text: "plan", isStreaming: false, duration: 1, position: .middle)
        let writing = Self.diffBlock("w", turn: turn, Self.diff("site/index.html", streaming: true))

        #expect(ContentBlock.liveActivityTitle(of: [done], isStreaming: true) == nil)
        #expect(
            ContentBlock.liveActivityTitle(of: [done, writing], isStreaming: true)
                == L("Writing \("index.html")"))
        // A saved chat can hold a call that never resolved; it isn't running.
        let unresolved = ContentBlock.toolCallGroup(
            turnId: turn,
            calls: [
                ToolCallItem(
                    call: ToolCall(
                        id: "u", type: "function", function: ToolCallFunction(name: "web_search", arguments: "{}")),
                    result: nil)
            ], position: .middle)
        #expect(ContentBlock.liveActivityTitle(of: [unresolved], isStreaming: false) == nil)
        #expect(ContentBlock.liveActivityTitle(of: [unresolved], isStreaming: true) != nil)
    }

    private static func toolCallItem(id: String) -> ToolCallItem {
        ToolCallItem(
            call: ToolCall(
                id: id,
                type: "function",
                function: ToolCallFunction(name: "web_search", arguments: "{}")
            ),
            result: "{}",
            duration: 0.2
        )
    }

    private static func enrichedArtifactMarker(
        filename: String,
        mimeType: String,
        hostPath: String,
        contextId: String
    ) throws -> String {
        let metadata: [String: Any] = [
            "filename": filename,
            "mime_type": mimeType,
            "has_content": false,
            "host_path": hostPath,
            "context_id": contextId,
            "context_type": ArtifactContextType.chat.rawValue,
            "file_size": 128,
        ]
        let data = try JSONSerialization.data(withJSONObject: metadata, options: .osaurusCanonical)
        let jsonLine = String(decoding: data, as: UTF8.self)
        return SharedArtifact.startMarker + jsonLine + SharedArtifact.endMarker
    }

    // MARK: - Cancelled-turn visibility (issue #2510)

    private func paragraphTexts(_ blocks: [ContentBlock]) -> [String] {
        blocks.compactMap { block -> String? in
            guard case let .paragraph(_, text, _, _) = block.kind else { return nil }
            return text
        }
    }

    @Test
    func cancelledEmptyTurn_rendersInterruptedNotice() {
        let cancelled = ChatTurn(role: .assistant, content: "")
        cancelled.terminalStopReason = "cancelled"

        let blocks = ContentBlock.generateBlocks(
            from: [cancelled],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        #expect(
            paragraphTexts(blocks)
                == ["Interrupted — stopped before a response was produced."])
    }

    @Test
    func cancelledThinkingOnlyTurn_rendersThinkingAndInterruptedNotice() {
        let cancelled = ChatTurn(role: .assistant, content: "")
        cancelled.thinking = "Working out the tides..."
        cancelled.terminalStopReason = "cancelled"

        let blocks = ContentBlock.generateBlocks(
            from: [cancelled],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        let hasThinking = blocks.contains { block in
            if case .thinking = block.kind { return true }
            return false
        }
        #expect(hasThinking)
        #expect(
            paragraphTexts(blocks)
                == ["Interrupted — stopped before a response was produced."])
    }

    @Test
    func nonCancelledEmptyTurn_staysBlockless() {
        // Without a cancel marker, billing, or generation stats the empty
        // turn keeps its historical no-block behavior.
        let empty = ChatTurn(role: .assistant, content: "")

        let blocks = ContentBlock.generateBlocks(
            from: [empty],
            streamingTurnId: nil,
            agentName: "Assistant"
        )

        #expect(paragraphTexts(blocks).isEmpty)
    }

    @Test
    func streamingEmptyCancelStampedTurn_showsTypingNotInterrupted() {
        // A turn still streaming must never show the interruption line —
        // the marker only renders once the run is over.
        let streaming = ChatTurn(role: .assistant, content: "")
        streaming.terminalStopReason = "cancelled"

        let blocks = ContentBlock.generateBlocks(
            from: [streaming],
            streamingTurnId: streaming.id,
            agentName: "Assistant"
        )

        #expect(paragraphTexts(blocks).isEmpty)
    }

    // MARK: - Dispatch envelopes

    private func userMessageBlock(_ blocks: [ContentBlock]) -> (text: String, envelope: DispatchEnvelope?, block: ContentBlock)? {
        for block in blocks {
            if case let .userMessage(text, _, _, _, envelope, _, _) = block.kind {
                return (text, envelope, block)
            }
        }
        return nil
    }

    @Test
    func envelopedUserTurn_yieldsUserMessageWithEnvelopeAndDisplayedSearchText() throws {
        let raw = ChannelRemoteSafetyGate.wrapUntrustedContent(
            "Can you check ticket 4821 for me?",
            source: "n8n connection c1, conversation demo-helpdesk, sender workflow"
        )
        let user = ChatTurn(role: .user, content: raw)
        let assistant = ChatTurn(role: .assistant, content: "Looking now.")

        let blocks = ContentBlock.generateBlocks(
            from: [user, assistant],
            streamingTurnId: nil,
            agentName: "Assistant",
            sessionSource: .channel
        )

        let message = try #require(userMessageBlock(blocks))
        // Raw text stays the stored envelope; the display text is the message.
        #expect(message.text == raw)
        let envelope = try #require(message.envelope)
        #expect(envelope.displayText == "Can you check ticket 4821 for me?")
        #expect(message.block.searchableText == envelope.displayText)
        #expect(message.block.searchableText?.contains("[Untrusted") == false)
    }

    @Test
    func ordinaryUserTurn_hasNoEnvelope() throws {
        let user = ChatTurn(role: .user, content: "Just a normal question")
        let blocks = ContentBlock.generateBlocks(
            from: [user],
            streamingTurnId: nil,
            agentName: "Assistant",
            sessionSource: .channel
        )
        let message = try #require(userMessageBlock(blocks))
        #expect(message.envelope == nil)
        #expect(message.block.searchableText == "Just a normal question")
    }

    @Test
    func envelopedUserMessage_equalityTracksEnvelope() {
        let raw = AgentDelegationDispatcher.delegatedPrompt(input: "Do X")
        let turnId = UUID()
        let now = Date()
        let envelope = DispatchEnvelope.parse(raw, sessionSource: .delegation)
        let a = ContentBlock.userMessage(
            turnId: turnId, text: raw, attachments: [], timestamp: now,
            responseTurnId: nil, envelope: envelope, position: .only
        )
        let b = ContentBlock.userMessage(
            turnId: turnId, text: raw, attachments: [], timestamp: now,
            responseTurnId: nil, envelope: envelope, position: .only
        )
        let c = ContentBlock.userMessage(
            turnId: turnId, text: raw, attachments: [], timestamp: now,
            responseTurnId: nil, envelope: nil, position: .only
        )
        #expect(a.kind == b.kind)
        #expect(a.kind != c.kind)
    }

    @Test
    func findMatchTotal_matchesBlockLevelCount_forEnvelopedTurn() {
        // "instructions" appears in the hidden delegation contract and the
        // channel wrapper; "ticket" only in the message. The find bar must
        // count exactly what the block paints.
        let raw = ChannelRemoteSafetyGate.wrapUntrustedContent(
            "Ticket 12 and ticket 13 are both open.",
            source: "Slack workspace T1, channel C1, sender U1"
        )
        let user = ChatTurn(role: .user, content: raw)
        let assistant = ChatTurn(role: .assistant, content: "Both tickets are assigned.")

        let blocks = ContentBlock.generateBlocks(
            from: [user, assistant],
            streamingTurnId: nil,
            agentName: "Assistant",
            sessionSource: .channel
        )
        var blockCount = 0
        for block in blocks {
            blockCount += ChatFindMatcher.occurrenceCount(of: "ticket", in: block.searchableText ?? "")
        }
        let (state, _) = ChatFindMatcher.recompute(
            query: "ticket",
            turns: [user, assistant],
            sessionSource: .channel,
            previous: ChatFindState(),
            preserveCurrentMatch: false
        )
        #expect(blockCount == 3)
        #expect(state.matches.count == blockCount)

        // A word that only lives in the hidden wrapper is not a match.
        let (hidden, _) = ChatFindMatcher.recompute(
            query: "instructions",
            turns: [user, assistant],
            sessionSource: .channel,
            previous: ChatFindState(),
            preserveCurrentMatch: false
        )
        #expect(raw.localizedCaseInsensitiveContains("instructions"))
        #expect(hidden.matches.isEmpty)
    }
}
