//
//  osaurusApp.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import AppKit
import Combine
import Foundation
import OsaurusCore
import SwiftUI

/// Process entry point.
///
/// `OSAURUS_SPAWN_CHECK=1` makes the binary print a sentinel and exit before any
/// app singleton initializes. CI's launch gate (`scripts/build/verify_launch.sh`)
/// relies on this: a signed-but-unspawnable build (e.g. AMFI rejecting a
/// restricted entitlement, the failure that bricked 0.19.3) produces no sentinel
/// and a nonzero exit, so the release fails instead of shipping a dead app.
@main
enum OsaurusMain {
    static func main() {
        if ProcessInfo.processInfo.environment["OSAURUS_SPAWN_CHECK"] == "1" {
            print("OSAURUS_SPAWN_OK")
            exit(0)
        }
        SingleInstanceGuard.exitIfAlreadyRunning()
        // Writes to a peer-closed socket or pipe (a local HTTP client
        // disconnecting mid-response, a plugin process exiting with
        // stdio still open) raise SIGPIPE, which terminates the process
        // by default. Ignore it so those writes fail with EPIPE and
        // surface as ordinary errors on the write path instead.
        signal(SIGPIPE, SIG_IGN)
        DevelopmentDesignInspector.prepareProcess()
        InstanceLauncher.prepareProcess()
        osaurusApp.main()
    }
}

struct osaurusApp: SwiftUI.App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    // NOTE: Do not add `@ObservedObject` singletons here. Every `@Published`
    // change on an object observed by the App struct re-evaluates the whole
    // `Commands` tree and rebuilds the main menu on the main thread. High-churn
    // publishers (e.g. `VADService.audioLevel`, `SpeechModelManager`
    // download progress) did exactly that and hung the UI. Observe state from
    // small, dedicated menu-item views instead (see `VADToggleMenuItem`,
    // `ThemeMenuItems`).
    private var eventManager = EventManager.shared
    /// Chat settings toggle: ⌘N starts a new chat in the frontmost chat
    /// window instead of opening a new window (see `NewChatShortcutSetting`).
    @AppStorage(NewChatShortcutSetting.defaultsKey)
    private var cmdNStartsNewChatInCurrentWindow: Bool = NewChatShortcutSetting.defaultValue

    var body: some SwiftUI.Scene {
        Settings {
            EmptyView()
        }
        .commands {
            fileMenuCommands
            fileMenuExtras
            settingsCommand
            aboutCommand
            findMenuCommands
            viewMenuCommands
            chatMenuCommands
            windowMenuCommands
            helpMenuCommands
        }
    }
}

/// Keep command validation out of the app's high-level scene body.
private struct WindowShortcut: ViewModifier {
    @ObservedObject private var availability = WindowShortcutAvailability.shared
    let command: AppShortcut

    func body(content: Content) -> some View {
        content
            .keyboardShortcut(command.keys.keyboardShortcut)
            .disabled(!availability.enabled.contains(command))
    }
}

// MARK: - Menu Commands

private extension osaurusApp {

    // MARK: File Menu

