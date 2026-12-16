//
//  PromptLab.swift
//  osaurus
//
//  Debug builds only. Raises every prompt, approval, panel and alert the app
//  can show, on demand, through the same queues and views a real run uses,
//  so their layout and routing can be checked without an agent, a model, a
//  paired phone or a long timeout. File ▸ Debug ▸ Prompt Lab drives it.
//
//  Nothing raised here applies an answer: outcomes are reported as a toast
//  and dropped, and the few prompts that would save a choice are kept from
//  saving it.
//

#if DEBUG

    import Combine
    import Foundation

    @MainActor
    public final class PromptLab: ObservableObject {
        public static let shared = PromptLab()

        // MARK: - Settings

        public enum Target: Hashable, Sendable {
            /// The active tab of the last focused window.
            case frontmost
            /// The active tab of every open window, at once.
            case everyWindow
            /// No window holds the chat, like a request from the paired phone
            /// or a run whose chat was closed.
            case noOpenChat
            case tab(windowId: UUID, tabId: UUID)
        }

        public enum Delay: Int, CaseIterable, Identifiable, Sendable {
            case none = 0
            case fiveSeconds = 5
            case tenSeconds = 10

            public var id: Int { rawValue }
            public var title: String { self == .none ? "No Delay" : "After \(rawValue) Seconds" }
        }

        @Published public var target: Target = .frontmost
        @Published public var delay: Delay = .none
        /// Prompts that time out wait 15 seconds instead of their real timeout.
        @Published public var shortTimeouts = false
        /// Off: a raised prompt reaches only the in-app toast, never the
        /// desktop, the paired phone or push.
        @Published public var deliversToPhoneAndDesktop = false

        static let shortTimeout: TimeInterval = 15
        private static let reportTitle = "Prompt Lab"

        // MARK: - Catalog

        public enum Group: String, CaseIterable, Identifiable, Sendable {
            case chatCards, routed, panels, alerts, notices

            public var id: String { rawValue }

            public var title: String {
                switch self {
                case .chatCards: return "Chat Cards"
                case .routed: return "Chat-Routed Dialogs"
                case .panels: return "Floating Panels"
                case .alerts: return "Alerts"
                case .notices: return "Notices"
                }
            }

            public var prompts: [Prompt] { Prompt.allCases.filter { $0.group == self } }
        }

        public enum Prompt: String, CaseIterable, Identifiable, Sendable {
            case clarifyChoices, clarifyText, secret, ownerApproval, ownerQuestion, delegation, workflowSave,
                workflowForm
            case configApproval, importApproval, computerUseConfirm, cloudVisionConsent, privacyReview
            case toolPermission, toolPermissionForTask, systemPermission, mcpForm, mcpLink, providerCredentials
            case alert, destructiveConfirm, localModelBusy, compaction, piiModelDownload
            case phoneSecret, toastSuccess, toastInfo, toastWarning, toastError, toastLoading, toastAction

            public var id: String { rawValue }

            public var group: Group {
                switch self {
                case .clarifyChoices, .clarifyText, .secret, .ownerApproval, .ownerQuestion, .delegation,
                    .workflowSave, .workflowForm:
                    return .chatCards
                case .configApproval, .importApproval, .computerUseConfirm, .cloudVisionConsent, .privacyReview:
                    return .routed
                case .toolPermission, .toolPermissionForTask, .systemPermission, .mcpForm, .mcpLink,
                    .providerCredentials:
                    return .panels
                case .alert, .destructiveConfirm, .localModelBusy, .compaction, .piiModelDownload:
                    return .alerts
                case .phoneSecret, .toastSuccess, .toastInfo, .toastWarning, .toastError, .toastLoading,
                    .toastAction:
                    return .notices
                }
            }

            public var title: String {
                switch self {
                case .clarifyChoices: return "Agent Question (Choices)"
                case .clarifyText: return "Agent Question (Free Text)"
                case .secret: return "Secret Entry"
                case .ownerApproval: return "Owner Approval"
                case .ownerQuestion: return "Owner Question"
                case .delegation: return "Confirm Before Delegating"
                case .workflowSave: return "Add to My Workflows (don't Save)"
                case .workflowForm: return "Workflow Form"
                case .configApproval: return "Review Configuration Changes"
                case .importApproval: return "Install From This Source"
                case .computerUseConfirm: return "Computer Use Confirm"
                case .cloudVisionConsent: return "Cloud Vision Consent"
                case .privacyReview: return "Review Before Sending"
                case .toolPermission: return "Tool Permission"
                case .toolPermissionForTask: return "Tool Permission (Allow for Task)"
                case .systemPermission: return "System Permission"
                case .mcpForm: return "MCP Form"
                case .mcpLink: return "MCP Link"
                case .providerCredentials: return "Provider Credentials (don't Test)"
                case .alert: return "Alert"
                case .destructiveConfirm: return "Destructive Confirm"
                case .localModelBusy: return "Local Model Busy"
                case .compaction: return "Compaction Dialog"
                case .piiModelDownload: return "PII Model Download (Decline only)"
                case .phoneSecret: return "Phone Secret Request (toast only)"
                case .toastSuccess: return "Success Toast"
                case .toastInfo: return "Info Toast"
                case .toastWarning: return "Warning Toast"
                case .toastError: return "Error Toast"
                case .toastLoading: return "Loading Toast"
                case .toastAction: return "Action Toast"
                }
            }

            /// Raised once per app, not once per window, when the target is
            /// every window: the panel or toast isn't tied to a window.
            var isAppWide: Bool { group == .panels || group == .notices }
        }

        // MARK: - Targets

        public struct TargetOption: Identifiable, Hashable, Sendable {
            public let target: Target
            public let title: String
            public var id: Target { target }
        }

        /// One option per open tab, grouped by window, oldest window first.
        public var tabOptions: [(window: String, tabs: [TargetOption])] {
            let manager = ChatWindowManager.shared
            let ordered = manager.windows.values.sorted { $0.createdAt < $1.createdAt }
            return ordered.enumerated().compactMap { index, info in
                guard let state = manager.windowState(id: info.id) else { return nil }
                let tabs = state.tabs.map { tab in
                    TargetOption(
                        target: .tab(windowId: info.id, tabId: tab.id),
                        title: tab.session.title + (tab.id == state.activeTabId ? " (active)" : ""))
                }
                return ("Window \(index + 1)", tabs)
            }
        }

        /// A chat a prompt is raised for, and the window holding it.
        struct Host {
            let windowState: ChatWindowState
            let session: ChatSession
            var windowId: UUID { windowState.windowId }
        }

        private var windowsCancellable: AnyCancellable?
        private var tabCancellables: [AnyCancellable] = []

        private init() {
            windowsCancellable = ChatWindowManager.shared.$windows
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.observeTabs() }
        }

        /// Keeps the menu's tab list current as tabs open, close and switch.
        private func observeTabs() {
            let manager = ChatWindowManager.shared
            tabCancellables = manager.windows.keys.compactMap { manager.windowState(id: $0) }.flatMap { state in
                [
                    state.$tabs.sink { [weak self] _ in self?.objectWillChange.send() },
                    state.$activeTabId.sink { [weak self] _ in self?.objectWillChange.send() },
                ]
            }
            objectWillChange.send()
            if case .tab(let windowId, _) = target, manager.windows[windowId] == nil { target = .frontmost }
        }

        /// The chats `target` points at; empty for `.noOpenChat`.
        func hosts() -> [Host] {
            let manager = ChatWindowManager.shared
            switch target {
            case .frontmost:
                return frontmostHost().map { [$0] } ?? []
            case .everyWindow:
                return manager.windows.values.sorted { $0.createdAt < $1.createdAt }.compactMap {
                    manager.windowState(id: $0.id).map { Host(windowState: $0, session: $0.session) }
                }
            case .noOpenChat:
                return []
            case .tab(let windowId, let tabId):
                guard let state = manager.windowState(id: windowId),
                    let tab = state.tabs.first(where: { $0.id == tabId })
                else {
                    report("That tab is closed; using the frontmost chat.")
                    return frontmostHost().map { [$0] } ?? []
                }
                return [Host(windowState: state, session: tab.session)]
            }
        }

        private func frontmostHost() -> Host? {
            let manager = ChatWindowManager.shared
            let id = manager.lastFocusedWindowId ?? manager.windows.keys.first
            guard let id, let state = manager.windowState(id: id) else { return nil }
            return Host(windowState: state, session: state.session)
        }

        // MARK: - Raising

        private var cleanups: [UUID: @MainActor () -> Void] = [:]

        public func raise(_ prompt: Prompt) {
            let hosts = hosts()
            let delay = delay
            Task { @MainActor in
                if delay != .none { try? await Task.sleep(for: .seconds(delay.rawValue)) }
                if prompt.isAppWide || hosts.isEmpty {
                    await self.raise(prompt, in: hosts.first)
                } else {
                    for host in hosts { await self.raise(prompt, in: host) }
                }
            }
        }

        public func raiseAll(in group: Group) {
            for prompt in group.prompts { raise(prompt) }
        }

        /// Dismisses everything Prompt Lab raised that is still showing.
        public func clearAll() {
            let pending = cleanups.values
            cleanups.removeAll()
            for cleanup in pending { cleanup() }
            report("Cleared \(pending.count) prompt(s).")
        }

        private func raise(_ prompt: Prompt, in host: Host?) async {
            switch prompt.group {
            case .chatCards: raiseChatCard(prompt, in: host)
            case .routed: raiseRouted(prompt, in: host)
            case .panels: raisePanel(prompt, in: host)
            case .alerts: raiseAlert(prompt, in: host)
            case .notices: raiseNotice(prompt, in: host)
            }
        }

        /// Runs `body` in a tracked task bound the way a tool call from
        /// `host`'s chat is, so the prompt it raises belongs to that chat.
        /// With no host the prompt belongs to a chat no window holds.
        private func track(
            _ prompt: Prompt, in host: Host?, _ body: @escaping @MainActor () async -> String
        ) {
            let id = UUID()
            let inAppOnly = !deliversToPhoneAndDesktop
            if let host, host.session.sessionId == nil, prompt.group == .routed {
                report("This chat isn't saved yet, so the prompt goes to the last focused window. Send a message first.")
            }
            let box = host.map { WeakChatSessionBox($0.session) }
            let task = Task { @MainActor in
                let sessionId: String?
                if let host {
                    sessionId = host.session.sessionId?.uuidString
                } else {
                    sessionId = await self.closedChatSessionId()
                }
                let outcome = await AttentionCenter.$debugInAppOnly.withValue(inAppOnly) {
                    await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                        await ChatExecutionContext.$currentChatSessionBox.withValue(box) {
                            await body()
                        }
                    }
                }
                guard self.cleanups.removeValue(forKey: id) != nil else { return }
                self.report("\(prompt.title): \(outcome)")
            }
            cleanups[id] = { task.cancel() }
        }

        /// The newest saved chat no window has open: a paired phone's run
        /// belongs to a chat like this, so Open Chat on its toast reopens it.
        private func closedChatSessionId() async -> String? {
            let open = Set(
                ChatWindowManager.shared.promptRoutingWindows.flatMap { window in
                    window.heldSessionIds.union(window.activeSessionId.map { [$0] } ?? [])
                })
            guard let chat = await ChatSessionStore.loadAllAsync().first(where: { !open.contains($0.id) }) else {
                report("No closed saved chat to own the prompt; it goes to the last focused window.")
                return nil
            }
            report("Owned by “\(chat.title)”, which no window has open.")
            return chat.id.uuidString
        }

        private func track(_ cleanup: @escaping @MainActor () -> Void) -> UUID {
            let id = UUID()
            cleanups[id] = cleanup
            return id
        }

        private func settled(_ id: UUID, _ prompt: Prompt, _ outcome: String) {
            guard cleanups.removeValue(forKey: id) != nil else { return }
            report("\(prompt.title): \(outcome)")
        }

        private func report(_ message: String) {
            print("[PromptLab] \(message)")
            ToastManager.shared.info(Self.reportTitle, message: message, timeout: 4)
        }

        private var timeout: TimeInterval? { shortTimeouts ? Self.shortTimeout : nil }

        // MARK: - Chat cards

        private func raiseChatCard(_ prompt: Prompt, in host: Host?) {
            guard let host else {
                report("\(prompt.title) is a chat card; pick a chat as the target.")
                return
            }
            let queue = host.session.promptQueue
            let expiresAt = timeout.map { Date().addingTimeInterval($0) }
            var cardId: ObjectIdentifier?
            let id = track { [weak queue] in
                if let cardId { queue?.dismiss([cardId]) }
            }
            let done: @MainActor (String) -> Void = { [weak self] outcome in self?.settled(id, prompt, outcome) }

            let item: PromptItem
            switch prompt {
            case .clarifyChoices:
                item = .clarify(
                    ClarifyPromptState(
                        question: "Which calendar should I add the event to?",
                        options: ["Work", "Personal", "Family"], allowMultiple: true, expiresAt: expiresAt,
                        onSubmit: { done("answered \"\($0)\"") }, onCancel: { done("cancelled") }))
            case .clarifyText:
                item = .clarify(
                    ClarifyPromptState(
                        question: "What should the summary focus on?", expiresAt: expiresAt,
                        onSubmit: { done("answered \"\($0)\"") }, onCancel: { done("cancelled") }))
            case .secret:
                item = .secret(
                    SecretPromptState(
                        key: "ACME_API_KEY", description: "Acme API key",
                        instructions: "Find it under Settings → API in your Acme account. Prompt Lab doesn't save it.",
                        agentId: "prompt-lab", completion: { done($0 == nil ? "cancelled" : "submitted (not saved)") }))
            case .ownerApproval:
                item = .ownerApproval(
                    OwnerApprovalPromptState(
                        attentionId: UUID(), caller: Self.teammate, agentName: "Research Agent", toolName: "web_fetch",
                        offersConversationLease: true,
                        expiresAt: Date().addingTimeInterval(timeout ?? 600)))
            case .ownerQuestion:
                item = .clarify(
                    OwnerApprovalService.ownerQuestionCard(
                        id: UUID(), question: "Can I share the Q3 budget numbers with Alice?",
                        agentName: "Research Agent", caller: Self.teammate))
            case .delegation:
                let proposal = DelegationReview.Proposal(
                    workflow: "Research", input: .object(["task": .string("Solar output in 2025")]))
                item = .delegationReview(
                    DelegationReviewPromptState(
                        request: DelegationReview.Request(
                            proposal: proposal, proposedKind: .helper, roster: Self.roster,
                            userRequest: "find solar output"),
                        onAnswer: { done("\($0)") }))
            case .workflowSave:
                item = .workflowSave(
                    WorkflowSavePromptState(
                        draftID: UUID(), name: "Morning Brief", version: 2,
                        changelog: "Adds the weather and moves the calendar first.",
                        updates: "Morning Brief v1"))
            case .workflowForm:
                cleanups.removeValue(forKey: id)
                raiseWorkflowForm(in: host)
                return
            default:
                return
            }
            cardId = item.id
            queue.enqueue(item)
        }

        /// Workflow forms are mirrored into the chat from `DialogCoordinator`,
        /// so the form is presented there for this chat.
        private func raiseWorkflowForm(in host: Host) {
            guard let sessionId = host.session.sessionId?.uuidString else {
                report("Workflow Form needs a saved chat; send a message first.")
                return
            }
            let dialog = PendingDialog(
                id: UUID(), runID: UUID(), workflowID: UUID(), workflowName: "Cross-post", nodeID: "approve",
                title: "Approve the post", message: "Edit the draft, then publish or skip.",
                fields: [
                    DialogField(key: "title", label: "Title"),
                    DialogField(key: "body", label: "Body", type: .longText),
                    DialogField(key: "decision", label: "Decision", type: .choice, options: ["Publish", "Skip"]),
                ],
                prefill: ["title": .string("New model release"), "body": .string("A short draft to edit.")],
                caller: WorkflowCaller(kind: .test, sessionID: sessionId), createdAt: Date())
            track(.workflowForm, in: host) {
                do {
                    let values = try await DialogCoordinator.shared.present(dialog)
                    return "answered \(values.keys.sorted().joined(separator: ", "))"
                } catch {
                    return "closed (\(error))"
                }
            }
        }

        // MARK: - Chat-routed dialogs

        private func raiseRouted(_ prompt: Prompt, in host: Host?) {
            let timeout = timeout.map { Duration.seconds($0) }
            if shortTimeouts, [.computerUseConfirm, .cloudVisionConsent, .privacyReview].contains(prompt) {
                report("\(prompt.title) has no timeout: it waits until answered or the run stops.")
            }
            switch prompt {
            case .configApproval:
                track(prompt, in: host) {
                    let outcome = await ConfigApprovalQueue.shared.requestApproval(
                        plan: Self.configPlan, prune: false, fromPairedPhone: host == nil,
                        timeout: timeout ?? .seconds(120))
                    return "\(outcome)"
                }
            case .importApproval:
                track(prompt, in: host) {
                    let (outcome, _) = await ConfigApprovalQueue.shared.requestImportApproval(
                        review: Self.importReview, fromPairedPhone: host == nil, timeout: timeout ?? .seconds(300))
                    return "\(outcome)"
                }
            case .computerUseConfirm:
                let toolCallId = "prompt-lab-\(UUID().uuidString)"
                track(prompt, in: host) {
                    await withTaskCancellationHandler {
                        let allowed = await ComputerUsePromptQueue.shared.requestConfirmation(
                            ActionPreview(
                                appName: "Notes", actionLabel: "Type", targetLabel: "Body", effect: .edit, note: nil,
                                typedText: "Hello from Prompt Lab"),
                            toolCallId: toolCallId)
                        return allowed ? "allowed" : "denied"
                    } onCancel: {
                        Task { @MainActor in ComputerUsePromptQueue.shared.cancelAll(forToolCallId: toolCallId) }
                    }
                }
            case .cloudVisionConsent:
                let toolCallId = "prompt-lab-\(UUID().uuidString)"
                track(prompt, in: host) {
                    await withTaskCancellationHandler {
                        let choice = await ComputerUsePromptQueue.shared.requestCloudVisionConsent(
                            toolCallId: toolCallId)
                        return "\(choice) (not saved)"
                    } onCancel: {
                        Task { @MainActor in ComputerUsePromptQueue.shared.cancelAll(forToolCallId: toolCallId) }
                    }
                }
            case .privacyReview:
                let sessionId = host?.session.sessionId?.uuidString ?? UUID().uuidString
                RedactionReviewState.debugDiscardedSessions.insert(sessionId)
                track(prompt, in: host) {
                    let outcome = await PrivacyReviewService.shared.review(
                        detections: Self.detections, sessionId: sessionId)
                    RedactionReviewState.debugDiscardedSessions.remove(sessionId)
                    return "\(outcome) (choices not saved)"
                }
            default:
                break
            }
        }

        // MARK: - Floating panels

        private func raisePanel(_ prompt: Prompt, in host: Host?) {
            switch prompt {
            case .toolPermission, .toolPermissionForTask:
                track(prompt, in: host) {
                    let outcome = await ToolPermissionPromptService.requestPolicyApprovalOutcome(
                        toolName: "web_fetch",
                        description: "Fetches a web page and returns its text.",
                        argumentsJSON: #"{"url": "https://example.com/report"}"#,
                        offersRunLease: prompt == .toolPermissionForTask)
                    return "\(outcome) (not saved)"
                }
            case .systemPermission:
                let timeout = timeout
                track(prompt, in: host) {
                    await SystemPermissionPanelService.$timeoutOverrideForTests.withValue(timeout) {
                        let answer = await SystemPermissionPanelService.ask(
                            .init(
                                permission: .calendar, toolName: "calendar_events", requesterName: "Planner",
                                reason: .turnedOff),
                            recheck: { _ in false })
                        return "\(answer)"
                    }
                }
            case .mcpForm, .mcpLink:
                let mode: MCPElicitationRequest.Mode =
                    prompt == .mcpForm
                    ? .form(Self.mcpForm)
                    : .url(URL(string: "https://example.com/authorize")!, elicitationId: UUID().uuidString)
                let request = MCPElicitationRequest(
                    providerName: "Acme MCP",
                    message: prompt == .mcpForm
                        ? "Acme needs a few details to create the ticket."
                        : "Sign in to Acme to continue.",
                    mode: mode, clientKey: ObjectIdentifier(self))
                track(prompt, in: host) {
                    await withTaskCancellationHandler {
                        let outcome = await MCPElicitationPromptService.present(request)
                        return "\(outcome)"
                    } onCancel: {
                        Task { @MainActor in MCPElicitationPromptService.cancel(clientKey: ObjectIdentifier(PromptLab.shared)) }
                    }
                }
            case .providerCredentials:
                track(prompt, in: host) {
                    await withTaskCancellationHandler {
                        let result = await ProviderCredentialPromptService.requestCredentials(
                            ProviderCredentialRequest(preset: .anthropic, providerName: "Anthropic", mode: .addNew))
                        return "\(result) (not saved)"
                    } onCancel: {
                        Task { @MainActor in ProviderCredentialPromptService.cancel() }
                    }
                }
            default:
                break
            }
        }

        // MARK: - Alerts

        private func raiseAlert(_ prompt: Prompt, in host: Host?) {
            guard let host = host ?? frontmostHost() else {
                report("\(prompt.title) needs an open chat window.")
                return
            }
            let scope = ThemedAlertScope.chat(host.windowId)
            switch prompt {
            case .alert:
                let requestId = UUID()
                let id = track { ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId) }
                ThemedAlertCenter.shared.present(
                    ThemedAlertRequest(
                        id: requestId, title: "Something needs your attention",
                        message: "A sample alert from Prompt Lab, with a primary and a cancel button.",
                        buttons: [
                            .cancel("Cancel") { [weak self] in self?.settled(id, prompt, "cancelled") },
                            .primary("Continue") { [weak self] in self?.settled(id, prompt, "continued") },
                        ],
                        onDismiss: { ThemedAlertCenter.shared.dismiss(scope: scope, id: requestId) }),
                    scope: scope)
            case .destructiveConfirm:
                let id = track { _ = ThemedAlertCenter.shared.cancelActive(scope: scope) }
                ThemedAlertCenter.shared.confirmDestructive(
                    scope: scope, title: "Delete “Morning Brief”?",
                    message: "Prompt Lab deletes nothing; this only shows the dialog.", destructiveTitle: "Delete"
                ) { [weak self] in self?.settled(id, prompt, "confirmed (nothing deleted)") }
            case .localModelBusy:
                let state = host.windowState
                _ = track { [weak state] in state?.showLocalModelBusyAlert = false }
                state.showLocalModelBusyAlert = true
            case .compaction:
                let session = host.session
                _ = track { [weak session] in session?.showCompactionDialog = false }
                session.showCompactionDialog = true
            case .piiModelDownload:
                track(prompt, in: host) {
                    let installed = await PIIModelDownloadAlertFlow.run(scope: scope)
                    return installed ? "install chosen" : "declined"
                }
            default:
                break
            }
        }

        // MARK: - Notices

        private func raiseNotice(_ prompt: Prompt, in host: Host?) {
            let toasts = ToastManager.shared
            switch prompt {
            case .phoneSecret:
                let timeout = timeout.map { Duration.seconds($0) }
                track(prompt, in: host) {
                    let value = await RemoteSecretPromptQueue.shared.request(
                        key: "ACME_API_KEY", description: "Acme API key",
                        instructions: "Enter it on your iPhone.", timeout: timeout ?? .seconds(300))
                    return value == nil ? "no answer" : "answered (not saved)"
                }
            case .toastSuccess: toasts.success("Saved", message: "Your changes are saved.")
            case .toastInfo: toasts.info("Heads up", message: "An informational toast from Prompt Lab.")
            case .toastWarning: toasts.warning("Check this", message: "A warning toast from Prompt Lab.")
            case .toastError: toasts.error("Couldn't finish", message: "An error toast from Prompt Lab.")
            case .toastLoading:
                let id = toasts.loading("Working…", message: "A loading toast; Clear All Prompts removes it.")
                _ = track { ToastManager.shared.dismiss(id: id) }
            case .toastAction:
                toasts.action(
                    "Agent finished", message: "An action toast with a button.", actionTitle: "Open",
                    actionId: "prompt-lab", timeout: 0)
            default:
                break
            }
        }

        // MARK: - Samples

        static let teammate = Participant(
            kind: .teammate, handle: "alice", wallet: "0x9c3e0000000000000000000000000000000011aa")

        static let roster: [DelegationReview.Target] = [
            .init(name: "Planner", kind: .agent, summary: "Calendar and Reminders."),
            .init(name: "Research", kind: .helper, summary: "The web."),
            .init(name: "Morning Brief", kind: .workflow, summary: "Your day."),
        ]

        static let configPlan = ConfigPlan(actions: [
            ConfigPlanAction(
                section: "server", target: "server", kind: .update, changes: ["port: 1337 → 8080"],
                risks: ["Other devices on your network can reach the server."]),
            ConfigPlanAction(
                section: "agents", target: "Planner", kind: .create,
                changes: ["model: default", "tools: calendar, reminders"]),
        ])

        static let importReview: ChatImportReview = {
            let agent = ChatImportItem(
                id: "agent:reviewer", kind: .agent, name: "Reviewer", detail: "Reviews diffs.",
                origin: "https://example.com/agents/reviewer.md",
                payload: .instructions(
                    .init(name: "Reviewer", description: "Reviews diffs.", instructions: "You review code.")))
            let skill = ChatImportItem(
                id: "skill:acme", kind: .skill, name: "Acme Helper", detail: "",
                origin: "https://example.com/acme-helper",
                payload: .instructions(
                    .init(name: "Acme Helper", description: "Talks to Acme.", instructions: "Use the Acme API.")))
            let step = ChatImportItem(
                id: "step:account", kind: .manualStep, name: "Create an Acme account", detail: "", origin: "",
                payload: .manualStep("Create an Acme account"), included: false)
            return ChatImportReview(items: [agent, skill, step], refusals: [], notes: [], surface: .mainChat)
        }()

        static let mcpForm = MCPElicitationForm(
            title: "New ticket",
            fields: [
                MCPElicitationField(
                    key: "title", title: "Title", description: nil, required: true,
                    kind: .text(format: nil, minLength: 1, maxLength: 120), defaultValue: nil),
                MCPElicitationField(
                    key: "email", title: "Contact email", description: "Where updates go.", required: false,
                    kind: .text(format: .email, minLength: nil, maxLength: nil), defaultValue: nil),
                MCPElicitationField(
                    key: "priority", title: "Priority", description: nil, required: true,
                    kind: .choice([.init(value: "low", label: "Low"), .init(value: "high", label: "High")]),
                    defaultValue: .text("low")),
                MCPElicitationField(
                    key: "notify", title: "Notify the team", description: nil, required: false, kind: .boolean,
                    defaultValue: .flag(true)),
            ])

        static var detections: [DetectedEntity] {
            let text = "Email jane.doe@example.com or call 415-555-0100 about Jane Doe's contract."
            func entity(_ category: EntityCategory, _ value: String, _ index: Int) -> DetectedEntity? {
                guard let range = text.range(of: value) else { return nil }
                return DetectedEntity(
                    category: category, original: value, range: range,
                    placeholder: Placeholder(category: category, index: index), containingText: text)
            }
            return [
                entity(.email, "jane.doe@example.com", 1),
                entity(.phone, "415-555-0100", 1),
                entity(.person, "Jane Doe", 1),
            ].compactMap { $0 }
        }
    }

#endif
