//
//  MessageTableRepresentable.swift
//  osaurus
//
//  NSViewRepresentable wrapping an NSTableView for the chat message thread.
//
//  Key design decisions:
//  - NSDiffableDataSource with block IDs for efficient structural updates.
//  - `usesAutomaticRowHeights` so Auto Layout derives row heights from
//    the hosting view's intrinsic content size (no manual estimation).
//  - Three update paths in `applyBlocks`:
//      1. No-change early return (skip if blocks are identical).
//      2. In-place update (IDs unchanged, reconfigure changed cells directly).
//      3. Full snapshot (apply diff, handle scroll anchoring).
//  - Streaming row heights are debounced via `noteHeightOfRows` so the
//    table re-measures at most once per `streamingHeightInterval`.
//

import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Supporting Types

/// Single-section identifier for the diffable data source.
enum MessageSection: Hashable {
    case main
}

// MARK: - CenteredMessageScrollView

/// NSScrollView subclass that centers message content at up to `maxContentWidth`
/// while keeping the scrollbar pinned to the view's right edge.
final class CenteredMessageScrollView: NSScrollView {
    /// Shared cap so overlays that should visually align with the thread
    /// (e.g. the floating Todo block) can match the table's content width.
    static let defaultMaxContentWidth: CGFloat = ChatShellLayout.readableColumnWidth
    /// Side gutter inside the centered column, the same inset the composer
    /// card takes, so bubbles and the composer share their left and right
    /// edges at every width.
    static let minimumSideInset: CGFloat = ChatView.composerHorizontalInset
    var maxContentWidth: CGFloat = CenteredMessageScrollView.defaultMaxContentWidth
    var sideInset: CGFloat = CenteredMessageScrollView.minimumSideInset

    private var workflowScrollbarEnabled: Bool?

    /// The workflow scroller look is this view's own; the theme's Scroll Bars
    /// choice applies otherwise.
    var managesOwnScroller: Bool { workflowScrollbarEnabled == true }

    func configureWorkflowScrollbar(_ enabled: Bool) {
        guard workflowScrollbarEnabled != enabled else { return }
        workflowScrollbarEnabled = enabled
        scrollerStyle = enabled ? .overlay : NSScroller.preferredScrollerStyle
        verticalScroller?.controlSize = enabled ? .small : .regular
        verticalScroller?.alphaValue = enabled ? ScrollBarStyleController.minimalAlpha : 1
        if !enabled { ScrollBarStyleController.shared.style(self) }
    }

    /// Column width the thread renders at inside `availableWidth`.
    static func contentWidth(in availableWidth: CGFloat) -> CGFloat {
        max(0, min(availableWidth, defaultMaxContentWidth) - 2 * minimumSideInset)
    }

    /// Content width the last `sizeLastColumnToFit()` ran at. `tile()` fires
    /// on every scroll/layout pass, and `sizeLastColumnToFit()` makes
    /// NSTableView re-derive its frame via `_totalHeightOfTableView` — a
    /// `heightOfRow` delegate walk over every row. On long conversations
    /// that walk per tile pass adds up to visible main-thread hangs, so the
    /// column fit only reruns when the effective width actually changes.
    private var lastFittedContentWidth: CGFloat = -1

    /// Widest column that fits the current frame. Recorded on every tile.
    private(set) var fittedColumnWidth: CGFloat = 0

    /// Picks the column width to lay out for the fitted width; never wider
    /// than it. Lets the thread keep its committed column while the frame
    /// animates (the extra space is split into the side insets, so the
    /// column stays centered) instead of re-wrapping on every frame.
    var columnWidthPolicy: ((CGFloat) -> CGFloat)?

    /// True while `tile()` is running. Setting `contentInsets`, and the
    /// table frame changes `sizeLastColumnToFit()` causes, make AppKit call
    /// `tile()` again from inside the running pass. Those nested passes
    /// pile up NSScrollView/NSClipView re-layout on the main thread and
    /// showed up as multi-second app hangs, so a nested call is deferred.
    private var isTiling = false
    /// A `tile()` arrived while one was running; replay it once afterwards
    /// so a genuine layout change (e.g. a scroller appearing) isn't lost.
    private var needsRetileAfterCurrentPass = false

    override func tile() {
        guard !isTiling else {
            needsRetileAfterCurrentPass = true
            ChatPerfTrace.shared.count("tile.reentrantDeferred")
            return
        }
        isTiling = true
        defer {
            isTiling = false
            needsRetileAfterCurrentPass = false
        }
        performTile()
        // Replay at most once: the replay itself can't recurse (isTiling is
        // still set), and a request it raises is a no-op on settled insets.
        if needsRetileAfterCurrentPass {
            needsRetileAfterCurrentPass = false
            performTile()
        }
    }

    private func performTile() {
        let outerInset = max(0, (bounds.width - maxContentWidth) / 2) + sideInset
        let legacyScrollerWidth: CGFloat =
            scrollerStyle == .legacy && hasVerticalScroller && verticalScroller?.isHidden == false
            ? (verticalScroller?.frame.width ?? 0) : 0
        let fitted = max(0, bounds.width - legacyScrollerWidth - 2 * outerInset)
        fittedColumnWidth = fitted
        let column = min(fitted, columnWidthPolicy?(fitted) ?? fitted)
        let hInset = outerInset + (fitted - column) / 2
        if contentInsets.left != hInset || contentInsets.right != hInset {
            contentInsets = NSEdgeInsets(
                top: contentInsets.top,
                left: hInset,
                bottom: contentInsets.bottom,
                right: hInset
            )
        }
        super.tile()
        // overlay scrollers sit at the clip view's right edge (inside the inset).
        // move them back to the scroll view's true right edge.
        if hInset > 0, let vs = verticalScroller {
            var f = vs.frame
            f.origin.x = bounds.width - f.width
            vs.frame = f
        }
        let contentWidth = contentSize.width
        if contentWidth != lastFittedContentWidth {
            lastFittedContentWidth = contentWidth
            let tableView = documentView as? NSTableView
            tableView?.sizeLastColumnToFit()
            // Report the fitted column width, not `contentSize`: the latter
            // ignores the centering insets and would overshoot the column.
            if let columnWidth = tableView?.tableColumns.first?.width {
                onContentWidthChanged?(columnWidth)
            }
        }
    }

    /// Refit and report the column on the next tile, for a policy or
    /// callback installed after the scroll view was first laid out.
    func refitColumn() {
        lastFittedContentWidth = -1
        tile()
    }

    /// Fired from `tile()` with the column width after it is refitted. This
    /// is the width cells actually get, which is narrower than SwiftUI's
    /// width whenever a legacy (always-visible) scroller takes up room.
    var onContentWidthChanged: ((CGFloat) -> Void)?

    /// Fired before a wheel / trackpad scroll is applied, so programmatic
    /// position holds (restore, bottom re-pin) can stand down for the user.
    var onUserScroll: (() -> Void)?
    /// Fired before a wheel / trackpad scroll toward older content is applied.
    var onUserScrolledUp: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        // Judge by direction, not by the origin: a mouse-wheel notch scrolls
        // with an animation, so the origin hasn't moved when super returns.
        if event.scrollingDeltaY > abs(event.scrollingDeltaX) {
            onUserScrolledUp?()
        }
        super.scrollWheel(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let upwardKeys: Set<Int> = [kVK_PageUp, kVK_Home, kVK_UpArrow]
        let scrollKeys = upwardKeys.union([kVK_PageDown, kVK_End, kVK_DownArrow, kVK_Space])
        let key = Int(event.keyCode)
        if scrollKeys.contains(key) {
            onUserScroll?()
            if upwardKeys.contains(key) || (key == kVK_Space && event.modifierFlags.contains(.shift)) {
                onUserScrolledUp?()
            }
        }
        super.keyDown(with: event)
    }

    // Rows scrolled into the top / bottom content insets stay visible, but
    // NSScrollView claims clicks there for itself. Hand them to the rows.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard hit === self, let documentView else { return hit }
        return documentView.hitTest(contentView.convert(point, from: superview)) ?? hit
    }
}

// MARK: - MessageTableRepresentable

struct MessageTableRepresentable: NSViewRepresentable {
    @Environment(\.workflowThreadFullWidth) private var workflowFullWidth

    // Content
    let blocks: [ContentBlock]
    let groupHeaderMap: [UUID: UUID]
    let width: CGFloat
    let agentName: String
    let agentAvatar: String?
    let agentCustomAvatarPath: String?
    let isStreaming: Bool
    let lastAssistantTurnId: UUID?
    var showResponseMetrics: Bool = false
    let autoScrollEnabled: Bool
    let theme: ThemeProtocol
    let expandedBlocksStore: ExpandedBlocksStore
    let scrollPositionStore: ThreadScrollPositionStore

    // Scroll
    let scrollToBottomTrigger: Int
    let onScrolledToBottom: () -> Void
    let onScrolledAwayFromBottom: () -> Void

    // Message action callbacks
    let onCopy: ((UUID) -> Void)?
    let onRegenerate: ((UUID) -> Void)?
    let onEdit: ((UUID) -> Void)?
    let onDelete: ((UUID) -> Void)?
    let onSpeak: ((UUID) -> Void)?
    var onFollowUpTap: ((String) -> Void)? = nil
    var suggestionTarget: SuggestionDraftTarget? = nil
    let onDeleteMessage: ((UUID) -> Void)?
    var topicMenu: ((String) -> NSMenu?)? = nil

    // Inline editing state
    let editingTurnId: UUID?
    let editText: Binding<String>?
    let onConfirmEdit: (() -> Void)?
    let onCancelEdit: (() -> Void)?
    var onUserImagePreview: ((String) -> Void)? = nil
    var onImagePreviewImage: ((NSImage) -> Void)? = nil
    var onDocumentPreview: ((Attachment) -> Void)? = nil

    // Minimap support
    var onVisibleTopUserTurnChanged: ((UUID?) -> Void)? = nil
    /// Turn ID to scroll to. Paired with `scrollToTurnTrigger` for one-shot delivery.
    var scrollToTurnId: UUID? = nil
    var scrollToTurnTrigger: Int = 0

    /// Window-local `original -> placeholder` map from the Privacy
    /// Filter. Threaded into every `CellRenderingContext` so the
    /// markdown renderer can inline-highlight any matching spans in
    /// user + assistant bubbles. Empty when the filter hasn't
    /// scrubbed anything in this window yet.
    var sessionRedactions: [String: String] = [:]

    /// Active in-conversation find query (Cmd+F); empty when the find bar is
    /// closed. Threaded into every cell so match occurrences are highlighted.
    var searchHighlightQuery: String = ""
    /// Turn owning the find bar's current match, nil when none is current.
    var searchCurrentTurnId: UUID? = nil
    /// Occurrence index of the current match within its turn's content.
    var searchCurrentOccurrence: Int = 0
    /// Occurrence (within `scrollToTurnId`'s content) the pending scroll
    /// request targets. Nil for turn-level scrolls (minimap). When set, the
    /// coordinator scrolls to the block that renders that occurrence instead
    /// of the top of the turn.
    var scrollToFindOccurrence: Int? = nil
    /// Per-chat filesystem context used when resolving clicked file links.
    var linkContext: ChatLinkContext = ChatLinkContext()

    // MARK: - NSViewRepresentable Lifecycle

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let tableView = Self.makeTableView()
        let scrollView = Self.makeScrollView(documentView: tableView)
        scrollView.sideInset = workflowFullWidth ? theme.space.s16 : CenteredMessageScrollView.minimumSideInset
        scrollView.configureWorkflowScrollbar(workflowFullWidth)
        if workflowFullWidth {
            scrollView.contentInsets = NSEdgeInsetsZero
        }

