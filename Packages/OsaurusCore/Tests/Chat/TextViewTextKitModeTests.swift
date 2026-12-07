//
//  TextViewTextKitModeTests.swift
//  osaurusTests
//
//  Regression coverage for Sentry APPLE-MACOS-YG (NSInvalidArgumentException in
//  -[NSLayoutManager glyphRangeForTextContainer:]): text views that later read
//  `.layoutManager` must be built as TextKit 1 from birth. A default-init view
//  starts as TextKit 2 and lazily downgrades on first `.layoutManager` access,
//  which can leave AppKit key-binding code holding a stale layout-manager /
//  text-container pairing.
//

import AppKit
import Testing

@testable import OsaurusCore

@MainActor
struct TextViewTextKitModeTests {

    /// The view must have no TextKit 2 stack and a correctly paired
    /// TextKit 1 stack: the text container appears in its layout
    /// manager's container list (the exact invariant whose violation
    /// throws in `glyphRangeForTextContainer:`).
    private func expectTextKit1Paired(_ textView: NSTextView) {
        #expect(textView.textLayoutManager == nil, "expected no TextKit 2 layout manager")

        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        #expect(layoutManager != nil)
        #expect(textContainer != nil)
        if let layoutManager, let textContainer {
            #expect(layoutManager.textContainers.contains(textContainer))
            #expect(textContainer.layoutManager === layoutManager)
        }
    }

    @Test
    func customNSTextView_isTextKit1FromBirth() {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        expectTextKit1Paired(textView)

        // `contentHeight` reads `.layoutManager` — the access that used to
        // trigger the lazy downgrade. It must not disturb the pairing.
        _ = textView.contentHeight
        expectTextKit1Paired(textView)
    }

    @Test
    func selectableNSTextView_isTextKit1FromBirth() {
        let textView = SelectableNSTextView(usingTextLayoutManager: false)
        expectTextKit1Paired(textView)
    }

    /// Exercises the exact code path that crashed in production:
    /// `moveDown:` runs `_rangeForMoveDownFromRange:` which calls
    /// `glyphRangeForTextContainer:` on the view's text container. With a
    /// mispaired stack this throws NSInvalidArgumentException.
    @Test
    func customNSTextView_arrowNavigationAfterLayoutManagerAccess() {
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        textView.isEditable = true
        textView.string = "line one\nline two\nline three"

        // Read `.layoutManager` first, as the composer does for sizing.
        _ = textView.contentHeight

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.moveDown(nil)
        textView.moveDown(nil)
        textView.moveUp(nil)

        expectTextKit1Paired(textView)
    }

    @Test
    func codeNSTextView_isTextKit1FromBirth() {
        let textView = CodeNSTextView(usingTextLayoutManager: false)
        expectTextKit1Paired(textView)
    }

    @Test
    func cellTextView_isTextKit1FromBirth() {
        let textView = CellTextView(usingTextLayoutManager: false)
        expectTextKit1Paired(textView)
    }

    /// Sentry APPLE-MACOS-465: arrow-key navigation in a focused code block
    /// after the view has read `.layoutManager` (gutter / height sizing).
    @Test
    func codeNSTextView_arrowNavigationAfterLayoutManagerAccess() {
        let textView = CodeNSTextView(usingTextLayoutManager: false)
        textView.frame = NSRect(x: 0, y: 0, width: 200, height: 80)
        textView.isEditable = false
        textView.isSelectable = true
        textView.string = "let a = 1\nlet b = 2\nlet c = 3"

        if let layoutManager = textView.layoutManager, let container = textView.textContainer {
            layoutManager.ensureLayout(for: container)
        }

        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.moveDown(nil)
        textView.moveDown(nil)
        textView.moveUp(nil)

        expectTextKit1Paired(textView)
    }
}