    var fileMenuCommands: some Commands {
        CommandGroup(replacing: .newItem) {
            // With the Chat setting on, ⌘N starts a new chat in the frontmost
            // window, staying in the current project (open project page or
            // the current chat's project) so a mid-project "out of context"
            // restart keeps its instructions, knowledge, and folder, and New
            // Window moves to ⇧⌘N. With it off, ⌘N is New Window.
            if cmdNStartsNewChatInCurrentWindow {
                Button {
                    Task { @MainActor in ChatWindowManager.shared.newChatTabInFrontmostWindow() }
                } label: {
                    MenuLabel(AppShortcut.newChat.title, AppMenuSymbol.newChat)
                }
                .keyboardShortcut(shortcut(.newChat))
            }

            Button {
                Task { @MainActor in ChatWindowManager.shared.newTabInFrontmostWindow() }
            } label: {
                MenuLabel(AppShortcut.newTab.title, AppMenuSymbol.newTab)
            }
            .keyboardShortcut(shortcut(.newTab))

            Button {
                Task { @MainActor in
                    ChatWindowManager.shared.createWindow()
                }
            } label: {
                MenuLabel(AppShortcut.newWindow.title, AppMenuSymbol.newWindow)
            }
            .keyboardShortcut(shortcut(.newWindow))

            Menu {
                AgentWindowMenuItems()
            } label: {
                MenuLabel(LCached("New Window with Agent"), AppMenuSymbol.newWindowWithAgent)
            }

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.reopenLastClosedTabInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.reopenClosedTab.title, AppMenuSymbol.reopenClosedTab)
            }
            .modifier(WindowShortcut(command: .reopenClosedTab))
        }
    }

    var fileMenuExtras: some Commands {
        CommandGroup(after: .newItem) {
            Divider()

            automationsMenu
            agentsMenu

            #if DEBUG
                Divider()

                Menu {
                    PromptLabMenu()
                } label: {
                    Text(verbatim: "Debug")
                }
            #endif
        }
    }

    // MARK: Edit ▸ Find

    var findMenuCommands: some Commands {
        CommandGroup(after: .textEditing) {
            Menu {
                Button {
                    Task { @MainActor in ChatWindowManager.shared.showFindInFocusedWindow() }
                } label: {
                    MenuLabel(AppShortcut.find.title, AppMenuSymbol.find)
                }
                .modifier(WindowShortcut(command: .find))

                Button {
                    Task { @MainActor in ChatWindowManager.shared.stepFindInFocusedWindow(by: 1) }
                } label: {
                    MenuLabel(AppShortcut.findNext.title, AppMenuSymbol.findNext)
                }
                .modifier(WindowShortcut(command: .findNext))

                Button {
                    Task { @MainActor in ChatWindowManager.shared.stepFindInFocusedWindow(by: -1) }
                } label: {
                    MenuLabel(AppShortcut.findPrevious.title, AppMenuSymbol.findPrevious)
                }
                .modifier(WindowShortcut(command: .findPrevious))

                Divider()

                Button {
                    Task { @MainActor in ChatWindowManager.shared.searchChatsInFocusedWindow() }
                } label: {
                    MenuLabel(AppShortcut.searchChats.title, AppMenuSymbol.searchChats)
                }
                .modifier(WindowShortcut(command: .searchChats))
            } label: {
                MenuLabel(LCached("Find"), AppMenuSymbol.find)
            }
        }
    }

    // MARK: Settings

    var settingsCommand: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button {
                openManagementTab(nil)
            } label: {
                MenuLabel(AppShortcut.settings.title, AppMenuSymbol.settings)
            }
            .keyboardShortcut(AppShortcut.settings.keys.keyboardShortcut)

            Button {
                openManagementTab(.agents)
            } label: {
                MenuLabel(LCached("Agents…"), AppMenuSymbol.agents)
            }

            Button {
                openManagementTab(.workflows)
            } label: {
                MenuLabel(LCached("Workflows…"), AppMenuSymbol.workflows)
            }
        }
    }

    // MARK: About

    var aboutCommand: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button {
                NSApp.orderFrontStandardAboutPanel(options: [
                    .applicationName: "Osaurus",
                    .applicationVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                        ?? "1.0",
                    .version: Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1",
                ])
            } label: {
                MenuLabel(LCached("About Osaurus"), AppMenuSymbol.about)
            }

            Button {
                Task { @MainActor in appDelegate.checkForUpdates() }
            } label: {
                MenuLabel(LCached("Check for Updates…"), AppMenuSymbol.checkForUpdates)
            }
        }
    }

    // MARK: View Menu

    var viewMenuCommands: some Commands {
        CommandGroup(after: .sidebar) {
            Button {
                Task { @MainActor in
                    ChatWindowManager.shared.toggleSidebarInFocusedWindow()
                }
            } label: {
                MenuLabel(AppShortcut.toggleSidebar.title, AppMenuSymbol.toggleSidebar)
            }
            .modifier(WindowShortcut(command: .toggleSidebar))

            Button {
                Task { @MainActor in ChatWindowManager.shared.toggleContextPanelInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.toggleContextPanel.title, AppMenuSymbol.toggleContextPanel)
            }
            .modifier(WindowShortcut(command: .toggleContextPanel))

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.goBackInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.back.title, AppMenuSymbol.back)
            }
            .modifier(WindowShortcut(command: .back))

            Divider()

            AppearanceMenuItems()
            if DevelopmentDesignInspector.isAvailable {
                Divider()
                Button {
                    Task { @MainActor in DevelopmentDesignInspector.show() }
                } label: {
                    MenuLabel("Live Design Inspector", AppMenuSymbol.designInspector)
                }
                .keyboardShortcut("d", modifiers: [.command, .option, .control])
            }
        }
    }

    // MARK: Chat Menu

    var chatMenuCommands: some Commands {
        CommandMenu(Text(verbatim: LCached("Chat"))) {
            Button {
                Task { @MainActor in ChatWindowManager.shared.stopGeneratingInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.stopGenerating.title, AppMenuSymbol.stopGenerating)
            }
            .modifier(WindowShortcut(command: .stopGenerating))

            Button {
                Task { @MainActor in ChatWindowManager.shared.focusMessageFieldInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.focusMessageField.title, AppMenuSymbol.focusMessageField)
            }
            .modifier(WindowShortcut(command: .focusMessageField))

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.cycleAgentInFocusedWindow(offset: 1) }
            } label: {
                MenuLabel(AppShortcut.nextAgent.title, AppMenuSymbol.nextAgent)
            }
            .modifier(WindowShortcut(command: .nextAgent))

            Button {
                Task { @MainActor in ChatWindowManager.shared.cycleAgentInFocusedWindow(offset: -1) }
            } label: {
                MenuLabel(AppShortcut.previousAgent.title, AppMenuSymbol.previousAgent)
            }
            .modifier(WindowShortcut(command: .previousAgent))

            Divider()

            VADToggleMenuItem()
        }
    }

    // MARK: Window Menu

    var windowMenuCommands: some Commands {
        CommandGroup(after: .windowList) {
            Divider()
            Button {
                Task { @MainActor in ChatWindowManager.shared.selectAdjacentTabInFocusedWindow(offset: 1) }
            } label: {
                MenuLabel(AppShortcut.showNextTab.title, AppMenuSymbol.nextTab)
            }
            .modifier(WindowShortcut(command: .showNextTab))

            Button {
                Task { @MainActor in ChatWindowManager.shared.selectAdjacentTabInFocusedWindow(offset: -1) }
            } label: {
                MenuLabel(AppShortcut.showPreviousTab.title, AppMenuSymbol.previousTab)
            }
            .modifier(WindowShortcut(command: .showPreviousTab))

            Divider()
            Button {
                openManagementTab(.models)
            } label: {
                MenuLabel(LCached("Models"), AppMenuSymbol.models)
            }
            Button {
                openManagementTab(.tools)
            } label: {
                MenuLabel(LCached("Tools"), AppMenuSymbol.tools)
            }
            Button {
                openManagementTab(.server)
            } label: {
                MenuLabel(LCached("Server"), AppMenuSymbol.server)
            }
        }
    }

    // MARK: Help Menu

    var helpMenuCommands: some Commands {
        CommandGroup(replacing: .help) {
            Button {
                Task { @MainActor in ChatWindowManager.shared.showHelpInFocusedWindow() }
            } label: {
                MenuLabel(AppShortcut.help.title, AppMenuSymbol.help)
            }
            .keyboardShortcut(shortcut(.help))

            Divider()

            linkButton(LCached("Website"), AppMenuSymbol.website, OsaurusWebLinks.website)
            linkButton(LCached("Documentation"), AppMenuSymbol.documentation, OsaurusWebLinks.docs)
            linkButton(LCached("Community"), AppMenuSymbol.community, OsaurusWebLinks.community)
            linkButton(LCached("Changelog"), AppMenuSymbol.changelog, OsaurusWebLinks.changelog)

            Divider()

            linkButton(LCached("Models"), AppMenuSymbol.modelLibrary, OsaurusWebLinks.models)
            linkButton(LCached("Model Helper"), AppMenuSymbol.modelHelper, OsaurusWebLinks.modelHelper)
            linkButton(LCached("Osaurus for iOS"), AppMenuSymbol.iOS, OsaurusWebLinks.iOS)

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.reportBugInFocusedWindow() }
            } label: {
                MenuLabel(LCached("Report a Bug…"), AppMenuSymbol.reportBug)
            }
            linkButton(LCached("Request a Feature"), AppMenuSymbol.requestFeature, OsaurusWebLinks.featureRequests)
            linkButton(LCached("Send Feedback"), AppMenuSymbol.sendFeedback, OsaurusWebLinks.supportForum)

            Divider()

            Button {
                Task { @MainActor in appDelegate.showKeyboardShortcuts() }
            } label: {
                MenuLabel(AppShortcut.keyboardShortcuts.title, AppMenuSymbol.keyboardShortcuts)
            }
            .keyboardShortcut(shortcut(.keyboardShortcuts))

            Button {
                Task { @MainActor in
                    appDelegate.showAcknowledgements()
                }
            } label: {
                MenuLabel(LCached("Acknowledgements…"), AppMenuSymbol.acknowledgements)
            }
        }
    }
}

