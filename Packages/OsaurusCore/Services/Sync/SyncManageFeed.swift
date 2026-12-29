//
//  SyncManageFeed.swift
//  osaurus
//
//  Managing this Mac's agents from an iPhone, through Sync: while an iPhone
//  is in the account, this Mac lists its agents and chat models
//  (`ai.osaurus.manage-state/1`), applies the changes the iPhone asks for
//  (`ai.osaurus.manage-request/1`) through the same calls the Mac's own
//  editor makes (`PhoneAgentEditing`), and says how each went
//  (`ai.osaurus.manage-result/1`).
//

import Combine
import Foundation
import Observation
import OsaurusSync
import os

@MainActor
final class SyncManageFeed {
    static let shared = SyncManageFeed()

    nonisolated private static let log = Logger(subsystem: "ai.osaurus", category: "sync.manage")
    private static let publishDebounce: Duration = .milliseconds(500)

    // MARK: - Ledger

    /// The requests this Mac took on, so each one runs once across launches,
    /// whatever happens to the synced results.
    struct Ledger: Codable, Equatable, Sendable {
        struct Entry: Codable, Equatable, Sendable {
            var startedMs: Int64
            /// Nil while the request runs, and forever if this Mac stopped
            /// before it finished.
            var result: SyncDeviceFeedContract.ManageResult?
        }

        /// Request id → entry.
        var requests: [String: Entry] = [:]

        /// Longer than a request lives, so an expired request is never
        /// mistaken for a new one.
        static let retentionMs: Int64 = 2 * SyncDeviceFeedContract.requestTTLMs

        mutating func prune(nowMs: Int64) {
            requests = requests.filter { nowMs - $0.value.startedMs < Self.retentionMs }
        }
    }

