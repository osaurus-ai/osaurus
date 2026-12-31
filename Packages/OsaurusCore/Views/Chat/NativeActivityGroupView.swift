//
//  NativeActivityGroupView.swift
//  osaurus
//
//  Pure AppKit rollup for a run of consecutive activity: thinking, tool calls,
//  file changes and the pending call. Collapsed it is a single row, either
//  what the run is doing now ("Writing index.html") or what it did ("Worked
//  for 12s · index.html +48 −24"). Expanded it stacks the run's individual
//  rows beside a guide line; their own expansion keeps working through the
//  shared expandedIds set.
//
//  Self-sizing: owns a selfHeight constraint (priority 750) like
//  NativeThinkingView so it reports height to the coordinator without a
//  bottomAnchor pin to the cell.
//

import AppKit

final class NativeActivityGroupView: NSView {

    // MARK: Subviews

    private let header = ActivityHeaderView()
    /// Shown while the group is expanded — expands every step inside the
    /// group (in batches, see `expandAllTapped`).
    private let expandAllButton = NSButton()
    private let contentContainer = NSView()
    private let guideLine = NSView()
    private let childStack = NSStackView()

    // MARK: Layout

    private var selfHeight: NSLayoutConstraint?
    private var contentTop: NSLayoutConstraint?
    private var guideCenter: NSLayoutConstraint?
    private var childLeading: NSLayoutConstraint?
    private var childTrailing: NSLayoutConstraint?
    private let heightAnimation = DisclosureHeightAnimation()
    private var metrics = ActivityRowMetrics.group(CustomizableTheme.light())

    // MARK: State

    private(set) var isExpanded = false
    private var currentWidth: CGFloat = 0
    /// Expansion only animates within the same block, never on cell
    /// recycling (mirrors NativeThinkingView).
    private var configuredBlockId: String?
    /// Child views keyed by their block id, reused across reconfigures so
    /// streaming appends don't rebuild (and re-animate) existing children.
    private var childViews: [String: NSView] = [:]
    private var childOrder: [String] = []
    /// Last configured children/expansion — the expand-all action needs the
    /// per-step toggle ids and which of them are still collapsed.
    private var lastChildren: [ContentBlock] = []
    private var lastExpandedIds: Set<String> = []
    private var onToggleChild: ((String) -> Void)?
    /// Invalidates in-flight expand-all batches on collapse/teardown.
    private var expandAllGeneration = 0
    /// Results are written once per call, and deciding whether one is an
    /// error parses it, so verdicts are kept by call id and byte length.
    private var errorVerdicts: [String: (bytes: Int, isError: Bool)] = [:]

    // MARK: Callbacks

    var onHeightChanged: (() -> Void)?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Configure

