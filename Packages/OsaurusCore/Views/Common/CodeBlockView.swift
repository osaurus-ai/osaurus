//
//  CodeBlockView.swift
//  osaurus
//
//  Standalone SwiftUI view for rendering fenced code blocks.
//  Background, header bar (language + copy), and code content are all
//  SwiftUI-owned — no cross-layer synchronization with AppKit overlays.
//  Line numbers are drawn inside the code NSTextView's draw() so they
//  share the same coordinate system and timing as the text layout.
//

import AppKit
import Highlightr
import SwiftUI

// MARK: - Shared Highlightr Instance

// Highlightr wraps highlight.js via JavaScriptCore — initialisation is expensive,
// so we keep a single instance for the process lifetime. The theme is switched
// lazily when the resolved highlight theme name changes.
//
// The underlying `JSContext` is NOT thread-safe and Highlightr offers no
// internal synchronization: concurrent `highlight(...)` / `setTheme(...)`
// calls (e.g. a background highlight pass racing a theme switch on the main
// thread) can corrupt the context or tear the theme-tracking globals below.
// All access goes through `highlightrLock` so it is serialized.
nonisolated(unsafe) private let sharedHighlightr: Highlightr? = {
    guard let h = Highlightr() else { return nil }
    h.setTheme(to: "atom-one-dark")
    return h
}()

/// Serializes every touch of `sharedHighlightr` and the theme-tracking
/// globals. Held only for the duration of a single highlight / theme read,
/// which is the correct granularity for a non-reentrant JSContext.
private let highlightrLock = NSLock()

/// Track which Highlightr theme is currently loaded so we only call setTheme when it changes.
nonisolated(unsafe) private var currentHighlightrTheme: String = "atom-one-dark"

private let defaultDarkHighlightTheme = "atom-one-dark"
private let defaultLightHighlightTheme = "atom-one-light"

/// Kick the shared Highlightr's lazy initialization — which evaluates
/// highlight.js inside a fresh JSContext, tens-to-hundreds of ms plus any
/// JavaScriptCore GC pause — on a background thread, so the first code block
/// a table cell configures doesn't pay it on main. Safe to race real use:
/// the `let` global initializes exactly once and every touch is serialized
/// by `highlightrLock`.
func prewarmHighlightrOffMain() {
    DispatchQueue.global(qos: .utility).async {
        highlightrLock.lock()
        _ = sharedHighlightr
        highlightrLock.unlock()
    }
}

/// Returns the available Highlightr theme names (cached after first call).
nonisolated(unsafe) private var cachedAvailableThemes: [String]?
func availableHighlightrThemes() -> [String] {
    highlightrLock.lock()
    defer { highlightrLock.unlock() }
    if let cached = cachedAvailableThemes { return cached }
    let themes = (sharedHighlightr?.availableThemes() ?? []).sorted()
    cachedAvailableThemes = themes
    return themes
}

/// Resolves which Highlightr theme to use and switches if needed (no-op when
/// unchanged). Assumes `highlightrLock` is already held — only call from
/// inside a locked section (`ensureHighlightrTheme` / `highlightCode`).
private func switchHighlightrThemeLocked(for theme: any ThemeProtocol) {
    let resolved =
        theme.codeHighlightTheme
        ?? (theme.isDark ? defaultDarkHighlightTheme : defaultLightHighlightTheme)
    guard resolved != currentHighlightrTheme else { return }
    sharedHighlightr?.setTheme(to: resolved)
    currentHighlightrTheme = resolved
}

/// Resolves which Highlightr theme to use and switches if needed.
/// Call this before highlighting — it's a no-op when the theme hasn't changed.
func ensureHighlightrTheme(for theme: any ThemeProtocol) {
    highlightrLock.lock()
    defer { highlightrLock.unlock() }
    switchHighlightrThemeLocked(for: theme)
}

/// Switch the theme (if needed) and highlight `code` as a single atomic
/// operation under `highlightrLock`, so a concurrent theme switch can't
/// land mid-highlight and corrupt the shared JSContext.
///
/// Results are cached per (theme, language, code): highlighting runs through
/// JavaScriptCore and is expensive enough that re-highlighting unchanged code
/// blocks — e.g. every cell reconfigure when a tool-call row expands or
/// collapses — can stall the main thread on large outputs. Bounded by count
/// and by total code length (the cost), since NSCache without limits only
/// evicts once the system is already under memory pressure.
nonisolated(unsafe) private let highlightCache: NSCache<NSString, NSAttributedString> = {
    let cache = NSCache<NSString, NSAttributedString>()
    cache.countLimit = 400
    cache.totalCostLimit = 4_000_000
    return cache
}()

