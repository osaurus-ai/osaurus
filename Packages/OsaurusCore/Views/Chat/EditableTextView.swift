//
//  EditableTextView.swift
//  osaurus
//
//  A SwiftUI wrapper for NSTextView that supports custom cursor colors
//  and auto-sizing similar to TextEditor.
//

import AppKit
import SwiftUI

/// Imperative side channel for the NSTextView's first-responder state.
///
/// Callers (typically a SwiftUI parent holding it as `@StateObject`)
/// invoke `lockFocus(for:)` to refuse resignation through a
/// state-mutation cascade that would otherwise have AppKit blur the
/// input. Not `@Published` — purely imperative, no SwiftUI re-renders.
@MainActor
final class TextViewFocusController: ObservableObject {
    /// Wired by `EditableTextView.makeNSView`. Tests use `attach(_:)`.
    fileprivate(set) weak var textView: CustomNSTextView?
    /// NSTableView doesn't put controls inside hosted cells in the window's
    /// key loop. Only traverse to the live card for this editor.
    weak var suggestionEntry: SuggestionKeyboardEntry.View?

    func focusVisibleSuggestions() -> Bool {
        guard let editor = textView, let window = editor.window,
            window.firstResponder === editor, editor.isEditable, !editor.hasMarkedText(),
            let entry = suggestionEntry, entry.window === window,
            !entry.isHiddenOrHasHiddenAncestor, !entry.visibleRect.isEmpty
        else { return false }
        return entry.focusLast()
    }

    /// Test-only injection point.
    func attach(_ textView: CustomNSTextView) {
        self.textView = textView
    }

    /// Append to the actual editor, not the session's last published input:
    /// the composer intentionally keeps keystrokes local until submission.
    func appendSuggestion(_ suggestion: String) {
        let text = suggestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let tv = textView, tv.isEditable, !tv.hasMarkedText(),
            let window = tv.window, window.makeFirstResponder(tv)
        else { return }
        let separator = tv.string.isEmpty || tv.string.hasSuffix("\n") ? "" : "\n"
        tv.breakUndoCoalescing()
        // Accessibility edits can leave the editor's event group open until
        // the next input event. A typing break alone doesn't split that group.
        if let undo = tv.undoManager, undo.groupsByEvent, undo.groupingLevel == 1,
            !undo.isUndoing, !undo.isRedoing {
            // Keep the same nesting level: AppKit still owns the matching
            // end-of-event close and expects a group when insertText runs.
            undo.endUndoGrouping()
            undo.beginUndoGrouping()
        }
        tv.insertText(separator + text, replacementRange: NSRange(location: tv.string.utf16.count, length: 0))
        tv.breakUndoCoalescing()
        // insertText with an explicit replacement range can leave the
        // previous selection intact when the insertion follows it.
        tv.setSelectedRange(NSRange(location: tv.string.utf16.count, length: 0))
        tv.scrollRangeToVisible(tv.selectedRange())
    }

    /// Arm the resignation-refusal window. Also re-claims first
    /// responder if something has already taken it (e.g. a button's
    /// mouseDown a microsecond before the lock was applied).
    func lockFocus(for duration: TimeInterval = 0.15) {
        guard let tv = textView else { return }
        tv.focusLockUntil = Date().addingTimeInterval(duration)
        if let window = tv.window, window.firstResponder !== tv {
            window.makeFirstResponder(tv)
        }
    }
}

struct EditableTextView: NSViewRepresentable {
    struct TextStyleKey: Equatable {
        let role: ThemeTextStyleRole
        let themeFingerprint: Int
        let inspectionRevision: String
        let typographyAssignment: String?
        let color: Color
    }

