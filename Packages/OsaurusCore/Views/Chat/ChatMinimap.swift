//
//  ChatMinimap.swift
//  osaurus
//
//  Thin vertical minimap showing one tick per user message. Hovering it
//  (after a short pause, so passing the cursor over the edge does nothing)
//  fades a panel in over the rail: a handle and a single-line preview per
//  message. Clicking a row scrolls the thread to that turn.
//  The rail never changes shape; only the panel comes and goes.
//
//  Long conversations are height-capped in both states: the rail packs its
//  ticks tighter to fit, and past the densest legible spacing each tick
//  stands for a group of messages; the panel scrolls and opens on the
//  active row. Themes can turn the whole minimap off.
//

import AppKit
import SwiftUI

struct ChatMinimap: View {
    struct Marker: Identifiable, Equatable {
        /// Turn ID of the user message.
        let id: UUID
        let preview: String
    }

    /// One marker per user message, previewing the text its bubble shows.
    @MainActor
    static func markers(for turns: [ChatTurn], sessionSource: SessionSource) -> [Marker] {
        turns.compactMap { turn in
            guard turn.role == .user else { return nil }
            return Marker(id: turn.id, preview: turn.displayContent(sessionSource: sessionSource))
        }
    }

    let markers: [Marker]
    let activeMarkerId: UUID?
    /// Height of the area the minimap floats in. Both states cap to it
    /// (minus margins that keep clear of the top chrome and the
    /// scroll-to-bottom button).
    var availableHeight: CGFloat = .infinity
    let onSelect: (UUID) -> Void

    @Environment(\.theme) private var inheritedTheme
    @Environment(\.isEnabled) private var enabled
    private var theme: any ThemeProtocol { inheritedTheme.catalogFamily(44, enabled: enabled) }
    @ObservedObject private var themeManager = ThemeManager.shared
    @State private var isExpanded = false
    @State private var hoverTask: Task<Void, Never>?

    /// Collapsed rail width. Bare ticks, narrow enough to sit in the thread's
    /// side gutter instead of over the message column.
    static let collapsedWidth: CGFloat = 14
    static let expandedWidth: CGFloat = 240

    /// Trailing inset that keeps the collapsed ticks off the vertical
    /// scroller, which sits at the thread's right edge. A wide gutter clears
    /// the whole scroller track; a narrow one puts the ticks between the
    /// message column and the idle overlay knob (about 10pt from the edge).
    static func trailingInset(threadWidth: CGFloat) -> CGFloat {
        let gutter =
            max(0, (threadWidth - CenteredMessageScrollView.defaultMaxContentWidth) / 2)
            + CenteredMessageScrollView.minimumSideInset
        let scroller = NSScroller.scrollerWidth(for: .regular, scrollerStyle: NSScroller.preferredScrollerStyle)
        if gutter >= scroller + collapsedWidth + 4 { return scroller + 2 }
        return 9
    }

    // MARK: - Metrics

    private enum Metrics {
        /// Space kept free above and below the minimap inside `availableHeight`.
        static let reservedVertical: CGFloat = 120
        static let collapsedMaxHeight: CGFloat = 280
        static let expandedMaxHeight: CGFloat = 460
        static let minHeight: CGFloat = 80

        static let collapsedPadding: CGFloat = 10
        static let collapsedSpacing: CGFloat = 6
        static let tickHeight: CGFloat = 2
        /// Densest collapsed rail that still reads as separate ticks.
        static let denseTickHeight: CGFloat = 1
        static let denseMinSpacing: CGFloat = 1

        static let expandedPadding: CGFloat = 6
        static let expandedSpacing: CGFloat = 1
        /// Row height: 14 pt handle / 12 pt text line plus 4 pt vertical
        /// padding each side. Only decides whether the list must scroll.
        static let expandedRowHeight: CGFloat = 23

        /// Hover this long before the panel opens, so crossing the edge
        /// on the way to the scroller or the window doesn't open it.
        static let openDelay: Duration = .milliseconds(140)
        /// Grace before closing, so grazing the panel's edge doesn't flicker it.
        static let closeDelay: Duration = .milliseconds(220)
    }

