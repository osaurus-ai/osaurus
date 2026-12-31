//
//  NativeThinkingView.swift
//  osaurus
//
//  Pure AppKit thinking/reasoning disclosure row. AppKit rather than SwiftUI,
//  so table cells need no NSHostingView and expand/collapse height changes stay
//  local to the coordinator.
//
//  Self-sizing: the view owns a selfHeight constraint (priority 750) so it can
//  report the correct height to the coordinator without a bottomAnchor pin to the cell.
//

import AppKit

// MARK: - NativeThinkingView

final class NativeThinkingView: NSView {

    // MARK: Subviews

    private let header = ActivityHeaderView()
    private let contentContainer = NSView()
    private var markdownView: NativeMarkdownView?

    var linkContextProvider: (() -> ChatLinkContext)? {
        didSet { markdownView?.linkContextProvider = linkContextProvider }
    }

    // MARK: Layout

    private var selfHeight: NSLayoutConstraint?
    private var contentLeading: NSLayoutConstraint?
    private var contentTrailing: NSLayoutConstraint?
    private var contentTop: NSLayoutConstraint?
    private let heightAnimation = DisclosureHeightAnimation()
    private var metrics = ActivityRowMetrics.thinking(CustomizableTheme.light())

    // MARK: State

    private var isExpanded = false
    private var currentWidth: CGFloat = 0
    /// Block this view was last configured for. Expansion only animates within
    /// the same block — a fresh or recycled cell arriving mid-stream must snap
    /// to its state.
    private var configuredBlockId: String?

    // MARK: Callbacks

