//
//  ChatCrossSelection.swift
//  osaurus
//
//  Continuous drag-selection across the chat thread's block text views.
//
//  Each markdown block (paragraph, heading, code block, table cell) renders
//  in its own NSTextView, and each block is its own NSTableView row — so
//  AppKit's native mouse tracking can never extend a selection past the
//  block where the drag started (issue #2129). This controller takes over
//  the drag gesture from any participating text view and maintains one
//  logical selection spanning every block between the anchor and the
//  cursor, ChatGPT-style.
//
//  Rendering: each participating view is handed its slice of the logical
//  selection (`crossSelectionRange`) and paints it itself at the top of
//  `draw(_:)` — these views run with drawsBackground = false, which makes
//  AppKit skip the background pass where selection attributes would
//  normally render, so native selectedRange / temporary attributes never
//  show. Each slice is kept by row, so a drag that scrolls past many rows of
//  a long reply still copies the ones recycled on the way, and a row that
//  comes back into view gets its highlight back. Cmd+C is served from a
//  string rebuilt on every drag tick.
//

import AppKit

/// Text views that participate in cross-block chat selection. Adopters must
/// route single-click (non-link) mouseDowns to
/// `ChatCrossSelection.shared.beginDrag(from:with:)`, and their `draw(_:)`
/// must call `drawCrossSelectionHighlight()` first — these views have
/// `drawsBackground = false`, which makes AppKit skip the background pass
/// where selection-style attributes would normally render, so the highlight
/// has to be painted explicitly.
protocol CrossSelectableTextView: NSTextView {
    /// This view's slice of the thread-wide selection; nil when none.
    var crossSelectionRange: NSRange? { get set }
}

extension NSTextView {
    /// Shared `cursorUpdate` body for chat block text views: I-beam over
    /// text, pointing hand over links. Legacy cursor rects
    /// (`resetCursorRects`) are unreliable inside layer-backed, recycled
    /// table cells, so these views drive the cursor from a `.cursorUpdate`
    /// tracking area instead.
    func chatTextCursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = characterIndexForInsertion(at: point)
        if index < (textStorage?.length ?? 0),
            textStorage?.attribute(.link, at: index, effectiveRange: nil) != nil
        {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.iBeam.set()
        }
    }
}

extension CrossSelectableTextView {
    /// Fills the line-fragment rects of `crossSelectionRange` with the
    /// view's selection color. Call at the top of `draw(_:)` so text renders
    /// on top of the highlight.
    func drawCrossSelectionHighlight() {
        guard let range = crossSelectionRange, range.length > 0,
            let lm = layoutManager, let tc = textContainer
        else { return }
        let color =
            (selectedTextAttributes[.backgroundColor] as? NSColor)
            ?? .selectedTextBackgroundColor
        color.setFill()
        let glyphs = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let origin = textContainerOrigin
        lm.enumerateEnclosingRects(
            forGlyphRange: glyphs, withinSelectedGlyphRange: glyphs, in: tc
        ) { rect, _ in
            rect.offsetBy(dx: origin.x, dy: origin.y).fill()
        }
    }

    /// Body for adopters' `copy(_:)` override. The context menu's Copy and
    /// Edit > Copy reach `copy(_:)` directly, bypassing the Cmd+C key
    /// monitor, while the native selectedRange is only the drag caret (or
    /// the word AppKit selects on right-click), so an active cross-block
    /// selection has to win here too (#2886).
    func copyCrossSelectionIfActive() -> Bool {
        ChatCrossSelection.shared.copyIfActive(window: window)
    }

    /// Keeps Copy enabled while a cross-block selection is active, even
    /// when the native selection under a right-click is empty.
    func crossSelectionEnablesCopy(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(NSText.copy(_:))
            && ChatCrossSelection.shared.hasSelection(in: window)
    }
}

@MainActor
final class ChatCrossSelection {

    static let shared = ChatCrossSelection()
    private init() {}

    /// Views currently carrying a temporary-attribute highlight, with the
    /// highlighted range. Weak so recycled cells can die freely; their
    /// highlight is cleared on the next `clear()` if still alive.
    private struct AppliedHighlight {
        weak var view: (NSTextView & CrossSelectableTextView)?
        var range: NSRange
    }

