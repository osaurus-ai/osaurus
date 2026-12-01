//
//  BrowserRunPresence.swift
//  OsaurusCore — Native Browser Use
//
//  What one `browser_use` run looks like to the user right now: the page,
//  a thumbnail, the current step in plain words, and whether the run is
//  waiting on them. The executor writes it; the chat card and the preview
//  window read it. Thumbnails stay in memory only, so a signed-in page is
//  never written to disk.
//

import AppKit
import Combine
import Foundation

/// The chat tool call that shows a browser run. A custom agent's
/// `browser_use` row shows its own run; the Browser worker's run shows in
/// the `run_workflow` row that started it.
enum BrowserRunHost {
    @TaskLocal static var toolCallId: String?
}

@MainActor
final class BrowserRunPresence: ObservableObject, Identifiable {
    enum State: Equatable {
        case running
        case waitingForApproval
        case waitingForUser(reason: String)
        case userInControl
        case finished
    }

    struct Page: Equatable, Identifiable {
        let url: String
        var title: String
        var id: String { url }
    }

    /// The run's own feed id.
    let id: String
    /// The chat row that shows this run.
    let hostToolCallId: String
    let agentId: UUID
    let startedAt = Date()

    @Published private(set) var url = ""
    @Published private(set) var title = ""
    @Published private(set) var thumbnail: NSImage?
    @Published private(set) var step = L("Starting")
    @Published private(set) var stepCount = 0
    @Published private(set) var state: State = .running
    @Published private(set) var visited: [Page] = []

    init(id: String, hostToolCallId: String, agentId: UUID) {
        self.id = id
        self.hostToolCallId = hostToolCallId
        self.agentId = agentId
    }

    var host: String { URL(string: url)?.host ?? "" }
    var isLive: Bool { state != .finished }

    func beginStep(_ label: String) {
        guard isLive else { return }
        stepCount += 1
        step = label
        state = .running
    }

    func setState(_ state: State) {
        guard isLive else { return }
        self.state = state
    }

    func showPage(url: String?, title: String?, thumbnail: NSImage?) {
        guard isLive else { return }
        if let url, !url.isEmpty {
            self.url = url
            self.title = title ?? ""
            if url.hasPrefix("http") {
                if let index = visited.firstIndex(where: { $0.url == url }) {
                    visited[index].title = self.title
                } else {
                    visited.append(Page(url: url, title: self.title))
                }
            }
        }
        if let thumbnail { self.thumbnail = thumbnail }
    }

    func finish() {
        state = .finished
    }
}

/// Live and recently finished browser runs, by run id. Finished runs keep
/// their last thumbnail for the rest of the app session.
@MainActor
final class BrowserRunPresenceRegistry: ObservableObject {
    static let shared = BrowserRunPresenceRegistry()

    /// Host rows of the runs still going; ChatSession expands these rows.
    @Published private(set) var liveHostToolCallIds: Set<String> = []
    @Published private(set) var revision = 0

    private var presences: [String: BrowserRunPresence] = [:]
    private var finishedOrder: [String] = []
    static let maxFinished = 16

    init() {}

    func begin(id: String, hostToolCallId: String, agentId: UUID) -> BrowserRunPresence {
        let presence = BrowserRunPresence(id: id, hostToolCallId: hostToolCallId, agentId: agentId)
        presences[id] = presence
        finishedOrder.removeAll { $0 == id }
        publish()
        return presence
    }

    func end(_ presence: BrowserRunPresence) {
        presence.finish()
        finishedOrder.removeAll { $0 == presence.id }
        finishedOrder.append(presence.id)
        while finishedOrder.count > Self.maxFinished {
            presences.removeValue(forKey: finishedOrder.removeFirst())
        }
        publish()
    }

    func presence(id: String) -> BrowserRunPresence? { presences[id] }

    /// The latest run shown in this chat row.
    func presence(hostedBy toolCallId: String) -> BrowserRunPresence? {
        presences.values.filter { $0.hostToolCallId == toolCallId }.max { $0.startedAt < $1.startedAt }
    }

    /// The agent's run that is still going, if any.
    func livePresence(agentId: UUID) -> BrowserRunPresence? {
        presences.values.first { $0.agentId == agentId && $0.isLive }
    }

    private func publish() {
        revision &+= 1
        liveHostToolCallIds = Set(presences.values.filter(\.isLive).map(\.hostToolCallId))
    }
}
