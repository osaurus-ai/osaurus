//
//  BrowserSessionManager.swift
//  OsaurusCore — Native Browser Use
//
//  Pools one `BrowserSession` per agent, keyed by the persistent WebKit
//  profile UUID recorded in `BrowserSessionCatalog`. Replaces the plugin's
//  `SessionManager`: the host-bridge `profile_id` round-trip becomes a direct
//  catalog lookup (agent id → profile UUID) and the semaphore/lock pool
//  becomes plain `@MainActor` state.
//
//  Session reset deliberately wipes the store IN PLACE via
//  `removeData(ofTypes:modifiedSince:)` and then orphans the directory under a
//  freshly minted identifier. `WKWebsiteDataStore.remove(forIdentifier:)` races
//  with the WebKit networking XPC processes and segfaults the host — see the
//  plugin's SessionManager history for the full autopsy.
//

import AppKit
import Foundation
import WebKit

@MainActor
public final class BrowserSessionManager {
    public static let shared = BrowserSessionManager()

    /// Live sessions keyed by agent id.
    private var pool: [UUID: BrowserSession] = [:]
    /// Last time each pooled session was touched (for idle reclamation).
    private var lastUsed: [UUID: Date] = [:]
    /// Agents with a `browser_use` run in flight (refcounted). A run parked on
    /// an approval card must not have its page state reaped mid-run.
    private var activeRunCounts: [UUID: Int] = [:]
    /// Idle sessions are torn down after this long (their WKWebView + WebKit
    /// XPC processes go away; the profile restores at its last page on next
    /// use). Var so tests can shrink it.
    var idleCloseSeconds: TimeInterval = 15 * 60
    private var reaper: Task<Void, Never>?
    private lazy var hostWindow = BrowserHostWindow()

    private init() {}

    // MARK: - Session access

    /// The agent's live session, creating (and marking active) on first call.
    func session(for agentId: UUID) -> BrowserSession {
        touch(agentId)
        if let existing = pool[agentId] { return existing }
        let profileId = BrowserSessionCatalog.profileId(for: agentId)
        let session = BrowserSession(profileId: profileId)
        pool[agentId] = session
        if let webView = session.liveWebView { hostWindow.adopt(webView) }
        session.onPageChange = { [weak self] old, new, closed in
            self?.pageChanged(agentId: agentId, old: old, new: new, closed: closed)
        }
        BrowserSessionCatalog.update(agentId: agentId) { record in
            record.isActive = true
            record.lastActivity = Date()
        }
        return session
    }

    // MARK: - Idle reclamation

    /// Mark a `browser_use` run in flight for this agent, pinning its session
    /// against the idle reaper (approval cards can park runs for a while).
    public func beginRun(for agentId: UUID) {
        activeRunCounts[agentId, default: 0] += 1
    }

    public func endRun(for agentId: UUID) {
        let next = (activeRunCounts[agentId] ?? 1) - 1
        if next <= 0 {
            activeRunCounts.removeValue(forKey: agentId)
            heldByUser.remove(agentId)
            touch(agentId)
        } else {
            activeRunCounts[agentId] = next
        }
    }

    // MARK: - One run at a time

    /// Runs waiting for each agent's browser, in arrival order. The first
    /// holds it. An agent has one page, so two runs at once would drive
    /// it against each other.
    private var runQueues: [UUID: [UUID]] = [:]

