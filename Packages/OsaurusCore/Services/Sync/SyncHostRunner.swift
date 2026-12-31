//
//  SyncHostRunner.swift
//  osaurus
//
//  The host side of hosted runs: answers chats another of the user's
//  devices asked this Mac to run. Each request runs once, headless, on the
//  stored conversation; the reply goes out as the agent, tool approvals go
//  to the device the user is chatting on, and a stop from it cancels the run.
//

import Foundation
import OsaurusSync
import os

@MainActor
final class SyncHostRunner: ObservableObject {
    static let shared = SyncHostRunner()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.host")

    /// How long an agent stays assigned to a conversation it answered in.
    nonisolated static let agentTTLMs: UInt64 = 30 * 24 * 3600 * 1000
    /// Assignments closer than this to expiring are renewed on the next run.
    nonisolated static let agentRenewMs: UInt64 = 7 * 24 * 3600 * 1000
    /// Requests older than this when first seen are declined, not started.
    nonisolated static let staleRequestAge: TimeInterval = 3600
    /// How far back a launch looks for this Mac's own chats with a request
    /// still waiting, so a late one gets its decline.
    nonisolated static let waitingRequestScanAge: TimeInterval = 7 * 24 * 3600
    /// Longest a hosted run may take.
    static let runTimeoutSeconds: UInt64 = 3 * 3600

    // MARK: - Ledger

    /// The runs this device took on, so each request runs once across launches.
    struct Ledger: Codable, Equatable, Sendable {
        struct Entry: Codable, Equatable, Sendable {
            var sessionId: UUID
            var scope: String
            var state: SyncHostedRunContract.HostRun.State
            var updatedMs: Int64
        }

        /// Turn id (lowercased) → entry.
        var runs: [String: Entry] = [:]

        static let retentionMs: Int64 = 30 * 24 * 3600 * 1000

        mutating func prune(nowMs: Int64) {
            runs = runs.filter { $0.value.state == .running || nowMs - $0.value.updatedMs < Self.retentionMs }
        }
    }

    enum LedgerStore {
        static var url: URL { OsaurusPaths.syncLocalState().appendingPathComponent("host-runs.json") }

        static func load() -> Ledger {
            guard let data = try? EncryptedFileStore.readPolicyAware(plaintextURL: url),
                let ledger = try? JSONDecoder().decode(Ledger.self, from: data)
            else { return Ledger() }
            return ledger
        }

        static func save(_ ledger: Ledger) {
            do {
                try FileManager.default.createDirectory(
                    at: OsaurusPaths.syncLocalState(),
                    withIntermediateDirectories: true
                )
                try EncryptedFileStore.writePolicyAware(JSONEncoder().encode(ledger), toPlaintextURL: url)
            } catch {
                SyncHostRunner.log.error("ledger save failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: - State

    private struct ActiveRun {
        let sessionId: UUID
        let turnId: String
        /// Sync device key of the device that asked for this run.
        var requester: String?
        /// The agent answering, for the approval notices (`SyncApprovalPush`).
        var agentId: UUID? = nil
        /// A turn of a live call: the call reads its approvals out itself.
        var isVoiceCall = false
        var taskId: UUID?
        var stopRequested = false
        var published: [SyncHostedRunContract.PendingApproval] = []
        var publishedPrompts: [SyncHostedRunContract.PendingPrompt] = []
    }

    /// A chat this Mac is answering for another of the user's devices.
    struct HostedRequest: Equatable, Sendable {
        /// Sync device key of the asking device.
        let deviceKey: String
        let agentId: UUID
        let startedAt: Date
    }

    /// Chats this Mac is answering for another device right now, by session.
    /// The open chat and Inbox → Live Now name that device.
    @Published private(set) var runningFor: [UUID: HostedRequest] = [:]

    private var started = false
    private var recovered = false
    private var ledger = Ledger()
    private var observers: [NSObjectProtocol] = []
    private var listSubscription: OsaurusSync.Subscription?
    private var watches: [String: OsaurusSync.Subscription] = [:]
    /// This Mac's own chats, listened to for a request from another device (`followOwnChats`).
    private var ownChatWatches: [String: OsaurusSync.Subscription] = [:]
    private var active: [String: ActiveRun] = [:]
    private var processing: Set<String> = []
    private var queued: Set<String> = []
    private var flushTask: Task<Void, Never>?
    private var activeDevices: Set<String> = []

    private init() {}

    #if DEBUG
        nonisolated private static let lastTrace = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    #endif

    /// Debug builds say in tmp/osaurus.log why a request from another device isn't started: most of the
    /// checks below end without a word. Ids and states only, and a chat's repeated line once.
    nonisolated private static func trace(_ scope: String, _ what: @autoclosure () -> String) {
        #if DEBUG
            let line = what()
            let isNew = lastTrace.withLock { last -> Bool in
                let isNew = last[scope] != line
                last[scope] = line
                return isNew
            }
            if isNew { print("[HostRunner] \(scope.prefix(8)) \(line)") }
        #endif
    }

    func start() {
        guard !started else { return }
        started = true
        ledger = LedgerStore.load()
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: SyncService.didChangeConfigurationNotification, object: nil, queue: .main) {
                _ in
                MainActor.assumeIsolated { SyncHostRunner.shared.rescan() }
            })
        // A request can arrive before this Mac learns of the device that sent it.
        observers.append(
            center.addObserver(forName: SyncService.devicesDidChangeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let runner = SyncHostRunner.shared
                    let current = Set(SyncService.shared.devices.filter { !$0.revoked }.map(\.id))
                    guard current != runner.activeDevices else { return }
                    runner.activeDevices = current
                    runner.rescan()
                }
            })
        observers.append(
            center.addObserver(
                forName: ToolPermissionPromptService.syncedPromptsDidChangeNotification,
                object: nil,
                queue: .main
            ) { note in
                guard let scope = note.userInfo?["scope"] as? String else { return }
                MainActor.assumeIsolated { SyncHostRunner.shared.publishApprovals(scope: scope) }
            })
        observers.append(
            center.addObserver(forName: SyncSecretPromptQueue.didChangeNotification, object: nil, queue: .main) { note in
                guard let scope = note.userInfo?["scope"] as? String else { return }
                MainActor.assumeIsolated { SyncHostRunner.shared.publishPrompts(scope: scope) }
            })
        observers += SyncService.shared.observeCore(
            attach: { SyncHostRunner.shared.subscribe($0) },
            detach: { SyncHostRunner.shared.detach() })
    }

