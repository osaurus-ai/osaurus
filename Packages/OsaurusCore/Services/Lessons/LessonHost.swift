//
//  LessonHost.swift
//  osaurus
//
//  Everything a lesson does to the app goes through `LessonHost`: reading
//  where the person is, taking them somewhere, filling an empty field,
//  switching the model when they ask, and holding a highlight. The live
//  host works on the window the person is in; tests use a fake.
//

import Foundation

@MainActor
protocol LessonHost: AnyObject {
    func snapshot() -> LessonSnapshot
    func go(_ destination: LessonDestination)
    /// Puts `text` in `field` when it is empty. Never sends.
    @discardableResult func offerText(_ text: String, in field: LessonField) -> Bool
    /// The model `choice` would pick, to name it on the offer's button.
    func modelName(_ choice: LessonModelChoice) -> String?
    /// Selects `choice` where the person is. Only called from a button.
    @discardableResult func selectModel(_ choice: LessonModelChoice) -> Bool
    /// Holds the highlight on `anchor` until the next call; nil lets it go.
    func highlight(_ anchor: String?)
    /// Scrolls the held anchor into view again and pulses its ring.
    func revealHighlight()
    /// Shows the Lessons window. `activate` makes it the window the person
    /// types in; otherwise it only comes in front of the main window.
    func presentWindow(activate: Bool)
    func closeWindow()
    /// The Lessons window is on screen with nothing of the app covering it.
    var isWindowInFront: Bool { get }
    /// Brings the main window forward, for Show Me on a step that stays
    /// where the person already is.
    func focusMainWindow()
    /// Opens the model picker in the message box, or says why the model
    /// can't change. Leaves an open picker open.
    func openModelPicker()
    /// Opens Help's report form, its description starting with `context`
    /// when nothing is written there yet.
    func openSupport(context: String)
}

extension Notification.Name {
    /// Posted by Show Me to open the model picker in the window whose id
    /// is the notification's object.
    static let lessonOpenModelPicker = Notification.Name("lessonOpenModelPicker")
}

@MainActor
final class LiveLessonHost: LessonHost {
    private var heldAnchor: String?

    private var window: ChatWindowState? { ChatWindowManager.shared.focusedWindowState }

    func snapshot() -> LessonSnapshot {
        var snapshot = LessonSnapshot()
        if let window {
            if window.isOnAgentCreation {
                snapshot.surface = .newAgent
                snapshot.fields[.agentBrief] = window.session.unsentComposerText
            } else {
                snapshot.surface = LessonSurface(rawValue: window.mainSurface.rawValue) ?? .home
                snapshot.fields[.chatInput] = window.session.unsentComposerText
            }
            if window.mainSurface == .workflows {
                snapshot.fields[.workflowBrief] = window.workflowCreationSession.unsentComposerText
            }
            if let session = modelSession(in: window) {
                snapshot.model = Self.model(selected: session.selectedModel, items: session.pickerItems)
                if let model = snapshot.model?.id {
                    snapshot.model?.kinds.formUnion(Self.effortKinds(model: model, in: session))
                }
                snapshot.counts[.localModels] = session.pickerItems.filter {
                    guard case .local = $0.source else { return false }
                    return $0.isMLXFormat && $0.isLikelyChatCapable
                }.count
            }
        }
        let permissions = SystemPermissionService.shared.permissionStates
        snapshot.grantedPermissions = Set(permissions.compactMap { $0.value ? $0.key : nil })
        snapshot.counts.merge(Self.counts(granted: snapshot.grantedPermissions)) { current, _ in current }
        return snapshot
    }

    static func model(selected: String?, items: [ModelPickerItem]) -> LessonSnapshot.Model? {
        guard let selected, !selected.isEmpty else { return nil }
        guard let item = items.first(where: { $0.id == selected }) else {
            return LessonSnapshot.Model(id: selected, displayName: selected, kinds: [])
        }
        return LessonSnapshot.Model(id: item.id, displayName: item.displayName, kinds: LessonModelReading.kinds(of: item))
    }

    /// What the model picker's Effort column offers for `model` and the level
    /// the next message goes with: the chat's own choice over the agent's.
    static func effortKinds(model: String, in session: ChatSession) -> Set<LessonModelKind> {
        guard AgentManager.shared.effectiveHarness(for: session.agentId ?? Agent.defaultId) == nil else { return [] }
        let item = session.pickerItems.first { $0.id == model }
        let isLocal: Bool
        switch item?.source {
        case .local?, .imageGeneration?: isLocal = true
        default: isLocal = false
        }
        let resolved = !isLocal
            || (LocalReasoningCapability.capabilityForPresentation(forModelId: model) != nil
                && DeclaredReasoningEffort.isResolved(forModelId: model))
        let options = session.captureGenerationControls().reasoningOptions(for: model)
        return LessonModelReading.effortKinds(
            levels: effortLevels(model: model, item: item),
            hasThinking: ModelProfileRegistry.profile(for: model)?.thinkingOption != nil,
            effort: ModelProfileRegistry.effectiveReasoningEffort(for: model, values: options),
            resolved: resolved
        )
    }

