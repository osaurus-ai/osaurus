//
//  NativeFileDiffView.swift
//  osaurus
//
//  A file change in the transcript, replacing the generic tool-call row. The
//  row names the file with its add/remove counts and, on hover or while open,
//  View / Revert / Copy. Open, a soft code surface shows the diff: a plain
//  `CodeNSTextView` for the text with a sibling `DiffBackgroundView` painting
//  per-line add/remove tints behind it.
//

import AppKit

// MARK: - DiffBackgroundView

/// Paints full-width add/remove backgrounds (plus a left accent bar) behind the
/// changed lines of an associated text view. Sized to the full card width and
/// placed under the text view; line geometry is read from the text view's own
/// layout manager and converted into this view's coordinate space, so the two
/// stay aligned without coupling the text view to diff state.
final class DiffBackgroundView: NSView {
    weak var textView: CodeNSTextView?
    /// Index-aligned with the logical lines of `textView`'s text storage.
    var lineKinds: [FileDiff.LineKind] = []
    var addedBackground: NSColor = .clear
    var removedBackground: NSColor = .clear
    var addedBar: NSColor = .clear
    var removedBar: NSColor = .clear
    var markerFont: NSFont?
    static let markerWidth: CGFloat = 16

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }  // never intercept clicks

    override func draw(_ dirtyRect: NSRect) {
        guard let tv = textView,
            let layoutManager = tv.layoutManager,
            let textStorage = tv.textStorage,
            !lineKinds.isEmpty
        else { return }

        let nsString = textStorage.string as NSString
        let fullWidth = bounds.width
        var charIndex = 0
        var lineIdx = 0

        while charIndex < textStorage.length, lineIdx < lineKinds.count {
            let lineRange = nsString.lineRange(for: NSRange(location: charIndex, length: 0))
            let kind = lineKinds[lineIdx]

            if kind == .added || kind == .removed {
                let bg = kind == .added ? addedBackground : removedBackground
                let bar = kind == .added ? addedBar : removedBar
                let glyphRange = layoutManager.glyphRange(
                    forCharacterRange: lineRange,
                    actualCharacterRange: nil
                )
                layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, fragmentRange, _ in
                    let local = self.convert(rect, from: tv)
                    guard local.maxY >= dirtyRect.minY, local.minY <= dirtyRect.maxY else { return }
                    bg.setFill()
                    NSRect(x: 0, y: local.origin.y, width: fullWidth, height: local.height).fill()
                    bar.setFill()
                    NSRect(x: 0, y: local.origin.y, width: 2, height: local.height).fill()
                    if fragmentRange.location == glyphRange.location {
                        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: bar]
                        attributes[.font] = self.markerFont ?? tv.font
                        let marker = NSAttributedString(
                            string: kind == .added ? "+" : "−",
                            attributes: attributes
                        )
                        let size = marker.size()
                        marker.draw(at: NSPoint(
                            x: local.minX - (Self.markerWidth + size.width) / 2,
                            y: local.midY - size.height / 2
                        ))
                    }
                }
            }

            charIndex = NSMaxRange(lineRange)
            lineIdx += 1
        }
    }
}

// MARK: - NativeFileDiffView

final class NativeFileDiffView: NSView {

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Layout constants

    /// The leading inset leaves room for change markers and the edge rule.
    private static let textInsetLeft: CGFloat = 14
    private static let textInsetRight: CGFloat = 8
    private static let textInsetY: CGFloat = 6

    // MARK: Subviews

    private let header = ActivityHeaderView()
    private let viewButton = NSButton()
    private let revertButton = NSButton()
    private let copyButton = NSButton()
    /// Clips the tints to the code surface's rounded corners.
    private let body = NSView()
    private var diffBackground: DiffBackgroundView?
    private var diffTextView: CodeNSTextView?

    // MARK: Layout

