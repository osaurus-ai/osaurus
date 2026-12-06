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
                    Text(verbatim: AppShortcut.newChat.title)
                }
                .keyboardShortcut(shortcut(.newChat))
            }

            Button {
                Task { @MainActor in ChatWindowManager.shared.newTabInFrontmostWindow() }
            } label: {
                Text(verbatim: AppShortcut.newTab.title)
            }
            .keyboardShortcut(shortcut(.newTab))

            Button {
                Task { @MainActor in
                    ChatWindowManager.shared.createWindow()
                }
            } label: {
                Text(verbatim: AppShortcut.newWindow.title)
            }
            .keyboardShortcut(shortcut(.newWindow))

            Menu {
                AgentWindowMenuItems()
            } label: {
                Text(verbatim: LCached("New Window with Agent"))
            }

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.reopenLastClosedTabInFocusedWindow() }
            } label: {
                Text(verbatim: AppShortcut.reopenClosedTab.title)
            }
            .keyboardShortcut(shortcut(.reopenClosedTab))
        }
    }

    var fileMenuExtras: some Commands {
        CommandGroup(after: .newItem) {
            Divider()

            automationsMenu
            agentsMenu
        }
    }

    // MARK: Edit ▸ Find

    var findMenuCommands: some Commands {
        CommandGroup(after: .textEditing) {
            Menu {
                Button {
                    Task { @MainActor in ChatWindowManager.shared.showFindInFocusedWindow() }
                } label: {
                    Text(verbatim: AppShortcut.find.title)
                }
                .keyboardShortcut(shortcut(.find))

                Button {
                    Task { @MainActor in ChatWindowManager.shared.stepFindInFocusedWindow(by: 1) }
                } label: {
                    Text(verbatim: AppShortcut.findNext.title)
                }
                .keyboardShortcut(shortcut(.findNext))

                Button {
                    Task { @MainActor in ChatWindowManager.shared.stepFindInFocusedWindow(by: -1) }
                } label: {
                    Text(verbatim: AppShortcut.findPrevious.title)
                }
                .keyboardShortcut(shortcut(.findPrevious))

                Divider()

                Button {
                    Task { @MainActor in ChatWindowManager.shared.searchChatsInFocusedWindow() }
                } label: {
                    Text(verbatim: AppShortcut.searchChats.title)
                }
                .keyboardShortcut(shortcut(.searchChats))
            } label: {
                Text(verbatim: LCached("Find"))
            }
        }
    }

    // MARK: Settings

    var settingsCommand: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button {
                openManagementTab(nil)
            } label: {
                Text(verbatim: AppShortcut.settings.title)
            }
            .keyboardShortcut(AppShortcut.settings.keys.keyboardShortcut)

            Button {
                openManagementTab(.agents)
            } label: {
                Text(verbatim: LCached("Agents…"))
            }

            Button {
                openManagementTab(.workflows)
            } label: {
                Text(verbatim: LCached("Workflows…"))
            }

            Button {
                Task { @MainActor in SetUpOsaurusCommand.run() }
            } label: {
                Text(verbatim: LCached("Set Up Osaurus…"))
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
                Text(verbatim: LCached("About Osaurus"))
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
                Text(verbatim: AppShortcut.toggleSidebar.title)
            }
            .keyboardShortcut(shortcut(.toggleSidebar))

            Button {
                Task { @MainActor in ChatWindowManager.shared.toggleContextPanelInFocusedWindow() }
            } label: {
                Text(verbatim: AppShortcut.toggleContextPanel.title)
            }
            .keyboardShortcut(shortcut(.toggleContextPanel))

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.goBackInFocusedWindow() }
            } label: {
                Text(verbatim: AppShortcut.back.title)
            }
            .keyboardShortcut(shortcut(.back))

            Divider()

            AppearanceMenuItems()
            if DevelopmentDesignInspector.isAvailable {
                Divider()
                Button("Live Design Inspector") { Task { @MainActor in DevelopmentDesignInspector.show() } }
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
                Text(verbatim: AppShortcut.stopGenerating.title)
            }
            .keyboardShortcut(shortcut(.stopGenerating))

            Button {
                Task { @MainActor in ChatWindowManager.shared.focusMessageFieldInFocusedWindow() }
            } label: {
                Text(verbatim: AppShortcut.focusMessageField.title)
            }
            .keyboardShortcut(shortcut(.focusMessageField))

            Divider()

            Button {
                Task { @MainActor in ChatWindowManager.shared.cycleAgentInFocusedWindow(offset: 1) }
            } label: {
                Text(verbatim: AppShortcut.nextAgent.title)
            }
            .keyboardShortcut(shortcut(.nextAgent))

            Button {
                Task { @MainActor in ChatWindowManager.shared.cycleAgentInFocusedWindow(offset: -1) }
            } label: {
                Text(verbatim: AppShortcut.previousAgent.title)
            }
            .keyboardShortcut(shortcut(.previousAgent))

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
                Text(verbatim: AppShortcut.showNextTab.title)
            }
            .keyboardShortcut(shortcut(.showNextTab))

            Button {
                Task { @MainActor in ChatWindowManager.shared.selectAdjacentTabInFocusedWindow(offset: -1) }
            } label: {
                Text(verbatim: AppShortcut.showPreviousTab.title)
            }
            .keyboardShortcut(shortcut(.showPreviousTab))

            Divider()
            Button {
                openManagementTab(.models)
            } label: {
                Text(verbatim: LCached("Models"))
            }
            Button {
                openManagementTab(.tools)
            } label: {
                Text(verbatim: LCached("Tools"))
            }
            Button {
                openManagementTab(.server)
            } label: {
                Text(verbatim: LCached("Server"))
            }
        }
    }

    // MARK: Help Menu

    var helpMenuCommands: some Commands {
        CommandGroup(replacing: .help) {
            Button {
                openURL("https://docs.osaurus.ai/")
            } label: {
                Text(verbatim: AppShortcut.help.title)
            }
            .keyboardShortcut(shortcut(.help))

            Button {
                Task { @MainActor in appDelegate.showKeyboardShortcuts() }
            } label: {
                Text(verbatim: AppShortcut.keyboardShortcuts.title)
            }
            .keyboardShortcut(shortcut(.keyboardShortcuts))

            Divider()

            Button {
                openURL("https://docs.osaurus.ai/")
            } label: {
                Text(verbatim: LCached("Documentation"))
            }

            Button {
                openURL("https://discord.gg/osaurus")
            } label: {
                Text(verbatim: LCached("Discord Community"))
            }

            Button {
                openURL("https://github.com/osaurus-ai/osaurus/issues/new")
            } label: {
                Text(verbatim: LCached("Report an Issue…"))
            }

            Divider()

            Button {
                Task { @MainActor in
                    appDelegate.showAcknowledgements()
                }
            } label: {
                Text(verbatim: LCached("Acknowledgements…"))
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
                    Text(verbatim: event.name)
                }
            }

            if !eventManager.events.isEmpty {
                Divider()
            }

            Button {
                openManagementTab(.automations)
            } label: {
                Text(verbatim: LCached("Manage Automations…"))
            }
        } label: {
            Text(verbatim: LCached("Automations"))
        }
    }

    var agentsMenu: some View {
        Menu {
            AgentWindowMenuItems()

            Divider()

            Button {
                openManagementTab(.agents)
            } label: {
                Text(verbatim: LCached("Manage Agents…"))
            }
        } label: {
            Text(verbatim: LCached("Agents"))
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
                Text(verbatim: agent.displayName)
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
        Button(label) {
            toggleVAD()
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
    /// Same key as Settings → Chat → Chat Width, so the menu and the picker
    /// always agree.
    @AppStorage(ChatColumnWidthSetting.defaultsKey) private var chatColumnWidth: ChatColumnWidth =
        ChatColumnWidthSetting.defaultValue

    var body: some View {
        Menu {
            appearanceButton(LCached("System"), mode: .system)
            appearanceButton(LCached("Light"), mode: .light)
            appearanceButton(LCached("Dark"), mode: .dark)
        } label: {
            Text(verbatim: LCached("Appearance"))
        }
        .disabled(themeManager.isAppearanceLocked)

        Menu {
            ForEach(themeManager.selectableThemes) { document in
                Button {
                    themeManager.setActiveTheme(document.id)
                } label: {
                    HStack {
                        Text(verbatim: document.name)
                        if themeManager.selectedThemeId == document.id {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
            Divider()
            Button {
                themeManager.showThemesPage()
            } label: {
                Text(verbatim: LCached("Themes…"))
            }
        } label: {
            Text(verbatim: LCached("Theme"))
        }

        Menu {
            ForEach(ChatColumnWidth.allCases, id: \.self) { choice in
                Button {
                    chatColumnWidth = choice
                } label: {
                    HStack {
                        Text(verbatim: LCached(choice.label))
                        if chatColumnWidth == choice {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Text(verbatim: LCached("Chat Width"))
        }

        Divider()

        Button {
            themeManager.zoomFontIn()
        } label: {
            Text(verbatim: AppShortcut.zoomIn.title)
        }
        .keyboardShortcut(AppShortcut.zoomIn.keys.keyboardShortcut)
        .disabled(!themeManager.canZoomFontIn)

        Button {
            themeManager.zoomFontOut()
        } label: {
            Text(verbatim: AppShortcut.zoomOut.title)
        }
        .keyboardShortcut(AppShortcut.zoomOut.keys.keyboardShortcut)
        .disabled(!themeManager.canZoomFontOut)

        Button {
            themeManager.resetFontScale()
        } label: {
            Text(verbatim: AppShortcut.actualSize.title)
        }
        .keyboardShortcut(AppShortcut.actualSize.keys.keyboardShortcut)
        .disabled(themeManager.isDefaultFontScale)
    }

    private func appearanceButton(_ title: String, mode: AppearanceMode) -> some View {
        Button {
            themeManager.setAppearanceMode(mode)
        } label: {
            HStack {
                Text(verbatim: title)
                if themeManager.effectiveAppearanceMode == mode {
                    Spacer()
                    Image(systemName: "checkmark")
                }
            }
        }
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
    func openURL(_ string: String) {
        guard let url = URL(string: string) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open(url, configuration: configuration) { _, error in
            if let error {
                NSLog("[osaurus] Failed to open URL %@: %@", url.absoluteString, error.localizedDescription)
            }
        }
    }
}