        coordinator.tableView = tableView
        coordinator.scrollView = scrollView
        coordinator.setupDataSource(for: tableView)
        coordinator.setupScrollAnchor(
            scrollView: scrollView,
            tableView: tableView,
            onScrolledToBottom: onScrolledToBottom,
            onScrolledAwayFromBottom: onScrolledAwayFromBottom
        )
        coordinator.setupHoverTracking(on: tableView)
        scrollView.onUserScroll = { [weak coordinator] in coordinator?.userDidScroll() }
        scrollView.onUserScrolledUp = { [weak coordinator] in coordinator?.userDidScrollUp() }

        // sync session store into coordinator's expand cache for the initial load
        coordinator.expandedIds = expandedBlocksStore.expandedIds
        coordinator.sessionExpandedStore = expandedBlocksStore
        coordinator.lastSwiftUIWidth = max(100, width)

        coordinator.onVisibleTopUserTurnChanged = onVisibleTopUserTurnChanged
        coordinator.lastScrollToTurnTrigger = scrollToTurnTrigger
        coordinator.scrollPositionStore = scrollPositionStore
        coordinator.pendingScrollRestore = scrollPositionStore.position
        coordinator.linkContext = linkContext

        coordinator.applyBlocks(
            blocks,
            groupHeaderMap: groupHeaderMap,
            context: renderingContext(for: coordinator),
            isStreaming: isStreaming,
            lastAssistantTurnId: lastAssistantTurnId,
            autoScrollEnabled: autoScrollEnabled
        )
        coordinator.scheduleVisibleUserTurnUpdate()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        ChatPerfTrace.shared.count("table.updateNSView")
        let coordinator = context.coordinator
        if let centered = scrollView as? CenteredMessageScrollView {
            centered.configureWorkflowScrollbar(workflowFullWidth)
            let inset = workflowFullWidth ? theme.space.s16 : CenteredMessageScrollView.minimumSideInset
            let top: CGFloat = workflowFullWidth ? 0 : 32
            let bottom: CGFloat = workflowFullWidth ? 0 : 60
            if centered.sideInset != inset || centered.contentInsets.top != top || centered.contentInsets.bottom != bottom {
                centered.sideInset = inset
                centered.contentInsets = NSEdgeInsets(top: top, left: centered.contentInsets.left,
                                                      bottom: bottom, right: centered.contentInsets.right)
                centered.tile()
                coordinator.scrollAnchor.checkPinnedState()
            }
        }
        coordinator.scrollAnchor.onScrolledToBottom = onScrolledToBottom
        coordinator.scrollAnchor.onScrolledAwayFromBottom = onScrolledAwayFromBottom
        coordinator.sessionExpandedStore = expandedBlocksStore

        coordinator.onVisibleTopUserTurnChanged = onVisibleTopUserTurnChanged
        coordinator.linkContext = linkContext

        // Detect scroll-to-bottom button tap.
        if scrollToBottomTrigger != coordinator.lastScrollToBottomTrigger {
            coordinator.lastScrollToBottomTrigger = scrollToBottomTrigger
            coordinator.scrollAnchor.scrollToBottom(animated: true)
        }

        // Sync any external expand-state changes (e.g. session load resets the store)
        if expandedBlocksStore.expandedIds != coordinator.expandedIds {
            coordinator.expandedIds = expandedBlocksStore.expandedIds
        }

        if coordinator.lastSwiftUIWidth != max(100, width) {
            coordinator.lastSwiftUIWidth = max(100, width)
            coordinator.swiftUIWidthDidChange()
        }
        let rctx = renderingContext(for: coordinator)
        coordinator.applyBlocks(
            blocks,
            groupHeaderMap: groupHeaderMap,
            context: rctx,
            isStreaming: isStreaming,
            lastAssistantTurnId: lastAssistantTurnId,
            autoScrollEnabled: autoScrollEnabled
        )
        coordinator.scheduleVisibleUserTurnUpdate()

        // Detect minimap / find-bar scroll-to-turn request. Runs after
        // applyBlocks so the coordinator maps the request against the
        // current query and block list — a find jump often arrives in the
        // same update as the query change that produced it. The find bar's
        // requests carry an occurrence so long turns scroll to the block
        // containing the current match, not just the turn header.
        if scrollToTurnTrigger != coordinator.lastScrollToTurnTrigger {
            coordinator.lastScrollToTurnTrigger = scrollToTurnTrigger
            if let turnId = scrollToTurnId {
                if let occurrence = scrollToFindOccurrence {
                    coordinator.scrollToFindMatch(turnId: turnId, occurrence: occurrence)
                } else {
                    coordinator.scrollToTurn(turnId)
                }
            }
        }
    }

    /// The thread fills whatever SwiftUI offers. Left to the default, SwiftUI
    /// sizes it from the scroll view's Auto Layout fitting size, which follows
    /// the table's current frame. `tile()` resizes the table during layout, so
    /// every pass could hand SwiftUI a new size and request another pass, a
    /// loop AppKit ends by throwing from `_postWindowNeedsUpdateConstraints`.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    /// Break the hover closures (which capture the coordinator) and stop any
    /// further `mouseMoved`/`mouseExited` dispatch when SwiftUI tears down
    /// the representable. Belt-and-suspenders against the launch SIGABRT: a
    /// detached table must not keep firing tracking events into a
    /// tearing-down coordinator (issue #1632).
    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.saveScrollPosition()
        if let table = scrollView.documentView as? HoverTrackingTableView {
            table.onMouseMoved = nil
            table.onMouseExited = nil
        }
    }

    // MARK: - View Factory Helpers

    private func renderingContext(for coordinator: Coordinator) -> CellRenderingContext {
        CellRenderingContext(
            width: coordinator.resolvedContentWidth(swiftUIWidth: max(100, width)),
            agentName: agentName,
            agentAvatar: agentAvatar,
            agentCustomAvatarPath: agentCustomAvatarPath,
            isStreaming: isStreaming,
            lastAssistantTurnId: lastAssistantTurnId,
            showResponseMetrics: showResponseMetrics,
            theme: theme,
            expandedIds: coordinator.expandedIds,
            onToggleExpand: { [weak coordinator] id in
                coordinator?.toggleExpand(id: id, sessionStore: expandedBlocksStore)
            },
            onHeightMeasured: { [weak coordinator] height, blockId in
                guard let coordinator else { return }
                coordinator.reportMeasuredHeight(height, forBlockId: blockId)
            },
            editingTurnId: editingTurnId,
            editText: editText.map { b in ({ b.wrappedValue }, { b.wrappedValue = $0 }) },
            onConfirmEdit: onConfirmEdit,
            onCancelEdit: onCancelEdit,
            onCopy: onCopy,
            onRegenerate: onRegenerate,
            onEdit: onEdit,
            onDelete: onDelete,
            onSpeak: onSpeak,
            onFollowUpTap: onFollowUpTap,
            suggestionTarget: suggestionTarget,
            onDeleteMessage: onDeleteMessage,
            topicMenu: topicMenu,
            onUserImagePreview: onUserImagePreview,
            onImagePreviewImage: onImagePreviewImage,
            onDocumentPreview: onDocumentPreview,
            sessionRedactions: sessionRedactions,
            searchHighlightQuery: searchHighlightQuery,
            searchCurrentTurnId: searchCurrentTurnId,
            searchCurrentOccurrence: searchCurrentOccurrence,
            searchOccurrenceOffset: { [weak coordinator] blockId in
                coordinator?.findOccurrenceOffsets[blockId] ?? 0
            },
            hasChartBeenDrawn: { [weak coordinator] id in
                coordinator?.drawnChartBlockIds.contains(id) ?? false
            },
            markChartDrawn: { [weak coordinator] id in
                coordinator?.drawnChartBlockIds.insert(id)
            },
            hasFollowUpsShown: { [weak coordinator] id in
                coordinator?.shownFollowUpBlockIds.contains(id) ?? false
            },
            markFollowUpsShown: { [weak coordinator] id in
                coordinator?.shownFollowUpBlockIds.insert(id)
            },
            cachedChartView: { [weak coordinator] id in
                coordinator?.chartViewCache[id]
            },
            cacheChartView: { [weak coordinator] id, view in
                coordinator?.chartViewCache[id] = view
            },
            cachedToolGroupView: { [weak coordinator] id in
                coordinator?.toolGroupViewCache[id]
            },
            cacheToolGroupView: { [weak coordinator] id, view in
                coordinator?.toolGroupViewCache[id] = view
            },
            hasMeasuredHeight: { [weak coordinator] id in
                coordinator?.heightCache.isMeasured(id) ?? false
            },
            linkContextProvider: { [weak coordinator] in
                coordinator?.linkContext ?? ChatLinkContext()
            },
            fullWidthMessages: workflowFullWidth
        )
    }

    // keep a convenience var for compatibility with init path which doesn't have a coordinator ref
    private var renderingContext: CellRenderingContext {
        CellRenderingContext(
            width: max(100, width),
            agentName: agentName,
            agentAvatar: agentAvatar,
            agentCustomAvatarPath: agentCustomAvatarPath,
            isStreaming: isStreaming,
            lastAssistantTurnId: lastAssistantTurnId,
            showResponseMetrics: showResponseMetrics,
            theme: theme,
            expandedIds: expandedBlocksStore.expandedIds,
            onToggleExpand: { _ in },
            editingTurnId: editingTurnId,
            editText: editText.map { b in ({ b.wrappedValue }, { b.wrappedValue = $0 }) },
            onConfirmEdit: onConfirmEdit,
            onCancelEdit: onCancelEdit,
            onCopy: onCopy,
            onRegenerate: onRegenerate,
            onEdit: onEdit,
            onDelete: onDelete,
            onSpeak: onSpeak,
            onFollowUpTap: onFollowUpTap,
            suggestionTarget: suggestionTarget,
            onDeleteMessage: onDeleteMessage,
            topicMenu: topicMenu,
            onUserImagePreview: onUserImagePreview,
            onImagePreviewImage: onImagePreviewImage,
            onDocumentPreview: onDocumentPreview,
            sessionRedactions: sessionRedactions,
            searchHighlightQuery: searchHighlightQuery,
            fullWidthMessages: workflowFullWidth
        )
    }

    static func makeTableView() -> HoverTrackingTableView {
        let tv = HoverTrackingTableView()
        configureTableView(tv)
        return tv
    }

    static func configureTableView(_ tv: NSTableView) {
        tv.style = .plain
        tv.headerView = nil
        tv.rowSizeStyle = .custom
        tv.selectionHighlightStyle = .none
        tv.backgroundColor = .clear
        tv.intercellSpacing = .zero
        tv.usesAlternatingRowBackgroundColors = false
        tv.allowsMultipleSelection = false
        tv.allowsEmptySelection = true
        tv.gridStyleMask = []
        // Use the height delegate (tableView(_:heightOfRow:)) instead of
        // usesAutomaticRowHeights to avoid layout cascade on every scroll event.
        tv.usesAutomaticRowHeights = false
        tv.rowHeight = 44  // default fallback; overridden per-row by delegate

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("MessageColumn"))
        column.resizingMask = .autoresizingMask
        tv.addTableColumn(column)
        tv.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tv.sizeLastColumnToFit()
    }

    static func makeScrollView(documentView: NSView) -> CenteredMessageScrollView {
        let sv = CenteredMessageScrollView()
        sv.documentView = documentView
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.drawsBackground = false
        sv.contentView.drawsBackground = false
        // This thread sits below our own header. AppKit must not replace its
        // explicit chat padding when the scroll view attaches to the window.
        sv.automaticallyAdjustsContentInsets = false
        sv.contentInsets = NSEdgeInsets(top: 32, left: 0, bottom: 60, right: 0)
        return sv
    }
}