    private func detach() {
        listSubscription?.cancel()
        listSubscription = nil
        for watch in watches.values { watch.cancel() }
        watches.removeAll()
        for watch in ownChatWatches.values { watch.cancel() }
        ownChatWatches.removeAll()
    }

    private func subscribe(_ core: SyncCore) {
        detach()
        let me = core.deviceKey()
        listSubscription = core.subscribeConversations { changes in
            var hostedHere: [String] = []
            var ownChats: [String] = []
            var removed: [String] = []
            for change in changes {
                switch change {
                case .changed(let conversation):
                    if conversation.tag(SyncConversationMapper.TagKey.hostDevice) == me {
                        hostedHere.append(conversation.scope)
                    } else if Self.mayBeOwnChat(conversation) {
                        ownChats.append(conversation.scope)
                    }
                case .removed(let scope):
                    removed.append(scope)
                default:
                    break
                }
            }
            guard !hostedHere.isEmpty || !ownChats.isEmpty || !removed.isEmpty else { return }
            Task { @MainActor in
                let runner = SyncHostRunner.shared
                for scope in removed { runner.unwatch(scope) }
                for scope in hostedHere {
                    runner.watch(scope)
                    runner.schedule(scope)
                }
                guard !ownChats.isEmpty else { return }
                await runner.followOwnChats(ownChats)
                runner.checkOwnChats(ownChats)
            }
        }
        if !recovered {
            recovered = true
            recoverInterruptedRuns()
        }
        rescan()
    }

    /// Watches every conversation hosted here and checks each for work.
    private func rescan() {
        guard let core = SyncService.shared.core else { return }
        Task { @MainActor in
            let scopes = await Task.detached(priority: .utility) { () -> [String] in
                let filter = ConversationFilter(
                    tags: [Tag(key: SyncConversationMapper.TagKey.hostDevice, value: core.deviceKey())]
                )
                return ((try? core.conversationsFiltered(filter: filter)) ?? []).map(\.scope)
            }.value
            for scope in scopes {
                watch(scope)
                schedule(scope)
            }
            // This Mac's own chats are all listened to: another device may
            // continue an old one. For what was asked while this Mac was away,
            // only chats active within the window are read.
            let scanAge = Self.waitingRequestScanAge
            let (own, recent) = await Task.detached(priority: .utility) { () -> ([String], [String]) in
                let filter = ConversationFilter(
                    tags: [Tag(key: SyncConversationMapper.TagKey.source, value: SessionSource.chat.rawValue)]
                )
                let cutoffMs = UInt64(max(0, Date().timeIntervalSince1970 - scanAge) * 1000)
                let own = ((try? core.conversationsFiltered(filter: filter)) ?? []).filter(Self.mayBeOwnChat)
                return (
                    own.map(\.scope),
                    own.filter { $0.lastActivityHlc >> 16 >= cutoffMs }.map(\.scope)
                )
            }.value
            await followOwnChats(own)
            checkOwnChats(recent)
        }
    }

    // MARK: - This Mac's own chats

    /// A chat that may be this Mac's own: a synced chat no device hosts.
    /// Hosted chats carry `hostDevice`; app conversations carry a kind.
    nonisolated static func mayBeOwnChat(_ conversation: Conversation) -> Bool {
        conversation.tag(SyncConversationMapper.TagKey.hostDevice) == nil
            && !SyncConversationMapper.isAppInternal(conversation)
            && conversation.tag(SyncConversationMapper.TagKey.source) == SessionSource.chat.rawValue
    }

    /// Whether `message` asks this Mac to continue one of its own chats
    /// (docs/SYNC_MOBILE_CONTRACT.md §3.10): a user message written on
    /// another device, whose turn names this Mac in `hostRun`.
    nonisolated static func asksToContinueOwnChat(_ message: SyncMessage, me: String) -> Bool {
        guard message.role == .user, !message.isAgent, message.authorDevice != me,
            let data = message.appData(SyncConversationMapper.turnNamespace)?.bytes,
            let object = SyncConversationMapper.parseObject(data),
            let hostRun = object["hostRun"] as? JSONObject,
            let device = hostRun["device"] as? String
        else { return false }
        return device == me
    }

    /// Whether `changes` to an own chat may bring a request: a message that
    /// asks, or a reload that doesn't say what arrived.
    nonisolated static func mayBringRequest(_ changes: [ScopeChange], me: String) -> Bool {
        changes.contains { change in
            switch change {
            case .messageAdded(let message), .messageChanged(let message):
                return asksToContinueOwnChat(message, me: me)
            case .reset: return true
            default: return false
            }
        }
    }

    /// Listens to this Mac's own chats for a request from another device.
    /// The conversation list doesn't cover that: the core reports a chat there
    /// when its title, tags, app data or members change, not when a message
    /// arrives, so a request waited for the next launch.
    ///
    /// Subscribed off the main thread, like `SyncInboundApplier`.
    private func followOwnChats(_ scopes: [String]) async {
        let new = Set(scopes).filter { ownChatWatches[$0] == nil }
        guard !new.isEmpty, let core = SyncService.shared.core else { return }
        let made = await Task.detached(priority: .utility) { () -> [String: OsaurusSync.Subscription] in
            let me = core.deviceKey()
            var made: [String: OsaurusSync.Subscription] = [:]
            for scope in new {
                do {
                    made[scope] = try core.subscribe(scope: scope) { changes in
                        guard Self.mayBringRequest(changes, me: me) else { return }
                        Task { @MainActor in SyncHostRunner.shared.checkOwnChats([scope]) }
                    }
                } catch {
                    Self.log.error(
                        "follow \(scope, privacy: .public) failed: \(error.syncLogDetail, privacy: .public)")
                }
            }
            return made
        }.value
        for (scope, subscription) in made {
            // The core replaced, or the chat followed by another call, meanwhile.
            guard SyncService.shared.core === core, ownChatWatches[scope] == nil else {
                subscription.cancel()
                continue
            }
            ownChatWatches[scope] = subscription
        }
    }