/// Memory-pressure hook; entries re-highlight on next render.
func clearCodeHighlightCache() {
    highlightCache.removeAllObjects()
}

/// Above this many UTF-16 units, skip syntax highlighting and render plain
/// monospaced text. Highlightr runs a JavaScriptCore tokenizer whose cost grows
/// super-linearly with input size, and it runs synchronously on the main thread
/// during cell layout — a single huge code block (a pasted file, a long tool
/// output) can blow past the 3s app-hang watchdog. Losing color on an
/// enormous block the user has to scroll anyway is a good trade for not
/// freezing the UI. Normal code blocks are far under this.
private let maxHighlightableLength = 50_000

func highlightCode(
    _ code: String,
    language: String?,
    theme: any ThemeProtocol,
    cache: Bool = true
) -> NSAttributedString? {
    // Cheap length gate before taking the lock or touching JSCore.
    guard code.utf16.count <= maxHighlightableLength else { return nil }
    highlightrLock.lock()
    defer { highlightrLock.unlock() }
    switchHighlightrThemeLocked(for: theme)
    // `cache: false` for the throttled mid-stream passes — every pass sees a
    // different prefix of the growing code, so caching them would only fill
    // the cache with dead entries.
    let key = "\(currentHighlightrTheme)|\(language?.lowercased() ?? "")|\(code)" as NSString
    if cache, let cached = highlightCache.object(forKey: key) { return cached }
    guard
        let highlighted = sharedHighlightr?.highlight(
            code, as: language?.lowercased(), fastRender: true)
    else { return nil }
    if cache {
        highlightCache.setObject(highlighted, forKey: key, cost: code.utf16.count)
    }
    return highlighted
}

/// Background colors keyed by resolved Highlightr theme name. Reading the
/// background for a theme other than the active one requires switching the
/// shared highlighter (a JavaScriptCore call), so callers that only need the
/// color, like the theme editor preview, should not pay that on every body
/// evaluation.
nonisolated(unsafe) private var highlightrBackgroundColorCache: [String: NSColor] = [:]

/// Returns the background color of the Highlightr theme `theme` resolves to,
/// without leaving the shared highlighter switched away from whatever theme
/// it was on. Memoized per theme name after the first lookup.
func highlightrThemeBackgroundColor(for theme: any ThemeProtocol) -> Color {
    let resolved =
        theme.codeHighlightTheme
        ?? (theme.isDark ? defaultDarkHighlightTheme : defaultLightHighlightTheme)
    highlightrLock.lock()
    defer { highlightrLock.unlock() }
    if let cached = highlightrBackgroundColorCache[resolved] {
        return Color(cached)
    }
    let previous = currentHighlightrTheme
    switchHighlightrThemeLocked(for: theme)
    let bg = sharedHighlightr?.theme.themeBackgroundColor ?? NSColor(theme.surface.code)
    highlightrBackgroundColorCache[resolved] = bg
    if previous != currentHighlightrTheme {
        sharedHighlightr?.setTheme(to: previous)
        currentHighlightrTheme = previous
    }
    return Color(bg)
}

// MARK: - CodeBlockView

struct CodeBlockView: View {
    let code: String
    let language: String?
    let baseWidth: CGFloat

    @Environment(\.theme) private var baseTheme
    private var theme: any ThemeProtocol { CodeBlockInspectionStyle.scope(baseTheme) }
    @Environment(\.isEnabled) private var isEnabled
    @State private var copied = false
    @State private var isHovered = false

