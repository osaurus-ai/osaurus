//
//  ChatSessionAsyncHydrationTests.swift
//  osaurusTests
//
//  Regression tests for APPLE-MACOS-409 (off-main transcript hydration when
//  selecting or opening a stored chat) and APPLE-MACOS-1ZM (ChatPanel must not
//  mount nested NSHostingViews inside AssignedActionMenuInput triggers).
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct ChatSessionAsyncHydrationTests {
    private func storedSession(title: String, userText: String, assistantText: String) -> ChatSessionData {
        let data = ChatSessionData(
            id: UUID(),
            title: title,
            createdAt: Date(),
            updatedAt: Date(),
            selectedModel: "test-model",
            turns: [
                ChatTurnData(role: .user, content: userText),
                ChatTurnData(role: .assistant, content: assistantText),
            ],
            agentId: Agent.defaultId
        )
        ChatSessionStore.save(data)
        return data
    }

    private func metadataRow(for session: ChatSessionData) -> ChatSessionData {
        var stub = session
        stub.turns = []
        return stub
    }

    @Test func loadSession_hydratesInBackgroundWithoutBlockingMainActor() async throws {
        try await ChatHistoryTestStorage.run {
            let stored = storedSession(
                title: "Extended Agent Run",
                userText: "Analyze the repository",
                assistantText: "Finished inspecting 42 files."
            )
            let metadata = metadataRow(for: stored)
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }

            window.loadSession(metadata, hydrateInBackground: true)
            #expect(window.session.sessionId == stored.id)
            #expect(window.session.isHydratingTranscript, "metadata load starts off-main hydration immediately")
            #expect(window.session.turns.isEmpty, "turns arrive asynchronously")

            // Sending while still hydrating must be ignored so it cannot clobber
            // the stored transcript with a partial history.
            window.session.send("premature message")
            #expect(window.session.turns.isEmpty, "send is blocked while transcript is hydrating")

            await window.awaitTranscriptHydration()
            #expect(!window.session.isHydratingTranscript)
            #expect(window.session.turns.count == 2)
            #expect(window.session.turns.last?.content == "Finished inspecting 42 files.")
        }
    }

    @Test func loadSession_rapidSwitchCancelsPreviousHydrationAndDropsStaleResult() async throws {
        try await ChatHistoryTestStorage.run {
            let first = storedSession(title: "First", userText: "Q1", assistantText: "A1")
            let second = storedSession(title: "Second", userText: "Q2", assistantText: "A2")
            let window = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            defer { window.cleanup() }

            window.loadSession(metadataRow(for: first), hydrateInBackground: true)
            window.loadSession(metadataRow(for: second), hydrateInBackground: true)
            #expect(window.session.sessionId == second.id)
            #expect(window.session.isHydratingTranscript)

            await window.awaitTranscriptHydration()
            #expect(!window.session.isHydratingTranscript)
            #expect(window.session.sessionId == second.id)
            #expect(window.session.turns.map(\.content) == ["Q2", "A2"])
        }
    }

    @Test func windowInit_withMetadataHydratesInBackgroundWhenEnabled() async throws {
        try await ChatHistoryTestStorage.run {
            let stored = storedSession(title: "New Window Chat", userText: "Hello", assistantText: "World")
            let metadata = metadataRow(for: stored)
            let window = ChatWindowState(
                windowId: UUID(),
                agentId: Agent.defaultId,
                sessionData: metadata,
                hydrateInBackground: true
            )
            defer { window.cleanup() }

            #expect(window.session.sessionId == stored.id)
            #expect(window.session.isHydratingTranscript)
            #expect(window.session.turns.isEmpty)

            await window.awaitTranscriptHydration()
            #expect(!window.session.isHydratingTranscript)
            #expect(window.session.turns.map(\.content) == ["Hello", "World"])
        }
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { all(type, in: $0) }
    }

    @Test func chatPanel_mountsZeroNestedHostingViewsInsideMenuTriggers() async throws {
        try await ChatHistoryTestStorage.run {
            for idx in 0 ..< 6 {
                _ = storedSession(title: "Chat \(idx)", userText: "Hi \(idx)", assistantText: "Reply \(idx)")
            }
            let manager = ChatWindowManager.shared
            let windowId = manager.createWindow(agentId: Agent.defaultId, showImmediately: false)
            @MainActor func tearDownWindow() async {
                manager.closeWindow(id: windowId)
                await PIIModelDownloadGate.shared.unregisterPresenter()
                await PIIModelDownloadGate.shared.resetSession()
            }
            do {
                let panel = try #require(manager.getNSWindow(id: windowId))
                let state = try #require(manager.windowState(id: windowId))

                panel.setFrame(NSRect(x: 0, y: 0, width: 1280, height: 1200), display: false)
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(120))
                panel.contentView?.layoutSubtreeIfNeeded()

                let root = try #require(panel.contentView)
                let triggers = Self.all(AssignedActionMenuInput.InputView.self, in: root)
                #expect(!triggers.isEmpty, "ChatPanel renders sidebar/header menu triggers")
                for trigger in triggers {
                    #expect(
                        Self.all(NSHostingView<AnyView>.self, in: trigger).isEmpty,
                        "menu triggers must not host nested NSHostingViews (APPLE-MACOS-1ZM)")
                }

                // Switching to Settings and back to Conversation must keep zero nested
                // menu hosting views and not crash constraint passes.
                state.showSettings(tab: .syncAdvanced)
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))
                state.showConversation()
                panel.contentView?.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(100))

                for trigger in Self.all(AssignedActionMenuInput.InputView.self, in: root) {
                    #expect(Self.all(NSHostingView<AnyView>.self, in: trigger).isEmpty)
                }
            } catch {
                await tearDownWindow()
                throw error
            }
            await tearDownWindow()
        }
    }
}
