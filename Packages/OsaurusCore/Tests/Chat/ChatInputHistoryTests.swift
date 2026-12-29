//
//  ChatInputHistoryTests.swift
//  osaurusTests
//
//  Pins the composer's terminal-style input history: entry derivation,
//  draft stashing/restoration, and both navigation directions.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct ChatInputHistoryTests {

    // MARK: - Entries

    @Test func entriesAreUserTurnsNewestFirst() {
        let turns = [
            ChatTurn(role: .user, content: "first"),
            ChatTurn(role: .assistant, content: "reply"),
            ChatTurn(role: .user, content: "second"),
            ChatTurn(role: .user, content: "third"),
        ]
        #expect(ChatInputHistory.entries(from: turns) == ["third", "second", "first"])
    }

    @Test func entriesSkipBlankAndCollapseConsecutiveDuplicates() {
        let turns = [
            ChatTurn(role: .user, content: "retry"),
            ChatTurn(role: .user, content: "retry"),
            ChatTurn(role: .user, content: "   "),
            ChatTurn(role: .user, content: "done"),
        ]
        #expect(ChatInputHistory.entries(from: turns) == ["done", "retry"])
    }

    @Test func entriesIgnoreNonUserRoles() {
        let turns = [
            ChatTurn(role: .system, content: "prompt"),
            ChatTurn(role: .assistant, content: "hello"),
            ChatTurn(role: .tool, content: "output"),
        ]
        #expect(ChatInputHistory.entries(from: turns).isEmpty)
    }

    // MARK: - Recall (Up)

    @Test func firstRecallFromAnEmptyComposerShowsNewestEntry() {
        let result = ChatInputHistory.recall(
            state: ChatInputHistoryState(),
            entries: ["newest", "older"],
            currentDraft: ""
        )
        #expect(result?.text == "newest")
        #expect(result?.state == ChatInputHistoryState(index: 0, savedDraft: ""))
    }

    @Test func recallNeverReplacesTextBeingWritten() {
        // Up on the first line of a paragraph moves the caret, not the text.
        let result = ChatInputHistory.recall(
            state: ChatInputHistoryState(),
            entries: ["newest"],
            currentDraft: "work in progress"
        )
        #expect(result == nil)
    }

    @Test func repeatedRecallWalksTowardOldest() {
        var state = ChatInputHistoryState()
        let entries = ["a", "b", "c"]
        var shown = ""

        for expected in ["a", "b", "c"] {
            let result = ChatInputHistory.recall(state: state, entries: entries, currentDraft: shown)
            #expect(result?.text == expected)
            state = result!.state
            shown = result!.text
        }
        // At the oldest entry Up recalls nothing further.
        #expect(ChatInputHistory.recall(state: state, entries: entries, currentDraft: shown) == nil)
    }

    @Test func anEditedRecallBecomesTheDraft() {
        let entries = ["a", "b"]
        let state = ChatInputHistory.recall(state: ChatInputHistoryState(), entries: entries, currentDraft: "")!.state
        #expect(ChatInputHistory.recall(state: state, entries: entries, currentDraft: "a, edited") == nil)
        #expect(ChatInputHistory.advance(state: state, entries: entries, currentDraft: "a, edited") == nil)
        // Clearing the edited text starts over from the newest entry.
        let fresh = ChatInputHistory.recall(state: state, entries: entries, currentDraft: "")
        #expect(fresh?.text == "a")
        #expect(fresh?.state == ChatInputHistoryState(index: 0, savedDraft: ""))
    }

    @Test func recallWithNoHistoryDoesNothing() {
        let result = ChatInputHistory.recall(
            state: ChatInputHistoryState(),
            entries: [],
            currentDraft: ""
        )
        #expect(result == nil)
    }

    @Test func recallPreservesOriginalDraftAcrossSteps() {
        let entries = ["a", "b"]
        var state = ChatInputHistoryState()
        state = ChatInputHistory.recall(state: state, entries: entries, currentDraft: "  ")!.state
        state = ChatInputHistory.recall(state: state, entries: entries, currentDraft: "a")!.state
        // The stash keeps the ORIGINAL draft, not the recalled text passed
        // on subsequent steps.
        #expect(state.savedDraft == "  ")
    }

    // MARK: - Advance (Down)

    @Test func advanceWalksBackAndRestoresDraft() {
        let entries = ["a", "b", "c"]
        var state = ChatInputHistoryState(index: 2, savedDraft: "")

        var result = ChatInputHistory.advance(state: state, entries: entries, currentDraft: "c")
        #expect(result?.text == "b")
        state = result!.state

        result = ChatInputHistory.advance(state: state, entries: entries, currentDraft: "b")
        #expect(result?.text == "a")
        state = result!.state

        // Walking past the newest entry restores the draft and leaves navigation.
        result = ChatInputHistory.advance(state: state, entries: entries, currentDraft: "a")
        #expect(result?.text == "")
        #expect(result?.state == ChatInputHistoryState())
    }

    @Test func advanceWhileNotNavigatingDoesNothing() {
        let result = ChatInputHistory.advance(
            state: ChatInputHistoryState(),
            entries: ["a"],
            currentDraft: ""
        )
        #expect(result == nil)
    }

    @Test func advanceRecoversWhenEntriesShrink() {
        // Conversation was cleared mid-navigation; state points past the end.
        let result = ChatInputHistory.advance(
            state: ChatInputHistoryState(index: 5, savedDraft: "draft"),
            entries: ["only"],
            currentDraft: "stale"
        )
        #expect(result?.text == "draft")
        #expect(result?.state == ChatInputHistoryState())
    }
}