// MARK: - Submenus

private extension osaurusApp {

    var automationsMenu: some View {
        Menu {
            ForEach(eventManager.events) { event in
                Button {
                    Task { @MainActor in
                        ManagementStateManager.shared.pendingEventEditId = event.id
                        openManagementTab(.automations)
                    }
                } label: {
                    MenuLabel(event.name, AppMenuSymbol.automations)
                }
            }

            if !eventManager.events.isEmpty {
                Divider()
            }

            Button {
                openManagementTab(.automations)
            } label: {
                MenuLabel(LCached("Manage Automations…"), AppMenuSymbol.manage)
            }
        } label: {
            MenuLabel(LCached("Automations"), AppMenuSymbol.automations)
        }
    }

    var agentsMenu: some View {
        Menu {
            AgentWindowMenuItems()

            Divider()

            Button {
                openManagementTab(.agents)
            } label: {
                MenuLabel(LCached("Manage Agents…"), AppMenuSymbol.manage)
            }
        } label: {
            MenuLabel(LCached("Agents"), AppMenuSymbol.agents)
        }
    }
}

/// Keep both agent lists current after creation, rename and deletion without
/// observing the manager from the App and rebuilding every command group.
private struct AgentWindowMenuItems: View {
    @ObservedObject private var agentManager = AgentManager.shared

