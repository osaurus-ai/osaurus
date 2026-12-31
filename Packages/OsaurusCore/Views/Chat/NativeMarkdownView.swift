//
//  NativeMarkdownView.swift
//  osaurus
//
//  Pure-AppKit markdown renderer for chat cells.
//  For content with no code blocks / images / math (the vast majority of streaming
//  paragraphs), renders directly into a SelectableNSTextView — zero NSHostingView.
//  For mixed-content segments each segment type gets its own native view.
//
//  Height lifecycle:
//  1. `configure()` sets text, optionally rebuilds attributed string.
//  2. `measuredHeight(for:)` calls layoutManager.usedRect for an exact height.
//  3. Coordinator caches the height and calls noteHeightOfRows only on delta > 2pt.
//

import AppKit
import Foundation
import SwiftMath

// MARK: - NativeMarkdownView

final class MathFormulaImageView: NSImageView {
    override var intrinsicContentSize: NSSize {
        guard let image else { return NSSize(width: NSView.noIntrinsicMetric, height: 32) }
        return image.size
    }
}

final class NativeMarkdownView: NSView {
    /// Set before configuration when the enclosing bubble owns text padding.
    /// Other message surfaces keep their existing renderer spacing.
    var includesVerticalPadding = true
    /// Surface color behind this view when rendered inside a tinted bubble
    /// (such as a user message). Used to ensure text selection highlights stay
    /// visually distinct if `theme.selection.background` blends into the bubble.
    var selectionBackdropColor: NSColor? {
        didSet {
            guard oldValue != selectionBackdropColor else { return }
            if let tv = textView, let theme = lastThemeForLayout {
                updateTextViewColors(tv, theme: theme)
            }
            for entry in segmentViews {
                if let child = entry.view as? NativeMarkdownView {
                    child.selectionBackdropColor = selectionBackdropColor
                }
            }
        }
    }
    /// Set before configuration on a row cut from a longer reply: the joined
    /// side has no padding, and the cell sets the gap to its neighbor.
    private(set) var joinsPrevious = false
    private(set) var joinsNext = false
    private var topPadding: CGFloat { includesVerticalPadding && !joinsPrevious ? ReplySeam.textPaddingTop : 0 }
    /// Half of it sits inside the text view's own bounds.
    private var bottomPadding: CGFloat { includesVerticalPadding && !joinsNext ? ReplySeam.textPaddingBottom : 0 }
    private var textTopConstraint: NSLayoutConstraint?
    private var textBottomConstraint: NSLayoutConstraint?

    func setJoins(previous: Bool, next: Bool) {
        guard previous != joinsPrevious || next != joinsNext else { return }
        joinsPrevious = previous
        joinsNext = next
        invalidateHeightMemo()
        textTopConstraint?.constant = topPadding
        textBottomConstraint?.constant = -bottomPadding / 2
        // The vertical chain holds the old padding.
        installedSegmentLayoutSignature = []
        joinsChanged = true
    }
    /// Makes the next `configure` lay out again even for the same text.
    private var joinsChanged = false

    /// Live per-chat link context provider forwarded to text, table, and code subviews.
    var linkContextProvider: (() -> ChatLinkContext)? {
        didSet {
            textView?.linkContextProvider = linkContextProvider
            for entry in segmentViews {
                if let child = entry.view as? NativeMarkdownView {
                    child.linkContextProvider = linkContextProvider
                } else if let table = entry.view as? NativeMarkdownTableView {
                    table.linkContextProvider = linkContextProvider
                } else if let code = entry.view as? NativeCodeBlockView {
                    code.linkContextProvider = linkContextProvider
                }
            }
        }
    }


    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    nonisolated static func makeRemoteImageSession() -> URLSession {
        GlobalProxySettings.sharedSession()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let sub = super.hitTest(point) { return sub }
        // when the container is taller than the laid-out text (or timing leaves super.hitTest nil),
        // route into the text view so drags and clicks still start selection
        if let tv = textView {
            let pInTv = convert(point, to: tv)
            if let hit = tv.hitTest(pInTv) { return hit }
        }
        for entry in segmentViews.reversed() {
            let pInSeg = convert(point, to: entry.view)
            if let hit = entry.view.hitTest(pInSeg) { return hit }
        }
        if NSPointInRect(point, bounds) { return self }
        return nil
    }

    // MARK: Subviews

    /// Primary text view — used when all segments are plain text.
    private var textView: SelectableNSTextView?
    /// Per-segment views (code blocks, images, math blocks).
    private var segmentViews: [(view: NSView, key: String)] = []
    /// only used in mixed segment layout — needed for correct height (spacingBefore between segments).
    private var lastMixedSegments: [ContentSegment] = []
    /// Layout signature (segment ids + spacing, in order) of the constraint
    /// chain currently installed by `applyMixedSegments`. When the next pass
    /// produces the same signature — the common case while content streams
    /// into existing segments — the vertical chain is already correct and the
    /// teardown/re-pin is skipped, so steady-state streaming performs no
    /// constraint mutations at all.
    private var installedSegmentLayoutSignature: [String] = []
    private var heightConstraint: NSLayoutConstraint?
    private var mathHeightConstraints: [String: NSLayoutConstraint] = [:]

    // MARK: State

    private var coordinator = SelectableTextView.Coordinator()
    private let fader = TrailingTextFader()
    /// Blinking interpunct shown at the trailing edge of streaming text
    /// **only during quiet gaps** — when the SSE source has stopped
    /// emitting tokens for a moment but the stream is still alive. While
    /// text is actively being revealed, the cursor stays hidden so it
    /// doesn't race the moving text. Cleared when streaming ends.
    private var streamingCursor: StreamingCursorOverlay?
    /// Timestamp of the last text-storage mutation made while streaming.
    /// `nil` means we haven't received a streaming reveal yet.
    private var lastTextRevealAt: Date?
    /// Idle-check timer that flips the cursor on whenever
    /// `now - lastTextRevealAt > pauseThreshold`. Lives only while
    /// `isStreaming == true`.
    private var idleTimer: Timer?
    /// Captured at `enterStreamingMode` so `idleTick` doesn't need to
    /// re-resolve the theme on every tick.
    private var streamingCursorColor: NSColor?
    /// How long the stream must be silent before the pause dot appears.
    /// Long enough that ordinary gaps between tokens never show it; the same
    /// wait as `NativeCodeBlockView`.
    private static let cursorPauseThreshold: TimeInterval = 0.75
    private var lastText: String = ""
    private var streamingParser = StreamingMarkdownParser()
    private var lastBlocks: [SelectableTextBlock] = []
    private var lastThemeForLayout: (any ThemeProtocol)?
    private var lastWidth: CGFloat = 0
    private var lastThemeFingerprint: Int?
    private var lastIsStreaming: Bool = false
    private var lastReflowParagraphs: Bool = false
    private var parseTask: Task<Void, Never>?
    /// Cell-supplied original -> redaction map. Re-applied via
    /// `RedactionHighlighter` after every textStorage edit on the
    /// pure-text path, the mixed-segment text path, and any nested
    /// `NativeMarkdownView` (math/image segments don't carry text).
    /// Empty dict short-circuits the highlighter, so the property
    /// has no perf cost in chats that never trigger the filter.
    private var redactionHighlights: [String: RedactionHighlight] = [:]
    /// Last set of applied highlight ranges, in textStorage
    /// coordinates. The hover controller reads this list (instead of
    /// re-scanning the storage) when picking the popover target.
    private(set) var appliedHighlightRanges: [AppliedRedactionRange] = []
    /// Highest text-storage location the highlighter has finished
    /// painting in the current text. Streaming deltas reuse this as
    /// the start of an incremental scan window so chunk N+1 only
    /// scans the appended tail (plus a small lookback to catch
    /// originals that straddle the boundary).
    /// Reset to 0 when:
    ///   * `redactionHighlights` changes (different key set ⇒ full
    ///     re-scan from the top),
    ///   * the storage is mutated NOT by append (configureWithBlocks
    ///     swaps the attributed string wholesale),
    ///   * the text view is rebuilt.
    private var redactionHighlightAppliedThrough: Int = 0
    /// Fingerprint of the last `redactionHighlights` dict so we can
    /// distinguish "same map, more text" (incremental safe) from
    /// "different map, must redo" (full apply).
    private var lastRedactionHighlightsHash: Int = 0
    /// Hover controller attached to `textView`. Created lazily the
    /// first time `redactionHighlights` becomes non-empty; reused
    /// across updates so the NSTrackingArea stays installed.
    private var hoverController: RedactionHoverController?
    /// Active in-conversation find query (Cmd+F). Every case-insensitive
    /// occurrence in the body text gets a translucent background. Empty =
    /// feature inactive, zero cost.
    private var searchHighlightQuery: String = ""
    /// Ranges the search highlighter painted, so a query change (or clear)
    /// removes exactly what it added — never a background the markdown
    /// renderer itself owns (e.g. inline-code chips).
    private var appliedSearchRanges: [NSRange] = []
    /// Occurrence index (local to this view's subtree, counting this view's
    /// own text first, then mixed-segment children in display order) that
    /// should be painted as the *current* find match. Nil when the current
    /// match lives in another cell / earlier sibling.
    private var searchCurrentLocalIndex: Int?
    /// Query occurrences found in this view's own textStorage on the last
    /// highlight pass — including occurrences that were skipped for painting
    /// because they already carry a background (inline-code chips). Used to
    /// distribute the current-match index across mixed-segment children.
    private var searchOwnOccurrenceCount: Int = 0
    /// Character range of every occurrence found on the last highlight pass
    /// (painted or skipped), in textStorage coordinates. Backs
    /// `rectOfSearchOccurrence` so the find bar can scroll *within* a tall
    /// message instead of just to its row.
    private var searchAllOccurrenceRanges: [NSRange] = []
    /// cancels stale loads when segment id is reused with a new URL or view is removed
    private var imageLoadTasks: [String: (UUID, Task<Void, Never>)] = [:]
    /// Per-image height constraint, updated to match the loaded image's
    /// aspect ratio at the current layout width so wide banners render
    /// short/full-width instead of being letterboxed in a fixed-height box.
    private var imageHeightConstraints: [String: NSLayoutConstraint] = [:]
    /// width / height of each loaded image, keyed by segment id.
    private var imageAspectRatios: [String: CGFloat] = [:]
    /// Height used before an image loads, and the ceiling once it has.
    private static let imagePlaceholderHeight: CGFloat = 160
    private static let imageMaxHeight: CGFloat = 360
    /// invalid until first layout pass with positive width — drives remeasure in `layout()`
    private var lastLayoutWidthForHeight: CGFloat = -1
    /// avoids re-entrant `measuredHeight` when `layoutSubtreeIfNeeded` runs during tool-row expand (same instance)
    private var measurementDepth = 0

