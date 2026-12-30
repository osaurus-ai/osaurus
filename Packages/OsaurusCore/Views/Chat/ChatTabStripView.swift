//
//  ChatTabStripView.swift
//  osaurus
//
//  Tab strip for chat windows, hosted in the title bar over the content
//  column. Every open chat of the window is a tab, whichever agent it is
//  with: equal-width tabs from the leading edge, each with its agent's
//  avatar, its title and a trailing ×. The active tab is a filled pill;
//  inactive tabs are flat labels separated by hairlines that hide next to
//  the active or hovered tab. "+" and the overflow menu follow the last tab.
//

import AppKit
import SwiftUI

struct ChatTabStripView: View {
    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.nativeCatalogPreview) private var catalogPreview
    private var theme: any ThemeProtocol {
        if catalogPreview { return inheritedTheme.catalogFamily(43, enabled: enabled) }
        return windowState.theme.catalogFamily(43, enabled: enabled)
    }
    @ObservedObject var windowState: ChatWindowState
    /// Fallback for the width of the chrome preceding this item, used only
    /// until the first live measurement lands (see `measuredChromeX`).
    var leadingChromeWidth: CGFloat = 152

    /// The strip's actual leading x in WINDOW coordinates, measured from
    /// AppKit. Guessing this from constants proved fragile (toolbar
    /// inter-item spacing varies with the empty back slot and OS version);
    /// measuring makes the inset exact by construction. It only depends on
    /// the chrome BEFORE the strip, so it holds still during a window resize.
    @State private var measuredChromeX: CGFloat?

    /// Fallback for the width of the chrome AFTER this item (the inspector
    /// toggle and window pin, plus toolbar padding), used only until the
    /// first live measurement lands (see `measuredTrailingChrome`).
    var trailingChromeWidth: CGFloat = 80

    /// Width of the window-wide header hosting the strip, whose coordinate
    /// space is `headerSpace`. When set, the chrome on either side comes
    /// from SwiftUI's layout: an AppKit reader inside the same host can
    /// report before the host has placed it and is not told when it moves.
    var headerWidth: CGFloat? = nil
    nonisolated static let headerSpace = "ChatTabStripView.header"
    /// The strip's frame in `headerSpace`.
    @State private var headerFrame: CGRect?

    private var leadingChrome: CGFloat { headerFrame?.minX ?? measuredChromeX ?? leadingChromeWidth }
    private var trailingChrome: CGFloat {
        if let headerWidth, let headerFrame, headerWidth > 0 { return max(0, headerWidth - headerFrame.maxX) }
        return measuredTrailingChrome ?? trailingChromeWidth
    }

    /// Distance from the strip's trailing edge to the window's trailing
    /// edge, measured from AppKit like `measuredChromeX`. Only depends on
    /// the chrome after the strip, so it too holds still during a resize.
    @State private var measuredTrailingChrome: CGFloat?

    /// Last laid-out strip width, for drag math that runs outside `body`.
    @State private var lastStripWidth: CGFloat = 0

    /// Width the tabs may use, given the space the container hands the
    /// strip. The strip does not size itself: the toolbar item is flexible
    /// (AppKit gives it whatever lies between the sidebar button and the
    /// trailing items, in the same layout pass as the window resize), so a
    /// fast resize can never race a measurement.
    private func stripWidth(in available: CGFloat) -> CGFloat {
        max(0, available - leadingInset - trailingInset)
    }

    /// How far the strip must start past its own leading edge so the first
    /// tab lands at the content area's left edge: the sidebar's width less
    /// the chrome (sidebar button, toolbar padding) already ahead of the
    /// strip. Zero when the sidebar is narrower than that chrome.
    static func leadingInset(sidebarWidth: CGFloat, chromeWidth: CGFloat) -> CGFloat {
        max(0, sidebarWidth - chromeWidth)
    }

    /// Mirror image for the right rail: the inspector's width less the
    /// chrome (rail toggle, pin, toolbar padding) already after the strip,
    /// so the last tab and "+" end at the chat column's trailing edge
    /// instead of running under the rail. Zero while the rail is closed or
    /// narrower than that chrome.
    static func trailingInset(inspectorWidth: CGFloat, chromeWidth: CGFloat) -> CGFloat {
        max(0, inspectorWidth - chromeWidth)
    }

    /// Hover is tracked at strip level (not per item) so separators can
    /// hide beside the hovered tab.
    @State private var hoveredTabId: UUID?

    /// Drag-to-reorder: the tab under the pointer and how far it has been
    /// pulled from its slot. Reordering happens LIVE as the pointer crosses
    /// a neighbour's midpoint, so the offset is re-based by one
    /// slot pitch on every swap to keep the chip glued to the pointer.
    @State private var draggingTabId: UUID?
    @State private var dragOffset: CGFloat = 0

    /// Keeps the first tab at the CONTENT area's left edge while the
    /// sidebar is open — without it the tabs float over the sidebar.
    /// `sidebarColumnWidth` is the rail's on-screen width as `ChatView`
    /// laid it out: 0 while hidden or pushed aside by the inspector at
    /// narrow widths (the tabs return to the window's left edge), and the
    /// LIVE value during a resize drag — reading the persisted defaults key
    /// here instead made the tabs lag the rail until the drag released.
    private var leadingInset: CGFloat {
        let sidebar = windowState.sidebarColumnWidth
        let inset = Self.leadingInset(
            sidebarWidth: sidebar > 0 ? ChatShellLayout.railWidth + sidebar : 0,
            chromeWidth: leadingChrome)
        return inset + Self.edgeGap
    }

    /// The one visual gap the strip keeps around its parts: from an open
    /// rail's divider to the first tab, from the last tab to "+", and from
    /// "+" to the right rail's divider.
    static let edgeGap: CGFloat = 12
    /// Transparent padding `HeaderActionButton` wraps around its circle;
    /// gaps beside the "+" button subtract it so the VISIBLE gap is `edgeGap`.
    private static let headerButtonPadding: CGFloat = 4

    /// Keeps the tabs clear of the right rail (chat inspector or Project
    /// Settings). `inspectorColumnWidth` is the rail's on-screen width as
    /// `ChatView` laid it out — squeezed at narrow windows, live during a
    /// resize drag — so the strip tracks it without a second computation.
    private var trailingInset: CGFloat {
        let inset = Self.trailingInset(
            inspectorWidth: windowState.inspectorColumnWidth,
            chromeWidth: trailingChrome)
        return inset > 0 ? inset + Self.edgeGap : max(0, Self.edgeGap - headerPadding)
    }

    var body: some View {
        GeometryReader { proxy in
            let width = stripWidth(in: proxy.size.width)
            // Every tab renders at `maxTabWidth`, computed so the tabs
            // fill the track and the row NEVER exceeds the strip. An
            // overflowing row would push the "+" button outside the
            // toolbar item's bounds, where it still draws but no longer
            // hit-tests.
            tabsRow(stripWidth: width)
                // Tabs slide over when a neighbor closes. Opening stays
                // un-animated: `newTab()` disables animations in its
                // transaction so the strip doesn't interpolate while
                // ChatView remounts for the fresh session.
                .animation(
                    theme.motion.quick,
                    value: windowState.stripTabs.map(\.id)
                )
                .frame(width: width, alignment: .leading)
                .frame(height: Self.inspectionStripHeight(theme))
                .padding(.leading, leadingInset)
                .onChange(of: width, initial: true) { _, newWidth in
                    lastStripWidth = newWidth
                }
        }
        .frame(height: Self.inspectionStripHeight(theme))
        // The strip fills the toolbar, so its empty space must still
        // move the window the way the title bar it covers would.
        .background(WindowDragArea())
        .onGeometryChange(for: CGRect?.self) { [inHeader = headerWidth != nil] proxy in
            inHeader ? proxy.frame(in: .named(Self.headerSpace)) : nil
        } action: { frame in
            headerFrame = frame
        }
        // Anchored to the strip's OUTER leading edge (the inset lies
        // inside the measured bounds, so the reading is the pre-inset
        // chrome edge — no feedback loop).
        .background(alignment: .leading) {
            if headerWidth == nil {
                WindowEdgeReader(edge: .leading) { x in
                    if abs((measuredChromeX ?? -1) - x) > 0.5 {
                        measuredChromeX = x
                    }
                }
                .frame(width: 0)
            }
        }
        // Same at the OUTER trailing edge: the distance from there to
        // the window's edge is the trailing chrome, whatever AppKit (or
        // the full-screen header) puts after the strip.
        .background(alignment: .trailing) {
            if headerWidth == nil {
                WindowEdgeReader(edge: .trailing) { gap in
                    if abs((measuredTrailingChrome ?? -1) - gap) > 0.5 {
                        measuredTrailingChrome = gap
                    }
                }
                .frame(width: 0)
            }
        }
        // Rail open/close slides the tabs along with the rail; keyed on
        // presence, not width, so a live resize drag is not lagged by
        // the animation.
        .animation(theme.motion.quick, value: windowState.sidebarColumnWidth > 0)
        .animation(theme.motion.quick, value: windowState.inspectorColumnWidth > 0)
        // Leaving the strip ends a close streak: widths relax to fit.
        .onHover { inside in
            guard !inside, frozenTabWidth != nil else { return }
            withAnimation(theme.motion.quick) { frozenTabWidth = nil }
        }
        // A close streak may hold the old width, but live design edits
        // must measure the current recipe and geometry again.
        .onChange(of: theme.inspectionRevision) { _, _ in frozenTabWidth = nil }
        .environment(\.theme, theme)
    }

    /// Tab width pinned by a × close: closing a tab would otherwise widen
    /// the survivors and slide the next × out from under the cursor.
    /// Held until the pointer leaves the strip, at which point the tabs
    /// relax to `fittedTabWidth` in one animated pass.
    @State private var frozenTabWidth: CGFloat?

    /// The width every tab renders at: the pinned width while a close
    /// streak is in progress (never wider than what still fits, so a
    /// shrinking window or a new tab cannot overflow the strip), else the
    /// fitted width.
    private func maxTabWidth(stripWidth: CGFloat) -> CGFloat {
        min(frozenTabWidth ?? .infinity, fittedTabWidth(stripWidth: stripWidth))
    }

    /// Per-tab width: capped while there is room, shared equally as tabs
    /// multiply so the whole row (tabs + "+" button) always fits inside
    /// the strip.
    private func fittedTabWidth(stripWidth: CGFloat) -> CGFloat {
        let visibleCount = visibleTabs(stripWidth: stripWidth).count
        let hasHidden = windowState.stripTabs.count > visibleCount
        let available = tabsBudget(stripWidth: stripWidth) - (hasHidden ? Self.overflowButtonReserve : 0)
        return CGFloat(ChatTabStripLayout.tabWidth(
            count: visibleCount, budget: Double(available), gap: Double(Self.separatorWidth)))
    }

    /// Width left for tabs and their separators once the "+" button is
    /// taken out.
    private func tabsBudget(stripWidth: CGFloat) -> CGFloat {
        stripWidth - (windowState.offersNewChat ? plusReserve : 0)
    }

    // The strip keeps its own geometry. Family 43's shared `padding`, `gap`,
    // `background` and `border` describe a boxed container, which would
    // squeeze the tabs and outline each one at rest. The family's colors,
    // type and radius still arrive through the scoped theme.

    static let stripHeight: CGFloat = 30
    /// Matches the search button beside the strip so their top and bottom
    /// line up.
    static let trackHeight: CGFloat = 28

    /// Slot between adjacent tabs: keeps neighbouring pills from touching,
    /// with the hairline divider centred in it.
    static let separatorWidth: CGFloat = 4

    /// Narrowest chip: avatar only, no title.
    static let minTabWidth = CGFloat(ChatTabStripLayout.minTabWidth)
    /// Lead-in gap plus the 28pt circle and its transparent padding.
    private static let plusButtonReserve: CGFloat = (edgeGap - headerButtonPadding) + 28 + 2 * headerButtonPadding
    /// Lead-in gap plus the chevron and a two-digit count.
    private static let overflowButtonReserve: CGFloat = 52
    private static let overflowButtonHeight: CGFloat = 24

    /// Narrowest the toolbar item may get: one compact tab, the overflow
    /// chevron and "+". AppKit folds the trailing buttons before it
    /// squeezes the strip below this.
    static let minimumItemWidth: CGFloat = minTabWidth + overflowButtonReserve + plusButtonReserve

    private static func tabHeight(_ theme: any ThemeProtocol) -> CGFloat {
        max(trackHeight, CGFloat(theme.catalogFamily(43).lineHeight(.label)) + 10)
    }
    static func inspectionStripHeight(_ theme: any ThemeProtocol) -> CGFloat {
        max(stripHeight, tabHeight(theme) + 2)
    }
    static func inspectionMinimumItemWidth(_ theme: any ThemeProtocol) -> CGFloat {
        minTabWidth + overflowButtonReserve + plusReserve(theme)
    }
    /// The padding `HeaderActionButton` draws around its "+".
    private static func headerPadding(_ theme: any ThemeProtocol) -> CGFloat {
        theme.catalogLayoutMetric(
            "component.library.43.elements.layout.headerActionButton.body.paddingX",
            inheriting: NativeComponentInspectionStyle.metric(43, "padding", theme.space.s4, theme))
    }
    private static func plusReserve(_ theme: any ThemeProtocol) -> CGFloat {
        let padding = headerPadding(theme)
        return max(0, edgeGap - padding) + NativeComponentInspectionStyle.metric(43, "height", 28, theme)
            + 2 * padding
    }
    private var headerPadding: CGFloat { Self.headerPadding(theme) }
    private var plusReserve: CGFloat { Self.plusReserve(theme) }

    /// How many tabs fit at a readable width, keeping the active tab visible.
    private func visibleTabs(stripWidth: CGFloat) -> [ChatTab] {
        let tabs = windowState.stripTabs
        let capacity = ChatTabStripLayout.capacity(
            count: tabs.count, budget: Double(tabsBudget(stripWidth: stripWidth)),
            gap: Double(Self.separatorWidth), overflowReserve: Double(Self.overflowButtonReserve))
        if capacity >= tabs.count { return tabs }
        var shown = Array(tabs.prefix(capacity))
        // The active tab always stays in the strip: swap it in for the last
        // visible slot when it would otherwise be folded away.
        if let active = tabs.first(where: { $0.id == windowState.activeTabId }),
            !shown.contains(where: { $0.id == active.id })
        {
            shown[shown.count - 1] = active
        }
        return shown
    }

    private func tabsRow(stripWidth: CGFloat) -> some View {
        let shown = visibleTabs(stripWidth: stripWidth)
        let visibleIds = Set(shown.map(\.id))
        let hiddenTabs = windowState.stripTabs.filter { !visibleIds.contains($0.id) }
        let tabWidth = maxTabWidth(stripWidth: stripWidth)
        let home = ChatWindowState.homeConversationId
        return HStack(spacing: theme.space.s0) {
            HStack(spacing: theme.space.s0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, tab in
                    // Hairline divider between adjacent tabs, suppressed
                    // when either neighbor is active or hovered (their
                    // pill already provides the edge).
                    if index > 0 {
                        separator(
                            hidden: isProminent(tab.id)
                                || isProminent(shown[index - 1].id)
                        )
                    }
                    tabItem(
                        tab, hasSiblings: shown.count + hiddenTabs.count > 1, width: tabWidth,
                        isHome: home != nil && tab.session.sessionId == home)
                }
            }
            .navigatorKeyboardScope(horizontal: true)
            .frame(height: Self.tabHeight(theme))
            // Tabs never draw outside their row, even for a frame mid-resize.
            // Only the tabs are clipped: clipping the whole row would cut
            // the "+" button's glass shadow into a hard-edged rectangle.
            .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous))
            .background(
                TabStripWindowHold(
                    isEnabled: !dragsWindow && !windowState.isCommandPalettePresented,
                    onRelease: { if draggingTabId != nil { endDrag() } }
                )
            )

            if !hiddenTabs.isEmpty {
                overflowButton(hiddenTabs: hiddenTabs)
                    .padding(.leading, theme.space.s6)
            }

            if home == nil {
                newTabButton
                    .padding(.leading, max(0, Self.edgeGap - headerPadding))
            }
        }
    }

    private func tabItem(_ tab: ChatTab, hasSiblings: Bool, width tabWidth: CGFloat, isHome: Bool) -> some View {
        ChatTabItemView(
            windowState: windowState,
            tabId: tab.id,
            session: tab.session,
            isActive: tab.id == windowState.activeTabId && !windowState.chatPage.isAllChats,
            isHovered: hoveredTabId == tab.id,
            hasSiblings: hasSiblings,
            isHibernated: tab.isHibernated,
            isHome: isHome,
            kind: tab.kind,
            width: tabWidth,
            isDragging: draggingTabId == tab.id,
            dragOffset: draggingTabId == tab.id ? dragOffset : 0,
            onSelect: {
                windowState.selectTab(id: tab.id)
                windowState.isCompactSidebarPresented = false
            },
            onClose: {
                // Pin the current width for the rest of this close
                // streak so the next tab's × lands under the cursor.
                if frozenTabWidth == nil { frozenTabWidth = tabWidth }
                windowState.closeStripTab(id: tab.id)
            },
            onDragChanged: { translation in
                handleDragChanged(tab.id, translation: translation)
            },
            onDragEnded: { endDrag() },
            onHover: { hovering in
                if hovering {
                    hoveredTabId = tab.id
                } else if hoveredTabId == tab.id {
                    hoveredTabId = nil
                }
            }
        )
    }

    private func isProminent(_ id: UUID) -> Bool {
        (id == windowState.activeTabId && !windowState.chatPage.isAllChats) || id == hoveredTabId
    }


    // MARK: Drag to reorder

    /// Distance between adjacent tab origins: tab width plus the separator
    /// slot laid out between neighbours.
    private var slotPitch: CGFloat { maxTabWidth(stripWidth: lastStripWidth) + Self.separatorWidth }

    /// A lone tab stands in for the title bar it covers: dragging it
    /// moves the window (there is nothing to reorder).
    private var dragsWindow: Bool {
        windowState.stripTabs.count == 1 && !windowState.chatPage.isAllChats
    }

    /// Cumulative pitch already absorbed by live swaps during this drag.
    @State private var swappedDistance: CGFloat = 0

    private func handleDragChanged(_ id: UUID, translation: CGFloat) {
        if dragsWindow {
            WindowDragArea.moveWindow(with: NSApp.currentEvent)
            return
        }
        if draggingTabId != id {
            // Pressing a tab selects it before it starts moving.
            draggingTabId = id
            dragOffset = 0
            swappedDistance = 0
            windowState.selectTab(id: id)
        }
        // Slots are the tabs on screen. With tabs folded into the overflow
        // menu, the active tab can sit in the last slot while its place in
        // `stripTabs` lies further on, so each swap targets the neighbor's
        // place there.
        let shown = visibleTabs(stripWidth: lastStripWidth).map(\.id)
        guard var index = shown.firstIndex(of: id) else { return }
        let last = shown.count - 1
        // `translation` is cumulative from the press; subtract the slots
        // already swapped so the chip stays glued to the pointer. Each
        // crossing of a neighbour's midpoint swaps one slot and re-bases.
        var offset = translation - swappedDistance
        while offset > slotPitch / 2, index < last {
            index += 1
            move(id, onto: shown[index])
            swappedDistance += slotPitch
            offset -= slotPitch
        }
        while offset < -slotPitch / 2, index > 0 {
            index -= 1
            move(id, onto: shown[index])
            swappedDistance -= slotPitch
            offset += slotPitch
        }
        // The end tabs can't be pulled past the strip edges.
        if index == 0 { offset = max(offset, 0) }
        if index == last { offset = min(offset, 0) }
        dragOffset = offset
    }

    private func move(_ id: UUID, onto neighbor: UUID) {
        guard let index = windowState.stripTabs.firstIndex(where: { $0.id == neighbor }) else { return }
        withAnimation(theme.motion.quick) {
            windowState.moveStripTab(id: id, to: index)
        }
    }

    private func endDrag() {
        withAnimation(theme.motion.springAnimation) {
            dragOffset = 0
        }
        draggingTabId = nil
        swappedDistance = 0
    }

    private func separator(hidden: Bool) -> some View {
        ThemeHairlineDivider(axis: .vertical, color: hidden ? .clear : theme.border.default)
            .frame(height: 14)
            .frame(width: Self.separatorWidth)
    }

    /// Tabs that don't fit at the floor width, as a native menu. Picking
    /// one selects it, which swaps it into the strip in place of the last
    /// visible tab.
    @ViewBuilder
    private func overflowButton(hiddenTabs: [ChatTab]) -> some View {
        AssignedExistingActionMenu(accessibilityLabel: L("More Tabs"), makeMenu: { overflowMenu(hiddenTabs) }, label: overflowLabel(hiddenTabs))
            .buttonStyle(TabHoverCapsuleButtonStyle(theme: theme))
    }
    private func overflowLabel(_ hiddenTabs: [ChatTab]) -> some View {
            HStack(spacing: theme.catalogLayoutMetric("component.library.43.elements.layout.chatTabStripView.overflowLabel.horizontalGap", inheriting: theme.space.s4)) {
                Image(systemName: "chevron.down")
                    .glyphSize(.tiny, weight: .bold)
                Text(verbatim: "\(hiddenTabs.count)")
                    .componentInspectionText(43, role: .caption, fallback: .micro, weight: 600, theme: theme)
            }.catalogLayoutTarget("component.library.43.elements.layout.chatTabStripView.overflowLabel.horizontalGap")
            .foregroundColor(theme.text.secondary)
            // Wide enough that the capsule highlight reads as a pill, not a
            // squeezed circle around the chevron and count.
            .padding(.horizontal, theme.catalogLayoutMetric("component.library.43.elements.layout.chatTabStripView.overflowLabel.paddingX", inheriting: theme.space.s8)).catalogLayoutTarget("component.library.43.elements.layout.chatTabStripView.overflowLabel.paddingX")
            .frame(height: Self.overflowButtonHeight)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
    }

    private func overflowMenu(_ hiddenTabs: [ChatTab]) -> NSMenu {
        let menu = NSMenu()
        let home = ChatWindowState.homeConversationId
        for tab in hiddenTabs {
            let isHome = home != nil && tab.session.sessionId == home
            let title = isHome ? ChatAgentBadge.of(ChatTabScope.of(tab.session)).name
                : tab.workflowID.map { InstalledWorkflowStore.shared.workflow(id: $0)?.name ?? L("Workflow") }
                ?? (tab.session.title.isEmpty ? L("New Chat") : tab.session.title)
            let item = NSMenuItem(
                title: title,
                action: #selector(TabMenuTarget.select(_:)), keyEquivalent: "")
            let target = TabMenuTarget { [windowState] in windowState.selectTab(id: tab.id) }
            item.target = target
            item.representedObject = target  // keeps the target alive with the item
            menu.addItem(item)
        }
        return menu
    }

    /// Same circle as the toolbar's other buttons (sidebar, rail toggle,
    /// pin), so "+" reads as one of that row rather than part of the track.
    private var newTabButton: some View {
        HeaderActionButton(icon: "plus", help: AppShortcut.newTab.help(AppShortcut.newTab.title)) {
            windowState.openNewTab()
        }
        .accessibilityLabel(Text(verbatim: AppShortcut.newTab.title))
    }
}