    enum LedgerStore {
        static var url: URL { OsaurusPaths.syncLocalState().appendingPathComponent("manage-requests.json") }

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
                SyncManageFeed.log.error("ledger save failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private var started = false
    private var observers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []
    private var listSubscription: OsaurusSync.Subscription?
    private var publishTask: Task<Void, Never>?
    private var applying = false
    private var reapply = false
    private var ledger: Ledger?

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        AgentManager.shared.$agents
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        ModelPickerItemCache.shared.$items
            .map { $0.map(\.id) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        SyncPhoneDevices.shared.$hasFeedReader
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        WorkspaceRosterStore.shared.$rosters
            .map { $0.map { roster in [roster.id, roster.workspace.name] + roster.agents.map(\.agentAddress) } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        ProjectManager.shared.$projects
            .map { $0.map { [$0.id.uuidString, $0.name] } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        WorkspacesService.shared.$workspaces
            .map { $0.map { [$0.id, $0.name] } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        // The Default agent's, the Architect's and the Configurator's models live on their own
        // configuration stores, not in `agents`: a model picked for them (in a chat, in
        // Settings) changed nothing the feed watched, and the iPhone kept the old one. Their
        // saves post these. `publish` writes only a changed state, so extra triggers are cheap.
        NotificationCenter.default.publisher(for: .agentUpdated)
            .merge(with: NotificationCenter.default.publisher(for: .appConfigurationChanged))
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        // The workflow list and each one's form and setup (`workflow_library`), and its published
        // status (`workflow_details`).
        InstalledWorkflowStore.shared.$workflows.map { _ in () }
            .merge(with: WorkflowRegistryRecordStore.shared.$records.map { _ in () })
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        // The Inbox's arranged calls (`callback_inbox`), and whether their chats' work is still going.
        // The Drafts chip (`workflow_architect`): only what the list shows, so an edit to a draft's steps that
        // changes neither its name, its step count nor its state doesn't rewrite the state.
        WorkflowDraftStore.shared.$drafts.map { _ in () }
            .merge(with: WorkflowDraftStore.shared.$openSaves.map { _ in () })
            // After the change: `@Published` sends before it sets.
            .receive(on: DispatchQueue.main)
            .map { MainActor.assumeIsolated { SyncWorkflowDrafts.managed(WorkflowDraftStore.shared.libraryDrafts) } }
            .removeDuplicates()
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        // Workflows added from a workspace (`agent_abilities`): Abilities → Workflows lists them.
        HostedWorkflowLinkStore.shared.$links.map { _ in () }
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        AgentCallPolicy.shared.$state.map { _ in () }
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        // The Privacy Filter page's switches (`privacy_settings`): the filter's saves, and the encrypted-chat
        // switch, a UserDefaults key the Mac's toggles write directly. Every UserDefaults save in the app posts, so
        // only that one switch is read then, and only its change republishes: reading the whole configuration on
        // each (a file check and a fresh install's defaults, uncached) was work on main for every save.
        // No closure before `receive(on:)`: UserDefaults posts on whichever thread saved, and a closure here is
        // main-actor isolated, so running it there trips the isolation check (crashed on a background save).
        NotificationCenter.default.publisher(for: .privacyFilterConfigurationChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .map { _ in OsaurusRouter.isEncryptedChatEnabled }
            // From the switch as it is now, so the first save that flips it counts.
            .prepend(OsaurusRouter.isEncryptedChatEnabled)
            .removeDuplicates()
            .dropFirst()
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        observeTasks()
        SyncWorkflowRunsFeed.shared.start()
        // Workflow notifications (`workflow_push`): an iPhone that leaves the account gets none.
        NotificationCenter.default.publisher(for: SyncService.devicesDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncWorkflowPush.shared.refresh() } }
            .store(in: &cancellables)
        // Loading or removing a plugin changes the tool list.
        NotificationCenter.default.publisher(for: .toolsListChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncManageFeed.shared.schedulePublish() } }
            .store(in: &cancellables)
        observers += SyncService.shared.observeCore(
            attach: { core in
                let feed = SyncManageFeed.shared
                feed.subscribe(core)
                feed.schedulePublish()
                SyncWorkflowRunsFeed.shared.reset()
                SyncWorkflowPush.shared.refresh()
            },
            detach: { SyncManageFeed.shared.detach() })
    }

    /// Tasks starting and ending change an arranged call's `working`; only republished while one waits.
    private func observeTasks() {
        withObservationTracking {
            _ = TaskStore.shared.live
        } onChange: {
            Task { @MainActor in
                let feed = SyncManageFeed.shared
                if !AgentCallPolicy.shared.state.grants.isEmpty { feed.schedulePublish() }
                feed.observeTasks()
            }
        }
    }

    private func detach() {
        listSubscription?.cancel()
        listSubscription = nil
    }

    private func subscribe(_ core: SyncCore) {
        listSubscription?.cancel()
        let me = core.deviceKey()
        listSubscription = core.subscribeConversations { changes in
            let mine = changes.contains { change in
                guard case .changed(let conversation) = change else { return false }
                return conversation.tag(SyncConversationMapper.TagKey.kind) == SyncDeviceFeedContract.manageKind
                    && conversation.tag(SyncConversationMapper.TagKey.device) == me
            }
            guard mine else { return }
            Task { @MainActor in
                SyncWorkflowPush.shared.refresh()
                SyncAgentCalls.shared.manageChanged()
                await SyncManageFeed.shared.applyRequests()
            }
        }
    }

    // MARK: - State

    /// What the iPhone sees: every user agent, and the Default agent, whose
    /// model is the one thing it can change.
    static func state(
        device: String,
        agents: [Agent],
        models: [ModelPickerItem],
        workspaceAgents: [SyncDeviceFeedContract.WorkspaceAgent] = [],
        filters: HistoryFilters = HistoryFilters(),
        workflows: [SyncDeviceFeedContract.ManagedWorkflow]? = nil,
        pushRegistered: [String] = [],
        call: SyncDeviceFeedContract.CallState? = nil,
        callbacks: [SyncDeviceFeedContract.ArrangedCall]? = nil,
        drafts: [SyncDeviceFeedContract.ManagedDraft]? = nil,
        privacy: SyncDeviceFeedContract.PrivacySettings? = nil,
        routerLink: SyncDeviceFeedContract.RouterLink? = nil
    ) -> SyncDeviceFeedContract.ManageState {
        let manager = AgentManager.shared
        let listed = agents.filter(SyncHostRunner.canHost).map { agent -> SyncDeviceFeedContract.ManagedAgent in
            let isDefault = agent.id == Agent.defaultId
            let description = agent.displayDescription
            return SyncDeviceFeedContract.ManagedAgent(
                id: agent.id.uuidString.lowercased(),
                name: agent.displayName,
                description: description.isEmpty ? nil : description,
                avatar: agent.avatar,
                isDefault: isDefault ? true : nil,
                model: manager.effectiveModel(for: agent.id),
                modelLocked: manager.lockedModel(for: agent.id) == nil ? nil : true,
                settings: PhoneAgentEditing.settings(for: agent),
                abilities: PhoneAgentEditing.abilities(for: agent)
            )
        }
        let chatModels = models.filter(\.isLikelyChatCapable).map {
            SyncDeviceFeedContract.ManagedModel(id: $0.id, name: $0.displayName, provider: $0.source.displayName)
        }
        return SyncDeviceFeedContract.ManageState(
            device: device,
            agents: listed,
            models: chatModels,
            workspaceAgents: workspaceAgents,
            projects: filters.projects,
            plugins: filters.plugins,
            workspaces: filters.workspaces,
            workflows: workflows,
            pushRegistered: pushRegistered.isEmpty ? nil : pushRegistered,
            call: call,
            callbacks: callbacks,
            architect: manager.agent(for: Agent.architectId).map { agent in
                SyncDeviceFeedContract.ManagedAgent(
                    id: agent.id.uuidString.lowercased(),
                    name: agent.displayName,
                    description: nil,
                    avatar: agent.avatar,
                    isDefault: nil,
                    model: manager.effectiveModel(for: agent.id),
                    settings: nil
                )
            },
            drafts: drafts,
            privacy: privacy,
            routerLink: routerLink,
            teammateWorkflows: HostedWorkflowLinkStore.shared.links.map {
                SyncDeviceFeedContract.TeammateWorkflow(
                    id: $0.id.uuidString.lowercased(), name: $0.name, host: $0.hostLabel)
            },
            updatedMs: SyncHostedRunContract.nowMs()
        )
    }

    struct HistoryFilters: Equatable, Sendable {
        var projects: [SyncDeviceFeedContract.HistoryFilter] = []
        var plugins: [SyncDeviceFeedContract.HistoryFilter] = []
        var workspaces: [SyncDeviceFeedContract.HistoryFilter] = []
    }

    /// The chat history's filters, as `GET /projects` and the manage state
    /// list them.
    static func historyFilters() -> HistoryFilters {
        typealias Filter = SyncDeviceFeedContract.HistoryFilter
        return HistoryFilters(
            projects: ProjectManager.shared.projects.map { Filter(id: $0.id.uuidString, name: $0.name) },
            plugins: PluginManager.shared.plugins
                .map { loaded in
                    Filter(
                        id: loaded.plugin.manifest.plugin_id,
                        name: loaded.plugin.manifest.name ?? loaded.plugin.manifest.plugin_id)
                }
                .sorted { $0.name.caseInsensitiveCompare($1.name) == .orderedAscending },
            workspaces: WorkspacesService.shared.workspaces.map { Filter(id: $0.id, name: $0.name) }
        )
    }

    /// Teammates' agents shared into the user's workspaces, which this Mac
    /// runs for the iPhone (it has no wallet of its own to call them). The
    /// user's own agents are listed as agents already.
    static func workspaceAgents(
        rosters: [WorkspaceRosterStore.WorkspaceRoster],
        localAddresses: Set<String>
    ) -> [SyncDeviceFeedContract.WorkspaceAgent] {
        rosters.flatMap { roster in
            roster.agents.compactMap { agent -> SyncDeviceFeedContract.WorkspaceAgent? in
                let address = agent.agentAddress.lowercased()
                guard !localAddresses.contains(address) else { return nil }
                let name = agent.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return SyncDeviceFeedContract.WorkspaceAgent(
                    workspaceId: roster.workspace.id,
                    workspaceName: roster.workspace.name,
                    address: address,
                    name: name.isEmpty ? address : name,
                    ownerName: agent.owner?.displayName ?? agent.owner?.osaurusId.map { "@\($0)" }
                )
            }
        }
    }

    func schedulePublish() {
        SyncManageDetail.shared.schedulePublish()
        publishTask?.cancel()
        publishTask = Task { @MainActor in
            try? await Task.sleep(for: Self.publishDebounce)
            guard !Task.isCancelled else { return }
            publishNow()
        }
    }

    func publishNow() {
        guard let core = SyncService.shared.core else { return }
        let hasReader = SyncPhoneDevices.shared.hasFeedReader
        let agents = AgentManager.shared.agents
        let state = Self.state(
            device: core.deviceKey(),
            agents: agents,
            models: ModelPickerItemCache.shared.items,
            workspaceAgents: Self.workspaceAgents(
                rosters: WorkspaceRosterStore.shared.rosters,
                localAddresses: Set(agents.compactMap { $0.agentAddress?.lowercased() })
            ),
            filters: Self.historyFilters(),
            // The workflow library is its own message now (`manage_workflows`, `SyncManageDetail`).
            pushRegistered: SyncWorkflowPush.shared.registeredDevices,
            call: SyncAgentCalls.shared.state,
            callbacks: SyncAgentCalls.arrangedCalls(
                waiting: AgentCallPolicy.shared.waiting,
                history: AgentCallPolicy.shared.history,
                workingSessions: SyncAgentCalls.workingSessions()
            ),
            drafts: SyncWorkflowDrafts.managed(WorkflowDraftStore.shared.libraryDrafts),
            privacy: SyncPrivacySettings.current(),
            routerLink: SyncRouterLink.shared.published
        )
        Task.detached(priority: .utility) {
            do {
                try SyncConversationStore.shared.performWrite { core in
                    try Self.publish(state, core: core, createIfMissing: hasReader)
                }
            } catch SyncConversationStoreError.notOpen {
            } catch {
                Self.log.error("publish failed: \(error.syncLogDetail, privacy: .public)")
            }
        }
    }

    /// Writes the state when it changed. Without an iPhone in the account
    /// nothing is created.
    nonisolated static func publish(
        _ state: SyncDeviceFeedContract.ManageState,
        core: SyncCore,
        createIfMissing: Bool
    ) throws {
        let me = core.deviceKey()
        let existing = try SyncDeviceFeedContract.conversation(
            kind: SyncDeviceFeedContract.manageKind,
            device: me,
            core: core
        )
        // Compared as it would be written: a state trimmed to fit still matches what was written.
        let (state, bytes) = try fitted(state)
        if let existing,
            var current = SyncHostedRunContract.read(
                SyncDeviceFeedContract.ManageState.self,
                SyncDeviceFeedContract.manageStateNamespace,
                from: existing
            )
        {
            current.updatedMs = state.updatedMs
            if current == state { return }
        }
        guard existing != nil || createIfMissing else { return }
        let scope =
            try existing?.scope
            ?? SyncDeviceFeedContract.ensureConversation(
                kind: SyncDeviceFeedContract.manageKind,
                title: String(localized: "Agents to Manage on \(SyncService.deviceName)", bundle: .module),
                core: core
            )
        try core.setConversationAppData(
            scope: scope,
            namespace: SyncDeviceFeedContract.manageStateNamespace,
            bytes: bytes
        )
        core.syncNow()
    }

    /// The manage state as written: at most this, under the core's 64 KiB a conversation value
    /// (past it every publish fails, and the phone gets no manage update at all).
    nonisolated static let stateLimit = 56 * 1024

    /// `state` encoded under `stateLimit`. Past it, in turn, the lists the phone has elsewhere or
    /// can do without go: the workflow library (its own message), the chat models (the models
    /// message), the teammates' agents, then the history filters. The agents, the call and the
    /// registrations stay; a state still too large is an error, logged, rather than a value the
    /// core refuses.
    nonisolated static func fitted(
        _ state: SyncDeviceFeedContract.ManageState
    ) throws -> (SyncDeviceFeedContract.ManageState, Data) {
        var state = state
        let trims: [(String, (inout SyncDeviceFeedContract.ManageState) -> Void)] = [
            ("workflows", { $0.workflows = nil }),
            ("ended callbacks", { $0.callbacks = $0.callbacks?.filter { ["waiting", "ringing"].contains($0.state) } }),
            ("models", { $0.models = [] }),
            ("workspace agents", { $0.workspaceAgents = [] }),
            (
                "history filters",
                { state in
                    state.projects = []
                    state.plugins = []
                    state.workspaces = []
                }
            ),
        ]
        var bytes = try SyncHostedRunContract.encode(state)
        for (name, trim) in trims where bytes.count > stateLimit {
            trim(&state)
            bytes = try SyncHostedRunContract.encode(state)
            log.error(
                "manage state over \(stateLimit, privacy: .public) bytes: written without \(name, privacy: .public)")
        }
        guard bytes.count <= stateLimit else { throw StateTooLarge(bytes: bytes.count) }
        return (state, bytes)
    }

    struct StateTooLarge: Error {
        let bytes: Int
    }

    // MARK: - Requests

    func applyRequests() async {
        guard !applying else {
            reapply = true
            return
        }
        applying = true
        defer { applying = false }
        repeat {
            reapply = false
            await applyOnce()
        } while reapply
    }

    /// One requester's list, in its iPhone's own namespace.
    struct RequestSource: Equatable, Sendable {
        var device: String
        var requests: [SyncDeviceFeedContract.ManageRequest]
        var results: [String: SyncDeviceFeedContract.ManageResult]
        /// A current device of this user that's off this Mac's list: its requests are answered, not run.
        var declined = false

        /// Ledger keys for this source, so two iPhones' `r1` never collide.
        var keyPrefix: String { "\(device)/" }

        var resultNamespace: String { SyncDeviceFeedContract.manageResultNamespace(device: device) }
    }

    /// The lists this Mac takes requests from: each signed by the device its namespace names, a current device on
    /// this Mac's list (`SyncControlList`). A request may change settings, start work or touch files, so an unsigned
    /// list names no device to check and never counts. A signed list from a current device off the list comes back
    /// `declined`, so that device is told why nothing happens.
    nonisolated static func sources(
        in conversation: Conversation,
        me: String,
        devices: [Device],
        allowed: SyncControlList
    ) -> [RequestSource] {
        let lists = SyncDeviceFeedContract.perDevice(
            SyncDeviceFeedContract.ManageRequests.self,
            prefix: SyncDeviceFeedContract.manageRequestNamespacePrefix,
            in: conversation,
            writtenByThatDevice: true,
            signedOnly: true
        )
        return lists.sorted(by: { $0.key < $1.key }).compactMap { device, list in
            let declined = !SyncHostRunner.mayControl(device, me: me, devices: devices, allowed: allowed)
            guard !declined || SyncHostRunner.isOwnDevice(device, me: me, devices: devices) else { return nil }
            let results =
                SyncHostedRunContract.read(
                    SyncDeviceFeedContract.ManageResults.self,
                    SyncDeviceFeedContract.manageResultNamespace(device: device),
                    from: conversation
                )?.results ?? [:]
            return RequestSource(device: device, requests: list.requests, results: results, declined: declined)
        }
    }

    /// A declined source's answers: each of its requests refused, keeping any answer already written, so a request
    /// refused once stays refused after the device is let in.
    nonisolated static func declinedResults(
        _ source: RequestSource,
        nowMs: Int64
    ) -> [String: SyncDeviceFeedContract.ManageResult] {
        Dictionary(
            source.requests.map { request in
                let refusal = SyncDeviceFeedContract.ManageResult(
                    ok: false,
                    error: SyncHostedRunContract.declinedStopReason,
                    message: SyncHostRunner.notOnListText,
                    doneMs: nowMs
                )
                return (request.id, source.results[request.id] ?? refusal)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    private func applyOnce() async {
        guard let core = SyncService.shared.core else { return }
        let devices = SyncService.shared.devices
        let names = SyncDeviceFeedContract.deviceNames(devices)
        let allowed = SyncControlStore.current(seedingFrom: devices)
        let sources = await Task.detached(priority: .userInitiated) { () -> [RequestSource]? in
            guard
                let conversation = try? SyncDeviceFeedContract.conversation(
                    kind: SyncDeviceFeedContract.manageKind,
                    device: core.deviceKey(),
                    core: core
                )
            else { return nil }
            return Self.sources(in: conversation, me: core.deviceKey(), devices: devices, allowed: allowed)
        }.value
        guard let sources else { return }
        var ledger = self.ledger ?? LedgerStore.load()
        var applied = 0
        for source in sources {
            let deviceLabel = names[source.device] ?? L("Your iPhone")
            let outcome = await Self.apply(
                source: source,
                ledger: &ledger,
                nowMs: SyncHostedRunContract.nowMs(),
                save: LedgerStore.save,
                perform: { request in
                    let started = Date()
                    let result = await Self.perform(request, device: source.device)
                    Self.record(request, result: result, deviceLabel: deviceLabel, started: started)
                    // Which request took how long, and how long it waited since the phone sent it (its clock):
                    // the phone gives up after 30 s, and the requests here run one after another, so a slow one
                    // makes every one behind it late ("Couldn't set the agent's model", timedOut).
                    let tookMs = Int64(Date().timeIntervalSince(started) * 1000)
                    let waitedMs = SyncHostedRunContract.nowMs() - tookMs - request.requestedMs
                    ArchitectParityLog.write(
                        "manage",
                        [
                            ("op", request.op.rawValue), ("ok", result.ok), ("error", result.error),
                            ("waitedMs", waitedMs), ("tookMs", tookMs), ("device", source.device),
                        ])
                    return result
                }
            )
            applied += outcome.applied
            // Fitted to the core's app data cap: one over it failed to write, so it was retried on every
            // change, forever. The same results always fit the same way, so a fitted record that
            // is already written isn't written again.
            let snapshot = SyncDeviceFeedContract.ManageResults(results: outcome.results).fitted()
            guard snapshot.results != source.results else { continue }
            let namespace = source.resultNamespace
            await Task.detached(priority: .userInitiated) {
                do {
                    try SyncConversationStore.shared.performWrite { core in
                        guard
                            let conversation = try SyncDeviceFeedContract.conversation(
                                kind: SyncDeviceFeedContract.manageKind,
                                device: core.deviceKey(),
                                core: core
                            )
                        else { return }
                        try core.setConversationAppData(
                            scope: conversation.scope,
                            namespace: namespace,
                            bytes: try SyncHostedRunContract.encode(snapshot)
                        )
                        core.syncNow()
                    }
                    // When the answers above were handed to sync: a batch's answers all go together, after its
                    // last request.
                    ArchitectParityLog.write("manage-answered", [("results", snapshot.results.count)])
                } catch {
                    Self.log.error("results write failed: \(error.syncLogDetail, privacy: .public)")
                }
            }.value
        }
        self.ledger = ledger
        if applied > 0 { publishNow() }
    }

    /// `apply(requests:…)` for one source, its ledger keys prefixed with
    /// the requesting device. Results come back under the iPhone's own ids. A declined source runs nothing.
    static func apply(
        source: RequestSource,
        ledger: inout Ledger,
        nowMs: Int64,
        save: (Ledger) -> Void,
        perform: (SyncDeviceFeedContract.ManageRequest) async -> SyncDeviceFeedContract.ManageResult
    ) async -> (results: [String: SyncDeviceFeedContract.ManageResult], applied: Int) {
        if source.declined { return (declinedResults(source, nowMs: nowMs), 0) }
        let prefix = source.keyPrefix
        let keyed = source.requests.map { request -> SyncDeviceFeedContract.ManageRequest in
            var copy = request
            copy.id = prefix + request.id
            return copy
        }
        let synced = Dictionary(uniqueKeysWithValues: source.results.map { (prefix + $0.key, $0.value) })
        let outcome = await apply(
            requests: keyed,
            synced: synced,
            ledger: &ledger,
            nowMs: nowMs,
            save: save,
            perform: { request in
                var original = request
                original.id = String(request.id.dropFirst(prefix.count))
                return await perform(original)
            }
        )
        let results = Dictionary(
            uniqueKeysWithValues: outcome.results.map { (String($0.key.dropFirst(prefix.count)), $0.value) })
        return (results, outcome.applied)
    }

    /// Runs the listed requests this Mac hasn't taken on, recording each in
    /// the ledger before it runs, and returns the results the iPhone should
    /// see: one for every listed request this Mac has answered.
    static func apply(
        requests: [SyncDeviceFeedContract.ManageRequest],
        synced: [String: SyncDeviceFeedContract.ManageResult],
        ledger: inout Ledger,
        nowMs: Int64,
        save: (Ledger) -> Void,
        perform: (SyncDeviceFeedContract.ManageRequest) async -> SyncDeviceFeedContract.ManageResult
    ) async -> (results: [String: SyncDeviceFeedContract.ManageResult], applied: Int) {
        let before = ledger
        ledger.prune(nowMs: nowMs)
        let todo = requests.filter {
            ledger.requests[$0.id] == nil && synced[$0.id] == nil
                && nowMs - $0.requestedMs < SyncDeviceFeedContract.requestTTLMs
        }
        if todo.isEmpty, ledger != before { save(ledger) }
        for request in todo {
            ledger.requests[request.id] = Ledger.Entry(startedMs: nowMs)
            save(ledger)
            ledger.requests[request.id]?.result = await perform(request)
            save(ledger)
        }
        var results: [String: SyncDeviceFeedContract.ManageResult] = [:]
        for request in requests {
            if let entry = ledger.requests[request.id] {
                results[request.id] = entry.result ?? interrupted(startedMs: entry.startedMs)
            } else if let result = synced[request.id] {
                results[request.id] = result
            }
        }
        return (results, todo.count)
    }

    /// One Insights row per applied request, as the phone's HTTP edits were
    /// logged: who asked, which agent, and how it went. No field values.
    static func record(
        _ request: SyncDeviceFeedContract.ManageRequest,
        result: SyncDeviceFeedContract.ManageResult,
        deviceLabel: String,
        started: Date
    ) {
        let agentId = result.agentId.flatMap(UUID.init(uuidString:)) ?? request.agentId.flatMap(UUID.init(uuidString:))
        var details = ["op": request.op.rawValue, "request_id": request.id]
        if let error = result.error { details["error"] = error }
        InsightsService.logEgress(
            category: .inboundAPI,
            source: .chatUI,
            method: "SYNC",
            path: "/manage/\(request.op.rawValue)",
            statusCode: result.ok ? 200 : 400,
            durationMs: Date().timeIntervalSince(started) * 1000,
            egress: EgressInfo(details: details),
            locality: .local,
            errorMessage: result.ok ? nil : result.message,
            attribution: InsightsService.ActivityAttribution(
                agentId: agentId,
                agentName: agentId.flatMap { AgentManager.shared.agent(for: $0)?.displayName },
                participant: .ownerDevice(deviceLabel)
            )
        )
    }

    /// A request this Mac started but didn't see finish. It isn't run again,
    /// because it may have taken effect.
    static func interrupted(startedMs: Int64) -> SyncDeviceFeedContract.ManageResult {
        .init(
            ok: false,
            error: "interrupted",
            message: "This Mac stopped before it could confirm this change. Check the agent list before trying again.",
            doneMs: startedMs
        )
    }

    /// Applies one request as the Mac's own editor would. `device`: the device that signed it.
    static func perform(
        _ request: SyncDeviceFeedContract.ManageRequest,
        device: String? = nil
    ) async -> SyncDeviceFeedContract.ManageResult {
        func done(agentId: UUID? = nil) -> SyncDeviceFeedContract.ManageResult {
            .init(ok: true, agentId: agentId?.uuidString.lowercased(), doneMs: SyncHostedRunContract.nowMs())
        }
        func failed(_ code: String, _ message: String) -> SyncDeviceFeedContract.ManageResult {
            .init(ok: false, error: code, message: message, doneMs: SyncHostedRunContract.nowMs())
        }
        func failed(_ error: Error) -> SyncDeviceFeedContract.ManageResult {
            if let edit = error as? PhoneAgentEditing.EditError {
                let reply = edit.reply
                return failed(reply.code, reply.message)
            }
            return failed("failed", error.localizedDescription)
        }

        if let problem = oversized(request) { return failed("bad_request", problem) }

        switch request.op {
        case .unsupported:
            return failed("unsupported_op", "This Mac's Osaurus doesn't know that change yet. Update Osaurus on this Mac.")
        case .setFavorite:
            guard let key = request.key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty,
                let favorite = request.favorite
            else { return failed("bad_request", "Expected key and favorite") }
            let store = FavoriteModelsStore.shared
            if favorite { store.add(key) } else { store.remove(key) }
            SyncManageDetail.shared.schedulePublish()
            return answered(["favorites": store.favoriteKeys])
        case .getModelOptions, .setModelOption:
            guard let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty else {
                return failed("bad_request", "Expected model")
            }
            var write: (option: String, value: ModelOptionValue?)?
            if request.op == .setModelOption {
                guard let option = request.option, !option.isEmpty else {
                    return failed("bad_request", "Expected option")
                }
                let value: ModelOptionValue?
                switch request.value {
                case .bool(let flag)?: value = .bool(flag)
                case .string(let text)?: value = .string(text)
                case nil, .null?: value = nil
                default: return failed("invalid_value", "value must be a segment id or a bool")
                }
                guard value != nil || request.clearValue == true || request.value == .null else {
                    return failed("bad_request", "Expected value, or clearValue to reset")
                }
                write = (option, value)
            }
            do {
                return answered(try await ModelOptionsSnapshot.answer(model: model, write: write))
            } catch ModelOptionsSnapshot.ApplyError.unknownOption {
                return failed("unknown_option", "This model has no such option.")
            } catch {
                return failed("invalid_value", "That value isn't one this option takes.")
            }
        case .contextUsage:
            return await contextUsage(request)
        case .workflowOutput:
            let payload: SyncWorkflowOutput.Payload
            switch SyncWorkflowOutput.payload(runId: request.runId, partial: request.partial == true) {
            case .success(let found): payload = found
            case .failure(.notFound): return failed("run_not_found", "That run isn't on this Mac any more.")
            case .failure(.running): return failed("running", "The run hasn't finished yet.")
            }
            let written = await Task.detached(priority: .userInitiated) { () -> Bool in
                defer {
                    // JSON staged for blobs; the files themselves stay where the run left them.
                    for blob in payload.blobs where SyncWorkflowOutput.isStaged(blob.path) {
                        try? FileManager.default.removeItem(atPath: blob.path)
                    }
                }
                do {
                    try SyncConversationStore.shared.performWrite { core in
                        try SyncWorkflowOutput.write(payload, core: core)
                    }
                    return true
                } catch {
                    return false
                }
            }.value
            guard written else { return failed("failed", "The run's output couldn't be sent.") }
            return answered(["runId": payload.runId])
        case .workflowPublishForm:
            switch SyncWorkflowPublish.form(workflowId: request.workflowId) {
            case .success(let form): return answered(form)
            case .failure(let failure): return publishFailure(failure)
            }
        case .publishWorkflow:
            switch await SyncWorkflowPublish.publish(
                workflowId: request.workflowId, visibility: request.visibility, name: request.name,
                summary: request.description, topics: request.topics, version: request.version,
                examples: request.exampleRunIds,
                sealId: request.sealId, sealed: request.sealed)
            {
            case .success(let outcome): return answered(outcome)
            case .failure(let failure): return publishFailure(failure)
            }
        case .setWorkflowVisibility:
            switch await SyncWorkflowPublish.setVisibility(
                workflowId: request.workflowId, visibility: request.visibility, sealId: request.sealId,
                sealed: request.sealed)
            {
            case .success(let outcome): return answered(outcome)
            case .failure(let failure): return publishFailure(failure)
            }
        case .editWorkflowListing:
            switch await SyncWorkflowPublish.editListing(
                workflowId: request.workflowId, name: request.name, summary: request.description,
                topics: request.topics, examples: request.exampleRunIds)
            {
            case .success(let outcome): return answered(outcome)
            case .failure(let failure): return publishFailure(failure)
            }
        case .unpublishWorkflow:
            switch await SyncWorkflowPublish.unpublish(workflowId: request.workflowId) {
            case .success: return answered(["workflowId": request.workflowId ?? ""])
            case .failure(let failure): return publishFailure(failure)
            }
        case .setPrivacy:
            let change = SyncPrivacySettings.Change(
                enabled: request.privacyEnabled,
                skipCodeBlocks: request.skipCodeBlocks,
                encryptedChat: request.encryptedChat
            )
            guard !change.isEmpty else {
                return failed("bad_request", "Expected privacyEnabled, skipCodeBlocks or encryptedChat")
            }
            switch SyncPrivacySettings.request(change, device: device, deviceName: Self.deviceName(device)) {
            case .applied(let settings):
                return answered(settings)
            case .confirmOnMac:
                return failed(
                    "confirm_on_mac",
                    "Your Desktop is asking whether to allow this. Confirm it on your Desktop to finish; the switch "
                        + "here changes once it's done."
                )
            case .refused:
                return failed(
                    "admin_required",
                    "Only an Admin device can turn privacy protections off. This device is a Member of your "
                        + "account; change it on your Desktop instead."
                )
            }
        case .forgetRedactions:
            await SyncPrivacySettings.forgetRedactions()
            return done()
        case .cancelWorkflowRun:
            guard let runID = request.runId.flatMap(UUID.init(uuidString:)) else {
                return failed("bad_request", "Expected runId")
            }
            switch WorkflowLocalAPI.cancel(runID: runID) {
            case .cancelled: return answered(["runId": runID.uuidString.lowercased()])
            case .alreadyFinished: return failed("already_finished", "That run already finished.")
            case .notFound: return failed("run_not_found", "That run isn't on this Mac any more.")
            }
        case .cancelCallback:
            guard let id = request.callbackId.flatMap(UUID.init(uuidString:)) else {
                return failed("bad_request", "Expected callbackId")
            }
            switch AgentCallPolicy.shared.cancel(id, nowMs: SyncHostedRunContract.nowMs()) {
            case .cancelled, .ringing: return done()
            case .alreadyEnded: return failed("already_ended", "That call already happened or ended.")
            case .notFound: return failed("not_found", "That call isn't on this Mac any more.")
            }
        case .saveWorkflowDraft:
            switch SyncWorkflowDrafts.save(
                sessionId: request.sessionId, draftId: request.draftId, trigger: request.trigger == true)
            {
            case .success(let saved): return answered(saved)
            case .failure(let failure): return draftFailure(failure)
            }
        case .dismissWorkflowSave:
            switch SyncWorkflowDrafts.dismissSave(sessionId: request.sessionId, draftId: request.draftId) {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .retryWorkflowRun:
            // Retry from Failed Step, as the Mac's run page: the failed step and those after it again, the finished
            // ones kept.
            guard let id = request.runId.flatMap(UUID.init(uuidString:)),
                let run = WorkflowRunStore.shared.run(id: id)
            else { return failed("run_not_found", "That run isn't on this Mac any more.") }
            if let reason = WorkflowRunService.reasonNotToRetry(run) { return failed("cant_retry", reason) }
            guard let newId = WorkflowRunService.shared.retry(runID: id) else {
                return failed("cant_retry", "The run couldn't be started again. Try Run Again instead.")
            }
            return answered(["runId": newId.uuidString.lowercased()])
        case .editWorkflow:
            switch SyncWorkflowDrafts.edit(
                workflowId: request.workflowId, sessionId: request.sessionId, fresh: request.fresh ?? false,
                repairRunId: request.runId)
            {
            case .success(let answer):
                // A draft too large for an answer goes without its extras, else without it: Preview then fills from
                // the chat once it has a conversation.
                let full = answered(answer)
                guard !full.ok else { return full }
                let lean = answered(answer.lean)
                guard !lean.ok else { return lean }
                return answered(
                    SyncWorkflowDrafts.EditAnswer(sessionId: answer.sessionId, draft: nil, brief: answer.brief))
            case .failure(let failure): return draftFailure(failure)
            }
        case .tryWorkflowDraft:
            // Files the phone attached for file fields (`workflow_file_inputs`), saved here before the test starts.
            var paths: [String: String] = [:]
            if let files = request.files, !files.isEmpty {
                let found = SyncWorkflowDrafts.draft(sessionId: request.sessionId, draftId: request.draftId)
                guard case .success(let draft) = found else {
                    return failed("draft_not_found", "That draft isn't on this Mac any more.")
                }
                let fields = WorkflowFormFields.fields(fromInputSchema: draft.definition.inputSchema)
                switch await SyncWorkflowInputs.attached(files, fields: fields, draftId: draft.id, device: device) {
                case .success(let saved): paths = saved
                case .failure(.invalidInput(let reason)): return failed("invalid_input", reason)
                }
            }
            switch SyncWorkflowDrafts.tryDraft(
                sessionId: request.sessionId, draftId: request.draftId, input: request.input, paths: paths,
                device: device)
            {
            case .success(let runId): return answered(["runId": runId.uuidString.lowercased()])
            case .failure(let failure): return draftFailure(failure)
            }
        case .stopWorkflowDraftTry:
            switch SyncWorkflowDrafts.stopTry(sessionId: request.sessionId, draftId: request.draftId) {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .undoWorkflowDraft:
            switch SyncWorkflowDrafts.undo(sessionId: request.sessionId, draftId: request.draftId) {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .deleteWorkflowDraft:
            switch SyncWorkflowDrafts.delete(draftId: request.draftId) {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .workflowDraftStepForm:
            switch SyncWorkflowDrafts.stepForm(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId, values: request.values)
            {
            case .success(let form): return answered(form)
            case .failure(let failure): return draftFailure(failure)
            }
        case .editWorkflowDraftStep:
            switch SyncWorkflowDrafts.editStep(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId, values: request.values)
            {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .setWorkflowDraftStepModel:
            switch SyncWorkflowDrafts.setStepModel(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId, model: request.model)
            {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .setWorkflowDraftStepBypassed:
            guard let bypassed = request.bypassed else { return failed("bad_request", "Expected bypassed") }
            switch SyncWorkflowDrafts.setStepBypassed(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId, bypassed: bypassed)
            {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .deleteWorkflowDraftStep:
            switch SyncWorkflowDrafts.deleteStep(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId)
            {
            case .success: return done()
            case .failure(let failure): return draftFailure(failure)
            }
        case .testWorkflowDraftFromStep:
            switch SyncWorkflowDrafts.testFromStep(
                sessionId: request.sessionId, draftId: request.draftId, stepId: request.stepId)
            {
            case .success(let runId): return answered(["runId": runId.uuidString.lowercased()])
            case .failure(let failure): return draftFailure(failure)
            }
        // The setup ops: a saved workflow's (`workflowId`), or a draft's test settings (`sessionId`, `draftId`).
        case .workflowDraftSetup:
            switch SyncWorkflowSetup.draftSetup(sessionId: request.sessionId, draftId: request.draftId) {
            case .success(let steps): return answered(["steps": steps])
            case .failure(let failure): return setupFailure(failure)
            }
        case .workflowModelChoices:
            switch SyncWorkflowSetup.modelChoices(
                workflowId: request.workflowId, sessionId: request.sessionId, draftId: request.draftId,
                slot: request.slot)
            {
            case .success(let choices): return answered(choices)
            case .failure(let failure): return setupFailure(failure)
            }
        case .setWorkflowModel:
            switch SyncWorkflowSetup.setModel(
                workflowId: request.workflowId, sessionId: request.sessionId, draftId: request.draftId,
                slot: request.slot, model: request.model)
            {
            case .success: return done()
            case .failure(let failure): return setupFailure(failure)
            }
        case .setWorkflowFolder:
            switch SyncWorkflowSetup.setFolder(
                workflowId: request.workflowId, sessionId: request.sessionId, draftId: request.draftId,
                key: request.key, path: request.path, device: device)
            {
            case .success: return done()
            case .failure(let failure): return setupFailure(failure)
            }
        case .workflowSecretSealKey:
            switch SyncWorkflowSetup.secretSealKey(
                workflowId: request.workflowId, sessionId: request.sessionId, draftId: request.draftId,
                key: request.key)
            {
            case .success(let seal): return answered(seal)
            case .failure(let failure): return setupFailure(failure)
            }
        case .setWorkflowSecret:
            switch await SyncWorkflowSetup.setSecret(
                workflowId: request.workflowId, sessionId: request.sessionId, draftId: request.draftId,
                key: request.key, sealId: request.sealId, sealed: request.sealed)
            {
            case .success: return done()
            case .failure(let failure): return setupFailure(failure)
            }
        case .listMacFolder:
            // Off the main actor: a protected folder's first read waits on the system's prompt (`SyncMacFolders`).
            let mayPrompt = SyncRequester.resolve(device)?.isTrusted == true
            switch await SyncMacFolders.list(
                path: request.path,
                offset: request.offset ?? 0,
                device: device,
                mayPrompt: mayPrompt
            )
            {
            case .success(let listing):
                // To lay beside a refused start (`start-refused`): which folder was listed, to which device. Debug
                // only, as the log is: its fields cost a disk check and a string per listing.
                #if DEBUG
                    let access = listing.entries.map { "\($0.name)=\($0.access ?? "open")" }
                    ArchitectParityLog.write(
                        "folder-listed",
                        [
                            ("path", listing.path ?? "places"), ("entries", listing.entries.count),
                            ("offset", request.offset ?? 0), ("total", listing.total), ("device", device),
                            ("access", access.joined(separator: ",")),
                            ("fullDisk", listing.path == nil ? SyncMacFolders.hasFullDiskAccess() : nil),
                        ])
                #endif
                return answered(listing)
            case .failure(.notAllowed): return failed("not_allowed", "That folder can't be opened from your phone.")
            case .failure(.notFound): return failed("folder_not_found", "That folder isn't on this Mac any more.")
            case .failure(.notPermitted(let place)):
                ArchitectParityLog.write("folder-refused", [("place", place), ("device", device)])
                // Files & Folders only holds Desktop, Documents and Downloads: any other refusal is the folder's own
                // permissions, which no switch there changes.
                guard SyncMacFolders.protectedPlaces.contains(place) else {
                    return failed(
                        "not_permitted",
                        "Osaurus can't open this folder. Check who may read it in its Get Info window on your Desktop.")
                }
                return failed(
                    "not_permitted",
                    "Osaurus isn't allowed to open your \(place) folder. Turn on \(place) Folder for Osaurus in System "
                        + "Settings, Privacy & Security, Files & Folders.")
            case .failure(.waitingForPermission(let place)):
                ArchitectParityLog.write("folder-waiting", [("place", place), ("device", device)])
                // On the Mac too: the person may be holding the phone, the prompt behind them. Once a while, as the
                // phone asks again every few seconds.
                if SyncMacFolders.shouldAnnounce(place) {
                    ToastManager.shared.info(
                        L("Your iPhone wants to open \(place)"),
                        message: L("Click Allow in the macOS prompt so Osaurus can list it."))
                }
                return failed(
                    "waiting_for_permission",
                    "Your Desktop is asking whether Osaurus may open \(place). Click Allow on your Desktop.")
            case .failure(.stillReading(let name)):
                return failed("still_reading", "\(name) is still being read on your Desktop.")
            case .failure(.needsConfirmation(let place)):
                // A Member device: the person at the Mac allows the system's prompt first. Answered as a wait, which
                // the phone already asks again on, until it's allowed and the read begins.
                if Self.declinedToOpen(place, device: device) {
                    return failed(
                        "not_permitted",
                        "Your Desktop didn't let this device open \(place). Try again in a few minutes, or open it "
                            + "from an Admin device."
                    )
                }
                Self.askToOpen(place, device: device)
                return failed(
                    "waiting_for_permission",
                    "Your Desktop is asking whether this device may open \(place). Click Allow on your Desktop."
                )
            }
        case .workflowFile:
            let source: SyncWorkflowFile.Source
            switch SyncWorkflowFile.source(runId: request.runId, fileId: request.fileId) {
            case .success(let found): source = found
            case .failure: return failed("file_not_found", "That file isn't on this Mac any more.")
            }
            let sent = await Task.detached(priority: .userInitiated) { () -> Result<Void, SyncWorkflowFile.Failure>? in
                // Copied first, outside the core's queue; only the write goes on it.
                let file: URL
                switch SyncWorkflowFile.stage(source) {
                case .success(let staged): file = staged
                case .failure(let failure): return .failure(failure)
                }
                defer { try? FileManager.default.removeItem(at: file) }
                return try? SyncConversationStore.shared.performWrite { core in
                    try SyncWorkflowFile.send(source, file: file, core: core)
                }
            }.value
            switch sent {
            case .success?: return answered(["runId": source.runId, "fileId": source.fileId])
            case .failure(.notFound)?: return failed("file_not_found", "That file isn't on this Mac any more.")
            case .failure(.tooLarge)?: return failed("too_large", "That file is too large to send.")
            case .failure(.notReady)?, nil: return failed("failed", "The file couldn't be sent. Try again.")
            }
        case .runWorkflow:
            // Checked before any attached file is fetched and saved: a start that would fail costs nothing.
            let attached = Set((request.files ?? [:]).keys)
            switch SyncWorkflowLibrary.precheck(
                workflowId: request.workflowId, attached: attached, values: request.input, device: device)
            {
            case nil: break
            case .notFound: return failed("workflow_not_found", "That workflow isn't on this Mac.")
            case .blocked(let reason):
                return failed("needs_setup", "Finish setting it up on your Mac first. \(reason)")
            case .invalidInput(let reason): return failed("invalid_input", reason)
            }
            var paths: [String: String] = [:]
            if let raw = request.workflowId, let id = UUID(uuidString: raw),
                let workflow = InstalledWorkflowStore.shared.workflow(id: id)
            {
                let fields = WorkflowFormFields.fields(fromInputSchema: workflow.definition.inputSchema)
                switch await SyncWorkflowInputs.paths(
                    workflowId: id, fields: fields, files: request.files, device: device)
                {
                case .success(let made): paths = made
                case .failure(.invalidInput(let reason)): return failed("invalid_input", reason)
                }
            }
            switch SyncWorkflowLibrary.start(
                workflowId: request.workflowId, values: request.input, paths: paths, device: device)
            {
            case .success(let runId):
                return answered(["runId": runId.uuidString.lowercased()])
            case .failure(.notFound):
                return failed("workflow_not_found", "That workflow isn't on this Mac.")
            case .failure(.blocked(let reason)):
                return failed("needs_setup", "Finish setting it up on your Mac first. \(reason)")
            case .failure(.invalidInput(let reason)):
                return failed("invalid_input", reason)
            }
        default:
            break
        }

        if request.op == .createAgent {
            let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { return failed("bad_request", "name must not be empty") }
            let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
            let agent = AgentManager.shared.createFromPhone(
                name: String(name.prefix(80)),
                description: request.description ?? "",
                systemPrompt: request.systemPrompt ?? "",
                defaultModel: (model?.isEmpty ?? true) ? nil : model
            )
            return done(agentId: agent.id)
        }

        guard let raw = request.agentId, let agentId = UUID(uuidString: raw),
            let agent = AgentManager.shared.agent(for: agentId)
        else { return failed("agent_not_found", "That agent isn't on this Mac.") }

        do {
            switch request.op {
            case .createAgent:
                return done()
            case .setModel:
                guard SyncHostRunner.canHost(agent) else { throw PhoneAgentEditing.EditError.notEditable }
                let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
                let chosen = (model?.isEmpty ?? true) ? nil : model
                if agent.isBuiltIn || request.configure == true {
                    AgentManager.shared.updateDefaultModel(for: agentId, model: chosen)
                } else if AgentManager.shared.lockedModel(for: agentId) != nil {
                    // A pick in a chat, from an iPhone that doesn't know the agent has a model set.
                    return failed(
                        "agent_model_locked",
                        "\(agent.name) always uses the model set for it. Change it in the agent's settings on your Mac.")
                } else if let chosen {
                    AgentManager.shared.updateLastUsedModel(for: agentId, model: chosen)
                }
            case .updateAgent:
                if let value = request.temperature, !PhoneAgentEditing.temperatureRange.contains(value) {
                    return failed("bad_request", "temperature must be between 0 and 2")
                }
                if let value = request.maxTokens, !PhoneAgentEditing.maxTokensRange.contains(value) {
                    return failed("bad_request", "maxTokens must be a whole number from 1 to 1,000,000")
                }
                let patch = patch(from: request)
                guard !patch.isEmpty else { return failed("bad_request", "Nothing to change") }
                try await PhoneAgentEditing.apply(patch, to: agentId)
            case .setAgentWorkflow:
                guard let workflowRaw = request.workflowId, let workflowId = UUID(uuidString: workflowRaw),
                    let enabled = request.enabled
                else { return failed("bad_request", "Expected workflowId and enabled") }
                try PhoneAgentEditing.setWorkflow(workflowId, enabled: enabled, for: agentId)
            case .setAgentCalls:
                try PhoneAgentEditing.setCalls(
                    phoneCalls: request.phoneCallsEnabled,
                    callYou: request.callYouEnabled,
                    callsPerDay: request.callsPerDay,
                    for: agentId
                )
            case .setToolPreset:
                guard let preset = request.preset.flatMap(PhoneAgentEditing.ToolPreset.init(rawValue:)) else {
                    return failed("bad_request", "preset must be all, essential or none")
                }
                try PhoneAgentEditing.apply(preset, to: agentId)
            case .deleteAgent:
                guard try await PhoneAgentEditing.delete(agentId) else {
                    return failed("failed", "The agent couldn't be deleted.")
                }
            case .setTool:
                guard let name = request.name, !name.isEmpty else { return failed("bad_request", "Expected name") }
                do {
                    let row = try PhoneAgentEditing.changeTool(
                        name, agentId: agentId, enabled: request.enabled, agentEnabled: request.agentEnabled,
                        policy: request.policy)
                    SyncManageDetail.shared.schedulePublish()
                    return answered(row, agentId: agentId)
                } catch PhoneAgentEditing.ToolChangeError.toolNotFound {
                    return failed("tool_not_found", "That tool isn't on this Mac.")
                } catch PhoneAgentEditing.ToolChangeError.badRequest {
                    return failed("bad_request", "Expected enabled, agentEnabled or policy (auto, ask or deny)")
                } catch PhoneAgentEditing.ToolChangeError.edit(let edit) {
                    return failed(edit)
                }
            case .warm:
                let requested = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard
                    let model = AgentManager.shared.lockedModel(for: agentId)
                        ?? ((requested?.isEmpty ?? true)
                            ? AgentManager.shared.effectiveModel(for: agentId) : requested)
                else { return answered(["loaded": false], agentId: agentId) }
                do {
                    switch try await ModelRuntime.shared.warmForVoiceCall(name: model) {
                    case nil: return answered(["loaded": false], agentId: agentId)
                    case let already?: return answered(["loaded": true, "already": already], agentId: agentId)
                    }
                } catch {
                    return failed("load_failed", "The model couldn't be loaded on this Mac.")
                }
            case .setFavorite, .getModelOptions, .setModelOption, .contextUsage, .runWorkflow, .workflowOutput,
                .workflowFile, .cancelCallback, .saveWorkflowDraft, .dismissWorkflowSave, .editWorkflow,
                .listMacFolder, .deleteWorkflowDraft, .undoWorkflowDraft, .tryWorkflowDraft, .stopWorkflowDraftTry,
                .workflowDraftStepForm, .editWorkflowDraftStep, .setWorkflowDraftStepModel,
                .setWorkflowDraftStepBypassed, .deleteWorkflowDraftStep, .testWorkflowDraftFromStep,
                .workflowModelChoices, .setWorkflowModel, .workflowSecretSealKey, .setWorkflowSecret,
                .retryWorkflowRun, .setWorkflowFolder, .workflowDraftSetup, .cancelWorkflowRun, .workflowPublishForm,
                .publishWorkflow, .setWorkflowVisibility, .editWorkflowListing, .unpublishWorkflow, .setPrivacy,
                .forgetRedactions, .unsupported:
                return done()
            }
            return done(agentId: agentId)
        } catch {
            return failed(error)
        }
    }

    /// The name the Mac shows for `device`, as its Devices list does.
    static func deviceName(_ device: String?) -> String {
        device.flatMap { SyncDeviceFeedContract.deviceNames(SyncService.shared.devices)[$0] } ?? L("Your iPhone")
    }

    /// Folders the person at this Mac didn't let a device open, by `folderKey`, and when: answered refused for a
    /// while instead of asked again, as the phone asks every few seconds while it waits.
    private static var declinedOpens: [String: Date] = [:]
    static let declinedOpenFor: TimeInterval = 10 * 60

    static func folderKey(_ place: String, device: String?) -> String { "folder:\(device ?? ""):\(place)" }

    static func declinedToOpen(_ place: String, device: String?, now: Date = Date()) -> Bool {
        declinedOpens = declinedOpens.filter { now.timeIntervalSince($0.value) < declinedOpenFor }
        return declinedOpens[folderKey(place, device: device)] != nil
    }

    /// Asks the person at this Mac whether `device`, a Member, may open `place`, which raises macOS's prompt.
    /// Once while it's up.
    static func askToOpen(_ place: String, device: String?) {
        let key = folderKey(place, device: device)
        guard !SyncMacConfirmation.isAsking(key) else { return }
        let name = deviceName(device)
        SyncMacConfirmation.ask(
            .init(
                key: key,
                title: L("Let \(name) open your \(place) folder?"),
                message: L(
                    "macOS will then ask whether Osaurus may open \(place). \(name) can list what's in it to pick a file or folder for a workflow."
                ),
                allowTitle: L("Allow"),
                cancelTitle: L("Don't Allow"),
                onAllow: { SyncMacFolders.allowPrompt(place) },
                onDecline: { declinedOpens[key] = Date() }
            )
        )
    }

    static func draftFailure(_ failure: SyncWorkflowDrafts.RequestFailure) -> SyncDeviceFeedContract.ManageResult {
        let now = SyncHostedRunContract.nowMs()
        func failed(_ code: String, _ message: String) -> SyncDeviceFeedContract.ManageResult {
            .init(ok: false, error: code, message: message, doneMs: now)
        }
        switch failure {
        case .badRequest(let message): return failed("bad_request", message)
        case .draftNotFound: return failed("draft_not_found", "That draft isn't on this Mac any more.")
        case .noProposal: return failed("no_proposal", "The Architect hasn't asked to save this version.")
        case .notSaved(let message): return failed("not_saved", message)
        case .workflowNotFound: return failed("workflow_not_found", "That workflow isn't on this Mac.")
        case .chatHasDraft: return failed("chat_has_draft", "This chat is already building another workflow.")
        case .draftBusy: return failed("draft_busy", "The Architect is still working on it. Stop it first.")
        case .alreadyTrying: return failed("already_trying", "It's already being tried.")
        case .invalidInput(let message): return failed("invalid_input", message)
        case .needsSetup(let what): return failed("needs_setup", "Finish setting it up on your Mac first. \(what)")
        case .nothingToUndo: return failed("nothing_to_undo", "There's no change to undo.")
        case .stepNotFound: return failed("step_not_found", "That step isn't in the draft any more.")
        case .runNotFound: return failed("run_not_found", "That run isn't on this Mac any more.")
        case .cantTestFromStep(let why): return failed("cant_test_from_step", why)
        }
    }

    static func publishFailure(_ failure: SyncWorkflowPublish.Failure) -> SyncDeviceFeedContract.ManageResult {
        let now = SyncHostedRunContract.nowMs()
        func failed(_ code: String, _ message: String, data: JSONValue? = nil) -> SyncDeviceFeedContract.ManageResult {
            .init(ok: false, error: code, message: message, data: data, doneMs: now)
        }
        switch failure {
        case .badRequest(let message): return failed("bad_request", message)
        case .workflowNotFound: return failed("workflow_not_found", "That workflow isn't on this Mac.")
        case .notPublished: return failed("not_published", "That workflow isn't published.")
        case .blocked(let why): return failed("blocked", why)
        case .sealExpired: return failed("seal_expired", "That took too long. Try again.")
        case .versionNotNewer(let next):
            // The phone offers to publish as `nextVersion`, as the Mac's sheet does.
            return failed(
                "version_not_newer", "That version is already published. Publish it as version \(next).",
                data: .object(["nextVersion": .number(Double(next))]))
        case .refused(let code, let message): return failed(code, message)
        }
    }

    static func setupFailure(_ failure: SyncWorkflowSetup.Failure) -> SyncDeviceFeedContract.ManageResult {
        let now = SyncHostedRunContract.nowMs()
        func failed(_ code: String, _ message: String) -> SyncDeviceFeedContract.ManageResult {
            .init(ok: false, error: code, message: message, doneMs: now)
        }
        switch failure {
        case .badRequest(let message): return failed("bad_request", message)
        case .workflowNotFound: return failed("workflow_not_found", "That workflow isn't on this Mac.")
        case .draftNotFound: return failed("draft_not_found", "That draft isn't on this Mac any more.")
        case .slotNotFound: return failed("slot_not_found", "That workflow doesn't use that model any more.")
        case .secretNotFound: return failed("secret_not_found", "That workflow doesn't use that key any more.")
        case .signInOnly: return failed("sign_in_only", "Sign in for this one on your Mac.")
        case .sealExpired: return failed("seal_expired", "That took too long. Try again.")
        case .folderNotFound: return failed("folder_not_found", "That workflow doesn't use that folder any more.")
        case .folderNotAllowed: return failed("folder_not_allowed", "That folder can't be chosen from your phone.")
        case .fixedModel: return failed("fixed_model", "This workflow only runs on the model it names.")
        case .notSaved: return failed("not_saved", "The change couldn't be saved on this Mac. Try again.")
        case .modelRefused(let why): return failed("model_refused", why)
        }
    }

    /// A successful read, its answer as `data`.
    static func answered<T: Encodable>(_ value: T, agentId: UUID? = nil) -> SyncDeviceFeedContract.ManageResult {
        let now = SyncHostedRunContract.nowMs()
        guard let bytes = try? JSONEncoder.osaurusCanonical().encode(value),
            bytes.count <= SyncDeviceFeedContract.resultDataLimit,
            let data = try? JSONDecoder().decode(JSONValue.self, from: bytes)
        else {
            return .init(ok: false, error: "too_large", message: "The answer is too large to send.", doneMs: now)
        }
        return .init(ok: true, agentId: agentId?.uuidString.lowercased(), data: data, doneMs: now)
    }

    /// Prices the chat as its next turn would see it and writes it on the
    /// chat (`ai.osaurus.context-usage/1`), answering with it too.
    static func contextUsage(_ request: SyncDeviceFeedContract.ManageRequest) async
        -> SyncDeviceFeedContract.ManageResult
    {
        let now = SyncHostedRunContract.nowMs()
        guard let scope = request.scope, !scope.isEmpty else {
            return .init(ok: false, error: "bad_request", message: "Expected scope", doneMs: now)
        }
        // Off the main thread (KEEP): both lookups wait on the store's queue and the core's lock.
        let requested = request.agentId.flatMap(UUID.init(uuidString:))
        let found = await Task.detached(priority: .userInitiated) { () -> (UUID, UUID?)? in
            let store = SyncConversationStore.shared
            guard let sessionId = store.sessionId(forScope: scope) else { return nil }
            return (sessionId, requested == nil ? store.loadSession(id: sessionId)?.agentId : nil)
        }.value
        guard let (sessionId, stored) = found else {
            return .init(ok: false, error: "chat_not_found", message: "That chat isn't on this Mac.", doneMs: now)
        }
        let agentId = requested ?? stored ?? Agent.defaultId
        guard AgentManager.shared.agent(for: agentId) != nil else {
            return .init(ok: false, error: "agent_not_found", message: "That agent isn't on this Mac.", doneMs: now)
        }
        let model = AgentManager.shared.lockedModel(for: agentId)
            ?? request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let usage = await PhoneContextUsage.compute(
            sessionId: sessionId, agentId: agentId, model: (model?.isEmpty ?? true) ? nil : model)
        SyncContextUsage.write(usage, scope: scope, agentId: agentId, model: (model?.isEmpty ?? true) ? nil : model)
        return answered(usage, agentId: agentId)
    }

    static let nameLimit = 200
    static let descriptionLimit = 2_000
    static let systemPromptLimit = 100_000

    /// Why a request's text is too long to apply, if it is.
    static func oversized(_ request: SyncDeviceFeedContract.ManageRequest) -> String? {
        if (request.name?.count ?? 0) > nameLimit { return "name is longer than \(nameLimit) characters" }
        if (request.description?.count ?? 0) > descriptionLimit {
            return "description is longer than \(descriptionLimit) characters"
        }
        if (request.systemPrompt?.count ?? 0) > systemPromptLimit {
            return "systemPrompt is longer than \(systemPromptLimit) characters"
        }
        return nil
    }

    static func patch(from request: SyncDeviceFeedContract.ManageRequest) -> PhoneAgentEditing.Patch {
        var patch = PhoneAgentEditing.Patch()
        patch.name = request.name
        patch.description = request.description
        patch.systemPrompt = request.systemPrompt
        patch.toolsEnabled = request.toolsEnabled
        patch.memoryEnabled = request.memoryEnabled
        patch.webSearchEnabled = request.webSearchEnabled
        patch.autonomousExecEnabled = request.autonomousExecEnabled
        if request.clearTemperature == true {
            patch.temperature = .clear
        } else if let value = request.temperature, PhoneAgentEditing.temperatureRange.contains(value) {
            patch.temperature = .set(value)
        }
        if request.clearMaxTokens == true {
            patch.maxTokens = .clear
        } else if let value = request.maxTokens, PhoneAgentEditing.maxTokensRange.contains(value) {
            patch.maxTokens = .set(value)
        }
        return patch
    }

    #if DEBUG
        func _resetForTesting() {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers.removeAll()
            cancellables.removeAll()
            detach()
            publishTask?.cancel()
            publishTask = nil
            ledger = nil
            started = false
        }
    #endif
}

extension SyncDeviceFeedContract.ManageResults {
    /// The core refuses one app data value over 64 KiB; a little under, for the encoding's own size.
    static let maxBytes = 60_000

    /// These results, made to fit `maxBytes`: the oldest lose their `data` first (the iPhone has
    /// read them), then the oldest go. Deterministic, so the same results always fit the same way.
    func fitted(maxBytes: Int = Self.maxBytes) -> Self {
        func fits(_ results: [String: SyncDeviceFeedContract.ManageResult]) -> Bool {
            ((try? SyncHostedRunContract.encode(Self(v: v, results: results)))?.count ?? .max) <= maxBytes
        }
        guard !fits(results) else { return self }
        var kept = results
        let oldestFirst = results.sorted { ($0.value.doneMs, $0.key) < ($1.value.doneMs, $1.key) }
            .map(\.key)
        for key in oldestFirst where kept[key]?.data != nil {
            kept[key]?.data = nil
            if fits(kept) { return Self(v: v, results: kept) }
        }
        // Then their messages: a stub of whether it worked still answers the request. Dropped, a request the
        // Mac had done looked unanswered, and an iPhone asking again (a workflow to run, say) had it done twice.
        for key in oldestFirst where kept[key]?.message != nil {
            kept[key]?.message = nil
            if fits(kept) { return Self(v: v, results: kept) }
        }
        for key in oldestFirst {
            kept[key] = nil
            if fits(kept) { break }
        }
        return Self(v: v, results: kept)
    }
}