    private var applied: [AppliedHighlight] = []

    /// One text view's part of the selection, found again by the block its
    /// row shows and its place in that row's view tree (which, unlike its
    /// position, is known before the row is laid out).
    private struct SliceKey: Hashable {
        let blockId: String
        let ordinal: Int
    }
    private struct Slice {
        let row: Int
        /// Place in reading order among the text views of the last sweep.
        let order: Int
        let range: NSRange
        let text: String
    }
    private var slices: [SliceKey: Slice] = [:]
    /// Concatenated text of the current selection in document order.
    /// Rebuilt on every drag tick; survives view recycling.
    private(set) var selectionString: String = ""
    /// Window the current selection belongs to, so Cmd+C in one chat
    /// window can't copy a selection made in another.
    private weak var selectionWindow: NSWindow?
    /// The thread the selection was made in. Pages such as Settings replace
    /// it in the same window, and its selection must not outlive it there.
    private weak var selectionThread: NSView?

    var hasSelection: Bool { !selectionString.isEmpty }

    /// True when a selection exists, belongs to `window` and its thread is
    /// still on screen there.
    func hasSelection(in window: NSWindow?) -> Bool {
        guard hasSelection, let window, window === selectionWindow, let selectionThread else { return false }
        return selectionThread.window === window && !selectionThread.isHiddenOrHasHiddenAncestor
    }

    /// Cmd+C goes to the text the user selected last: with focus in another
    /// text view that has its own selection (the message box, a search
    /// field), that view copies.
    func copyForKeyCommand(window: NSWindow?) -> Bool {
        if let focused = window?.firstResponder as? NSTextView, !(focused is CrossSelectableTextView),
            focused.selectedRanges.contains(where: { $0.rangeValue.length > 0 })
        {
            return false
        }
        return copyIfActive(window: window)
    }

    func _selectForTests(_ text: String, in thread: NSView) {
        clear()
        selectionString = text
        selectionThread = thread
        selectionWindow = thread.window
    }

    // MARK: - Drag gesture

    /// Owns the full drag gesture starting in `anchorView`. Blocks in a
    /// local event-tracking loop (same pattern as AppKit's own
    /// mouse-tracking) until mouse-up.
    func beginDrag(from anchorView: NSTextView, with event: NSEvent) {
        guard let window = anchorView.window else { return }
        clear()
        selectionWindow = window
        selectionThread = anchorView.enclosingScrollView?.documentView

        // The row the drag started in can be recycled while the drag scrolls,
        // so nothing past this point may lean on `anchorView`.
        guard let scrollView = anchorView.enclosingScrollView, let documentView = scrollView.documentView
        else { return }
        let anchor = Anchor(documentView.convert(event.locationInWindow, from: nil), in: documentView)
        let anchorIndex = anchorView.characterIndexForInsertion(
            at: anchorView.convert(event.locationInWindow, from: nil))

        // Anchor keeps a caret so keyboard focus behaves; the visible
        // highlight is painted per view via crossSelectionRange.
        anchorView.setSelectedRange(NSRange(location: anchorIndex, length: 0))

        while true {
            guard
                let next = window.nextEvent(
                    matching: [.leftMouseDragged, .leftMouseUp],
                    until: .distantFuture,
                    inMode: .eventTracking,
                    dequeue: true
                )
            else { break }
            if next.type == .leftMouseUp { break }
            autoscrollIfNeeded(for: next, scrollView: scrollView)
            updateSelection(
                in: documentView,
                from: anchor.point(in: documentView),
                to: documentView.convert(next.locationInWindow, from: nil))
        }
    }

    /// Remove every painted highlight and drop the logical selection.
    func clear() {
        for entry in applied {
            entry.view?.crossSelectionRange = nil
        }
        applied = []
        slices = [:]
        selectionString = ""
        selectionWindow = nil
        selectionThread = nil
    }