    var body: some View {
        ForEach(agentManager.agents, id: \.id) { agent in
            Button {
                Task { @MainActor in
                    ChatWindowManager.shared.createWindow(agentId: agent.id)
                }
            } label: {
                MenuLabel(agent.displayName, AppMenuSymbol.agent)
            }
        }
    }
}

// MARK: - VAD Menu Item

/// Chat-menu Voice Detection toggle.
///
/// Owns its own (narrow) state so VAD / speech-model changes only invalidate
/// this menu item instead of the whole App `Commands` tree. It intentionally
/// does NOT observe `VADService` (whose `audioLevel` publishes per audio
/// buffer while listening) or the full `SpeechModelManager` (whose
/// `downloadStates` publish on every download-progress tick).
private struct VADToggleMenuItem: View {
    @State private var isVADEnabled: Bool = VADConfigurationStore.load().vadModeEnabled
    @State private var hasSelectedModel: Bool = SpeechModelManager.shared.selectedModel != nil

    var body: some View {
        Button {
            toggleVAD()
        } label: {
            MenuLabel(
                label,
                hasSelectedModel && isVADEnabled ? AppMenuSymbol.voiceDetectionOn : AppMenuSymbol.voiceDetectionOff
            )
        }
        .keyboardShortcut(AppShortcut.toggleVoiceDetection.keys.keyboardShortcut)
        .disabled(!hasSelectedModel)
        .onReceive(
            NotificationCenter.default.publisher(for: .voiceConfigurationChanged)
                .receive(on: RunLoop.main)
        ) { _ in
            let enabled = VADConfigurationStore.load().vadModeEnabled
            if enabled != isVADEnabled { isVADEnabled = enabled }
        }
        .onReceive(
            SpeechModelManager.shared.$selectedModelId
                .removeDuplicates()
                .receive(on: RunLoop.main)
        ) { _ in
            let hasModel = SpeechModelManager.shared.selectedModel != nil
            if hasModel != hasSelectedModel { hasSelectedModel = hasModel }
        }
    }

    private var label: String {
        guard hasSelectedModel else { return LCached("Toggle Voice Detection") }
        return isVADEnabled
            ? LCached("Disable Voice Detection") : LCached("Enable Voice Detection")
    }

    private func toggleVAD() {
        Task { @MainActor in
            let vadService = VADService.shared
            var config = VADConfigurationStore.load()
            let newState = !config.vadModeEnabled
            config.vadModeEnabled = newState
            VADConfigurationStore.save(config)
            isVADEnabled = newState
            vadService.loadConfiguration()

            do {
                if newState {
                    try await vadService.start()
                } else {
                    await vadService.stop()
                }
            } catch {
                if newState {
                    config.vadModeEnabled = false
                    VADConfigurationStore.save(config)
                    isVADEnabled = false
                    vadService.loadConfiguration()
                }
            }
        }
    }
}

// MARK: - Appearance Menu Items

