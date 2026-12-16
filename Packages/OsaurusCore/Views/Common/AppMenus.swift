//
//  AppMenus.swift
//  osaurus
//
//  The Osaurus menu's Instance and Developer submenus. They live here
//  rather than in the app target because they call package-internal
//  actions. docs/DEVELOPER_MENU.md explains the Developer menu's conditions.
//

import OsaurusRepository
import SwiftUI

// MARK: - Instance

/// Osaurus ▸ Instance: switch, create, rename, reset, delete, reveal. The
/// same actions as the Dock menu's Instance submenu.
public struct InstanceMenu: View {
    @State private var document = InstanceMenu.loadDocument()

    public init() {}

    public var body: some View {
        if InstanceActions.isAvailable {
            let currentId = InstanceActions.currentInstanceId
            Menu {
                ForEach(instanceIds, id: \.self) { id in
                    Toggle(
                        isOn: Binding(
                            get: { id == currentId },
                            set: { if $0 { perform { InstanceActions.confirmSwitch(to: id) } } }
                        )
                    ) {
                        Text(verbatim: InstanceActions.displayName(of: id, in: document))
                    }
                    .settingsCheckbox()
                }

                Divider()

                actionButton(LCached("New Instance…"), AppMenuSymbol.newInstance) { InstanceActions.promptCreate() }
                if currentId != InstanceRegistry.defaultInstanceId {
                    actionButton(LCached("Rename This Instance…"), AppMenuSymbol.renameInstance) {
                        InstanceActions.promptRenameCurrent()
                    }
                    actionButton(LCached("Reset This Instance…"), AppMenuSymbol.resetInstance) {
                        InstanceActions.confirmResetCurrent()
                    }
                }
                if let instances = document?.instances, !instances.isEmpty {
                    Menu {
                        ForEach(instances, id: \.id) { instance in
                            Button {
                                perform { InstanceActions.confirmDelete(instance.id) }
                            } label: {
                                Text(verbatim: instance.name)
                            }
                        }
                    } label: {
                        MenuLabel(LCached("Delete Instance"), AppMenuSymbol.deleteInstance)
                    }
                }

                Divider()

                actionButton(LCached("Show Instance in Finder"), AppMenuSymbol.showInFinder) {
                    InstanceActions.revealCurrentInFinder()
                }
            } label: {
                MenuLabel(
                    L("Instance: \(InstanceActions.displayName(of: currentId, in: document))"),
                    AppMenuSymbol.instance
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: InstanceActions.changed).receive(on: RunLoop.main)) {
                _ in document = Self.loadDocument()
            }
        }
    }

    private var instanceIds: [String] {
        [InstanceRegistry.defaultInstanceId] + (document?.instances.map(\.id) ?? [])
    }

    private func actionButton(_ title: String, _ symbol: String, _ action: @escaping @MainActor () -> Void)
        -> some View
    {
        Button {
            perform(action)
        } label: {
            MenuLabel(title, symbol)
        }
    }

    /// Alerts run after the menu closes, not inside its tracking loop.
    private func perform(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in action() }
    }

    private static func loadDocument() -> OsaurusInstanceRegistryDocument? {
        (try? InstanceRegistry.load()) ?? nil
    }
}

// MARK: - Developer

/// Osaurus ▸ Developer. Shown in every development build, and in
/// design-inspector builds with only Live Design Inspector; never in other
/// builds. Each item may add a condition of its own (see
/// docs/DEVELOPER_MENU.md). Item titles stay in English: these are tools for
/// testing Osaurus.
public struct DeveloperMenu: View {
    #if DEBUG
        @AppStorage(OnboardingChoreography.speedKey) private var pace: Double = 1
        @AppStorage(OnboardingScene.hourOverrideKey) private var sceneHour: Int?
    #endif

    public init() {}

    public var body: some View {
        if DeveloperCondition.developmentBuild.isMet || DeveloperCondition.designInspectorBuild.isMet {
            Menu {
                #if DEBUG
                    developerButton("Reset Onboarding", AppMenuSymbol.resetOnboarding) {
                        AppDelegate.shared?.developerResetOnboarding()
                    }
                    developerButton("Replay Onboarding Intro", AppMenuSymbol.replayOnboarding) {
                        AppDelegate.shared?.developerReplayOnboarding()
                    }
                    Menu {
                        paceToggle("1×", 1)
                        paceToggle("0.25×", 0.25)
                    } label: {
                        MenuLabel("Onboarding Pace", AppMenuSymbol.onboardingPace)
                    }
                    Menu {
                        sceneToggle("Clock", nil)
                        Divider()
                        sceneToggle("Morning", 8)
                        sceneToggle("Day", 13)
                        sceneToggle("Evening", 19)
                        sceneToggle("Night", 23)
                    } label: {
                        MenuLabel("Onboarding Scene", AppMenuSymbol.onboardingScene)
                    }

                    Divider()

                    developerButton("Reset Announcements & Fetch", AppMenuSymbol.announcements) {
                        AppDelegate.shared?.developerResetAnnouncements()
                    }
                    developerButton("Reset & Test Import History Prompt", AppMenuSymbol.importHistory) {
                        AppDelegate.shared?.developerResetImportHistoryPrompt()
                    }
                #endif

                if DeveloperCondition.designInspectorBuild.isMet {
                    #if DEBUG
                        Divider()
                    #endif
                    developerButton("Live Design Inspector", AppMenuSymbol.designInspector) {
                        DevelopmentDesignInspector.show()
                    }
                    .keyboardShortcut("d", modifiers: [.command, .option, .control])
                }
            } label: {
                MenuLabel(LCached("Developer"), AppMenuSymbol.developer)
            }
        }
    }

    private func developerButton(_ title: String, _ symbol: String, _ action: @escaping @MainActor () -> Void)
        -> some View
    {
        Button {
            Task { @MainActor in action() }
        } label: {
            MenuLabel(title, symbol)
        }
    }

    #if DEBUG
        private func paceToggle(_ title: String, _ value: Double) -> some View {
            Toggle(isOn: Binding(get: { pace == value }, set: { if $0 { pace = value } })) {
                Text(verbatim: title)
            }
            .settingsCheckbox()
        }

        private func sceneToggle(_ title: String, _ hour: Int?) -> some View {
            Toggle(isOn: Binding(get: { sceneHour == hour }, set: { if $0 { sceneHour = hour } })) {
                Text(verbatim: title)
            }
            .settingsCheckbox()
        }
    #endif
}