    /// Gives the text views of a row that was just filled their part of the
    /// selection, or takes away one left from the row they showed before.
    func restoreHighlight(in cell: NSView, blockId: String) {
        guard !slices.isEmpty else { return }
        for (ordinal, view) in textViews(in: cell).enumerated() {
            let slice = slices[SliceKey(blockId: blockId, ordinal: ordinal)]
            let range = slice.map(\.range).flatMap { $0.upperBound <= view.textStorage?.length ?? 0 ? $0 : nil }
            view.crossSelectionRange = range
            applied.removeAll { $0.view == nil || $0.view === view }
            if let range { applied.append(AppliedHighlight(view: view, range: range)) }
        }
    }

    /// Copies the current cross-block selection if one exists for `window`.
    /// Returns true when the copy was handled.
    @discardableResult
    func copyIfActive(window: NSWindow?) -> Bool {
        guard hasSelection(in: window) else { return false }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(selectionString, forType: .string)
        return true
    }

    // MARK: - Selection computation

    /// Where a drag started, held by row so rows measured above it during the
    /// drag don't move it.
    private struct Anchor {
        private let row: Int
        private let offset: NSPoint

        init(_ point: NSPoint, in documentView: NSView) {
            let table = documentView as? NSTableView
            row = table?.row(at: point) ?? -1
            let origin = row >= 0 ? table?.rect(ofRow: row).origin ?? .zero : .zero
            offset = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        }

        func point(in documentView: NSView) -> NSPoint {
            guard row >= 0, let table = documentView as? NSTableView, row < table.numberOfRows else { return offset }
            let origin = table.rect(ofRow: row).origin
            return NSPoint(x: origin.x + offset.x, y: origin.y + offset.y)
        }
    }

    /// Selects everything between two points of the chat, in document
    /// coordinates.
    func updateSelection(in documentView: NSView, from anchorPoint: NSPoint, to focusPoint: NSPoint) {
        // Reading order in the flipped table document: smaller y first,
        // then smaller x. Normalize so `start` precedes `end`.
        let anchorFirst =
            anchorPoint.y != focusPoint.y
            ? anchorPoint.y < focusPoint.y : anchorPoint.x <= focusPoint.x
        let start = anchorFirst ? anchorPoint : focusPoint
        let end = anchorFirst ? focusPoint : anchorPoint

        var newApplied: [AppliedHighlight] = []
        // Rows between the two ends that were recycled keep what they had.
        let table = documentView as? NSTableView
        var kept: [SliceKey: Slice] = [:]
        if let table, !slices.isEmpty {
            let rows = table.rows(in: NSRect(x: 0, y: start.y, width: 1, height: max(1, end.y - start.y)))
            kept = slices.filter { rows.contains($0.value.row) }
        }
        var ordinals: [String: Int] = [:]
        var places: [ObjectIdentifier: (row: Int, key: SliceKey)] = [:]
        let views = textViews(in: documentView)
        for view in views {
            let place = Self.place(of: view, in: table)
            let blockId = place?.blockId ?? ""
            let ordinal = ordinals[blockId, default: 0]
            ordinals[blockId] = ordinal + 1
            places[ObjectIdentifier(view)] = (place?.row ?? 0, SliceKey(blockId: blockId, ordinal: ordinal))
        }

        for (order, view) in inReadingOrder(views, in: documentView).enumerated() {
            guard let (row, key) = places[ObjectIdentifier(view)] else { continue }
            kept[key] = nil
            guard let storage = view.textStorage, storage.length > 0 else { continue }
            let frame = view.convert(view.bounds, to: documentView)
            let range: NSRange?
            if frame.maxY <= start.y || frame.minY >= end.y {
                // Entirely before the start line or after the end line.
                range = nil
            } else {
                let containsStart = frame.minY <= start.y && start.y < frame.maxY
                let containsEnd = frame.minY <= end.y && end.y < frame.maxY
                let startIdx =
                    containsStart
                    ? clampedIndex(in: view, documentPoint: start, documentView: documentView)
                    : 0
                let endIdx =
                    containsEnd
                    ? clampedIndex(in: view, documentPoint: end, documentView: documentView)
                    : storage.length
                range = startIdx < endIdx
                    ? NSRange(location: startIdx, length: endIdx - startIdx) : nil
            }

            view.crossSelectionRange = range
            if let range {
                newApplied.append(AppliedHighlight(view: view, range: range))
                kept[key] = Slice(
                    row: row, order: order, range: range, text: (storage.string as NSString).substring(with: range))
            }
        }

        // Views highlighted last tick that fell out of this tick's sweep
        // (drag shrank past them, or their cell got recycled out of the
        // enumeration) — drop their highlight explicitly.
        for old in applied where !newApplied.contains(where: { $0.view === old.view }) {
            old.view?.crossSelectionRange = nil
        }

        applied = newApplied
        slices = kept
        selectionString =
            kept.sorted { ($0.value.row, $0.value.order) < ($1.value.row, $1.value.order) }
            .map(\.value.text).joined(separator: "\n")
    }