    // MARK: Callback

    /// Called after the attributed string is set and height can be measured.
    var onHeightChanged: (() -> Void)?

    /// Fired when an inline image (e.g. a generated image) is clicked, carrying
    /// its decoded bitmap so the owner can open the full-screen preview.
    var onImagePreview: ((NSImage) -> Void)?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false

        // small placeholder until configure() runs measuredHeight (pure text path used to skip that and left 100pt)
        let hc = heightAnchor.constraint(equalToConstant: 8)
        hc.isActive = true
        heightConstraint = hc
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        // first `measuredHeight` often runs before `bounds.width` exists; remeasure once width is real
        // so row height and text wrapping match (avoids clipped last line + trailing edge mismatch).
        let w = bounds.width
        // Mixed-segment content (textView == nil) must also remeasure here:
        // its height memo can be keyed on a stale recycled-cell bounds width,
        // and layout() is the only signal that the real width has settled.
        guard w > 0.5, textView != nil || !lastMixedSegments.isEmpty else { return }
        if streamingCursor != nil {
            repositionStreamingCursor()
        }
        guard abs(w - lastLayoutWidthForHeight) > 0.5 else { return }
        lastLayoutWidthForHeight = w
        let before = heightConstraint?.constant ?? 0
        let newH = measuredHeight(for: lastWidth)
        if abs(newH - before) > 0.5 {
            onHeightChanged?()
        }
    }

    // provide intrinsic content size based on height constraint
    override var intrinsicContentSize: NSSize {
        let height = heightConstraint?.constant ?? 8
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    // MARK: Configure (text-based entry point)

    /// Set the cell's current original -> placeholder map. Stored
    /// on the view so streaming updates re-apply the highlighter
    /// pass on every textStorage edit. Cell layer also forwards
    /// this into nested `NativeMarkdownView`s via the mixed-segment
    /// path. Idempotent — re-setting the same dict triggers a
    /// re-paint, which is harmless because the highlighter is
    /// keyed on character ranges.
    func setRedactionHighlights(
        _ highlights: [String: RedactionHighlight],
        theme: any ThemeProtocol
    ) {
        let changed = highlights != redactionHighlights
        let dropped = redactionHighlights.contains { highlights[$0.key] != $0.value }
        redactionHighlights = highlights
        if dropped { rebuildTextWithoutHighlights() }
        if changed || !highlights.isEmpty {
            applyRedactionHighlightsIfNeeded(theme: theme)
        }
        // Propagate to mixed-segment children so a code/text/image
        // assistant turn highlights uniformly across all segments.
        for entry in segmentViews {
            if let child = entry.view as? NativeMarkdownView {
                child.setRedactionHighlights(highlights, theme: theme)
            }
        }
    }

    /// Set the active find query (Cmd+F). Repaints when the query or the
    /// current-match index changed and propagates into mixed-segment
    /// children like the redaction path. `currentIndex` is the occurrence
    /// (zero-based, local to this view's subtree) to paint as the current
    /// match; nil means no occurrence in this subtree is current. Returns
    /// the total number of occurrences in the subtree so callers can keep
    /// distributing the index across ordered siblings.
    @discardableResult
    func setSearchHighlight(
        query: String, currentIndex: Int? = nil, theme: any ThemeProtocol
    ) -> Int {
        let changed = query != searchHighlightQuery || currentIndex != searchCurrentLocalIndex
        searchHighlightQuery = query
        searchCurrentLocalIndex = currentIndex
        if changed {
            applySearchHighlightsIfNeeded(theme: theme)
        }
        // Hand the remainder of the current-match index to children in
        // display order: this view's own text counts first, then each
        // child consumes its own occurrence count.
        var consumed = searchOwnOccurrenceCount
        for entry in segmentViews {
            if let child = entry.view as? NativeMarkdownView {
                let childCurrent = currentIndex.flatMap { index -> Int? in
                    let local = index - consumed
                    return local >= 0 ? local : nil
                }
                consumed += child.setSearchHighlight(
                    query: query, currentIndex: childCurrent, theme: theme)
            }
        }
        return consumed
    }

    /// Bounding rect (in this view's coordinate space) of the occurrence at
    /// `index`, distributing across mixed-segment children the same way
    /// `setSearchHighlight` does. Nil when the index is out of range or the
    /// view isn't in a window yet (rects come from first-rect geometry,
    /// which needs live layout). Lets the find bar scroll to the exact line
    /// of the current match inside a message taller than the viewport.
    func rectOfSearchOccurrence(_ index: Int) -> NSRect? {
        // The upper bound was checked here; the lower bound was not, and this
        // subscript trapped in production (Sentry APPLE-MACOS-10V: Array._checkSubscript,
        // reached from the find bar's scroll-to-match). `searchAllOccurrenceRanges` is
        // rebuilt on every highlight pass while the find bar navigates against counts
        // taken from the *model's* text, so the index arriving here is not something this
        // view can vouch for. Treat it as untrusted and answer "no such occurrence"
        // rather than crashing the app mid-search.
        guard index >= 0 else {
            assertionFailure("negative search occurrence index \(index)")
            return nil
        }
        if index < searchAllOccurrenceRanges.count {
            guard let tv = textView, tv.window != nil else { return nil }
            let range = searchAllOccurrenceRanges[index]
            // firstRect works across TextKit 1/2 without forcing a layout-
            // manager downgrade; it returns screen coordinates.
            let screenRect = tv.firstRect(forCharacterRange: range, actualRange: nil)
            guard screenRect.height > 0, let window = tv.window else { return nil }
            let windowRect = window.convertFromScreen(screenRect)
            let tvRect = tv.convert(windowRect, from: nil)
            return tv.convert(tvRect, to: self)
        }
        var consumed = searchAllOccurrenceRanges.count
        for entry in segmentViews {
            guard let child = entry.view as? NativeMarkdownView else { continue }
            let childCount = child.searchOccurrenceTotal
            if index - consumed < childCount {
                // This child owns the occurrence: return its answer, even when
                // that answer is nil (text view not in a window yet, zero-height
                // rect). Falling through here handed later siblings an
                // already-consumed index — negative after the next `consumed`
                // bump — which passed their upper-bound-only check and trapped
                // in Array.subscript (Sentry APPLE-MACOS-10V).
                guard let rect = child.rectOfSearchOccurrence(index - consumed) else {
                    return nil
                }
                return child.convert(rect, to: self)
            }
            consumed += childCount
        }
        return nil
    }

    /// Total occurrences in this view's subtree on the last highlight pass.
    var searchOccurrenceTotal: Int {
        var total = searchAllOccurrenceRanges.count
        for entry in segmentViews {
            if let child = entry.view as? NativeMarkdownView {
                total += child.searchOccurrenceTotal
            }
        }
        return total
    }

    /// Repaint search-match backgrounds on the current textStorage. Always
    /// removes the previously painted ranges first so a query change or
    /// storage rebuild can't leave stale backgrounds behind. Occurrences
    /// that already carry a background attribute (inline-code chips) are
    /// skipped rather than clobbered. The occurrence whose index equals
    /// `searchCurrentLocalIndex` gets a distinct, stronger background so
    /// the current match reads differently from the rest (browser-style
    /// orange vs. yellow).
    private func applySearchHighlightsIfNeeded(theme: any ThemeProtocol) {
        searchOwnOccurrenceCount = 0
        searchAllOccurrenceRanges = []
        guard let tv = textView, let storage = tv.textStorage else {
            appliedSearchRanges = []
            return
        }
        if !appliedSearchRanges.isEmpty {
            storage.beginEditing()
            for range in appliedSearchRanges where range.upperBound <= storage.length {
                storage.removeAttribute(.backgroundColor, range: range)
            }
            storage.endEditing()
            appliedSearchRanges = []
        }
        let query = searchHighlightQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, storage.length > 0 else {
            tv.needsDisplay = true
            return
        }
        let color = Self.resolvedSelectionBackground(theme: theme, backdrop: selectionBackdropColor)
        // Current match: same treatment browsers use — clearly warmer and
        // more opaque than the surrounding matches, readable on both light
        // and dark themes.
        let currentColor = NSColor(theme.status.warning.border)
        let string = storage.string as NSString
        var searchRange = NSRange(location: 0, length: string.length)
        var occurrenceIndex = 0
        storage.beginEditing()
        while searchRange.length > 0 {
            let found = string.range(of: query, options: [.caseInsensitive], range: searchRange)
            if found.location == NSNotFound { break }
            var hasExistingBackground = false
            storage.enumerateAttribute(.backgroundColor, in: found, options: []) { value, _, stop in
                if value != nil {
                    hasExistingBackground = true
                    stop.pointee = true
                }
            }
            if !hasExistingBackground {
                let isCurrent = occurrenceIndex == searchCurrentLocalIndex
                storage.addAttribute(
                    .backgroundColor, value: isCurrent ? currentColor : color, range: found)
                appliedSearchRanges.append(found)
            }
            searchAllOccurrenceRanges.append(found)
            occurrenceIndex += 1
            let next = found.location + max(found.length, 1)
            if next >= string.length { break }
            searchRange = NSRange(location: next, length: string.length - next)
        }
        storage.endEditing()
        searchOwnOccurrenceCount = occurrenceIndex
        tv.needsDisplay = true
    }

    /// Re-paint highlights on the current textStorage. Called from
    /// `setRedactionHighlights` and from every place we mutate
    /// `textStorage` (pure text + configureWithBlocks paths).
    ///
    /// Uses the incremental highlighter path when the set of
    /// `redactionHighlights` is unchanged from the previous call
    /// AND the storage has only grown (typical streaming delta
    /// shape — `setAttributedString` calls in the wholesale path
    /// reset the cursor via `resetIncrementalHighlightCursor`).
    /// Cross-painted state is detected by reading the existing
    /// `.redactionPlaceholder` attribute runs, so a partial scan
    /// can't double-paint a range.
    private var redactionInspectionFingerprint: Int?
    /// The highlighter only adds attributes, recoloring each match, so a
    /// highlight that goes away (Forget, Stop redacting) leaves its color
    /// and underline behind unless the text is rebuilt from its blocks.
    private func rebuildTextWithoutHighlights() {
        guard let tv = textView, !lastBlocks.isEmpty, let theme = lastThemeForLayout else { return }
        let stv = SelectableTextView(blocks: lastBlocks, baseWidth: lastWidth, theme: theme)
        tv.textStorage?.setAttributedString(stv.buildAttributedString(coordinator: coordinator))
        resetIncrementalHighlightCursor()
        tv.needsDisplay = true
        applySearchHighlightsIfNeeded(theme: theme)
    }

    private func applyRedactionHighlightsIfNeeded(theme: any ThemeProtocol) {
        guard let tv = textView, let storage = tv.textStorage else {
            appliedHighlightRanges = []
            redactionHighlightAppliedThrough = 0
            return
        }
        if redactionHighlights.isEmpty {
            appliedHighlightRanges = []
            redactionHighlightAppliedThrough = 0
            lastRedactionHighlightsHash = 0
            hoverController?.detach()
            hoverController = nil
            return
        }
        let highlightTheme = theme.catalogFamily(52)
        let styleChanged = redactionInspectionFingerprint != highlightTheme.renderFingerprint
        redactionInspectionFingerprint = highlightTheme.renderFingerprint
        let accent = NSColor(highlightTheme.status.info.foreground)
        let dictHash = highlightsFingerprint(redactionHighlights)
        let canIncrement =
            !styleChanged && dictHash == lastRedactionHighlightsHash
            && redactionHighlightAppliedThrough > 0
            && redactionHighlightAppliedThrough <= storage.length

        let applied: [AppliedRedactionRange]
        if canIncrement {
            let delta = RedactionHighlighter.applyIncremental(
                on: storage,
                appliedThrough: redactionHighlightAppliedThrough,
                highlights: redactionHighlights,
                accentColor: accent,
                a11yLabelBuilder: { highlight in
                    Self.accessibilityLabel(for: highlight)
                }
            )
            applied = appliedHighlightRanges + delta
        } else {
            applied = RedactionHighlighter.apply(
                on: storage,
                highlights: redactionHighlights,
                accentColor: accent,
                a11yLabelBuilder: { highlight in
                    Self.accessibilityLabel(for: highlight)
                }
            )
        }
        appliedHighlightRanges = applied
        redactionHighlightAppliedThrough = storage.length
        lastRedactionHighlightsHash = dictHash

        if hoverController == nil {
            hoverController = RedactionHoverController()
        }
        hoverController?.attach(to: tv, theme: highlightTheme, ranges: applied)
    }

    /// Cheap hash so we can detect a change in the highlight dict
    /// across two calls. We can't use `Dictionary.hashValue` because
    /// it isn't stable across launches (Foundation seeds it), but
    /// any process-stable hash is fine here — we only compare two
    /// values inside one view's lifetime.
    private func highlightsFingerprint(_ dict: [String: RedactionHighlight]) -> Int {
        var hasher = Hasher()
        hasher.combine(dict.count)
        for key in dict.keys.sorted() {
            hasher.combine(key)
            if let value = dict[key] {
                hasher.combine(value.placeholderToken)
                hasher.combine(value.direction.rawValue)
            }
        }
        return hasher.finalize()
    }

    /// Drop the incremental cursor so the next
    /// `applyRedactionHighlightsIfNeeded` re-scans the whole
    /// storage. Call this whenever the storage is mutated NOT by
    /// append (block re-layout, full replace).
    private func resetIncrementalHighlightCursor() {
        redactionHighlightAppliedThrough = 0
        appliedHighlightRanges = []
        // The storage was swapped wholesale — previously painted search
        // ranges point into the old string, so removing them from the new
        // one could strip a background the renderer owns. The fresh string
        // carries no search backgrounds; just forget the stale ranges.
        appliedSearchRanges = []
    }

    /// Localized a11y label for VoiceOver. Outbound: "Redacted before
    /// sending. Sent to cloud as [TOKEN]". Inbound: "Restored from
    /// [TOKEN]". Falls back to the placeholder token when the
    /// xcstrings catalog is missing.
    private static func accessibilityLabel(for highlight: RedactionHighlight) -> String {
        let key: String
        switch highlight.direction {
        case .outbound: key = "privacy.highlight.a11y.outbound"
        case .inbound: key = "privacy.highlight.a11y.inbound"
        case .preview: key = "privacy.highlight.a11y.preview"
        }
        let format = String(localized: String.LocalizationValue(key), bundle: .module)
        if format == key { return highlight.placeholderToken }
        return String(format: format, highlight.placeholderToken)
    }

    func configure(
        text: String,
        width: CGFloat,
        theme: any ThemeProtocol,
        cacheKey: String?,
        isStreaming: Bool,
        reflowParagraphs: Bool = false
    ) {
        let theme = RichTextInspectionStyle.scope(theme)
        lastThemeForLayout = theme
        ChatPerfTrace.shared.count("markdown.configure.called")
        let themeFingerprint = theme.renderFingerprint
        let textChanged = text != lastText || reflowParagraphs != lastReflowParagraphs
        let widthChanged = abs(width - lastWidth) > 0.5
        let themeChanged = themeFingerprint != lastThemeFingerprint
        let streamingChanged = isStreaming != lastIsStreaming

        // must re-run layout when streaming ends even if text matches the last delta — otherwise
        // configure() returns early, measuredHeight/onHeightChanged never fire, height cache is
        // empty, and the table falls back to NativeCellHeightEstimator (too small).
        guard textChanged || widthChanged || themeChanged || streamingChanged || joinsChanged else {
            ChatPerfTrace.shared.count("markdown.configure.noOp")
            return
        }
        joinsChanged = false
        ChatPerfTrace.shared.count("markdown.configure.applied")

        // Fonts live in the attributed-string attributes, and the incremental
        // text-storage path diffs blocks only — it would no-op on a theme-only
        // change (e.g. font zoom). Drop the block memo so the apply path takes
        // the full rebuild branch and re-derives every attribute.
        if themeChanged { lastBlocks = [] }

        invalidateHeightMemo()
        // A new width or theme reflows every line, so the width `layout()`
        // last measured at no longer counts. A text-only change keeps it:
        // `configure` measures the new text itself, and re-measuring from
        // `layout()` on every streamed token doubles the TextKit work.
        // Recycling resets it in `resetForReuse`.
        if widthChanged || themeChanged { lastLayoutWidthForHeight = -1 }
        lastWidth = width
        lastThemeFingerprint = themeFingerprint
        lastIsStreaming = isStreaming
        lastReflowParagraphs = reflowParagraphs

        // Each streamed delta re-parses only the blocks after the last finished
        // one, and skips the parse cache, whose key hashes the whole text.
        guard !(isStreaming && textChanged && !reflowParagraphs) else {
            applySegments(
                groupBlocksIntoSegments(streamingParser.parse(text), space: theme.space),
                cacheKey: cacheKey,
                textChanged: true,
                widthChanged: false,
                width: width,
                theme: theme,
                isStreaming: isStreaming
            )
            lastText = text
            return
        }
        if !isStreaming { streamingParser.reset() }

        // hide raw inline delimiters that haven't received their closer yet
        let parseInput = StreamingMarkdownBalancer.balance(text)

        // Chat preserves authored newlines. Static documents reflow source
        // wraps, so they must not read or populate the chat parse cache.
        if !reflowParagraphs, let cached = ThreadCache.shared.markdown(for: parseInput) {
            applySegments(
                cached.segments,
                cacheKey: cacheKey,
                textChanged: textChanged || themeChanged,
                widthChanged: widthChanged,
                width: width,
                theme: theme,
                isStreaming: isStreaming
            )
            lastText = text
            return
        }

        let blocks = ChatPerfTrace.shared.time("markdown.parse") {
            reflowParagraphs ? parseDocumentBlocks(parseInput) : parseBlocks(parseInput)
        }
        let segs = groupBlocksIntoSegments(blocks, space: theme.space)
        if !reflowParagraphs {
            ThreadCache.shared.setMarkdown(blocks: blocks, segments: segs, for: parseInput)
        }
        applySegments(
            segs,
            cacheKey: cacheKey,
            textChanged: true,
            widthChanged: false,
            width: width,
            theme: theme,
            isStreaming: isStreaming
        )
        lastText = text
    }

    // MARK: Configure (pre-parsed blocks entry point, used by applyMixedSegments)

    func configureWithBlocks(
        _ blocks: [SelectableTextBlock],
        width: CGFloat,
        theme: any ThemeProtocol,
        cacheKey: String?,
        isStreaming: Bool = false
    ) {
        let theme = RichTextInspectionStyle.scope(theme)
        lastThemeForLayout = theme
        let themeFingerprint = theme.renderFingerprint
        let textChanged = blocks != lastBlocks
        let widthChanged = abs(width - lastWidth) > 0.5
        let themeChanged = themeFingerprint != lastThemeFingerprint
        // A demoted text segment (was the last/streaming segment, now followed
        // by newer text after a code block) keeps the same blocks but flips to
        // `isStreaming: false`. Without tracking this we'd early-return and skip
        // the `exitStreamingMode()` below, leaving its cursor + idle timer alive
        // — the "two blinking cursors at once" bug.
        let streamingChanged = isStreaming != lastIsStreaming

        guard textChanged || widthChanged || themeChanged || streamingChanged || joinsChanged else { return }
        joinsChanged = false

        // Same as configure(): a theme-only change must not take the
        // incremental path, whose block diff would no-op and keep stale fonts.
        if themeChanged { lastBlocks = [] }

        invalidateHeightMemo()
        if widthChanged || themeChanged { lastLayoutWidthForHeight = -1 }
        lastWidth = width
        lastThemeFingerprint = themeFingerprint
        lastIsStreaming = isStreaming

        removeSegmentViews()
        let tv = ensureTextView(width: width, theme: theme)

        updateTextViewColors(tv, theme: theme)

        let restyle = !isStreaming && coordinator.settledParagraph != nil
        if textChanged || widthChanged || themeChanged || restyle {
            coordinator.cacheKey = cacheKey
            let stv = SelectableTextView(blocks: blocks, baseWidth: width, theme: theme)
            let incrementalPath = !widthChanged && !lastBlocks.isEmpty
            if incrementalPath {
                stv.updateTextStorageIncrementally(
                    textView: tv,
                    oldBlocks: restyle ? [] : lastBlocks,
                    newBlocks: blocks,
                    coordinator: coordinator
                )
            } else {
                tv.textStorage?.setAttributedString(stv.buildAttributedString(coordinator: coordinator))
                resetIncrementalHighlightCursor()
            }
            lastBlocks = blocks
            updateFader(textView: tv, isStreaming: isStreaming, incrementalPath: incrementalPath)
            // incremental path sets a bounded tail rect internally. only the
            // full rebuild path needs to mark the whole view dirty
            if !incrementalPath {
                tv.needsDisplay = true
            }
            applyRedactionHighlightsIfNeeded(theme: theme)
            applySearchHighlightsIfNeeded(theme: theme)
            if isStreaming && textChanged {
                notifyTextReveal()
            }
        }

        // nested NativeMarkdownView (text segment inside mixed content) must update heightConstraint
        // or the default 100pt sticks and following segments overlap the text.
        _ = measuredHeight(for: width)
        if isStreaming {
            enterStreamingMode(theme: theme)
        } else {
            exitStreamingMode()
        }
        onHeightChanged?()
    }

    // MARK: Height

    /// Width for `NSLayoutManager` measurement — use the *narrowest* positive candidate so we never
    /// underestimate line count (stale configure width alone can be wider than laid-out bounds → too-short height).
    private func measurementContentWidth(fallbackWidth: CGFloat) -> CGFloat {
        var candidates: [CGFloat] = []
        if bounds.width > 0.5 { candidates.append(bounds.width) }
        if let tv = textView, tv.bounds.width > 0.5 { candidates.append(tv.bounds.width) }
        if fallbackWidth > 0.5 { candidates.append(fallbackWidth) }
        guard !candidates.isEmpty else { return max(fallbackWidth, 1) }
        return candidates.min() ?? max(fallbackWidth, 1)
    }

    /// Memoized result of the last full measurement pass. `measuredHeight` is
    /// re-entered many times per table update (row height query, cell
    /// configure, child height callbacks, post-layout re-measure) and each
    /// pass runs `ensureLayout` over every text container in the subtree —
    /// on long code-heavy replies that repeated TextKit work is the dominant
    /// main-thread cost and can trip the app-hang watchdog. The memo is
    /// invalidated on every content mutation and child height notification,
    /// and keyed on both the requested width and the effective measurement
    /// width (bounds can change without the requested width changing).
    private var heightMemo: (paramWidth: CGFloat, contentWidth: CGFloat, height: CGFloat)?

    private func invalidateHeightMemo() {
        heightMemo = nil
    }

    func measuredHeight(for width: CGFloat) -> CGFloat {
        if measurementDepth > 0 {
            return heightConstraint?.constant ?? 20
        }
        measurementDepth += 1
        defer { measurementDepth -= 1 }

        let contentWidth = measurementContentWidth(fallbackWidth: width)
        if let memo = heightMemo,
            abs(memo.paramWidth - width) <= 0.5,
            abs(memo.contentWidth - contentWidth) <= 0.5
        {
            return memo.height
        }

        if let tv = textView {
            // widthTracksTextView syncs the container to the text view; before first layout, bounds can
            // be 0 and usedRect height is far too small (clipped text). For measurement only, apply an
            // explicit width (laid-out bounds when available, else configure width). do not call
            // layoutSubtreeIfNeeded() — it can re-enter during subview enumeration (tool row tap).
            guard let lm = tv.layoutManager, let tc = tv.textContainer else { return 0 }
            let measureW = measurementContentWidth(fallbackWidth: width)
            // Resizing the container invalidates layout for all of its text,
            // so a streamed append would lay out the whole message again.
            // Leave it alone when the size already matches; `ensureLayout`
            // then only lays out the edited tail.
            let target = NSSize(width: measureW, height: CGFloat.greatestFiniteMagnitude)
            let resize = tc.containerSize != target
            let wasTracking = tc.widthTracksTextView
            if resize {
                tc.widthTracksTextView = false
                tc.containerSize = target
            }
            defer { if resize { tc.widthTracksTextView = wasTracking } }
            lm.ensureLayout(for: tc)
            // A padded bubble already provides glyph clearance; do not add
            // another top/bottom inset or trailing height allowance inside it.
            let h = ceil(lm.usedRect(for: tc).height) + topPadding + bottomPadding
            heightConstraint?.constant = max(h, 8)  // ensure minimum height
            invalidateIntrinsicContentSize()
            heightMemo = (paramWidth: width, contentWidth: contentWidth, height: max(h, 8))
            return max(h, 8)
        }

        // multi segment: match applyMixedSegments — 4pt top, then each segment's spacingBefore + height.
        var totalH: CGFloat = topPadding
        for (segmentIndex, seg) in lastMixedSegments.enumerated() {
            guard let entry = segmentViews.first(where: { $0.key == seg.id }) else { continue }
            if segmentIndex > 0 { totalH += RichTextInspectionStyle.spacing(before: seg, theme: lastThemeForLayout ?? CustomizableTheme.light()) }
            totalH += measureMixedSegmentHeight(entry.view, key: entry.key, width: width)
        }
        totalH += bottomPadding / 2
        totalH = max(totalH, 20)

        heightConstraint?.constant = totalH
        invalidateIntrinsicContentSize()
        heightMemo = (paramWidth: width, contentWidth: contentWidth, height: totalH)
        return totalH
    }

    private func measureMixedSegmentHeight(_ view: NSView, key: String, width: CGFloat) -> CGFloat {
        if let nmv = view as? NativeMarkdownView {
            return nmv.measuredHeight(for: width)
        }
        if let cb = view as? NativeCodeBlockView {
            return cb.measureHeightForOuterWidth(width)
        }
        if let tb = view as? NativeMarkdownTableView {
            return tb.measuredHeight()
        }
        if let formulaView = view as? MathFormulaImageView {
            let imageSize = formulaView.image?.size ?? .zero
            let availableWidth = max(width, 1)
            let scale = imageSize.width > availableWidth ? availableWidth / imageSize.width : 1
            let h = imageSize.height * scale
            if h.isFinite, h > 0 { return ceil(h) }
            return 32
        }
        if view is NSImageView {
            return imageHeight(forSegmentId: key, width: width)
        }
        if let field = view as? NSTextField {
            if width > 0.5 {
                field.preferredMaxLayoutWidth = width
            }
            let h = field.attributedStringValue.boundingRect(
                with: NSSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]
            ).height
            if h.isFinite, h > 0 { return ceil(h) + 4 }
            let ic = field.intrinsicContentSize.height
            if ic > 0 && ic != NSView.noIntrinsicMetric { return ic }
            return 24
        }
        let ic = view.intrinsicContentSize.height
        if ic > 0 && ic != NSView.noIntrinsicMetric { return ic }
        return max(view.bounds.height, 0)
    }

    // MARK: - Private: Unified Segment Dispatch

    private func applySegments(
        _ segments: [ContentSegment],
        cacheKey: String?,
        textChanged: Bool,
        widthChanged: Bool,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool
    ) {
        // Traced: this runs per streaming tick and is the entry point of the
        // markdown streaming app-hang cluster.
        ChatPerfTrace.shared.time("markdown.applySegments") {
            applySegmentsImpl(
                segments,
                cacheKey: cacheKey,
                textChanged: textChanged,
                widthChanged: widthChanged,
                width: width,
                theme: theme,
                isStreaming: isStreaming
            )
        }
    }

    private func applySegmentsImpl(
        _ segments: [ContentSegment],
        cacheKey: String?,
        textChanged: Bool,
        widthChanged: Bool,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool
    ) {
        let isPureText = segments.allSatisfy {
            if case .textGroup = $0.kind { return true }; return false
        }

        if isPureText {
            // collect all text blocks from every text-group segment
            var allBlocks: [SelectableTextBlock] = []
            for seg in segments {
                if case .textGroup(let blocks) = seg.kind { allBlocks.append(contentsOf: blocks) }
            }
            applyPureTextBlocks(
                allBlocks,
                cacheKey: cacheKey,
                textChanged: textChanged,
                widthChanged: widthChanged,
                width: width,
                theme: theme,
                isStreaming: isStreaming
            )
        } else {
            applyMixedSegments(segments, cacheKey: cacheKey, width: width, theme: theme, isStreaming: isStreaming)
        }
    }

    // MARK: - Private: Pure Text Path

    private func applyPureTextBlocks(
        _ blocks: [SelectableTextBlock],
        cacheKey: String?,
        textChanged: Bool,
        widthChanged: Bool,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool
    ) {
        // Traced separately from the enclosing `markdown.applySegments`
        // window so the report splits the pure-text path out of the
        // segment total.
        ChatPerfTrace.shared.time("markdown.applyPureTextBlocks") {
            applyPureTextBlocksImpl(
                blocks,
                cacheKey: cacheKey,
                textChanged: textChanged,
                widthChanged: widthChanged,
                width: width,
                theme: theme,
                isStreaming: isStreaming
            )
        }
    }

    private func applyPureTextBlocksImpl(
        _ blocks: [SelectableTextBlock],
        cacheKey: String?,
        textChanged: Bool,
        widthChanged: Bool,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool
    ) {
        invalidateHeightMemo()
        removeSegmentViews()

        let tv = ensureTextView(width: width, theme: theme)

        updateTextViewColors(tv, theme: theme)

        // A long paragraph was styled a stretch at a time; once finished it is
        // read again whole.
        let restyle = !isStreaming && coordinator.settledParagraph != nil
        if textChanged || widthChanged || restyle {
            coordinator.cacheKey = cacheKey
            let stv = SelectableTextView(blocks: blocks, baseWidth: width, theme: theme)
            let incrementalPath = !widthChanged && !lastBlocks.isEmpty
            if incrementalPath {
                stv.updateTextStorageIncrementally(
                    textView: tv,
                    oldBlocks: restyle ? [] : lastBlocks,
                    newBlocks: blocks,
                    coordinator: coordinator
                )
            } else {
                tv.textStorage?.setAttributedString(stv.buildAttributedString(coordinator: coordinator))
                resetIncrementalHighlightCursor()
            }
            lastBlocks = blocks
            updateFader(textView: tv, isStreaming: isStreaming, incrementalPath: incrementalPath)
            if !incrementalPath {
                tv.needsDisplay = true
            }
            applyRedactionHighlightsIfNeeded(theme: theme)
            applySearchHighlightsIfNeeded(theme: theme)
            if isStreaming && textChanged {
                notifyTextReveal()
            }
        }

        // must update heightConstraint — init leaves 100pt; otherwise user bubbles stay artificially tall
        _ = measuredHeight(for: width)
        if isStreaming {
            enterStreamingMode(theme: theme)
        } else {
            exitStreamingMode()
        }
        onHeightChanged?()
    }

    /// Drives the streaming fade. Called after every textStorage edit on the
    /// pure-text path and the mixed-segment text path.
    private func updateFader(textView: SelectableNSTextView, isStreaming: Bool, incrementalPath: Bool) {
        if !isStreaming, !(incrementalPath && fader.isAnimating) {
            fader.snap()
            return
        }
        if incrementalPath {
            // Real append: animate the diff. The last words of a reply that
            // just ended finish their fade the same way.
            fader.recordAppend(textView: textView)
        } else {
            // Full rebuild (first paint, width change, theme change)
            fader.begin(textView: textView)
        }
    }

    // MARK: - Private: Mixed Segment Path

    private func applyMixedSegments(
        _ segments: [ContentSegment],
        cacheKey: String?,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool
    ) {
        invalidateHeightMemo()
        removeTextView()
        lastMixedSegments = segments
        catalogAssignmentTarget(["textBlockGap", "codeBlockGap", "imageGap", "mathGap", "tableGap"].map { RichTextInspectionStyle.key + "elements.layout." + $0 }, name: "Rich text content blocks", theme: theme)

        let requiredKeys = segments.map { $0.id }
        // remove stale segment views
        segmentViews = segmentViews.filter { entry in
            if requiredKeys.contains(entry.key) { return true }
            cancelImageLoadTask(forSegmentId: entry.key)
            imageHeightConstraints.removeValue(forKey: entry.key)
            imageAspectRatios.removeValue(forKey: entry.key)
            if let constraint = mathHeightConstraints.removeValue(forKey: entry.key) {
                constraint.isActive = false
            }
            entry.view.removeFromSuperview()
            return false
        }

        // When the segment structure (ids, order, spacing) matches what's already
        // installed and every segment view survived the stale sweep, the vertical
        // chain is correct as-is — only segment *content* changed. Skipping the
        // teardown/re-pin keeps streaming ticks from churning the window's layout
        // engine (the AutoLayout solve is the dominant main-thread cost while a
        // long code-heavy reply streams).
        let layoutSignature = segments.map { "\($0.id)|\(RichTextInspectionStyle.spacing(before: $0, theme: theme))" }
        let structureUnchanged =
            layoutSignature == installedSegmentLayoutSignature
            && segmentViews.map { $0.key } == requiredKeys

        if !structureUnchanged {
            // this prevents conflicts as segments move or get pinned/unpinned from bottom.
            let subviewPointers = Set(subviews.map { Unmanaged.passUnretained($0).toOpaque() })
            let verticalConstraints = constraints.filter { c in
                if c.firstAttribute == .top || c.firstAttribute == .bottom {
                    if let first = c.firstItem as? NSView,
                        subviewPointers.contains(Unmanaged.passUnretained(first).toOpaque())
                    {
                        return true
                    }
                }
                return false
            }
            removeConstraints(verticalConstraints)
        }
        installedSegmentLayoutSignature = layoutSignature

        var prevAnchor: NSLayoutYAxisAnchor = topAnchor
        var prevOffset: CGFloat = topPadding

        // The streaming cursor is a text-view overlay, so it can only live on a
        // `.textGroup` segment — and only on the *trailing* one. If the document
        // currently ends in a non-text segment (a code block / table / image /
        // math that is still streaming), the preceding text is already settled;
        // parking the cursor there would put it ahead of the segment that's
        // actually growing. In that case no text segment blinks.
        let lastTextSegmentId: String? = {
            guard case .textGroup = segments.last?.kind else { return nil }
            return segments.last?.id
        }()

        for seg in segments {
            let existingEntry = segmentViews.first(where: { $0.key == seg.id })
            let isNewSegment = existingEntry == nil
            let segView: NSView

            // The child views fire onHeightChanged synchronously from inside
            // configure, which re-enters measuredHeight on this view. The
            // segment must already be registered in `segmentViews` at that
            // point or the mixed-branch measurement skips it, computes a
            // near-zero total, and (via the height memo) freezes the row at
            // that bogus height. So every creation branch below appends to
            // `segmentViews` BEFORE its configure call runs.
            func register(_ view: NSView) {
                segmentViews.append((view: view, key: seg.id))
            }

            switch seg.kind {
            case .textGroup(let blocks):
                // use configureWithBlocks — passes exact blocks, no re-parsing
                let mv: NativeMarkdownView
                if let existing = existingEntry?.view as? NativeMarkdownView {
                    mv = existing
                } else {
                    mv = NativeMarkdownView()
                    mv.translatesAutoresizingMaskIntoConstraints = false
                    addSubview(mv)
                    register(mv)
                }
                mv.includesVerticalPadding = includesVerticalPadding
                mv.selectionBackdropColor = selectionBackdropColor
                mv.setJoins(
                    previous: joinsPrevious && seg.id == segments.first?.id,
                    next: joinsNext && seg.id == segments.last?.id)
                mv.linkContextProvider = linkContextProvider
                mv.onHeightChanged = { [weak self] in
                    self?.invalidateHeightMemo()
                    self?.onHeightChanged?()
                }
                let segIsStreaming = isStreaming && (seg.id == lastTextSegmentId)
                mv.configureWithBlocks(
                    blocks,
                    width: width,
                    theme: theme,
                    cacheKey: cacheKey,
                    isStreaming: segIsStreaming
                )
                segView = mv

            case .codeBlock(let code, let language):
                let cv: NativeCodeBlockView
                if let existing = existingEntry?.view as? NativeCodeBlockView {
                    cv = existing
                } else {
                    cv = NativeCodeBlockView()
                    cv.translatesAutoresizingMaskIntoConstraints = false
                    addSubview(cv)
                    register(cv)
                }
                cv.linkContextProvider = linkContextProvider
                cv.onHeightChanged = { [weak self] in
                    self?.invalidateHeightMemo()
                    self?.onHeightChanged?()
                }
                // A trailing code segment while streaming is an open fence
                // still growing — skip per-delta highlighting and show the
                // blinking cursor inside the code card.
                let segIsStreamingCode = isStreaming && seg.id == segments.last?.id
                cv.configure(
                    code: code,
                    language: language,
                    width: width,
                    theme: RichTextInspectionStyle.parent(theme),
                    isStreaming: segIsStreamingCode
                )
                segView = cv

            case .image(let urlString, _):
                let iv: NSImageView
                if let existing = existingEntry?.view as? NSImageView {
                    iv = existing
                } else {
                    let segImageView = MarkdownSegmentImageView()
                    segImageView.onPreview = { [weak self] img in self?.onImagePreview?(img) }
                    iv = segImageView
                    iv.translatesAutoresizingMaskIntoConstraints = false
                    iv.imageScaling = .scaleProportionallyUpOrDown
                    iv.imageAlignment = .alignLeft
                    iv.wantsLayer = true
                    iv.layer?.masksToBounds = true
                    // Don't let the image's intrinsic size fight the pinned
                    // width/height constraints (a 1500px banner must not blow
                    // out the layout).
                    iv.setContentHuggingPriority(.defaultLow, for: .horizontal)
                    iv.setContentHuggingPriority(.defaultLow, for: .vertical)
                    iv.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    iv.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
                    let hc = iv.heightAnchor.constraint(
                        equalToConstant: Self.imagePlaceholderHeight
                    )
                    hc.isActive = true
                    imageHeightConstraints[seg.id] = hc
                    addSubview(iv)
                    register(iv)
                }
                // A theme/assignment edit reuses the image segment. Refresh its
                // corner treatment as well as newly created image views.
                iv.layer?.cornerRadius = theme.radius.small
                (iv as? MarkdownSegmentImageView)?.setImageCornerRadius(theme.radius.small)
                applyImageHeight(segmentId: seg.id, width: width)
                scheduleImageLoad(segmentId: seg.id, urlString: urlString, imageView: iv)
                segView = iv

            case .math(let latex):
                let formulaView: MathFormulaImageView
                if let existing = existingEntry?.view as? MathFormulaImageView {
                    formulaView = existing
                } else {
                    formulaView = MathFormulaImageView()
                    formulaView.translatesAutoresizingMaskIntoConstraints = false
                    formulaView.imageScaling = .scaleProportionallyDown
                    formulaView.imageAlignment = .alignCenter
                    addSubview(formulaView)
                    register(formulaView)
                }
                let formulaImage = LaTeXRenderer.shared.renderToImage(
                    latex: latex,
                    fontSize: theme.pointSize(.heading),
                    textColor: NSColor(theme.text.primary),
                    labelMode: .display,
                    textAlignment: .center
                )
                formulaView.image = formulaImage
                let imageSize = formulaView.image?.size ?? .zero
                let availableWidth = max(width, 1)
                let scale = imageSize.width > availableWidth ? availableWidth / imageSize.width : 1
                let formulaHeight = imageSize.height * scale
                if formulaHeight.isFinite, formulaHeight > 0 {
                    let constraint = mathHeightConstraints[seg.id] ?? formulaView.heightAnchor.constraint(equalToConstant: 0)
                    constraint.constant = ceil(formulaHeight)
                    if !constraint.isActive {
                        constraint.isActive = true
                    }
                    mathHeightConstraints[seg.id] = constraint
                } else if let constraint = mathHeightConstraints.removeValue(forKey: seg.id) {
                    constraint.isActive = false
                }
                segView = formulaView

            case .table(let headers, let rows):
                let tv: NativeMarkdownTableView
                if let existing = existingEntry?.view as? NativeMarkdownTableView {
                    tv = existing
                } else {
                    tv = NativeMarkdownTableView()
                    addSubview(tv)
                    register(tv)
                }
                tv.linkContextProvider = linkContextProvider
                tv.onHeightChanged = { [weak self] in
                    self?.invalidateHeightMemo()
                    self?.onHeightChanged?()
                }
                tv.configure(headers: headers, rows: rows, width: width, theme: theme)
                segView = tv
            }

            // Horizontal pins are created once, when the segment view first joins
            // the hierarchy. The teardown above only strips the vertical chain, so
            // re-activating leading/trailing here on every pass would pile duplicate
            // constraints into the window's layout engine on each streaming tick,
            // progressively slowing every subsequent layout solve to a crawl.
            if isNewSegment {
                NSLayoutConstraint.activate([
                    segView.leadingAnchor.constraint(equalTo: leadingAnchor),
                    segView.trailingAnchor.constraint(equalTo: trailingAnchor),
                ])
            }
            if !structureUnchanged {
                let spacing = seg.id == segments.first?.id ? 0 : RichTextInspectionStyle.spacing(before: seg, theme: theme)
                NSLayoutConstraint.activate([
                    segView.topAnchor.constraint(equalTo: prevAnchor, constant: prevOffset + spacing)
                ])
            }

            prevAnchor = segView.bottomAnchor
            prevOffset = 0
        }
        // Final measurement must be authoritative: mid-loop child callbacks can
        // have memoized a partial total, so drop the memo before measuring.
        invalidateHeightMemo()
        _ = measuredHeight(for: width)
        onHeightChanged?()
    }

    // MARK: - Private: Text View

    private func ensureTextView(width: CGFloat, theme: any ThemeProtocol) -> SelectableNSTextView {
        if let tv = textView { return tv }

        // TextKit 1 from birth — avoids the lazy TextKit 2 → 1 downgrade on
        // first `.layoutManager` access (see EditableTextView.makeNSView).
        let tv = SelectableNSTextView(usingTextLayoutManager: false)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        // disable idle-time text features (spell/grammar/link/data/substitution).
        // These run against textStorage on every edit which is pure overhead for read-only
        // streaming model output
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        // fixed container width + stale configure() width makes lines wrap too wide vs visible bounds
        tv.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 0
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.linkContextProvider = linkContextProvider

        updateTextViewColors(tv, theme: theme)

        addSubview(tv)
        let top = tv.topAnchor.constraint(equalTo: topAnchor, constant: topPadding)
        let bottom = tv.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -bottomPadding / 2)
        NSLayoutConstraint.activate([
            tv.leadingAnchor.constraint(equalTo: leadingAnchor),
            tv.trailingAnchor.constraint(equalTo: trailingAnchor),
            top,
            bottom,
        ])
        textTopConstraint = top
        textBottomConstraint = bottom

        self.textView = tv
        return tv
    }

    private func updateTextViewColors(_ tv: SelectableNSTextView, theme: any ThemeProtocol) {
        // `-[NSTextView setEditable:]` invalidates state even when the value
        // is unchanged, and this runs per block on every streaming apply —
        // only touch the properties when they actually differ.
        if tv.isEditable { tv.isEditable = false }
        if !tv.isSelectable { tv.isSelectable = true }
        tv.selectedTextAttributes = [
            .backgroundColor: Self.resolvedSelectionBackground(theme: theme, backdrop: selectionBackdropColor),
            .foregroundColor: NSColor(theme.selection.foreground),
        ]
        tv.insertionPointColor = NSColor(theme.cursor)
        tv.linkTextAttributes = [
            .foregroundColor: NSColor(theme.text.link),
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand,
        ]
        tv.accentColor = NSColor(theme.text.link)
        tv.blockquoteBarColor = NSColor(theme.border.strong)
        tv.secondaryBackgroundColor = NSColor(theme.surface.subtle)
        RichTextInspectionStyle.prepare(tv, theme: theme)
    }

    /// Resolves the text-selection background color so it remains visibly
    /// distinct against `backdrop` (e.g. a user message bubble whose surface
    /// color matches `theme.selection.background` in Light mode).
    static func resolvedSelectionBackground(
        theme: any ThemeProtocol,
        backdrop: NSColor?
    ) -> NSColor {
        let preferred = NSColor(theme.selection.background)
        guard let backdrop else { return preferred }
        if selectionContrasts(preferred, against: backdrop) {
            return preferred
        }
        let fallback = NSColor(theme.surface.pressed)
        if selectionContrasts(fallback, against: backdrop) {
            return fallback
        }
        return NSColor(theme.border.default)
    }

    private static func selectionContrasts(_ fill: NSColor, against surface: NSColor) -> Bool {
        guard let fillRGB = themeRGB(fill), let surfaceRGB = themeRGB(surface) else {
            return true
        }
        let composited = fillRGB.a < 1 ? ThemeColorMath.over(fillRGB, surfaceRGB) : fillRGB
        return ThemeColorMath.contrast(composited, surfaceRGB) >= 1.15
    }

    private static func themeRGB(_ color: NSColor) -> ThemeRGB? {
        guard let srgb = color.usingColorSpace(.sRGB) else { return nil }
        return ThemeRGB(
            r: Double(srgb.redComponent),
            g: Double(srgb.greenComponent),
            b: Double(srgb.blueComponent),
            a: Double(srgb.alphaComponent)
        )
    }

    private func scheduleBackgroundParse(text: String) {
        parseTask?.cancel()
        let space = (lastThemeForLayout ?? ThemeManager.shared.currentTheme).space
        parseTask = Task {
            let (blocks, segs) = await Task.detached(priority: .userInitiated) {
                let b = parseBlocks(text)
                return (b, groupBlocksIntoSegments(b, space: space))
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                ThreadCache.shared.setMarkdown(blocks: blocks, segments: segs, for: text)
            }
        }
    }

    // MARK: - Cleanup

    /// Deterministic teardown for the owning cell's `removeAllContentViews`.
    /// AppKit recycles message cells aggressively and a `NativeMarkdownView`
    /// can linger in an autorelease pool after `removeFromSuperview`, so
    /// relying on dealloc to detach the redaction hover controller (and
    /// clear the text view's `.mouseMoved` tracking flag) is too late —
    /// exactly the teardown window where the launch SIGABRT was observed.
    /// Calling this before dropping the view releases the hover area +
    /// closures synchronously.
    func tearDownForReuse() {
        removeTextView()
    }

    private func removeTextView() {
        fader.reset()
        hoverController?.detach()
        hoverController = nil
        appliedHighlightRanges = []
        redactionHighlightAppliedThrough = 0
        lastRedactionHighlightsHash = 0
        textView?.removeFromSuperview()
        textView = nil
        // Tear down the streaming cursor + idle timer if they were
        // attached to this textView. Re-arms cleanly if streaming resumes
        // (mixed-segment ↔ pure-text transitions).
        exitStreamingMode()
        lastBlocks = []
        lastLayoutWidthForHeight = -1
    }

    private func removeSegmentViews() {
        cancelAllImageLoadTasks()
        for entry in segmentViews { entry.view.removeFromSuperview() }
        segmentViews = []
        lastMixedSegments = []
        installedSegmentLayoutSignature = []
        imageHeightConstraints.removeAll()
        imageAspectRatios.removeAll()
        for constraint in mathHeightConstraints.values {
            constraint.isActive = false
        }
        mathHeightConstraints.removeAll()
    }

    private func cancelAllImageLoadTasks() {
        for (_, (_, t)) in imageLoadTasks { t.cancel() }
        imageLoadTasks.removeAll()
    }

    private func cancelImageLoadTask(forSegmentId id: String) {
        if let (_, t) = imageLoadTasks[id] { t.cancel() }
        imageLoadTasks[id] = nil
    }

    /// loads image data off the main thread; ignores stale completions when URL or layout changes
    private func scheduleImageLoad(segmentId: String, urlString: String, imageView: NSImageView) {
        cancelImageLoadTask(forSegmentId: segmentId)
        let isDataImageURI = urlString.hasPrefix("data:image/")
        let parsedURL = isDataImageURI ? nil : URL(string: urlString)
        guard isDataImageURI || parsedURL != nil else {
            imageView.image = nil
            return
        }

        let token = UUID()
        let task = Task { [weak self, weak imageView] in
            let data: Data?
            if isDataImageURI {
                let raw = urlString
                data = await Task.detached(priority: .userInitiated) {
                    guard let commaIndex = raw.firstIndex(of: ",") else { return nil }
                    let base64 = String(raw[raw.index(after: commaIndex)...])
                    return Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
                }.value
            } else if let url = parsedURL, url.isFileURL {
                let fileURL = url
                data = try? await Task.detached(priority: .userInitiated) {
                    try Data(contentsOf: fileURL)
                }.value
            } else if let url = parsedURL {
                do {
                    let (d, _) = try await Self.makeRemoteImageSession().data(from: url)
                    data = d
                } catch {
                    data = nil
                }
            } else {
                data = nil
            }
            guard !Task.isCancelled else { return }
            guard let data, let img = NSImage(data: data) else {
                await MainActor.run {
                    guard let self, let imageView else { return }
                    guard self.imageLoadTasks[segmentId]?.0 == token else { return }
                    guard self.segmentViews.contains(where: { $0.key == segmentId && $0.view === imageView }) else {
                        return
                    }
                    imageView.image = nil
                    self.imageLoadTasks.removeValue(forKey: segmentId)
                }
                return
            }
            await MainActor.run {
                guard let self, let imageView else { return }
                guard self.imageLoadTasks[segmentId]?.0 == token else { return }
                guard self.segmentViews.contains(where: { $0.key == segmentId && $0.view === imageView }) else {
                    return
                }
                imageView.image = img
                self.imageLoadTasks.removeValue(forKey: segmentId)
                let size = img.size
                if size.width > 0, size.height > 0 {
                    self.imageAspectRatios[segmentId] = size.width / size.height
                }
                self.applyImageHeight(segmentId: segmentId, width: self.lastWidth)
                self.invalidateHeightMemo()
                self.onHeightChanged?()
            }
        }
        imageLoadTasks[segmentId] = (token, task)
    }

    /// Height an image segment should occupy at `width`: the aspect-correct
    /// height once the image has loaded (capped), otherwise a placeholder.
    private func imageHeight(forSegmentId id: String, width: CGFloat) -> CGFloat {
        guard let aspect = imageAspectRatios[id], aspect > 0, width > 0.5 else {
            return Self.imagePlaceholderHeight
        }
        return min(Self.imageMaxHeight, max(1, width / aspect))
    }

    /// Sync an image segment's height constraint to `imageHeight(...)` and
    /// reposition its overlaid download button to the displayed image's right
    /// edge (the view is full-width while the image is left-aligned and scaled).
    private func applyImageHeight(segmentId: String, width: CGFloat) {
        guard let constraint = imageHeightConstraints[segmentId] else { return }
        let target = imageHeight(forSegmentId: segmentId, width: width)
        if abs(constraint.constant - target) > 0.5 {
            constraint.constant = target
        }
        if let view = segmentViews.first(where: { $0.key == segmentId })?.view
            as? MarkdownSegmentImageView
        {
            let displayedWidth: CGFloat
            if let aspect = imageAspectRatios[segmentId], aspect > 0 {
                displayedWidth = min(width, target * aspect)
            } else {
                displayedWidth = width
            }
            view.setImageRightEdge(displayedWidth)
        }
    }

    // MARK: - Streaming Cursor (interpunct)

    /// Enter "streaming" lifecycle: start the idle-check timer that flips
    /// the cursor on whenever tokens have been quiet for the threshold.
    /// Does **not** show the cursor itself — that's gated on the idle
    /// elapsed time, decided by `idleTick`.
    fileprivate func enterStreamingMode(theme: any ThemeProtocol) {
        streamingCursorColor = NSColor(theme.text.primary)
        if let scoped = theme as? CatalogResolvedTheme, [28,29,31].contains(scoped.family) {
            streamingCursorColor = NSColor(theme.cursor)
        }
        guard idleTimer == nil else { return }
        if lastTextRevealAt == nil { lastTextRevealAt = Date() }
        idleTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.idleTick()
            }
        }
    }

    /// Exit "streaming" lifecycle: stop the idle timer, remove the cursor,
    /// and clear the reveal timestamp so a future stream starts fresh.
    fileprivate func exitStreamingMode() {
        idleTimer?.invalidate()
        idleTimer = nil
        lastTextRevealAt = nil
        streamingCursor?.removeFromSuperview()
        streamingCursor = nil
    }

    /// The enclosing cell is being recycled, possibly for another message.
    /// Stops this message's streaming timers and settles its fade so neither
    /// carries over, and drops the block memo so the next text renders from
    /// scratch instead of being diffed (and faded in) as an append.
    func resetForReuse() {
        exitStreamingMode()
        fader.snap()
        selectionBackdropColor = nil
        lastBlocks = []
        lastIsStreaming = false
        lastLayoutWidthForHeight = -1
        streamingParser.reset()
        coordinator.settledParagraph = nil
        for entry in segmentViews {
            (entry.view as? NativeMarkdownView)?.resetForReuse()
        }
    }

    /// Called from the text-update paths when text storage actually
    /// changed during streaming. Stamps the reveal time and *removes*
    /// the cursor if it was visible — active reveal is the opposite of
    /// "still waiting."
    fileprivate func notifyTextReveal() {
        lastTextRevealAt = Date()
        if streamingCursor != nil {
            streamingCursor?.removeFromSuperview()
            streamingCursor = nil
        }
    }

    /// Idle-check tick. If the stream has been quiet long enough, show
    /// (or refresh) the cursor at the trailing edge. Otherwise ensure
    /// it's hidden.
    private func idleTick() {
        guard idleTimer != nil else { return }
        let elapsed = lastTextRevealAt.map { Date().timeIntervalSince($0) } ?? 0
        if elapsed > Self.cursorPauseThreshold {
            installCursorIfNeeded()
            repositionStreamingCursor()
        } else {
            if streamingCursor != nil {
                streamingCursor?.removeFromSuperview()
                streamingCursor = nil
            }
        }
    }

    private func installCursorIfNeeded() {
        guard textView != nil, let color = streamingCursorColor else { return }
        if streamingCursor == nil {
            let cv = StreamingCursorOverlay()
            cv.updateColor(color)
            addSubview(cv)
            streamingCursor = cv
        } else {
            streamingCursor?.updateColor(color)
        }
    }

    /// Position the cursor frame to vertically align with the line that
    /// contains the last character of the text storage, with horizontal
    /// padding past the trailing glyph. Uses the line fragment's used
    /// rect (not `boundingRect(forGlyphRange:)`) so soft-wrapped
    /// trailing whitespace doesn't pull the cursor back to the previous
    /// line. Converts the top AND bottom of the line through
    /// `tv.convert(_:to:)` so it works whether the NSTextView is flipped
    /// or not — `frame.origin.y` in a non-flipped parent must be the
    /// **lower** of the two converted y values.
    fileprivate func repositionStreamingCursor() {
        guard let cursor = streamingCursor, let tv = textView else { return }
        guard let lm = tv.layoutManager, let tc = tv.textContainer else { return }
        lm.ensureLayout(for: tc)

        let storageLength = tv.textStorage?.length ?? 0
        let origin = tv.textContainerOrigin
        let font = tv.font ?? ThemeManager.shared.chatTheme.nsFont(.bodySmall)
        let trailingPadding: CGFloat = 6
        let slotWidth: CGFloat = StreamingCursorOverlay.dotDiameter + 4
        let slotHeight: CGFloat = StreamingCursorOverlay.dotDiameter

        // Work from the text BASELINE rather than the line's top/bottom.
        // The baseline is the only metric that lets us derive the text's
        // true optical mid-line from the font itself; line-rect math drags
        // in leading and ascender/descender asymmetry, which is what left
        // the dot sitting above the line.
        let trailingX: CGFloat
        let baselineInTV: CGFloat

        if storageLength == 0 {
            trailingX = origin.x + trailingPadding
            baselineInTV = origin.y + font.ascender
        } else {
            let lastCharIdx = storageLength - 1
            let lastGlyphIdx = lm.glyphIndexForCharacter(at: lastCharIdx)
            // Used rect (not bounding rect) so soft-wrapped trailing
            // whitespace doesn't pull the dot back to the previous line.
            let usedRect = lm.lineFragmentUsedRect(
                forGlyphAt: lastGlyphIdx,
                effectiveRange: nil
            )
            let lineFragRect = lm.lineFragmentRect(
                forGlyphAt: lastGlyphIdx,
                effectiveRange: nil
            )
            // `location(forGlyphAt:)` returns the glyph origin relative to
            // its line fragment; its y is the baseline offset from the
            // fragment top.
            let baselineOffset = lm.location(forGlyphAt: lastGlyphIdx).y
            trailingX = usedRect.maxX + origin.x + trailingPadding
            baselineInTV = lineFragRect.minY + baselineOffset + origin.y
        }

        // The dot's center axis lands on the midpoint of the cap-height
        // band above the baseline — the line's optical center for running
        // text. Deriving the offset from `font.capHeight` keeps it aligned
        // across font sizes, where the old fixed nudge drifted off-axis.
        let textMiddleInTV = baselineInTV - font.capHeight / 2

        // Convert just the mid-line point and center the symmetric slot on
        // it: this is independent of whether `self` is flipped, so we no
        // longer have to reason about which converted edge is the lower y.
        let centerInSelf = tv.convert(
            NSPoint(x: trailingX, y: textMiddleInTV),
            to: self
        )
        cursor.frame = NSRect(
            x: centerInSelf.x,
            y: centerInSelf.y - slotHeight / 2,
            width: slotWidth,
            height: slotHeight
        )
    }
}