    @Binding var text: String
    let theme: ThemeProtocol
    var textRole: ThemeTextStyleRole = .body
    /// Per-component full recipe in the isolated design build. Native builds
    /// continue to resolve their existing named textRole.
    var typographyAssignment: String? = nil
    let textColor: Color
    let cursorColor: Color
    @Binding var isFocused: Bool
    @Binding var isComposing: Bool
    var maxHeight: CGFloat = .infinity
    /// Optional imperative focus controller. `makeNSView` populates
    /// its weak `textView` reference; the parent uses `lockFocus(for:)`
    /// to refuse resignation during state-mutation cascades.
    var focusController: TextViewFocusController? = nil
    /// False renders the text read-only (composer lock: offline team agent,
    /// read-only teammate conversation). Selection stays enabled so the
    /// user can still copy a draft.
    var isEditable: Bool = true
    /// Run the macOS spell checker (red underline, right-click suggestions,
    /// grammar hints) on the text. Autocorrect and smart substitutions stay
    /// off regardless so nothing is rewritten under the user. Toggled live
    /// from Settings ▸ Chat (`ComposerSpellCheckSetting`).
    var spellCheckEnabled: Bool = false
    var onCommit: (() -> Void)? = nil
    var onShiftCommit: (() -> Void)? = nil
    /// Called on ↑ arrow key. Return true to consume the event (prevents cursor movement).
    var onArrowUp: (() -> Bool)? = nil
    /// Called on ↓ arrow key. Return true to consume the event (prevents cursor movement).
    var onArrowDown: (() -> Bool)? = nil
    /// Called on Escape key. Return true to consume the event.
    var onEscape: (() -> Bool)? = nil
    /// Called when the user pastes plain text (Cmd+V or menu Paste). Return
    /// true to consume the paste (e.g. routed elsewhere as an attachment);
    /// false to let NSTextView insert the text inline as normal.
    var onPasteText: ((String) -> Bool)? = nil

    // MARK: - NSViewRepresentable

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = AutoSizingScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.focusRingType = .none
        scrollView.borderType = .noBorder

        // TextKit 1 from birth. The default init builds a TextKit 2 view whose
        // first `.layoutManager` access (see `contentHeight`) triggers a lazy
        // compatibility downgrade mid-lifecycle; AppKit key-binding code can
        // then hit a stale layout-manager/text-container pairing and throw
        // (Sentry APPLE-MACOS-YG: NSLayoutManager glyphRangeForTextContainer).
        let textView = CustomNSTextView(usingTextLayoutManager: false)
        textView.focusRingType = .none
        textView.delegate = context.coordinator
        textView.maxHeight = maxHeight

        textView.isRichText = false
        textView.isEditable = isEditable && context.environment.isEnabled
        textView.isSelectable = context.environment.isEnabled
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear

        // Align with placeholder padding (.leading: 6, .top: 2)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainerInset = NSSize(width: 6, height: 2)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        // Behave like a code editor / raw input.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        Self.applySpellCheck(spellCheckEnabled, to: textView)

        let coordinator = context.coordinator
        textView.onMarkedTextChanged = { [weak coordinator] in coordinator?.parent.isComposing = $0 }
        textView.onFocusChanged = { [weak coordinator] in coordinator?.parent.isFocused = $0 }
        textView.onPasteText = { [weak coordinator] text in
            coordinator?.parent.onPasteText?(text) ?? false
        }

        focusController?.textView = textView

        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? CustomNSTextView else { return }
        textView.handlesEscapeLocally = onEscape != nil
        let coord = context.coordinator