/// Capsule variant of the hover highlight for the wider overflow button.
private struct TabHoverCapsuleButtonStyle: ButtonStyle {
    let theme: ThemeProtocol
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Capsule()
                    .fill(theme.surface.hover)
                    .opacity(isHovered || configuration.isPressed ? 1 : 0)
            )
            .onHover { isHovered = $0 }
    }
}

/// A single tab. Observes its own session so the label tracks live title
/// changes (auto-titling, renames) and the run indicator tracks streaming.
private struct ChatTabItemView: View {
    /// Owner of the tab; the right-click menu routes its actions here.
    let windowState: ChatWindowState
    let tabId: UUID
    @ObservedObject var session: ChatSession
    let isActive: Bool
    let isHovered: Bool
    /// Whether the active agent has other tabs. A lone tab can still be
    /// closed when it holds a conversation (it is replaced by a blank chat);
    /// a lone BLANK tab has nothing to close — `closeTab` refuses, so the ×
    /// is hidden rather than dead. Evaluated here (not in the strip) because
    /// the blank test reads session state only this view observes.
    let hasSiblings: Bool
    let isHibernated: Bool
    /// Agent mode's one conversation, which its agent's name alone titles.
    let isHome: Bool
    let kind: ChatTabKind

    private var canClose: Bool {
        if isHome { return hasSiblings }
        return kind != .chat || hasSiblings || isHibernated || !session.turns.isEmpty || session.isStreaming
            || session.awaitingClarify != nil
    }
    /// Fixed width computed by the strip: every tab renders the SAME width,
    /// sharing the track equally and shrinking together as tabs multiply.
    let width: CGFloat
    /// Drag-to-reorder state owned by the strip: lifted above siblings and
    /// translated by `dragOffset` while the pointer holds it.
    let isDragging: Bool
    let dragOffset: CGFloat
    let onSelect: () -> Void
    let onClose: () -> Void
    /// Horizontal translation since the press (≥ minimum distance).
    let onDragChanged: (CGFloat) -> Void
    let onDragEnded: () -> Void
    let onHover: (Bool) -> Void

    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var enabled
    private var theme: any ThemeProtocol { inheritedTheme.catalogFamily(43, enabled: enabled) }
    /// Live activity for this tab's session — drives the avatar's spinning
    /// ring, the same signal the sidebar rows use.
    @ObservedObject private var activityMonitor = SessionActivityMonitor.shared
    @ObservedObject private var projectManager = ProjectManager.shared
    @ObservedObject private var agentManager = AgentManager.shared
    /// Workspace/shared agent tabs take their avatar and name from the shared
    /// agent's identity (a workspace tab is stamped with the Default agent
    /// locally, so the local agent would misrepresent it).
    @ObservedObject private var rosterStore = WorkspaceRosterStore.shared
    @ObservedObject private var remoteAgentManager = RemoteAgentManager.shared
    /// A hosted tab's agent lives on another Mac; its name and avatar come
    /// from that Mac's agent directory.
    @ObservedObject private var agentDirectory = SyncAgentDirectory.shared

