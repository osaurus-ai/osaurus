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
            defer: true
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

    private func makeEscapeKeyDownEvent(for window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false,
                keyCode: 53
            )
        )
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
