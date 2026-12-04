//
//  HomeLearnSection.swift
//  osaurus
//
//  Home ▸ Learn: up to three short tutorials from the router, each a link
//  out to a video or a guide. Hidden while there is nothing to show. When
//  the router has more, "All tutorials" lists every one in a sheet.
//

import AppKit
import SwiftUI

enum HomeLearn {
    static let limit = 3

    static func shown(_ items: [OsaurusRouterLearnItem]) -> [OsaurusRouterLearnItem] {
        Array(items.filter(\.isShowable).prefix(limit))
    }

    /// Whether Home leaves some out, so "All tutorials" has more to show.
    static func hasMore(_ items: [OsaurusRouterLearnItem]) -> Bool {
        items.filter(\.isShowable).count > limit
    }

    /// "Video, 3 min" / "Guide, 5 min read".
    static func kindLine(_ item: OsaurusRouterLearnItem) -> String {
        switch item.knownKind {
        case .video: return L("Video, \(item.minutes) min")
        case .guide, nil: return L("Guide, \(item.minutes) min read")
        }
    }

    static func symbol(_ item: OsaurusRouterLearnItem) -> String {
        switch item.knownKind {
        case .video: return "play.fill"
        case .guide, nil: return "doc.text.fill"
        }
    }

    static func open(_ item: OsaurusRouterLearnItem) {
        guard let url = item.resolvedURL else { return }
        // `open` can block on LaunchServices while the browser launches.
        DispatchQueue.global(qos: .userInitiated).async {
            NSWorkspace.shared.open(url)
        }
    }
}

struct HomeLearnSection: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var service = LearnService.shared
    @State private var showingAll = false

    var body: some View {
        let shown = HomeLearn.shown(service.items)
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("Learn")) {
                    if HomeLearn.hasMore(service.items) {
                        WorkflowTextLink(title: L("All tutorials")) { showingAll = true }
                    }
                }
                HomeLearnList(items: shown)
            }
            .sheet(isPresented: $showingAll) {
                HomeTutorialsSheet { showingAll = false }
                    .environment(\.theme, theme)
            }
        }
    }
}

/// Every tutorial the router lists, in its order.
struct HomeTutorialsSheet: View {
    @ObservedObject private var service = LearnService.shared
    let onClose: () -> Void

    var body: some View {
        SettingsSheet(
            icon: "play.rectangle",
            title: "Tutorials",
            subtitle: "Short videos and guides from the Osaurus team. Each opens in your browser.",
            width: SettingsSheetWidth.regular,
            maxBodyHeight: 480,
            primary: .init(label: "Done", handler: onClose),
            onClose: onClose
        ) {
            HomeLearnList(items: service.showableItems)
        }
    }
}

private struct HomeLearnList: View {
    let items: [OsaurusRouterLearnItem]

    var body: some View {
        WorkflowRowList(items: items) { item in
            HomeLearnRow(item: item) { HomeLearn.open(item) }
        }
    }
}

private struct HomeLearnRow: View {
    @Environment(\.theme) private var theme
    let item: OsaurusRouterLearnItem
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            SettingsIconTile(icon: HomeLearn.symbol(item))
                .accessibilityHidden(true)
            SettingsRowText(compact: true) {
                Text(verbatim: item.title)
                    .lineLimit(2)
            } description: {
                Text(verbatim: HomeLearn.kindLine(item))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "arrow.up.right")
                .font(SettingsFont.glyphSmall)
                .foregroundStyle(isHovered ? theme.text.secondary : theme.text.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s10)
        .background { if isHovered { theme.surface.hover } }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .pointingHandCursor()
        .help(L("Opens in your browser"))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(L("Opens in your browser"))
        .accessibilityAction { onOpen() }
    }
}