    private static let avatarDiameter: CGFloat = 16
    private static let closeButtonSize: CGFloat = 15
    /// Gap between the tab's trailing edge and its ×.
    private static let closeInset: CGFloat = 5
    /// From this width the active tab may name its agent beside the title.
    private static let agentNameMinWidth: CGFloat = 200

    private var title: String {
        if isHome { return avatarName }
        if case .workflowRun(let workflowID, _) = kind {
            return InstalledWorkflowStore.shared.workflow(id: workflowID)?.name ?? L("Workflow")
        }
        let stored = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        // A hibernated tab has no turns in memory but is a saved
        // conversation: show its title, not "New Chat".
        if isHibernated, !stored.isEmpty { return stored }
        // A dispatched run carries its task title (schedule name, channel
        // thread…) before its first turn lands; a user's untouched tab is a
        // "New Chat".
        if stored.isEmpty || (session.turns.isEmpty && session.source == .chat && !session.isHydratingTranscript) {
            return L("New Chat")
        }
        return stored
    }

    /// Origin glyph for runs that didn't start from the composer (scheduled,
    /// via API / channel, delegated…), so a background run's tab reads as
    /// such at a glance. Nil for ordinary chats.
    private var originIconName: String? {
        if kind != .chat { return "flowchart" }
        if isFromPairedPhone { return "iphone" }
        return session.source == .chat ? nil : session.runtimeSource.iconName
    }