        syncMaxHeight(textView, scrollView: scrollView)
        syncText(textView, scrollView: scrollView)
        let enabled = context.environment.isEnabled
        if textView.isEditable != (enabled && isEditable) { textView.isEditable = enabled && isEditable }
        if textView.isSelectable != enabled { textView.isSelectable = enabled }
        syncStyling(textView, coord: coord)
        syncSpellCheck(textView)
        syncFocus(textView)
        syncScrollerVisibility(textView, scrollView: scrollView, coord: coord)
    }

    // MARK: - updateNSView helpers

    /// Only write on a real diff: toggling continuous spell checking
    /// re-scans the whole document.
    private func syncSpellCheck(_ textView: CustomNSTextView) {
        guard textView.isContinuousSpellCheckingEnabled != spellCheckEnabled else { return }
        Self.applySpellCheck(spellCheckEnabled, to: textView)
    }

    static func applySpellCheck(_ enabled: Bool, to textView: NSTextView) {
        textView.isContinuousSpellCheckingEnabled = enabled
        textView.isGrammarCheckingEnabled = enabled
        if !enabled, let layoutManager = textView.layoutManager {
            // Drop any underline already drawn; the marks are temporary
            // layout attributes and would otherwise linger until the next
            // edit of that range.
            layoutManager.removeTemporaryAttribute(
                .spellingState,
                forCharacterRange: NSRange(location: 0, length: textView.string.utf16.count)
            )
        }
    }

    private func syncMaxHeight(_ textView: CustomNSTextView, scrollView: NSScrollView) {
        // Avoids triggering NSTextView layout when nothing changed.
        guard textView.maxHeight != maxHeight else { return }
        textView.maxHeight = maxHeight
        textView.invalidateIntrinsicContentSize()
        scrollView.invalidateIntrinsicContentSize()
    }

    private func syncText(_ textView: CustomNSTextView, scrollView: NSScrollView) {
        // Skip if unchanged (avoids cursor-position reset on every parent re-render).
        // Never overwrite while an IME composition is active: assigning `string`
        // unmarks the marked text and breaks CJK input.
        guard textView.string != text, !textView.hasMarkedText() else { return }
        Self.applyProgrammaticText(text, to: textView)
        textView.invalidateIntrinsicContentSize()
        scrollView.invalidateIntrinsicContentSize()
    }

    /// Replaces `textView.string` programmatically and clears stale AppKit
    /// `NSUndoTyping` records whose character ranges would otherwise point past
    /// the new text length and raise `NSRangeException` on Cmd+Z (APPLE-MACOS-PK).
    static func applyProgrammaticText(_ text: String, to textView: NSTextView) {
        textView.undoManager?.removeAllActions()
        textView.string = text
    }

    private func syncStyling(_ textView: CustomNSTextView, coord: Coordinator) {
        // Each assignment invalidates layout / triggers needsDisplay even when unchanged,
        // so we cache the last-applied value and only write on a real diff.
        let textKey = TextStyleKey(role: textRole, themeFingerprint: theme.renderFingerprint, inspectionRevision: theme.inspectionRevision, typographyAssignment: typographyAssignment, color: textColor)
        if coord.lastTextStyle != textKey {
            var attributes = theme.textAttributes(textRole, color: NSColor(textColor))
            let paragraph = theme.paragraphStyle(textRole)
            var lineHeight = theme.lineHeight(textRole)
            if let typographyAssignment {
                attributes[.font] = theme.assignedNativeFont(typographyAssignment, fallback: theme.nsFont(textRole))
                lineHeight = theme.assignedLineHeight(typographyAssignment, fallback: lineHeight)
                paragraph.minimumLineHeight = lineHeight
                attributes[.paragraphStyle] = paragraph
                attributes[.kern] = theme.assignedTracking(typographyAssignment) ?? theme.tracking(textRole)
            }
            textView.font = attributes[.font] as? NSFont
            textView.textColor = NSColor(textColor)
            textView.defaultParagraphStyle = paragraph
            textView.typingAttributes = attributes
            textView.minimumLineHeight = lineHeight
            if let storage = textView.textStorage, storage.length > 0, !textView.hasMarkedText() {
                storage.setAttributes(attributes, range: NSRange(location: 0, length: storage.length))
            }
            coord.lastTextStyle = textKey
            textView.invalidateIntrinsicContentSize()
        }
        if coord.lastCursorColor != cursorColor {
            textView.insertionPointColor = NSColor(cursorColor)
            coord.lastCursorColor = cursorColor
        }
    }

    private func syncFocus(_ textView: CustomNSTextView) {
        let wantsFocus = isFocused
        DispatchQueue.main.async { [weak textView] in
            guard let textView, let window = textView.window else { return }
            let isFirstResponder = window.firstResponder == textView
            if wantsFocus, textView.isSelectable, !isFirstResponder {
                window.makeFirstResponder(textView)
            } else if (!wantsFocus || !textView.isSelectable), isFirstResponder {
                window.makeFirstResponder(nil)
            }
        }
    }

    private func syncScrollerVisibility(
        _ textView: CustomNSTextView,
        scrollView: NSScrollView,
        coord: Coordinator
    ) {
        // contentHeight runs ensureLayout (expensive) — only re-check when something
        // that could change scroller state has changed.
        guard coord.lastScrollerMaxHeight != maxHeight || coord.lastScrollerText != text else {
            return
        }
        let needsScroller = textView.contentHeight > maxHeight
        scrollView.verticalScroller?.isHidden = !needsScroller
        scrollView.tile()
        coord.lastScrollerMaxHeight = maxHeight
        coord.lastScrollerText = text
    }

    // MARK: - Coordinator

    @MainActor
    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: EditableTextView

        // Cached appearance values — guards against needsDisplay on every parent re-render.
        var lastTextStyle: TextStyleKey?
        var lastCursorColor: Color = .clear
        var lastScrollerMaxHeight: CGFloat = -1
        var lastScrollerText: String = ""

        /// Undo state scoped to this editor's lifetime. Without this,
        /// NSTextView registers undo actions with the WINDOW's undo manager;
        /// once the editor is torn down those stale actions still target the
        /// deallocated text view, and a later Cmd+Z crashes in
        /// `-[NSUndoManager undoNestedGroup]` (production crash APPLE-MACOS-TG).
        /// Created lazily in the delegate callback because `UndoManager` is
        /// main-actor-bound.
        private var editorUndoManager: UndoManager?

        init(_ parent: EditableTextView) {
            self.parent = parent
        }

        func undoManager(for view: NSTextView) -> UndoManager? {
            if let editorUndoManager { return editorUndoManager }
            let manager = EditorUndoManager()
            manager.textView = view
            editorUndoManager = manager
            return manager
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            // Skip while an IME composition is active; the binding is pushed once the
            // composition commits (next textDidChange after unmarkText) or via textDidEndEditing.
            // Propagating mid-composition would re-enter updateNSView and clobber the
            // marked text, breaking CJK input.
            if !textView.hasMarkedText() {
                parent.text = textView.string
            }
            // The textView's intrinsic size is already invalidated by `didChangeText` —
            // only the enclosing scrollView needs a nudge so SwiftUI re-measures.
            textView.enclosingScrollView?.invalidateIntrinsicContentSize()
        }

        func textDidEndEditing(_ notification: Notification) {
            parent.isComposing = false
        }

        @MainActor
        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                guard NSApp.currentEvent?.hasShortcutModifiers != true else { return false }
                return parent.onArrowUp?() ?? false
            case #selector(NSResponder.moveDown(_:)):
                guard NSApp.currentEvent?.hasShortcutModifiers != true else { return false }
                return parent.onArrowDown?() ?? false
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
                guard let window = textView.window,
                    NSApp.currentEvent?.modifierFlags.intersection([.option, .command, .control]).isEmpty != false
                else { return false }
                if commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                    if parent.focusController?.focusVisibleSuggestions() == true { return true }
                    window.selectPreviousKeyView(textView)
                } else {
                    window.selectNextKeyView(textView)
                }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onEscape?() ?? false
            case #selector(NSResponder.insertNewline(_:)):
                return handleNewline()
            default:
                return false
            }
        }

        @MainActor
        private func handleNewline() -> Bool {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            guard flags.intersection([.control, .option]).isEmpty else { return false }
            if flags.contains(.shift) {
                guard let shiftCommit = parent.onShiftCommit else {
                    return false  // No shift handler — let NSTextView insert a newline.
                }
                shiftCommit()
                return true
            }
            // Holding Return to choose a completion must not then send it.
            if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return true }
            guard let commit = parent.onCommit else { return false }
            commit()
            return true
        }
    }
}

