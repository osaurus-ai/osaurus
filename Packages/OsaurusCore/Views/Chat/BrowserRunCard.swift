//
//  BrowserRunCard.swift
//  OsaurusCore — Native Browser Use
//
//  The browser part of a run's chat card: a thumbnail of the page, the
//  site and title, the current step in plain words, and, once the run is
//  over, the pages it visited. Watch Live opens the agent's browser window
//  while the run goes; Open Browser reopens it afterwards, on the page the
//  run left. Shown at the top of the `browser_use` feed
//  pane, and inside the `run_workflow` pane when the Browser worker runs.
//

import AppKit
import SwiftUI

struct BrowserRunCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var registry = BrowserRunPresenceRegistry.shared

    /// The chat tool call whose row shows the card.
    let hostToolCallId: String
    /// The run's saved events, for a card rebuilt after the live run is gone.
    let events: [SubagentActivityEvent]
    /// The workflow pane has less room, so it leaves out the page list.
    var compact = false

    var body: some View {
        if let presence = registry.presence(hostedBy: hostToolCallId) {
            BrowserRunPresenceView(presence: presence, compact: compact)
        } else if !compact, let saved = Self.savedVisited(events), !saved.isEmpty {
            BrowserVisitedPagesList(pages: saved)
        }
    }

    /// Whether the card has anything to show for this row.
    @MainActor
    static func hasContent(hostToolCallId: String, events: [SubagentActivityEvent]) -> Bool {
        BrowserRunPresenceRegistry.shared.presence(hostedBy: hostToolCallId) != nil
            || !(savedVisited(events) ?? []).isEmpty
    }

    static func isVisitedEvent(_ event: SubagentActivityEvent) -> Bool {
        event.kind == .outcome && event.title == BrowserUseKind.visitedEventTitle
    }

    static func savedVisited(_ events: [SubagentActivityEvent]) -> [BrowserRunPresence.Page]? {
        events.last(where: isVisitedEvent)?.detail?.split(separator: "\n").map { line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            return .init(url: String(parts[0]), title: parts.count > 1 ? String(parts[1]) : "")
        }
    }
}

private struct BrowserRunPresenceView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var presence: BrowserRunPresence
    let compact: Bool

    private var thumbnailWidth: CGFloat { compact ? 96 : 160 }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .top, spacing: theme.space.s10) {
                thumbnail
                VStack(alignment: .leading, spacing: theme.space.s2) {
                    Text(presence.host.isEmpty ? L("No page open yet") : presence.host)
                        .textStyle(.micro, theme: theme)
                        .foregroundColor(theme.text.tertiary)
                        .lineLimit(1)
                    if !presence.title.isEmpty {
                        Text(presence.title)
                            .textStyle(.label, weight: 600, theme: theme)
                            .foregroundColor(theme.text.primary)
                            .lineLimit(1)
                    }
                    if presence.isLive {
                        stepLine
                    }
                    Text(presence.stepCount == 1 ? L("1 step") : L("\(presence.stepCount) steps"))
                        .textStyle(.micro, theme: theme)
                        .foregroundColor(theme.text.tertiary)
                }
                Spacer(minLength: 0)
                if presence.isLive {
                    SettingsButton(
                        .secondary,
                        "Watch Live",
                        icon: "pip",
                        size: .compact,
                        help: "Show the page in a small window while the agent works"
                    ) {
                        BrowserPreviewWindow.show(agentId: presence.agentId)
                    }
                } else {
                    SettingsButton(
                        .secondary,
                        "Open Browser",
                        icon: "safari",
                        size: .compact,
                        help: "Open the agent's browser on the page it was on"
                    ) {
                        BrowserSessionManager.shared.openSessionWindow(for: presence.agentId)
                    }
                }
            }
            if !presence.isLive, !compact, !presence.visited.isEmpty {
                BrowserVisitedPagesList(pages: presence.visited)
            }
        }
    }

    @ViewBuilder
    private var stepLine: some View {
        switch presence.state {
        case .waitingForApproval:
            status(L("Waiting for your approval: \(presence.step)"), color: theme.status.warning.foreground)
        case .waitingForUser(let reason):
            status(L("Waiting for you: \(reason)"), color: theme.status.warning.foreground)
        case .userInControl:
            status(
                L("You have the browser. The agent continues when you hand it back."),
                color: theme.status.info.foreground
            )
        case .queued:
            status(L("Waiting for another browser run to finish"), color: theme.text.secondary)
        case .running, .finished:
            status(presence.step, color: theme.text.secondary)
        }
    }

    private func status(_ text: String, color: Color) -> some View {
        Text(text)
            .textStyle(.footnote, theme: theme)
            .foregroundColor(color)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: theme.radius.small)
        Group {
            if let image = presence.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "safari")
                    .glyphSize(.label)
                    .foregroundColor(theme.text.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(theme.surface.subtle)
            }
        }
        .frame(width: thumbnailWidth, height: thumbnailWidth * 0.625, alignment: .top)
        .clipShape(shape)
        .overlay(shape.stroke(theme.border.subtle, lineWidth: theme.stroke.default))
        .accessibilityLabel(Text(presence.title.isEmpty ? L("Page preview") : presence.title))
    }
}

/// The pages a run visited, as links that open in the default browser.
/// A long run lists its last few pages until the user asks for all of them.
private struct BrowserVisitedPagesList: View {
    @Environment(\.theme) private var theme
    @State private var showsAll = false
    let pages: [BrowserRunPresence.Page]

    static let collapsedCount = 3

    private var shown: [BrowserRunPresence.Page] {
        showsAll || pages.count <= Self.collapsedCount + 1
            ? pages : Array(pages.suffix(Self.collapsedCount))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            Text(pages.count == 1 ? L("1 page visited") : L("\(pages.count) pages visited"))
                .textStyle(.micro, weight: 600, theme: theme)
                .foregroundColor(theme.text.tertiary)
            if shown.count < pages.count {
                Button(L("Show all \(pages.count)")) { showsAll = true }
                    .buttonStyle(.plain)
                    .textStyle(.micro, theme: theme)
                    .foregroundColor(theme.text.secondary)
            }
            ForEach(shown) { page in
                Button {
                    if let url = URL(string: page.url) { NSWorkspace.shared.open(url) }
                } label: {
                    Text(page.title.isEmpty ? Self.shortURL(page.url) : page.title)
                        .textStyle(.footnote, theme: theme)
                        .foregroundColor(theme.text.link)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help(page.url)
            }
        }
    }

    static func shortURL(_ url: String) -> String {
        guard let parsed = URL(string: url), let host = parsed.host else { return url }
        let path = parsed.path == "/" ? "" : parsed.path
        return host + path
    }
}