    /// A chat from the paired iPhone: one it started, or an older workspace
    /// row that is the owner's own, so its tab reads as the iPhone's.
    private var isFromPairedPhone: Bool {
        RemoteSessionContinuation.isFromPairedPhone(
            source: session.source,
            externalSessionKey: session.externalSessionKey,
            workspace: session.workspaceContext
        )
    }

    private var originLabel: String? {
        if kind != .chat { return L("Workflow") }
        if isFromPairedPhone { return "via Mobile" }
        guard session.source != .chat else { return nil }
        // A run hosted for a remote caller names them ("for Alice · Workspace").
        if session.source == .workspace, let context = session.workspaceContext, context.isServedForTeammate {
            return session.source.originLabel(workspace: context)
        }
        let pluginName = session.sourcePluginId.map(PluginDisplayNameResolver.displayName(for:))
        return session.runtimeSource.originLabel(pluginDisplayName: pluginName)
    }

    /// Below this width the title is dropped (avatar + × only).
    private var isNarrow: Bool { width < 110 }
    /// The floor chip: avatar only, centred; × replaces the avatar on hover.
    private var isCompact: Bool { width < 72 }

    private var agent: Agent {
        agentManager.agent(for: session.agentId ?? Agent.defaultId) ?? .default
    }

    /// Identity of the shared agent this tab talks to, when it is one. Read-
    /// only teammate conversations are local transcripts and keep the local
    /// agent's chip.
    private var sharedAgent: SharedAgentIdentity? {
        guard let context = session.workspaceContext, !context.isServedForTeammate else { return nil }
        _ = rosterStore.rosters
        _ = remoteAgentManager.remoteAgents
        return SharedAgentIdentity.resolve(address: context.agentAddress)
    }

