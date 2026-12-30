//
//  CommandPaletteView.swift
//  osaurus
//
//  The ⌘K command palette: a search field over a list of chats and
//  commands, floating above the whole window. What it lists is
//  `CommandPaletteModel`; its state and keys are `CommandPaletteController`.
//

import AppKit
import SwiftUI

/// Mounts the palette over a chat window while it is open.
struct CommandPaletteHost: View {
    @ObservedObject var windowState: ChatWindowState
    @ObservedObject private var alerts = ThemedAlertCenter.shared
    @Environment(\.theme) private var theme

    var body: some View {
        ZStack {
            if windowState.isCommandPalettePresented {
                CommandPaletteView(windowState: windowState)
                    .id(windowState.commandPalettePresentation)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(windowState.isCommandPalettePresented)
        .animation(theme.motion.quick, value: windowState.isCommandPalettePresented)
        // A dialog raised underneath must not stay hidden behind the palette.
        .onChange(of: alerts.active(for: .chat(windowState.windowId)) != nil) { _, hasAlert in
            if hasAlert { windowState.dismissCommandPalette() }
        }
        .onChange(of: windowState.mainSurface) { _, _ in windowState.commandPalette?.dismissIfWindowMoved() }
        .onChange(of: windowState.activeTabId) { _, _ in windowState.commandPalette?.dismissIfWindowMoved() }
    }
}

private enum CommandPaletteMetrics {
    static let width: CGFloat = 600
    static let listMaxHeight: CGFloat = 400
    static let rowHeight: CGFloat = 40
    static let headerHeight: CGFloat = 28
    static let iconColumn: CGFloat = 24
    /// Search field, footer and the margins around the card.
    static let chromeHeight: CGFloat = 200
    static let topInset: CGFloat = 72
}

struct CommandPaletteView: View {
    let windowState: ChatWindowState
    @StateObject private var controller = CommandPaletteController()
    @State private var isComposing = false
    @Environment(\.theme) private var theme

    private var placeholder: String { L("Search chats and commands") }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .top) {
                theme.scrim
                    .contentShape(Rectangle())
                    .onTapGesture { windowState.dismissCommandPalette() }
                    .accessibilityHidden(true)
                card(
                    maxListHeight: max(
                        120,
                        min(
                            CommandPaletteMetrics.listMaxHeight,
                            proxy.size.height - CommandPaletteMetrics.chromeHeight
                        )
                    )
                )
                .frame(maxWidth: CommandPaletteMetrics.width)
                .padding(.horizontal, theme.space.s24)
                .padding(.top, CommandPaletteMetrics.topInset)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear {
            controller.start(in: windowState, window: ChatWindowManager.shared.getNSWindow(id: windowState.windowId))
        }
        .onDisappear { controller.stop() }
    }

    private func card(maxListHeight: CGFloat) -> some View {
        VStack(spacing: theme.space.s0) {
            searchRow
            ThemeHairlineDivider()
            if hasNoMatches { noMatches }
            results(maxHeight: maxListHeight)
            ThemeHairlineDivider()
            footer
        }
        // Clicks on the card's empty space stay on the card.
        .background(Color.clear.contentShape(Rectangle()).onTapGesture {})
        .clipShape(RoundedRectangle(cornerRadius: theme.radius.xlarge, style: .continuous))
        .settingsChrome(.overlay)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: AppShortcut.commandPalette.title))
        .accessibilityAddTraits(.isModal)
    }

    private var hasNoMatches: Bool {
        !controller.isSearchingMessages && controller.sections.map(\.kind) == [.more]
    }

    // MARK: Search

    private var searchRow: some View {
        HStack(spacing: theme.space.s10) {
            Image(systemName: "magnifyingglass")
                .glyphSize(.medium, weight: .medium)
                .foregroundStyle(theme.text.tertiary)
                .frame(width: CommandPaletteMetrics.iconColumn)
                .accessibilityHidden(true)
            ZStack(alignment: .leading) {
                if controller.query.isEmpty && !isComposing {
                    Text(verbatim: placeholder)
                        .textStyle(.body)
                        .foregroundStyle(theme.text.placeholder)
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                IMEAwareTextField(
                    text: $controller.query,
                    isComposing: $isComposing,
                    font: theme.nsFont(.body),
                    textColor: NSColor(theme.text.primary),
                    onSubmit: { controller.openHighlighted() },
                    onMove: { controller.move(by: $0) },
                    onCancel: { controller.dismiss() },
                    identifier: CommandPaletteController.fieldIdentifier
                )
                .accessibilityLabel(Text(verbatim: placeholder))
                .frame(height: theme.lineHeight(.body))
            }
            if controller.isSearchingMessages {
                SettingsSpinner(size: .mini)
            }
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s14)
    }

    private var noMatches: some View {
        Text(verbatim: L("No matches"))
            .textStyle(.label)
            .foregroundStyle(theme.text.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, theme.space.s16)
            .padding(.bottom, theme.space.s8)
    }

    // MARK: Results

    private func contentHeight() -> CGFloat {
        let rows = controller.sections.reduce(0) { $0 + $1.items.count }
        let headers = controller.sections.filter { Self.title(for: $0.kind) != nil }.count
        return CGFloat(rows) * CommandPaletteMetrics.rowHeight
            + CGFloat(headers) * CommandPaletteMetrics.headerHeight + 2 * CGFloat(theme.space.s6)
    }

    private func results(maxHeight: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: theme.space.s0) {
                    ForEach(controller.sections) { section in
                        if let title = Self.title(for: section.kind) {
                            Text(verbatim: title)
                                .textStyle(.caption, weight: 600)
                                .foregroundStyle(theme.text.secondary)
                                .padding(.horizontal, theme.space.s10)
                                .frame(height: CommandPaletteMetrics.headerHeight)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(section.items) { item in
                            row(item)
                                .id(item.id)
                        }
                    }
                }
                .padding(theme.space.s6)
            }
            .frame(height: min(maxHeight, contentHeight()))
            .onChange(of: controller.scrollRequest) { _, _ in
                if let id = controller.highlightedId { proxy.scrollTo(id) }
            }
            .onChange(of: controller.query) { _, _ in
                if let id = controller.highlightedId { proxy.scrollTo(id) }
            }
        }
    }

    private static func title(for kind: CommandPaletteModel.SectionKind) -> String? {
        switch kind {
        case .tabs: LCached("Tabs")
        case .recent: LCached("Recent chats")
        case .chats: LCached("Chats")
        case .commands: LCached("Commands")
        case .messages: LCached("Messages")
        case .more: nil
        }
    }

    @ViewBuilder
    private func row(_ item: CommandPaletteModel.Item) -> some View {
        let isHighlighted = item.id == controller.highlightedId
        Group {
            switch item {
            case .chat(let chat):
                chatRow(chat)
            case .command(let command):
                let action = controller.action(for: command)
                commandRow(command.title, symbol: action?.symbol ?? "command", shortcut: action?.shortcut)
            case .searchAllChats(let query):
                commandRow(L("Search messages for “\(query)”"), symbol: "clock", shortcut: nil)
            }
        }
        .padding(.horizontal, theme.space.s10)
        .frame(height: CommandPaletteMetrics.rowHeight)
        // Only the highlighted row has a surface, so it stands out.
        .settingsChrome(isHighlighted ? .selected : nil)
        .contentShape(Rectangle())
        .onTapGesture { controller.open(item) }
        .onContinuousHover { phase in
            if case .active = phase { controller.hover(item.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isHighlighted ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { controller.open(item) }
    }

    private func chatRow(_ chat: CommandPaletteModel.Chat) -> some View {
        HStack(spacing: theme.space.s10) {
            Group {
                if let badge = controller.badges[chat.id] {
                    AgentAvatarView(
                        mascotId: badge.mascotId,
                        name: badge.name,
                        tint: theme.dataInk(seed: badge.colorSeed),
                        diameter: CommandPaletteMetrics.iconColumn,
                        customImageURL: badge.customImageURL,
                        monogramFontSize: 11,
                        borderWidth: 0,
                        followsLibrarySize: false
                    )
                } else {
                    icon("message")
                }
            }
            .frame(width: CommandPaletteMetrics.iconColumn, height: CommandPaletteMetrics.iconColumn)
            .accessibilityHidden(true)

            Text(verbatim: chat.title)
                .textStyle(.label, weight: 500)
                .foregroundStyle(theme.text.primary)
                .lineLimit(1)
                .layoutPriority(1)
            if chat.isPinned {
                Image(systemName: "pin.fill")
                    .glyphSize(.tiny, weight: .semibold)
                    .rotationEffect(.degrees(45))
                    .foregroundStyle(theme.text.tertiary)
                    .accessibilityLabel(Text(verbatim: LCached("Pinned")))
            }
            if !chat.isNamedAfterAgent {
                Text(verbatim: chat.agentName)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: theme.space.s8)
            Text(verbatim: chat.isCurrent ? LCached("Current") : compactRelativeAge(chat.updatedAt))
                .textStyle(.caption, monospacedDigit: true)
                .foregroundStyle(theme.text.tertiary)
                .fixedSize()
        }
    }

    private func commandRow(_ title: String, symbol: String, shortcut: String?) -> some View {
        HStack(spacing: theme.space.s10) {
            icon(symbol)
            Text(verbatim: title)
                .textStyle(.label, weight: 500)
                .foregroundStyle(theme.text.primary)
                .lineLimit(1)
            Spacer(minLength: theme.space.s8)
            if let shortcut { CommandPaletteKeycap(keys: shortcut) }
        }
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .glyphSize(.label, weight: .medium)
            .foregroundStyle(theme.text.secondary)
            .frame(width: CommandPaletteMetrics.iconColumn, height: CommandPaletteMetrics.iconColumn)
            .accessibilityHidden(true)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: theme.space.s16) {
            hint("↑↓", LCached("Navigate"))
            hint("↩", LCached("Open"))
            Spacer(minLength: theme.space.s0)
            hint(LCached("Esc"), LCached("Close"))
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s8)
        .accessibilityHidden(true)
    }

    private func hint(_ keys: String, _ label: String) -> some View {
        HStack(spacing: theme.space.s6) {
            CommandPaletteKeycap(keys: keys)
            Text(verbatim: label)
                .textStyle(.caption)
                .foregroundStyle(theme.text.secondary)
        }
    }
}

/// A shortcut drawn as a small key.
struct CommandPaletteKeycap: View {
    let keys: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(verbatim: keys)
            .textStyle(.micro, weight: 500)
            .foregroundStyle(theme.text.secondary)
            .fixedSize()
            .padding(.horizontal, theme.space.s6)
            .padding(.vertical, theme.space.s2)
            .settingsChrome(.subtle, radius: theme.radius.small)
    }
}

