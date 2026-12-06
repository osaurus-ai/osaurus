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
}

@MainActor
final class LiveLessonHost: LessonHost {
    private var heldAnchor: String?

    private var window: ChatWindowState? { ChatWindowManager.shared.focusedWindowState }

    func snapshot() -> LessonSnapshot {
        var snapshot = LessonSnapshot()
        if let window {
            snapshot.surface = LessonSurface(rawValue: window.mainSurface.rawValue) ?? .home
            snapshot.fields[.chatInput] = window.session.unsentComposerText
            if window.mainSurface == .workflows {
                snapshot.fields[.workflowBrief] = window.workflowCreationSession.unsentComposerText
            }
            if let session = modelSession(in: window) {
                snapshot.model = Self.model(selected: session.selectedModel, items: session.pickerItems)
                snapshot.counts[.localModels] = session.pickerItems.filter {
                    guard case .local = $0.source else { return false }
                    return $0.isMLXFormat && $0.isLikelyChatCapable
                }.count
            }
        }
        if let creator = AgentCreatorController.shared.chat?.session {
            snapshot.fields[.agentBrief] = creator.unsentComposerText
        }
        let permissions = SystemPermissionService.shared.permissionStates
        snapshot.grantedPermissions = Set(permissions.compactMap { $0.value ? $0.key : nil })
        snapshot.counts.merge(Self.counts()) { current, _ in current }
        return snapshot
    }

    static func model(selected: String?, items: [ModelPickerItem]) -> LessonSnapshot.Model? {
        guard let selected, !selected.isEmpty else { return nil }
        guard let item = items.first(where: { $0.id == selected }) else {
            return LessonSnapshot.Model(id: selected, displayName: selected, kinds: [])
        }
        return LessonSnapshot.Model(id: item.id, displayName: item.displayName, kinds: LessonModelReading.kinds(of: item))
    }

    /// The workflows first run installs, which don't count as the person's.
    private static let defaultTemplateIDs = Set(TeamSeeder.bundledDefaultWorkflows().map(\.id))

    static func counts() -> [LessonCount: Int] {
        let agents = AgentManager.shared.agents
        let custom = agents.filter { !$0.isBuiltIn && $0.teammate == nil }
        let installed = InstalledWorkflowStore.shared.workflows.filter { !defaultTemplateIDs.contains($0.templateID) }.count
        let boards = SpaceBoardStore.shared
        return [
            .chats: ChatSessionsManager.shared.sessions.count,
            .customAgents: custom.count,
            .workflows: installed + WorkflowDraftStore.shared.drafts.count,
            .installedWorkflows: installed,
            .spaces: boards.spaces.count,
            .homeWidgets: boards.homeEntries.count,
            .spaceWidgets: boards.spaces.reduce(0) { $0 + $1.entries.count },
            .automations: EventManager.shared.events.count,
            .toolServers: MCPProviderManager.shared.configuration.providers.count,
            .workingFolders: agents.filter { AgentManager.shared.workingFolder(for: $0)?.path != nil }.count,
            .calendarAgents: agents.filter { $0.settings.enabledAppleApps.contains(.calendar) }.count,
            .mailAgents: agents.filter { $0.settings.enabledAppleApps.contains(.mail) }.count,
        ]
    }

    /// The session whose model the person is looking at.
    private func modelSession(in window: ChatWindowState) -> ChatSession? {
        switch window.mainSurface {
        case .workflows: return window.workflowCreationSession
        case .newAgent: return AgentCreatorController.shared.chat?.session
        default: return window.session
        }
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
            guard let window = manager.lessonWindowState() else { return }
            window.showMainSurface(.chat)
            manager.showWindow(id: window.windowId)
        case .newChat:
            guard let window = manager.lessonWindowState() else { return }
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
        case .chatInput: return window?.session
        case .workflowBrief: return window?.workflowCreationSession
        case .agentBrief: return AgentCreatorController.shared.chat?.session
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
        guard let window = manager.lessonWindowState() else { return }
        manager.showWindow(id: window.windowId)
    }
}