// MARK: - EditorUndoManager

/// Leaves the history alone while the editor is read-only. The text view stays
/// first responder when the composer locks, so Cmd+Z still arrives. AppKit
/// then refuses to put deleted text back but goes on to undo the typing before
/// it, reading characters that aren't there, and throws `NSRangeException`.
/// The same history works again once the editor unlocks.
final class EditorUndoManager: UndoManager {
    weak var textView: NSTextView?

    private var isReadOnly: Bool { textView?.isEditable == false }

    override var canUndo: Bool { !isReadOnly && super.canUndo }
    override var canRedo: Bool { !isReadOnly && super.canRedo }

    override func undo() {
        guard !isReadOnly else { return }
        super.undo()
    }

    override func redo() {
        guard !isReadOnly else { return }
        super.redo()
    }
}

// MARK: - AutoSizingScrollView

/// Scroll view that reports its document view's intrinsic size so SwiftUI can
/// auto-size the input area.
final class AutoSizingScrollView: NSScrollView {
    override var intrinsicContentSize: NSSize {
        documentView?.intrinsicContentSize
            ?? NSSize(width: NSView.noIntrinsicMetric, height: 20)
    }
}

// MARK: - CustomNSTextView

/// NSTextView subclass that:
/// - reports an intrinsic content size capped at `maxHeight` so the input grows
///   with text up to a limit and then scrolls;
/// - exposes IME composition state via `onMarkedTextChanged`;
/// - exposes first-responder transitions via `onFocusChanged`.
final class CustomNSTextView: NSTextView {
    var maxHeight: CGFloat = .infinity
    /// The text style's line height; floors the empty editor at one line.
    var minimumLineHeight: CGFloat = 0

