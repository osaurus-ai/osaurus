//
//  IMECompositionEscapeTests.swift
//  osaurusTests
//
//  Verifies that pressing Escape during active IME composition (e.g. Japanese
//  kanji conversion) does not close the chat panel, dismiss cancel-action
//  shortcuts, or invoke escape handlers (#3689).
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct IMECompositionEscapeTests {

    private func makeChatPanel(hosting view: NSView) -> ChatPanel {
        let panel = ChatPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            // NSEvent resolves its owner by window number. A deferred
            // offscreen panel has number -1 and yields a nil event.window.
            defer: false
        )
        panel.isReleasedWhenClosed = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 120))
        container.addSubview(view)
        panel.contentView = container
        return panel
    }

    private func teardown(_ window: NSWindow) {
        window.makeFirstResponder(nil)
        window.contentView = nil
        window.close()
    }

    private func makeEscapeKeyDownEvent(
        for window: NSWindow, repeating: Bool = false, modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: repeating,
                keyCode: 53
            )
        )
    }

    @Test func escapeDismissesOneInteractionThenStopsOnlyTheVisibleTurn() async throws {
        try await ChatHistoryTestStorage.run {
            let state = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let editor = CustomNSTextView(usingTextLayoutManager: false)
            let panel = makeChatPanel(hosting: editor)
            let other = makeChatPanel(hosting: NSView())
            defer {
                state.cleanup()
                teardown(other)
                teardown(panel)
            }
            let key = try makeEscapeKeyDownEvent(for: panel)
            let unrelated = try makeEscapeKeyDownEvent(for: other)
            let held = try makeEscapeKeyDownEvent(for: panel, repeating: true)
            let modified = try makeEscapeKeyDownEvent(for: panel, modifiers: .option)
            try #require(key.window === panel)
            try #require(unrelated.window === other)
            let tab = state.activeTabId
            let session = state.session
            session.turns.append(ChatTurn(role: .user, content: "in progress"))
            session.isStreaming = true
            session.input = "draft"
            #expect(panel.makeFirstResponder(editor))
            editor.setMarkedText("変換", selectedRange: NSRange(location: 0, length: 2),
                replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(ChatView.routeEscape(key, in: panel, state: state) === key)
            editor.unmarkText()
            editor.handlesEscapeLocally = true
            #expect(ChatView.routeEscape(key, in: panel, state: state) === key)
            editor.handlesEscapeLocally = false
            #expect(ChatView.routeEscape(unrelated, in: panel, state: state) === unrelated)
            #expect(ChatView.routeEscape(modified, in: panel, state: state) === modified)
            state.showFindBar()
            #expect(ChatView.routeEscape(key, in: panel, state: state) == nil)
            #expect(!state.isFindBarVisible)
            #expect(ChatView.routeEscape(held, in: panel, state: state) == nil)
            #expect(session.isStreaming)
            #expect(ChatView.routeEscape(key, in: panel, state: state) == nil)
            #expect(!session.isStreaming)
            #expect(session.turns.last?.terminalStopReason == "cancelled")
            #expect(ChatView.routeEscape(key, in: panel, state: state) == nil)
            #expect(state.activeTabId == tab)
            #expect(session.input == "draft")
            #expect(session.turns.count == 2)
        }
    }

    @Test func historyRespectsSoftWrapsSelectionsAndTrailingNewlines() {
        let editor = CustomNSTextView(usingTextLayoutManager: false)
        editor.frame = NSRect(x: 0, y: 0, width: 110, height: 200)
        editor.textContainer?.containerSize = NSSize(width: 110, height: 1000)
        editor.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        editor.string = String(repeating: "wrapped ", count: 10)
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(editor.isAtHistoryBoundary(up: true))
        #expect(!editor.isAtHistoryBoundary(up: false))
        editor.setSelectedRange(NSRange(location: 32, length: 0))
        #expect(!editor.isAtHistoryBoundary(up: true))
        #expect(!editor.isAtHistoryBoundary(up: false))
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        #expect(!editor.isAtHistoryBoundary(up: true))
        #expect(editor.isAtHistoryBoundary(up: false))
        editor.string = "a\n"
        editor.setSelectedRange(NSRange(location: 0, length: 1))
        #expect(!editor.isAtHistoryBoundary(up: true))
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        #expect(!editor.isAtHistoryBoundary(up: false))
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(editor.isAtHistoryBoundary(up: false))
        #expect(!editor.isAtHistoryBoundary(up: true))
    }

    @Test func suggestedQuestionAppendsToTheLiveEditorAndUndoesAsOneEdit() throws {
        let editor = CustomNSTextView(usingTextLayoutManager: false)
        editor.allowsUndo = true
        editor.isRichText = false
        let panel = makeChatPanel(hosting: editor)
        defer { teardown(panel) }
        let controller = TextViewFocusController()
        controller.attach(editor)
        editor.string = "Keep 🪴 this"
        editor.setSelectedRange(NSRange(location: 0, length: 4))
        controller.appendSuggestion("  Why?  ")
        #expect(editor.string == "Keep 🪴 this\nWhy?")
        #expect(panel.firstResponder === editor)
        #expect(editor.selectedRange().location == editor.string.utf16.count)
        let undo = try #require(editor.undoManager)
        undo.undo()
        #expect(editor.string == "Keep 🪴 this")
        editor.isEditable = false
        controller.appendSuggestion("No edit")
        #expect(editor.string == "Keep 🪴 this")
    }

    @Test func suggestionIsSeparateFromAnUncommittedEditorUndoGroup() throws {
        let editor = CustomNSTextView(usingTextLayoutManager: false)
        editor.allowsUndo = true
        editor.isRichText = false
        let panel = makeChatPanel(hosting: editor)
        defer { teardown(panel) }
        let controller = TextViewFocusController()
        controller.attach(editor)
        #expect(panel.makeFirstResponder(editor))
        editor.insertText("Existing", replacementRange: NSRange(location: 0, length: 0))
        let undo = try #require(editor.undoManager)
        controller.appendSuggestion("Question?")
        undo.undo()
        #expect(editor.string == "Existing")
        undo.redo()
        #expect(editor.string == "Existing\nQuestion?")
        undo.undo()
        undo.undo()
        #expect(editor.string.isEmpty)
    }

    @Test func backtabRequiresVisibleSuggestionsInTheFocusedComposersWindow() throws {
        let editor = CustomNSTextView(usingTextLayoutManager: false)
        let panel = makeChatPanel(hosting: editor)
        let entry = SuggestionKeyboardEntry.View(frame: NSRect(x: 0, y: 0, width: 220, height: 30))
        let other = makeChatPanel(hosting: entry)
        defer { teardown(panel); teardown(other) }
        let controller = TextViewFocusController()
        controller.attach(editor)
        controller.suggestionEntry = entry
        var requests = 0
        entry.focusLast = { requests += 1; return true }
        #expect(panel.makeFirstResponder(editor))
        #expect(!controller.focusVisibleSuggestions())
        panel.contentView?.addSubview(entry)
        entry.isHidden = true
        #expect(!controller.focusVisibleSuggestions())
        entry.isHidden = false
        #expect(controller.focusVisibleSuggestions())
        editor.setMarkedText("変換", selectedRange: NSRange(location: 0, length: 2),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!controller.focusVisibleSuggestions())
        editor.unmarkText()
        #expect(requests == 1)
    }

    // MARK: - NSWindow.hasActiveIMEComposition

    @Test("CustomNSTextView (main composer) reports active IME composition to its window")
    func customNSTextView_hasActiveIMEComposition() {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 240, height: 40)
        let panel = makeChatPanel(hosting: textView)
        defer { teardown(panel) }

        #expect(panel.makeFirstResponder(textView))
        #expect(panel.hasActiveIMEComposition == false)

        textView.insertText("こんにちは", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(panel.hasActiveIMEComposition == false)

        textView.setMarkedText(
            "日本語",
            selectedRange: NSRange(location: 0, length: 3),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(textView.hasMarkedText() == true)
        #expect(panel.hasActiveIMEComposition == true)

        textView.unmarkText()
        #expect(textView.hasMarkedText() == false)
        #expect(panel.hasActiveIMEComposition == false)
    }

    @Test("IMETrackingTextView and InspectorMultilineTextView report active IME composition")
    func otherTextViews_hasActiveIMEComposition() {
        let imeField = IMETrackingTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 30))
        let panel = makeChatPanel(hosting: imeField)
        defer { teardown(panel) }

        #expect(panel.makeFirstResponder(imeField))
        imeField.setMarkedText(
            "にほんご",
            selectedRange: NSRange(location: 0, length: 4),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(panel.hasActiveIMEComposition == true)
        imeField.unmarkText()
        #expect(panel.hasActiveIMEComposition == false)

        let multiline = InspectorMultilineTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 60))
        panel.contentView?.addSubview(multiline)
        #expect(panel.makeFirstResponder(multiline))
        multiline.setMarkedText(
            "変換",
            selectedRange: NSRange(location: 0, length: 2),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(panel.hasActiveIMEComposition == true)
        multiline.unmarkText()
        #expect(panel.hasActiveIMEComposition == false)
    }

    @Test("Non-text first responder never reports active IME composition")
    func nonTextView_hasActiveIMECompositionIsFalse() {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        let panel = makeChatPanel(hosting: view)
        defer { teardown(panel) }

        #expect(panel.makeFirstResponder(view))
        #expect(panel.hasActiveIMEComposition == false)
    }

    // MARK: - ChatPanel Esc handling during IME composition

    @Test("ChatPanel.performKeyEquivalent yields unmodified Esc while IME is composing")
    func chatPanel_performKeyEquivalentYieldsEscDuringIME() throws {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        let panel = makeChatPanel(hosting: textView)
        defer { teardown(panel) }

        final class Target: NSObject {
            var cancelClicks = 0
            @objc func onCancel(_ sender: Any?) { cancelClicks += 1 }
        }
        let target = Target()
        let cancelButton = NSButton(title: "Cancel", target: target, action: #selector(Target.onCancel(_:)))
        cancelButton.keyEquivalent = "\u{1b}"
        panel.contentView?.addSubview(cancelButton)

        #expect(panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "日本語",
            selectedRange: NSRange(location: 0, length: 3),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let escEvent = try makeEscapeKeyDownEvent(for: panel)
        // Must yield to IME rather than firing the cancel button shortcut.
        #expect(panel.performKeyEquivalent(with: escEvent) == false)
        #expect(target.cancelClicks == 0)

        // Once composition ends, Esc triggers the cancel shortcut normally.
        textView.unmarkText()
        #expect(panel.performKeyEquivalent(with: escEvent) == true)
        #expect(target.cancelClicks == 1)
    }

    @Test("ChatPanel.cancelOperation does not close panel while IME is composing")
    func chatPanel_cancelOperationIgnoresEscDuringIME() {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        let panel = makeChatPanel(hosting: textView)
        defer { teardown(panel) }

        final class CloseSpyDelegate: NSObject, NSWindowDelegate {
            var willCloseCount = 0
            func windowWillClose(_ notification: Notification) { willCloseCount += 1 }
        }
        let delegate = CloseSpyDelegate()
        panel.delegate = delegate

        #expect(panel.makeFirstResponder(textView))
        textView.insertText("前の文章", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setMarkedText(
            "日本語",
            selectedRange: NSRange(location: 0, length: 3),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        panel.cancelOperation(nil)
        #expect(delegate.willCloseCount == 0)
        #expect(textView.string == "前の文章日本語")
        textView.unmarkText()
        panel.cancelOperation(nil)
        panel.cancelOperation(nil)
        #expect(delegate.willCloseCount == 0)
    }

    @Test("CustomNSTextView suppresses cancelOperation during Esc keyDown that started with marked text")
    func customNSTextView_suppressesCancelOperationDuringIMEKeyDown() throws {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 200, height: 40)
        let panel = makeChatPanel(hosting: textView)
        defer { teardown(panel) }

        final class EscapeSpyDelegate: NSObject, NSTextViewDelegate {
            var cancelCommandCount = 0
            func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
                if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                    cancelCommandCount += 1
                    return true
                }
                return false
            }
        }
        final class CloseSpyDelegate: NSObject, NSWindowDelegate {
            var willCloseCount = 0
            func windowWillClose(_ notification: Notification) { willCloseCount += 1 }
        }

        let textDelegate = EscapeSpyDelegate()
        let windowDelegate = CloseSpyDelegate()
        textView.delegate = textDelegate
        panel.delegate = windowDelegate

        #expect(panel.makeFirstResponder(textView))
        textView.insertText("テスト", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setMarkedText(
            "漢字",
            selectedRange: NSRange(location: 0, length: 2),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let escEvent = try makeEscapeKeyDownEvent(for: panel)
        panel.sendEvent(escEvent)

        #expect(textDelegate.cancelCommandCount == 0)
        #expect(windowDelegate.willCloseCount == 0)
        #expect(textView.string.hasPrefix("テスト"))

        // After composition finishes, Esc reaches the delegate's cancelOperation normally.
        textView.unmarkText()
        panel.sendEvent(escEvent)
        #expect(textDelegate.cancelCommandCount == 1)
    }

    @Test("IMETrackingTextView suppresses cancelOperation during Esc keyDown with marked text")
    func imeTrackingTextView_suppressesCancelOperationDuringIMEKeyDown() throws {
        let textView = IMETrackingTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 30))
        let panel = makeChatPanel(hosting: textView)
        defer { teardown(panel) }

        final class EscapeSpyDelegate: NSObject, NSTextViewDelegate {
            var cancelCommandCount = 0
            func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
                if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                    cancelCommandCount += 1
                    return true
                }
                return false
            }
        }
        let textDelegate = EscapeSpyDelegate()
        textView.delegate = textDelegate

        #expect(panel.makeFirstResponder(textView))
        textView.setMarkedText(
            "にほんご",
            selectedRange: NSRange(location: 0, length: 4),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )

        let escEvent = try makeEscapeKeyDownEvent(for: panel)
        panel.sendEvent(escEvent)
        #expect(textDelegate.cancelCommandCount == 0)

        textView.unmarkText()
        panel.sendEvent(escEvent)
        #expect(textDelegate.cancelCommandCount == 1)
    }
}
