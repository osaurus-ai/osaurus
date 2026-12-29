//
//  HomeSidebarSection.swift
//  osaurus
//
//  The sidebar's top in agent mode: the Orchestrator's one conversation and
//  the topics it has folded. The user doesn't create or manage them.
//

import SwiftUI

struct HomeSidebar {
    let topics: [TopicFold]
    /// The conversation is on screen.
    let isShown: Bool
    /// Opens the conversation, at a topic if one is given.
    let onOpen: (TopicFold?) -> Void
}

struct HomeSidebarSection: View {
    let home: HomeSidebar
    let query: String
    @Environment(\.theme) private var theme

    /// Newest first, like every list of chats.
    private var topics: [TopicFold] {
        ChatSessionSidebar.filterByName(home.topics.reversed(), query: query, name: \.title)
    }

    var body: some View {
        NavigatorLinkRow(
            icon: "bubble.left.and.bubble.right", title: Agent.default.displayName, isSelected: home.isShown
        ) { home.onOpen(nil) }
        ForEach(topics) { topic in
            NavigatorLinkRow(icon: "text.alignleft", title: topic.title) { home.onOpen(topic) }
        }
        if home.topics.isEmpty {
            Text("Topics appear here as the conversation grows.", bundle: .module)
                .textStyle(.label)
                .foregroundStyle(theme.text.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, NavigatorRowMetrics.textLeading)
        }
    }
}