// MARK: - Coordinator

extension MessageTableRepresentable {

    @MainActor
    final class Coordinator: NSObject, NSTableViewDelegate {

        // MARK: AppKit References

        weak var tableView: NSTableView?
        weak var scrollView: NSScrollView?
        private(set) var dataSource: NSTableViewDiffableDataSource<MessageSection, String>?
        /// Live per-chat link resolution context (working folder, sandbox mount, artifacts root).
        var linkContext: ChatLinkContext = ChatLinkContext()

        // MARK: Scroll State

        let scrollAnchor = ScrollAnchorManager()
        /// Tracks the last observed trigger value so we only scroll once per tap.
        var lastScrollToBottomTrigger: Int = 0

        /// Width last provided by SwiftUI (effectiveContentWidth, already
        /// clamped to maxContentWidth): where the column is heading. SwiftUI
        /// passes the final width before it animates the frame there.
        var lastSwiftUIWidth: CGFloat = 100
        /// The one width the column and every cell render at, 0 until the
        /// first tile. Only `commitWidth` changes it, so a frame change that
        /// leaves the column where it is does no cell work at all.
        private(set) var committedWidth: CGFloat = 0
        private var growCommitWork: DispatchWorkItem?
        private var isCommittingWidth = false
        /// How long a widening frame must hold still before the column follows.
        private static let growSettleDelay: TimeInterval = 0.1
        /// The same, when SwiftUI's width isn't asking for a wider column.
        private static let idleGrowDelay: TimeInterval = 0.3

        func resolvedContentWidth(swiftUIWidth: CGFloat) -> CGFloat {
            committedWidth > 100 ? committedWidth : swiftUIWidth
        }

        // MARK: Block State

        /// Ordered block IDs matching the current snapshot.
        private(set) var blockIds: [String] = [] {
            didSet { rebuildRowIndex() }
        }
        /// Row index per block id. Height reports arrive once per nested
        /// child view (every tool-call row, every thinking segment) and each
        /// used to resolve its row with a linear `firstIndex(of:)` over the
        /// whole thread.
        private var rowIndexByBlockId: [String: Int] = [:]

        private func rebuildRowIndex() {
            var index: [String: Int] = [:]
            index.reserveCapacity(blockIds.count)
            for (row, id) in blockIds.enumerated() where index[id] == nil {
                index[id] = row
            }
            rowIndexByBlockId = index
        }
        /// Block lookup keyed by block ID.
        private(set) var blockLookup: [String: ContentBlock] = [:]
        /// The block ID currently streaming (for fast-path updates).
        private var streamingBlockId: String?
        /// Per-block find-occurrence offsets for the active search query:
        /// how many query occurrences live in the searchable blocks that
        /// precede this block within its turn. Rebuilt on every applyBlocks
        /// while a query is active; empty when the find bar is closed.
        private(set) var findOccurrenceOffsets: [String: Int] = [:]
        /// The assistant turn ID we already scrolled to (fire-once guard).
        private var lastScrolledToTurnId: UUID?

        /// Per-session saved position, written on unmount.
        var scrollPositionStore: ThreadScrollPositionStore?
        /// Position to restore on the first snapshot that has rows.
        var pendingScrollRestore: ThreadScrollPosition?

        /// Restored position held while the remounted table settles. Rows
        /// just above the viewport measure after the restore (shifting the
        /// content under it) and the top inset lands with the first tile, so
        /// the position is re-applied on every change until the hold ends.
        private var heldScrollRestore: ThreadScrollPosition?
        private var restoreHoldDeadline: Date = .distantPast
        private var isReapplyingRestore = false
        private static let restoreHoldDuration: TimeInterval = 1.0

        private func beginRestoreHold(_ position: ThreadScrollPosition) {
            heldScrollRestore = position
            restoreHoldDeadline = Date() + Self.restoreHoldDuration
            scrollAnchor.holdUnpinned = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.restoreHoldDuration) { [weak self] in
                guard let self, Date() >= self.restoreHoldDeadline else { return }
                self.endRestoreHold()
            }
        }

        private func endRestoreHold() {
            guard heldScrollRestore != nil else { return }
            heldScrollRestore = nil
            // Re-evaluates pinned against the settled layout.
            scrollAnchor.holdUnpinned = false
        }

        private func reapplyHeldRestore() {
            // Re-entrancy guard: setting the origin posts a bounds change
            // synchronously, and when the target is past what the clip view
            // allows (content still measuring) its clamp posts another one.
            // Without this, that feedback recursed until the stack overflowed.
            guard let held = heldScrollRestore, !isReapplyingRestore else { return }
            guard Date() < restoreHoldDeadline else {
                endRestoreHold()
                return
            }
            isReapplyingRestore = true
            defer { isReapplyingRestore = false }
            _ = scrollAnchor.restorePosition(held, rowForBlockId: { rowIndexByBlockId[$0] })
        }

        /// The user took over scrolling: stop holding or re-pinning.
        func userDidScroll() {
            scrollAnchor.userWillScroll()
            if heldScrollRestore != nil {
                restoreHoldDeadline = .distantPast
                endRestoreHold()
            }
        }

        /// The user scrolled toward older content: stop following the bottom
        /// until they return to it.
        func userDidScrollUp() {
            scrollAnchor.userScrolledUp()
        }

        // MARK: Rendering Context

        private var responseStatsByTurn: [UUID: String] = [:]
        /// The stats block each `responseStatsByTurn` entry was formatted from.
        private var responseStatsSourceByTurn: [UUID: ContentBlockKind] = [:]
        private var ctx = CellRenderingContext(
            width: 400,
            agentName: "",
            agentAvatar: nil,
            agentCustomAvatarPath: nil,
            isStreaming: false,
            lastAssistantTurnId: nil,
            theme: CustomizableTheme.light(),
            expandedIds: [],
            onToggleExpand: { _ in },
            editingTurnId: nil,
            editText: nil,
            onConfirmEdit: nil,
            onCancelEdit: nil,
            onCopy: nil,
            onRegenerate: nil,
            onEdit: nil,
            onDelete: nil,
            onSpeak: nil,
            onDeleteMessage: nil,
            onUserImagePreview: nil
        )

        // groupHeaderMap is still needed for hover group resolution
        var groupHeaderMap: [UUID: UUID] = [:]

        // MARK: Hover

        private var hoveredGroupId: UUID?

        // MARK: Expand/Collapse State

        /// Coordinator-owned snapshot of expanded IDs.
        /// Synced from the session store on each updateNSView and on every
        /// store change, and updated immediately when a cell proxy fires onToggle.
        var expandedIds: Set<String> = []

        /// Weak reference to the session-level store for forwarding toggles.
        weak var sessionExpandedStore: ExpandedBlocksStore? {
            didSet {
                guard sessionExpandedStore !== oldValue else { return }
                observeSessionExpandedStore()
            }
        }

        /// The session expands rows on its own (a browser run opening its
        /// card) while the block list stays the same, and SwiftUI skips
        /// updateNSView for an unchanged list.
        private var sessionExpandedStoreSubscription: AnyCancellable?

