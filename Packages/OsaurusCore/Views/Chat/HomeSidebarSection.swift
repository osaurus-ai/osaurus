//
//  HomeSidebarSection.swift
//  osaurus
//
//  What sits under the Orchestrator's row in agent mode, where router mode
//  lists its chats: the current chat, then the topics filed from it.
//

import SwiftUI

struct HomeSidebar {
    let topics: [TopicFold]
    /// Topics whose messages are open in the conversation.
    let openTopicIDs: Set<UUID>
    /// The conversation is on screen.
    let isShown: Bool
    /// Shows the conversation at its newest message.
    let onOpen: () -> Void
    /// Opens a topic in the conversation, or closes it again.
    let onToggle: (TopicFold) -> Void
    /// Nil while the conversation isn't open in the window.
    let actions: TopicActions?

    /// Newest first, like every list of chats. Topics past the cap stay
    /// listed while they are open or being saved.
    static func listed(_ topics: [TopicFold], open: Set<UUID>, cap: Int?) -> [TopicFold] {
        topics.reversed().enumerated().filter { offset, topic in
            offset < (cap ?? .max) || open.contains(topic.id) || topic.isSaving == true
        }.map(\.element)
    }

    func matches(_ query: String) -> Bool {
        !ChatSessionSidebar.filterByName(topics, query: query, name: \.title).isEmpty
    }
}

struct HomeSidebarSection: View {
    let home: HomeSidebar
    let query: String
    @State private var showsAll = false
    @Environment(\.theme) private var theme

    private var isFiltering: Bool { !query.isEmpty }

    private var topics: [TopicFold] {
        HomeSidebar.listed(
            ChatSessionSidebar.filterByName(home.topics, query: query, name: \.title), open: home.openTopicIDs,
            cap: showsAll || isFiltering ? nil : ChatSessionSidebar.chatsPerAgent)
    }

    var body: some View {
        if !isFiltering {
            NavigatorLinkRow(icon: "bubble.left", title: L("Current chat"), isSelected: home.isShown, action: home.onOpen)
        }
        ForEach(topics) { topic in
            TopicSidebarRow(
                topic: topic, isOpen: home.isShown && home.openTopicIDs.contains(topic.id), actions: home.actions
            ) { home.onToggle(topic) }
        }
        if home.topics.isEmpty, !isFiltering {
            Text("Topics appear here as the conversation grows.", bundle: .module)
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, NavigatorRowMetrics.textLeading)
                .padding(.trailing, NavigatorRowMetrics.trailingInset)
                .padding(.vertical, theme.space.s4)
        }
        if !isFiltering, showsAll || topics.count < home.topics.count {
            Button { showsAll.toggle() } label: {
                Text(verbatim: showsAll ? L("Show fewer") : L("All \(home.topics.count) topics"))
                    .textStyle(.label)
                    .monospacedDigit()
                    .foregroundStyle(theme.text.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, NavigatorRowMetrics.textLeading)
                    .frame(height: NavigatorRowMetrics.rowHeight)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
    }
}

/// A topic: a disclosure row on the same grid as a chat under its agent.
private struct TopicSidebarRow: View {
    let topic: TopicFold
    let isOpen: Bool
    let actions: TopicActions?
    let onToggle: () -> Void

    @State private var isHovered = false
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isSaving: Bool { topic.isSaving == true }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: theme.space.s0) {
                leadingGlyph
                    .frame(width: NavigatorRowMetrics.iconColumn)
                    .padding(.leading, NavigatorRowMetrics.leadingInset)
                    .padding(.trailing, NavigatorRowMetrics.iconGap)
                title
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, NavigatorRowMetrics.trailingInset + (isHovered && actions != nil ? theme.space.s24 : 0))
            }
            .frame(height: NavigatorRowMetrics.rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if let actions {
                AssignedActionMenu(accessibilityLabel: L("More actions"), appearance: .chatContext) {
                    actions.menuItems(topic)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(SettingsIconButtonStyle(size: .extraSmall, role: .tertiary))
                .padding(.trailing, theme.space.s4)
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
            }
        }
        .sidebarRowChrome(isSelected: false, isHovered: isHovered, compactChatStyle: true)
        .navigatorKeyboardRow(expanded: isOpen, activate: onToggle)
        .onHover { isHovered = $0 }
        .contextMenu { actions?.menuItems(topic) }
        .help(Text(verbatim: isSaving ? "\(topic.title) · \(L("Saving…"))" : topic.title))
        .accessibilityValue(Text(verbatim: isSaving ? L("Saving…") : isOpen ? L("Expanded") : L("Collapsed")))
    }

    @ViewBuilder private var title: some View {
        let text = Text(verbatim: topic.title)
            .textStyle(.label)
            .foregroundStyle(isOpen ? theme.text.primary : theme.text.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
        if isSaving { text.settingsShimmer() } else { text }
    }

    /// A tray filling while the summary is written, unlike the ring of a
    /// running reply; a chevron the rest of the time.
    @ViewBuilder private var leadingGlyph: some View {
        if isSaving {
            Image(systemName: "tray.and.arrow.down")
                .glyphSize(.footnote)
                .foregroundStyle(theme.text.link)
                .symbolEffect(.pulse, options: .repeating, isActive: !reduceMotion)
        } else {
            Image(systemName: "chevron.right")
                .glyphSize(.tiny, weight: .semibold)
                .foregroundStyle(isOpen || isHovered ? theme.text.secondary : theme.text.tertiary)
                .rotationEffect(.degrees(isOpen ? 90 : 0))
                .animation(reduceMotion ? nil : theme.motion.quick, value: isOpen)
        }
    }
}