    /// Waits until this run has the agent's browser, after the runs that
    /// asked before it. `onQueued` is called once when it has to wait.
    /// Returns a lease to pass to `releaseRun`, or nil when the run was
    /// stopped or cancelled first. The session is pinned while queued too.
    func acquireRun(
        for agentId: UUID,
        onQueued: @MainActor @Sendable () async -> Void = {},
        isInterrupted: @Sendable () -> Bool = { false }
    ) async -> UUID? {
        let lease = UUID()
        beginRun(for: agentId)
        runQueues[agentId, default: []].append(lease)
        if runQueues[agentId]?.first != lease { await onQueued() }
        while runQueues[agentId]?.first != lease {
            if Task.isCancelled || isInterrupted() {
                releaseRun(lease, for: agentId)
                return nil
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return lease
    }

    /// Ends a run's hold (or its place in the queue); the next run starts.
    func releaseRun(_ lease: UUID, for agentId: UUID) {
        guard var queue = runQueues[agentId], let index = queue.firstIndex(of: lease) else { return }
        queue.remove(at: index)
        runQueues[agentId] = queue.isEmpty ? nil : queue
        endRun(for: agentId)
    }

    /// Runs waiting behind the one that has the agent's browser.
    func queuedRunCount(for agentId: UUID) -> Int {
        max(0, (runQueues[agentId]?.count ?? 0) - 1)
    }

    private func touch(_ agentId: UUID) {
        lastUsed[agentId] = Date()
        startReaperIfNeeded()
    }

    private func startReaperIfNeeded() {
        guard reaper == nil else { return }
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self else { return }
                self.reapIdleSessions()
                if self.pool.isEmpty {
                    self.reaper = nil
                    return
                }
            }
        }
    }

    /// Close sessions idle past the threshold. Skips agents with a run in
    /// flight and agents whose session window is open on screen.
    func reapIdleSessions(now: Date = Date()) {
        for agentId in Array(pool.keys) {
            guard activeRunCounts[agentId] == nil else { continue }
            guard !BrowserPreviewWindow.isOpen(for: agentId) else { continue }
            let last = lastUsed[agentId] ?? .distantPast
            guard now.timeIntervalSince(last) >= idleCloseSeconds else { continue }
            closeSession(for: agentId)
        }
    }

    /// Puts a live session's view back in the hidden host window after a
    /// visible window that borrowed it closes.
    func rehost(agentId: UUID) {
        guard let webView = pool[agentId]?.liveWebView else { return }
        hostWindow.adopt(webView)
    }

    private func unhost(_ session: BrowserSession) {
        for webView in session.pages { hostWindow.release(webView) }
    }

    /// A popup opened or closed. The open window shows the page the agent
    /// drives; every other live page waits, still rendering, in its own
    /// hidden host window.
    private func pageChanged(agentId: UUID, old: WKWebView, new: WKWebView, closed: Bool) {
        if !BrowserPreviewWindow.showPage(new, for: agentId) { hostWindow.adopt(new) }
        if closed {
            hostWindow.release(old)
        } else {
            hostWindow.adopt(old)
        }
    }

    /// The agent's live session if one exists in this run, else nil.
    func activeSession(for agentId: UUID) -> BrowserSession? {
        pool[agentId]
    }

    /// Agent ids that currently have a live session attached.
    public func activeAgentIds() -> [UUID] {
        Array(pool.keys)
    }

    // MARK: - Catalog observations

    /// Record the page an agent's session landed on: last URL / domain /
    /// title / activity, plus observed sign-in transitions. A navigation that
    /// lands on a login page marks the host `signInRequired`; a later page on
    /// a host previously marked `signInRequired` upgrades it to
    /// `observedSignedIn` (the login wall cleared). Cookie presence alone
    /// never flips status.
    func recordNavigation(agentId: UUID, url: String?, title: String?) {
        guard let url, let host = URL(string: url)?.host else { return }
        let loginHost = BrowserLoginDetector.loginHost(finalURL: url, title: title ?? "")
        BrowserSessionCatalog.update(agentId: agentId) { record in
            record.isActive = true
            record.lastURL = url
            record.lastDomain = host
            record.lastTitle = title
            record.lastActivity = Date()
            if let loginHost {
                record.services[loginHost] = .signInRequired
            } else if record.services[host] == .signInRequired {
                record.services[host] = .observedSignedIn
            }
        }
    }

    /// Record that the user completed a sign-in for a host.
    func recordObservedSignIn(agentId: UUID, host: String) {
        guard !host.isEmpty else { return }
        BrowserSessionCatalog.update(agentId: agentId) { record in
            record.services[host] = .observedSignedIn
            record.lastActivity = Date()
        }
    }

