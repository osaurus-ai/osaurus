//
//  RemoteSessionContinuationTests.swift
//  OsaurusCoreTests
//
//  Query-string parsing, and how stored chat turns become the messages a
//  hosted run continues from.
//

import Foundation
import Testing

@testable import OsaurusCore

struct QueryItemsTests {
    @Test func queryItemsParsesFiltersAndDecodesPercentEscapes() {
        let items = HTTPHandler.queryItems(from: "/sessions?agent_id=ABC&limit=25&title=hello%20there")
        #expect(items["agent_id"] == "ABC")
        #expect(items["limit"] == "25")
        #expect(items["title"] == "hello there")
        #expect(HTTPHandler.queryItems(from: "/sessions").isEmpty)
    }
}

@MainActor
struct RemoteSessionContinuationTests {
    @Test func storedTurnsBecomeModelMessages() throws {
        let call = ToolCall(
            id: "c1",
            type: "function",
            function: ToolCallFunction(name: "web_search", arguments: "{}")
        )
        let user = try #require(RemoteSessionContinuation.message(from: .init(role: .user, content: "hi")))
        #expect(user.role == "user")
        #expect(user.content == "hi")

        let assistant = try #require(
            RemoteSessionContinuation.message(from: .init(role: .assistant, content: "", toolCalls: [call]))
        )
        #expect(assistant.tool_calls?.count == 1)

