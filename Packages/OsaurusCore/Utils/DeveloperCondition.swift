//
//  DeveloperCondition.swift
//  osaurus
//
//  The conditions that decide which Osaurus ▸ Developer items show.
//  docs/DEVELOPER_MENU.md lists them and the items that use each one.
//

import Foundation

public enum DeveloperCondition: CaseIterable, Sendable {
    /// The Developer Tools switch in the Settings sidebar is on. Required for
    /// the whole Developer menu.
    case developerSwitch
    /// Built from Xcode (`DEBUG`). Required for the whole Developer menu.
    case developmentBuild
    /// A nightly build (`1.0.18-nightly.4312`).
    case nightlyBuild
    /// The update channel is Beta or Nightly.
    case betaOrNightlyChannel
    /// A design-inspector build (`OSAURUS_DESIGN_INSPECTOR`), with its own
    /// app identity and isolated data.
    case designInspectorBuild

    public var isMet: Bool {
        switch self {
        case .developerSwitch:
            return SidebarSectionExpansion.isDeveloperToolsOn
        case .developmentBuild:
            #if DEBUG
                return true
            #else
                return false
            #endif
        case .nightlyBuild:
            return UpdateChannel.isNightlyBuild(Self.appVersion)
        case .betaOrNightlyChannel:
            return UpdateChannel.stored(in: .standard, appVersion: Self.appVersion) != .stable
        case .designInspectorBuild:
            return DevelopmentDesignInspector.isAvailable
        }
    }

    private static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }
}