    /// The ids the Effort column lists, in the composer's order of sources.
    private static func effortLevels(model: String, item: ModelPickerItem?) -> [String]? {
        if let capabilities = item?.reasoningCapabilities, !capabilities.isEmpty {
            return capabilities.levels.map(\.id)
        }
        if let capabilities = ModelProfileRegistry.reasoningCapabilities(for: model), !capabilities.isEmpty {
            return capabilities.levels.map(\.id)
        }
        guard let option = ModelProfileRegistry.options(for: model).first(where: { $0.id == "reasoningEffort" }),
            case .segmented(let segments) = option.kind
        else { return nil }
        return segments.map(\.id)
    }

    /// The workflows first run installs, which don't count as the person's.
    private static let defaultTemplateIDs = Set(TeamSeeder.bundledDefaultWorkflows().map(\.id))

    /// What the person has made and connected. The team Osaurus sets up
    /// arrives with Calendar and Mail switched on and folders chosen, so
    /// an app counts only once macOS lets Osaurus use it, and a teammate's
    /// folder only once it isn't the one it came with.
    static func counts(granted: Set<SystemPermission>) -> [LessonCount: Int] {
        let agents = AgentManager.shared.agents
        let custom = agents.filter { !$0.isBuiltIn && $0.teammate == nil }
        func using(_ app: AppleApp, _ permission: SystemPermission) -> Int {
            granted.contains(permission) ? agents.filter { $0.settings.enabledAppleApps.contains(app) }.count : 0
        }
        let installed = InstalledWorkflowStore.shared.workflows.filter { !defaultTemplateIDs.contains($0.templateID) }.count
        let boards = SpaceBoardStore.shared
        return [
            .chats: ChatSessionsManager.shared.sessions.count,
            .customAgents: custom.count,
            .agents: custom.count + AgentDraftStore.shared.unfinishedDrafts.count,
            .workflows: installed + WorkflowDraftStore.shared.drafts.count,
            .installedWorkflows: installed,
            .spaces: boards.spaces.count,
            .homeWidgets: boards.homeEntries.count,
            .spaceWidgets: boards.spaces.reduce(0) { $0 + $1.entries.count },
            .automations: EventManager.shared.events.count,
            .toolServers: MCPProviderManager.shared.configuration.providers.count,
            .workingFolders: agents.filter { agent in
                guard let path = AgentManager.shared.workingFolder(for: agent)?.path else { return false }
                return Self.isChosenFolder(path, teammate: agent.teammate)
            }.count,
            .calendarAgents: using(.calendar, .calendar),
            .mailAgents: using(.mail, .automationMail),
        ]
    }

    /// Whether `path` is a folder the person picked rather than the one
    /// `teammate` was set up with.
    static func isChosenFolder(_ path: String, teammate: Teammate?) -> Bool {
        guard let teammate, let seeded = seededFolders[teammate] else { return true }
        return standardized(path) != seeded
    }

    private static let seededFolders: [Teammate: String] = Dictionary(
        uniqueKeysWithValues: Teammate.allCases.compactMap { teammate in
            guard case .value(let folder)? = TeamSeeder.template(for: teammate)?.agent.workingFolder
            else { return nil }
            return (teammate, standardized(folder))
        })