    private var expandedInset: CGFloat { NativeComponentInspectionStyle.metric(44, "padding", Metrics.expandedPadding, theme) }
    private var expandedGap: CGFloat { NativeComponentInspectionStyle.metric(44, "gap", Metrics.expandedSpacing, theme) }
    private var expandedRowHeight: CGFloat {
        return max(theme.assignedMetric("component.library.44.height", fallback: Metrics.expandedRowHeight), theme.lineHeight(.caption) + 2 * theme.assignedMetric("component.library.44.padding", fallback: theme.space.s4))
    }

    private var heightBudget: CGFloat {
        max(availableHeight - Metrics.reservedVertical, Metrics.minHeight)
    }

    private var collapsedCap: CGFloat { min(Metrics.collapsedMaxHeight, heightBudget) }
    private var expandedCap: CGFloat { min(Metrics.expandedMaxHeight, heightBudget) }

    private var panelFits: Bool {
        let count = CGFloat(markers.count)
        return count * expandedRowHeight + max(count - 1, 0) * expandedGap + expandedInset * 2 <= expandedCap
    }

    /// One tick per marker, packed to fit the collapsed cap; nil when even
    /// the densest ticks don't fit and the rail shows groups instead.
    private var railTicks: (height: CGFloat, spacing: CGFloat)? {
        let count = CGFloat(markers.count)
        let gaps = max(count - 1, 0)
        let usable = collapsedCap - Metrics.collapsedPadding * 2
        for tick in [Metrics.tickHeight, Metrics.denseTickHeight] {
            let spacing = gaps > 0 ? (usable - count * tick) / gaps : 0
            if spacing >= Metrics.denseMinSpacing {
                return (tick, min(spacing, Metrics.collapsedSpacing))
            }
        }
        return nil
    }

    // MARK: - Body

    var body: some View {
        if themeManager.displayedTheme.preferences.chatMinimap {
            ZStack(alignment: .trailing) {
                rail
                    .opacity(isExpanded ? 0 : 1)
                if isExpanded {
                    panel
                        .transition(
                            .asymmetric(
                                insertion: .opacity
                                    .combined(with: .offset(x: theme.space.s8))
                                    .combined(with: .scale(scale: 0.98, anchor: .trailing)),
                                removal: .opacity
                            )
                        )
                }
            }
            .onHover(perform: hover)
            .onDisappear { hoverTask?.cancel() }
        }
    }

    private func hover(_ hovering: Bool) {
        hoverTask?.cancel()
        guard hovering != isExpanded else { return }
        hoverTask = Task { @MainActor in
            try? await Task.sleep(for: hovering ? Metrics.openDelay : Metrics.closeDelay)
            guard !Task.isCancelled else { return }
            withAnimation(theme.motion.standard) { isExpanded = hovering }
        }
    }

    // MARK: - Rail

    /// Quiet neutral ticks; the current turn's is longer and darker rather
    /// than accented, so the rail doesn't pull the eye while reading.
    private var rail: some View {
        Group {
            if let ticks = railTicks {
                VStack(alignment: .trailing, spacing: ticks.spacing) {
                    ForEach(markers) { m in
                        tick(isActive: m.id == activeMarkerId, height: ticks.height)
                    }
                }
            } else {
                groupedRail
            }
        }
        .padding(.vertical, Metrics.collapsedPadding)
        .padding(.horizontal, theme.space.s2)
        .frame(width: Self.collapsedWidth, alignment: .trailing)
        .contentShape(Rectangle())
    }