        let toolTurn = try #require(
            RemoteSessionContinuation.message(
                from: .init(role: .tool, content: "result", toolCallId: "c1")
            )
        )
        #expect(toolTurn.tool_call_id == "c1")
    }

    @Test func emptyAndExcludedTurnsAreSkipped() {
        #expect(RemoteSessionContinuation.message(from: .init(role: .assistant, content: "")) == nil)
        #expect(RemoteSessionContinuation.message(from: .init(role: .system, content: "prompt")) == nil)
        #expect(
            RemoteSessionContinuation.message(
                from: .init(role: .user, content: "old", modelContextExcluded: true)
            ) == nil
        )
    }

    @Test func replayKeepsOpaqueSignedAndReasoningOnlyTurns() throws {
        let native = try ResponsesHistoryFixture.turn()
        let items = try ResponsesHistoryFixture.items()
        let opaqueItem = try #require(items.last)
        let opaqueOnly = ChatTurnData(
            role: .assistant, content: "", responsesOutputItems: [opaqueItem]
        )
        var signedOnly = ChatTurnData(role: .assistant, content: "")
        signedOnly.anthropicThinkingBlocks = try ResponsesHistoryFixture.signedBlocks()
        let reasoningOnly = ChatTurnData(role: .assistant, content: "", thinking: "Retained earlier reasoning")
        var excluded = try ResponsesHistoryFixture.turn()
        excluded.modelContextExcluded = true
        let turns = [
            ChatTurnData(role: .system, content: "Not replayed"), native, opaqueOnly, signedOnly, reasoningOnly, excluded,
        ]
        let history = turns.compactMap(RemoteSessionContinuation.message(from:))
        try #require(history.count == 4)
        let replay = try #require(history.first)
        #expect(replay.reasoning_content == native.thinking)
        #expect(replay.reasoning_item_id == native.reasoningItemId && replay.reasoning_encrypted == native.reasoningEncrypted)
        #expect(replay.responses_output_items == native.responsesOutputItems)
        #expect(replay.tool_calls?.map(\.id) == ["call_b", "call_a"])
        #expect(replay.tool_calls?.first?.function.arguments == #"{"count":"7"}"#)
        #expect(history[1].content == "" && history[1].responses_output_items == opaqueOnly.responsesOutputItems)
        #expect(history[2].content == "" && history[2].anthropic_thinking_blocks == signedOnly.anthropicThinkingBlocks)
        #expect(history[3].content == "" && history[3].reasoning_content == "Retained earlier reasoning")
    }

    @Test func storedHistoryReplaysOpaqueSignedAndReasoningOnlyTurns() async throws {
        try await ChatHistoryTestStorage.run {
            let native = try ResponsesHistoryFixture.turn()
            let items = try ResponsesHistoryFixture.items()
            let opaqueItem = try #require(items.last)
            let opaqueOnly = ChatTurnData(
                role: .assistant, content: "", responsesOutputItems: [opaqueItem]
            )
            var signedOnly = ChatTurnData(role: .assistant, content: "")
            signedOnly.anthropicThinkingBlocks = try ResponsesHistoryFixture.signedBlocks()
            let reasoningOnly = ChatTurnData(role: .assistant, content: "", thinking: "Retained earlier reasoning")
            var excluded = try ResponsesHistoryFixture.turn()
            excluded.modelContextExcluded = true
            try #require(excluded.id != native.id, "Excluded fixture is a distinct turn, not an update of the native one")
            let session = ChatSessionData(turns: [
                ChatTurnData(role: .system, content: "Not replayed"), native, opaqueOnly, signedOnly, reasoningOnly, excluded,
            ])
            ChatSessionStore.save(session)
            // The continuation reader goes through the store, as the
            // agent-run route does.
            let history = await RemoteSessionContinuation.history(for: session.id)
            try #require(history.count == 4)
            let replay = try #require(history.first)
            #expect(replay.reasoning_content == native.thinking)
            #expect(replay.reasoning_item_id == native.reasoningItemId && replay.reasoning_encrypted == native.reasoningEncrypted)
            #expect(replay.responses_output_items == native.responsesOutputItems)
            #expect(replay.tool_calls?.map(\.id) == ["call_b", "call_a"])
            #expect(replay.tool_calls?.first?.function.arguments == #"{"count":"7"}"#)
            #expect(history[1].content == "" && history[1].responses_output_items == opaqueOnly.responsesOutputItems)
            #expect(history[2].content == "" && history[2].anthropic_thinking_blocks == signedOnly.anthropicThinkingBlocks)
            #expect(history[3].content == "" && history[3].reasoning_content == "Retained earlier reasoning")
        }
    }

    /// What the model was sent ahead of a user message stays out of the
    /// stored turn's text, and goes back in front when the chat is continued.
    @Test func injectedBlocksStayOutOfTheStoredTurn() throws {
        let prefix = "[Memory]\nfact\n[/Memory]\n\n"
        let turns = ChatHistoryWriter.turns(from: [
            ChatMessage(role: "user", content: prefix + "hi"),
            ChatMessage(role: "assistant", content: prefix + "quoted back"),
        ])
        #expect(turns[0].content == "hi")
        #expect(turns[0].injectedContextPrefix == prefix)
        #expect(turns[1].content == prefix + "quoted back")
        #expect(turns[1].injectedContextPrefix == nil)

        let message = try #require(RemoteSessionContinuation.message(from: turns[0]))
        #expect(message.content == prefix + "hi")
    }

    @Test func runRequestCarriesTheChatToContinue() throws {
        let json = #"{"messages":[{"role":"user","content":"hi"}],"model":"","osaurus_session_id":"abc"}"#
        let request = try JSONDecoder().decode(ChatCompletionRequest.self, from: Data(json.utf8))
        #expect(request.osaurus_session_id == "abc")
        // Never forwarded to a provider.
        let encoded = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        #expect(!encoded.contains("osaurus_session_id"))
    }

    @Test func runRequestCanStartAChat() throws {
        let json = #"""
            {"messages":[{"role":"user","content":"hi"}],"model":"",
             "osaurus_session_id":"abc","osaurus_create_session":true}
            """#
        let request = try JSONDecoder().decode(ChatCompletionRequest.self, from: Data(json.utf8))
        #expect(request.osaurus_create_session == true)
        let encoded = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        #expect(!encoded.contains("osaurus_create_session"))
    }

    @MainActor @Test func aChatThePhoneStartedIsAnOrdinaryChatShownAsThePhones() {
        let started = ChatSessionData(externalSessionKey: RemoteSessionContinuation.phoneChatKey)
        #expect(started.workspace == nil)
        #expect(RemoteSessionContinuation.isFromPairedPhone(started))
        // The marker only counts on an ordinary chat.
        let other = ChatSessionData(source: .http, externalSessionKey: RemoteSessionContinuation.phoneChatKey)
        #expect(!RemoteSessionContinuation.isFromPairedPhone(other))
        #expect(!RemoteSessionContinuation.isFromPairedPhone(ChatSessionData()))
    }

    /// Chats started while several phones could pair are tagged with the
    /// phone's id, and are still the phone's chats.
    @Test func deviceTaggedPhoneChatKeysAreRecognised() {
        #expect(RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phone"))
        #expect(RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phone:device-1"))
        #expect(!RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phoney"))
        #expect(!RemoteSessionContinuation.isPhoneChatKey(nil))
        let tagged = ChatSessionData(externalSessionKey: "osaurus-connect-phone:device-1")
        #expect(RemoteSessionContinuation.isFromPairedPhone(tagged))
    }

    @MainActor @Test func onlyThePairedKeyCountsAsThePhone() {
        #expect(!RemoteSessionContinuation.isPairedPhoneKey(nil))
        guard let paired = MobilePairingService.shared.pairedKeyNonce else { return }
        #expect(RemoteSessionContinuation.isPairedPhoneKey(paired.uppercased()))
        #expect(!RemoteSessionContinuation.isPairedPhoneKey(paired + "x"))
    }
}