    /// Takes on the own chats among `scopes` whose latest message asks
    /// this Mac to continue them. Only that message is read, so a chat the
    /// Mac itself just saved costs one small read.
    private func checkOwnChats(_ scopes: [String]) {
        let candidates = scopes.filter { watches[$0] == nil }
        guard !candidates.isEmpty, let core = SyncService.shared.core else { return }
        Task { @MainActor in
            let asking = await Task.detached(priority: .utility) { () -> [String] in
                let me = core.deviceKey()
                return candidates.filter { scope in
                    guard let last = (try? core.messages(scope: scope, before: nil, limit: 1))?.messages.last
                    else {
                        Self.trace(scope, "own chat: no last message to read")
                        return false
                    }
                    let asks = Self.asksToContinueOwnChat(last, me: me)
                    if last.authorDevice != me {
                        Self.trace(
                            scope, "own chat: last \(last.role) by \(last.authorDevice.prefix(8)), asks \(asks)")
                    }
                    return asks
                }
            }.value
            for scope in asking {
                watch(scope)
                schedule(scope)
            }
        }
    }

    private func watch(_ scope: String) {
        guard watches[scope] == nil, let core = SyncService.shared.core else { return }
        do {
            watches[scope] = try core.subscribe(scope: scope) { changes in
                let messages = changes.contains { change in
                    switch change {
                    case .messageAdded, .messageChanged, .messageRemoved, .reset: return true
                    default: return false
                    }
                }
                guard messages else { return }
                Task { @MainActor in SyncHostRunner.shared.schedule(scope) }
            }
        } catch {
            Self.log.error("watch \(scope, privacy: .public) failed: \(error.syncLogDetail, privacy: .public)")
        }
    }

    private func unwatch(_ scope: String) {
        watches.removeValue(forKey: scope)?.cancel()
        ownChatWatches.removeValue(forKey: scope)?.cancel()
    }

