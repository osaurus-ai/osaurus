//
//  SettingsKitLintBaseline.swift
//  osaurusTests
//
//  Ratchet for `SettingsKitLintTests`. Every count is zero: Management views
//  use the kit. `allowlist` exempts specific files from specific rules for
//  surfaces that are not settings rows (chat-shared views, the sidebar,
//  tables, artwork). It must only shrink; do not add a file to silence a
//  new violation.
//

enum SettingsKitLintBaseline {
    /// Wrapped (`Views/Wrapped/`) is a fixed-look festive surface, like
    /// onboarding: it keeps its own type, colors and motion on every theme.
    static let wrappedTokenExceptions: Set<String> = [
        "rawSystemFont", "fontBridge", "styleArithmetic", "namedColor", "themeOpacityTone", "rawLineWidth", "handAnimation", "handShadow", "literalRadius", "glyphTextStyle",
    ]

    static let allowlist: [String: Set<String>] = [
        // Chat-shared components (chat header, code blocks, markdown, global dialogs).
        "Views/Common/AnimatedProgressComponents.swift": ["rawTextFont"],
        "Views/Common/AnnouncementDialogContent.swift": ["handChrome", "familyThemeWrapper", "inspectionSpacing"],
        "Views/Common/InspectorSubTabBar.swift": ["capsuleFill", "adHocButton"],
        "Views/Common/SharedHeaderComponents.swift": ["capsuleFill", "uppercaseTitle", "rawTextFont", "adHocButton", "fakePopUp", "familyThemeWrapper", "inspectionSpacing"],
        "Views/Common/ThemedAlertDialog.swift": ["rawTextFont", "inspectionSpacing"],

        // Rendered in the chat window or its inspector; they follow the chat design.
        "Views/Model/ChatModelPickerCard.swift": ["rawTextInput"],  // chat model picker card
        "Views/Model/ModelPickerView.swift": ["handChrome", "capsuleFill", "uppercaseTitle", "rawTextFont", "adHocButton", "familyThemeWrapper", "inspectionSpacing"],  // chat model picker popover
        "Views/Workflow/Architect/WorkflowNodeEditor.swift": ["rawTextFont", "fakePopUp"],  // chat inspector editor
        // Floating overlays and HUDs.
        "Views/Voice/TranscriptionOverlayView.swift": ["capsuleFill", "familyThemeWrapper", "inspectionSpacing"],  // floating HUD
        "Views/Voice/VoiceInputOverlay.swift": ["familyThemeWrapper", "inspectionSpacing"],  // floating HUD
        "Views/Voice/VoiceComponents.swift": ["handChrome", "capsuleFill", "familyThemeWrapper", "inspectionSpacing"],  // waveform and HUD visuals

        // The sidebar follows the macOS source-list look.
        "Views/Management/SharedSidebarComponents.swift": ["rawTextInput", "handChrome", "capsuleFill", "rawTextFont", "adHocButton", "familyThemeWrapper", "inspectionSpacing"],  // sidebar (macOS source list)
        "Views/Management/SidebarNavigation.swift": ["rawTextInput", "handChrome", "capsuleFill", "uppercaseTitle"],  // sidebar (macOS source list)
        "Views/Settings/ServerSettings/ServerSettingsSidebarNav.swift": ["rawTextFont"],  // sidebar
        "Views/Workflow/Library/WorkflowsPaneView.swift": ["borderlessMenu"],  // sidebar list (hover ⋯ on source-list rows)

        // Tables and data grids: dense cells, not settings rows.
        "Views/Agent/CapabilitiesTableRepresentable.swift": ["capsuleFill", "adHocButton", "familyThemeWrapper", "inspectionSpacing"],  // NSTableView cells
        "Views/Agent/Database/DatabaseSavedViewsView.swift": ["rawTextFont"],  // data grid source list
        "Views/Agent/Database/DatabaseTablesView.swift": ["uppercaseTitle", "rawTextFont"],  // data grid
        "Views/Insights/InsightsDetailPane.swift": ["capsuleFill", "rawTextFont", "adHocButton"],  // log inspector
        "Views/Insights/InsightsView.swift": ["handChrome", "capsuleFill", "uppercaseTitle", "rawTextFont", "adHocButton"],  // log table
        "Views/Settings/ChannelsOverviewTable.swift": ["uppercaseTitle", "rawTextFont"],  // table header and cells

        // Illustrations, rendered artwork, and theme previews.
        "Views/Agent/AgentAvatarView.swift": ["rawTextFont"],  // avatar glyph
        "Views/Agent/Templates/AgentTemplatesIntroCard.swift": ["handChrome", "capsuleFill", "rawTextFont"],  // illustration
        "Views/Model/SystemStatusBar.swift": ["handChrome"],  // meters
        "Views/Sandbox/ProvisioningJourneyView.swift": ["rawTextFont"],  // animated journey
        "Views/Template/WorkflowShareCardView.swift": ["capsuleFill", "uppercaseTitle", "rawTextFont", "rawSystemFont", "namedColor"],  // rendered share image: fixed ink-on-paper artwork
        "Views/Workspaces/WorkspacesIntroExplainer.swift": ["handChrome", "capsuleFill", "rawTextFont"],  // illustration
        "Views/Settings/ClassicUpgradeExplainer.swift": ["handChrome", "capsuleFill", "rawFixedWidth"],  // illustration

        // Shared components the kit builds on.
        "Views/Common/InlineBanner.swift": ["rawTextFont"],  // shared component
        "Views/Common/SimpleComponents.swift": ["handChrome", "capsuleFill", "adHocButton"],  // shared component
        "Views/Model/ModelFavoriteButtonStyle.swift": ["handChrome"],  // ButtonStyle

        // Composite controls with no kit equivalent.
        "Views/Event/EventFormComponents.swift": ["rawTextInput", "adHocButton"],  // composite time and day entry controls

        // Documented exceptions to the design-token rules.
        "Views/Common/CategoryPalettes.swift": ["namedColor"],  // brand, category, mascot, model-family and chart-series palettes
        "Views/Onboarding/DesignSystem/OnboardingDesign.swift": ["namedColor", "rawSystemFont"],  // onboarding brand constants (dino green, comic bubble, glass highlights) and display type ramp
        "Views/Wrapped/WrappedBackdrop.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedChatSnowfall.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedDino.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedGlassChip.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedGreetingChip.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedPodium.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedQuips.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedShareCard.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedSnowCoordinator.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedSnowPile.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/Wrapped/WrappedView.swift": wrappedTokenExceptions,  // Wrapped: fixed festive look on every theme, like onboarding
        "Views/DesignSystem/SettingsSearchHighlight.swift": ["themeOpacityTone", "handShadow"],  // animated focus glow on the search landing target
    ]

