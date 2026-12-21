//
//  ManagementStateManager.swift
//  osaurus
//
//  Manages the session state for the management interface.
//

import Foundation
import Combine

/// Prefill for the MCP provider add sheet, carried when another flow (the
/// API provider form detecting an MCP URL, a workflow template's server
/// hint) hands the user off to Tools > Connections.
public struct MCPProviderDraft: Equatable, Sendable {
    public let name: String
    public let url: String
    public let bearerToken: String?
    public var transport: MCPProviderTransport = .http
    public var authType: MCPProviderAuthType = .bearerToken
    public var command: String = ""
    public var args: [String] = []
    public var workingDirectory: String = ""
    /// Names only; the user fills in the values.
    public var envKeys: [String] = []
    public var headerKeys: [String] = []

    public init(name: String, url: String, bearerToken: String?) {
        self.name = name
        self.url = url
        self.bearerToken = bearerToken
    }

    public init(hint: MCPServerHint) {
        self.init(name: hint.name, url: hint.url ?? "", bearerToken: nil)
        transport = hint.transport
        authType = hint.auth ?? (hint.transport == .http ? .bearerToken : .none)
        command = hint.command ?? ""
        args = hint.args
        workingDirectory = hint.workingDirectory ?? ""
        envKeys = hint.envKeys
        headerKeys = hint.headerKeys
    }
}

/// Deep-link payload for the Knowledge tab's "Add Collection" sheet.
public struct PendingKnowledgeCreateRequest: Equatable, Sendable {
    /// Prefill for the sheet's Name field (may be empty).
    public let prefillName: String
    /// Project to grant the created collection to, when the request came
    /// from a project page's Add Collection shortcut.
    public let grantProjectId: UUID?

    public init(prefillName: String, grantProjectId: UUID? = nil) {
        self.prefillName = prefillName
        self.grantProjectId = grantProjectId
    }
}

/// A parked setup wizard, by what it sets up.
enum PendingSetupSubject {
    case agent(AgentSetupSubject)
    case workflow(WorkflowSetupSubject)

    var tab: ManagementTab {
        switch self {
        case .agent: return .agents
        case .workflow: return .workflows
        }
    }
}

/// Manages the session state for the management interface.
@MainActor
public final class ManagementStateManager: ObservableObject {
    public static let shared = ManagementStateManager()

    static let selectedTabDefaultsKey = "managementSelectedTab"

    /// The tab on screen. Persisted so Settings reopens where the user
    /// left it, across launches; first open lands on Agents.
    @Published public var selectedTab: ManagementTab =
        UserDefaults.standard.string(forKey: ManagementStateManager.selectedTabDefaultsKey)
        .flatMap(ManagementTab.resolved(from:)) ?? ManagementTab.defaultTab
    {
        didSet {
            guard selectedTab != oldValue else { return }
            UserDefaults.standard.set(selectedTab.rawValue, forKey: Self.selectedTabDefaultsKey)
        }
    }

    /// Pages left through an in-page link (Images & Video → Model Defaults),
    /// most recent last. The page on screen shows a back button to the last
    /// one. The sidebar and search jump instead, and clear it.
    @Published private(set) var linkTrail: [ManagementTab] = []

    private enum TabNavigation {
        case jump
        case back
    }

    /// How the next `selectedTab` change happened; a change with none is a link.
    private var pendingNavigation: TabNavigation?

    /// Bumped when the sidebar row of the page on screen is clicked again.
    /// Settings rebuilds the page, so it returns to its top level (Memory →
    /// Profile back to Memory), as System Settings does.
    @Published private(set) var pageRestarts = 0

    /// Shows `tab` as a fresh start (sidebar, search): no back button.
    func jump(to tab: ManagementTab) {
        jump { selectedTab = tab }
    }

    /// A sidebar click: like `jump(to:)`, and the page on screen restarts.
    /// Search keeps `jump`, since it hands one-shot requests to the page it
    /// lands on and a rebuild could drop them.
    func selectFromSidebar(_ tab: ManagementTab) {
        if tab == selectedTab { pageRestarts += 1 }
        jump(to: tab)
    }