    private var isHosted: Bool { session.hostDeviceElsewhere != nil && session.agentId != nil }

    /// Nil when the host no longer lists the agent; the tab then shows the
    /// same "Agent" fallback as the thread.
    private var hostedAgent: SyncHostedRunContract.DirectoryEntry? {
        guard let host = session.hostDeviceElsewhere, let agentId = session.agentId else { return nil }
        return agentDirectory.entry(device: host, agentId: agentId)
    }

    /// A legacy remote agent has no context on the session; the window
    /// knows it for the tab on screen.
    private var legacyRemote: ChatThreadIdentity? {
        guard tabId == windowState.activeTabId, sharedAgent == nil, !isHosted else { return nil }
        let identity = windowState.effectiveChatIdentity
        return identity.isRemote ? identity : nil
    }

    private var avatarMascotId: String? {
        if isHosted { return hostedAgent?.avatar }
        if let legacyRemote { return legacyRemote.mascotId }
        return sharedAgent.map(\.avatar) ?? agent.avatar
    }
    private var avatarName: String {
        if isHosted { return hostedAgent?.name ?? L("Agent") }
        if let legacyRemote { return legacyRemote.name }
        return sharedAgent?.name ?? agent.displayName
    }
    private var avatarCustomImageURL: URL? {
        if isHosted || legacyRemote != nil { return nil }
        if let sharedAgent { return sharedAgent.customAvatarURL }
        return agent.customAvatarURL
    }

    private var isHighlighted: Bool { isActive }
    private var titleColor: Color {
        isActive ? theme.text.primary : theme.text.secondary
    }
    private var glyphColor: Color { isHighlighted ? theme.text.primary : theme.text.secondary }

    private var activityStatus: SessionActivityMonitor.Status? {
        session.sessionId.flatMap { activityMonitor.statuses[$0] }
    }

    @FocusState private var closeFocused: Bool

    /// The identity (avatar, glyphs, title) from the leading edge, with the
    /// × pinned to the trailing edge.
    private var chipContent: some View {
        ZStack {
            identity
                .frame(minWidth: 0, maxWidth: .infinity, alignment: isCompact ? .center : .leading)
                .navigatorKeyboardRow(id: tabId, activate: onSelect)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: isHome ? title : "\(title), \(avatarName)"))
                .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction { onSelect() }
                .padding(.leading, isCompact ? 0 : theme.catalogLayoutMetric("component.library.43.elements.layout.chatTabChip.identityInset", inheriting: theme.space.s6)).catalogLayoutTarget("component.library.43.elements.layout.chatTabChip.identityInset")
                .padding(.trailing, isCompact ? 0 : Self.closeInset + Self.closeButtonSize + Self.closeInset)

            if canClose, !isCompact {
                closeButton
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, Self.closeInset)
            }
        }
    }

    private var avatar: some View {
        AgentAvatarView(
            mascotId: avatarMascotId,
            name: avatarName,
            tint: theme.dataInk(seed: isHosted || sharedAgent != nil || legacyRemote != nil ? avatarName : agent.name),
            diameter: Self.avatarDiameter,
            customImageURL: avatarCustomImageURL,
            monogramFontSize: 9,
            borderWidth: 0,
            followsLibrarySize: false
        )
        .frame(width: Self.avatarDiameter, height: Self.avatarDiameter)
        .overlay(
            Group {
                if let activityStatus {
                    TabActivityRing(status: activityStatus)
                }
            }
            .allowsHitTesting(false)
        )
        // Reserve the RING's footprint, not the avatar's: the ring is
        // drawn as an overlay and otherwise bleeds into the title gap
        // whenever it appears (and the title would shift with it).
        .frame(width: TabActivityRing.diameter, height: TabActivityRing.diameter)
    }

    private var identity: some View {
        HStack(spacing: theme.catalogLayoutMetric("component.library.43.elements.layout.chatTabItemView.identity.horizontalGap", inheriting: theme.space.s4)) {
            if isCompact, canClose, isHovered {
                // No room for both: the × takes the avatar's slot on hover.
                closeButton
            } else {
                avatar
            }

            // Project membership: a folder glyph ahead of the title; the
            // tooltip names the project.
            if !isNarrow, let project = projectManager.project(for: session.projectId) {
                Image(systemName: "folder.fill")
                    .glyphSize(.micro, weight: .semibold)
                    .foregroundColor(glyphColor)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
                    .help(Text(verbatim: project.name))
            }

            // Background-run origin ("scheduled", "via API"…) as a glyph
            // ahead of the title; the tooltip spells it out.
            if !isNarrow, let originIconName {
                Image(systemName: originIconName)
                    .glyphSize(.tiny, weight: .semibold)
                    .foregroundColor(glyphColor)
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
            }

            if !isNarrow {
                if isActive, !isHome, width >= Self.agentNameMinWidth {
                    // The agent's name shows only when it and the title
                    // both fit whole. Otherwise the title has the room.
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                            titleLabel
                            Text(verbatim: "·")
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.tertiary)
                            Text(verbatim: avatarName)
                                .textStyle(.caption)
                                .foregroundStyle(theme.text.tertiary)
                                .lineLimit(1)
                        }
                        .fixedSize()
                        titleLabel
                    }
                } else {
                    titleLabel
                }
            }
        }.catalogLayoutTarget("component.library.43.elements.layout.chatTabItemView.identity.horizontalGap")
    }

    private var titleLabel: some View {
        Text(title)
            .componentInspectionText(43, role: .label, fallback: .footnote, weight: isActive ? 600 : 500, theme: theme)
            // Optical centring: the label's x-height sits a hair above
            // the avatar's centre at this size.
            .offset(y: 0.5)
            .foregroundColor(titleColor)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .glyphSize(.tiny, weight: .bold)
                .foregroundColor(glyphColor)
                .frame(width: Self.closeButtonSize, height: Self.closeButtonSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(TabCloseButtonStyle(theme: theme))
        .focused($closeFocused)
        .opacity(isHovered || closeFocused || (isActive && hasSiblings) ? 1 : 0)
        .accessibilityLabel(Text("Close Tab", bundle: .module))
        .help(Text(LocalizedStringKey("Close Tab"), bundle: .module))
    }

    /// `surface.selected` pill for the active tab (the sidebar lens bar's
    /// selected segment), `surface.hover` on hover, nothing at rest.
    private var pillFill: Color {
        if isActive { return theme.surface.selected }
        return isHovered ? theme.surface.hover : .clear
    }

    private var marksActive: Bool { isActive && !theme.isDark }

    private var pillStroke: Color { marksActive ? theme.selectionBorder : .clear }

    private var pillStrokeWidth: CGFloat { marksActive ? theme.selectionStroke : 0 }

    var body: some View {
        chipContent
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                .fill(pillFill)
        )
        .overlay(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous).strokeBorder(pillStroke, lineWidth: pillStrokeWidth))
        .contentShape(Rectangle())
        .offset(x: dragOffset)
        .zIndex(isDragging ? 1 : 0)
        .modifier(LoneTabTitleBarDoubleClick(isLone: !hasSiblings && isActive))
        .onTapGesture(perform: onSelect)
        // A short travel threshold keeps plain clicks as taps; beyond it
        // the press becomes a reorder drag.
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .global)
                .onChanged { onDragChanged($0.translation.width) }
                .onEnded { _ in onDragEnded() }
        )
        .onHover(perform: onHover)
        .animation(theme.motion.quick, value: isHovered)
        // Same actions the History dialog / sidebar rows offer, plus Close
        // Tab, so a chat can be managed without leaving the strip.
        .overlay(
            TabRightClickCatcher {
                ChatTabContextMenu(
                    windowState: windowState,
                    session: session,
                    isWorkflow: kind != .chat,
                    activityStatus: activityStatus,
                    canClose: canClose,
                    onClose: onClose,
                    onCloseOthers: hasSiblings ? { windowState.closeOtherStripTabs(keeping: tabId) } : nil
                ).makeMenu()
            }
        )
        // The title is hidden on narrow chips and truncated on medium ones,
        // so the tooltip is how a tab is recognised in a small window. It
        // carries the agent name too, since avatars alone don't identify a
        // chat once several tabs share an agent, and the origin for runs
        // that didn't start from the composer.
        .help(Text(verbatim: helpText))
    }

    private var helpText: String {
        var parts = isHome ? [title] : [title, avatarName]
        if let workspace = sharedAgent?.workspaceName { parts.append(workspace) }
        if let originLabel { parts.append(originLabel) }
        return parts.joined(separator: " · ")
    }
}

