//
//  HomeLearnSection.swift
//  osaurus
//
//  Home ▸ Learn: up to three short tutorials from the router, each a link
//  out to a video or a guide. Hidden while there is nothing to show.
//

import AppKit
import SwiftUI

enum HomeLearn {
    static let limit = 3

    static func shown(_ items: [OsaurusRouterLearnItem]) -> [OsaurusRouterLearnItem] {
        Array(items.filter(\.isShowable).prefix(limit))
    }

    /// "Video, 3 min" / "Guide, 5 min read".
    static func kindLine(_ item: OsaurusRouterLearnItem) -> String {
        switch item.knownKind {
        case .video: return L("Video, \(item.minutes) min")
        case .guide, nil: return L("Guide, \(item.minutes) min read")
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
    let windowState: ChatWindowState
    @ObservedObject private var service = LearnService.shared

    var body: some View {
        let shown = HomeLearn.shown(service.items)
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("Learn")) {
                    WorkflowTextLink(title: L("All tutorials")) { windowState.showMainSurface(.help) }
                }
                WorkflowRowList(items: shown) { item in
                    HomeLearnRow(item: item) { HomeLearn.open(item) }
                }
            }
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
            SettingsIconTile(icon: "play.fill")
                .accessibilityHidden(true)
            SettingsRowText(compact: true) {
                Text(verbatim: item.title)
                    .lineLimit(2)
            } description: {
                Text(verbatim: HomeLearn.kindLine(item))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s10)
        .background { if isHovered { theme.surface.hover } }
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpen)
        .onHover { hovering in withAnimation(theme.motion.quick) { isHovered = hovering } }
        .pointingHandCursor()
        .help(item.url)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen() }
    }
}