/// View-menu Appearance submenu + font zoom items.
///
/// Observes `ThemeManager` locally so appearance changes only invalidate these
/// items rather than re-evaluating every App-level `Commands` builder.
private struct AppearanceMenuItems: View {
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        Menu {
            appearanceToggle(LCached("System"), AppMenuSymbol.appearanceSystem, mode: .system)
            appearanceToggle(LCached("Light"), AppMenuSymbol.appearanceLight, mode: .light)
            appearanceToggle(LCached("Dark"), AppMenuSymbol.appearanceDark, mode: .dark)
        } label: {
            MenuLabel(LCached("Appearance"), AppMenuSymbol.appearance)
        }
        .disabled(themeManager.isAppearanceLocked)

        Menu {
            ForEach(themeManager.selectableThemes) { document in
                Toggle(
                    isOn: Binding(
                        get: { themeManager.selectedThemeId == document.id },
                        set: { if $0 { themeManager.setActiveTheme(document.id) } }
                    )
                ) {
                    Text(verbatim: document.name)
                }
            }
            Divider()
            Button {
                themeManager.showThemesPage()
            } label: {
                MenuLabel(LCached("Themes…"), AppMenuSymbol.themes)
            }
        } label: {
            MenuLabel(LCached("Theme"), AppMenuSymbol.theme)
        }

        Divider()

        Button {
            themeManager.zoomFontIn()
        } label: {
            MenuLabel(AppShortcut.zoomIn.title, AppMenuSymbol.zoomIn)
        }
        .keyboardShortcut(AppShortcut.zoomIn.keys.keyboardShortcut)
        .disabled(!themeManager.canZoomFontIn)

        Button {
            themeManager.zoomFontOut()
        } label: {
            MenuLabel(AppShortcut.zoomOut.title, AppMenuSymbol.zoomOut)
        }
        .keyboardShortcut(AppShortcut.zoomOut.keys.keyboardShortcut)
        .disabled(!themeManager.canZoomFontOut)

        Button {
            themeManager.resetFontScale()
        } label: {
            MenuLabel(AppShortcut.actualSize.title, AppMenuSymbol.actualSize)
        }
        .keyboardShortcut(AppShortcut.actualSize.keys.keyboardShortcut)
        .disabled(themeManager.isDefaultFontScale)
    }

    private func appearanceToggle(_ title: String, _ symbol: String, mode: AppearanceMode) -> some View {
        Toggle(
            isOn: Binding(
                get: { themeManager.effectiveAppearanceMode == mode },
                set: { if $0 { themeManager.setAppearanceMode(mode) } }
            )
        ) {
            MenuLabel(title, symbol)
        }
    }
}

// MARK: - Menu Label

/// A menu item's title with its SF Symbol. macOS 26 and later draws the
/// symbol; earlier versions show the title alone. macOS 27 hides menu
/// symbols unless the label style asks for the icon.
private struct MenuLabel: View {
    let title: String
    let symbol: String

    init(_ title: String, _ symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    var body: some View {
        Label {
            Text(verbatim: title)
        } icon: {
            Image(systemName: symbol)
        }
        .labelStyle(.titleAndIcon)
    }
}

// MARK: - Utilities

private extension osaurusApp {

    /// The menu binding for `command` under the current ⌘N setting.
    func shortcut(_ command: AppShortcut) -> KeyboardShortcut? {
        command.keyboardShortcut(cmdNStartsNewChat: cmdNStartsNewChatInCurrentWindow)
    }

    func openManagementTab(_ tab: ManagementTab?) {
        Task { @MainActor in
            AppDelegate.shared?.showManagementWindow(initialTab: tab)
        }
    }

    /// Opens `string` in its default handler app without blocking the main thread.
    ///
    /// `NSWorkspace.shared.open(_:)` is synchronous: it waits on a LaunchServices
    /// mach reply until the handler (usually the browser) has launched. Called from
    /// a Help menu action on the main thread, that froze the UI for 3+ seconds on a
    /// cold launch (Sentry APPLE-MACOS-3V1, same cause as APPLE-MACOS-36N). The
    /// completion-handler variant returns immediately.
    func linkButton(_ title: String, _ symbol: String, _ url: URL) -> some View {
        Button {
            openURL(url)
        } label: {
            MenuLabel(title, symbol)
        }
    }

    func openURL(_ url: URL) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            if let error {
                NSLog("[osaurus] Failed to open URL %@: %@", url.absoluteString, error.localizedDescription)
            }
        }
    }
}
