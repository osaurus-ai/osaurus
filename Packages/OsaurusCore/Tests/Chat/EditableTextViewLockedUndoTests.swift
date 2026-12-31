//
//  EditableTextViewLockedUndoTests.swift
//  osaurusTests
//
//  Cmd+Z in a composer that locked after its draft was deleted must not crash,
//  and the history must still work once the composer unlocks.
//

import AppKit
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct EditableTextViewLockedUndoTests {
    private final class Composer: ObservableObject {
        @Published var text = ""
        @Published var isLocked = false
    }

    private struct Host: View {
        @ObservedObject var composer: Composer
        @State var isFocused = true
        @State var isComposing = false
        let controller: TextViewFocusController

        var body: some View {
            EditableTextView(
                text: $composer.text,
                theme: ThemeManager.shared.currentTheme,
                textColor: .black,
                cursorColor: .black,
                isFocused: $isFocused,
                isComposing: $isComposing,
                focusController: controller
            )
            .disabled(composer.isLocked)
        }
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    @Test func undoAndRedoWaitForTheComposerToUnlock() throws {
        let composer = Composer()
        let controller = TextViewFocusController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Host(composer: composer, controller: controller))
        defer {
            window.makeFirstResponder(nil)
            window.contentView = nil
            window.close()
        }
        settle()
        let editor = try #require(controller.textView)
        controller.appendSuggestion("Draft")
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        settle()

        composer.isLocked = true
        settle()
        #expect(!editor.isEditable)
        // Cmd+Z reaches the editor because locking leaves it focused.
        #expect(window.firstResponder === editor)
        let undo = try #require(editor.undoManager)
        #expect(!undo.canUndo)
        _ = window.tryToPerform(Selector(("undo:")), with: nil)
        #expect(editor.string.isEmpty)

        composer.isLocked = false
        settle()
        #expect(undo.canUndo)
        undo.undo()
        settle()
        let restored = editor.string
        #expect(undo.canRedo)

        composer.isLocked = true
        settle()
        #expect(!undo.canRedo)
        _ = window.tryToPerform(Selector(("redo:")), with: nil)
        #expect(editor.string == restored)

        composer.isLocked = false
        settle()
        undo.redo()
        #expect(editor.string.isEmpty)
    }

    @Test func undoRestoresADeletedDraftAfterUnlocking() throws {
        let editor = CustomNSTextView(usingTextLayoutManager: false)
        editor.allowsUndo = true
        let coordinator = EditableTextView(
            text: .constant(""),
            theme: ThemeManager.shared.currentTheme,
            textColor: .black,
            cursorColor: .black,
            isFocused: .constant(true),
            isComposing: .constant(false)
        ).makeCoordinator()
        editor.delegate = coordinator
        let undo = try #require(editor.undoManager)
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        editor.insertText("Draft", replacementRange: NSRange(location: 0, length: 0))
        undo.endUndoGrouping()
        editor.breakUndoCoalescing()
        undo.beginUndoGrouping()
        editor.selectAll(nil)
        editor.deleteBackward(nil)
        undo.endUndoGrouping()

        editor.isEditable = false
        undo.undo()
        #expect(editor.string.isEmpty)
        editor.isEditable = true
        undo.undo()
        #expect(editor.string == "Draft")
    }
}