    private static func place(of view: NSView, in table: NSTableView?) -> (row: Int, blockId: String)? {
        guard let table else { return nil }
        var ancestor = view.superview
        while let current = ancestor, !(current is NativeMessageCellView) { ancestor = current.superview }
        guard let cell = ancestor as? NativeMessageCellView, let blockId = cell.currentBlockId else { return nil }
        let row = table.row(for: cell)
        return row >= 0 ? (row, blockId) : nil
    }

    /// All participating text views under `root`, in view-tree order.
    /// Only instantiated (visible or near-visible) cells exist in an
    /// NSTableView, which is exactly the set a drag can sweep without
    /// autoscrolling; autoscroll re-enumerates on every tick.
    private func textViews(in root: NSView) -> [NSTextView & CrossSelectableTextView] {
        var found: [NSTextView & CrossSelectableTextView] = []
        func walk(_ view: NSView) {
            if let match = view as? NSTextView & CrossSelectableTextView,
                !match.isHiddenOrHasHiddenAncestor
            {
                found.append(match)
                return
            }
            for sub in view.subviews { walk(sub) }
        }
        walk(root)
        return found
    }

    private func inReadingOrder(
        _ views: [NSTextView & CrossSelectableTextView], in root: NSView
    ) -> [NSTextView & CrossSelectableTextView] {
        views.sorted { a, b in
            let fa = a.convert(a.bounds, to: root)
            let fb = b.convert(b.bounds, to: root)
            if abs(fa.minY - fb.minY) > 0.5 { return fa.minY < fb.minY }
            return fa.minX < fb.minX
        }
    }

    /// Character index in `view` for a point given in document coordinates,
    /// with the point clamped into the view's bounds so drags in margins
    /// and inter-block gaps resolve to sensible line ends.
    private func clampedIndex(in view: NSTextView, documentPoint: NSPoint, documentView: NSView) -> Int {
        var p = view.convert(documentPoint, from: documentView)
        p.x = min(max(p.x, view.bounds.minX), view.bounds.maxX)
        p.y = min(max(p.y, view.bounds.minY), view.bounds.maxY)
        return view.characterIndexForInsertion(at: p)
    }

    // MARK: - Autoscroll

    /// Nudge the chat scroll view when the drag nears its vertical edges so
    /// selections can extend beyond the viewport, mirroring native NSTextView
    /// autoscroll (which we bypass by owning the tracking loop).
    private func autoscrollIfNeeded(for event: NSEvent, scrollView: NSScrollView) {
        let clip = scrollView.contentView
        let inClip = clip.convert(event.locationInWindow, from: nil)
        let visible = clip.bounds
        let margin: CGFloat = 28
        var target = visible.origin
        if inClip.y < visible.minY + margin {
            target.y -= min(24, (visible.minY + margin) - inClip.y)
        } else if inClip.y > visible.maxY - margin {
            target.y += min(24, inClip.y - (visible.maxY - margin))
        } else {
            return
        }
        // Clamp to the scrollable extent on both ends — an unclamped
        // downward autoscroll kept pushing past the last row and opened
        // empty space under the conversation.
        let docHeight = scrollView.documentView?.frame.height ?? 0
        let insets = clip.contentInsets
        let minY = -insets.top
        let maxY = max(minY, docHeight + insets.bottom - visible.height)
        target.y = min(max(minY, target.y), maxY)
        guard abs(target.y - visible.origin.y) > 0.01 else { return }
        clip.scroll(to: target)
        scrollView.reflectScrolledClipView(clip)
    }
}