// MARK: - StreamingCursorOverlay

/// Tiny overlay view that renders a blinking dot. Used by
/// `NativeMarkdownView` (and `NativeCodeBlockView` for a trailing
/// streaming code fence) to indicate "still streaming" during the SSE
/// quiet gaps that no amount of pacing can fully smooth over.
final class StreamingCursorOverlay: NSView {

    /// Diameter of the dot in points: about the size of a bullet, so it
    /// reads as part of the line it waits on.
    static let dotDiameter: CGFloat = 6

    private let dotLayer = CAShapeLayer()
    private static let suppressedActions: [String: CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "frame": NSNull(),
        "path": NSNull(),
        "fillColor": NSNull(),
    ]

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Frame-based positioning — caller sets the frame each time the
        // trailing glyph rect changes. Auto Layout would otherwise pin the
        // overlay to (0, 0) at its zero intrinsic size and ignore our
        // frame writes.
        translatesAutoresizingMaskIntoConstraints = true
        wantsLayer = true
        layer?.actions = Self.suppressedActions
        dotLayer.actions = Self.suppressedActions
        layer?.addSublayer(dotLayer)
        startBlinking()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Decoration only: clicks and selection drags go to the text beneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Center the dot within the overlay view.
        let d = Self.dotDiameter
        let dotFrame = CGRect(
            x: (bounds.width - d) / 2,
            y: (bounds.height - d) / 2,
            width: d,
            height: d
        )
        dotLayer.frame = dotFrame
        dotLayer.path = CGPath(ellipseIn: CGRect(origin: .zero, size: dotFrame.size), transform: nil)
        CATransaction.commit()
    }

    func updateColor(_ color: NSColor) {
        // Skip when unchanged: this is called on every idle tick, and a
        // top-level explicit CATransaction.commit synchronously flushes the
        // whole window's pending layer tree to the render server — an
        // observed multi-second hang on memory-starved machines. The color
        // only actually changes on a theme switch.
        let cgColor = color.cgColor
        guard dotLayer.fillColor != cgColor else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dotLayer.fillColor = cgColor
        CATransaction.commit()
    }

    /// Half of one caret blink; the animation autoreverses.
    private static let blinkPeriod: CFTimeInterval = 0.65

    private func startBlinking() {
        guard !ChatFrameAnimator.reduceMotion else { return }
        // Starts dim, so the dot fades in rather than popping onto the line.
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.15
        anim.toValue = 0.8
        anim.duration = Self.blinkPeriod
        anim.autoreverses = true
        anim.repeatCount = .infinity
        anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        anim.isRemovedOnCompletion = false
        layer?.add(anim, forKey: "blink")
    }
}