        private func observeSessionExpandedStore() {
            sessionExpandedStoreSubscription = sessionExpandedStore?.$expandedIds
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncExpandedIdsFromStore() }
                }
        }

        private func syncExpandedIdsFromStore() {
            guard let ids = sessionExpandedStore?.expandedIds, ids != expandedIds else { return }
            let changes = ids.symmetricDifference(expandedIds)
            expandedIds = ids
            ctx.expandedIds = ids
            reconfigureCells(togglingAnyOf: changes, from: blockLookup)
        }

        // MARK: Row Height Cache

        /// Caches measured row heights to avoid calling fittingSize on every scroll.
        private(set) var heightCache = RowHeightCache()
        /// Last height we actually told AppKit about per block, so a scheduled
        /// streaming height update can skip when the row's measured height
        /// hasn't changed since the previous `noteHeightOfRows` call for it.
        private var lastNotedHeight: [String: CGFloat] = [:]

        // MARK: Streaming Height Debounce

        private var streamingHeightWorkItem: DispatchWorkItem?
        private let streamingHeightInterval: TimeInterval = 0.016

        // MARK: Height Note Batching

        /// Depth of the enclosing `withHeightNoteBatch` scopes. While > 0,
        /// measured-height reports and non-animated `noteRowHeightsChanged`
        /// calls only record which blocks changed; the outermost scope then
        /// issues a single `noteHeightOfRows` for all of them.
        ///
        /// Every nested child view reports its height through
        /// `onHeightChanged` while its parent is still being configured: a
        /// thinking segment on `configure`, each tool-call row on
        /// `configure`, the markdown view again from `layout()`. Each report
        /// used to call `noteHeightOfRows` synchronously, and AppKit answers
        /// that with a row-span recompute from the row to the end of the
        /// table, a table `setFrameSize`, and a scroll-view `tile()` — so
        /// one cell with N children cost N full table relayouts, and
        /// `applyBlocks` repeated that for every reconfigured cell on every
        /// streamed token (Sentry APPLE-MACOS-4M / 1JW / 1JV / 2AS / 2FM /
        /// 1KZ / 1D0 / 1M1). The batch keeps the same end state in the same
        /// run-loop turn, before anything is drawn.
        private var heightNoteBatchDepth = 0
        /// Blocks whose measured height changed inside the current batch.
        /// Keyed by id (not row) so a snapshot applied inside the batch
        /// cannot leave the pending set pointing at the wrong rows.
        private var pendingHeightNoteIds: Set<String> = []

        /// Coalesce every height note issued inside `body` into one
        /// `noteHeightOfRows` when the outermost scope exits.
        @discardableResult
        func withHeightNoteBatch<T>(_ body: () -> T) -> T {
            heightNoteBatchDepth += 1
            let result = body()
            heightNoteBatchDepth -= 1
            if heightNoteBatchDepth == 0 {
                flushPendingHeightNotes()
            }
            return result
        }

        /// Apply the pending height notes now. Called at the end of the
        /// outermost batch, and explicitly before any step that reads the
        /// table's geometry (anchor capture, document tiling, scroll
        /// restore) so those see exactly what the synchronous notes used to
        /// give them.
        private func flushPendingHeightNotes() {
            guard !pendingHeightNoteIds.isEmpty else { return }
            guard let tv = tableView else {
                pendingHeightNoteIds.removeAll()
                return
            }
            var rows = IndexSet()
            for id in pendingHeightNoteIds {
                guard let row = rowIndexByBlockId[id], row < tv.numberOfRows else { continue }
                // A cell can report a transient height mid-configure and its
                // settled one at the end; if that settles back on what AppKit
                // already has, re-noting the row only costs a table relayout.
                if let h = heightCache[id], let shown = lastNotedHeight[id], abs(h - shown) <= 0.5 { continue }
                rows.insert(row)
            }
            pendingHeightNoteIds.removeAll()
            guard !rows.isEmpty else { return }
            ChatPerfTrace.shared.count("heightNotes.flush")
            noteRowHeightsChanged(rows, bypassBatch: true)
            reapplyHeldRestore()
        }

        // MARK: Minimap Tracking

        /// Callback fired when the user-message turn nearest the current
        /// scroll anchor changes. Nil means no user message is near the
        /// anchor (e.g. empty thread).
        var onVisibleTopUserTurnChanged: ((UUID?) -> Void)?
        /// Last value delivered to `onVisibleTopUserTurnChanged` — used to
        /// avoid redundant callbacks during scroll.
        private var lastEmittedUserTurnId: UUID?
        /// Tracks the last observed scroll-to-turn trigger from the view.
        var lastScrollToTurnTrigger: Int = 0

        // MARK: Chart Animation Tracking

        /// Block ids of charts already drawn at least once in this chat.
        /// Used to suppress the entry animation when NSTableView recycles
        /// a cell back into view (each scroll-in otherwise spins up a
        /// fresh `NativeChartView` with `hasDrawn = false`). Pruned to the
        /// current `newIds` on each `applyBlocks` so loading a different
        /// chat clears the set.
        var drawnChartBlockIds: Set<String> = []

        /// Block ids of follow-up rows that have already played their entrance
        /// animation, so a recycled cell scrolling back into view renders in
        /// its final state instead of re-animating. Pruned to `newIds` on each
        /// `applyBlocks` alongside `drawnChartBlockIds`.
        var shownFollowUpBlockIds: Set<String> = []

        /// Cache of `NativeChartView` instances keyed by chart block id.
        /// Holds a strong reference across cell recycles so the embedded
        /// `AAChartView` (WKWebView) keeps its rendered contents — scrolling
        /// a chart out and back in reparents the same view instead of
        /// rebuilding it. Pruned to `newIds` on each `applyBlocks`.
        var chartViewCache: [String: NativeChartView] = [:]

        /// Same pattern as `chartViewCache`, for tool-call group blocks.
        /// Keeps the rendered ring/icon/title across cell recycles so the
        /// appearance animation only ever plays once per call.
        var toolGroupViewCache: [String: NativeToolCallGroupView] = [:]

        private var minimapUpdateWork: DispatchWorkItem?
        private let minimapUpdateInterval: TimeInterval = 0.05
        nonisolated(unsafe) private var minimapBoundsObserver: NSObjectProtocol?

        deinit {
            // Block-based observer (addObserver(forName:…)): must be removed
            // explicitly — otherwise the retained closure (and the clip view
            // it was registered against) leaks for the process lifetime as
            // chats are opened and closed.
            if let observer = minimapBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        // MARK: - Setup

        func setupDataSource(for tableView: NSTableView) {
            dataSource = NSTableViewDiffableDataSource<MessageSection, String>(
                tableView: tableView
            ) { [weak self] tableView, _, row, itemId in
                self?.dequeueAndConfigure(tableView: tableView, row: row, blockId: itemId)
                    ?? NSView()
            }
            // Snapshots are applied with `animatingDifferences: true` so AppKit
            // diffs rows (insert/remove/move, cell reuse). On AppKit `false`
            // means `reloadData`, which rebuilds every visible cell and hung the
            // main thread on long conversations. An empty animation set keeps
            // the incremental path without any visible row animation.
            dataSource?.defaultRowAnimation = []
            dataSource?.rowViewProvider = { tableView, _, _ in
                if let reused = tableView.makeView(withIdentifier: MessageRowView.reuseId, owner: nil)
                    as? NSTableRowView
                {
                    return reused
                }
                let rowView = MessageRowView()
                rowView.identifier = MessageRowView.reuseId
                return rowView
            }
            tableView.delegate = self
        }

        func setupScrollAnchor(
            scrollView: NSScrollView,
            tableView: NSTableView,
            onScrolledToBottom: @escaping () -> Void,
            onScrolledAwayFromBottom: @escaping () -> Void
        ) {
            scrollAnchor.onScrolledToBottom = onScrolledToBottom
            scrollAnchor.onScrolledAwayFromBottom = onScrolledAwayFromBottom
            scrollAnchor.blockIdForRow = { [weak self] row in
                guard let self, row >= 0, row < self.blockIds.count else { return nil }
                return self.blockIds[row]
            }
            scrollAnchor.rowForBlockId = { [weak self] id in
                self?.rowIndexByBlockId[id]
            }
            scrollAnchor.attach(to: scrollView, tableView: tableView)

            if let centered = scrollView as? CenteredMessageScrollView {
                centered.columnWidthPolicy = { [weak self] fitted in
                    self?.columnWidth(forFitted: fitted) ?? fitted
                }
                centered.onContentWidthChanged = { [weak self] width in
                    self?.tiledContentWidthDidChange(width)
                }
                centered.refitColumn()
            }

            // Separate bounds observer for the minimap: fires on every scroll
            // and updates which user-message marker is "active". Independent
            // from ScrollAnchorManager's observer so we can throttle without
            // affecting pinned-state detection latency.
            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            minimapBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reapplyHeldRestore()
                    self?.scheduleVisibleUserTurnUpdate()
                }
            }
        }

        // MARK: Column Width

        /// The column width SwiftUI's width will fit once the frame gets
        /// there: SwiftUI doesn't know about a legacy scroller's width.
        private var expectedColumnWidth: CGFloat {
            var width = lastSwiftUIWidth
            if let scrollView, scrollView.scrollerStyle == .legacy, scrollView.hasVerticalScroller,
                let scroller = scrollView.verticalScroller, !scroller.isHidden
            {
                width -= scroller.frame.width
            }
            return width
        }

        /// Asked by every `tile()`. Narrowing can't wait (the column would
        /// overflow the frame), so it goes straight to the width the frame
        /// is narrowing to; widening keeps the committed column centered
        /// until the frame gets where it's going (or holds still), then
        /// re-wraps once.
        func columnWidth(forFitted fitted: CGFloat) -> CGFloat {
            guard committedWidth > 100, fitted > 100 else { return fitted }
            if fitted < committedWidth - 0.5 {
                growCommitWork?.cancel()
                let expected = expectedColumnWidth
                return expected > 100 && expected < fitted ? expected : fitted
            }
            if fitted > committedWidth + 0.5 {
                let expected = expectedColumnWidth
                if expected > committedWidth + 0.5 {
                    scheduleGrowCommit(after: fitted >= expected - 0.5 ? 0 : Self.growSettleDelay)
                } else {
                    // A frame still narrowing onto an earlier commit, or a
                    // SwiftUI width that undercounts the column: only a
                    // frame that has stopped moving widens it.
                    scheduleGrowCommit(after: Self.idleGrowDelay)
                }
            } else {
                growCommitWork?.cancel()
            }
            return committedWidth
        }

        private func scheduleGrowCommit(after delay: TimeInterval) {
            growCommitWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, let centered = self.scrollView as? CenteredMessageScrollView else { return }
                self.commitWidth(centered.fittedColumnWidth)
            }
            growCommitWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }

        /// `tile()` laid the column out at a new width: the first layout, a
        /// narrowing frame, or a legacy scroller appearing/disappearing.
        /// Cells follow on the next turn of the run loop, outside layout.
        func tiledContentWidthDidChange(_ width: CGFloat) {
            guard width > 100, abs(width - committedWidth) > 0.5 else { return }
            if committedWidth <= 100, abs(ctx.width - width) <= 1.0 {
                // First layout at the width the cells were configured for.
                committedWidth = width
                heightCache.switchWidth(to: width)
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let tableView = self.tableView,
                    let column = tableView.tableColumns.first
                else { return }
                self.commitWidth(column.width)
            }
        }

        /// SwiftUI passed a new width. A narrower one commits before the
        /// frame starts animating, so the thread re-wraps once at the final
        /// width instead of at every intermediate one.
        func swiftUIWidthDidChange() {
            guard committedWidth > 100 else { return }
            let expected = expectedColumnWidth
            if expected > 100, expected < committedWidth - 0.5 {
                commitWidth(expected)
            }
        }

        /// Re-render the thread at `width`: the one place the column width,
        /// the cells' width and the height cache's width change.
        private func commitWidth(_ width: CGFloat) {
            // A commit with nothing to do leaves a scheduled widening alone.
            guard width > 100, abs(width - committedWidth) > 0.5, !isCommittingWidth,
                let tableView
            else { return }
            growCommitWork?.cancel()
            isCommittingWidth = true
            defer { isCommittingWidth = false }
            ChatPerfTrace.shared.count("width.commit")
            committedWidth = width
            ctx.width = width
            heightCache.switchWidth(to: width)
            scrollView?.tile()
            if let column = tableView.tableColumns.first, abs(column.width - width) > 0.5 {
                column.width = width
            }
            reconfigureForNewWidth()
            reapplyHeldRestore()
        }

        func setupHoverTracking(on tableView: HoverTrackingTableView) {
            tableView.onMouseMoved = { [weak self] event in
                // Defer hover handling off AppKit's `mouseMoved:` dispatch.
                // `setHoveredGroup` can `configureCell` visible rows —
                // rebuilding their subviews and tracking areas — and
                // mutating the tracking-area set while the manager is
                // mid-dispatch can trip `-[_NSTrackingAreaAKManager
                // mouseMoved:]` (issue #1632). `locationInWindow` is a value
                // type, safe to carry one runloop tick.
                let windowPoint = event.locationInWindow
                DispatchQueue.main.async { self?.handleMouseMoved(windowPoint: windowPoint) }
            }
            tableView.onMouseExited = { [weak self] in
                DispatchQueue.main.async { self?.setHoveredGroup(nil) }
            }
        }

        /// Called by a cell proxy when the user toggles an expand/collapse item.
        /// Forwards the toggle to the session store and invalidates the row height.
        func toggleExpand(id: String, sessionStore: ExpandedBlocksStore) {
            sessionStore.toggle(id)
            expandedIds = sessionStore.expandedIds
            // The next render then sees no expansion change, so it doesn't
            // reconfigure every visible row on top of this one.
            ctx.expandedIds = expandedIds
            ChatPerfTrace.shared.count("toggle")

            // find row: block id (thinking, etc.), tool call id inside a
            // toolCallGroup block, or either nested in an activity rollup
            guard
                let row = blockIds.firstIndex(where: { bid in
                    guard let b = blockLookup[bid] else { return false }
                    return b.rendersToggleId(id)
                })
            else { return }
            let blockId = blockIds[row]
            let expanding = expandedIds.contains(id)
            if !expanding, let block = blockLookup[blockId], case .foldedTopic = block.kind, !isRowVisible(row) {
                // Closed from its end: back to its row, once its turns have
                // left the transcript.
                DispatchQueue.main.async {
                    DispatchQueue.main.async { [weak self] in self?.scrollToTurn(block.turnId) }
                }
            }

            // The clicked header stays where it is while the row animates;
            // the disclosure reports each frame's height through the cell.
            scrollAnchor.beginHoldingPosition()
            DispatchQueue.main.asyncAfter(deadline: .now() + DisclosureHeightAnimation.duration + 0.05) {
                [weak self] in
                self?.scrollAnchor.endHoldingPosition(resumeFollowing: !expanding)
            }
            if let cell = tableView?.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeMessageCellView,
                let block = blockLookup[blockId]
            {
                configureCell(cell, with: block)
            } else {
                heightCache.removeValue(forKey: blockId)
                noteRowHeightsChanged(IndexSet(integer: row))
            }
        }

        /// Tell the table to re-measure all currently visible rows.
        private func noteVisibleRowHeightsChanged() {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            let rows = IndexSet(integersIn: visible.location ..< visible.location + visible.length)
            for row in rows {
                if row < blockIds.count {
                    heightCache.removeValue(forKey: blockIds[row])
                }
            }
            noteRowHeightsChanged(rows)
        }

        /// Re-measure specific rows. Never animated: the streaming row is
        /// re-noted every `streamingHeightInterval`, far inside any animation
        /// duration, so animated notes stacked and the thread wobbled while
        /// the pinned scroll chased a moving target.
        private func noteRowHeightsChanged(_ rows: IndexSet, bypassBatch: Bool = false) {
            guard let tableView else { return }
            // Inside a batch, a note joins the pending set and lands with the
            // batch's single `noteHeightOfRows`.
            if heightNoteBatchDepth > 0, !bypassBatch {
                for row in rows where row < blockIds.count {
                    pendingHeightNoteIds.insert(blockIds[row])
                }
                return
            }
            ChatPerfTrace.shared.count("noteHeightOfRows")
            ChatPerfTrace.shared.count("noteHeightOfRows.rows", rows.count)
            for row in rows where row < blockIds.count {
                let bid = blockIds[row]
                if let h = heightCache[bid] { lastNotedHeight[bid] = h }
            }
            scrollAnchor.keepingVisibleContent(whileChanging: rows) {
                NSAnimationContext.beginGrouping()
                NSAnimationContext.current.duration = 0
                tableView.noteHeightOfRows(withIndexesChanged: rows)
                NSAnimationContext.endGrouping()
            }
        }

        // MARK: - Apply Blocks (Main Entry Point)

        /// Called from both `makeNSView` and `updateNSView`. Determines which
        /// update path to take:
        ///   1. No-change early return
        ///   2. In-place update (reconfigure changed cells directly)
        ///   3. Full snapshot (diffable data source apply + scroll anchoring)
        func applyBlocks(
            _ blocks: [ContentBlock],
            groupHeaderMap: [UUID: UUID],
            context: CellRenderingContext,
            isStreaming: Bool,
            lastAssistantTurnId: UUID?,
            autoScrollEnabled: Bool
        ) {
            ChatPerfTrace.shared.time("applyBlocks") {
                // One batch for the whole update: every cell configured and
                // every child height reported in here is noted to the table
                // once, when this scope exits (or at the explicit flushes in
                // `applyFullSnapshot` before geometry is read).
                withHeightNoteBatch {
                    applyBlocksImpl(
                        blocks,
                        groupHeaderMap: groupHeaderMap,
                        context: context,
                        isStreaming: isStreaming,
                        lastAssistantTurnId: lastAssistantTurnId,
                        autoScrollEnabled: autoScrollEnabled
                    )
                }
            }
        }

        private func applyBlocksImpl(
            _ blocks: [ContentBlock],
            groupHeaderMap: [UUID: UUID],
            context: CellRenderingContext,
            isStreaming: Bool,
            lastAssistantTurnId: UUID?,
            autoScrollEnabled: Bool
        ) {
            // Keep the measured values for Inspect response, including restored
            // chats whose request log has expired. Refresh before the no-change
            // path: final statistics can arrive without another text delta.
            // Runs on every streamed delta, so only turns whose stats changed
            // are formatted again.
            var statsByTurn: [UUID: String] = [:]
            var statsSources: [UUID: ContentBlockKind] = [:]
            for block in blocks {
                if case let .generationStats(ttft, rate, count, unclosed, load, cached, total) = block.kind {
                    statsSources[block.turnId] = block.kind
                    if responseStatsSourceByTurn[block.turnId] == block.kind,
                        let text = responseStatsByTurn[block.turnId]
                    {
                        statsByTurn[block.turnId] = text
                        continue
                    }
                    statsByTurn[block.turnId] = NativeStatsView.statsText(
                        ttft: ttft, tokensPerSecond: rate, tokenCount: count,
                        unclosedReasoning: unclosed, modelLoad: load,
                        cachedInputTokens: cached, totalDuration: total
                    )
                }
            }
            responseStatsByTurn = statsByTurn
            responseStatsSourceByTurn = statsSources
            // Metrics are opt-in per agent; incomplete-response warnings remain visible.
            // The original blocks and persisted generation measurements remain
            // unchanged; this filters the table's presentation only.
            let blocks = ContentBlock.tablePresentationBlocks(
                blocks, showResponseMetrics: context.showResponseMetrics)
            let columnWidthChanged = abs(ctx.width - context.width) > 1.0
            let layoutModeChanged = ctx.fullWidthMessages != context.fullWidthMessages
            let widthChanged = columnWidthChanged || layoutModeChanged
            let expandedIdsChanged = context.expandedIds != ctx.expandedIds
            let expansionChanges = context.expandedIds.symmetricDifference(ctx.expandedIds)
            let metricsDisplayChanged = context.showResponseMetrics != ctx.showResponseMetrics
            let previousEditingTurnId = ctx.editingTurnId
            let previousSearchHighlightQuery = ctx.searchHighlightQuery
            let previousSearchCurrentTurnId = ctx.searchCurrentTurnId
            let previousSearchCurrentOccurrence = ctx.searchCurrentOccurrence
            let previousSessionRedactions = ctx.sessionRedactions
            let previousStreaming = ctx.isStreaming
            let previousLastAssistantTurnId = ctx.lastAssistantTurnId
            // NSView backed cells snapshot the theme
            // imperatively in configure(...). wen the user edits the theme
            // mid-conversation, blocks/IDs don't change and Path 1 would
            // early return thus leaving on-screen cells with stale avatar size /
            // fonts. capture the previous theme so we can force a reconfigure
            // (and height-cache flush) like the width change path does.
            // The fingerprint covers every rendered token and the font zoom.
            let previousThemeFingerprint = ctx.theme.renderFingerprint
            let previousInspectionRevision = ctx.theme.inspectionRevision

            if layoutModeChanged {
                heightCache.removeAll()
            } else if columnWidthChanged {
                heightCache.switchWidth(to: context.width)
            }

            ctx = context
            // The update that ends a reply adds its footer, which eases in too.
            scrollAnchor.easesFollowing = isStreaming || previousStreaming
            self.groupHeaderMap = groupHeaderMap

            let themeChanged = previousThemeFingerprint != context.theme.renderFingerprint
                || previousInspectionRevision != context.theme.inspectionRevision
            if themeChanged || metricsDisplayChanged { heightCache.removeAll() }

            // Editing state lives in the context, not in the blocks themselves.
            // Reconfigure affected cells immediately so the UI responds without
            // waiting for a block-level change.
            if context.editingTurnId != previousEditingTurnId {
                reconfigureCellsForTurn(previousEditingTurnId)
                reconfigureCellsForTurn(context.editingTurnId)
            }

            // Find-highlight query also lives in the context, not the blocks.
            // Keep per-block occurrence offsets fresh before any repaint so
            // the current-match translation in the cells never reads stale
            // offsets (block texts grow on every streaming delta).
            recomputeFindOccurrenceOffsets(blocks: blocks)
            // Repaint every materialized cell when the query changes so
            // matches highlight (and un-highlight on close) immediately.
            if context.searchHighlightQuery != previousSearchHighlightQuery {
                reconfigureAllCellsFromLookup(blockLookup)
            } else if context.searchCurrentTurnId != previousSearchCurrentTurnId
                || context.searchCurrentOccurrence != previousSearchCurrentOccurrence
            {
                // Same query, different current match — only the two affected
                // turns need repainting.
                reconfigureCellsForTurn(previousSearchCurrentTurnId)
                if context.searchCurrentTurnId != previousSearchCurrentTurnId {
                    reconfigureCellsForTurn(context.searchCurrentTurnId)
                }
            }

            // Redaction highlights live in the context too. Forget and Stop
            // redacting shrink them with no block change, so repaint the
            // materialized cells or their underlines outlive the redactions.
            if context.sessionRedactions != previousSessionRedactions {
                reconfigureAllCellsFromLookup(blockLookup, invalidatingHeights: false)
            }

            let newIds = blocks.map(\.id)
            // Drop chart "already animated" entries that are no longer in
            // the thread (covers chat switch / session reload).
            if newIds != blockIds {
                if !drawnChartBlockIds.isEmpty {
                    drawnChartBlockIds.formIntersection(newIds)
                }
                if !shownFollowUpBlockIds.isEmpty {
                    shownFollowUpBlockIds.formIntersection(newIds)
                }
                if !chartViewCache.isEmpty || !toolGroupViewCache.isEmpty {
                    let newIdSet = Set(newIds)
                    for key in chartViewCache.keys where !newIdSet.contains(key) {
                        chartViewCache[key]?.removeFromSuperview()
                        chartViewCache.removeValue(forKey: key)
                    }
                    for key in toolGroupViewCache.keys where !newIdSet.contains(key) {
                        toolGroupViewCache[key]?.removeFromSuperview()
                        toolGroupViewCache.removeValue(forKey: key)
                    }
                }
                // Drop measured heights for blocks that left the thread —
                // without this, chat switches / session reloads accumulate
                // stale entries until a width or theme change wipes the cache.
                if !heightCache.isEmpty || !lastNotedHeight.isEmpty {
                    let newIdSet = Set(newIds)
                    heightCache.prune(keeping: newIdSet)
                    for key in lastNotedHeight.keys where !newIdSet.contains(key) {
                        lastNotedHeight.removeValue(forKey: key)
                    }
                }
            }
            // Use uniquingKeysWith instead of uniqueKeysWithValues to avoid a
            // precondition crash if block IDs collide (e.g. stale memoizer cache
            // during session restore). Last-write-wins preserves correct behavior.
            let newLookup = Dictionary(blocks.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
            let newStreamingBlockId = Self.detectStreamingBlockId(in: blocks, isStreaming: isStreaming)

            // Detect streaming-ended transition before any state mutations.
            let streamingJustEnded = streamingBlockId != nil && newStreamingBlockId == nil
            let previousStreamingBlockId = streamingBlockId

            // If the streaming block changed, flush the pending height update
            // so the old row settles. If streaming ended entirely, just cancel
            // the pending work — the post-streaming fix will do a single
            // authoritative measurement with final content, avoiding a
            // double-snap from stale-then-final heights.
            if streamingBlockId != nil, newStreamingBlockId != streamingBlockId {
                if streamingJustEnded {
                    streamingHeightWorkItem?.cancel()
                    streamingHeightWorkItem = nil
                } else {
                    flushPendingHeightUpdate()
                }
            }

            // --- Path 1: No-change early return ---
            if !widthChanged, newIds == blockIds, !hasContentChanges(newLookup: newLookup) {
                ChatPerfTrace.shared.count("applyBlocks.path1.noChange")
                let contextAffectsCells =
                    previousStreaming != context.isStreaming
                    || previousLastAssistantTurnId != context.lastAssistantTurnId
                    || expandedIdsChanged
                    || themeChanged
                    || metricsDisplayChanged
                if contextAffectsCells {
                    reconfigureAllCellsFromLookup(newLookup)
                    if themeChanged || metricsDisplayChanged {
                        // theme changes can alter cell intrinsic size (avatar
                        // diameter, name font size) so re-measure rows too
                        let allRows = IndexSet(integersIn: 0 ..< blockIds.count)
                        if !allRows.isEmpty { noteRowHeightsChanged(allRows) }
                    }
                }
                streamingBlockId = newStreamingBlockId
                return
            }

            // --- Path 1b: width-only (same IDs, same block data) ---
            // Path 3 applies a snapshot but only reconfigures rows whose ContentBlock
            // changed; when only SwiftUI's layout width changes (e.g. sidebar toggle),
            // stableChangedIds is empty so cells would keep stale layout width until
            // some later content update — visible as a gap on the first resize.
            if widthChanged, newIds == blockIds, !hasContentChanges(newLookup: newLookup) {
                ChatPerfTrace.shared.count("applyBlocks.path1b.widthOnly")
                blockLookup = newLookup
                streamingBlockId = newStreamingBlockId
                reconfigureForNewWidth()
                return
            }

            // --- Path 2: In-place update (IDs unchanged, content changed) ---
            if !widthChanged, newIds == blockIds {
                ChatPerfTrace.shared.count("applyBlocks.path2.inPlace")
                if themeChanged || metricsDisplayChanged {
                    // theme edits affect every cell, not just content-changed
                    // ones. reconfigure all and re-measure heights
                    reconfigureAllCellsFromLookup(newLookup)
                    let allRows = IndexSet(integersIn: 0 ..< blockIds.count)
                    if !allRows.isEmpty { noteRowHeightsChanged(allRows) }
                } else {
                    reconfigureChangedCells(newLookup: newLookup, streamId: newStreamingBlockId)
                    reconfigureCells(togglingAnyOf: expansionChanges, from: newLookup)
                }
                blockLookup = newLookup
                streamingBlockId = newStreamingBlockId
                return
            }

            // --- Path 3: Full snapshot ---
            ChatPerfTrace.shared.count("applyBlocks.path3.fullSnapshot")
            applyFullSnapshot(
                newIds: newIds,
                newLookup: newLookup,
                newStreamingBlockId: newStreamingBlockId,
                lastAssistantTurnId: lastAssistantTurnId,
                autoScrollEnabled: autoScrollEnabled,
                isStreaming: isStreaming,
                streamingJustEnded: streamingJustEnded,
                previousStreamingBlockId: previousStreamingBlockId
            )
            // Snapshot only reconfigures cells whose ContentBlock changed.
            // cells reused for unchanged blocks would keep stale theme
            if themeChanged || metricsDisplayChanged {
                reconfigureAllCellsFromLookup(newLookup)
                let allRows = IndexSet(integersIn: 0 ..< blockIds.count)
                if !allRows.isEmpty { noteRowHeightsChanged(allRows) }
            } else {
                reconfigureCells(togglingAnyOf: expansionChanges, from: newLookup)
            }
        }

        // MARK: - Update Paths (Private)

        /// Paths 2 and 3 reconfigure only rows whose block changed, but an
        /// expansion can change in the same update as another row's content
        /// (a browser run opening its card while the turn below it streams).
        private func reconfigureCells(togglingAnyOf toggleIds: Set<String>, from lookup: [String: ContentBlock]) {
            guard !toggleIds.isEmpty, let tableView else { return }
            var affectedRows = IndexSet()
            for (index, id) in blockIds.enumerated() {
                guard let block = lookup[id], toggleIds.contains(where: block.rendersToggleId) else { continue }
                heightCache.removeValue(forKey: id)
                if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? NativeMessageCellView {
                    configureCell(cell, with: block)
                }
                affectedRows.insert(index)
            }
            if !affectedRows.isEmpty { noteRowHeightsChanged(affectedRows) }
        }

        private func hasContentChanges(newLookup: [String: ContentBlock]) -> Bool {
            for id in blockIds {
                if newLookup[id] != blockLookup[id] { return true }
            }
            return false
        }

        /// Path 2: Reconfigure all cells whose content changed without a snapshot reapply.
        /// Streaming cells get debounced height updates; others update height immediately.
        private func reconfigureChangedCells(newLookup: [String: ContentBlock], streamId: String?) {
            guard let tableView else { return }
            var nonStreamingRows = IndexSet()
            var reconfigured = 0

            for (index, id) in blockIds.enumerated() {
                guard newLookup[id] != blockLookup[id],
                    let block = newLookup[id],
                    let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false) as? NativeMessageCellView
                else { continue }

                // Invalidate height cache for changed block. The streaming row
                // is the exception: its cell reports its real measured height
                // via `reportMeasuredHeight`, and the dedup check in
                // `scheduleStreamingHeightUpdate` compares `heightCache[bid]`
                // against `lastNotedHeight[bid]` — wiping the cache breaks that
                // comparison and causes a `noteHeightOfRows` per token.
                if id != streamId {
                    heightCache.removeValue(forKey: id)
                }
                configureCell(cell, with: block)
                reconfigured += 1

                if id == streamId {
                    scheduleStreamingHeightUpdate(row: index)
                } else {
                    nonStreamingRows.insert(index)
                }
            }

            ChatPerfTrace.shared.count("reconfigureChangedCells.rows", reconfigured)
            if !nonStreamingRows.isEmpty {
                noteRowHeightsChanged(nonStreamingRows)
            }
        }

        /// Path 3: Apply a new diffable snapshot and handle scroll anchoring.
        /// After the snapshot is applied, existing cells whose content changed
        /// (but whose ID survived the diff) are reconfigured in place so
        /// tool-call rows update without cell destruction/recreation.
        private func applyFullSnapshot(
            newIds: [String],
            newLookup: [String: ContentBlock],
            newStreamingBlockId: String?,
            lastAssistantTurnId: UUID?,
            autoScrollEnabled: Bool,
            isStreaming: Bool,
            streamingJustEnded: Bool = false,
            previousStreamingBlockId: String? = nil
        ) {
            let oldLookup = blockLookup
            let oldIdSet = Set(blockIds)

            // Deduplicate IDs to prevent NSDiffableDataSource assertion failure.
            // Duplicates can arise from stale BlockMemoizer cache during session restore.
            // Keep the *last* occurrence of each ID so row position aligns with
            // newLookup's last-write-wins dictionary semantics.
            var seenIds = Set<String>()
            seenIds.reserveCapacity(newIds.count)
            let uniqueIds = Array(
                newIds.reversed().filter { seenIds.insert($0).inserted }.reversed()
            )

            // Save the anchor while `blockIds` still matches the table's rows,
            // so the anchor records the block the reader is actually on.
            // Heights noted earlier in this update (editing / find
            // reconfigures) must be in the table first: the anchor is read
            // from row rects.
            flushPendingHeightNotes()
            let wasPinnedToBottom = scrollAnchor.isPinnedToBottom
            scrollAnchor.saveAnchor()

            blockLookup = newLookup
            blockIds = uniqueIds
            streamingBlockId = newStreamingBlockId

            let stableChangedIds = uniqueIds.filter { id in
                oldIdSet.contains(id) && newLookup[id] != oldLookup[id]
            }

            var snapshot = NSDiffableDataSourceSnapshot<MessageSection, String>()
            snapshot.appendSections([.main])
            snapshot.appendItems(uniqueIds, toSection: .main)

            // `animatingDifferences: true` + `defaultRowAnimation = []` (see
            // setupDataSource): incremental insert/remove/move with cell reuse
            // and no visible animation. AppKit applies the diff synchronously,
            // so the follow-up work runs straight after the call returns.
            //
            // Deliberately NOT in the apply completion handler: AppKit invokes
            // that handler from inside its own `endUpdates`, and any
            // `noteHeightOfRows` issued from there (the reconfigure and the
            // post-streaming height fix both do) opens a nested
            // begin/endUpdates that re-runs the same completion — unbounded
            // recursion and a stack overflow. Running here, outside AppKit's
            // update transaction, the row updates are already committed and
            // `noteHeightOfRows` is an ordinary call.
            dataSource?.apply(snapshot, animatingDifferences: true)

            if !stableChangedIds.isEmpty {
                var reconfiguredRows = IndexSet()
                for id in stableChangedIds {
                    if let row = rowIndexByBlockId[id],
                        let block = blockLookup[id],
                        let cell = tableView?.view(
                            atColumn: 0,
                            row: row,
                            makeIfNecessary: false
                        ) as? NativeMessageCellView
                    {
                        heightCache.removeValue(forKey: id)
                        configureCell(cell, with: block)
                        reconfiguredRows.insert(row)
                    }
                }
                if !reconfiguredRows.isEmpty {
                    noteRowHeightsChanged(reconfiguredRows)
                }
            }

            // Every cell AppKit built or we reconfigured during the apply
            // reported its measured height into the pending set; note them
            // all in one call before the document frame is read.
            flushPendingHeightNotes()
            refreshVisibleBubbleJoins()

            // Unlike `reloadData`, the incremental apply defers the
            // document-frame recalculation; the scroll handlers below read
            // `documentView.frame.height`, so tile now.
            tableView?.tile()

            handlePostSnapshotScroll(
                lastAssistantTurnId: lastAssistantTurnId,
                autoScrollEnabled: autoScrollEnabled,
                wasPinnedToBottom: wasPinnedToBottom,
                isStreaming: isStreaming
            )

            // When streaming ends, the last throttled height measurement
            // may not reflect the final content. Reconfigure the cell and
            // schedule a deferred re-measurement after the hosting view's
            // layout has settled, then re-pin scroll position.
            if streamingJustEnded, let streamId = previousStreamingBlockId,
                let row = rowIndexByBlockId[streamId]
            {
                schedulePostStreamingHeightFix(streamId: streamId, row: row)
            }
        }

        /// Post-snapshot scroll: a new exchange (its assistant header just
        /// appeared) → glide to the bottom and follow it; following → stay at
        /// the bottom; otherwise → restore anchor.
        /// `wasPinnedToBottom` must be captured before `apply()` since the
        /// snapshot may shift bounds first.
        ///
        /// The new-exchange scroll is gated on `isStreaming`: we only
        /// auto-scroll while a response is actively generating. At
        /// completion, `completeRunCleanup` trims a trailing empty assistant
        /// turn, which shifts `lastAssistantTurnId` back to an earlier turn
        /// whose header still exists. Without the gate that identity change
        /// re-fires the scroll and yanks the viewport every time a
        /// tool/agent response finishes — visible as a jump while the user
        /// has scrolled away. When not streaming we preserve the user's
        /// position (following → bottom, otherwise → restore anchor).
        private func handlePostSnapshotScroll(
            lastAssistantTurnId: UUID?,
            autoScrollEnabled: Bool,
            wasPinnedToBottom: Bool,
            isStreaming: Bool
        ) {
            // First snapshot after a remount (tab switch): put the reader back
            // where they left this session. A pinned reader takes the normal
            // bottom path below; a restore whose block is gone falls through.
            if let restore = pendingScrollRestore, !blockIds.isEmpty {
                pendingScrollRestore = nil
                if !restore.isPinnedToBottom,
                    scrollAnchor.restorePosition(restore, rowForBlockId: { rowIndexByBlockId[$0] })
                {
                    // Keep the next streaming snapshot from homing to the
                    // current turn's header and undoing the restore.
                    lastScrolledToTurnId = lastAssistantTurnId
                    beginRestoreHold(restore)
                    return
                }
            }

            if autoScrollEnabled,
                isStreaming,
                let turnId = lastAssistantTurnId,
                turnId != lastScrolledToTurnId
            {
                lastScrolledToTurnId = turnId
                if rowIndexByBlockId["header-\(turnId.uuidString)"] != nil {
                    scrollAnchor.scrollToBottom(animated: true)
                    return
                }
            }
            if wasPinnedToBottom {
                scrollAnchor.easesFollowing ? scrollAnchor.followAppendedRows() : scrollAnchor.scrollToBottom()
            } else {
                scrollAnchor.restoreAnchor()
            }
        }

        /// Record the reading position on the session so the next mount
        /// (after a tab switch) can restore it. Called on unmount.
        func saveScrollPosition() {
            // A mount that never showed rows has nothing new to say; keep the
            // earlier saved position instead of wiping it.
            guard !blockIds.isEmpty else { return }
            let position = scrollAnchor.capturePosition { row in
                row >= 0 && row < blockIds.count ? blockIds[row] : nil
            }
            scrollPositionStore?.position = position
        }

        // MARK: - Cell Factory

        private func dequeueAndConfigure(tableView: NSTableView, row: Int, blockId: String) -> NSView {
            let cell: NativeMessageCellView
            if let reused = tableView.makeView(
                withIdentifier: NativeMessageCellView.reuseId,
                owner: nil
            ) as? NativeMessageCellView {
                cell = reused
            } else {
                cell = NativeMessageCellView(frame: .zero)
                cell.identifier = NativeMessageCellView.reuseId
            }

            if let block = blockLookup[blockId] {
                configureCell(cell, with: block)
            }
            return cell
        }

        private func configureCell(_ cell: NativeMessageCellView, with block: ContentBlock) {
            ChatPerfTrace.shared.time("configureCell") {
                // A cell's nested children each report a height while it is
                // configured (one per tool-call row, per thinking segment);
                // note the row once for the whole configure.
                withHeightNoteBatch {
                    let groupId = groupHeaderMap[block.turnId] ?? block.turnId
                    var context = ctx
                    context.expandedIds = expandedIds
                    context.isTurnHovered = hoveredGroupId == groupId
                    context.responseStatsForTurn = { [weak self] in self?.responseStatsByTurn[$0] }
                    if let row = rowIndexByBlockId[block.id] {
                        (context.bubbleJoinsPrevious, context.bubbleJoinsNext) = bubbleJoins(atRow: row)
                    }
                    cell.configure(block: block, context: context)
                }
            }
        }

        private func isAssistantParagraph(atRow row: Int) -> Bool {
            guard row >= 0, row < blockIds.count, let block = blockLookup[blockIds[row]],
                case let .paragraph(_, _, _, role) = block.kind
            else { return false }
            return role == .assistant
        }

        /// Whether the rows above and below `row` continue its assistant bubble.
        private func bubbleJoins(atRow row: Int) -> (previous: Bool, next: Bool) {
            guard isAssistantParagraph(atRow: row) else { return (false, false) }
            return (isAssistantParagraph(atRow: row - 1), isAssistantParagraph(atRow: row + 1))
        }

        /// Row inserts and removals change which paragraphs touch without
        /// reconfiguring the neighbours, so re-derive the joins on visible rows.
        private func refreshVisibleBubbleJoins() {
            guard let tableView else { return }
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.length > 0 else { return }
            for row in max(0, visible.location - 1) ..< min(blockIds.count, NSMaxRange(visible) + 1) {
                guard
                    let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                        as? NativeMessageCellView
                else { continue }
                let joins = bubbleJoins(atRow: row)
                cell.setBubbleJoins(previous: joins.previous, next: joins.next)
            }
        }

        // MARK: - Context-Driven Reconfiguration

        private func reconfigureCellsForTurn(_ turnId: UUID?) {
            guard let turnId, let tableView else { return }
            withHeightNoteBatch {
                var affectedRows = IndexSet()
                for (index, blockId) in blockIds.enumerated() {
                    guard let block = blockLookup[blockId], block.turnId == turnId else { continue }
                    if let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false)
                        as? NativeMessageCellView
                    {
                        heightCache.removeValue(forKey: blockId)
                        configureCell(cell, with: block)
                    }
                    affectedRows.insert(index)
                }
                guard !affectedRows.isEmpty else { return }
                noteRowHeightsChanged(affectedRows)
            }
        }

        /// Reconfigure every visible row when block data is unchanged but `CellRenderingContext` changed
        /// (e.g. `isStreaming`, `lastAssistantTurnId`).
        /// A new width changes every row's height, including rows off screen
        /// whose cells don't exist: those are noted too, so the table asks
        /// again (the estimate at the new width) instead of keeping the old
        /// width's height until something else notes them.
        private func reconfigureForNewWidth() {
            withHeightNoteBatch {
                reconfigureAllCellsFromLookup(blockLookup, invalidatingHeights: false)
                if !blockIds.isEmpty { noteRowHeightsChanged(IndexSet(integersIn: 0 ..< blockIds.count)) }
            }
        }

        /// `invalidatingHeights: false` keeps what other widths remember for
        /// these rows: a new width alone changes nothing they measured there.
        private func reconfigureAllCellsFromLookup(
            _ newLookup: [String: ContentBlock], invalidatingHeights: Bool = true
        ) {
            guard let tableView else { return }
            withHeightNoteBatch {
                var affectedRows = IndexSet()
                for (index, id) in blockIds.enumerated() {
                    guard let block = newLookup[id],
                        let cell = tableView.view(atColumn: 0, row: index, makeIfNecessary: false)
                            as? NativeMessageCellView
                    else { continue }
                    if invalidatingHeights { heightCache.removeValue(forKey: id) }
                    configureCell(cell, with: block)
                    affectedRows.insert(index)
                }
                guard !affectedRows.isEmpty else { return }
                ChatPerfTrace.shared.count("reconfigureAllCells.rows", affectedRows.count)
                noteRowHeightsChanged(affectedRows)
            }
        }

        // MARK: - Streaming Height Updates

        private func scheduleStreamingHeightUpdate(row: Int) {
            // Leading-edge throttle: if a work item is already pending, let it
            // fire on its scheduled tick instead of cancel-and-reschedule. Tokens
            // arriving faster than `streamingHeightInterval` would otherwise
            // starve the work item indefinitely — the row (and the follow
            // re-pin its height note triggers) would lag until streaming pauses.
            if streamingHeightWorkItem != nil { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.streamingHeightWorkItem = nil
                guard let tv = self.tableView, row < tv.numberOfRows else { return }
                ChatPerfTrace.shared.count("streamingHeightUpdate.fire")

                // skip when the measured height didn't actually change since the
                // last noteHeightOfRows for this row. Happens constantly when
                // tokens land within the current last line — height is identical
                // yet we'd otherwise cascade-repaint every row below it
                if row < self.blockIds.count {
                    let bid = self.blockIds[row]
                    if let h = self.heightCache[bid], let noted = self.lastNotedHeight[bid],
                        abs(h - noted) < 0.5
                    {
                        ChatPerfTrace.shared.count("streamingHeightUpdate.skipped")
                        return
                    }
                }

                self.noteRowHeightsChanged(IndexSet(integer: row))
            }
            streamingHeightWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + streamingHeightInterval, execute: work)
        }

        private func flushPendingHeightUpdate() {
            guard let work = streamingHeightWorkItem else { return }
            work.cancel()
            streamingHeightWorkItem = nil

            guard let tv = tableView, let streamId = streamingBlockId,
                let row = rowIndexByBlockId[streamId],
                row < tv.numberOfRows
            else { return }

            noteRowHeightsChanged(IndexSet(integer: row))
        }

        /// After streaming ends, reconfigure the previously streaming cell
        /// with its final content and re-measure its height in one shot.
        /// Called from the snapshot-apply completion handler so it runs
        /// *after* the diffable data source has finished updating.
        private func schedulePostStreamingHeightFix(streamId: String, row: Int) {
            guard let block = blockLookup[streamId],
                let tv = tableView, row < tv.numberOfRows
            else { return }

            // Reconfigure the cell with final content (isStreaming: false).
            // Path 3's snapshot apply doesn't reconfigure cells whose IDs
            // haven't changed, so the cell may still show stale state.
            withHeightNoteBatch {
                if let cell = tv.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeMessageCellView {
                    heightCache.removeValue(forKey: streamId)
                    configureCell(cell, with: block)
                }
                noteRowHeightsChanged(IndexSet(integer: row))
            }
        }

        // MARK: - Hover Tracking

        private func handleMouseMoved(windowPoint: NSPoint) {
            ChatPerfTrace.shared.count("hover.mouseMoved")
            guard let tableView else { return setHoveredGroup(nil) }
            let point = tableView.convert(windowPoint, from: nil)
            let row = tableView.row(at: point)

            guard row >= 0, row < blockIds.count,
                let block = blockLookup[blockIds[row]]
            else {
                return setHoveredGroup(nil)
            }
            // Assistant turns expose their actions via a pinned footer row
            // (see ContentBlockKind.assistantActions)
            // hovering them must not
            // trigger per-row reconfigures.
            // Clearing hover also tears down any
            // lingering user-turn hover if the cursor just moved off one
            if block.role == .assistant {
                return setHoveredGroup(nil)
            }
            setHoveredGroup(groupHeaderMap[block.turnId] ?? block.turnId)
        }

        private func setHoveredGroup(_ newGroupId: UUID?) {
            guard hoveredGroupId != newGroupId else { return }
            ChatPerfTrace.shared.count("hover.groupChanged")
            let oldGroupId = hoveredGroupId
            hoveredGroupId = newGroupId

            guard let tableView else { return }
            let range = tableView.rows(in: tableView.visibleRect)
            var reconfiguredRows = 0
            var fastPathRows = 0
            withHeightNoteBatch {
                for row in range.location ..< (range.location + range.length) {
                    guard row < blockIds.count,
                        let block = blockLookup[blockIds[row]]
                    else { continue }
                    let groupId = groupHeaderMap[block.turnId] ?? block.turnId
                    guard groupId == oldGroupId || groupId == newGroupId else { continue }
                    guard
                        let cell = tableView.view(
                            atColumn: 0,
                            row: row,
                            makeIfNecessary: false
                        ) as? NativeMessageCellView
                    else { continue }

                    // for header rows, use the fast hover path
                    if case .header = block.kind {
                        cell.setTurnHovered(groupId == newGroupId)
                        fastPathRows += 1
                    } else {
                        configureCell(cell, with: block)
                        reconfiguredRows += 1
                    }
                }
            }
            ChatPerfTrace.shared.count("hover.fastPathRows", fastPathRows)
            ChatPerfTrace.shared.count("hover.reconfigureRows", reconfiguredRows)
        }

        // MARK: - NSTableViewDelegate

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        /// A row coming into view stands at the height held for its block.
        /// NSTableView keeps its own height per row and asks again only for
        /// noted rows, so an answer given before the block was known (the
        /// 44pt fallback) or at an older width would stay, clipping the cell
        /// once its measured height matches what is already held here.
        func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
            guard row >= 0, row < blockIds.count else { return }
            let id = blockIds[row]
            DispatchQueue.main.async { [weak self] in
                guard let self, let tableView = self.tableView, let row = self.rowIndexByBlockId[id],
                    row < tableView.numberOfRows, let held = self.heightCache[id],
                    abs(tableView.rect(ofRow: row).height - held) > 0.5
                else { return }
                ChatPerfTrace.shared.count("rowHeight.reconciled")
                self.noteRowHeightsChanged(IndexSet(integer: row))
            }
        }

        /// Height delegate — avoids Auto Layout cascade on every scroll event.
        /// Returns cached heights where available, otherwise uses the estimator.
        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard row < blockIds.count,
                let block = blockLookup[blockIds[row]]
            else { return 44 }

            // return cached height if we have it
            if let cached = heightCache[block.id] {
                lastNotedHeight[block.id] = cached
                return cached
            }

            // `expandedIds` is the sole source of truth and the thinking blocks
            // start collapsed by default and open only when the user taps
            let isExpanded = expandedIds.contains(block.id)
            let h = NativeCellHeightEstimator.estimatedHeight(
                for: block,
                width: ctx.width,
                theme: ctx.theme,
                isExpanded: isExpanded,
                fullWidthMessages: ctx.fullWidthMessages
            )
            heightCache.setEstimate(h, for: block.id)
            lastNotedHeight[block.id] = h
            return h
        }

        /// Called by a cell after it has been laid out to update the height cache.
        /// Triggers a height invalidation if the actual height differs from the estimate.
        func reportMeasuredHeight(_ height: CGFloat, forBlockId blockId: String, row: Int) {
            guard let tv = tableView else { return }
            // Inside a batch (any `applyBlocks` / cell configure): record
            // the height and let the batch note the row once. Rows AppKit
            // is still inserting (row >= numberOfRows during a snapshot
            // apply) are resolved again at flush time, after the apply.
            if heightNoteBatchDepth > 0 {
                let existing = heightCache[blockId]
                heightCache[blockId] = height
                if abs((existing ?? 0) - height) > 0.5 {
                    pendingHeightNoteIds.insert(blockId)
                }
                return
            }
            guard row < tv.numberOfRows else { return }
            let existing = heightCache[blockId]
            let delta = abs((existing ?? 0) - height)
            heightCache[blockId] = height
            // 2pt was too coarse — short rows (user bubble + corner stroke) looked clipped before the next scroll
            if delta > 0.5 {
                scrollAnchor.keepingVisibleContent(whileChanging: IndexSet(integer: row)) {
                    NSAnimationContext.beginGrouping()
                    NSAnimationContext.current.duration = 0
                    tv.noteHeightOfRows(withIndexesChanged: IndexSet(integer: row))
                    NSAnimationContext.endGrouping()
                }
                reapplyHeldRestore()
            }
        }

        /// Overload called from native cells that only know their blockId.
        /// Looks up the row from the coordinator's blockIds array.
        func reportMeasuredHeight(_ height: CGFloat, forBlockId blockId: String) {
            guard let row = rowIndexByBlockId[blockId] else { return }
            reportMeasuredHeight(height, forBlockId: blockId, row: row)
        }

        // MARK: - Helpers

        // MARK: - Minimap: active-turn tracking

        /// Throttled update — coalesces rapid scroll events.
        func scheduleVisibleUserTurnUpdate() {
            minimapUpdateWork?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.updateVisibleUserTurn() }
            minimapUpdateWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + minimapUpdateInterval, execute: work)
        }

        /// Pick the user-message turn whose row is closest to (but not below)
        /// an anchor point ~20% down the visible rect. Falls back to the
        /// first user message below the anchor if none above.
        private func updateVisibleUserTurn() {
            guard let tableView, let scrollView else { return }
            guard let callback = onVisibleTopUserTurnChanged else { return }

            var newTurnId: UUID? = nil

            if !blockIds.isEmpty {
                let clip = scrollView.contentView
                // Anchor ~20% below the top of the visible area so the active
                // marker feels tied to "what you're reading" rather than the
                // very top edge (which often shows previous context).
                let anchorY = clip.bounds.origin.y + clip.bounds.height * 0.2
                var anchorRow = tableView.row(at: NSPoint(x: 0, y: anchorY))
                if anchorRow < 0 {
                    // Point fell in empty area (past content end); clamp to last row.
                    anchorRow = blockIds.count - 1
                }
                anchorRow = min(anchorRow, blockIds.count - 1)

                // Walk backwards from the anchor to find the nearest user message.
                var row = anchorRow
                while row >= 0 {
                    if let block = blockLookup[blockIds[row]], case .userMessage = block.kind {
                        newTurnId = block.turnId
                        break
                    }
                    row -= 1
                }

                // No user message at or above the anchor → look below instead.
                if newTurnId == nil {
                    var forward = anchorRow + 1
                    while forward < blockIds.count {
                        if let block = blockLookup[blockIds[forward]],
                            case .userMessage = block.kind
                        {
                            newTurnId = block.turnId
                            break
                        }
                        forward += 1
                    }
                }
            }

            guard newTurnId != lastEmittedUserTurnId else { return }
            lastEmittedUserTurnId = newTurnId
            callback(newTurnId)
        }

        // MARK: - Minimap: scroll to turn

        /// Scroll the thread so the given user-message turn is near the top
        /// of the visible area. Used by the minimap row-click handler.
        ///
        /// Two auto-scroll behaviors fight this if left alone:
        ///   1. `wasPinnedToBottom` → `scrollToBottom()` inside
        ///      `handlePostSnapshotScroll` snaps back to bottom on the next
        ///      streaming delta.
        ///   2. New turn auto scroll (different `lastAssistantTurnId`) jumps
        ///      to the new assistant header while the model is still streaming.
        /// we neutralize both before kicking off our animation.
        func scrollToTurn(_ turnId: UUID) {
            // Prefer the user-message block; fall back to the turn's header.
            let userBlockId = "usermsg-\(turnId.uuidString)"
            let headerBlockId = "header-\(turnId.uuidString)"
            let row =
                topicRow(startingAt: turnId)
                ?? rowIndexByBlockId[userBlockId]
                ?? rowIndexByBlockId[headerBlockId]
            guard let targetRow = row else { return }
            scrollToRow(targetRow)
        }

        /// The row of the topic that starts at this turn, open or closed.
        private func topicRow(startingAt turnId: UUID) -> Int? {
            blockIds.firstIndex {
                guard let block = blockLookup[$0], block.turnId == turnId, case .foldedTopic = block.kind else { return false }
                return true
            }
        }

        private func isRowVisible(_ row: Int) -> Bool {
            guard let tableView else { return false }
            return tableView.visibleRect.contains(tableView.rect(ofRow: row).origin)
        }

        /// Rebuild `findOccurrenceOffsets` for the active query. Walks the
        /// blocks in display order accumulating a per-turn occurrence count,
        /// mirroring how `ChatFindMatcher` indexes occurrences over the
        /// turn's full content.
        ///
        /// Scoped to the *current match's* turn: offsets are only ever read
        /// by `CellRenderingContext.searchCurrentIndex`, which returns early
        /// for every other turn. This runs from `applyBlocks` — i.e. on
        /// every streaming delta while the find bar is open — so scanning
        /// one turn instead of the whole conversation is what keeps it off
        /// Sentry's app-hang radar.
        func recomputeFindOccurrenceOffsets(blocks: [ContentBlock]) {
            let query = ctx.searchHighlightQuery
            guard !query.isEmpty, let currentTurnId = ctx.searchCurrentTurnId else {
                if !findOccurrenceOffsets.isEmpty { findOccurrenceOffsets = [:] }
                return
            }
            var offsets: [String: Int] = [:]
            var running = 0
            for block in blocks where block.turnId == currentTurnId {
                guard let text = block.searchableText else { continue }
                offsets[block.id] = running
                running += ChatFindMatcher.occurrenceCount(of: query, in: text)
            }
            findOccurrenceOffsets = offsets
        }

        // MARK: - Find bar: scroll to match occurrence

        /// Scroll so the block rendering the given occurrence (within the
        /// turn's content) is near the top of the visible area. Falls back
        /// to the turn header when the occurrence can't be located (e.g.
        /// the query straddles a block boundary).
        func scrollToFindMatch(turnId: UUID, occurrence: Int) {
            let query = ctx.searchHighlightQuery
            guard !query.isEmpty else {
                scrollToTurn(turnId)
                return
            }
            var running = 0
            for blockId in blockIds {
                guard let block = blockLookup[blockId], block.turnId == turnId,
                    let text = block.searchableText
                else { continue }
                let count = ChatFindMatcher.occurrenceCount(of: query, in: text)
                if occurrence < running + count {
                    if let row = rowIndexByBlockId[blockId] {
                        scrollToOccurrence(row: row, localOccurrence: occurrence - running)
                        return
                    }
                    break
                }
                running += count
            }
            scrollToTurn(turnId)
        }

        /// Scroll so the given occurrence *within* the row's text is
        /// comfortably visible. Rows can be far taller than the viewport
        /// (a single message with dozens of matches), so scrolling to the
        /// row's top — what `scrollToRow` does — never reaches occurrences
        /// in the lower part of the cell. Reads the occurrence's line rect
        /// from the materialized cell; when the cell isn't materialized yet
        /// (match far offscreen), scrolls to the row first and retries once
        /// the cell exists.
        private func scrollToOccurrence(row: Int, localOccurrence: Int, attempt: Int = 0) {
            guard let tableView, let scrollView else { return }
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false)
                as? NativeMessageCellView,
                let rect = cell.searchOccurrenceRect(localOccurrence)
            {
                let rectInTable = cell.convert(rect, to: tableView)
                let clipBounds = scrollView.contentView.bounds
                // Already comfortably visible (a viewport inset by a margin
                // top and bottom)? Don't move — matches the browser behavior
                // of only scrolling when the hit would otherwise be missed.
                let comfortZone = clipBounds.insetBy(dx: 0, dy: 48)
                if comfortZone.contains(rectInTable) {
                    return
                }
                scrollAnchor.unpinFromBottom()
                lastScrolledToTurnId = ctx.lastAssistantTurnId
                let maxY = max(0, tableView.bounds.height - clipBounds.height)
                // Land the match around the upper third of the viewport.
                let targetY = min(maxY, max(0, rectInTable.midY - clipBounds.height * 0.35))
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = ThemeManager.shared.currentTheme.motion.standardInterval
                    ctx.allowsImplicitAnimation = true
                    scrollView.contentView.setBoundsOrigin(
                        NSPoint(x: clipBounds.origin.x, y: targetY)
                    )
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.scheduleVisibleUserTurnUpdate()
                }
                return
            }

            scrollToRow(row)
            guard attempt < 2 else { return }
            // Row-top scroll materializes the cell (and its highlight pass);
            // retry the precise scroll once layout has settled.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.scrollToOccurrence(
                    row: row, localOccurrence: localOccurrence, attempt: attempt + 1)
            }
        }

        private func scrollToRow(_ targetRow: Int, attempt: Int = 0) {
            guard let tableView, let scrollView, targetRow < tableView.numberOfRows else { return }

            // drop pinned to bottom so subsequent applyBlocks restore our
            // anchor instead of snapping back to bottom
            scrollAnchor.unpinFromBottom()

            // mark the current assistant turn as already handled so the
            // new turn auto-scroll path doesn't fire mid-animation
            lastScrolledToTurnId = ctx.lastAssistantTurnId

            let rowRect = tableView.rect(ofRow: targetRow)
            // Leave a little breathing room above the target.
            let targetY = max(0, rowRect.origin.y - 12)

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = ThemeManager.shared.currentTheme.motion.standardInterval
                ctx.allowsImplicitAnimation = true
                scrollView.contentView.setBoundsOrigin(
                    NSPoint(x: scrollView.contentView.bounds.origin.x, y: targetY)
                )
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }

            // Schedule an active-marker refresh after the animation settles so
            // the minimap highlights the newly visible turn.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak tableView] in
                guard let self else { return }
                self.scheduleVisibleUserTurnUpdate()

                // Row heights are measured lazily: scrolling to a row that
                // was never materialized lands on its *estimated* rect, then
                // the newly visible cells report real heights and shift the
                // content out from under the target (this is why jumping to
                // matches far outside the visible area missed). Re-measure
                // after settling and correct, converging in a few passes.
                guard let scrollView = self.scrollView, let tableView,
                    targetRow < tableView.numberOfRows
                else { return }
                let settledRect = tableView.rect(ofRow: targetRow)
                let settledY = scrollView.contentView.bounds.origin.y
                let correctedTargetY = max(0, settledRect.origin.y - 12)
                if abs(settledY - correctedTargetY) > 8, attempt < 3 {
                    self.scrollToRow(targetRow, attempt: attempt + 1)
                }
            }
        }

        /// Auto-expand newly inserted thinking blocks by recording their id in
        /// `expandedIds` (and the session store). A block counts as "new" if
        /// its id isn't in `oldLookup`. We only seed during the owning turn's
        /// streaming phase so restored session thinking blocks stay collapsed
        private func seedExpandedIdsForNewThinkingBlocks(
            newLookup: [String: ContentBlock],
            oldLookup: [String: ContentBlock],
            isStreaming: Bool,
            streamingTurnId: UUID?
        ) {
            guard isStreaming, let streamingTurnId else { return }
            for (id, block) in newLookup {
                guard case .thinking = block.kind,
                    block.turnId == streamingTurnId,
                    oldLookup[id] == nil,
                    !expandedIds.contains(id)
                else { continue }
                expandedIds.insert(id)
                sessionExpandedStore?.expand(id)
            }
        }

        private static func detectStreamingBlockId(in blocks: [ContentBlock], isStreaming: Bool) -> String? {
            guard isStreaming else { return nil }
            return blocks.last(where: {
                if case .paragraph(_, _, true, _) = $0.kind { return true }
                if case .thinking(_, _, true, _) = $0.kind { return true }
                if case .typingIndicator = $0.kind { return true }
                if case let .activityGroup(children) = $0.kind {
                    return children.contains {
                        if case .thinking(_, _, true, _) = $0.kind { return true }
                        if case let .fileDiff(diff) = $0.kind { return diff.isStreamingPreview }
                        return false
                    }
                }
                return false
            })?.id
        }
    }
}