    private func schedule(_ scope: String) {
        queued.insert(scope)
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 200_000_000)
            let runner = SyncHostRunner.shared
            let scopes = runner.queued
            runner.queued.removeAll()
            runner.flushTask = nil
            for scope in scopes { await runner.process(scope) }
        }
    }

    // MARK: - Processing

    private struct Snapshot: Sendable {
        let me: String
        let conversation: Conversation
        let session: ChatSessionData
        /// Device that wrote the latest user message.
        let requester: String?
        /// That message's HLC.
        let requestHlc: UInt64?
    }

    private func process(_ scope: String) async {
        guard !processing.contains(scope), let core = SyncService.shared.core else {
            Self.trace(scope, "skipped: still on an earlier check, or sync is closed")
            return
        }
        processing.insert(scope)
        defer { processing.remove(scope) }

        let snapshot = await Task.detached(priority: .userInitiated) { () -> Snapshot? in
            let me = core.deviceKey()
            guard let conversation = try? core.conversation(scope: scope),
                conversation.tag(SyncConversationMapper.TagKey.hostDevice) == me || Self.mayBeOwnChat(conversation),
                let session = SyncConversationStore.shared.loadSession(
                    id: SyncConversationMapper.sessionId(of: conversation)
                )
            else { return nil }
            let request = (try? core.messages(scope: scope, before: nil, limit: 20))?
                .messages.last { $0.role == .user && !$0.isAgent }
            return Snapshot(
                me: me,
                conversation: conversation,
                session: session,
                requester: request?.authorDevice,
                requestHlc: request?.hlc
            )
        }.value
        guard let snapshot else {
            Self.trace(scope, "skipped: not a chat for this Mac, or it can't be read")
            return
        }
        let devices = SyncService.shared.devices
        let allowed = SyncControlStore.current(seedingFrom: devices)
        let control = SyncHostedRunContract.readFromAllowedDevice(
            SyncHostedRunContract.RunControl.self,
            SyncHostedRunContract.runNamespace,
            from: snapshot.conversation,
            me: snapshot.me,
            devices: devices,
            allowed: allowed
        )

        if let run = active[scope] {
            Self.trace(scope, "waits: run \(run.turnId.prefix(8)) still active, has task \(run.taskId != nil)")
            controlActiveRun(
                scope: scope, control: control, conversation: snapshot.conversation, me: snapshot.me, devices: devices,
                allowed: allowed)
            // A run that ended on `clarify` isn't over to the task manager: it
            // waits for the answer in its Mac session, and held this chat so
            // the phone's answer, or a retry, never ran. A newer request ends
            // that wait; `finish` then picks the request up.
            if let taskId = run.taskId,
                let request = SyncHostedRunContract.latestRunRequest(in: snapshot.session.turns),
                request.turn.hostRun?.device == snapshot.me
            {
                let turnId = request.turn.id.uuidString.lowercased()
                if turnId != run.turnId, ledger.runs[turnId] == nil,
                    BackgroundTaskManager.shared.releaseClarifyWait(taskId)
                {
                    Self.log.info("question of \(run.turnId, privacy: .public) left for \(turnId, privacy: .public)")
                    ArchitectParityLog.write("answer-from-phone", [("released", run.turnId), ("by", turnId)])
                }
            }
            return
        }

        let session = snapshot.session
        // One of this Mac's own chats, continued from another device
        // (§3.10): no host is set. Either way the asking device must be one
        // of the user's own that isn't revoked; anything else isn't run.
        let ownChat = session.hostDevice == nil
        guard
            Self.mayRequest(
                snapshot.requester,
                me: snapshot.me,
                devices: SyncService.shared.devices,
                ownChat: ownChat
            )
        else {
            let requester = snapshot.requester.map { String($0.prefix(8)) } ?? "none"
            Self.trace(scope, "skipped: last user message by \(requester), own chat \(ownChat)")
            return
        }
        guard session.hostDevice == snapshot.me || ownChat,
            let request = SyncHostedRunContract.latestRunRequest(in: session.turns),
            let marker = request.turn.hostRun, marker.device == snapshot.me
        else {
            Self.trace(scope, "skipped: no request for this Mac in \(session.turns.count) turns, own chat \(ownChat)")
            return
        }
        let turnId = request.turn.id.uuidString.lowercased()
        guard ledger.runs[turnId] == nil else { return }
        if SyncHostedRunContract.isAnswered(request.index, in: session.turns) {
            Self.trace(
                scope, "skipped: \(turnId.prefix(8)), \(request.index) of \(session.turns.count), has a reply")
            record(turnId, sessionId: session.id, scope: scope, state: .done)
            return
        }

        if Self.stops(control, turnId: turnId) {
            record(turnId, sessionId: session.id, scope: scope, state: .done)
            writeHostRun(scope: scope, turnId: turnId, state: .done)
            return
        }
        if Self.isStale(requestedMs: marker.requestedMs, messageHlc: snapshot.requestHlc, now: Date()) {
            decline(
                session: session,
                scope: scope,
                turnId: turnId,
                text: L("This Mac got your message more than an hour after you sent it, so it didn't start it. Send it again to run it now.")
            )
            return
        }
        guard Self.mayControl(snapshot.requester, me: snapshot.me, devices: devices, allowed: allowed) else {
            decline(
                session: session,
                scope: scope,
                turnId: turnId,
                text: Self.notOnListText
            )
            return
        }

        guard SyncConfigurationStore.load().hostAgentsForOtherDevices else {
            decline(
                session: session,
                scope: scope,
                turnId: turnId,
                text: L(
                    "This Mac isn't running agents for your other devices. Turn on Run Agents for My Other Devices in Developer Tools → Sync on this Mac to use its agents here."
                )
            )
            return
        }
        let workspaceTarget: WorkspaceAgentRef?
        switch Self.workspaceTarget(for: session, listed: Self.listedWorkspaceAgents()) {
        case .success(let ref): workspaceTarget = ref
        case .failure(let refusal):
            decline(session: session, scope: scope, turnId: turnId, text: refusal.message)
            return
        }
        let agentId = session.agentId ?? Agent.defaultId
        let agent = AgentManager.shared.agent(for: agentId)
        // The Mac's own Default-agent chats carry no agent id; hosted chats
        // always name one.
        let namesAgent = session.agentId != nil || ownChat
        guard workspaceTarget != nil || (namesAgent && agent.map(Self.canHostChat) == true) else {
            decline(
                session: session,
                scope: scope,
                turnId: turnId,
                text: L("This agent is no longer on this Mac. Pick another agent to continue.")
            )
            return
        }

        Self.trace(scope, "request \(turnId.prefix(8)): reading the models")
        var choices: HostedChoices
        switch Self.choices(
            for: marker,
            requester: snapshot.requester,
            me: snapshot.me,
            devices: SyncService.shared.devices,
            pickerItems: await ModelPickerItemCache.shared.currentItems(),
            lockedModel: workspaceTarget == nil ? AgentManager.shared.lockedModel(for: agent?.id) : nil
        ) {
        case .success(let resolved): choices = resolved
        case .failure(let refusal):
            decline(session: session, scope: scope, turnId: turnId, text: refusal.message)
            return
        }
        if workspaceTarget != nil {
            // The teammate's Mac picks the model and runs it; a call's note,
            // privacy and reasoning choices still apply here.
            choices.run?.model = nil
            choices.run?.image = nil
            do { try choices.overrides?.validate(forWorkspaceAgent: true) } catch {
                decline(session: session, scope: scope, turnId: turnId, text: error.localizedDescription)
                return
            }
        }

        Self.trace(scope, "request \(turnId.prefix(8)): starting")
        record(turnId, sessionId: session.id, scope: scope, state: .running)
        writeHostRun(scope: scope, turnId: turnId, state: .running)
        active[scope] = ActiveRun(
            sessionId: session.id, turnId: turnId, requester: snapshot.requester, agentId: agentId)
        if let requester = snapshot.requester, requester != snapshot.me {
            runningFor[session.id] = HostedRequest(deviceKey: requester, agentId: agentId, startedAt: Date())
            if SyncPhoneDevices.isPhone(deviceKey: requester) {
                PhoneChatHandoff.shared.notePhoneActivity(sessionId: session.id)
            }
        }
        if let agent, workspaceTarget == nil {
            await assignSender(agent: agent, scope: scope, sessionId: session.id)
        } else {
            SyncConversationStore.shared.setAgentSender(nil, forSession: session.id)
        }

        var dispatch = DispatchRequest(
            prompt: "",
            agentId: workspaceTarget == nil ? agentId : nil,
            target: workspaceTarget.map(AgentDispatchTarget.workspace),
            title: session.title,
            showToast: false,
            source: .chat,
            continueSessionId: session.id,
            generationOverrides: choices.overrides,
            syncReviewerScope: scope
        )
        dispatch.hostedRun = choices.run
        active[scope]?.isVoiceCall = choices.run?.voiceCall ?? false
        if choices.run?.voiceCall == true { SyncAgentCalls.shared.noteVoiceTurn(sessionId: session.id) }
        guard let handle = await BackgroundTaskManager.shared.dispatchChat(dispatch) else {
            active[scope] = nil
            runningFor[session.id] = nil
            ledger.runs[turnId] = nil
            decline(
                session: session,
                scope: scope,
                turnId: turnId,
                text: L("This chat is busy on this Mac. Try again when it finishes.")
            )
            return
        }
        active[scope]?.taskId = handle.id
        Self.log.info("running \(turnId, privacy: .public) as task \(handle.id, privacy: .public)")
        // Waited on outside `processing`, so a stop or answers that come in
        // during the run reach `controlActiveRun`.
        Task { @MainActor in
            _ = await BackgroundTaskManager.shared.awaitCompletion(handle.id, timeoutSeconds: Self.runTimeoutSeconds)
            SyncHostRunner.shared.finish(scope: scope, turnId: turnId)
        }
        // A stop or answers may have arrived while the run was being set up.
        schedule(scope)
    }

    // MARK: - Continuing a chat with host text

    enum HostTextOutcome: Equatable, Sendable {
        case started
        /// Another run drives the chat, or it can't be read yet: try later.
        case busy
        /// No other device sees the chat: continue it as any local chat.
        case notSynced
        /// The chat can't be continued here any more (its agent is gone).
        case refused
    }

    /// Continues a chat other devices see with host text (a helper's report
    /// kept by `HostContinuationInbox`) the way a hosted run goes: the reply
    /// goes out as the agent, and its approvals reach the user's devices.
    /// There is no request turn, so no `hostRun` state is written and the
    /// ledger isn't touched.
    func continueWithHostText(_ text: String, sessionId: UUID) async -> HostTextOutcome {
        guard let core = SyncService.shared.core else { return .notSynced }
        let found = await Task.detached(priority: .utility) { () -> (scope: String, session: ChatSessionData)? in
            let store = SyncConversationStore.shared
            guard let scope = store.scope(forSession: sessionId),
                let conversation = try? core.conversation(scope: scope),
                conversation.tag(SyncConversationMapper.TagKey.hostDevice) == core.deviceKey()
                    || Self.mayBeOwnChat(conversation),
                let session = store.loadSession(id: sessionId)
            else { return nil }
            return (scope, session)
        }.value
        guard let found else { return .notSynced }
        let scope = found.scope
        let session = found.session
        guard active[scope] == nil, !processing.contains(scope) else { return .busy }

        let workspaceTarget: WorkspaceAgentRef?
        switch Self.workspaceTarget(for: session, listed: Self.listedWorkspaceAgents()) {
        case .success(let ref): workspaceTarget = ref
        case .failure: return .refused
        }
        let agentId = session.agentId ?? Agent.defaultId
        let agent = AgentManager.shared.agent(for: agentId)
        guard workspaceTarget != nil || agent.map(Self.canHostChat) == true else { return .refused }

        let turnId = "host-" + UUID().uuidString.lowercased()
        active[scope] = ActiveRun(sessionId: sessionId, turnId: turnId, requester: nil, agentId: agentId)
        if let agent, workspaceTarget == nil {
            await assignSender(agent: agent, scope: scope, sessionId: sessionId)
        } else {
            SyncConversationStore.shared.setAgentSender(nil, forSession: sessionId)
        }
        let dispatch = DispatchRequest(
            prompt: text,
            agentId: workspaceTarget == nil ? agentId : nil,
            target: workspaceTarget.map(AgentDispatchTarget.workspace),
            title: session.title,
            showToast: false,
            source: .chat,
            continueSessionId: sessionId,
            taskIntent: .hostContinuation,
            syncReviewerScope: scope
        )
        guard let handle = await BackgroundTaskManager.shared.dispatchChat(dispatch) else {
            active[scope] = nil
            schedule(scope)
            return .busy
        }
        active[scope]?.taskId = handle.id
        Self.log.info("continuing \(scope, privacy: .public) with host text as task \(handle.id, privacy: .public)")
        Task { @MainActor in
            _ = await BackgroundTaskManager.shared.awaitCompletion(handle.id, timeoutSeconds: Self.runTimeoutSeconds)
            SyncHostRunner.shared.finishHostText(scope: scope)
        }
        return .started
    }

    /// Whether a voice-call turn is running in `sessionId` now.
    func hasVoiceRun(sessionId: UUID) -> Bool {
        active.values.contains { $0.isVoiceCall && $0.sessionId == sessionId }
    }

    /// `finish`, for a run with no request turn: nothing to record.
    private func finishHostText(scope: String) {
        let hadApprovals = !(active[scope]?.published.isEmpty ?? true)
        let hadPrompts = !(active[scope]?.publishedPrompts.isEmpty ?? true)
        if let sessionId = active[scope]?.sessionId {
            Task { await SyncContextUsage.refresh(scope: scope, sessionId: sessionId) }
        }
        clearApprovalNotices(active[scope])
        active[scope] = nil
        ToolPermissionPromptService.denySyncedPrompts(scope: scope)
        SyncSecretPromptQueue.shared.cancelAll(scope: scope)
        if hadApprovals { writeApprovals(scope: scope, pending: []) }
        if hadPrompts { writePrompts(scope: scope, pending: []) }
        // A request may have come in during the run.
        schedule(scope)
    }

    // MARK: - Workspace agents

    /// The teammate's agent a chat is with, when it's one; refused when that
    /// agent is no longer shared into one of the user's workspaces.
    static func workspaceTarget(
        for session: ChatSessionData,
        listed: Set<String>
    ) -> Result<WorkspaceAgentRef?, ChoiceRefusal> {
        guard session.isWorkspaceAgentChat, let workspace = session.workspace else { return .success(nil) }
        let ref = WorkspaceAgentRef(workspaceId: workspace.workspaceId, agentAddress: workspace.agentAddress)
        guard listed.contains(ref.key) else {
            return .failure(.init(
                message: L("This agent is no longer shared with you in that workspace. Pick another agent to continue.")))
        }
        return .success(ref)
    }

    /// `WorkspaceAgentRef.key` of every agent in the user's workspaces.
    static func listedWorkspaceAgents() -> Set<String> {
        Set(WorkspaceRosterStore.shared.rosters.flatMap { roster in
            roster.agents.map { WorkspaceAgentRef(workspaceId: roster.workspace.id, agentAddress: $0.agentAddress).key }
        })
    }

    // MARK: - Run choices

    struct HostedChoices: Equatable, Sendable {
        var run: DispatchRequest.HostedRunChoices?
        var overrides: ChatTurnOverrides?
    }

    struct ChoiceRefusal: Error, Equatable {
        let message: String
    }

    /// Whether `requester` is this Mac or another of the user's devices
    /// that's still on the account.
    nonisolated static func isOwnDevice(_ requester: String?, me: String, devices: [Device]) -> Bool {
        guard let key = requester?.lowercased() else { return false }
        return key == me.lowercased() || devices.contains { $0.id.lowercased() == key && !$0.revoked }
    }

    /// What a current device off this Mac's list is told when it asks for something.
    nonisolated static var notOnListText: String {
        L(
            "This Mac doesn't take requests from this device yet. On this Mac, open Devices and turn on Can Use This Mac in this device's ⋯ menu."
        )
    }

    /// Whether `requester` may steer this Mac: this Mac, or a current device
    /// on its own list (`SyncControlList`).
    nonisolated static func mayControl(
        _ requester: String?,
        me: String,
        devices: [Device],
        allowed: SyncControlList
    ) -> Bool {
        isOwnDevice(requester, me: me, devices: devices) && allowed.allows(requester, me: me)
    }

    /// Whether a request is too old to start. Its age is the later of the
    /// requester's clock and the message's HLC, which moves past anything
    /// the requester has heard from other devices, so a clock running
    /// behind doesn't make a fresh request look old.
    nonisolated static func isStale(requestedMs: Int64, messageHlc: UInt64?, now: Date) -> Bool {
        let hlcMs = messageHlc.map { Int64(clamping: $0 >> 16) } ?? 0
        let madeMs = max(requestedMs, hlcMs)
        return now.timeIntervalSince1970 * 1000 - Double(madeMs) > staleRequestAge * 1000
    }

    /// Whether a run request's author may have this Mac run it. A chat this
    /// Mac hosts takes requests from any of the user's current devices; one
    /// of its own chats only from another device, since its own turns run
    /// locally.
    nonisolated static func mayRequest(_ requester: String?, me: String, devices: [Device], ownChat: Bool) -> Bool {
        guard isOwnDevice(requester, me: me, devices: devices) else { return false }
        return !ownChat || requester?.lowercased() != me.lowercased()
    }

    /// What a run request's own fields ask for. They're honoured only from
    /// this Mac or another of the user's devices that's still on the
    /// account; from anyone else the turn runs the agent as set up here. An
    /// agent with a model set runs on it whatever the request names: a pick
    /// kept by a phone from before must neither run nor decline the turn.
    static func choices(
        for marker: HostRunRequest,
        requester: String?,
        me: String,
        devices: [Device],
        pickerItems: [ModelPickerItem],
        lockedModel: String? = nil
    ) -> Result<HostedChoices, ChoiceRefusal> {
        guard isOwnDevice(requester, me: me, devices: devices) else { return .success(HostedChoices()) }

        var run = DispatchRequest.HostedRunChoices()
        if lockedModel == nil, let model = marker.pinnedModel {
            guard let id = ChatSession.resolvePickerModelId(model, in: pickerItems) else {
                return .failure(
                    ChoiceRefusal(
                        message: L("\(model) isn't on this Mac. Pick another model to continue.")
                    ))
            }
            run.model = id
        }
        let overrides = marker.generationOverrides
        if let overrides {
            do { try overrides.validate() } catch {
                return .failure(ChoiceRefusal(message: error.localizedDescription))
            }
        }
        if let voiceCall = marker.voiceCall {
            run.voiceCall = true
            let note = voiceCall.instructions?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !note.isEmpty { run.instructions = String(note.prefix(HostRunRequest.instructionsLimit)) }
        }
        run.privacy = marker.privacy.flatMap(VoiceCallPrivacy.init(rawValue:))
        run.image = marker.image
        let asksForNothing = run == DispatchRequest.HostedRunChoices()
        return .success(HostedChoices(run: asksForNothing ? nil : run, overrides: overrides))
    }

    private func controlActiveRun(
        scope: String,
        control: SyncHostedRunContract.RunControl?,
        conversation: Conversation,
        me: String,
        devices: [Device],
        allowed: SyncControlList
    ) {
        guard var run = active[scope] else { return }
        if Self.stops(control, turnId: run.turnId), !run.stopRequested, let taskId = run.taskId {
            run.stopRequested = true
            active[scope] = run
            Self.log.info("stop requested for \(run.turnId, privacy: .public)")
            BackgroundTaskManager.shared.cancelTask(taskId)
        }
        Self.applyAnswers(
            scope: scope, conversation: conversation, me: me, devices: devices, allowed: allowed,
            deviceLabel: Self.deviceLabel(run.requester))
    }

    /// Whether `control`, as `readFromAllowedDevice` returns it, stops the run on `turnId`. It names
    /// the turn, and a turn runs once, so a stop for an earlier run never stops a later one.
    nonisolated static func stops(_ control: SyncHostedRunContract.RunControl?, turnId: String) -> Bool {
        control?.stop?.lowercased() == turnId.lowercased()
    }

    /// Settles the tool approvals and secret prompts held for `scope` that `conversation` answers,
    /// counting only values `readFromAllowedDevice` accepts. Each answer names the approval or
    /// prompt it settles, which this Mac made for one call and holds only until it's settled.
    static func applyAnswers(
        scope: String,
        conversation: Conversation,
        me: String,
        devices: [Device],
        allowed: SyncControlList,
        deviceLabel: String
    ) {
        let answers =
            SyncHostedRunContract.readFromAllowedDevice(
                SyncHostedRunContract.ApprovalAnswers.self,
                SyncHostedRunContract.approvalAnswerNamespace,
                from: conversation,
                me: me,
                devices: devices,
                allowed: allowed
            )?.answers ?? [:]
        for (id, answer) in answers {
            guard let uuid = UUID(uuidString: id) else { continue }
            _ = ToolPermissionPromptService.resolveFromSyncedDevice(id: uuid, scope: scope, outcome: answer.resolution)
        }
        let promptAnswers =
            SyncHostedRunContract.readFromAllowedDevice(
                SyncHostedRunContract.PromptAnswers.self,
                SyncHostedRunContract.promptAnswerNamespace,
                from: conversation,
                me: me,
                devices: devices,
                allowed: allowed
            )?.answers ?? [:]
        for (id, answer) in promptAnswers {
            guard let uuid = UUID(uuidString: id) else { continue }
            SyncSecretPromptQueue.shared.resolve(id: uuid, scope: scope, answer: answer, deviceLabel: deviceLabel)
        }
    }

    /// Agents this Mac runs for other devices: the user's own, and the
    /// Default agent, which only devices without agents of their own list.
    nonisolated static func canHost(_ agent: Agent) -> Bool {
        !agent.isBuiltIn || agent.id == Agent.defaultId
    }

    /// Agents a chat from another device may run as: those above, and the Architect (`workflow_architect`),
    /// which builds a workflow in the chat. The Architect stays out of the agent lists (`canHost`); the phone
    /// opens it from its Workflows tab.
    nonisolated static func canHostChat(_ agent: Agent) -> Bool {
        canHost(agent) || agent.id == Agent.architectId
    }

    /// Whether a chat from one of the user's other devices is running here now.
    func isHosting(sessionId: UUID) -> Bool {
        runningFor[sessionId] != nil
    }

    /// Hosting the chat and not parked on a clarify question: the agent is working now. A parked run stays
    /// hosted until the answer, but changes nothing meanwhile.
    func isWorking(sessionId: UUID) -> Bool {
        guard isHosting(sessionId: sessionId) else { return false }
        let parked = BackgroundTaskManager.shared.liveTask(forSessionId: sessionId)?.chatSession?.awaitingClarify
        return parked == nil
    }

    private static func deviceLabel(_ deviceKey: String?) -> String {
        if SyncPhoneDevices.isPhone(deviceKey: deviceKey) { return L("Your iPhone") }
        return deviceKey.flatMap { SyncService.shared.deviceName(forKey: $0) } ?? L("Your other device")
    }

    private func finish(scope: String, turnId: String) {
        let hadApprovals = !(active[scope]?.published.isEmpty ?? true)
        let hadPrompts = !(active[scope]?.publishedPrompts.isEmpty ?? true)
        if let run = active[scope] {
            runningFor[run.sessionId] = nil
            // A long reply is talking too: the idle clock starts when it ends, not when it began.
            if run.isVoiceCall { SyncAgentCalls.shared.noteVoiceTurn(sessionId: run.sessionId) }
            if SyncPhoneDevices.isPhone(deviceKey: run.requester) {
                PhoneChatHandoff.shared.notePhoneActivity(sessionId: run.sessionId)
            }
            let sessionId = run.sessionId
            Task { await SyncContextUsage.refresh(scope: scope, sessionId: sessionId) }
        }
        clearApprovalNotices(active[scope])
        active[scope] = nil
        ToolPermissionPromptService.denySyncedPrompts(scope: scope)
        SyncSecretPromptQueue.shared.cancelAll(scope: scope)
        if hadApprovals { writeApprovals(scope: scope, pending: []) }
        if hadPrompts { writePrompts(scope: scope, pending: []) }
        if let entry = ledger.runs[turnId] {
            record(turnId, sessionId: entry.sessionId, scope: scope, state: .done)
        }
        writeHostRun(scope: scope, turnId: turnId, state: .done)
        // A newer request may have come in during the run.
        schedule(scope)
    }

    // MARK: - Replies the host writes itself

    private func decline(session: ChatSessionData, scope: String, turnId: String, text: String) {
        Self.log.notice("declined \(turnId, privacy: .public)")
        appendReply(
            to: session,
            text: text,
            stopReason: SyncHostedRunContract.declinedStopReason
        )
        record(turnId, sessionId: session.id, scope: scope, state: .done)
        writeHostRun(scope: scope, turnId: turnId, state: .done)
    }

    /// Runs a quit or crash cut off get a reply saying so.
    private func recoverInterruptedRuns() {
        let interrupted = ledger.runs.filter { $0.value.state == .running }
        guard !interrupted.isEmpty else {
            pruneLedger()
            return
        }
        Task { @MainActor in
            for (turnId, entry) in interrupted {
                let session = await Task.detached(priority: .utility) {
                    SyncConversationStore.shared.loadSession(id: entry.sessionId)
                }.value
                if let session, session.turns.last?.role == .user {
                    appendReply(
                        to: session,
                        text: L("This run stopped before it finished because Osaurus quit on this Mac. Send your message again to retry."),
                        stopReason: SyncHostedRunContract.interruptedStopReason
                    )
                }
                record(turnId, sessionId: entry.sessionId, scope: entry.scope, state: .done)
                writeHostRun(scope: entry.scope, turnId: turnId, state: .done)
            }
            pruneLedger()
        }
    }

    /// Appends an assistant turn: through an open copy of the chat when
    /// there is one, so its next save doesn't drop the turn.
    private func appendReply(to session: ChatSessionData, text: String, stopReason: String) {
        var turn = ChatTurnData(role: .assistant, content: text, createdAt: Date())
        turn.completedAt = Date()
        turn.terminalStopReason = stopReason
        if let live = ChatWindowManager.shared.session(forSessionId: session.id)
            ?? LiveChatSessionRegistry.shared.liveSession(for: session.id)
        {
            if live.turns.last?.id != session.turns.last?.id, live.canApplyRemoteChanges {
                live.applyRemoteChanges(from: session)
            }
            if live.turns.last?.id == session.turns.last?.id, live.canApplyRemoteChanges {
                live.turns.append(ChatTurn(from: turn))
                live.isDirty = true
                live.save()
                return
            }
        }
        var updated = session
        updated.turns.append(turn)
        updated.updatedAt = Date()
        ChatSessionsManager.shared.saveAsync(updated)
    }

    // MARK: - Agent identity

    /// Replies go out as the agent: assigns it to the conversation (renewing
    /// an assignment near expiry) and names it the session's sender. On any
    /// failure the reply goes out as this device.
    private func assignSender(agent: Agent, scope: String, sessionId: UUID) async {
        let store = SyncConversationStore.shared
        guard let path = agent.agentKeyPath, let address = agent.agentAddress?.lowercased(),
            let core = SyncService.shared.core
        else {
            store.setAgentSender(nil, forSession: sessionId)
            return
        }
        let sender = await Task.detached(priority: .userInitiated) { () -> String? in
            let nowMs = UInt64(max(0, SyncHostedRunContract.nowMs()))
            if let current = (try? core.agents(scope: scope))?.first(where: {
                $0.hostedHere && $0.address.lowercased() == address
            }), (current.expiresMs ?? .max) > nowMs + Self.agentRenewMs {
                return current.agent
            }
            guard OsaurusIdentity.exists(),
                var masterKey = try? MasterKey.getPrivateKey(context: OsaurusIdentityContext.biometric())
            else { return nil }
            defer { masterKey.zeroOut() }
            var secret = AgentKey.derive(masterKey: masterKey, path: path)
            defer { secret.zeroOut() }
            do {
                return try store.performWrite { core in
                    try core.assignAgent(
                        scope: scope,
                        agentSecret: secret,
                        host: nil,
                        role: .member,
                        ttlMs: Self.agentTTLMs
                    )
                }
            } catch {
                Self.log.error("assign agent failed: \(error.syncLogDetail, privacy: .public)")
                return nil
            }
        }.value
        store.setAgentSender(sender, forSession: sessionId)
    }

    // MARK: - Approvals

    /// Publishes the prompts the run in `scope` is waiting on.
    private func publishApprovals(scope: String) {
        guard var run = active[scope] else { return }
        let pending = ToolPermissionPromptService.syncedPrompts(scope: scope).map { prompt in
            SyncHostedRunContract.PendingApproval(
                id: prompt.id.uuidString.lowercased(),
                turnId: run.turnId,
                tool: prompt.toolName,
                description: prompt.description,
                arguments: prompt.argumentsJSON,
                surface: prompt.surface,
                offersRunLease: prompt.offersRunLease,
                offersAlwaysAllow: prompt.offersAlwaysAllow,
                requestedMs: Int64((prompt.requestedAt.timeIntervalSince1970 * 1000).rounded())
            )
        }
        guard pending != run.published else { return }
        let before = run.published
        run.published = pending
        active[scope] = run
        writeApprovals(scope: scope, pending: pending)
        // The card is in the chat, which only the iPhone shows: it hears about it with the app closed.
        SyncApprovalPush.shared.changed(
            sessionId: run.sessionId, agentId: run.agentId, requester: run.requester, onCall: run.isVoiceCall,
            before: before, after: pending)
    }

    /// The run ended with approvals still published: their notices go too.
    private func clearApprovalNotices(_ run: ActiveRun?) {
        guard let run, !run.published.isEmpty else { return }
        SyncApprovalPush.shared.changed(
            sessionId: run.sessionId, agentId: run.agentId, requester: run.requester, onCall: run.isVoiceCall,
            before: run.published, after: [])
    }

    /// Publishes the questions (secrets) the run in `scope` is waiting on.
    private func publishPrompts(scope: String) {
        guard var run = active[scope] else { return }
        let pending = SyncSecretPromptQueue.shared.pending(scope: scope).map { request in
            SyncHostedRunContract.PendingPrompt(
                id: request.id.uuidString.lowercased(),
                turnId: run.turnId,
                kind: .secret,
                key: request.key,
                description: request.description,
                instructions: request.instructions,
                sealKey: request.sealKey,
                requestedMs: Int64((request.requestedAt.timeIntervalSince1970 * 1000).rounded())
            )
        }
        guard pending != run.publishedPrompts else { return }
        run.publishedPrompts = pending
        active[scope] = run
        writePrompts(scope: scope, pending: pending)
    }

    // MARK: - Writes

    private func record(_ turnId: String, sessionId: UUID, scope: String, state: SyncHostedRunContract.HostRun.State) {
        ledger.runs[turnId] = Ledger.Entry(
            sessionId: sessionId,
            scope: scope,
            state: state,
            updatedMs: SyncHostedRunContract.nowMs()
        )
        LedgerStore.save(ledger)
    }

    private func pruneLedger() {
        let before = ledger
        ledger.prune(nowMs: SyncHostedRunContract.nowMs())
        if ledger != before { LedgerStore.save(ledger) }
    }

    private func writeHostRun(scope: String, turnId: String, state: SyncHostedRunContract.HostRun.State) {
        let record = SyncHostedRunContract.HostRun(turn: turnId, state: state, updatedMs: SyncHostedRunContract.nowMs())
        write(scope: scope, namespace: SyncHostedRunContract.hostRunNamespace, record)
    }

    private func writeApprovals(scope: String, pending: [SyncHostedRunContract.PendingApproval]) {
        write(scope: scope, namespace: SyncHostedRunContract.approvalNamespace, SyncHostedRunContract.Approvals(pending: pending))
    }

    private func writePrompts(scope: String, pending: [SyncHostedRunContract.PendingPrompt]) {
        write(scope: scope, namespace: SyncHostedRunContract.promptNamespace, SyncHostedRunContract.Prompts(pending: pending))
    }

    private func write<T: Encodable & Sendable>(scope: String, namespace: String, _ value: T) {
        Task.detached(priority: .userInitiated) {
            do {
                let bytes = try SyncHostedRunContract.encode(value)
                try SyncConversationStore.shared.performWrite { core in
                    try core.setConversationAppData(scope: scope, namespace: namespace, bytes: bytes)
                    core.syncNow()
                }
            } catch {
                Self.log.error("\(namespace, privacy: .public) write failed: \(error.syncLogDetail, privacy: .public)")
            }
        }
    }

    #if DEBUG
        func _ledgerForTesting() -> Ledger { ledger }
        var _isAttachedForTesting: Bool { listSubscription != nil }

        func _resetForTesting() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            listSubscription?.cancel()
            listSubscription = nil
            for watch in watches.values { watch.cancel() }
            watches.removeAll()
            runningFor.removeAll()
            flushTask?.cancel()
            flushTask = nil
            active.removeAll()
            queued.removeAll()
            processing.removeAll()
            ledger = Ledger()
            started = false
            recovered = false
        }
    #endif
}