    // MARK: - Take over

    /// Agents whose browser the user has taken over. The agent's next action
    /// waits until the user hands the page back.
    private var heldByUser: Set<UUID> = []

    func takeOver(agentId: UUID) {
        heldByUser.insert(agentId)
    }

    func handBack(agentId: UUID) {
        heldByUser.remove(agentId)
    }

    func isHeldByUser(_ agentId: UUID) -> Bool {
        heldByUser.contains(agentId)
    }

    /// The pause point before each agent action. Returns true when it waited
    /// for the user, so the caller knows the page may have changed under it.
    /// Ends early when the run is cancelled or stopped.
    func waitWhileHeldByUser(agentId: UUID, isInterrupted: @Sendable () -> Bool = { false }) async -> Bool {
        guard heldByUser.contains(agentId) else { return false }
        while heldByUser.contains(agentId), !Task.isCancelled, !isInterrupted() {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return true
    }

    // MARK: - Handing the browser to the user

    /// How long a `browser_ask_user` handoff waits before the run moves on.
    static let handoffTimeoutSeconds: TimeInterval = 600

    /// Questions still waiting on the user, by agent. A window opened later
    /// (from the attention item, a card or Tasks) picks its agent's up.
    private var handoffs: [UUID: BrowserHandoff] = [:]

    func pendingHandoff(for agentId: UUID) -> BrowserHandoff? {
        guard let handoff = handoffs[agentId], handoff.result == nil else { return nil }
        return handoff
    }

    /// Show the agent's live page to the user for something only they can do
    /// (sign in, a CAPTCHA, a choice) and wait for Done or Decline. The run
    /// continues on the same page afterwards. The question is also raised as
    /// an attention item that opens the window. A background run passes
    /// `bringsWindowForward: false`: the window is not pushed in front of
    /// the user's work, and the item is how they find it.
    func handToUser(
        agentId: UUID,
        reason: String,
        timeout: TimeInterval = handoffTimeoutSeconds,
        bringsWindowForward: Bool = true,
        isInterrupted: @Sendable () -> Bool = { false }
    ) async -> BrowserUserHandoffResult {
        let session = session(for: agentId)
        let handoff = BrowserHandoff(reason: reason)
        handoffs[agentId]?.resolve(.declined)
        handoffs[agentId] = handoff
        let deadline = Date().addingTimeInterval(timeout)
        let itemId = raiseHandoffItem(
            handoff,
            agentId: agentId,
            expiresAt: deadline,
            hasInlineCard: bringsWindowForward
        )
        BrowserPreviewWindow.beginHandoff(handoff, agentId: agentId, bringsForward: bringsWindowForward)
        while handoff.result == nil {
            if Task.isCancelled || isInterrupted() {
                handoff.resolve(.declined)
            } else if Date() >= deadline {
                handoff.resolve(.timedOut)
            } else {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        if handoffs[agentId] === handoff { handoffs.removeValue(forKey: agentId) }
        settleHandoffItem(itemId, result: handoff.result ?? .declined)
        BrowserPreviewWindow.endHandoff(handoff, agentId: agentId)
        recordNavigation(agentId: agentId, url: session.currentURL, title: session.currentTitle)
        return handoff.result ?? .declined
    }

    private func raiseHandoffItem(
        _ handoff: BrowserHandoff,
        agentId: UUID,
        expiresAt: Date,
        hasInlineCard: Bool
    ) -> UUID {
        let item = AttentionProducers.item(
            id: UUID(),
            kind: .browserHandoff,
            title: L("\(Self.agentName(for: agentId)) needs you in the browser"),
            body: handoff.reason,
            toolName: BrowserChildTools.askUserToolName,
            expiresAt: expiresAt,
            hasInlineCard: hasInlineCard,
            link: .browser(agentId: agentId)
        )
        AttentionCenter.shared.raise(item) { [weak handoff] resolution in
            switch resolution.outcome {
            case .denied, .dismissed, .abandoned: handoff?.resolve(.declined)
            case .timedOut: handoff?.resolve(.timedOut)
            case .approved, .allowedForConversation, .replied: handoff?.resolve(.completed)
            }
        }
        AttentionProducers.beginWaiting(itemId: item.id, step: handoff.reason)
        return item.id
    }

    private func settleHandoffItem(_ id: UUID, result: BrowserUserHandoffResult) {
        let resolution: AttentionResolution =
            switch result {
            case .completed: AttentionProducers.inline(.approved)
            case .declined: AttentionProducers.inline(.denied)
            case .timedOut: AttentionResolution(outcome: .timedOut, surface: .system)
            }
        AttentionCenter.shared.resolve(id: id, with: resolution)
        AttentionProducers.endWaiting(itemId: id)
    }

    /// Show an agent's browser from the settings tab. A live run shows
    /// read-only; otherwise the user browses as the agent, starting from the
    /// page the profile was last on.
    public func openSessionWindow(for agentId: UUID) {
        let session = session(for: agentId)
        if !session.isPageLoaded,
            let url = BrowserSessionCatalog.record(for: agentId)?.lastURL.flatMap({ URL(string: $0) })
        {
            session.liveWebView?.load(URLRequest(url: url))
        }
        BrowserPreviewWindow.show(agentId: agentId)
    }

    /// The agent's name as the browser surfaces show it.
    static func agentName(for agentId: UUID) -> String {
        if agentId == Agent.defaultId { return "Osaurus" }
        if let worker = BuiltInWorker.worker(for: agentId) { return L("\(worker.displayName) (built-in)") }
        return AgentManager.shared.agent(for: agentId)?.name ?? L("Deleted agent")
    }

    // MARK: - Lifecycle / cleanup

    /// Detach an agent's live session without touching stored data (app is
    /// quitting or the settings tab asked to close the window/session).
    public func closeSession(for agentId: UUID) {
        lastUsed.removeValue(forKey: agentId)
        guard let session = pool.removeValue(forKey: agentId) else { return }
        unhost(session)
        session.tearDown()
        BrowserPreviewWindow.close(for: agentId)
        BrowserSessionCatalog.update(agentId: agentId) { $0.isActive = false }
    }

    /// Tear down every live session (app termination). Stored profiles and
    /// catalog records survive for the next run.
    public func shutdownAll() {
        for (agentId, session) in pool {
            unhost(session)
            session.tearDown()
            BrowserPreviewWindow.close(for: agentId)
            BrowserSessionCatalog.update(agentId: agentId) { $0.isActive = false }
        }
        pool.removeAll()
        lastUsed.removeAll()
        reaper?.cancel()
        reaper = nil
    }

    /// Wipe an agent's browser data and forget its session record. The next
    /// use mints a brand-new profile UUID, so the orphaned on-disk directory
    /// is never touched again. Used by session reset, agent deletion, and the
    /// settings tab's destructive reset.
    public func resetSession(for agentId: UUID) async {
        let record = BrowserSessionCatalog.record(for: agentId)
        let removed = pool.removeValue(forKey: agentId)
        lastUsed.removeValue(forKey: agentId)
        BrowserPreviewWindow.close(for: agentId)

        // Grab a strong data-store reference before tearing down the webview.
        let store: WKWebsiteDataStore?
        if let live = removed?.websiteDataStore {
            store = live
        } else if let profileId = record?.profileId {
            store = WKWebsiteDataStore(forIdentifier: profileId)
        } else {
            store = nil
        }
        if let removed { unhost(removed) }
        removed?.tearDown()

        if let store {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                store.removeData(
                    ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                    modifiedSince: .distantPast
                ) {
                    continuation.resume()
                }
            }
        }
        BrowserSessionCatalog.remove(agentId: agentId)
    }

    /// Factory reset: wipe every known profile and the whole catalog.
    public func resetAllSessions() async {
        let agentIds = Set(BrowserSessionCatalog.allRecords().map(\.agentId))
            .union(pool.keys)
        for agentId in agentIds {
            await resetSession(for: agentId)
        }
        BrowserSessionCatalog.removeAll()
    }
}
