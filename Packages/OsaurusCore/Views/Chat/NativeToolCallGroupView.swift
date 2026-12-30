//
//  NativeToolCallGroupView.swift
//  osaurus
//
//  Pure AppKit replacement for GroupedToolCallsContainerView + InlineToolCallView.
//  Zero NSHostingView overhead; uses CALayer for backgrounds/borders, NSStackView
//  for rows, and NativeMarkdownView for expanded content.
//
//  Expand state is passed externally (coordinator-owned), so toggling one row
//  only invalidates the single row's height — not the entire cell.
//

import AppKit
import Combine
import SwiftUI

// MARK: - JSON Formatting Utility

enum JSONFormatter {
    /// Single `JSONSerialization` parse; returns pretty text, or `nil` if `raw` is not JSON.
    static func prettyPrintedJSONIfValid(_ raw: String) -> String? {
        guard let data = raw.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data)
        else { return nil }

        if let dict = obj as? [String: Any], dict.isEmpty {
            return "{}"
        }

        guard
            let pretty = try? JSONSerialization.data(
                withJSONObject: obj,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ),
            let s = String(data: pretty, encoding: .utf8)
        else { return nil }
        return s
    }

    /// Pretty-print when valid JSON; otherwise returns `raw` unchanged.
    static func prettyJSON(_ raw: String) -> String {
        prettyPrintedJSONIfValid(raw) ?? raw
    }
}

// MARK: - Expand reveal

/// Reveal for freshly expanded disclosure content (tool rows, thinking
/// blocks, activity groups): the container's sections fade in top-to-bottom
/// with a slight drift, inside the time the row takes to open. No-op under
/// Reduce Motion.
enum ExpandFade {
    private static let duration: TimeInterval = 0.18
    private static let interval: TimeInterval = 0.02
    /// A long run must not still be fading in after the row has opened.
    private static let maxDelay: TimeInterval = 0.12

    static func run(_ view: NSView) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            view.alphaValue = 1
            return
        }
        // Freshly built content hasn't been laid out yet — resolve frames
        // first or the top-to-bottom sort below runs on zero rects.
        view.layoutSubtreeIfNeeded()
        // Non-flipped: higher y = higher on screen, so sort descending to
        // get visual top-to-bottom order.
        let parts = view.subviews.sorted { $0.frame.maxY > $1.frame.maxY }
        for (index, part) in parts.enumerated() {
            // `alphaValue` is a no-op on non-layer-backed views — these are
            // plain NSViews, so back them explicitly or the fade silently
            // doesn't render.
            part.wantsLayer = true
            part.alphaValue = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + min(maxDelay, interval * Double(index))) {
                [weak part] in
                guard let part else { return }
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = duration
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    part.animator().alphaValue = 1
                }
                drift(part, from: -4, duration: duration)
            }
        }
    }

    /// Presentational upward drift from `offset` points below rest (AppKit
    /// non-flipped: positive y is up). Layout and hit-testing see the view
    /// at rest throughout.
    private static func drift(_ view: NSView, from offset: CGFloat, duration: TimeInterval) {
        guard let layer = view.layer else { return }
        let drift = CABasicAnimation(keyPath: "transform.translation.y")
        drift.fromValue = offset
        drift.toValue = 0
        drift.duration = duration
        drift.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(drift, forKey: "expandFade.drift")
    }
}

// MARK: - Tool Category

/// Tool categories for icon selection
enum ToolCategory {
    case file
    case search
    case terminal
    case network
    case database
    case code
    case general

    var icon: String {
        switch self {
        case .file: return "folder.fill"
        case .search: return "magnifyingglass"
        case .terminal: return "terminal.fill"
        case .network: return "globe"
        case .database: return "cylinder.split.1x2.fill"
        case .code: return "curlybraces"
        case .general: return "gearshape.fill"
        }
    }


    static func from(toolName: String) -> ToolCategory {
        let name = toolName.lowercased()

        // File operations
        if name.contains("file") || name.contains("read") || name.contains("write")
            || name.contains("path") || name.contains("directory") || name.contains("folder")
        {
            return .file
        }

        // Search operations
        if name.contains("search") || name.contains("find") || name.contains("query")
            || name.contains("grep") || name.contains("lookup")
        {
            return .search
        }

        // Terminal/command operations
        if name.contains("terminal") || name.contains("command") || name.contains("exec")
            || name.contains("shell") || name.contains("run") || name.contains("bash")
        {
            return .terminal
        }

        // Network operations (includes mail/thread APIs)
        if name.contains("http") || name.contains("api") || name.contains("fetch")
            || name.contains("request") || name.contains("url") || name.contains("web")
            || name.contains("thread") || name.contains("mailbox") || name.contains("mail")
            || name.contains("messages")
        {
            return .network
        }

        // Database operations
        if name.contains("database") || name.contains("sql") || name.contains("db")
            || name.contains("query") || name.contains("table")
        {
            return .database
        }

        // Code operations
        if name.contains("code") || name.contains("edit") || name.contains("replace")
            || name.contains("refactor") || name.contains("lint")
        {
            return .code
        }

        return .general
    }
}

// MARK: - Preview Generator

/// Generates human-readable previews for JSON and text content
enum PreviewGenerator {
    /// The expanded ARGUMENTS body, cut at a line once it passes `limit`.
    /// A `workflow_draft` patch can carry whole prompts, and the markdown
    /// view lays the block out again on every streamed reconfigure.
    static func cappedArguments(_ text: String, limit: Int = 12_000) -> String {
        guard text.count > limit else { return text }
        var head = text.prefix(limit)
        if let lastBreak = head.lastIndex(of: "\n") { head = head[..<lastBreak] }
        return head + "\n… (\(text.count - head.count) more characters)"
    }

    /// Generate a preview for JSON arguments (object)
    static func jsonPreview(_ jsonString: String, maxLength: Int = 60) -> String? {
        guard let data = jsonString.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            !json.isEmpty
        else { return nil }

        var parts: [String] = []
        var totalLength = 0

        // Priority keys for preview
        let priorityKeys = ["path", "file", "file_path", "query", "url", "name", "command", "pattern", "content"]

        // Build preview string
        for key in priorityKeys {
            if let value = json[key] {
                let valueStr = formatValue(value)
                let part = "\(key): \(valueStr)"
                if totalLength + part.count > maxLength && !parts.isEmpty {
                    break
                }
                parts.append(part)
                totalLength += part.count + 2
            }
        }

        // If no priority keys found, use first few keys (sorted for stable ordering)
        if parts.isEmpty {
            for key in json.keys.sorted().prefix(3) {
                guard let value = json[key] else { continue }
                let valueStr = formatValue(value)
                let part = "\(key): \(valueStr)"
                if totalLength + part.count > maxLength && !parts.isEmpty {
                    break
                }
                parts.append(part)
                totalLength += part.count + 2
            }
        }

        // Add count if more parameters exist
        let remaining = json.count - parts.count
        if remaining > 0 {
            parts.append("+\(remaining) more")
        }

        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Generate a preview for result content (handles JSON arrays, objects, and plain text)
    static func resultPreview(_ text: String, maxLength: Int = 80) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Try to parse as JSON first
        if let data = trimmed.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data)
        {

            // Handle JSON array
            if let array = json as? [Any] {
                if array.isEmpty {
                    return "Empty array []"
                }
                // Describe array contents
                let itemDescriptions = array.prefix(3).map { formatValue($0) }
                let preview = itemDescriptions.joined(separator: ", ")
                let suffix = array.count > 3 ? " +\(array.count - 3) more" : ""
                let countLabel = array.count == 1 ? "1 item" : "\(array.count) items"
                let result = "[\(countLabel)] \(preview)\(suffix)"
                if result.count > maxLength {
                    return String(result.prefix(maxLength - 3)) + "..."
                }
                return result
            }

            // Handle JSON object
            if let dict = json as? [String: Any] {
                if dict.isEmpty {
                    return "Empty object {}"
                }
                // Use jsonPreview for objects
                if let preview = jsonPreview(trimmed, maxLength: maxLength) {
                    return preview
                }
                return dict.count == 1 ? "{1 key}" : "{\(dict.count) keys}"
            }
        }

        // Plain text - get first meaningful line
        let lines = trimmed.components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard let firstLine = lines.first else {
            return trimmed.isEmpty ? "Empty response" : trimmed
        }