/// The title bar's way into the palette: a quiet search button that shows
/// its shortcut, or the magnifier alone where room is short.
struct CommandPaletteButton: View {
    @ObservedObject var windowState: ChatWindowState
    @Environment(\.theme) private var theme
    @State private var isHovered = false

    private var help: String { AppShortcut.commandPalette.help(AppShortcut.commandPalette.title) }

    var body: some View {
        if windowState.shellBreakpoint == .compact {
            HeaderActionButton(icon: "magnifyingglass", help: help) { windowState.showCommandPalette() }
                .accessibilityLabel(Text(verbatim: AppShortcut.commandPalette.title))
        } else {
            Button {
                windowState.showCommandPalette()
            } label: {
                HStack(spacing: theme.space.s6) {
                    Image(systemName: "magnifyingglass")
                        .glyphSize(.caption, weight: .medium)
                    Text(verbatim: LCached("Search"))
                        .textStyle(.caption, weight: 500)
                    CommandPaletteKeycap(keys: AppShortcut.commandPalette.keys.displayString)
                }
                .foregroundStyle(isHovered ? theme.text.primary : theme.text.secondary)
                .padding(.leading, theme.space.s10)
                .padding(.trailing, theme.space.s4)
                .frame(height: theme.controlSize.compactHeight)
                .background(
                    RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous)
                        .fill(isHovered ? theme.surface.hover : theme.surface.subtle)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .padding(.horizontal, theme.space.s4)
            .onHover { isHovered = $0 }
            .animation(theme.motion.quick, value: isHovered)
            .help(Text(verbatim: help))
            .accessibilityLabel(Text(verbatim: AppShortcut.commandPalette.title))
        }
    }
}