    var body: some View {
        let _ = ensureHighlightrTheme(for: theme)

        VStack(alignment: .leading, spacing: theme.space.s0) {
            headerBar
            CodeContentView(
                code: code,
                language: language,
                baseWidth: baseWidth,
                theme: theme
            )
            .padding(.bottom, CodeBlockInspectionStyle.metric("padding", theme.space.s8, theme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .codeBlockSurface(theme)
        .onHover { isHovered = $0 }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: CodeBlockInspectionStyle.metric("gap", theme.space.s8, theme)) {
            Text(language?.lowercased() ?? "code")
                .codeBlockCaption()
                .foregroundColor(theme.text.tertiary)

            Spacer(minLength: 0)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(code, forType: .string)
                copied = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .glyphSize(.micro, weight: .medium)
                    .foregroundColor(!isEnabled ? theme.text.disabled : (copied ? theme.assignedColor(CodeBlockInspectionStyle.key + "accent", fallback: theme.status.success.foreground) : theme.text.tertiary))
            }
            .codeCopyStyle(theme)
            .opacity(isHovered || copied ? 1 : 0)
            .animation(theme.motion.quick, value: isHovered)
        }
        .padding(.horizontal, CodeBlockInspectionStyle.metric("padding", theme.space.s12, theme))
        .frame(minHeight: CodeBlockInspectionStyle.headerHeight(theme, fallback: theme.controlSize.compactHeight))
    }
}

// MARK: - CodeContentView (NSViewRepresentable)

/// Minimal NSTextView wrapper for syntax-highlighted code with line numbers.
/// Line numbers are drawn in the same NSTextView's draw() so they share
/// the exact same coordinate system and layout timing as the code text.
struct CodeContentView: NSViewRepresentable {
    let code: String
    let language: String?
    let baseWidth: CGFloat
    private let sourceTheme: any ThemeProtocol
    var theme: any ThemeProtocol { CodeBlockInspectionStyle.scope(sourceTheme) }
    init(code: String, language: String?, baseWidth: CGFloat, theme: any ThemeProtocol) {
        self.code = code; self.language = language; self.baseWidth = baseWidth; self.sourceTheme = theme
    }