    var onHeightChanged: (() -> Void)?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let h = hit {
            // `contentContainer` can return itself for transparent gaps; route into markdown for selection
            if h === contentContainer && isExpanded, let mdv = markdownView {
                let p = convert(point, to: mdv)
                return mdv.hitTest(p) ?? h
            }
            return h
        }
        guard isExpanded, let mdv = markdownView else { return nil }
        let p = convert(point, to: mdv)
        return mdv.hitTest(p)
    }

    // MARK: Configure

    func configure(
        thinking: String,
        width: CGFloat,
        isStreaming: Bool,
        isExpanded: Bool,
        duration: TimeInterval?,
        theme: any ThemeProtocol,
        blockId: String,
        sessionRedactions: [String: String] = [:],
        onToggle: @escaping () -> Void,
        onHeightChanged: @escaping () -> Void
    ) {
        let theme = theme.catalogFamily(33)
        heightAnimation.isConfiguring = true
        metrics = .thinking(theme)
        header.onTap = onToggle
        self.onHeightChanged = onHeightChanged
        currentWidth = width

        let isSameBlock = configuredBlockId == blockId
        if !isSameBlock { heightAnimation.cancel() }
        // Same-block collapsed → expanded: fade the reasoning in instead of
        // popping (cell recycling and streaming reconfigures must not fade).
        let expandTransition = isSameBlock && isExpanded && !self.isExpanded
        let toggled = isSameBlock && isExpanded != self.isExpanded
        self.isExpanded = isExpanded
        configuredBlockId = blockId

        // Present tense while reasoning streams, then past tense with the
        // elapsed time when known. The streaming text is deliberately a
        // separate catalog key from the mode label `thinking.mode.label`
        // (#2621).
        let title =
            isStreaming
            ? L("Thinking")
            : duration.map { "\(L("Thought for")) \(ActivityText.duration($0))" } ?? L("Thought")
        header.setIcon("brain", color: NSColor(isStreaming ? theme.text.secondary : theme.text.tertiary))
        header.setTitle(title, running: isStreaming, family: 33, theme: theme)
        header.setExpanded(isExpanded)
        applyLayout(theme)

        // A collapse in motion keeps the reasoning drawn until it finishes.
        let showsContent = isExpanded || toggled || heightAnimation.isRunning
        contentContainer.isHidden = !showsContent

        if isExpanded {
            let mdv = ensureMarkdownView()
            mdv.configure(
                text: thinking,
                width: contentWidth,
                theme: theme,
                cacheKey: "\(blockId)-thinking",
                isStreaming: isStreaming
            )
            // Reasoning text is assistant-side restored content
            // (the unscrubber rewrote any placeholders before the
            // string reached this view), so direction is always
            // `.inbound`. Empty `sessionRedactions` short-circuits
            // inside the highlighter so non-Privacy chats stay
            // allocation-free.
            mdv.setRedactionHighlights(
                RedactionHighlight.buildDictionary(
                    from: sessionRedactions,
                    direction: .inbound
                ),
                theme: theme
            )
            mdv.onHeightChanged = { [weak self] in self?.applyHeight() }
        }

        // After the markdown view exists: on a first-ever expand it is only
        // created above.
        if expandTransition { ExpandFade.run(contentContainer) }

        heightAnimation.isConfiguring = false
        if toggled {
            heightAnimation.run(
                on: self,
                from: selfHeight?.constant ?? measuredHeight(),
                target: { [weak self] in self?.measuredHeight() ?? 0 },
                apply: { [weak self] in self?.setHeight($0) },
                finish: { [weak self] in
                    guard let self, !self.isExpanded else { return }
                    self.contentContainer.isHidden = true
                }
            )
        } else {
            applyHeight()
        }
    }

    // MARK: Measured height (used by cell coordinator)

    private var contentWidth: CGFloat {
        max(1, currentWidth - metrics.contentLeading - metrics.contentTrailing)
    }

    func measuredHeight() -> CGFloat {
        guard isExpanded, let mdv = markdownView else { return metrics.height }
        return metrics.height + metrics.contentTopGap + mdv.measuredHeight(for: contentWidth)
            + metrics.contentBottomPadding
    }

    // MARK: - Private

    /// Height the view occupies now: mid-disclosure the animated value.
    func displayedHeight() -> CGFloat { heightAnimation.height(measured: measuredHeight()) }

    private func applyHeight() {
        guard !heightAnimation.holdsHeight else { return }
        setHeight(measuredHeight())
    }

    private func setHeight(_ height: CGFloat) {
        selfHeight?.constant = height
        onHeightChanged?()
    }

    private func applyLayout(_ theme: any ThemeProtocol) {
        metrics.applySurface(
            to: layer, fill: AgentContentSurfaceAssignments.rowFill(33, "reasoningCard", theme), theme: theme)
        contentContainer.layer?.backgroundColor =
            AgentContentSurfaceAssignments.rowFill(33, "reasoningContent", theme)?.cgColor
        header.apply(
            metrics: metrics,
            fill: AgentContentSurfaceAssignments.rowFill(
                33, "reasoningHeader", theme, state: isExpanded ? "selected" : "background"),
            hoverFill: NSColor(AgentContentSurfaceAssignments.color(33, "reasoningHeader", theme, state: "hover")),
            theme: theme)
        contentLeading?.constant = metrics.contentLeading
        contentTrailing?.constant = -metrics.contentTrailing
        contentTop?.constant = metrics.contentTopGap

        let layoutKey = ThinkingInspectionStyle.key + "elements.layout."
        catalogAssignmentTarget(
            [AgentContentSurfaceAssignments.key(33, "reasoningCard")], name: "Reasoning card", theme: theme)
        header.catalogAssignmentTarget(
            ["headerPaddingX", "headerPaddingY", "headerIconGap"].map { layoutKey + $0 }
                + ["background", "hover", "selected"].map {
                    AgentContentSurfaceAssignments.key(33, "reasoningHeader", $0)
                },
            name: "Reasoning header", theme: theme)
        contentContainer.catalogAssignmentTarget(
            ["contentPaddingX", "contentTopGap", "contentBottomPadding"].map { layoutKey + $0 }
                + [AgentContentSurfaceAssignments.key(33, "reasoningContent")],
            name: "Expanded reasoning content", theme: theme)
    }

    private func buildViews() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        addSubview(header)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.wantsLayer = true
        contentContainer.isHidden = true
        addSubview(contentContainer)

        // self sizing height constraint (priority 750, overridden by external bottomAnchor if present)
        let height = heightAnchor.constraint(equalToConstant: metrics.height)
        height.priority = NSLayoutConstraint.Priority(rawValue: 750)
        selfHeight = height
        let leading = contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor)
        contentLeading = leading
        let trailing = contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor)
        contentTrailing = trailing
        let top = contentContainer.topAnchor.constraint(equalTo: header.bottomAnchor)
        contentTop = top

        NSLayoutConstraint.activate([
            height, leading, trailing, top,
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),
        ])
    }

    private func ensureMarkdownView() -> NativeMarkdownView {
        if let mdv = markdownView { return mdv }
        let mdv = NativeMarkdownView()
        mdv.translatesAutoresizingMaskIntoConstraints = false
        mdv.linkContextProvider = linkContextProvider
        contentContainer.addSubview(mdv)
        NSLayoutConstraint.activate([
            mdv.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            mdv.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            mdv.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            mdv.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
        markdownView = mdv
        return mdv
    }
}