    /// Very long conversations: each tick stands for a contiguous group of
    /// messages, lit when the active one is in the group.
    private var groupedRail: some View {
        let count = markers.count
        let usable = collapsedCap - Metrics.collapsedPadding * 2
        let pitch = Metrics.denseTickHeight + Metrics.denseMinSpacing
        let tickCount = max(2, min(count, Int((usable + Metrics.denseMinSpacing) / pitch)))
        let activeIndex = activeMarkerId.flatMap { id in markers.firstIndex { $0.id == id } }
        let activeTick = activeIndex.map { $0 * tickCount / count }

        return VStack(alignment: .trailing, spacing: Metrics.denseMinSpacing) {
            ForEach(0 ..< tickCount, id: \.self) { i in
                tick(isActive: i == activeTick, height: Metrics.denseTickHeight)
            }
        }
    }

    private func tick(isActive: Bool, height: CGFloat) -> some View {
        Capsule(style: .continuous)
            .fill(isActive ? theme.text.secondary : theme.border.default)
            .frame(width: isActive ? 10 : 7, height: height)
            .frame(maxWidth: .infinity, alignment: .trailing)
    }

    // MARK: - Panel

    @ViewBuilder
    private var panel: some View {
        Group {
            if panelFits {
                VStack(alignment: .leading, spacing: expandedGap) {
                    ForEach(markers) { row(for: $0) }
                }
                .padding(.vertical, expandedInset)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: expandedGap) {
                            ForEach(markers) { row(for: $0).id($0.id) }
                        }
                        .padding(.vertical, expandedInset)
                    }
                    .frame(height: expandedCap)
                    .onAppear {
                        if let activeMarkerId { proxy.scrollTo(activeMarkerId, anchor: .center) }
                    }
                }
            }
        }
        .padding(.horizontal, theme.space.s6)
        .frame(width: Self.expandedWidth)
        .background(panelBackground)
    }

    private var panelBackground: some View {
        let shape = RoundedRectangle(cornerRadius: NativeComponentInspectionStyle.metric(44, "radius", 10, theme), style: .continuous)
        return
            shape
            .fill(theme.assignedColor("component.library.44.background", fallback: theme.surface.subtle))
            .overlay(
                shape.strokeBorder(
                    theme.assignedColor("component.library.44.border", fallback: theme.surface.hover),
                    lineWidth: theme.stroke.default
                )
            )
            .themeElevation(theme.elevation.overlay)
    }

    private func row(for marker: Marker) -> some View {
        let isActive = marker.id == activeMarkerId

        return Button {
            onSelect(marker.id)
        } label: {
            HStack(spacing: theme.catalogLayoutMetric("component.library.44.elements.layout.chatMinimap.row.horizontalGap", inheriting: NativeComponentInspectionStyle.metric(44, "gap", theme.space.s10, theme))) {
                Capsule(style: .continuous)
                    .fill(isActive ? theme.assignedColor("component.library.44.accent", fallback: theme.text.primary) : theme.text.tertiary)
                    .frame(width: 3, height: 14)

                Text(displayText(for: marker))
                    .componentInspectionText(44, role: .caption, fallback: .caption, theme: theme)
                    .foregroundColor(isActive ? theme.text.primary : theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.catalogLayoutTarget("component.library.44.elements.layout.chatMinimap.row.horizontalGap")
            .padding(.vertical, theme.catalogLayoutMetric("component.library.44.elements.layout.chatMinimap.expandedRow.paddingY", inheriting: NativeComponentInspectionStyle.metric(44, "padding", theme.space.s4, theme))).catalogLayoutTarget("component.library.44.elements.layout.chatMinimap.expandedRow.paddingY")
            .padding(.horizontal, theme.catalogLayoutMetric("component.library.44.elements.layout.chatMinimap.expandedRow.paddingX", inheriting: NativeComponentInspectionStyle.metric(44, "padding", theme.space.s6, theme))).catalogLayoutTarget("component.library.44.elements.layout.chatMinimap.expandedRow.paddingX")
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: expandedRowHeight)
            .background {
                Color.clear.componentInspectionSurface(44, background: isActive ? theme.surface.selected : .clear, radius: theme.radius.small, selected: isActive)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func displayText(for marker: Marker) -> String {
        let trimmed = marker.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "(empty message)" }
        return trimmed.replacingOccurrences(of: "\n", with: " ")
    }
}
