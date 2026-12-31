//
//  ChatCrossSelectionCopyTests.swift
//
//  Cmd+C with a drag selection left in the chat: it copies that selection
//  only while the chat is on screen and no other field has a selection.
//

import AppKit
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct ChatCrossSelectionCopyTests {
    /// A window with a thread that has a selection, and a text field below it.
    private func withThread(_ body: (_ window: NSWindow, _ thread: NSView, _ field: NSTextView) throws -> Void) rethrows {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let thread = NSView(frame: NSRect(x: 0, y: 100, width: 400, height: 300))
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
        field.string = "a draft message"
        window.contentView?.addSubview(thread)
        window.contentView?.addSubview(field)

        let pasteboard = NSPasteboard.general
        let previous = pasteboard.string(forType: .string)
        ChatCrossSelection.shared._selectForTests("from the chat", in: thread)
        defer {
            ChatCrossSelection.shared.clear()
            pasteboard.clearContents()
            if let previous { pasteboard.setString(previous, forType: .string) }
            window.close()
        }
        try body(window, thread, field)
    }

    @Test func theChatSelectionIsCopiedWhileNothingElseIsSelected() {
        withThread { window, _, field in
            #expect(ChatCrossSelection.shared.copyForKeyCommand(window: window))
            #expect(NSPasteboard.general.string(forType: .string) == "from the chat")

            // A caret in the message box is no selection.
            window.makeFirstResponder(field)
            field.setSelectedRange(NSRange(location: 2, length: 0))
            #expect(ChatCrossSelection.shared.copyForKeyCommand(window: window))
        }
    }

    @Test func aSelectionInTheFocusedFieldIsLeftToThatField() {
        withThread { window, _, field in
            window.makeFirstResponder(field)
            field.setSelectedRange(NSRange(location: 2, length: 5))
            #expect(!ChatCrossSelection.shared.copyForKeyCommand(window: window))
        }
    }

    @Test func aThreadThatLeftTheWindowNoLongerCopies() {
        withThread { window, thread, _ in
            thread.isHidden = true
            #expect(!ChatCrossSelection.shared.copyForKeyCommand(window: window))
            thread.isHidden = false
            thread.removeFromSuperview()
            #expect(!ChatCrossSelection.shared.copyForKeyCommand(window: window))
            #expect(!ChatCrossSelection.shared.hasSelection(in: window))
        }
    }
}
