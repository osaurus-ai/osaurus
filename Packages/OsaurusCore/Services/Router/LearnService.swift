//
//  LearnService.swift
//  osaurus
//
//  Router-served tutorials for Home ▸ Learn (`GET /learn`): short videos
//  and guides, each a link out to an `https` page. The router owns the
//  list, so a new tutorial needs no release.
//
//  - Fetched when Home appears, at most once per `refreshInterval`, and
//    never more often than `minimumFetchSpacing`.
//  - Failures keep the last list (also kept on disk, so a relaunch without
//    a connection still shows it) and never surface an error. A 404 means
//    the router does not serve Learn: the list is empty.
//

import Foundation

@MainActor
final class LearnService: ObservableObject {
    static let shared = LearnService(cacheURL: defaultCacheURL)

    nonisolated static var defaultCacheURL: URL {
        OsaurusPaths.cache().appendingPathComponent("learn.json")
    }

    nonisolated static let minimumFetchSpacing: TimeInterval = 60
    nonisolated static let refreshInterval: TimeInterval = 30 * 60

    /// The last list the router returned, in its order.
    @Published private(set) var items: [OsaurusRouterLearnItem] = []
    private(set) var lastFetchedAt: Date?
    private(set) var lastAttemptAt: Date?
    private(set) var retryNotBefore: Date?

    private var inFlight: Task<Void, Never>?
    private let now: () -> Date
    private let fetch: @Sendable () async throws -> OsaurusRouterLearnResponse
    private let isRouterEnabled: () -> Bool
    private let cacheURL: URL?

    init(
        now: @escaping () -> Date = Date.init,
        fetch: (@Sendable () async throws -> OsaurusRouterLearnResponse)? = nil,
        isRouterEnabled: @escaping () -> Bool = { OsaurusRouter.isEnabled },
        cacheURL: URL? = nil
    ) {
        self.now = now
        self.fetch = fetch ?? { try await OsaurusRouterAPIClient.shared.learn() }
        self.isRouterEnabled = isRouterEnabled
        self.cacheURL = cacheURL
        if let cached = Self.readCache(cacheURL) {
            items = cached.items
        }
    }

    /// What Home can show and open, in the router's order.
    var showableItems: [OsaurusRouterLearnItem] { items.filter(\.isShowable) }

    func isFetchDue() -> Bool {
        guard isRouterEnabled() else { return false }
        let instant = now()
        if let deadline = retryNotBefore, instant < deadline { return false }
        if let last = lastAttemptAt, instant.timeIntervalSince(last) < Self.minimumFetchSpacing { return false }
        if let last = lastFetchedAt, instant.timeIntervalSince(last) < Self.refreshInterval { return false }
        return true
    }

    /// Fetch the list if it is due. Concurrent callers share one request.
    func refreshIfDue() async {
        if let inFlight {
            await inFlight.value
            return
        }
        guard isFetchDue() else { return }
        lastAttemptAt = now()
        let fetch = fetch
        let task = Task { [weak self] in
            do {
                let response = try await fetch()
                self?.apply(response)
            } catch OsaurusRouterAPIError.server(_, _, let status) where status == 404 {
                self?.apply(OsaurusRouterLearnResponse(items: []))
            } catch OsaurusRouterAPIError.rateLimited(let retryAfter) {
                guard let self else { return }
                self.retryNotBefore = self.now().addingTimeInterval(
                    AnnouncementsService.backoffInterval(retryAfter: retryAfter))
            } catch {
                // Keep the last list; the next Home visit retries.
            }
        }
        inFlight = task
        await task.value
        inFlight = nil
    }

    private func apply(_ response: OsaurusRouterLearnResponse) {
        items = response.items
        lastFetchedAt = now()
        retryNotBefore = nil
        Self.writeCache(response, to: cacheURL)
    }

    // MARK: - Cache

    nonisolated static func readCache(_ url: URL?) -> OsaurusRouterLearnResponse? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(OsaurusRouterLearnResponse.self, from: data)
    }

    nonisolated static func writeCache(_ response: OsaurusRouterLearnResponse, to url: URL?) {
        guard let url, let data = try? JSONEncoder().encode(response) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
