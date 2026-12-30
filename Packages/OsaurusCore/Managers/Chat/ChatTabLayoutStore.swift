//
//  ChatTabLayoutStore.swift
//  osaurus
//
//  Remembers which conversations each chat window had open as tabs, so a
//  relaunch (or closing and reopening the window) brings the tabs back
//  instead of a lone blank chat. Only ids are stored: the transcript stays
//  in `ChatSessionStore`, and restored tabs come back hibernated (metadata
//  only) until selected, exactly like a run retained across relaunch.
//

import Foundation

/// One window's open tabs at the time they were last saved.
struct ChatTabLayoutRecord: Codable, Equatable {
    struct Tab: Codable, Equatable {
        /// The conversation of a chat tab. Nil for a workflow tab.
        var sessionId: UUID?
        let lastActivatedAt: Date
        /// Workflow tabs (layout v2): the workflow, the run on screen, and
        /// the agent the tab is scoped to.
        var workflowID: UUID? = nil
        var runID: UUID? = nil
        var agentId: UUID? = nil
        /// True when the tab strip showed this tab. Nil in layouts saved
        /// before the strip returned, and for tabs still kept out of it.
        var shownInStrip: Bool? = nil

        enum CodingKeys: String, CodingKey {
            case sessionId, lastActivatedAt, workflowID, runID, agentId, shownInStrip
        }
    }

    /// Persisted conversations and workflow tabs in strip order (all
    /// agents). Blank tabs and registry-owned runs are never recorded: a
    /// blank has nothing to reopen, and the `BackgroundTaskManager`
    /// retains runs itself.
    var tabs: [Tab]
    /// The tab that was showing, when it was a persisted conversation.
    var activeSessionId: UUID?
    var savedAt: Date
}

/// Keyed by window id. A record whose window is no longer open is an
/// orphan: the next plain chat window adopts every orphan (relaunch, or a
/// window closed and reopened in the same run), then the records are
/// removed so the tabs are not restored twice.
struct ChatTabLayout: Codable, Equatable {
    var windows: [UUID: ChatTabLayoutRecord] = [:]
}

/// `UserDefaults` is documented thread-safe but not marked `Sendable`;
/// the store holds nothing else, so the shared instance is safe to reach
/// from any isolation domain.
struct ChatTabLayoutStore: @unchecked Sendable {
    static let shared = ChatTabLayoutStore()
    static let defaultsKey = "chatTabLayout.v2"
    /// v1 records only had chat tabs; they decode as v2 chat entries.
    static let legacyDefaultsKey = "chatTabLayout.v1"

    /// Agent mode's tabs, kept apart so router mode's come back untouched.
    static let agentMode = ChatTabLayoutStore(key: "chatTabLayout.agentMode.v1")
    static func of(_ mode: OrchestratorMode) -> ChatTabLayoutStore { mode == .agent ? agentMode : shared }

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = Self.defaultsKey) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> ChatTabLayout {
        guard let data = defaults.data(forKey: key) ?? legacyData,
            let layout = try? JSONDecoder().decode(ChatTabLayout.self, from: data)
        else { return ChatTabLayout() }
        return layout
    }

    private var legacyData: Data? {
        key == Self.defaultsKey ? defaults.data(forKey: Self.legacyDefaultsKey) : nil
    }

    func save(_ layout: ChatTabLayout) {
        if key == Self.defaultsKey { defaults.removeObject(forKey: Self.legacyDefaultsKey) }
        if layout.windows.isEmpty {
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(layout) else { return }
        defaults.set(data, forKey: key)
    }

    /// Records for windows that are not in `openWindowIds`, oldest first.
    func orphanRecords(openWindowIds: Set<UUID>) -> [(id: UUID, record: ChatTabLayoutRecord)] {
        load().windows
            .filter { !openWindowIds.contains($0.key) }
            .map { (id: $0.key, record: $0.value) }
            .sorted { $0.record.savedAt < $1.record.savedAt }
    }

    func remove(windowIds: [UUID]) {
        var layout = load()
        for id in windowIds { layout.windows.removeValue(forKey: id) }
        save(layout)
    }
}