    /// Runs a navigation that changes `selectedTab` as a fresh start.
    func jump(_ navigate: () -> Void) {
        let before = selectedTab
        pendingNavigation = .jump
        navigate()
        if selectedTab == before { resetLinkTrail() }
    }

    /// Returns to the page the last link left.
    func goBackAlongLinkTrail() {
        guard let previous = linkTrail.popLast() else { return }
        pendingNavigation = .back
        selectedTab = previous
    }

    /// Drops the trail, for when Settings opens fresh.
    func resetLinkTrail() {
        pendingNavigation = nil
        linkTrail = []
    }

    /// Records a tab change that Settings showed. Call once per change.
    func recordTabChange(from oldTab: ManagementTab, to newTab: ManagementTab) {
        let navigation = pendingNavigation
        pendingNavigation = nil
        switch navigation {
        case .jump:
            linkTrail = []
        case .back:
            break
        case nil:
            // Linking back to a page already on the trail unwinds to it.
            if let index = linkTrail.lastIndex(of: newTab) {
                linkTrail.removeSubrange(index...)
            } else {
                linkTrail.append(oldTab)
            }
        }
    }

    /// Clears a navigation mark that never produced a recorded change
    /// (the tab bounced to another surface).
    func discardPendingNavigation() {
        pendingNavigation = nil
    }

    /// One-shot request to show a model kind on Local Models (Image, Speech,
    /// …). `LocalModelsView` applies it and resets it to nil.
    @Published var pendingLocalModelsKind: LocalModelKind?

    /// Opens Local Models filtered to `kind`.
    func openLocalModels(kind: LocalModelKind) {
        pendingLocalModelsKind = kind
        selectedTab = .models
    }

    /// One-shot request to focus a specific sub-tab inside `VoiceView`.
    /// VoiceView observes this and resets it to nil after applying.
    @Published public var voiceSubTabRequest: String?

    /// One-shot request to focus a specific sub-tab inside `MemoryView`
    /// (raw value of `MemoryTab`, e.g. "settings"). `MemoryView` observes
    /// this and resets it to nil after applying.
    @Published public var memorySubTabRequest: String?

    /// One-shot request to focus a sub-tab inside the Automations tab
    /// ("automations" or "history"). `EventsView` resets it after applying.
    @Published public var automationsSubTabRequest: String?

    /// One-shot request to focus a specific sub-tab inside `PrivacyView`
    /// (raw value of `PrivacyTab`, e.g. "storage"). `PrivacyView` observes
    /// this and resets it to nil after applying.
    @Published public var privacySubTabRequest: String?

    /// Opens the drill-in a legacy tab id now lives on (`"storage"` →
    /// Privacy & Security → Data & Storage, `"themes"` → General → Themes).
    /// No-op for every other id.
    func requestLegacySubTab(for rawValue: String) {
        guard let subTab = ManagementTab.legacySubTab(from: rawValue) else { return }
        if ManagementTab.resolved(from: rawValue) == .settings {
            generalSubPageRequest = subTab
        } else {
            privacySubTabRequest = subTab
        }
    }

    /// One-shot request to open a page inside General (raw value of
    /// `GeneralSubPage`, e.g. "themes"). `ConfigurationView` resets it after applying.
    @Published public var generalSubPageRequest: String?

    /// One-shot request to focus a tab inside `KeysView` (raw value of
    /// `KeysTab`, e.g. "appKeys"). `KeysView` resets it after applying.
    @Published public var keysSubTabRequest: String?

    /// One-shot request to focus a specific sub-tab inside `ImageGenerationView`
    /// (raw value of `ImageGenerationTab`, e.g. "Models"). `ImageGenerationView`
    /// observes this and resets it to nil after applying.
    @Published public var imageGenerationSubTabRequest: String?

    /// One-shot request to focus a specific sub-tab inside `ComputerUseSettingsView`
    /// (raw value of `ComputerUseTab`, e.g. "Models"). `ComputerUseSettingsView`
    /// observes this and resets it to nil after applying.
    @Published public var computerUseSubTabRequest: String?