    final class Coordinator {
        var lastCode: String = ""
        var lastLanguage: String?
        var lastWidth: CGFloat = 0
        var lastThemeFingerprint: Int?
        var lastMeasuredHeight: CGFloat = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> CodeNSTextView {
        // TextKit 1 from birth: this view reads `.layoutManager`, and a default-init
        // (TextKit 2) view lazily downgrades on that access, leaving arrow-key
        // navigation with a stale container (Sentry APPLE-MACOS-465 / APPLE-MACOS-YG).
        let textView = CodeNSTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false

        textView.textContainer?.containerSize = NSSize(width: baseWidth, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0

        textView.selectedTextAttributes = [
            .backgroundColor: NSColor(theme.selection.background)
        ]
        textView.insertionPointColor = NSColor(theme.cursor)
        textView.lineNumberColor = NSColor(theme.assignedColor(CodeBlockInspectionStyle.key + "secondary", fallback: theme.text.tertiary))

        return textView
    }

    func updateNSView(_ textView: CodeNSTextView, context: Context) {
        let coord = context.coordinator
        let codeChanged = coord.lastCode != code
        let langChanged = coord.lastLanguage != language
        let widthChanged = abs(coord.lastWidth - baseWidth) > 0.1
        let themeChanged = coord.lastThemeFingerprint != theme.renderFingerprint

        // guard containerSize — setting it always invalidates NSLayoutManager even when unchanged
        if widthChanged {
            textView.textContainer?.containerSize = NSSize(width: baseWidth, height: .greatestFiniteMagnitude)
        }

        // selectedTextAttributes triggers needsDisplay; only push on theme changes
        if themeChanged {
            textView.selectedTextAttributes = [.backgroundColor: NSColor(theme.selection.background)]
            textView.insertionPointColor = NSColor(theme.cursor)
            textView.lineNumberColor = NSColor(theme.assignedColor(CodeBlockInspectionStyle.key + "secondary", fallback: theme.text.tertiary))
        }

        if codeChanged || langChanged || widthChanged || themeChanged {
            let attrStr = buildAttributedString()
            textView.textStorage?.setAttributedString(attrStr)
            textView.lineCount = code.components(separatedBy: "\n").count
            textView.codeFont = theme.nsFont(.code)
            textView.gutterInset = CodeBlockInspectionStyle.metric("gap", theme.space.s12, theme)

            coord.lastCode = code
            coord.lastLanguage = language
            coord.lastWidth = baseWidth
            coord.lastThemeFingerprint = theme.renderFingerprint
            coord.lastMeasuredHeight = 0
            textView.needsDisplay = true
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CodeNSTextView, context: Context) -> CGSize? {
        let width = proposal.width ?? baseWidth
        let coord = context.coordinator

        if coord.lastMeasuredHeight > 0, abs(coord.lastWidth - width) < 0.5 {
            return CGSize(width: width, height: coord.lastMeasuredHeight)
        }

        nsView.textContainer?.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        guard let tc = nsView.textContainer, let lm = nsView.layoutManager else { return nil }
        lm.ensureLayout(for: tc)
        let measured = ceil(lm.usedRect(for: tc).height) + 4

        coord.lastWidth = width
        coord.lastMeasuredHeight = measured
        return CGSize(width: width, height: measured)
    }

    // MARK: - Package-Internal Convenience Builder

    /// Build a syntax-highlighted attributed string without going through
    /// the NSViewRepresentable lifecycle. Used by NativeCodeBlockView.
    /// `highlight: false` skips the Highlightr/JavaScriptCore pass and returns
    /// plain monospaced text — used while a code block is still streaming,
    /// where a full-document highlight per delta would stall the main thread.
    /// `gutterLineCount` sizes the line-number gutter indent; pass the whole
    /// block's line count when `code` is a slice spliced into a larger block.
    static func attributedString(
        code: String,
        language: String?,
        baseWidth: CGFloat,
        theme: any ThemeProtocol,
        highlight: Bool = true,
        cacheHighlight: Bool = true,
        gutterLineCount: Int? = nil
    ) -> NSMutableAttributedString {
        let view = CodeContentView(code: code, language: language, baseWidth: baseWidth, theme: theme)
        return view.buildAttributedString(
            highlight: highlight, cacheHighlight: cacheHighlight, gutterLineCount: gutterLineCount)
    }

    /// Number of lines in `code` (newlines + 1), without splitting it.
    static func lineCount(of code: String) -> Int {
        code.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
    }

    // MARK: - Attributed String

    func buildAttributedString(
        highlight: Bool = true,
        cacheHighlight: Bool = true,
        gutterLineCount: Int? = nil
    ) -> NSMutableAttributedString {
        let font = theme.nsFont(.code)
        let boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)

        let gutterDigits = "\(gutterLineCount ?? Self.lineCount(of: code))".count
        let gutterWidth = CGFloat(gutterDigits + 2) * font.maximumAdvancement.width
        let indent = CodeBlockInspectionStyle.metric("gap", theme.space.s12, theme) + gutterWidth

        // Switch theme (if needed) + highlight atomically under the Highlightr
        // lock; fall back to plain text if it returns nil.
        let result: NSMutableAttributedString
        let highlightedCode =
            highlight
            ? highlightCode(code, language: language, theme: theme, cache: cacheHighlight)
            : nil
        if let highlighted = highlightedCode {
            result = NSMutableAttributedString(attributedString: highlighted)
            let fullRange = NSRange(location: 0, length: result.length)
            // Strip background colors injected by the Highlightr CSS theme —
            // the app's own codeBlockBackground is used instead.
            result.removeAttribute(.backgroundColor, range: fullRange)
            result.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
                let isBold = (value as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false
                result.addAttribute(
                    .font,
                    value: isBold ? boldFont : font,
                    range: range
                )
            }
        } else {
            result = NSMutableAttributedString(
                string: code,
                attributes: [.font: font, .foregroundColor: NSColor(theme.text.primary)]
            )
        }

        let style = theme.paragraphStyle(.code)
        style.firstLineHeadIndent = indent
        style.headIndent = indent
        style.tailIndent = -CodeBlockInspectionStyle.metric("padding", theme.space.s12, theme)

        let fullRange = NSRange(location: 0, length: result.length)
        result.addAttribute(.paragraphStyle, value: style, range: fullRange)
        let tracking = theme.scaledTextStyle(.code).tracking
        if tracking != 0 { result.addAttribute(.kern, value: tracking, range: fullRange) }

        return result
    }
}

// MARK: - CodeNSTextView

/// Minimal NSTextView subclass that draws line numbers in the gutter.
/// No background drawing, no overlay coordination — just text + line numbers.
final class CodeNSTextView: NSTextView, CrossSelectableTextView {
    /// Static fallback link context (used when rendered outside a chat table).
    var linkContext: ChatLinkContext = ChatLinkContext()
    /// Live per-chat link context provider.
    var linkContextProvider: (() -> ChatLinkContext)?

    private var effectiveLinkContext: ChatLinkContext {
        linkContextProvider?() ?? linkContext
    }

    /// Slice of the thread-wide cross-block selection (see ChatCrossSelection).
    var crossSelectionRange: NSRange? {
        didSet {
            guard oldValue != crossSelectionRange else { return }
            needsDisplay = true
        }
    }