    /// Called when IME marked-text state changes (composing / not composing).
    var onMarkedTextChanged: ((Bool) -> Void)?
    /// Called when first-responder state changes (focused / not focused).
    var onFocusChanged: ((Bool) -> Void)?
    /// Called on Cmd+V / menu Paste with the pasteboard's plain-text string.
    /// Return true to consume the paste (skips the default insertion).
    var onPasteText: ((String) -> Bool)?

    /// While `Date() < focusLockUntil`, `resignFirstResponder` returns
    /// `false`. Set via `TextViewFocusController.lockFocus(for:)` to
    /// keep first responder through a state-mutation cascade. No
    /// scheduled work — the deadline self-expires on the next
    /// resignation attempt past it.
    var focusLockUntil: Date = .distantPast

    /// When true, ChatView's window-level Esc monitor passes the Esc
    /// key event through instead of swallowing it, so this text view's
    /// normal `cancelOperation(_:)` → delegate `doCommandBy` path can
    /// handle it (inline edit or this composer's completion menu).
    var handlesEscapeLocally: Bool = false

    /// History must not take an arrow that could move the insertion point to
    /// another rendered line. A soft wrap has no newline in the backing text.
    func isAtHistoryBoundary(up: Bool) -> Bool {
        let caret = selectedRange()
        guard !hasMarkedText(), selectedRanges.count == 1, caret.length == 0,
            let layoutManager, let textContainer else { return false }
        let length = string.utf16.count
        guard length > 0 else { return true }
        guard caret.location <= length else { return false }
        layoutManager.ensureLayout(for: textContainer)
        let endsWithBreak = string.last?.isNewline == true
        if endsWithBreak && caret.location == length { return !up }
        let glyph = layoutManager.glyphIndexForCharacter(at: min(caret.location, length - 1))
        guard glyph < layoutManager.numberOfGlyphs else { return false }
        var line = NSRange()
        _ = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &line)
        return up ? line.location == 0 : !endsWithBreak && NSMaxRange(line) == layoutManager.numberOfGlyphs
    }

    /// True while handling a `keyDown` that began with active IME marked text.
    /// Prevents a `cancelOperation(_:)` emitted during the same Esc keystroke
    /// from firing `onEscape` or bubbling up to `NSPanel.cancelOperation(_:)`
    /// and closing the window (#3689).
    private var suppressCancelOperationDuringKeyDown = false

    // MARK: First-responder

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { onFocusChanged?(true) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        if Date() < focusLockUntil { return false }
        let resigned = super.resignFirstResponder()
        if resigned { onFocusChanged?(false) }
        return resigned
    }

    // MARK: IME composition

    override func keyDown(with event: NSEvent) {
        let wasComposing = hasMarkedText()
        suppressCancelOperationDuringKeyDown = wasComposing
        defer { suppressCancelOperationDuringKeyDown = false }
        super.keyDown(with: event)
    }

    override func doCommand(by selector: Selector) {
        if suppressCancelOperationDuringKeyDown,
            selector == #selector(NSResponder.cancelOperation(_:))
        {
            return
        }
        super.doCommand(by: selector)
    }

    override func setMarkedText(
        _ string: Any,
        selectedRange: NSRange,
        replacementRange: NSRange
    ) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        notifyMarkedTextChanged(hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        notifyMarkedTextChanged(false)
    }

    /// Notify observers of IME composition state on the next runloop tick.
    /// Deferring avoids SwiftUI re-entering `updateNSView` while the textView is
    /// still inside its IME callback, which would clobber the marked text and
    /// break CJK input.
    private func notifyMarkedTextChanged(_ composing: Bool) {
        DispatchQueue.main.async { [weak self] in
            self?.onMarkedTextChanged?(composing)
        }
    }

    // MARK: Sizing

    /// Total height required to display the content without scrolling.
    ///
    /// Uses the layout manager's actual `usedRect.height` (which respects per-script
    /// font substitution — e.g. CJK falls back to taller fonts than SF) and then
    /// `ceil`s to whole pixels so the reported intrinsic size doesn't wobble by
    /// fractional pixels between layout passes (which would cause visible "jiggle"
    /// as the user types, especially under IME marked-text composition).
    ///
    /// A single-line floor based on the textView's primary font keeps the empty
    /// state sized like one Latin line.
    var contentHeight: CGFloat {
        guard let layoutManager, let textContainer else {
            return super.intrinsicContentSize.height
        }

        layoutManager.ensureLayout(for: textContainer)
        let usedHeight = layoutManager.usedRect(for: textContainer).height

        let natural = font.map(ThemeTextMetrics.naturalLineHeight(for:)) ?? 0
        let oneLine = max(natural, minimumLineHeight)
        let measured = max(usedHeight, oneLine)

        // ceil for stable whole-pixel sizing; add textContainerInset (top + bottom).
        return ceil(measured) + textContainerInset.height * 2
    }

    override var intrinsicContentSize: NSSize {
        // Width: noIntrinsicMetric so the textView fills available width.
        // Height: capped at maxHeight to enable scrolling beyond the visible cap.
        NSSize(width: NSView.noIntrinsicMetric, height: min(contentHeight, maxHeight))
    }

    override func didChangeText() {
        super.didChangeText()
        invalidateIntrinsicContentSize()
    }

    // MARK: Paste interception

    /// Intercept Cmd+V / menu Paste.
    ///
    /// The plain-text payload is read with the cheap `string(forType:)`
    /// accessor. The default `super.paste(_:)` path instead goes through
    /// `readObjectsForClasses:`, a heavier synchronous XPC round-trip to the
    /// pasteboard server that can block the main thread for seconds (and is
    /// the same accessor implicated in the earlier pasteboard-corruption
    /// crash). This view is a plain-text input (`isRichText == false`), so
    /// `super.paste(_:)` would only insert the string representation anyway —
    /// inserting it ourselves is behavior-preserving and keeps paste fast.
    ///
    /// If `onPasteText` consumes the text (returns true) we swallow the
    /// paste; the owner has routed the content elsewhere (e.g. converted it
    /// to a pasted-content attachment). When there's no string payload at all
    /// (image / file / rich-only), we fall back to the default machinery,
    /// which knows how to read those representations.
    override func paste(_ sender: Any?) {
        let plainText = NSPasteboard.general.string(forType: .string)

        if let handler = onPasteText, let text = plainText, handler(text) {
            return
        }

        if let text = plainText {
            // Route through the normal user-edit path so undo and the
            // delegate's text-change hooks still fire.
            let range = selectedRange()
            if shouldChangeText(in: range, replacementString: text) {
                replaceCharacters(in: range, with: text)
                didChangeText()
            }
            return
        }

        super.paste(sender)
    }
}