    /// One-shot request to open a specific section inside the Server settings pages
    /// pane (raw value of `ServerSettingsSection`). `ServerView` switches to its
    /// Settings tab and `ServerSettingsTabContent` scrolls to + glows it, then
    /// resets this to nil.
    @Published public var serverSectionRequest: String?

    /// One-shot request to open the detail page for a specific plugin id from a deeplink.
    /// `PluginsView` observes this and resets it to nil after applying.
    @Published public var pendingPluginDetailId: String?

    /// One-shot request to open the inspector for a specific model repo id
    /// on the Models tab, from outside Settings.
    /// `LocalModelsCatalogPage` observes this and resets it to nil after applying.
    @Published public var pendingModelDetailId: String?

    /// A Hugging Face model link to apply on the Models tab: prefill the
    /// search with the repo, make sure it is in the catalog, and select its
    /// row. Delivered through shared state rather than by rebuilding the
    /// view: a rebuild orphans any SwiftUI sheet that is up (the linked
    /// model's own import sheet, after the previous link) and traps inside
    /// SwiftUI on the next window resize (Sentry APPLE-MACOS-EF, reproduced
    /// live with two consecutive links). `LocalModelsCatalogPage` consumes
    /// and clears.
    public struct ModelDeepLinkRequest: Equatable, Sendable {
        public let modelId: String
        public let file: String?
        /// Distinguishes two links to the same repo in a row.
        public let id: UUID

        public init(modelId: String, file: String?) {
            self.modelId = modelId
            self.file = file
            self.id = UUID()
        }
    }
    @Published public var pendingModelDeepLink: ModelDeepLinkRequest?

    /// One-shot request to pop the Hugging Face token sheet on the Models
    /// tab. Set by the deep-link handler when the Hub answered 401/403 for
    /// the linked repo. `LocalModelsCatalogPage` observes this and resets it.
    @Published public var pendingHuggingFaceTokenPrompt: Bool = false

    /// Repo id to re-resolve once a token has been saved from that prompt,
    /// so the user lands on the model they clicked instead of an empty
    /// search. Cleared by `LocalModelsCatalogPage` after the retry.
    @Published public var pendingDeepLinkRetryModelId: String?

    /// One-shot request to pop the "Add Collection" sheet on the Knowledge
    /// tab — e.g. from the project page's Add Collection shortcut, so the
    /// user isn't dropped on the tab just to click the same button again.
    /// `KnowledgeView` observes this and resets it to nil after applying.
    @Published public var pendingKnowledgeCreate: PendingKnowledgeCreateRequest?

    /// One-shot request to open a specific collection's detail sheet on the
    /// Knowledge tab — e.g. from a project page's knowledge row chevron.
    /// `KnowledgeView` observes this and resets it to nil after applying.
    @Published public var pendingKnowledgeDetailId: UUID?

    /// One-shot request to open the detail page for a specific paired remote
    /// agent (`RemoteAgent.id`) — e.g. from the chat empty-state gear button.
    /// `AgentsView` observes this and resets it to nil after applying.
    @Published public var pendingRemoteAgentDetailId: UUID?

    /// One-shot request to open a local agent's detail page, e.g. from an
    /// entity result in Management search. `AgentsView` applies and clears it.
    @Published public var pendingAgentDetailId: UUID?

    /// One-shot request to open an installed workflow's detail page.
    /// `WorkflowsView` applies and clears it.
    @Published public var pendingWorkflowDetailId: UUID?

    /// One-shot request to open a project's page, e.g. from the gear on its
    /// chat sidebar group. `ProjectsView` applies and clears it.
    @Published public var pendingProjectDetailId: UUID?

    /// One-shot request to open the Set Up Agent wizard for a local agent,
    /// e.g. from the first-open checklist alert in chat. `AgentsView`
    /// observes this and resets it to nil after presenting.
    @Published public var pendingAgentSetupId: UUID?

    /// A setup wizard that stepped aside so the user could visit another
    /// tab (downloading a model, say). Carries the unsaved draft or
    /// bindings with it, so nothing the user has filled in is lost.
    /// `AgentsView` (agents) or `WorkflowsView` (workflows) reopens the
    /// wizard from this and resets it to nil.
    @Published var pendingSetupSubject: PendingSetupSubject?