    private static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
    }

    /// The session whose model the person is looking at.
    private func modelSession(in window: ChatWindowState) -> ChatSession? {
        window.mainSurface == .workflows ? window.workflowCreationSession : window.session
    }

    func go(_ destination: LessonDestination) {
        let manager = ChatWindowManager.shared
        switch destination {
        case .home:
            manager.showHomeSurface(board: .home)
        case .spaces:
            manager.showHomeSurface()
            guard let window else { return }
            if window.shellBreakpoint == .compact {
                window.isSpacesDrawerPresented = true
            } else {
                window.showSpacesSidebar = true
            }
        case .customizeHome:
            manager.showHomeSurface(customizing: true)
        case .chat:
            guard let window = manager.currentOrNewWindowState() else { return }
            window.showMainSurface(.chat)
            if window.isOnAgentCreation { window.showChatBeforeAgentCreation() }
            manager.showWindow(id: window.windowId)
        case .newChat:
            guard let window = manager.currentOrNewWindowState() else { return }
            window.showMainSurface(.chat)
            window.startNewChat()
            manager.showWindow(id: window.windowId)
        case .newAgent:
            AgentCreatorLauncher.open(source: .lesson)
        case .workflows:
            manager.showWorkflowsSurface(destination: .home(nil))
        case .newWorkflow:
            manager.showWorkflowsSurface(destination: .newWorkflow)
        case .agents: manager.showSettingsSurface(tab: .agents)
        case .models: manager.showSettingsSurface(tab: .models)
        case .tools: manager.showSettingsSurface(tab: .tools)
        case .permissions: manager.showSettingsSurface(tab: .permissions)
        case .automations: manager.showSettingsSurface(tab: .automations)
        case .privacy:
            ManagementStateManager.shared.privacySubTabRequest = PrivacyTab.overview.rawValue
            manager.showSettingsSurface(tab: .privacy)
        }
    }

    @discardableResult
    func offerText(_ text: String, in field: LessonField) -> Bool {
        guard let session = fieldSession(field) else { return false }
        return session.offerComposerText(text)
    }

    private func fieldSession(_ field: LessonField) -> ChatSession? {
        switch field {
        case .chatInput: return window.flatMap { $0.isOnAgentCreation ? nil : $0.session }
        case .workflowBrief: return window?.workflowCreationSession
        case .agentBrief: return window.flatMap { $0.isOnAgentCreation ? $0.session : nil }
        }
    }

    func modelName(_ choice: LessonModelChoice) -> String? {
        guard let window, let session = modelSession(in: window) else { return nil }
        return Self.pick(choice, in: session.pickerItems)?.displayName
    }

    @discardableResult
    func selectModel(_ choice: LessonModelChoice) -> Bool {
        guard let window, let session = modelSession(in: window),
            let item = Self.pick(choice, in: session.pickerItems)
        else { return false }
        session.selectedModel = item.id
        return true
    }

    static func pick(_ choice: LessonModelChoice, in items: [ModelPickerItem]) -> ModelPickerItem? {
        switch choice {
        case .largestLocal: return LessonModelReading.largestLocal(in: items)
        case .osaurusCloud: return ChatSession.osaurusRouterValueCandidate(in: items)
        case .encryptedCloud: return RemoteProviderManager.defaultEncryptedOsaurusModel(in: items)
        case .effortModel:
            func hasLevels(_ item: ModelPickerItem) -> Bool {
                LessonModelReading.effortKinds(
                    levels: effortLevels(model: item.id, item: item), hasThinking: false, effort: nil
                ).contains(.effortLevels)
            }
            let local = items.filter {
                guard case .local = $0.source else { return false }
                return $0.isMLXFormat && $0.isLikelyChatCapable && hasLevels($0)
            }
            if let largest = LessonModelReading.largestLocal(in: local) { return largest }
            return ChatSession.osaurusRouterValueCandidate(in: items).flatMap { hasLevels($0) ? $0 : nil }
        }
    }

    func highlight(_ anchor: String?) {
        guard anchor != heldAnchor else { return }
        if heldAnchor != nil { SettingsHighlightCoordinator.shared.release(heldAnchor) }
        heldAnchor = anchor
        if let anchor { SettingsHighlightCoordinator.shared.hold(anchor) }
    }

    func revealHighlight() {
        guard let heldAnchor else { return }
        SettingsHighlightCoordinator.shared.hold(heldAnchor)
        LessonCoach.shared.reveal()
    }

    func presentWindow(activate: Bool) { LessonsWindow.present(activate: activate) }

    func closeWindow() { LessonsWindow.close() }

    var isWindowInFront: Bool { LessonsWindow.isInFront }

    func focusMainWindow() {
        let manager = ChatWindowManager.shared
        guard let window = manager.currentOrNewWindowState() else { return }
        manager.showWindow(id: window.windowId)
    }

    func openModelPicker() {
        guard let window = ChatWindowManager.shared.currentOrNewWindowState() else { return }
        NotificationCenter.default.post(name: .lessonOpenModelPicker, object: window.windowId)
    }

    func openSupport(context: String) {
        let support = SupportService.shared
        if support.draft.category == nil, support.draft.trimmedDescription.isEmpty {
            var draft = SupportReportDraft()
            draft.select(category: .bug)
            draft.area = .other
            draft.description = context + "\n\n"
            support.draft = draft
        }
        let manager = ChatWindowManager.shared
        guard let window = manager.currentOrNewWindowState() else { return }
        window.showMainSurface(.help)
        manager.showWindow(id: window.windowId)
    }
}