    var lineNumberColor: NSColor = .tertiaryLabelColor
    var lineCount: Int = 0
    /// The code text style's font; the gutter numbers share its metrics.
    var codeFont: NSFont?
    /// Leading inset of the gutter; matches the paragraph indent origin.
    var gutterInset: CGFloat = 12

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// See SelectableNSTextView.copy — the cross-block selection wins.
    override func copy(_ sender: Any?) {
        if copyCrossSelectionIfActive() { return }
        super.copy(sender)
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        crossSelectionEnablesCopy(item) || super.validateUserInterfaceItem(item)
    }

    /// Suppress NSTextView's default scroll-rect-to-visible.
    /// See `SelectableNSTextView.scrollToVisible(_:)` for the rationale —
    /// this view is read-only and any `scrollRectToVisible` originating
    /// from layout / focus is purely an unwanted side effect that yanks
    /// the chat scroll view's `clip.y` to this row's origin.
    override func scrollToVisible(_ rect: NSRect) -> Bool {
        return false
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if NSPointInRect(point, bounds) { return self }
        return nil
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    /// Cursor comes from a `.cursorUpdate` tracking area — legacy cursor
    /// rects don't survive layer-backed table-cell recycling (see
    /// `chatTextCursorUpdate`).
    private var cursorTrackingArea: NSTrackingArea?

    override func cursorUpdate(with event: NSEvent) {
        chatTextCursorUpdate(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea {
            removeTrackingArea(cursorTrackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexForInsertion(at: point)
        if charIndex < textStorage?.length ?? 0,
            let link = textStorage?.attribute(.link, at: charIndex, effectiveRange: nil)
        {
            ChatLinkHandler.handle(rawLink: link, context: effectiveLinkContext)
            return
        }
        // See SelectableNSTextView.mouseDown — single-click drags go through
        // the cross-block selection controller (#2129).
        if event.clickCount == 1 {
            ChatCrossSelection.shared.beginDrag(from: self, with: event)
            return
        }
        ChatCrossSelection.shared.clear()
        super.mouseDown(with: event)
    }

    /// Route AppKit's accessibility / context-menu "Open Link" through the same
    /// resolver so it can never call NSWorkspace.open with an unvalidated URL.
    override func clicked(onLink link: Any, at charIndex: Int) {
        ChatLinkHandler.handle(rawLink: link, context: effectiveLinkContext)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCrossSelectionHighlight()
        guard let layoutManager = layoutManager,
            textContainer != nil,
            let textStorage = textStorage,
            lineCount > 0,
            let font = codeFont
        else {
            super.draw(dirtyRect)
            return
        }

        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: lineNumberColor]
        let digits = "\(lineCount)".count
        let charWidth = font.maximumAdvancement.width
        let leftPad = gutterInset
        let gutterPointWidth = CGFloat(digits + 2) * charWidth
        // Monospaced font: every padded line number has the same width (digits x
        // the fixed advance), so compute it arithmetically once instead of
        // measuring each line through CoreText inside draw. The measurement
        // crashed in production while CoreText copied its attribute dictionary,
        // and skipping it also drops a per-visible-line layout round-trip.
        let numWidth = CGFloat(digits) * font.maximumAdvancement.width
        let x = leftPad + gutterPointWidth - numWidth - charWidth * 1.2
        let nsString = textStorage.string as NSString
        var charIndex = 0

        for lineNum in 1 ... lineCount {
            guard charIndex < textStorage.length else { break }

            let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
            let fragRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)

            let y = fragRect.origin.y
            guard y + fragRect.height >= dirtyRect.minY, y <= dirtyRect.maxY else {
                let lineRange = nsString.lineRange(for: NSRange(location: charIndex, length: 0))
                charIndex = NSMaxRange(lineRange)
                continue
            }

            let numStr = String(lineNum).padding(toLength: digits, withPad: " ", startingAt: 0) as NSString
            // Sit on the code line's baseline; the line box puts its extra
            // leading above the glyphs.
            let baseline = fragRect.minY + layoutManager.location(forGlyphAt: glyphIndex).y
            numStr.draw(at: NSPoint(x: x, y: baseline - font.ascender), withAttributes: attrs)

            let lineRange = nsString.lineRange(for: NSRange(location: charIndex, length: 0))
            charIndex = NSMaxRange(lineRange)
        }

        super.draw(dirtyRect)
    }
}
