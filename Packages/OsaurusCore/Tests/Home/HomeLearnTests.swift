//
//  HomeLearnTests.swift
//  osaurusTests
//
//  Home ▸ Learn: decoding of `GET /learn`, which items can be shown, the
//  kind line, and LearnService's throttle, 404, failure and disk cache.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("Home learn", .serialized)
@MainActor
struct HomeLearnTests {
    private static let sample = #"""
        {
          "items": [
            { "id": "1", "slug": "own", "title": "Make a workflow run on its own", "kind": "video",
              "url": "https://www.youtube.com/watch?v=abc", "minutes": 3 },
            { "id": "2", "slug": "team", "title": "Meet your agent team", "kind": "guide",
              "url": "https://osaurus.ai/blog/team", "minutes": 5 },
            { "id": "3", "slug": "broken" },
            { "id": "4", "slug": "pod", "title": "A podcast", "kind": "podcast",
              "url": "https://osaurus.ai/pod", "minutes": 20 },
            { "id": "5", "slug": "http", "title": "Insecure", "kind": "guide",
              "url": "http://osaurus.ai/x", "minutes": 2 }
          ]
        }
        """#

    private func item(_ slug: String, kind: String = "video", url: String? = nil, minutes: Int = 3)
        -> OsaurusRouterLearnItem
    {
        OsaurusRouterLearnItem(
            id: slug, slug: slug, title: "Title \(slug)", kind: kind,
            url: url ?? "https://osaurus.ai/\(slug)", minutes: minutes)
    }

    @Test func decoding_dropsMalformedAndShowsOnlyKnownHttps() throws {
        let response = try JSONDecoder().decode(OsaurusRouterLearnResponse.self, from: Data(Self.sample.utf8))
        #expect(response.items.map(\.slug) == ["own", "team", "pod", "http"])
        #expect(HomeLearn.shown(response.items).map(\.slug) == ["own", "team"])
    }

    @Test func shown_capsAtThreeInRouterOrder() {
        let items = ["a", "b", "c", "d"].map { item($0) }
        #expect(HomeLearn.shown(items).map(\.slug) == ["a", "b", "c"])
    }

    /// "All tutorials" only when Home leaves one out; items this build
    /// cannot open do not count.
    @Test func allTutorials_onlyWhenHomeLeavesSomeOut() {
        let three = ["a", "b", "c"].map { item($0) }
        #expect(!HomeLearn.hasMore(three))
        #expect(!HomeLearn.hasMore(three + [item("pod", kind: "podcast"), item("x", url: "http://osaurus.ai/x")]))
        #expect(HomeLearn.hasMore(three + [item("d")]))
    }

    @Test func kindLine_saysVideoOrGuide() {
        #expect(HomeLearn.kindLine(item("v", kind: "video", minutes: 3)) == "Video, 3 min")
        #expect(HomeLearn.kindLine(item("g", kind: "guide", minutes: 5)) == "Guide, 5 min read")
    }

    // MARK: - Service

    private final class Script: @unchecked Sendable {
        var results: [Result<OsaurusRouterLearnResponse, Error>]
        private(set) var calls = 0
        init(_ results: [Result<OsaurusRouterLearnResponse, Error>]) { self.results = results }
        func next() throws -> OsaurusRouterLearnResponse {
            calls += 1
            return try (results.count > 1 ? results.removeFirst() : results[0]).get()
        }
    }

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_790_000_000)
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private func service(_ script: Script, clock: Clock, cacheURL: URL? = nil) -> LearnService {
        LearnService(now: { clock.now }, fetch: { try script.next() }, isRouterEnabled: { true }, cacheURL: cacheURL)
    }

    @Test func refresh_throttlesToTheRefreshInterval() async {
        let script = Script([.success(.init(items: [item("a")]))])
        let clock = Clock()
        let learn = service(script, clock: clock)

        await learn.refreshIfDue()
        #expect(learn.items.map(\.slug) == ["a"])
        clock.advance(LearnService.refreshInterval - 1)
        await learn.refreshIfDue()
        #expect(script.calls == 1)
        clock.advance(2)
        await learn.refreshIfDue()
        #expect(script.calls == 2)
    }

    @Test func notFound_meansEmptyAndOtherFailuresKeepTheList() async {
        let script = Script([
            .success(.init(items: [item("a")])),
            .failure(OsaurusRouterAPIError.transport("offline")),
            .failure(OsaurusRouterAPIError.server(code: "NOT_FOUND", message: "not found", status: 404)),
        ])
        let clock = Clock()
        let learn = service(script, clock: clock)

        await learn.refreshIfDue()
        clock.advance(LearnService.refreshInterval + 1)
        await learn.refreshIfDue()
        #expect(learn.items.map(\.slug) == ["a"])

        clock.advance(LearnService.minimumFetchSpacing + 1)
        await learn.refreshIfDue()
        #expect(learn.items.isEmpty)
        #expect(script.calls == 3)
    }

    @Test func rateLimited_backsOff() async {
        let script = Script([.failure(OsaurusRouterAPIError.rateLimited(retryAfter: "600"))])
        let clock = Clock()
        let learn = service(script, clock: clock)
        await learn.refreshIfDue()
        clock.advance(300)
        #expect(!learn.isFetchDue())
        clock.advance(301)
        #expect(learn.isFetchDue())
    }

    @Test func routerDisabled_neverFetches() async {
        let script = Script([.success(.init(items: [item("a")]))])
        let learn = LearnService(fetch: { try script.next() }, isRouterEnabled: { false })
        await learn.refreshIfDue()
        #expect(script.calls == 0)
        #expect(learn.items.isEmpty)
    }

    @Test func cache_survivesARelaunchWithoutAConnection() async {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("learn-cache-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("learn.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let first = service(Script([.success(.init(items: [item("a"), item("b")]))]), clock: Clock(), cacheURL: url)
        await first.refreshIfDue()

        let offline = service(Script([.failure(URLError(.notConnectedToInternet))]), clock: Clock(), cacheURL: url)
        #expect(offline.items.map(\.slug) == ["a", "b"])
        await offline.refreshIfDue()
        #expect(offline.items.map(\.slug) == ["a", "b"])
    }
}