    private var metrics = ActivityRowMetrics.tool(CustomizableTheme.light())
    private var selfHeight: NSLayoutConstraint?
    private var bodyLeading: NSLayoutConstraint?
    private var bodyTrailing: NSLayoutConstraint?
    private var bodyTop: NSLayoutConstraint?
    private var bodyHeight: NSLayoutConstraint?
    private var textLeading: NSLayoutConstraint?
    private var textTrailing: NSLayoutConstraint?
    private var textTop: NSLayoutConstraint?
    private let heightAnimation = DisclosureHeightAnimation()

    // MARK: Callbacks

    var onHeightChanged: (() -> Void)?
    /// Invoked when the row is clicked; the owner flips its expand/collapse
    /// store and reconfigures this view.
    var onToggleCollapse: (() -> Void)?

    // MARK: State

    private var lastDiff: FileDiff?
    /// What the text view shows. The text is only built while the diff is
    /// open, so a collapsed write costs nothing as it streams.
    private var renderedDiff: FileDiff?
    private var renderedTheme: Int?
    private var configuredBlockId: String?
    private var isCollapsed = true
    private var currentWidth: CGFloat = 0
    private var copyResetTask: Task<Void, Never>?
    private var lastTheme: (any ThemeProtocol)?
    private func metric(_ property: String, _ fallback: CGFloat) -> CGFloat {
        NativeComponentInspectionStyle.metric(38, property, fallback, lastTheme ?? CustomizableTheme.light())
    }
    private var historySetId: UUID?
    private var historySessionId: String?
    private var historyStatus: FileChangeSetStatus?
    private var historyUndoSetId: UUID?
    private var historyBusy = false
    nonisolated(unsafe) private var historyObserver: NSObjectProtocol?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let historyObserver { NotificationCenter.default.removeObserver(historyObserver) }
    }

    // MARK: Configure

    /// `blockId` identifies the row across reconfigures; opening and closing
    /// only animates for the same one.
    func configure(
        diff: FileDiff, collapsed: Bool, width: CGFloat, theme: any ThemeProtocol, blockId: String? = nil
    ) {
        metrics = .fileChange(theme)
        let theme = theme.catalogFamily(38)
        heightAnimation.isConfiguring = true
        let isSameBlock = blockId != nil && configuredBlockId == blockId
        if !isSameBlock { heightAnimation.cancel() }
        let toggled = isSameBlock && collapsed != isCollapsed
        configuredBlockId = blockId
        lastDiff = diff
        isCollapsed = collapsed
        currentWidth = width
        lastTheme = theme

        let setId = diff.isPreview || diff.isStreamingPreview ? nil : diff.operationId
        if setId != historySetId {
            historySetId = setId
            historySessionId = nil
            historyStatus = nil
            historyUndoSetId = nil
            refreshHistoryState()
        }

        applyHeader(diff: diff, theme: theme)
        applyHistoryControls(theme: theme)

        // A collapse in motion keeps the diff drawn until it finishes.
        let showsBody = !collapsed || toggled || heightAnimation.isRunning
        if !collapsed {
            let textView = ensureTextView()
            if diff != renderedDiff || theme.renderFingerprint != renderedTheme {
                ensureHighlightrTheme(for: theme)
                applyDiffText(to: textView, diff: diff, theme: theme)
                renderedDiff = diff
                renderedTheme = theme.renderFingerprint
            }
            applyBody(theme: theme)
        }
        body.isHidden = !showsBody

        heightAnimation.isConfiguring = false
        if toggled {
            heightAnimation.run(
                on: self,
                from: selfHeight?.constant ?? measuredCardHeight(cardWidth: width),
                target: { [weak self] in self.map { $0.measuredCardHeight(cardWidth: $0.currentWidth) } ?? 0 },
                apply: { [weak self] in self?.setHeight($0) },
                finish: { [weak self] in
                    guard let self, self.isCollapsed else { return }
                    self.body.isHidden = true
                }
            )
        } else if !heightAnimation.isRunning {
            setHeight(measuredCardHeight(cardWidth: width))
        }
    }

    /// Height for a view of the given width, from TextKit alone: never calls
    /// `layoutSubtreeIfNeeded()`, which would re-enter AppKit layout
    /// mid-reconfigure.
    func measuredCardHeight(cardWidth: CGFloat) -> CGFloat {
        guard !isCollapsed, diffTextView != nil else { return metrics.height }
        return metrics.height + metrics.contentTopGap + measuredBodyHeight(cardWidth: cardWidth)
            + metrics.contentBottomPadding
    }

    /// Height the view occupies now: mid-disclosure the animated value.
    func displayedHeight() -> CGFloat {
        heightAnimation.height(measured: measuredCardHeight(cardWidth: currentWidth))
    }

    private func setHeight(_ height: CGFloat) {
        selfHeight?.constant = height
        onHeightChanged?()
    }

    private func measuredBodyHeight(cardWidth: CGFloat) -> CGFloat {
        guard let container = diffTextView?.textContainer, let layoutManager = diffTextView?.layoutManager else {
            return 0
        }
        let textWidth = max(
            1,
            cardWidth - metrics.contentLeading - metrics.contentTrailing
                - metric("padding", Self.textInsetLeft) - DiffBackgroundView.markerWidth
                - metric("padding", Self.textInsetRight))
        if container.containerSize.width != textWidth {
            container.containerSize = NSSize(width: textWidth, height: .greatestFiniteMagnitude)
        }
        layoutManager.ensureLayout(for: container)
        return max(ceil(layoutManager.usedRect(for: container).height), 1)
            + 2 * metric("padding", Self.textInsetY)
    }

    // MARK: - Private: Build

    private func buildViews() {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        viewButton.image = SymbolImageCache.image(
            "sidebar.right", accessibilityDescription: L("View change"), pointSize: 11, weight: .medium)
        viewButton.toolTip = L("Show in File Changes")
        viewButton.action = #selector(openInPanel)
        revertButton.action = #selector(revertOrUndo)
        copyButton.image = SymbolImageCache.image(
            "doc.on.doc", accessibilityDescription: L("Copy"), pointSize: 11, weight: .medium)
        copyButton.toolTip = L("Copy")
        copyButton.action = #selector(copyDiff)
        for button in [revertButton, viewButton, copyButton] {
            button.title = ""
            button.target = self
            button.wantsLayer = true
            button.alphaValue = 0
            header.addAccessory(button)
        }
        header.onTap = { [weak self] in self?.onToggleCollapse?() }
        header.onHover = { [weak self] _ in self?.updateActionVisibility(animated: true) }
        addSubview(header)

        body.translatesAutoresizingMaskIntoConstraints = false
        body.wantsLayer = true
        body.layer?.masksToBounds = true
        body.layer?.cornerCurve = .continuous
        body.isHidden = true
        addSubview(body)

        let height = heightAnchor.constraint(equalToConstant: metrics.height)
        height.priority = NSLayoutConstraint.Priority(rawValue: 750)
        selfHeight = height
        let leading = body.leadingAnchor.constraint(equalTo: leadingAnchor)
        bodyLeading = leading
        let trailing = body.trailingAnchor.constraint(equalTo: trailingAnchor)
        bodyTrailing = trailing
        let top = body.topAnchor.constraint(equalTo: header.bottomAnchor)
        bodyTop = top
        let bodyHeight = body.heightAnchor.constraint(equalToConstant: 0)
        self.bodyHeight = bodyHeight
        NSLayoutConstraint.activate([
            height, leading, trailing, top, bodyHeight,
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
        ])

        historyObserver = NotificationCenter.default.addObserver(
            forName: .fileChangesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshHistoryState() }
        }
    }

    private func ensureTextView() -> CodeNSTextView {
        if let tv = diffTextView { return tv }

        // The tints sit under the text and span the full code surface.
        let bgView = DiffBackgroundView()
        bgView.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(bgView)
        diffBackground = bgView

        // TextKit 1 from birth: this view reads `.layoutManager`, and a default-init
        // (TextKit 2) view lazily downgrades on that access, leaving arrow-key
        // navigation with a stale container (Sentry APPLE-MACOS-465 / APPLE-MACOS-YG).
        let tv = CodeNSTextView(usingTextLayoutManager: false)
        tv.translatesAutoresizingMaskIntoConstraints = false
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = true
        tv.drawsBackground = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.isVerticallyResizable = false
        tv.isHorizontallyResizable = false
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.lineFragmentPadding = 0
        // The diff draws no gutter — keep CodeNSTextView's line numbers off.
        tv.lineCount = 0
        body.addSubview(tv)
        bgView.textView = tv

        let leading = tv.leadingAnchor.constraint(equalTo: body.leadingAnchor)
        textLeading = leading
        let trailing = tv.trailingAnchor.constraint(equalTo: body.trailingAnchor)
        textTrailing = trailing
        let top = tv.topAnchor.constraint(equalTo: body.topAnchor)
        textTop = top
        NSLayoutConstraint.activate([
            leading, trailing, top,
            tv.bottomAnchor.constraint(equalTo: body.bottomAnchor),
            bgView.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            bgView.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            bgView.topAnchor.constraint(equalTo: body.topAnchor),
            bgView.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
        diffTextView = tv
        return tv
    }

    // MARK: - Private: Styling

    private func applyHeader(diff: FileDiff, theme: any ThemeProtocol) {
        // One hover fill for every row, unless a theme gives file changes their own.
        let ownHover = theme.isCustomized("component.library.38.hover", stock: "color.surface.hover")
        header.apply(
            metrics: metrics, fill: nil,
            hoverFill: NSColor(
                ownHover
                    ? theme.surface.hover
                    : AgentContentSurfaceAssignments.color(34, "toolHeader", theme, state: "hover")),
            theme: theme)
        catalogAssignmentTarget(
            ["background", "hover", "border", "borderWidth", "height"].map { "component.library.38." + $0 }, name: "File-change preview", theme: theme)
        let live = diff.isStreamingPreview
        header.setIcon("doc.text", color: NSColor(live ? theme.text.secondary : theme.text.tertiary))
        header.setTitle(
            live ? diff.liveTitle : diff.fileName.isEmpty ? L("Untitled") : diff.fileName,
            running: live, family: 38, property: "heading", theme: theme)
        header.setExpanded(!isCollapsed)

        var detail = ActivityDetail(family: 38, theme: theme)
        detail.addCounts(added: diff.addedCount, removed: diff.removedCount)
        if diff.isPreview, !live { detail.add(L("Preview")) }
        if let duration = diff.duration { detail.add(ActivityText.duration(duration)) }
        if diff.repeatCount > 1 { detail.add("×\(diff.repeatCount)", color: NSColor(theme.text.secondary)) }
        if diff.approvalSkip != nil { detail.add(L("Ran without asking")) }
        switch historyStatus {
        case .reverted: detail.add(L("Reverted"))
        case .partiallyReverted: detail.add(L("Partly reverted"))
        case .untracked: detail.add(L("Not tracked"))
        default: break
        }
        header.setDetail(detail.text)
        let path = diff.path.isEmpty ? nil : diff.path
        let skip = diff.approvalSkip.map { L("Ran without an approval card.") + " " + $0.displayDetail }
        header.setToolTip([path, skip].compactMap { $0 }.joined(separator: "\n"))

        copyButton.contentTintColor = NSColor(theme.text.tertiary)
        copyButton.isHidden = live
        updateActionVisibility(animated: false)
    }

    /// Actions show while the pointer is on the row or the diff is open.
    private func updateActionVisibility(animated: Bool) {
        let alpha: CGFloat = header.isHovered || !isCollapsed ? 1 : 0
        for button in [viewButton, revertButton, copyButton] where button.alphaValue != alpha {
            guard animated, let theme = lastTheme else {
                button.alphaValue = alpha
                continue
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = theme.motion.quickInterval
                button.animator().alphaValue = alpha
            }
        }
    }

    private func applyBody(theme: any ThemeProtocol) {
        body.layer?.backgroundColor = NSColor(theme.surface.code).cgColor
        body.layer?.cornerRadius = CGFloat(theme.radius.medium)
        body.layer?.borderWidth = metrics.borderWidth
        body.layer?.borderColor = NSColor(theme.border.default).cgColor
        bodyLeading?.constant = metrics.contentLeading
        bodyTrailing?.constant = -metrics.contentTrailing
        bodyTop?.constant = metrics.contentTopGap
        bodyHeight?.constant = measuredBodyHeight(cardWidth: currentWidth)
        textLeading?.constant = metric("padding", Self.textInsetLeft) + DiffBackgroundView.markerWidth
        textTrailing?.constant = -metric("padding", Self.textInsetRight)
        textTop?.constant = metric("padding", Self.textInsetY)
        diffTextView?.selectedTextAttributes = [.backgroundColor: NSColor(theme.selection.background)]
        diffTextView?.insertionPointColor = NSColor(theme.cursor)
        diffBackground?.needsDisplay = true
    }

    private func applyDiffText(to tv: CodeNSTextView, diff: FileDiff, theme: any ThemeProtocol) {
        let font = theme.nsFont(.code)
        let para = theme.paragraphStyle(.code, lineBreakMode: .byCharWrapping)

        let body = NSMutableAttributedString(attributedString: highlightedBody(diff: diff, theme: theme, font: font, paragraphStyle: para))
        body.addAttribute(.kern, value: theme.assignedTracking(NativeComponentInspectionStyle.key(38, "code")) ?? 0, range: NSRange(location: 0, length: body.length))
        tv.textStorage?.setAttributedString(body)

        diffBackground?.lineKinds = diff.lines.map(\.kind)
        diffBackground?.markerFont = font
        diffBackground?.addedBackground = NSColor(theme.status.success.background)
        diffBackground?.removedBackground = NSColor(theme.status.error.background)
        diffBackground?.addedBar = NSColor(theme.status.success.border)
        diffBackground?.removedBar = NSColor(theme.status.error.border)
    }

    /// Builds the body text. When a language is known, the hunk is syntax-
    /// highlighted as one document (preserving multi-line token context) and our
    /// monospaced font + char-wrap paragraph style are overlaid on top of the
    /// highlighter's foreground colors. Falls back to flat coloring otherwise.
    private func highlightedBody(
        diff: FileDiff,
        theme: any ThemeProtocol,
        font: NSFont,
        paragraphStyle para: NSParagraphStyle
    ) -> NSAttributedString {
        let fullText = diff.lines.map(\.text).joined(separator: "\n")
        let fullRange = NSRange(location: 0, length: (fullText as NSString).length)

        // While the card is live-streaming, re-highlighting the whole document
        // on every arg fragment is wasted work — use the flat path and let the
        // final card (isStreamingPreview == false) do the one real pass.
        if !diff.isStreamingPreview,
            let language = diff.language,
            let highlighted = highlightCode(fullText, language: language, theme: theme)
        {
            let body = NSMutableAttributedString(attributedString: highlighted)
            // Highlightr can append a trailing newline; trim anything past the
            // source length so line indices stay aligned with `lineKinds`.
            if body.length > fullRange.length {
                body.deleteCharacters(
                    in: NSRange(location: fullRange.length, length: body.length - fullRange.length)
                )
            }
            // Only trust positional attributes if the characters are unchanged.
            if body.length == fullRange.length, body.string == fullText {
                // Override font (Highlightr ships its own) so all lines share one
                // fixed advance — required for the diff to stay column-aligned —
                // and pin the wrapping style, keeping per-token foreground colors.
                body.addAttribute(.font, value: font, range: fullRange)
                body.addAttribute(.paragraphStyle, value: para, range: fullRange)
                return body
            }
        }

        // Plain fallback: meta lines dimmed, everything else primary text.
        let body = NSMutableAttributedString()
        for (idx, line) in diff.lines.enumerated() {
            let color = line.kind == .meta ? NSColor(theme.text.tertiary) : NSColor(theme.text.primary)
            let text = idx == diff.lines.count - 1 ? line.text : line.text + "\n"
            body.append(
                NSAttributedString(
                    string: text,
                    attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para]
                )
            )
        }
        return body
    }

    // MARK: - Actions

    @objc private func copyDiff() {
        guard let diff = lastDiff else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diff.rawDiff, forType: .string)
        copyButton.image = SymbolImageCache.image(
            "checkmark", accessibilityDescription: nil, pointSize: 11, weight: .medium)
        copyButton.contentTintColor = lastTheme.map { NSColor($0.status.success.foreground) } ?? .systemGreen
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.copyButton.image = SymbolImageCache.image(
                "doc.on.doc", accessibilityDescription: L("Copy"), pointSize: 11, weight: .medium)
            self.copyButton.contentTintColor = self.lastTheme.map { NSColor($0.text.tertiary) }
        }
    }

    // MARK: - File history

    private func refreshHistoryState() {
        guard let setId = historySetId else { return }
        Task { @MainActor [weak self] in
            let journal = FileChangeJournal.shared
            let set = await journal.changeSet(id: setId)
            let undo: FileChangeSet?
            if let set {
                undo = await journal.activeRevert(of: setId, sessionId: set.sessionId)
            } else {
                undo = nil
            }
            guard let self, self.historySetId == setId else { return }
            self.historySessionId = set?.sessionId
            self.historyStatus = set?.status
            self.historyUndoSetId = undo?.id
            if let theme = self.lastTheme, let diff = self.lastDiff {
                self.applyHeader(diff: diff, theme: theme)
                self.applyHistoryControls(theme: theme)
            }
        }
    }

    private func applyHistoryControls(theme: any ThemeProtocol) {
        let tracked = historySetId != nil && historySessionId != nil
        let status = tracked ? historyStatus : nil
        let title: String?
        switch status {
        case .reverted: title = historyUndoSetId == nil ? nil : L("Undo")
        case .applied, .partiallyReverted: title = L("Revert")
        default: title = nil
        }
        viewButton.isHidden = status == nil
        viewButton.contentTintColor = NSColor(theme.text.tertiary)
        revertButton.isHidden = title == nil
        revertButton.isEnabled = !historyBusy
        guard let title else { return }
        let scoped = theme.catalogFamily(38, enabled: revertButton.isEnabled)
        let styled = NSAttributedString(
            string: title,
            attributes: ActivityText.attributes(38, "caption", color: NSColor(scoped.text.secondary), theme: scoped))
        if revertButton.attributedTitle != styled { revertButton.attributedTitle = styled }
        revertButton.toolTip =
            status == .reverted
            ? L("Put this change back")
            : L("Restore the file to how it was before this change")
    }

    @objc private func openInPanel() {
        guard let setId = historySetId, let sessionId = historySessionId else { return }
        FileChangeSummaryStore.requestPanel(sessionId: sessionId, focusing: setId)
    }

    @objc private func revertOrUndo() {
        guard !historyBusy, let setId = historySetId, let sessionId = historySessionId else { return }
        historyBusy = true
        revertButton.isEnabled = false
        let undoSetId = historyStatus == .reverted ? historyUndoSetId : nil
        Task { @MainActor [weak self] in
            let journal = FileChangeJournal.shared
            let scope: FileChangeJournal.RevertScope = .set(undoSetId ?? setId)
            // Anything that needs a decision (files edited since, snapshots
            // unavailable) goes through the inspector's confirmation flow.
            let preview = await journal.previewRevert(scope, sessionId: sessionId)
            var needsPanel = preview.conflictCount > 0 || preview.unrestorableCount > 0
            if !needsPanel {
                let summary = await journal.revert(scope, sessionId: sessionId)
                needsPanel = !summary.isClean
            }
            guard let self else { return }
            self.historyBusy = false
            if needsPanel { self.openInPanel() }
            self.refreshHistoryState()
        }
    }
}