/// Right-click menu for a tab chip: the sidebar / History row actions
/// (Stop, Open in New Window, Rename, Pin, Move to Project, Export,
/// Archive, Delete) applied to the tab's session, plus Close Tab. A blank
/// tab that has never been saved still gets a menu: Rename, Pin and Move
/// to Project act on the live `ChatSession` alone and ride along on its
/// first save (a user title also stops auto-titling), and Open in New
/// Window opens a blank window for the same agent. Export, Archive and
/// Delete need a stored row and are hidden until there is one. For a saved
/// chat, mutations go through `ChatSessionsManager` and are mirrored onto
/// the live `ChatSession` so its next auto-save does not clobber them,
/// exactly like the sidebar.
///
/// Built as an `NSMenu`, not a SwiftUI `.contextMenu`: the strip lives in
/// an `NSToolbarItem`, and the toolbar's own right-click handler (Icon and
/// Text / Icon Only) wins over SwiftUI's context menu there. The catcher
/// view below takes the right-click first and pops this menu.
@MainActor
private struct ChatTabContextMenu {
    let windowState: ChatWindowState
    let session: ChatSession
    /// Workflow tabs have no conversation: only Close applies.
    let isWorkflow: Bool
    let activityStatus: SessionActivityMonitor.Status?
    let canClose: Bool
    let onClose: () -> Void
    var onCloseOthers: (() -> Void)? = nil

    private var alertScope: ThemedAlertScope { .chat(windowState.windowId) }

    /// The persisted row for this tab, if the conversation has been saved.
    private var persisted: ChatSessionData? {
        session.sessionId.flatMap { ChatSessionsManager.shared.session(for: $0) }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        if isWorkflow {
            add(to: menu, L("Close Tab"), handler: onClose)
            return menu
        }
        let session = self.session
        let windowState = self.windowState
        if activityStatus != nil {
            add(to: menu, L("Stop"), icon: "stop.circle") { session.stop() }
            menu.addItem(.separator())
        }
        // A blank tab is not saved, so there is nothing to open elsewhere;
        // a blank window for the same agent is the closest equivalent.
        let isBlank = session.turns.isEmpty && !session.isStreaming
        if let persisted {
            add(to: menu, L("Open in New Window"), icon: "macwindow.badge.plus") {
                ChatWindowManager.shared.openSessionInNewWindow(persisted)
            }
            menu.addItem(.separator())
        } else if isBlank {
            add(to: menu, L("Open in New Window"), icon: "macwindow.badge.plus") {
                _ = ChatWindowManager.shared.createWindow(agentId: session.agentId)
            }
            menu.addItem(.separator())
        }
        let id = session.sessionId
        // Rename / Pin / Move to Project work for a never-saved tab too: the
        // live session carries the values into its first save.
        if id != nil || isBlank {
            add(to: menu, L("Rename"), icon: "pencil") { requestRename() }
            add(to: menu, session.pinned ? L("Unpin") : L("Pin"), icon: session.pinned ? "pin.slash" : "pin") {
                let pinned = !session.pinned
                if let id { ChatSessionsManager.shared.setPinned(id: id, pinned: pinned) }
                session.pinned = pinned
                windowState.refreshSessions()
            }
            let projects = ProjectManager.shared.projects
            if !projects.isEmpty {
                let item = NSMenuItem(
                    title: session.projectId == nil ? L("Move to Project") : L("Change Project"),
                    action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                item.submenu = makeProjectSubmenu(projects: projects)
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }
        if let id {
            if persisted != nil {
                add(to: menu, L("Export…"), icon: "square.and.arrow.up") { requestExport() }
                menu.addItem(.separator())
            }
            add(
                to: menu, session.archived ? L("Unarchive") : L("Archive"),
                icon: session.archived ? "tray.and.arrow.up" : "archivebox"
            ) {
                let archived = !session.archived
                ChatSessionsManager.shared.setArchived(id: id, archived: archived)
                session.archived = archived
                windowState.refreshSessions()
            }
            add(to: menu, L("Delete"), icon: "trash") { requestDelete() }
            menu.addItem(.separator())
        }
        if canClose {
            add(to: menu, L("Close Tab"), icon: "xmark", handler: onClose)
        }
        if let onCloseOthers {
            add(to: menu, L("Close Other Tabs"), icon: "xmark.square", handler: onCloseOthers)
        }
        if menu.items.last?.isSeparatorItem == true { menu.removeItem(at: menu.items.count - 1) }
        return menu
    }

    /// One row per project (checkmark on the current one) plus "Remove from
    /// Project" while the chat is in one. Mirrors the sidebar row's submenu.
    private func makeProjectSubmenu(projects: [Project]) -> NSMenu {
        let submenu = NSMenu()
        for project in projects {
            let item = add(to: submenu, project.name, icon: "folder") { setProject(project.id) }
            item.state = project.id == session.projectId ? .on : .off
        }
        if session.projectId != nil {
            submenu.addItem(.separator())
            add(to: submenu, L("Remove from Project"), icon: "folder.badge.minus") { setProject(nil) }
        }
        return submenu
    }

    @discardableResult
    private func add(
        to menu: NSMenu, _ title: String, icon: String? = nil, handler: @escaping () -> Void
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: #selector(TabMenuTarget.select(_:)), keyEquivalent: "")
        if let icon { item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil) }
        let target = TabMenuTarget(handler)
        item.target = target
        item.representedObject = target  // keeps the target alive with the item
        menu.addItem(item)
        return item
    }

    private func setProject(_ projectId: UUID?) {
        if let id = session.sessionId {
            ChatSessionsManager.shared.setProject(id: id, projectId: projectId)
        }
        session.projectId = projectId
        // A blank active tab moved into a project also takes the project's
        // folder, the way a New Chat started from that project does.
        if session.sessionId == nil, session === windowState.session,
            let project = ProjectManager.shared.project(for: projectId)
        {
            windowState.adoptProjectFolder(project)
        }
        windowState.refreshSessions()
    }

    // MARK: - Rename

    /// The sidebar renames inline in its row; a tab chip has no room for a
    /// field, so the strip asks in the same single-field prompt the sidebar
    /// uses for project names.
    private func requestRename() {
        let id = session.sessionId
        let requestId = UUID()
        let scope = alertScope
        let windowState = self.windowState
        let session = self.session
        let sheet = ProjectNamePromptSheet(
            initialName: session.title,
            submitLabel: "Save",
            placeholder: "Chat Title"
        ) { title in
            ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
            if let id { ChatSessionsManager.shared.rename(id: id, title: title) }
            session.title = title
            windowState.refreshSessions()
        }
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: requestId,
                title: "Rename Chat",
                message: nil,
                buttons: [.cancel(L("Cancel"))],
                showsCloseButton: true,
                customContent: AnyView(sheet),
                width: 360,
                onDismiss: {
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                }
            ),
            scope: scope
        )
    }

    // MARK: - Export

    /// Same chooser + coordinator the sidebar row uses.
    private func requestExport() {
        guard let metadata = persisted else { return }
        let requestId = UUID()
        let scope = alertScope
        let sheet = ExportChooserSheet(session: metadata) { format, options in
            ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
            ChatSessionExportCoordinator.run(
                metadataSession: metadata,
                format: format,
                options: options,
                scope: scope
            )
        }
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: requestId,
                title: "Export Conversation",
                message: nil,
                buttons: [.cancel(L("Cancel"))],
                showsCloseButton: true,
                customContent: AnyView(sheet),
                width: 420,
                onDismiss: {
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                }
            ),
            scope: scope
        )
    }

    // MARK: - Delete

    /// Same confirmation (with the session-wide "don't ask again" toggle)
    /// and the same teardown as the sidebar: `ChatWindowManager.deleteSession`
    /// cancels a registry-owned run and detaches every window first.
    private func requestDelete() {
        guard let id = session.sessionId else { return }
        let scope = alertScope
        let windowState = self.windowState
        let perform = {
            windowState.prepareForSessionDeletion(id: id)
            ChatWindowManager.shared.deleteSession(id: id)
            windowState.refreshSessions()
        }
        let home = ChatBatchActions.homeDeleteMessage([id])
        if DeleteConfirmationPreference.shared.skip, home == nil {
            perform()
            return
        }
        let requestId = UUID()
        ThemedAlertCenter.shared.present(
            ThemedAlertRequest(
                id: requestId,
                title: "Delete Conversation?",
                message: home ?? L("\"\(session.title)\" will be removed permanently. This can't be undone."),
                accessory: home == nil ? AnyView(DontAskAgainToggle()) : nil,
                buttons: [
                    .cancel(L("Cancel")),
                    .destructive(L("Delete")) { perform() },
                ],
                onDismiss: {
                    ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId)
                }
            ),
            scope: scope
        )
    }
}

