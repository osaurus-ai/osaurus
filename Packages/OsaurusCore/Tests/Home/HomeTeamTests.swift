//
//  HomeTeamTests.swift
//  osaurusTests
//
//  Home ▸ From the Osaurus team: order, the Home-only `New` flag, the
//  posted line, the link it shows and the two-line body.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Home from the Osaurus team")
@MainActor
struct HomeTeamTests {
    private typealias CTA = OsaurusRouterAnnouncement.CTA

    private func post(_ slug: String, startsAt: String? = nil, ctas: [CTA] = [], body: String = "Body")
        -> OsaurusRouterAnnouncement
    {
        OsaurusRouterAnnouncement(id: "id-\(slug)", slug: slug, title: slug, body: body, ctas: ctas, startsAt: startsAt)
    }

    @Test func ordered_mostRecentFirstThenUndated() {
        let list = [
            post("undated-a"),
            post("old", startsAt: "2026-11-18T09:00:00Z"),
            post("new", startsAt: "2026-12-01T09:00:00.000Z"),
            post("undated-b"),
        ]
        #expect(HomeAnnouncements.ordered(list).map(\.slug) == ["new", "old", "undated-a", "undated-b"])
    }

    @Test func seenFlag_isHomeOnly() throws {
        let suite = "home-team-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(HomeAnnouncements.seenDefaultsKey(for: "beta") == "ai.osaurus.home.announcement.beta.seen")
        #expect(!HomeAnnouncements.hasSeen("beta", defaults: defaults))
        HomeAnnouncements.markSeen(["beta"], defaults: defaults)
        #expect(HomeAnnouncements.hasSeen("beta", defaults: defaults))
        // The dialog's own flag is untouched.
        #expect(!defaults.bool(forKey: AnnouncementsService.seenDefaultsKey(for: "beta")))
    }

    @Test func postedLine_usesTheStartDateOrNothing() {
        let locale = Locale(identifier: "en_US")
        let line = HomeAnnouncements.postedLine("2026-12-01T18:00:00Z", locale: locale)
        #expect(line?.hasPrefix("Posted Dec") == true)
        #expect(line?.hasSuffix("2026") == true)
        #expect(HomeAnnouncements.postedLine(nil, locale: locale) == nil)
        #expect(HomeAnnouncements.postedLine("not a date", locale: locale) == nil)
    }

    @Test func primaryCTA_prefersPrimaryAndDropsUnknownKinds() {
        let secondary = CTA(label: "Docs", kind: "external_url", url: "https://osaurus.ai/docs")
        let primary = CTA(label: "Read the notes", kind: "external_url", url: "https://osaurus.ai/notes", style: "primary")
        let unknown = CTA(label: "Mystery", kind: "unknown", url: "https://osaurus.ai")
        #expect(HomeAnnouncements.primaryCTA(post("a", ctas: [secondary, primary]))?.label == "Read the notes")
        #expect(HomeAnnouncements.primaryCTA(post("b", ctas: [unknown, secondary]))?.label == "Docs")
        #expect(HomeAnnouncements.primaryCTA(post("c", ctas: [unknown])) == nil)
    }

    @Test func plainBody_flattensMarkdown() {
        let body = "We launched **Raptor** today.\n\n- Faster agent loop\n- Workspaces"
        #expect(HomeAnnouncements.plainBody(body) == "We launched Raptor today. Faster agent loop Workspaces")
    }
}