        if firstLine.count <= maxLength {
            if lines.count > 1 {
                let remaining = lines.count - 1
                return remaining == 1
                    ? "\(firstLine) (+1 line)"
                    : "\(firstLine) (+\(remaining) lines)"
            }
            return firstLine
        }

        return String(firstLine.prefix(maxLength - 3)) + "..."
    }

    /// Format size for display
    static func formatSize(_ bytes: Int) -> String {
        if bytes < 1024 {
            return "\(bytes) B"
        } else if bytes < 1024 * 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        } else {
            return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
        }
    }

    /// Count lines in text
    static func lineCount(_ text: String) -> Int {
        text.components(separatedBy: "\n").count
    }

    private static func formatValue(_ value: Any) -> String {
        switch value {
        case let str as String:
            let clean = str.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            if clean.count > 30 {
                return String(clean.prefix(27)) + "..."
            }
            return clean
        case let num as NSNumber:
            return num.stringValue
        case let bool as Bool:
            return bool ? "true" : "false"
        case let arr as [Any]:
            return arr.count == 1 ? "[1 item]" : "[\(arr.count) items]"
        case let dict as [String: Any]:
            // Try to get a meaningful preview from the dict
            if let name = dict["title"] as? String ?? dict["name"] as? String {
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count > 25 {
                    return String(clean.prefix(22)) + "..."
                }
                return clean
            }
            return dict.count == 1 ? "{1 key}" : "{\(dict.count) keys}"
        default:
            return String(describing: value)
        }
    }
}


// MARK: - NativeToolCallGroupView

final class NativeToolCallGroupView: NSView {

    // MARK: Subviews

    private let rowStack = NSStackView()
    private var rowViews: [NativeToolCallRowView] = []

    var linkContextProvider: (() -> ChatLinkContext)? {
        didSet {
            for row in rowViews {
                row.linkContextProvider = linkContextProvider
            }
        }
    }

    /// pins group height — intrinsic alone is not always honored when only top is pinned to the cell.
    private var groupHeightConstraint: NSLayoutConstraint?

    // MARK: State

    /// Calls that have already faded in, so each does so exactly once and
    /// per-token reconfigures don't restart it.
    private var shownCallIds: Set<String> = []

    /// First call id of the group last shown: the group's identity. When the
    /// cell is reused for a different group it changes, and the history of
    /// what already faded in is dropped with it.
    private var lastFirstCallId: String?

    private struct GroupInputs: Equatable {
        let calls: [ToolCallItem]
        let expanded: [Bool]
        let width: CGFloat
        let themeFingerprint: Int
    }
    private var lastGroupInputs: GroupInputs?

    // MARK: Callbacks

    var onToggle: ((String) -> Void)?
    var onHeightChanged: (() -> Void)?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildViews()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Configure

    func configure(
        calls: [ToolCallItem],
        expandedIds: Set<String>,
        width: CGFloat,
        theme: any ThemeProtocol,
        isStreaming: Bool,
        onToggle: @escaping (String) -> Void,
        onHeightChanged: @escaping () -> Void
    ) {
        let theme = theme.catalogFamily(34)
        ActivityRowMetrics.tool(theme).applySurface(
            to: layer, fill: AgentContentSurfaceAssignments.rowFill(34, "toolCard", theme), theme: theme)
        catalogAssignmentTarget([AgentContentSurfaceAssignments.key(34, "toolCard")], name: "Tool result card", theme: theme)
        self.onToggle = onToggle
        self.onHeightChanged = onHeightChanged

        let inputs = GroupInputs(
            calls: calls,
            expanded: calls.map { expandedIds.contains($0.call.id) },
            width: width,
            themeFingerprint: theme.renderFingerprint
        )
        if inputs == lastGroupInputs, groupHeightConstraint != nil { return }
        lastGroupInputs = inputs

        while rowViews.count < calls.count {
            let row = NativeToolCallRowView()
            row.translatesAutoresizingMaskIntoConstraints = false
            row.linkContextProvider = linkContextProvider
            rowStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
            rowViews.append(row)
        }
        while rowViews.count > calls.count {
            let removed = rowViews.removeLast()
            rowStack.removeArrangedSubview(removed)
            removed.removeFromSuperview()
        }

        // Group identity = its first call id.
        if calls.first?.call.id != lastFirstCallId {
            shownCallIds = []
            lastFirstCallId = calls.first?.call.id
        }

        let innerWidth = max(0, width)
        for (index, item) in calls.enumerated() {
            let row = rowViews[index]
            // A call fades in once, the first time it appears running while
            // streaming. Gating on `isStreaming` + an unresolved result keeps
            // loaded chats and reuse static.
            let appears =
                isStreaming && item.result == nil && item.unobservedResult == nil
                && shownCallIds.insert(item.call.id).inserted
            row.configure(
                item: item,
                isExpanded: expandedIds.contains(item.call.id),
                width: innerWidth,
                theme: theme,
                fadesIn: appears
            ) { [weak self] in
                self?.onToggle?(item.call.id)
            } onHeightChanged: { [weak self] in
                self?.syncGroupHeight()
                self?.onHeightChanged?()
            }
        }
        syncGroupHeight()
    }

    /// The group's height is required, so it must follow every row change,
    /// not only a reconfigure, or a row resizing on its own is squeezed.
    private func syncGroupHeight() {
        let totalH = max(measuredHeight(), 1)
        if let c = groupHeightConstraint {
            guard c.constant != totalH else { return }
            c.constant = totalH
        } else {
            let c = heightAnchor.constraint(equalToConstant: totalH)
            c.priority = .required
            c.isActive = true
            groupHeightConstraint = c
        }
        invalidateIntrinsicContentSize()
    }

    // MARK: Measured height (used by cell coordinator)

    /// Height on screen, following any row's disclosure in motion.
    func measuredHeight() -> CGFloat {
        rowViews.reduce(0) { $0 + $1.displayedHeight() }
            + rowStack.spacing * CGFloat(max(0, rowViews.count - 1))
    }