/// A lone tab reads as the window title, so a double-click on it does what
/// a title bar double-click does. Tabs with siblings get no double-tap
/// recogniser, which would otherwise delay every single-click select.
private struct LoneTabTitleBarDoubleClick: ViewModifier {
    let isLone: Bool

    func body(content: Content) -> some View {
        if isLone {
            content.onTapGesture(count: 2) {
                WindowDragArea.titleBarDoubleClick(NSApp.currentEvent?.window)
            }
        } else {
            content
        }
    }
}

/// Empty strip space behaves like the title bar under it: dragging moves
/// the window, and a double-click does what System Settings says a title
/// bar double-click does.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Starts a window move from a mouse event already in flight (a
    /// gesture's mouse-down or mouse-dragged); returns once the button is up.
    static func moveWindow(with event: NSEvent?) {
        guard let event, let window = event.window,
            event.type == .leftMouseDown || event.type == .leftMouseDragged
        else { return }
        window.performDrag(with: event)
    }

    static func titleBarDoubleClick(_ window: NSWindow?) {
        guard let window else { return }
        switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
        case "Minimize": window.miniaturize(nil)
        case "None": break
        default: window.zoom(nil)
        }
    }

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                WindowDragArea.titleBarDoubleClick(window)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

/// Keeps the window still while the pointer is over tabs that can be
/// dragged into a new order. The strip lies in the title bar, and there
/// the window server takes a press for a window move before the app sees
/// the mouse-down, whatever `mouseDownCanMoveWindow` says. So the window
/// stops being movable ahead of the press, as the pointer arrives, and
/// stays that way until the button is up.
private struct TabStripWindowHold: NSViewRepresentable {
    let isEnabled: Bool
    /// The button came up after a press on the tabs.
    let onRelease: () -> Void

    func makeNSView(context: Context) -> TabStripWindowHoldView { TabStripWindowHoldView() }

    func updateNSView(_ view: TabStripWindowHoldView, context: Context) {
        view.onRelease = onRelease
        view.isEnabled = isEnabled
        view.refresh()
    }

    static func dismantleNSView(_ view: TabStripWindowHoldView, coordinator: ()) {
        view.detach()
    }
}

final class TabStripWindowHoldView: NSView {
    var isEnabled = false
    var onRelease: (() -> Void)?
    /// Where the pointer is, in window coordinates.
    var pointerLocation: (NSWindow) -> NSPoint = { $0.mouseLocationOutsideOfEventStream }
    var isButtonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }

    private weak var heldWindow: NSWindow?
    private var isPressed = false
    // `nonisolated(unsafe)`: deinit is nonisolated and only removes the
    // monitor; all writes happen on the main thread.
    nonisolated(unsafe) private var monitor: Any?

    init() {
        super.init(frame: .zero)
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { detach() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .mouseMoved]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] incoming in
            // Local monitors are delivered on the main thread.
            nonisolated(unsafe) let event = incoming
            MainActor.assumeIsolated { self?.observe(event) }
            return incoming
        }
        refresh()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }

    override func mouseEntered(with event: NSEvent) { refresh() }
    override func mouseExited(with event: NSEvent) { refresh() }
    override func mouseMoved(with event: NSEvent) { refresh() }

    func detach() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isPressed = false
        hold(false)
    }

    func observe(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        switch event.type {
        case .leftMouseDown:
            isPressed = heldWindow != nil && contains(event.locationInWindow)
        case .leftMouseUp:
            guard isPressed else { return }
            isPressed = false
            settle(pointer: event.locationInWindow, in: window)
            // After the gesture has had its own chance to finish.
            DispatchQueue.main.async { [weak self] in self?.onRelease?() }
        default:
            isPressed = false
            settle(pointer: event.locationInWindow, in: window)
        }
    }

    func refresh() {
        guard let window else { return }
        update(pointer: pointerLocation(window))
    }

    private func contains(_ point: NSPoint) -> Bool {
        bounds.contains(convert(point, from: nil))
    }

    private func update(pointer: NSPoint) {
        guard let window else { return }
        // While the button is down the window stays as it was at the
        // press: held for a tab drag, free for a press that began
        // elsewhere (moving the window, selecting text).
        guard !isButtonDown() else { return }
        isPressed = false
        settle(pointer: pointer, in: window)
    }

    private func settle(pointer: NSPoint, in window: NSWindow) {
        hold(isEnabled && !window.styleMask.contains(.fullScreen) && contains(pointer))
    }

    private func hold(_ holds: Bool) {
        if holds {
            guard heldWindow == nil, let window, window.isMovable else { return }
            window.isMovable = false
            heldWindow = window
        } else if let held = heldWindow {
            held.isMovable = true
            heldWindow = nil
        }
    }
}