    /// One-shot request to reopen the installer of a background workflow
    /// install (its toast's Show, its row on Workflows Home), by template id.
    /// `WorkflowsView` presents it and resets it to nil.
    @Published var pendingWorkflowInstall: UUID?

    /// One-shot request to reveal a project's shared memory — the namespace
    /// key (`project-<uuid>`). `MemoryView` observes this, switches to its
    /// Agents subtab, opens the project's context preview, and resets it to
    /// nil. Set from a project page's memory section "Open in Memory" button.
    @Published public var pendingMemoryProjectPreview: String?

    /// One-shot request to open the editor for a specific event id.
    /// `EventsView` observes this and resets it to nil after applying. Used
    /// by the Claude plugin import summary to deep-link to schedule events
    /// that landed disabled because no cron expression was found.
    @Published public var pendingEventEditId: UUID?

    /// One-shot request to open an automation's detail sheet (Tasks → a
    /// task's Open Automation). `EventsView` resets it after presenting.
    @Published public var pendingEventDetailId: UUID?

    /// One-shot request to open "Add Automation" (Workflows → Home's
    /// "more ways" link). `EventsView` resets it after presenting.
    @Published public var pendingNewAutomation = false

    /// One-shot request to open a task's detail sheet on the Tasks tab
    /// (Insights → a task row's Open Task). `TasksView` resets it.
    @Published public var pendingTaskDetailId: UUID?

    /// One-shot request to open Tasks → History with a filter (Automations
    /// → History, an agent's or workflow's See All). `TasksView` resets it.
    @Published var pendingTaskHistory: TaskHistoryFilter?

    /// One-shot request to open a channel's settings sheet by connection id
    /// (Automations → History → a message row's Open). The Channels page
    /// resets it to nil after presenting.
    @Published var pendingChannelConnectionId: String?

    /// One-shot request to focus a specific sub-tab inside `ToolsManagerView`
    /// (`All`, `Connections`, or `Custom`; legacy `Available`/`Remote`/
    /// `Sandbox` values are still accepted). Used by the Claude plugin import
    /// summary to deep-link to the Connections tab after installing OAuth or
    /// bearer-token providers that need finishing touches.
    @Published public var pendingToolsSubTab: String?

    /// One-shot request to open the editor for a specific MCP provider id.
    /// `ProvidersView` observes this and resets it to nil after applying.
    /// Used by the Claude plugin import summary to land the user on the
    /// exact provider whose env vars or OAuth still need attention.
    @Published public var pendingMCPProviderEditId: UUID?

    /// One-shot request to open the MCP provider add sheet prefilled with a
    /// draft — used when the API provider connect test detects that the
    /// pasted URL is actually an MCP server and redirects the user to
    /// Tools & MCP > Services. `ProvidersView` observes this and resets it to
    /// nil after presenting the sheet. The token only lives in memory here;
    /// it reaches the Keychain when the user saves the provider.
    @Published public var pendingMCPProviderDraft: MCPProviderDraft?

    /// One-shot request to open the template import sheet on a file that
    /// arrived from Finder or a `templates-import` link. `WorkflowsView`
    /// (workflow kind), `AgentsView` (agent kind) or `ThemesView` (theme
    /// kind) resets it to nil.
    @Published public var pendingTemplateImport: PendingTemplateImport?

    /// One-shot request to open Share for a workflow template the Architect
    /// just saved (the Saved card's Share button). `WorkflowsView` resets it
    /// to nil once the sheet is up.
    @Published public var pendingWorkflowShare: UUID?
    /// Set with `pendingWorkflowShare` to open Share straight on the publish
    /// step: Resubmit for Review after changes were requested.
    public var pendingWorkflowShareResubmits = false

    /// One-shot request to open Share for an agent template just saved (Save
    /// as Template's Share button). `AgentsView` switches to Templates and
    /// `AgentTemplatesView` resets it to nil once the sheet is up.
    @Published public var pendingTemplateShare: UUID?

    /// One-shot request to open a published theme's dashboard (a review
    /// decision's Open Listing). `ThemesView` resets it to nil.
    @Published public var pendingThemeShare: UUID?
    private init() {}
}