    // provide intrinsic content size for auto layout
    override var intrinsicContentSize: NSSize {
        let height = measuredHeight()
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    // MARK: - Private

    private func buildViews() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        rowStack.orientation = .vertical
        rowStack.spacing = 0
        rowStack.distribution = .fill
        // default .center horizontally centers subviews in a vertical stack; keep rows flush left
        rowStack.alignment = .leading
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowStack.topAnchor.constraint(equalTo: topAnchor),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

// MARK: - NativeToolCallRowView

final class NativeToolCallRowView: NSView {

    // MARK: Subviews

    private let header = ActivityHeaderView()
    /// "Search settings" deep link shown on the collapsed header when a
    /// `web_search` / `search_and_extract` call failed (including the
    /// NO_RESULTS envelope) — first-time users otherwise never see the
    /// remediation hint, which is only in the model-facing result JSON.
    private let searchSettingsButton = NSButton()
    /// "N files changed" link on a collapsed completed row whose call
    /// changed files (shell commands, moves, deletes…); opens the File
    /// Changes inspector on that change set. Write/edit calls get the diff
    /// card instead.
    private let fileChangesButton = NSButton()
    /// Workflow calls: opens the run's workflow tab. Shares the link slot.
    private let openRunButton = NSButton()
    private let remedyButton = NSButton()
    private var workflowRemedy: WorkflowFailureRemedy?
    private var openRunID: UUID?
    private var openRunRetries = 0

    private struct ConfigureInputs: Equatable {
        let item: ToolCallItem
        let isExpanded: Bool
        let width: CGFloat
        let themeFingerprint: Int
    }
    private var lastConfigureInputs: ConfigureInputs?
    private var fileChangeSet: FileChangeSet?
    private var fileChangeLookupCallId: String?
    nonisolated(unsafe) private var fileChangeObservation: NSObjectProtocol?

    // Expanded content
    private let contentContainer = NSView()
    private let argumentsSectionTitle = NSTextField(labelWithString: L("ARGUMENTS"))
    private var resultSectionTitle: NSTextField?
    private var argsView: NativeMarkdownView?
    private var resultView: NativeMarkdownView?

    var linkContextProvider: (() -> ChatLinkContext)? {
        didSet {
            argsView?.linkContextProvider = linkContextProvider
            resultView?.linkContextProvider = linkContextProvider
        }
    }
    /// Cursor-style terminal pane. Mounts in two distinct cases:
    ///   1. .live(entry) — LiveExecRegistry has a running entry for
    ///      this row's tool-call-id. Streams chunks into the view,
    ///      shows [Terminate].
    ///   2. .completed(snapshot) — this row's tool is `sandbox_exec`
    ///      / `shell_run` and the envelope decoded successfully. The
    ///      view renders the static stdout+stderr through the same
    ///      chrome the live pane used.
    /// Mutually exclusive with `resultView` in the layout pin so we
    /// never double-pin contentContainer's bottom.
    private var terminalView: TerminalDisplayView?
    private var terminalBottomConstraint: NSLayoutConstraint?
    private var terminalHeightConstraint: NSLayoutConstraint?
    private var liveExecSubscription: AnyCancellable?
    /// Tool-call-id the live subscription is currently observing.
    /// Avoids re-subscribing on every layout-only `configure(item:)`
    /// pass for the same row.
    private var liveExecBoundCallId: String?
    /// Fixed height for the subagent feed pane (header + a few visible rows;
    /// the list scrolls internally). Kept constant so the row's
    /// `measuredHeight` is predictable as events stream in.
    private static let subagentPaneHeight: CGFloat = 220
    /// A browser run's pane also holds the page thumbnail above the step log.
    private static let browserPaneHeight: CGFloat = 340

    private static func paneHeight(forKindId kindId: String?) -> CGFloat {
        kindId == SubagentCapabilityRegistry.browserUse.id ? browserPaneHeight : subagentPaneHeight
    }
    /// Unified subagent activity feed pane. Mounts for ANY subagent row
    /// (spawn / image / computer_use) when
    /// `SubagentFeedRegistry` has a feed for this row's tool-call-id (live run
    /// or grace tail). A SwiftUI `SubagentFeedView` hosted in AppKit. Mutually
    /// exclusive with `terminalView` / `resultView` on the `contentContainer`
    /// bottom pin.
    private var subagentFeedHostingView: NSView?
    private var subagentFeedBottomConstraint: NSLayoutConstraint?
    private var subagentFeedHeightConstraint: NSLayoutConstraint?
    private var subagentFeedSubscription: AnyCancellable?
    private var subagentFeedBoundCallId: String?
    /// Tool-call id the hosted pane was built for; a reused row re-hosts
    /// when it is configured for a different call.
    private var subagentFeedHostedCallId: String?
    private var subagentFeedHostedKindId: String?
    /// pins contentContainer height for hit-testing; toggled when result section is shown
    private var contentBottomToArgs: NSLayoutConstraint?
    private var contentBottomToResult: NSLayoutConstraint?
    private var resultTitleTopToArgs: NSLayoutConstraint?
    private var resultViewTopToTitle: NSLayoutConstraint?

    // MARK: Self-sizing height constraint

    private var rowHeight: NSLayoutConstraint?
    private let heightAnimation = DisclosureHeightAnimation()

    // MARK: State

    private var isExpanded = false
    private var cachedArgs: String?
    /// Titles while the call runs and once it finished. Set in `configure`, so
    /// `applyStatus` (also fired by the TTS and MCP progress observers) can
    /// switch between them.
    private var runningTitle = ""
    private var finishedTitle = ""
    private var currentItemId: String = ""
    private var currentItem: ToolCallItem?
    private var currentWidth: CGFloat = 0
    private var lastConfiguredTheme: (any ThemeProtocol)?
    private var metrics = ActivityRowMetrics.tool(CustomizableTheme.light())
    private var contentLeading: NSLayoutConstraint?
    private var contentTrailing: NSLayoutConstraint?
    private var contentTop: NSLayoutConstraint?
    /// Headings and bodies start at the title's text edge; a theme can inset
    /// them further.
    private var sectionInset: CGFloat {
        let theme = lastConfiguredTheme ?? CustomizableTheme.light()
        let key = ActivityInspectionStyle.key
        return theme.catalogLayoutMetric(
            key + "elements.layout.toolInnerPaddingX",
            inheriting: theme.customizedMetric(key + "padding", stock: "space.12", fallback: 0))
    }
    private var sectionWidth: CGFloat {
        max(0, currentWidth - metrics.contentLeading - metrics.contentTrailing - 2 * sectionInset)
    }
    /// A section label sits closer to its own content than to the section above it.
    private var sectionTitleGap: CGFloat { metrics.contentTopGap / 2 }
    private var sectionGap: CGFloat { metrics.contentTopGap * 2 }
    private var sectionTitleHeight: CGFloat { ceil(argumentsSectionTitle.intrinsicContentSize.height) }
    private var argsViewTopToTitle: NSLayoutConstraint?
    /// `nonisolated(unsafe)` so deinit can read it; only ever set in
    /// init on the main actor.
    nonisolated(unsafe) private var ttsObservation: NSObjectProtocol?
    nonisolated(unsafe) private var mcpProgressObservation: NSObjectProtocol?

    // MARK: Callbacks

    var onHeightChanged: (() -> Void)?

    // MARK: Init

    override init(frame: NSRect) {
        super.init(frame: frame)
        buildViews()
        ttsObservation = NotificationCenter.default.addObserver(
            forName: .ttsPlaybackStateChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyStatus()
            }
        }
        mcpProgressObservation = NotificationCenter.default.addObserver(
            forName: .mcpToolProgressChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let callId = note.object as? String
            MainActor.assumeIsolated {
                guard let self, callId == self.currentItem?.call.id else { return }
                self.applyStatus()
            }
        }
        fileChangeObservation = NotificationCenter.default.addObserver(
            forName: .fileChangesDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.fileChangeLookupCallId = nil
                self?.refreshFileChangesLink()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let observation = ttsObservation {
            NotificationCenter.default.removeObserver(observation)
        }
        if let observation = fileChangeObservation {
            NotificationCenter.default.removeObserver(observation)
        }
        if let observation = mcpProgressObservation {
            NotificationCenter.default.removeObserver(observation)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let h = hit {
            if h === contentContainer && isExpanded {
                if let a = argsView {
                    let pa = convert(point, to: a)
                    if let inner = a.hitTest(pa) { return inner }
                }
                if let r = resultView, !r.isHidden {
                    let pr = convert(point, to: r)
                    if let inner = r.hitTest(pr) { return inner }
                }
            }
            return h
        }
        guard isExpanded else { return nil }
        let pc = convert(point, to: contentContainer)
        return contentContainer.hitTest(pc)
    }

    // MARK: Configure

    func configure(
        item: ToolCallItem,
        isExpanded: Bool,
        width: CGFloat,
        theme: any ThemeProtocol,
        fadesIn: Bool = false,
        onToggle: @escaping () -> Void,
        onHeightChanged: @escaping () -> Void
    ) {
        let theme = theme.catalogFamily(34)
        header.onTap = onToggle
        self.onHeightChanged = onHeightChanged
        // Streaming reconfigures the whole group on every sync. An unchanged
        // row must not be touched: rewriting its links ends a click in progress.
        let inputs = ConfigureInputs(
            item: item,
            isExpanded: isExpanded,
            width: width,
            themeFingerprint: theme.renderFingerprint
        )
        if inputs == lastConfigureInputs { return }
        lastConfigureInputs = inputs
        heightAnimation.isConfiguring = true
        self.currentWidth = width
        self.lastConfiguredTheme = theme
        metrics = .tool(theme)

        let isNew = item.call.id != currentItemId
        if isNew {
            stopRegistryObservation()
            heightAnimation.cancel()
        }
        let argumentsChanged = item.call.function.arguments != currentItem?.call.function.arguments
        if argumentsChanged { cachedArgs = nil }
        currentItemId = item.call.id
        currentItem = item
        let wasExpanded = self.isExpanded
        self.isExpanded = isExpanded

        configureTitle(item: item, isExpanded: isExpanded, theme: theme)

        if isNew {
            fileChangeLookupCallId = nil
            fileChangeSet = nil
            setHeaderLink(fileChangesButton, visible: false)
        }
        refreshFileChangesLink(expanded: isExpanded)
        if isNew { openRunRetries = 0 }
        refreshOpenRunLink()

        applyStatus()

        if fadesIn { header.fadeIn() }

        // Same-call collapsed → expanded: fade the details in instead of
        // popping (cell recycling and streaming reconfigures must not fade).
        let expandTransition = !isNew && isExpanded && !wasExpanded
        let toggled = !isNew && isExpanded != wasExpanded
        header.setExpanded(isExpanded)
        applyLayout(theme)

        let showsContent = isExpanded || toggled || heightAnimation.isRunning
        contentContainer.isHidden = !showsContent

        if isExpanded {
            applyToolDetailSectionHeading(to: argumentsSectionTitle, text: "ARGUMENTS", theme: theme)

            let rawArgs = item.call.function.arguments
            if isNew || argumentsChanged || cachedArgs == nil {
                let pretty = JSONFormatter.prettyJSON(rawArgs)
                cachedArgs = PreviewGenerator.cappedArguments(pretty.isEmpty ? rawArgs : pretty)
            }
            if let args = cachedArgs {
                let av = ensureArgsView()
                av.configure(
                    text: "```json\n\(args)\n```",
                    width: sectionWidth,
                    theme: theme,
                    cacheKey: "args-\(item.call.id)",
                    isStreaming: false
                )
                av.onHeightChanged = { [weak self] in self?.applyHeight() }
            }
            applyResultOrLiveState(width: width, theme: theme)
            // Subscribe so that grace-expiry / late-registration
            // transitions also trigger a re-decision. Subscription
            // dedups on toolCallId, so this is a no-op on the second
            // call for the same row.
            bindLiveOutputIfPresent(toolCallId: item.call.id)
            // Every expanded row watches the unified subagent feed registry so
            // spawn / image / computer_use rows mount the live
            // activity pane as the host registers and drops their feed.
            bindSubagentFeedIfPresent(toolCallId: item.call.id)
        }

        // Tear down panes when the row collapses; a collapse in motion keeps
        // them drawn until it finishes.
        if !showsContent { tearDownCollapsedContent() }

        // After the detail views exist: on a first-ever expand the sections
        // are only built above.
        if expandTransition { ExpandFade.run(contentContainer) }

        heightAnimation.isConfiguring = false
        if toggled {
            heightAnimation.run(
                on: self,
                from: rowHeight?.constant ?? measuredHeight(),
                target: { [weak self] in self?.measuredHeight() ?? 0 },
                apply: { [weak self] in self?.setHeight($0) },
                finish: { [weak self] in
                    guard let self, !self.isExpanded else { return }
                    self.contentContainer.isHidden = true
                    self.tearDownCollapsedContent()
                }
            )
        } else {
            applyHeight()
        }
    }

    private func tearDownCollapsedContent() {
        stopRegistryObservation()
        tearDownTerminalView()
        tearDownSubagentFeedView()
    }

    /// Sets the titles and details for `item`. The title says what the call
    /// does or did; opening the row adds the tool's technical name.
    private func configureTitle(item: ToolCallItem, isExpanded: Bool, theme: any ThemeProtocol) {
        let toolName = item.call.function.name
        // Subagent tools take their glyph from the capability registry (SSOT)
        // instead of the generic gear the substring categorizer would assign.
        glyph = SubagentCapabilityRegistry.iconName(forToolName: toolName) ?? ToolCategory.from(toolName: toolName).icon

        // A completed call that returned an error must not claim success.
        let failed = item.result.map { isErrorResult($0, callId: item.call.id) } ?? false
        let outcome = failed ? item.result.flatMap(ChatRunOutcome.classify(envelope:)) : nil
        finishedTitle = item.unobservedResult != nil
            ? "\(toolName) · \(L("Result not received"))"
            : outcome?.toolLabel ?? ToolDisplayName.friendly(
                for: toolName, running: false, arguments: item.call.function.arguments, failed: failed)
        runningTitle = ToolDisplayName.friendly(
            for: toolName, running: true, arguments: item.call.function.arguments)

        // A failed search (error or NO_RESULTS envelope) gets a visible
        // remediation link — the actionable "check Settings → Search"
        // hint otherwise lives only in the model-facing result JSON.
        let showSearchLink = failed && !isExpanded && ToolDisplayName.isSearchTool(toolName)
        if showSearchLink { setHeaderLinkTitle(searchSettingsButton, L("Search settings"), theme: theme) }
        setHeaderLink(searchSettingsButton, visible: showSearchLink)

        var detail = ActivityDetail(family: 34, theme: theme)
        if isExpanded { detail.add(toolName) }
        // Who served a completed search: Osaurus' hosted search, the user's
        // own provider, or the built-in scrapers.
        if !failed, ToolDisplayName.isSearchTool(toolName), let result = item.result {
            switch Self.searchSource(inToolResult: result) {
            case "premium": detail.add(L("Premium"), color: NSColor(theme.status.info.foreground))
            case "custom": detail.add(L("Your provider"))
            case "free": detail.add(L("Built-in"))
            default: break
            }
        }
        if let elapsed = item.duration { detail.add(ActivityText.duration(elapsed)) }
        // The Nth identical call (name + canonical args) this message. Without
        // it a looping model reads as N distinct productive steps. Slightly
        // brighter than the duration: a repeat is a signal, not metadata.
        if item.repeatCount > 1 { detail.add("×\(item.repeatCount)", color: NSColor(theme.text.secondary)) }
        if item.approvalSkip != nil { detail.add(L("Ran without asking")) }
        header.setDetail(detail.text)
        header.setToolTip(
            item.approvalSkip.map { L("Ran without an approval card.") + " " + $0.displayDetail })
    }

    private func applyLayout(_ theme: any ThemeProtocol) {
        let layoutKey = ActivityInspectionStyle.key + "elements.layout."
        header.catalogAssignmentTarget(
            ["toolHeaderPaddingX", "toolHeaderPaddingY", "toolHeaderIconGap"].map { layoutKey + $0 }
                + ["background", "hover", "selected"].map { AgentContentSurfaceAssignments.key(34, "toolHeader", $0) },
            name: "Tool result header", theme: theme)
        contentContainer.catalogAssignmentTarget(
            ["toolOuterPaddingX", "toolInnerPaddingX", "toolContentGap", "toolBottomPadding"].map { layoutKey + $0 }
                + [AgentContentSurfaceAssignments.key(34, "toolContent")],
            name: "Expanded tool arguments and result", theme: theme)
        contentContainer.layer?.backgroundColor =
            AgentContentSurfaceAssignments.rowFill(34, "toolContent", theme)?.cgColor
        header.apply(
            metrics: metrics,
            fill: AgentContentSurfaceAssignments.rowFill(
                34, "toolHeader", theme, state: isExpanded ? "selected" : "background"),
            hoverFill: NSColor(AgentContentSurfaceAssignments.color(34, "toolHeader", theme, state: "hover")),
            theme: theme)
        contentLeading?.constant = metrics.contentLeading
        contentTrailing?.constant = -metrics.contentTrailing
        contentTop?.constant = metrics.contentTopGap
        for c in contentContainer.constraints {
            let view = c.firstItem as? NSView
            if c.firstAttribute == .leading, c.secondItem as? NSView === contentContainer { c.constant = sectionInset }
            if c.firstAttribute == .trailing, c.secondItem as? NSView === contentContainer { c.constant = -sectionInset }
            if c.firstAttribute == .top, view !== argumentsSectionTitle { c.constant = sectionGap }
        }
        argsViewTopToTitle?.constant = sectionTitleGap
        resultViewTopToTitle?.constant = sectionTitleGap
    }

    // MARK: Measured height

    func measuredHeight() -> CGFloat {
        guard isExpanded else { return metrics.height }
        let sectionTitleH = sectionTitleHeight + sectionTitleGap
        let textW = sectionWidth
        let argsH = argsView?.measuredHeight(for: textW) ?? 0
        let resultH: CGFloat
        if let rv = resultView, !rv.isHidden {
            resultH = sectionGap + sectionTitleH + rv.measuredHeight(for: textW)
        } else {
            resultH = 0
        }
        // Live mode locks at maxBodyHeight; completed mode uses the
        // view's adaptive measured height (60–140pt body + 30pt header).
        let terminalH: CGFloat
        if let tv = terminalView {
            terminalH = sectionGap + tv.currentMeasuredHeight
        } else {
            terminalH = 0
        }
        let subagentH: CGFloat =
            subagentFeedHostingView != nil ? (sectionGap + Self.paneHeight(forKindId: subagentFeedHostedKindId)) : 0
        return metrics.height + metrics.contentTopGap + sectionTitleH + argsH + terminalH + subagentH + resultH
            + metrics.contentBottomPadding
    }

    // MARK: - Terminal pane bindings

    /// Re-evaluate which expanded section to show given the current
    /// `LiveExecRegistry` snapshot AND the tool name. Called from
    /// `configure(item:)` for the initial mount AND from the registry
    /// subscription closure on every entry-change tick.
    ///
    /// Routing:
    ///   - tool is running                    → mount terminal in
    ///                                         .live(entry) mode
    ///   - tool is shell (sandbox_exec/run)  + completed
    ///                                       → mount terminal in
    ///                                         .completed(snapshot) mode
    ///   - any other completed tool           → fall back to the
    ///                                         markdown result section
    /// Live → completed transitions carry the same view through both
    /// modes so the row chrome doesn't visually shift when streaming
    /// ends.
    private func applyResultOrLiveState(width: CGFloat, theme: any ThemeProtocol) {
        guard let item = currentItem else { return }

        // 0) Unified subagent feed: any row whose tool-call-id has a live
        //    (or grace-tail) `SubagentFeed` renders the shared activity pane.
        //    Drives spawn / image / computer_use live rows.
        //    Once the grace tail drops the live feed, a finished subagent
        //    run keeps its step log from the saved run log (the
        //    pane header carries the outcome and failure reason); other kinds
        //    fall through to the markdown summary.
        if let feed = SubagentFeedRegistry.shared.feed(for: item.call.id)
            ?? SubagentRunLogArchive.shared.feed(for: item.call.id)
        {
            tearDownResultSection()
            tearDownTerminalView()
            mountSubagentFeedView(feed: feed, theme: theme)
            return
        }
        tearDownSubagentFeedView()

        // 1) Live path takes priority while a tool is actively running.
        if let entry = LiveExecRegistry.shared.currentEntries()[item.call.id],
            entry.currentStatus() == .running
        {
            tearDownResultSection()
            mountTerminalView(mode: .live(entry), theme: theme)
            return
        }

        // 2) Completed shell tool → snapshot rendering through the
        //    same terminal chrome. The factory returns nil for non-
        //    shell tools and error envelopes, which then fall through
        //    to the markdown path below.
        if let result = item.result,
            let snapshot = TerminalSnapshot.from(toolResult: result, item: item)
        {
            tearDownResultSection()
            mountTerminalView(mode: .completed(snapshot), theme: theme)
            return
        }

        // 3) Markdown fallback for everything else.
        tearDownTerminalView()
        guard let result = item.result ?? item.unobservedResult?.localizedUnobservedResult else {
            tearDownResultSection()
            return
        }
        ensureResultSectionTitle(theme: theme).isHidden = false
        let rv = ensureResultView()
        rv.isHidden = false
        let textW = sectionWidth
        let resultMarkdown = Self.markdownForToolResultDisplay(
            result, toolName: item.call.function.name)
        rv.configure(
            text: resultMarkdown,
            width: textW,
            theme: theme,
            cacheKey: "result-\(item.call.id)",
            isStreaming: false
        )
        rv.onHeightChanged = { [weak self] in self?.applyHeight() }
        contentBottomToArgs?.isActive = false
        contentBottomToResult?.isActive = true
        applyHeight()
    }

    /// Subscribe to `LiveExecRegistry` and re-run `applyResultOrLiveState`
    /// on every entries snapshot. Handles three transitions:
    ///   - tool registers → live pane mounts
    ///   - tool unregisters mid-grace (rare) → falls through to static
    ///   - 60 s grace expires → falls through to static result if any
    ///
    /// Idempotent on the same id so layout-only re-configures don't
    /// re-subscribe.
    private func bindLiveOutputIfPresent(toolCallId: String) {
        if liveExecBoundCallId == toolCallId, liveExecSubscription != nil {
            return
        }
        liveExecSubscription?.cancel()
        liveExecBoundCallId = toolCallId

        liveExecSubscription = LiveExecRegistry.shared.entriesPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isExpanded, self.currentItemId == toolCallId,
                        let theme = self.lastConfiguredTheme else { return }
                    self.applyResultOrLiveState(width: self.currentWidth, theme: theme)
                }
            }
    }

    /// Lazily install (or reuse) a `TerminalDisplayView` and bind it
    /// in the given mode. The view itself decides between the live
    /// streaming path and the static snapshot render based on the
    /// passed `mode`.
    private func mountTerminalView(
        mode: TerminalDisplayView.Mode,
        theme: any ThemeProtocol
    ) {
        let view: TerminalDisplayView
        if let existing = terminalView {
            view = existing
        } else {
            view = TerminalDisplayView()
            view.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(view)
            let av = ensureArgsView()
            // The view itself needs an explicit height because its body
            // is an NSScrollView (no intrinsic size); without this the
            // layout solver gives it 0 height and the row reserves
            // space for nothing. We start at the live-mode max height
            // and adjust per-bind below for completed mode.
            let heightConst = view.heightAnchor.constraint(
                equalToConstant: TerminalDisplayView.liveModeMeasuredHeight()
            )
            terminalHeightConstraint = heightConst
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(
                    equalTo: contentContainer.leadingAnchor,
                    constant: sectionInset
                ),
                view.trailingAnchor.constraint(
                    equalTo: contentContainer.trailingAnchor,
                    constant: -sectionInset
                ),
                view.topAnchor.constraint(equalTo: av.bottomAnchor, constant: sectionGap),
                heightConst,
            ])
            let pin = contentContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor)
            terminalBottomConstraint = pin
            terminalView = view
        }
        // CRITICAL: this branch runs on EVERY mount — including the
        // "view already exists" path — because `applyResultOrLiveState`
        // → `tearDownResultSection` re-activates `contentBottomToArgs`
        // every tick. Two active bottom pins on `contentContainer`
        // (args AND live) would let Auto Layout silently pick whichever
        // gives the bigger height, and the textView pinned to the
        // shorter live constraint ends up clipped outside the visible
        // contentContainer region. Always swap pins atomically here.
        contentBottomToArgs?.isActive = false
        terminalBottomConstraint?.isActive = true
        view.bind(mode, theme: theme)
        // After bind, `currentMeasuredHeight` reflects the right size
        // for the mode we just bound in (live = locked maxBodyHeight,
        // completed = adaptive 60–140pt body).
        terminalHeightConstraint?.constant = view.currentMeasuredHeight
        applyHeight()
    }

    private func tearDownTerminalView() {
        guard let view = terminalView else { return }
        view.unbind()
        terminalBottomConstraint?.isActive = false
        terminalBottomConstraint = nil
        terminalHeightConstraint = nil
        view.removeFromSuperview()
        terminalView = nil
        // Restore args' bottom pin so contentContainer keeps a single
        // bottom anchor (otherwise the layout becomes ambiguous).
        contentBottomToArgs?.isActive = true
        applyHeight()
    }

    // MARK: - Unified subagent feed pane

    /// Subscribe to `SubagentFeedRegistry` and re-run `applyResultOrLiveState`
    /// on every snapshot so the shared activity pane mounts when the host
    /// registers a run's feed and falls through to the markdown summary once
    /// the grace tail drops it. Idempotent on the same id.
    private func bindSubagentFeedIfPresent(toolCallId: String) {
        if subagentFeedBoundCallId == toolCallId, subagentFeedSubscription != nil { return }
        subagentFeedSubscription?.cancel()
        subagentFeedBoundCallId = toolCallId
        subagentFeedSubscription = SubagentFeedRegistry.shared.feedsPublisher
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isExpanded, self.currentItemId == toolCallId,
                        let theme = self.lastConfiguredTheme else { return }
                    self.applyResultOrLiveState(width: self.currentWidth, theme: theme)
                }
            }
    }

    /// Observation belongs to the expanded row, including the interval before
    /// dispatch registers a terminal or feed. Removing a pane must not cancel
    /// the observer that will discover its replacement.
    private func stopRegistryObservation() {
        liveExecSubscription?.cancel()
        liveExecSubscription = nil
        liveExecBoundCallId = nil
        subagentFeedSubscription?.cancel()
        subagentFeedSubscription = nil
        subagentFeedBoundCallId = nil
    }

    /// Mount (or reuse) the SwiftUI feed pane for `feed`. Mirrors
    /// `mountTerminalView`'s constraint swap so `contentContainer` never has
    /// two active bottom pins.
    private func mountSubagentFeedView(feed: SubagentFeed, theme: any ThemeProtocol) {
        let host: NSView
        // Rows are reused across tool calls: a pane built for another call
        // (or for this call's live feed, now replaced by its saved log with
        // identical content) must not be shown for a different run.
        if subagentFeedHostingView != nil, subagentFeedHostedCallId != feed.toolCallId {
            removeSubagentFeedHost()
        }
        if let existing = subagentFeedHostingView {
            host = existing
        } else {
            let hosting = NSHostingView.embedded(rootView: HostedSubagentFeedView(feed: feed))
            hosting.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(hosting)
            let av = ensureArgsView()
            let heightConst = hosting.heightAnchor.constraint(
                equalToConstant: Self.paneHeight(forKindId: feed.kindId)
            )
            subagentFeedHeightConstraint = heightConst
            NSLayoutConstraint.activate([
                hosting.leadingAnchor.constraint(
                    equalTo: contentContainer.leadingAnchor,
                    constant: sectionInset
                ),
                hosting.trailingAnchor.constraint(
                    equalTo: contentContainer.trailingAnchor,
                    constant: -sectionInset
                ),
                hosting.topAnchor.constraint(equalTo: av.bottomAnchor, constant: sectionGap),
                heightConst,
            ])
            let pin = contentContainer.bottomAnchor.constraint(equalTo: hosting.bottomAnchor)
            subagentFeedBottomConstraint = pin
            subagentFeedHostingView = hosting
            subagentFeedHostedCallId = feed.toolCallId
            subagentFeedHostedKindId = feed.kindId
            host = hosting
        }
        // Swap pins atomically (see mountTerminalView for why).
        contentBottomToArgs?.isActive = false
        subagentFeedBottomConstraint?.isActive = true
        _ = host
        applyHeight()
    }

    private func tearDownSubagentFeedView() {
        guard subagentFeedHostingView != nil else { return }
        removeSubagentFeedHost()
        contentBottomToArgs?.isActive = true
        applyHeight()
    }

    /// Remove the hosted pane and its constraints, leaving the registry
    /// subscription intact (used when re-hosting for a different call).
    private func removeSubagentFeedHost() {
        guard let host = subagentFeedHostingView else { return }
        subagentFeedBottomConstraint?.isActive = false
        subagentFeedBottomConstraint = nil
        subagentFeedHeightConstraint = nil
        host.removeFromSuperview()
        subagentFeedHostingView = nil
        subagentFeedHostedCallId = nil
        subagentFeedHostedKindId = nil
    }

    // MARK: - Private

    /// JSON → fenced `json` block (pretty-printed). Anything else → raw markdown so prose/lists/**bold** render.
    ///
    /// Special case: a `ToolEnvelope` success result whose payload is a
    /// `{"text": "..."}` carrier renders as the prose verbatim (markdown).
    /// This keeps file_read / capability listings readable in the
    /// tool-call card instead of getting buried under a JSON wrapper.
    private static func markdownForToolResultDisplay(
        _ result: String, toolName: String = ""
    ) -> String {
        if ToolEnvelope.isError(result) {
            return markdownForErrorResult(result)
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        if let payload = ToolEnvelope.successPayload(result) as? [String: Any] {
            // osaurus_config plan/apply payloads are structured — render a
            // readable outcome list (with Settings deep-links for rows the
            // user must finish) instead of the raw JSON envelope.
            if toolName == "osaurus_config",
                let rendered = markdownForConfigResult(payload)
            {
                return rendered
            }
            // Directory listings are structured (`kind: "listing"`) — the
            // model acts on `entries`, but the UI renders a readable tree
            // from the same structure (presentation, not the model's input).
            if payload["kind"] as? String == "listing",
                let entries = payload["entries"] as? [[String: Any]]
            {
                let path = payload["path"] as? String ?? "."
                let truncated = payload["truncated"] as? Bool ?? false
                return markdownForListing(path: path, entries: entries, truncated: truncated)
            }
            // Filename-search results (`kind: "search"`) share the actionable
            // `entries[]` shape; render the candidate list like a listing.
            if payload["kind"] as? String == "search",
                let entries = payload["entries"] as? [[String: Any]]
            {
                let query = payload["query"] as? String ?? ""
                let truncated = payload["truncated"] as? Bool ?? false
                return markdownForSearch(query: query, entries: entries, truncated: truncated)
            }
            if let text = payload["text"] as? String {
                return text
            }
        }
        if let pretty = JSONFormatter.prettyPrintedJSONIfValid(trimmed) {
            return "```json\n\(pretty)\n```"
        }
        return trimmed
    }

    /// A failed envelope leads with its message, the part a person reads;
    /// the remaining fields follow as formatted JSON for diagnosis. Text
    /// errors (`[REJECTED] …`) and unparseable results stay verbatim.
    /// Internal (not private) so unit tests can pin the rendering contract.
    static func markdownForErrorResult(_ result: String) -> String {
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
            var payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return trimmed }
        var message = payload.removeValue(forKey: "message") as? String
        if message?.isEmpty ?? true, let error = payload["error"] as? String {
            message = error
            payload["error"] = nil
        }
        payload["ok"] = nil
        var parts: [String] = []
        if let message, !message.isEmpty { parts.append(message) }
        if !payload.isEmpty,
            let pretty = try? JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
            let details = String(data: pretty, encoding: .utf8)
        {
            parts.append("```json\n\(details)\n```")
        }
        return parts.isEmpty ? trimmed : parts.joined(separator: "\n\n")
    }

    /// Render an `osaurus_config` plan or apply payload as a readable
    /// outcome list. Apply results become per-target status lines with a
    /// `[Open … in Settings](osaurus://settings?tab=…)` link on rows the
    /// user must finish; plan results reuse the plan's own summary text.
    /// Returns nil when the payload doesn't match either shape (schema /
    /// export / templates fall through to the generic rendering).
    /// Internal (not private) so unit tests can pin the rendering contract.
    static func markdownForConfigResult(_ payload: [String: Any]) -> String? {
        // Apply: {"status": ..., "results": [{section, target, status, message}], notes}
        if let rows = payload["results"] as? [[String: Any]], !rows.isEmpty,
            rows.allSatisfy({ $0["section"] is String && $0["status"] is String })
        {
            var lines: [String] = []
            if let status = payload["status"] as? String {
                lines.append("**\(configTopLevelStatusLabel(status))**")
                lines.append("")
            }
            for row in rows {
                let section = row["section"] as? String ?? ""
                let target = row["target"] as? String ?? ""
                let status = row["status"] as? String ?? ""
                var line = "- \(configStatusSymbol(status)) \(section): **\(target)**"
                if let message = row["message"] as? String, !message.isEmpty {
                    line += " — \(message)"
                }
                if status == "needs_user_action" || status == "cancelled",
                    let tab = configSettingsTab(forSection: section)
                {
                    line += " [Open \(tab.label) in Settings](osaurus://settings?tab=\(tab.rawValue))"
                }
                lines.append(line)
            }
            if let notes = payload["notes"] as? [String], !notes.isEmpty {
                lines.append("")
                for note in notes { lines.append("_\(note)_") }
            }
            return lines.joined(separator: "\n")
        }
        // Plan: {"change_count": ..., "actions": [...], "summary": "..."}
        if payload["change_count"] != nil, let summary = payload["summary"] as? String {
            var text = "```\n\(summary)\n```"
            if let note = payload["note"] as? String, !note.isEmpty {
                text += "\n_\(note)_"
            }
            return text
        }
        return nil
    }

    private static func configTopLevelStatusLabel(_ status: String) -> String {
        switch status {
        case "applied": return "Applied"
        case "applied_downloads_running": return "Applied — downloads still running"
        case "partial": return "Partially applied"
        case "no_changes": return "No changes needed"
        default: return status
        }
    }

    private static func configStatusSymbol(_ status: String) -> String {
        switch status {
        case "done": return "✓"
        case "started": return "⏳"
        case "failed": return "✗"
        case "needs_user_action": return "⚠"
        case "cancelled": return "✗"
        default: return "•"
        }
    }

    /// Best-fit Settings tab for a config document section, used for the
    /// deep-link on rows the user must finish by hand.
    private static func configSettingsTab(forSection section: String) -> ManagementTab? {
        switch section {
        case "providers": return .providers
        // MCP servers are managed from the Tools tab's MCP section.
        case "mcp": return .tools
        case "models": return .models
        // Native plugins now live under the Tools tab.
        case "plugins": return .tools
        case "automations", "events", "schedules", "watchers": return .automations
        case "agents", "default_agent", "active_agent", "harness_runtimes": return .agents
        case "configurator": return .configurator
        case "tools": return .tools
        case "search_providers": return .search
        case "server": return .server
        case "memory": return .memory
        case "voice": return .voice
        case "chat": return .chat
        case "app": return .settings
        default: return nil
        }
    }

    /// Render a structured directory listing as an indented tree for display.
    /// Entry `path` values are relative to the working root (or absolute
    /// sandbox paths); we strip the listed root prefix and indent by the
    /// remaining depth so the card reads like a tree without the model ever
    /// seeing one.
    private static func markdownForListing(
        path: String,
        entries: [[String: Any]],
        truncated: Bool
    ) -> String {
        if entries.isEmpty {
            return "`\(path)` — (empty directory)"
        }
        let countLabel = entries.count == 1 ? "1 entry" : "\(entries.count) entries"
        var lines: [String] = ["`\(path)` — \(countLabel)"]
        let prefix: String = {
            guard path != ".", !path.isEmpty else { return "" }
            return path.hasSuffix("/") ? path : path + "/"
        }()
        for entry in entries {
            guard let entryPath = entry["path"] as? String else { continue }
            let isDir = (entry["type"] as? String) == "directory"
            var display = entryPath
            if !prefix.isEmpty, display.hasPrefix(prefix) {
                display = String(display.dropFirst(prefix.count))
            }
            let depth = max(0, display.components(separatedBy: "/").count - 1)
            let indent = String(repeating: "  ", count: depth)
            let leaf = (display as NSString).lastPathComponent
            lines.append("\(indent)- \(leaf)\(isDir ? "/" : "")")
        }
        if truncated {
            lines.append("… (listing truncated — use `file_search` to find a specific file)")
        }
        return lines.joined(separator: "\n")
    }

    /// Render a structured filename-search result (`kind: "search"`) as a flat
    /// candidate list. Mirrors `markdownForListing` but keyed on the query
    /// rather than a directory path; the model picks among the candidates.
    private static func markdownForSearch(
        query: String,
        entries: [[String: Any]],
        truncated: Bool
    ) -> String {
        if entries.isEmpty {
            return "No files matched `\(query)`"
        }
        let countLabel = entries.count == 1 ? "1 match" : "\(entries.count) matches"
        var lines: [String] = ["`\(query)` — \(countLabel)"]
        for entry in entries {
            guard let entryPath = entry["path"] as? String else { continue }
            let isDir = (entry["type"] as? String) == "directory"
            lines.append("- \(entryPath)\(isDir ? "/" : "")")
        }
        if truncated {
            lines.append("… (search truncated — narrow the path or use a more specific token)")
        }
        return lines.joined(separator: "\n")
    }

    /// Height the row occupies now: mid-disclosure the animated value.
    func displayedHeight() -> CGFloat { heightAnimation.height(measured: measuredHeight()) }

    private func applyHeight() {
        guard !heightAnimation.holdsHeight else { return }
        setHeight(measuredHeight())
    }

    private func setHeight(_ height: CGFloat) {
        rowHeight?.constant = height
        invalidateIntrinsicContentSize()
        onHeightChanged?()
    }

    private func buildViews() {
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        for (link, action) in [
            (searchSettingsButton, #selector(openSearchSettings)),
            (openRunButton, #selector(openWorkflowRun)),
            (remedyButton, #selector(applyWorkflowRemedy)),
            (fileChangesButton, #selector(openFileChanges)),
        ] {
            link.isHidden = true
            link.target = self
            link.action = action
            header.addAccessory(link)
        }
        addSubview(header)

        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.wantsLayer = true
        contentContainer.isHidden = true
        addSubview(contentContainer)

        argumentsSectionTitle.translatesAutoresizingMaskIntoConstraints = false
        argumentsSectionTitle.isEditable = false
        argumentsSectionTitle.isBordered = false
        argumentsSectionTitle.drawsBackground = false
        argumentsSectionTitle.alignment = .left
        contentContainer.addSubview(argumentsSectionTitle)

        NSLayoutConstraint.activate([
            argumentsSectionTitle.leadingAnchor.constraint(
                equalTo: contentContainer.leadingAnchor,
                constant: sectionInset
            ),
            argumentsSectionTitle.trailingAnchor.constraint(lessThanOrEqualTo: contentContainer.trailingAnchor),
            argumentsSectionTitle.topAnchor.constraint(equalTo: contentContainer.topAnchor),
        ])

        // self-sizing height constraint
        let height = heightAnchor.constraint(equalToConstant: metrics.height)
        height.priority = NSLayoutConstraint.Priority(rawValue: 750)
        rowHeight = height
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

    // MARK: - Header links

    /// Show or hide a header link. Writes only on change: reassigning an
    /// `NSButton`'s state while the mouse is down on it ends the click.
    private func setHeaderLink(_ link: NSButton, visible: Bool) {
        if link.isHidden == visible { link.isHidden = !visible }
    }

    private func setHeaderLinkTitle(_ link: NSButton, _ title: String, quiet: Bool = false, theme: any ThemeProtocol) {
        let styled = NSAttributedString(
            string: title,
            attributes: ActivityText.attributes(
                34, "caption", color: NSColor(quiet ? theme.text.tertiary : theme.text.link), theme: theme))
        if !link.attributedTitle.isEqual(to: styled) { link.attributedTitle = styled }
    }

    private func ensureArgsView() -> NativeMarkdownView {
        if let v = argsView { return v }
        let v = NativeMarkdownView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.linkContextProvider = linkContextProvider
        v.onHeightChanged = { [weak self] in self?.applyHeight() }
        contentContainer.addSubview(v)
        let top = v.topAnchor.constraint(equalTo: argumentsSectionTitle.bottomAnchor, constant: sectionTitleGap)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: sectionInset),
            v.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -sectionInset),
            top,
        ])
        argsViewTopToTitle = top
        argsView = v

        let pinArgs = contentContainer.bottomAnchor.constraint(equalTo: v.bottomAnchor)
        pinArgs.isActive = true
        contentBottomToArgs = pinArgs
        return v
    }

    private func ensureResultSectionTitle(theme: any ThemeProtocol) -> NSTextField {
        let resultLabel = L("RESULT")
        if let t = resultSectionTitle {
            applyToolDetailSectionHeading(to: t, text: resultLabel, theme: theme)
            return t
        }
        let t = NSTextField(labelWithString: resultLabel)
        t.translatesAutoresizingMaskIntoConstraints = false
        t.isEditable = false
        t.isBordered = false
        t.drawsBackground = false
        t.alignment = .left
        applyToolDetailSectionHeading(to: t, text: resultLabel, theme: theme)
        contentContainer.addSubview(t)
        let av = ensureArgsView()
        let top = t.topAnchor.constraint(equalTo: av.bottomAnchor, constant: sectionGap)
        top.isActive = true
        resultTitleTopToArgs = top
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: sectionInset),
            t.trailingAnchor.constraint(lessThanOrEqualTo: contentContainer.trailingAnchor),
        ])
        resultSectionTitle = t
        return t
    }

    private func ensureResultView() -> NativeMarkdownView {
        if let v = resultView { return v }
        // Lazily create args / result-title if missing (defensive against unexpected
        // call ordering during rapid cell reconfiguration or reuse).
        if resultSectionTitle == nil || argsView == nil {
            assertionFailure("ensureResultView: expected ensureResultSectionTitle to be called first")
            if argsView == nil {
                _ = ensureArgsView()
            }
            if resultSectionTitle == nil {
                _ = ensureResultSectionTitle(theme: lastConfiguredTheme ?? CustomizableTheme.light())
            }
        }
        guard let rt = resultSectionTitle else {
            // Should never reach here after the above, but return a detached view
            // rather than crashing in production.
            let v = NativeMarkdownView()
            resultView = v
            return v
        }
        let v = NativeMarkdownView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.linkContextProvider = linkContextProvider
        v.onHeightChanged = { [weak self] in self?.applyHeight() }
        contentContainer.addSubview(v)

        contentBottomToArgs?.isActive = false
        let pinResult = contentContainer.bottomAnchor.constraint(equalTo: v.bottomAnchor)
        pinResult.isActive = true
        contentBottomToResult = pinResult

        let topToTitle = v.topAnchor.constraint(equalTo: rt.bottomAnchor, constant: sectionTitleGap)
        topToTitle.isActive = true
        resultViewTopToTitle = topToTitle

        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: sectionInset),
            v.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -sectionInset),
        ])
        resultView = v
        return v
    }

    /// removes result UI so the args section can own `contentContainer.bottom` without conflicting constraints
    private func applyToolDetailSectionHeading(to field: NSTextField, text: String, theme: any ThemeProtocol) {
        // An all-caps eyebrow: micro bold, opened up so the capitals stay legible.
        var attributes = theme.textAttributes(.micro, color: NSColor(theme.text.tertiary))
        attributes[.font] = theme.nsFont(.micro, weight: .bold)
        attributes[.kern] = 0.8
        field.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
        ActivityInspectionStyle.label(field, property: "caption", theme: theme)
    }

    private func tearDownResultSection() {
        resultTitleTopToArgs?.isActive = false
        resultViewTopToTitle?.isActive = false
        resultTitleTopToArgs = nil
        resultViewTopToTitle = nil

        contentBottomToResult?.isActive = false
        contentBottomToResult = nil

        resultSectionTitle?.removeFromSuperview()
        resultSectionTitle = nil
        resultView?.removeFromSuperview()
        resultView = nil

        contentBottomToArgs?.isActive = true
    }

    /// Compact elapsed-time label: "320ms", "1.2s", or "1m 5s".
    /// A call is "running" while it has no result yet, or while a `speak` call
    /// is still playing its audio (matched via `TTSService.activeSpeakCallId`).
    private func isRunning(_ item: ToolCallItem) -> Bool {
        if item.unobservedResult != nil { return false }
        if item.result == nil { return true }
        return item.call.function.name == "speak"
            && TTSService.shared.activeSpeakCallId == item.call.id
    }

    /// Memoized `ToolEnvelope.isError` verdict. The sniff scans the whole result
    /// string, which gets expensive for large tool results, and the status color is
    /// recomputed on every cell (re)configure tick while a response streams. Results
    /// are write-once per call, so the verdict is keyed by (call id, byte length).
    private var cachedErrorVerdict: (callId: String, resultBytes: Int, isError: Bool)?

    /// Sniff the `search_source` classification a search tool stamped on its
    /// success payload. Substring scan (tolerating compact and pretty JSON)
    /// rather than a full decode — results can be large and this runs on the
    /// collapsed row only.
    static func searchSource(inToolResult result: String) -> String? {
        for source in ["premium", "custom", "free"] {
            if result.contains("\"search_source\":\"\(source)\"")
                || result.contains("\"search_source\" : \"\(source)\"")
                || result.contains("\"search_source\": \"\(source)\"")
            {
                return source
            }
        }
        return nil
    }

    private func isErrorResult(_ result: String, callId: String) -> Bool {
        let bytes = result.utf8.count
        if let cached = cachedErrorVerdict,
            cached.callId == callId, cached.resultBytes == bytes
        {
            return cached.isError
        }
        let verdict = ToolEnvelope.isError(result)
        cachedErrorVerdict = (callId, bytes, verdict)
        return verdict
    }

    private var glyph = ""

    /// Apply the run's state to the row: a running call shimmers its title, a
    /// failed one turns its glyph red, and anything else stays quiet. Also
    /// called from the TTS observer, so a `speak` call's running state flips
    /// when playback starts/stops.
    private func applyStatus() {
        guard let item = currentItem, let theme = lastConfiguredTheme else { return }
        let running = isRunning(item)
        let failed = !running && (item.result.map { isErrorResult($0, callId: item.call.id) } ?? false)
        let ink = failed ? theme.status.error.foreground : running ? theme.text.secondary : theme.text.tertiary
        header.setIcon(glyph, color: NSColor(ink))
        let progress = running ? MCPToolProgressRegistry.shared.message(for: item.call.id) : nil
        header.setTitle(
            running ? progress.map { "\(runningTitle) · \($0)" } ?? runningTitle : finishedTitle,
            running: running, family: 34, theme: theme)
    }

    @objc private func openSearchSettings() {
        AppDelegate.shared?.showManagementWindow(initialTab: .search)
    }

    // MARK: - File changes link

    private func refreshFileChangesLink(expanded: Bool? = nil) {
        guard let item = currentItem, item.result != nil, !(expanded ?? isExpanded),
            !FileDiff.diffProducingToolNames.contains(item.call.function.name)
        else {
            setHeaderLink(fileChangesButton, visible: false)
            return
        }
        let callId = item.call.id
        guard fileChangeLookupCallId != callId else {
            applyFileChangesLink()
            return
        }
        fileChangeLookupCallId = callId
        Task { @MainActor [weak self] in
            let set = await FileChangeJournal.shared.changeSet(forToolCallId: callId)
            guard let self, self.currentItemId == callId else { return }
            self.fileChangeSet = set
            self.applyFileChangesLink()
        }
    }

    private func applyFileChangesLink() {
        guard let set = fileChangeSet, !isExpanded, openRunButton.isHidden, remedyButton.isHidden,
            let theme = lastConfiguredTheme,
            !set.entries.isEmpty || set.status == .untracked
        else {
            setHeaderLink(fileChangesButton, visible: false)
            return
        }
        let count = set.entries.count
        var title: String
        switch set.status {
        case .untracked: title = L("Changes not tracked")
        default: title = count == 1 ? L("1 file changed") : L("\(count) files changed")
        }
        if set.status == .reverted { title += " · " + L("reverted") }
        setHeaderLinkTitle(fileChangesButton, title, quiet: set.status == .reverted, theme: theme)
        fileChangesButton.toolTip = L("Show in File Changes")
        setHeaderLink(fileChangesButton, visible: true)
    }

    @objc private func openFileChanges() {
        guard let set = fileChangeSet else { return }
        FileChangeSummaryStore.requestPanel(sessionId: set.sessionId, focusing: set.id)
    }

    // MARK: - Workflow run link

    private func refreshOpenRunLink() {
        refreshRemedyLink()
        guard let item = currentItem, WorkflowToolCall.isWorkflowCall(item.call.function.name), !isExpanded else {
            setHeaderLink(openRunButton, visible: false)
            openRunID = nil
            return
        }
        openRunID = (item.result.flatMap(WorkflowToolCall.runID(inResult:))
            ?? WorkflowRunService.shared.liveRunID(forToolCall: item.call.id))
            .flatMap { WorkflowRunLauncher.canOpen(runID: $0) ? $0 : nil }
        guard openRunID != nil else {
            setHeaderLink(openRunButton, visible: false)
            // The run starts just after the row appears; look again shortly.
            if item.result == nil, openRunRetries < 10 {
                openRunRetries += 1
                let callId = item.call.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.currentItemId == callId else { return }
                    self.refreshOpenRunLink()
                }
            }
            return
        }
        setHeaderLinkTitle(
            openRunButton, L("Open Run"), theme: lastConfiguredTheme ?? ThemeManager.shared.chatTheme)
        setHeaderLink(fileChangesButton, visible: false)
        setHeaderLink(openRunButton, visible: true)
    }

    @objc private func openWorkflowRun() {
        guard let openRunID, window != nil else { return }
        WorkflowRunLauncher.open(runID: openRunID)
    }

    /// A failed workflow call's fix, when the person can make it: a
    /// permission, a folder, search, or a model.
    private func refreshRemedyLink() {
        guard let item = currentItem, WorkflowToolCall.isWorkflowCall(item.call.function.name), !isExpanded,
            let result = item.result, let remedy = WorkflowFailureRemedy.from(result: result)
        else {
            workflowRemedy = nil
            setHeaderLink(remedyButton, visible: false)
            return
        }
        workflowRemedy = remedy
        setHeaderLinkTitle(
            remedyButton, remedy.title, theme: lastConfiguredTheme ?? ThemeManager.shared.chatTheme)
        setHeaderLink(fileChangesButton, visible: false)
        setHeaderLink(remedyButton, visible: true)
    }

    @objc private func applyWorkflowRemedy() {
        workflowRemedy?.perform(over: window)
    }
}