    static let counts: [String: [String: Int]] = [
        "handChrome": [
            "Views/Event/EventFormComponents.swift": 1,
            "Views/Voice/TranscriptionOverlayView.swift": 2,
        ],
        "rawDatePicker": [
            "Views/Event/EventFormComponents.swift": 1,
        ],
        "rawFixedWidth": [
            "PrivacyFilter/Views/PIIModelDownloadPromptView.swift": 1,
            "PrivacyFilter/Views/PrivacyCustomRuleEditor.swift": 2,
            "PrivacyFilter/Views/PrivacyPresetRulesSection.swift": 3,
            "PrivacyFilter/Views/RedactionReviewSheet.swift": 2,
            "Views/Agent/AgentDetailChrome.swift": 1,
            "Views/Agent/AgentsView.swift": 7,
            "Views/Agent/BuiltInAgentAvatarPicker.swift": 1,
            "Views/Agent/Database/DatabaseSavedViewsView.swift": 1,
            "Views/Agent/Database/DatabaseSharedUI.swift": 1,
            "Views/Agent/Database/DatabaseTablesView.swift": 2,
            "Views/Agent/NextRunPanelView.swift": 1,
            "Views/Agent/RemoteAgentViews.swift": 1,
            "Views/Agent/Setup/AgentSetupWizardView.swift": 2,
            "Views/Agent/ShareAgentSheet.swift": 1,
            "Views/Agent/SpawnConfigurationEditor.swift": 4,
            "Views/Agent/Templates/AgentTemplateSheets.swift": 2,
            "Views/Agent/Templates/AgentTemplatesIntroCard.swift": 4,
            "Views/Common/AnimatedProgressComponents.swift": 1,
            "Views/Common/InlineBanner.swift": 1,
            "Views/Common/InspectorSubTabBar.swift": 1,
            "Views/Common/PickerCardStyle.swift": 1,
            "Views/Common/SimpleComponents.swift": 1,
            "Views/Common/ThemedAlertDialog.swift": 1,
            "Views/Credits/CreditsView.swift": 1,
            "Views/Event/AutomationHistoryView.swift": 1,
            "Views/Event/ChannelRoutingSection.swift": 8,
            "Views/Event/EventDetailView.swift": 5,
            "Views/Event/EventEditorSheet.swift": 1,
            "Views/Event/EventFormComponents.swift": 11,
            "Views/Identity/AgentKeyManagement.swift": 2,
            "Views/Identity/IdentityView.swift": 2,
            "Views/Identity/LoginConsentView.swift": 2,
            "Views/Identity/MasterMnemonicCard.swift": 1,
            "Views/Identity/RecoverFromMnemonicSheet.swift": 1,
            "Views/Identity/SignInWithOsaurusSection.swift": 1,
            "Views/Insights/InsightsDetailPane.swift": 4,
            "Views/Insights/InsightsView.swift": 10,
            "Views/Knowledge/KnowledgeView.swift": 3,
            "Views/Management/SharedSidebarComponents.swift": 1,
            "Views/Management/SidebarNavigation.swift": 5,
            "Views/Memory/MemoryComponents.swift": 5,
            "Views/Memory/MemoryDiagnosticsViews.swift": 3,
            "Views/Memory/MemoryManagementConsoleView.swift": 6,
            "Views/Memory/MemoryView.swift": 1,
            "Views/Model/ChatModelPickerCard.swift": 1,
            "Views/Model/ChatModelPickerPreviews.swift": 1,
            "Views/Model/CloudModelBrowserDialog.swift": 2,
            "Views/Model/HuggingFaceTokenViews.swift": 2,
            "Views/Model/ModelCacheInspectorView.swift": 1,
            "Views/Model/ModelPickerView.swift": 7,
            "Views/Plugin/ClaudeMarketplaceDetailView.swift": 3,
            "Views/Plugin/ClaudePluginDetailView.swift": 3,
            "Views/Plugin/GitHubImportSheet.swift": 14,
            "Views/Plugin/GitHubTokenViews.swift": 2,
            "Views/Plugin/MCPElicitationView.swift": 2,
            "Views/Plugin/PluginsView.swift": 1,
            "Views/Plugin/ToolPermissionView.swift": 1,
            "Views/Provider/ProviderCredentialPromptSheet.swift": 3,
            "Views/Router/RouterAccountUsageCenterView.swift": 4,
            "Views/Sandbox/ProvisioningJourneyView.swift": 2,
            "Views/Sandbox/SandboxView.swift": 5,
            "Views/Settings/AgentChannelAuditRows.swift": 2,
            "Views/Settings/AgentChannelConnectionCenterView.swift": 1,
            "Views/Settings/AgentChannelCustomConnectionSheet.swift": 1,
            "Views/Settings/AgentChannelDestinationViews.swift": 5,
            "Views/Settings/AgentChannelSettingsComponents.swift": 3,
            "Views/Settings/AgentChannelTransportHealthView.swift": 2,
            "Views/Settings/BrowserSettingsView.swift": 3,
            "Views/Settings/ChannelsOverviewTable.swift": 3,
            "Views/Settings/ClaudeCodeSetupStep.swift": 2,
            "Views/Settings/ComputerUseSettingsView.swift": 3,
            "Views/Settings/ConfigurationView.swift": 2,
            "Views/Settings/IMessageSettingsView.swift": 2,
            "Views/Settings/N8nSettingsView.swift": 1,
            "Views/Settings/OrchestratorSupportSections.swift": 1,
            "Views/Settings/ProviderDiagnosticsRowsView.swift": 2,
            "Views/Settings/ProvidersView.swift": 7,
            "Views/Settings/RemoteProviderEditSheet.swift": 8,
            "Views/Settings/RemoteProviderReorderSheet.swift": 1,
            "Views/Settings/RemoteProvidersView.swift": 1,
            "Views/Settings/SearchView.swift": 3,
            "Views/Settings/ServerSettings/GlobalProxySection.swift": 1,
            "Views/Settings/ServerSettings/ServerSettingsActionBar.swift": 1,
            "Views/Settings/ServerSettings/ServerSettingsHelpers.swift": 1,
            "Views/Settings/ServerSettings/ServerSettingsSidebarNav.swift": 1,
            "Views/Settings/ServerSettingsTabContent.swift": 1,
            "Views/Settings/ServerView.swift": 2,
            "Views/Settings/SlackSettingsView.swift": 3,
            "Views/Settings/StorageSettingsView.swift": 2,
            "Views/Settings/TelegramSettingsView.swift": 2,
            "Views/Settings/WhatsAppSettingsView.swift": 3,
            "Views/Shared/ShareLinkComponents.swift": 1,
            "Views/Skill/SkillEditorSheet.swift": 2,
            "Views/Template/PublishedWorkflowDashboard.swift": 4,
            "Views/Template/SetupWizardParts.swift": 2,
            "Views/Template/ShareOptionRow.swift": 1,
            "Views/Template/ShareWorkflowSheet.swift": 1,
            "Views/Template/TemplateImportReviewView.swift": 2,
            "Views/Template/TemplateVersionHistorySheet.swift": 2,
            "Views/Template/WorkflowShareCardView.swift": 1,
            "Views/Tool/ToolAdvancedDiagnosticsSection.swift": 1,
            "Views/Tool/ToolCatalogRows.swift": 2,
            "Views/Tool/ToolPermissionBanner.swift": 1,
            "Views/Voice/TTSModeSettingsTab.swift": 1,
            "Views/Voice/TranscriptionOverlayView.swift": 4,
            "Views/Voice/TranscriptionSettingsTab.swift": 1,
            "Views/Voice/VADModeSettingsTab.swift": 3,
            "Views/Voice/VoiceComponents.swift": 16,
            "Views/Voice/VoiceInputOverlay.swift": 4,
            "Views/Voice/VoiceSetupTab.swift": 7,
            "Views/Workflow/Architect/ArchitectSidebarPanel.swift": 1,
            "Views/Workflow/Architect/WorkflowRequirementsPanel.swift": 1,
            "Views/Workflow/Library/WorkflowBundleSetupView.swift": 1,
            "Views/Workflow/Library/WorkflowCards.swift": 1,
            "Views/Workflow/Library/WorkflowSetupWizardView.swift": 1,
            "Views/Workflow/Library/WorkflowsPaneView.swift": 1,
            "Views/Workflow/WorkflowMediaGallery.swift": 1,
            "Views/Workflow/WorkflowRunFilesView.swift": 1,
            "Views/Workspaces/WorkspaceAuditView.swift": 1,
            "Views/Workspaces/WorkspaceDetailView.swift": 2,
            "Views/Workspaces/WorkspacePoolActivityView.swift": 2,
            "Views/Workspaces/WorkspaceSheets.swift": 1,
            "Views/Workspaces/WorkspacesIntroExplainer.swift": 8,
            "Views/Workspaces/WorkspacesView.swift": 1,
        ],
    ]
    // END COUNTS
}