    /// `title` replaces the "Worked for" text, for a row whose content the
    /// table shows below it instead of in here.
    func configure(
        children: [ContentBlock],
        title: String? = nil,
        isSaving: Bool = false,
        expandedIds: Set<String>,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool,
        blockId: String,
        sessionRedactions: [String: String],
        onToggleChild: @escaping (String) -> Void,
        onToggle: @escaping () -> Void,
        onHeightChanged: @escaping () -> Void
    ) {
        let theme = theme.catalogFamily(34)
        heightAnimation.isConfiguring = true
        metrics = .group(theme)
        header.onTap = onToggle
        self.onHeightChanged = onHeightChanged
        self.onToggleChild = onToggleChild
        currentWidth = width
        lastChildren = children
        lastExpandedIds = expandedIds

        let expanded = expandedIds.contains(blockId)
        let isSameBlock = configuredBlockId == blockId
        if !isSameBlock {
            heightAnimation.cancel()
            errorVerdicts = [:]
        }
        // Same-block collapsed → expanded: fade the children in instead of
        // popping (cell recycling and streaming reconfigures must not fade).
        let expandTransition = isSameBlock && expanded && !isExpanded
        let toggled = isSameBlock && expanded != isExpanded
        isExpanded = expanded
        configuredBlockId = blockId

        if let title {
            configureHeader(title: title, isSaving: isSaving, theme: theme)
        } else {
            configureHeader(children: children, isStreaming: isStreaming, theme: theme)
        }
        applyLayout(theme)

        // A collapse in motion keeps the children drawn until it finishes.
        let showsContent = !children.isEmpty && (expanded || toggled || heightAnimation.isRunning)
        contentContainer.isHidden = !showsContent

        if expanded {
            configureChildren(
                children,
                expandedIds: expandedIds,
                theme: theme,
                isStreaming: isStreaming,
                sessionRedactions: sessionRedactions,
                onToggleChild: onToggleChild
            )
        } else if !showsContent {
            // Collapsed: drop child views so a huge expanded run doesn't keep
            // its markdown/tool layers alive off-screen.
            tearDownChildren()
        }

        // After the children are built: the fade walks the child stack.
        if expandTransition { ExpandFade.run(childStack) }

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
                    self.tearDownChildren()
                }
            )
        } else {
            applyHeight()
        }
    }

    // MARK: - Header

    /// The row of a folded topic: its turns follow it in the table.
    private func configureHeader(title: String, isSaving: Bool, theme: any ThemeProtocol) {
        header.setIcon(
            isSaving ? "tray.and.arrow.down" : "tray.full",
            color: NSColor(isSaving ? theme.text.secondary : theme.text.tertiary))
        header.setTitle(title, running: isSaving, family: 34, property: "heading", theme: theme)
        header.setDetail(nil)
        header.setToolTip(nil)
        header.setExpanded(isExpanded)
        if !expandAllButton.isHidden { expandAllButton.isHidden = true }
    }

    private func configureHeader(children: [ContentBlock], isStreaming: Bool, theme: any ThemeProtocol) {
        let liveTitle = ContentBlock.liveActivityTitle(of: children, isStreaming: isStreaming)
        let total = Self.totalDuration(of: children)
        let title =
            liveTitle ?? (total > 0 ? "\(L("Worked for")) \(ActivityText.duration(total))" : L("Worked"))
        header.setIcon("sparkles", color: NSColor(liveTitle == nil ? theme.text.tertiary : theme.text.secondary))
        header.setTitle(title, running: liveTitle != nil, family: 34, property: "heading", theme: theme)

        var detail = ActivityDetail(family: 34, theme: theme)
        // While the run works, the title already says what matters.
        if liveTitle == nil {
            if let files = ContentBlock.activityFileSummary(of: children) {
                detail.add(files.fileName ?? L("\(files.fileCount) files"))
                detail.addCounts(added: files.added, removed: files.removed)
            }
            let failed = failedCount(in: children)
            if failed > 0 { detail.add(L("\(failed) failed"), color: NSColor(theme.status.error.foreground)) }
        }
        header.setDetail(detail.text)
        let steps = ContentBlock.activityStepCount(of: children)
        header.setToolTip(steps == 1 ? L("1 step") : "\(steps) \(L("steps"))")
        header.setExpanded(isExpanded)

        // Expand All / Collapse All while the group is open: expand when any
        // step is still collapsed, collapse once everything is open.
        let toggleIds = Self.stepToggleIds(of: children)
        let hidesExpandAll = !isExpanded || toggleIds.isEmpty
        if expandAllButton.isHidden != hidesExpandAll { expandAllButton.isHidden = hidesExpandAll }
        guard !hidesExpandAll else { return }
        let allStepsExpanded = toggleIds.allSatisfy { lastExpandedIds.contains($0) }
        let buttonTitle = NSAttributedString(
            string: allStepsExpanded ? L("Collapse All") : L("Expand All"),
            attributes: ActivityText.attributes(34, "caption", color: NSColor(theme.text.tertiary), theme: theme))
        // Rewriting a button's title ends a click in progress.
        guard expandAllButton.attributedTitle != buttonTitle else { return }
        expandAllButton.attributedTitle = buttonTitle
        expandAllButton.toolTip = allStepsExpanded ? L("Collapse all steps") : L("Expand all steps")
        expandAllButton.setAccessibilityLabel(expandAllButton.toolTip ?? "")
    }

    private func failedCount(in children: [ContentBlock]) -> Int {
        children.reduce(0) { count, child in
            guard case let .toolCallGroup(calls) = child.kind else { return count }
            return count + calls.filter { isError($0) }.count
        }
    }

    private func isError(_ call: ToolCallItem) -> Bool {
        guard let result = call.result else { return false }
        let bytes = result.utf8.count
        if let known = errorVerdicts[call.call.id], known.bytes == bytes { return known.isError }
        let verdict = ToolEnvelope.isError(result)
        errorVerdicts[call.call.id] = (bytes, verdict)
        return verdict
    }

    private func applyLayout(_ theme: any ThemeProtocol) {
        metrics.applySurface(
            to: layer, fill: AgentContentSurfaceAssignments.rowFill(34, "activityCard", theme), theme: theme)
        contentContainer.layer?.backgroundColor =
            AgentContentSurfaceAssignments.rowFill(34, "activityContent", theme)?.cgColor
        header.apply(
            metrics: metrics,
            fill: AgentContentSurfaceAssignments.rowFill(
                34, "activityHeader", theme, state: isExpanded ? "selected" : "background"),
            hoverFill: NSColor(AgentContentSurfaceAssignments.color(34, "activityHeader", theme, state: "hover")),
            theme: theme)
        guideLine.layer?.backgroundColor = NSColor(theme.border.subtle).cgColor
        contentTop?.constant = metrics.contentTopGap
        guideCenter?.constant = metrics.iconCenterX
        childLeading?.constant = childInsets.leading
        childTrailing?.constant = -childInsets.trailing
        childStack.spacing = metrics.childGap

        let layoutKey = ActivityInspectionStyle.key + "elements.layout."
        catalogAssignmentTarget(
            [AgentContentSurfaceAssignments.key(34, "activityCard")], name: "Grouped activity card", theme: theme)
        header.catalogAssignmentTarget(
            ["headerPaddingX", "headerPaddingY", "headerIconGap"].map { layoutKey + $0 }
                + ["background", "hover", "selected"].map {
                    AgentContentSurfaceAssignments.key(34, "activityHeader", $0)
                },
            name: "Grouped activity header", theme: theme)
        contentContainer.catalogAssignmentTarget(
            ["contentPaddingX", "contentTopGap", "contentBottomPadding", "childGap"].map { layoutKey + $0 }
                + [AgentContentSurfaceAssignments.key(34, "activityContent")],
            name: "Grouped activity content", theme: theme)
    }

    /// Children carry their own hover outset, so a step's glyph lands on the
    /// group's text edge.
    private var childInsets: (leading: CGFloat, trailing: CGFloat) {
        (
            max(0, metrics.contentLeading - ActivityRowMetrics.hoverOutset),
            max(0, metrics.contentTrailing - ActivityRowMetrics.hoverOutset)
        )
    }

    private var childWidth: CGFloat { max(currentWidth - childInsets.leading - childInsets.trailing, 100) }

    // MARK: Measured height (used by cell coordinator)

    func measuredHeight() -> CGFloat {
        guard isExpanded, !childOrder.isEmpty else { return metrics.height }
        let contentH = childOrder.reduce(CGFloat(0)) { total, id in
            switch childViews[id] {
            case let view as NativeThinkingView: return total + view.displayedHeight()
            case let view as NativeToolCallGroupView: return total + view.measuredHeight()
            case let view as NativeFileDiffView: return total + view.displayedHeight()
            case let view as NativePendingToolCallView: return total + view.measuredHeight()
            default: return total
            }
        }
        return metrics.height + metrics.contentTopGap + contentH
            + childStack.spacing * CGFloat(max(0, childOrder.count - 1)) + metrics.contentBottomPadding
    }

    // MARK: - Children

    private static func makeChildView(for kind: ContentBlockKind) -> NSView? {
        switch kind {
        case .thinking: return NativeThinkingView()
        case .toolCallGroup: return NativeToolCallGroupView()
        case .fileDiff: return NativeFileDiffView()
        case .pendingToolCall: return NativePendingToolCallView()
        default: return nil
        }
    }

    private func configureChildren(
        _ children: [ContentBlock],
        expandedIds: Set<String>,
        theme: any ThemeProtocol,
        isStreaming: Bool,
        sessionRedactions: [String: String],
        onToggleChild: @escaping (String) -> Void
    ) {
        // Rearrange only when membership/order changed, and move only the
        // views that did: a step finishing swaps one row, and the others must
        // keep their hover, selection and running animations.
        if children.map(\.id) != childOrder {
            var kept: [String: NSView] = [:]
            var order: [String] = []
            for child in children {
                guard kept[child.id] == nil,
                    let view = childViews[child.id] ?? Self.makeChildView(for: child.kind)
                else { continue }
                kept[child.id] = view
                order.append(child.id)
            }
            for (id, view) in childViews where kept[id] == nil {
                childStack.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for (index, id) in order.enumerated() {
                guard let view = kept[id] else { continue }
                let arranged = childStack.arrangedSubviews
                if index < arranged.count, arranged[index] === view { continue }
                let isNew = view.superview == nil
                view.translatesAutoresizingMaskIntoConstraints = false
                childStack.insertArrangedSubview(view, at: index)
                if isNew { view.widthAnchor.constraint(equalTo: childStack.widthAnchor).isActive = true }
            }
            childViews = kept
            childOrder = order
        }

        let heightChanged: () -> Void = { [weak self] in self?.applyHeight() }
        for child in children {
            guard let view = childViews[child.id] else { continue }
            switch child.kind {
            case let .thinking(_, text, streaming, duration):
                (view as? NativeThinkingView)?.configure(
                    thinking: text,
                    width: childWidth,
                    isStreaming: streaming,
                    isExpanded: expandedIds.contains(child.id),
                    duration: duration,
                    theme: theme,
                    blockId: child.id,
                    sessionRedactions: sessionRedactions,
                    onToggle: { onToggleChild(child.id) },
                    onHeightChanged: heightChanged
                )
            case let .toolCallGroup(calls):
                (view as? NativeToolCallGroupView)?.configure(
                    calls: calls,
                    expandedIds: expandedIds,
                    width: childWidth,
                    theme: theme,
                    isStreaming: isStreaming,
                    onToggle: { id in onToggleChild(id) },
                    onHeightChanged: heightChanged
                )
            case let .fileDiff(diff):
                guard let diffView = view as? NativeFileDiffView else { continue }
                diffView.onToggleCollapse = { onToggleChild(child.id) }
                diffView.onHeightChanged = heightChanged
                diffView.configure(
                    diff: diff, collapsed: !expandedIds.contains(child.id), width: childWidth, theme: theme,
                    blockId: child.id)
            case let .pendingToolCall(toolName, _, argSize):
                (view as? NativePendingToolCallView)?.configure(toolName: toolName, argSize: argSize, theme: theme)
            default:
                break
            }
        }
    }

    private func tearDownChildren() {
        // Collapsing the group cancels any in-flight expand-all batches.
        expandAllGeneration += 1
        for v in childStack.arrangedSubviews {
            childStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        childViews = [:]
        childOrder = []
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

    private func buildViews() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        expandAllButton.target = self
        expandAllButton.action = #selector(expandAllTapped)
        expandAllButton.isHidden = true
        header.addAccessory(expandAllButton)
        addSubview(header)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.wantsLayer = true
        contentContainer.isHidden = true
        addSubview(contentContainer)

        guideLine.translatesAutoresizingMaskIntoConstraints = false
        guideLine.wantsLayer = true
        contentContainer.addSubview(guideLine)

        childStack.translatesAutoresizingMaskIntoConstraints = false
        childStack.orientation = .vertical
        childStack.alignment = .leading
        contentContainer.addSubview(childStack)

        let height = heightAnchor.constraint(equalToConstant: metrics.height)
        height.priority = NSLayoutConstraint.Priority(rawValue: 750)
        selfHeight = height
        let top = contentContainer.topAnchor.constraint(equalTo: header.bottomAnchor)
        contentTop = top
        let guide = guideLine.centerXAnchor.constraint(equalTo: contentContainer.leadingAnchor)
        guideCenter = guide
        let leading = childStack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor)
        childLeading = leading
        let trailing = childStack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor)
        childTrailing = trailing

        NSLayoutConstraint.activate([
            height, top, guide, leading, trailing,
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.topAnchor.constraint(equalTo: topAnchor),

            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor),

            guideLine.widthAnchor.constraint(equalToConstant: 1),
            guideLine.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            guideLine.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),

            childStack.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            // Bottom pin sizes the container to its children — without it the
            // container's frame resolves to zero height and hit testing culls
            // clicks on the (still-drawn) child rows.
            childStack.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
    }

    // MARK: - Expand all

    /// Toggle ids of every step in the group, in display order: a thinking
    /// or file child expands by its block id, a tool-call child by each call id.
    private static func stepToggleIds(of children: [ContentBlock]) -> [String] {
        children.flatMap { child -> [String] in
            switch child.kind {
            case .thinking: return [child.id]
            case let .toolCallGroup(calls): return calls.map { $0.call.id }
            case let .fileDiff(diff): return diff.isStreamingPreview ? [] : [child.id]
            default: return []
            }
        }
    }

    /// Expands every still-collapsed step, or — when everything is already
    /// open — collapses them all. Batched: each toggle triggers a cell
    /// reconfigure + row re-measure, so a run with dozens of steps would
    /// stutter if flipped in one burst. A few per tick keeps the table
    /// responsive and reads as a quick top-to-bottom cascade.
    @objc private func expandAllTapped() {
        let allIds = Self.stepToggleIds(of: lastChildren)
        let collapsed = allIds.filter { !lastExpandedIds.contains($0) }
        // Any collapsed step → expand those; none → collapse everything.
        let expanding = !collapsed.isEmpty
        let pending = expanding ? collapsed : allIds
        guard !pending.isEmpty, let toggle = onToggleChild else { return }

        expandAllGeneration += 1
        let generation = expandAllGeneration
        let batchSize = 3
        let batchInterval = 0.12

        for (batchIndex, start) in stride(from: 0, to: pending.count, by: batchSize).enumerated() {
            let batch = Array(pending[start ..< min(start + batchSize, pending.count)])
            DispatchQueue.main.asyncAfter(
                deadline: .now() + batchInterval * Double(batchIndex)
            ) { [weak self] in
                guard let self, self.expandAllGeneration == generation, self.isExpanded
                else { return }
                // Re-check against the latest expansion state — a step the
                // user flipped since the tap must not be toggled back the
                // other way.
                for id in batch
                where self.lastExpandedIds.contains(id) != expanding {
                    toggle(id)
                }
            }
        }
    }

    // MARK: - Aggregates

    /// Sum of the known child durations. Children without a recorded duration
    /// contribute nothing.
    static func totalDuration(of children: [ContentBlock]) -> TimeInterval {
        children.reduce(0) { acc, child in
            switch child.kind {
            case let .thinking(_, _, _, duration): return acc + (duration ?? 0)
            case let .toolCallGroup(calls):
                return acc + calls.reduce(0) { $0 + ($1.duration ?? 0) }
            case let .fileDiff(diff): return acc + (diff.duration ?? 0)
            default: return acc
            }
        }
    }
}