/// Reports the hosting SwiftUI view's distance from one WINDOW edge: its
/// leading x for `.leading`, or the gap from its own x to the window's
/// trailing edge for `.trailing`. SwiftUI's `.global` coordinate space
/// bottoms out at the enclosing `NSHostingView` (each toolbar item is its
/// own), so window-relative geometry needs an AppKit bridge. Mount it as a
/// zero-width view on the edge to be measured.
private struct WindowEdgeReader: NSViewRepresentable {
    enum Edge { case leading, trailing }

    var edge: Edge
    var onChange: (CGFloat) -> Void

    func makeNSView(context: Context) -> ReaderView {
        ReaderView(edge: edge, onChange: onChange)
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.edge = edge
        view.onChange = onChange
        view.report()
    }

    final class ReaderView: NSView {
        var edge: Edge
        var onChange: (CGFloat) -> Void
        // `nonisolated(unsafe)`: deinit is nonisolated and only removes the
        // observer; all writes happen on the main thread (same pattern as
        // ChatWindowState's notificationObservers).
        private nonisolated(unsafe) var resizeObserver: NSObjectProtocol?

        init(edge: Edge, onChange: @escaping (CGFloat) -> Void) {
            self.edge = edge
            self.onChange = onChange
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let resizeObserver {
                NotificationCenter.default.removeObserver(resizeObserver)
                self.resizeObserver = nil
            }
            // Entering or leaving full screen moves the leading chrome
            // without necessarily re-laying out this zero-width view.
            if let window {
                resizeObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResizeNotification,
                    object: window,
                    queue: .main
                ) { [weak self] _ in
                    self?.report()
                }
            }
            report()
        }

        override func layout() {
            super.layout()
            report()
        }

        func report() {
            guard let window else { return }
            let x = convert(CGPoint.zero, to: nil).x
            let value: CGFloat
            switch edge {
            case .leading: value = x
            case .trailing: value = window.frame.width - x
            }
            let callback = onChange
            // Defer: `layout` runs mid-layout-pass, and mutating SwiftUI
            // @State from inside it is undefined (AttributeGraph reentrancy).
            // The value only depends on the chrome beside the strip, so the
            // one runloop of lag never shows during a resize.
            DispatchQueue.main.async { callback(value) }
        }
    }
}

/// Compact twin of the sidebar's `SessionActivityRing`, sized for the tab
/// avatar: spinning accent gradient while the agent works, steady warning
/// ring while the run waits for input.
private struct TabActivityRing: View {
    let status: SessionActivityMonitor.Status

    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var enabled
    private var theme: any ThemeProtocol { inheritedTheme.catalogFamily(43, enabled: enabled) }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSpinning = false

    static let diameter: CGFloat = 21
    private static let lineWidth: CGFloat = 1.5

    var body: some View {
        switch status {
        case .working:
            if reduceMotion {
                ring(theme.status.info.foreground)
            } else {
                Circle()
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [
                                theme.status.info.background,
                                theme.status.info.foreground,
                            ]),
                            center: .center
                        ),
                        style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round)
                    )
                    .frame(width: Self.diameter, height: Self.diameter)
                    .rotationEffect(.degrees(isSpinning ? 360 : 0))
                    .animation(
                        theme.motion.loop(duration: 1.1),
                        value: isSpinning
                    )
                    .onAppear { isSpinning = true }
                    .onDisappear { isSpinning = false }
            }
        case .waitingForInput:
            ring(theme.status.warning.foreground)
        }
    }

    private func ring(_ color: Color) -> some View {
        Circle()
            .stroke(color, lineWidth: Self.lineWidth)
            .frame(width: Self.diameter, height: Self.diameter)
    }
}

/// Tab close button: bare × that gains a circular backplate on its own
/// hover, sized so it never grows the tab.
private struct TabCloseButtonStyle: ButtonStyle {
    let theme: ThemeProtocol
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                Circle()
                    .fill((configuration.isPressed ? theme.text.tertiary : theme.surface.pressed))
                    .opacity(isHovered || configuration.isPressed ? 1 : 0)
            )
            .onHover { isHovered = $0 }
    }
}


/// Invisible AppKit layer over a tab chip that pops the given menu on a
/// right-click (or control-click) landing on the chip. It never takes part
/// in hit testing (`hitTest` returns nil), so the tap, drag-to-reorder and
/// close button keep working. The click is caught with a local event
/// monitor rather than `rightMouseDown`: the strip lives in an
/// `NSToolbarItem`, and the toolbar claims right-clicks on its items for its
/// own display-mode menu (Icon and Text / Icon Only) before they are ever
/// routed to a subview. The monitor runs before the window dispatches the
/// event, and consuming it there keeps the toolbar menu from appearing.
private struct TabRightClickCatcher: NSViewRepresentable {
    let makeMenu: @MainActor () -> NSMenu
    @Environment(\.theme) private var theme

    func makeNSView(context: Context) -> CatcherView { CatcherView(makeMenu: makeMenu) }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.makeMenu = makeMenu
        view.menuTheme = theme
        if view.presenter.isPresented { view.showAssignedMenu() }
    }
    static func dismantleNSView(_ view: CatcherView, coordinator: ()) {
        view.presenter.close(notify: false)
    }

    final class CatcherView: NSView {
        var makeMenu: @MainActor () -> NSMenu
        var menuTheme: (any ThemeProtocol)?
        let presenter = AssignedMenuPanelPresenter()
        func showAssignedMenu() {
            guard let menuTheme else { return }
            let menu = makeMenu()
            presenter.showContextMenu(menu, from: self, theme: menuTheme)
        }
        // `nonisolated(unsafe)`: deinit is nonisolated and only removes the
        // monitor; all writes happen on the main thread (same pattern as
        // WindowEdgeReader's resize observer).
        private nonisolated(unsafe) var monitor: Any?

        init(makeMenu: @escaping @MainActor () -> NSMenu) {
            self.makeMenu = makeMenu
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) {
                [weak self] incoming in
                // Local monitors are delivered on the main thread; the
                // handler type is not annotated, so assert the isolation.
                // NSEvent is not Sendable, so it is rebound unchecked to
                // cross into the isolated block.
                nonisolated(unsafe) let event = incoming
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let self, self.shouldHandle(event) else { return false }
                    self.showAssignedMenu()
                    return true
                }
                return handled ? nil : incoming
            }
        }

        /// A right-click (or control-click) in this view's window whose
        /// location falls inside the chip.
        private func shouldHandle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window else { return false }
            // The command palette covers the strip.
            if (window as? ChatPanel)?.chatWindowState?.isCommandPalettePresented == true { return false }
            switch event.type {
            case .rightMouseDown: break
            case .leftMouseDown where event.modifierFlags.contains(.control): break
            default: return false
            }
            let point = convert(event.locationInWindow, from: nil)
            return bounds.contains(point)
        }
    }
}

/// Closure target for the overflow-tabs menu items.
private final class TabMenuTarget: NSObject {
    private let handler: () -> Void
    init(_ handler: @escaping () -> Void) { self.handler = handler }
    @objc func select(_ sender: Any?) { handler() }
}
