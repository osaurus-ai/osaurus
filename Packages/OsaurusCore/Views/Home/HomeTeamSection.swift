//
//  HomeTeamSection.swift
//  osaurus
//
//  Home ▸ From the Osaurus team: the two most recent standing
//  announcements, the same ones Help lists. Home tracks only its own `New`
//  tag; the announcement dialog keeps its own seen flag.
//

import SwiftUI

enum HomeAnnouncements {
    static let limit = 2

    nonisolated static func seenDefaultsKey(for slug: String) -> String {
        "ai.osaurus.home.announcement.\(slug).seen"
    }

    static func hasSeen(_ slug: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: seenDefaultsKey(for: slug))
    }

    static func markSeen(_ slugs: some Sequence<String>, defaults: UserDefaults = .standard) {
        for slug in slugs { defaults.set(true, forKey: seenDefaultsKey(for: slug)) }
    }

    /// Most recently posted first; posts without a start keep the router's
    /// order after the dated ones.
    static func ordered(_ standing: [OsaurusRouterAnnouncement]) -> [OsaurusRouterAnnouncement] {
        standing.enumerated()
            .sorted { lhs, rhs in
                switch (postedDate(lhs.element.startsAt), postedDate(rhs.element.startsAt)) {
                case let (l?, r?) where l != r: return l > r
                case (.some, nil): return true
                case (nil, .some): return false
                default: return lhs.offset < rhs.offset
                }
            }
            .map(\.element)
    }

    static func postedDate(_ startsAt: String?) -> Date? {
        guard let startsAt else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: startsAt) ?? ISO8601DateFormatter().date(from: startsAt)
    }

    /// "Posted Dec 1, 2026", or nil without a start date.
    static func postedLine(_ startsAt: String?, locale: Locale = .current) -> String? {
        guard let date = postedDate(startsAt) else { return nil }
        let day = date.formatted(.dateTime.month(.abbreviated).day().year().locale(locale))
        return L("Posted \(day)")
    }

    /// The button styled primary, else the first one this build can open.
    static func primaryCTA(_ announcement: OsaurusRouterAnnouncement) -> OsaurusRouterAnnouncement.CTA? {
        let actionable = announcement.actionableCTAs
        return actionable.first(where: \.isPrimary) ?? actionable.first
    }

    /// The markdown body as one run of plain text, for a two-line preview.
    static func plainBody(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let plain = (try? AttributedString(markdown: markdown, options: options)).map { String($0.characters) }
            ?? markdown
        return plain
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-*#> ")) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

struct HomeTeamSection: View {
    @Environment(\.theme) private var theme
    let windowState: ChatWindowState
    @ObservedObject private var service = AnnouncementsService.shared
    /// Slugs that were new to Home when this visit first showed them.
    @State private var newSlugs: Set<String> = []

    private var ordered: [OsaurusRouterAnnouncement] {
        HomeAnnouncements.ordered(service.standingAnnouncements)
    }

    var body: some View {
        let all = ordered
        let shown = Array(all.prefix(HomeAnnouncements.limit))
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                HomeSectionHeader(title: L("From the Osaurus team")) {
                    if all.count > HomeAnnouncements.limit {
                        WorkflowTextLink(title: L("All announcements")) { windowState.showMainSurface(.help) }
                    }
                }
                WorkflowRowList(items: shown) { announcement in
                    HomeAnnouncementRow(announcement: announcement, isNew: newSlugs.contains(announcement.slug))
                }
            }
            .onAppear { noteShown(shown.map(\.slug)) }
            .onChange(of: shown.map(\.slug)) { _, slugs in noteShown(slugs) }
        }
    }

    private func noteShown(_ slugs: [String]) {
        let unseen = slugs.filter { !HomeAnnouncements.hasSeen($0) }
        guard !unseen.isEmpty else { return }
        newSlugs.formUnion(unseen)
        HomeAnnouncements.markSeen(unseen)
    }
}

private struct HomeAnnouncementRow: View {
    @Environment(\.theme) private var theme
    let announcement: OsaurusRouterAnnouncement
    let isNew: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            let posted = HomeAnnouncements.postedLine(announcement.startsAt)
            if isNew || posted != nil {
                HStack(spacing: theme.space.s8) {
                    if isNew {
                        StatusChip(L("New"), tone: .success)
                    }
                    if let posted {
                        Text(verbatim: posted)
                            .font(SettingsFont.caption)
                            .foregroundStyle(theme.text.tertiary)
                    }
                }
            }
            SettingsRowText(compact: true) {
                Text(verbatim: announcement.title)
                    .lineLimit(2)
            } description: {
                Text(verbatim: HomeAnnouncements.plainBody(announcement.body))
                    .lineLimit(2)
            }
            if let cta = HomeAnnouncements.primaryCTA(announcement) {
                WorkflowTextLink(title: cta.label) {
                    AppDelegate.shared?.openAnnouncementCTA(cta)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, theme.space.s16)
        .padding(.vertical, theme.space.s12)
        .accessibilityElement(children: .contain)
    }
}
