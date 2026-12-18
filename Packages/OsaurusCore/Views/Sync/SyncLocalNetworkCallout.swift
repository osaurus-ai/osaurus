//
//  SyncLocalNetworkCallout.swift
//  osaurus
//
//  What Developer Tools → Sync, the Devices page and the pairing code say
//  when macOS blocks Osaurus from the local network
//  (`SyncStatusModel.localNetworkNotice`). Nothing when access is allowed or
//  not known.
//

import SwiftUI

struct SyncLocalNetworkCallout: View {
    @ObservedObject var model: SyncStatusModel
    /// Beside the pairing code only the blocked Same Network matters: Anywhere pairs anyway.
    var sameNetworkOnly = false

    var body: some View {
        switch model.localNetworkNotice {
        case .none:
            EmptyView()
        case .sameNetworkBlocked:
            SettingsCallout(
                icon: "wifi.slash",
                title: "Local Network Access Is Off",
                message: "macOS is blocking Osaurus from your local network, so Same Network can't find your other devices. Turn on Osaurus in System Settings → Privacy & Security → Local Network, or use Anywhere (Beta).",
                tone: .warning
            ) {
                SettingsButton(.primary, "Use Anywhere") { model.setNetworkMode(.anywhere) }
                SettingsButton(.secondary, "Open System Settings") { model.openLocalNetworkSettings() }
            }
        case .connectingThroughServers:
            if !sameNetworkOnly {
                SettingsCallout(
                    icon: "wifi.exclamationmark",
                    title: "Devices Connect Through Osaurus Servers",
                    message: "macOS is blocking Osaurus from your local network, so devices nearby sync through Osaurus servers instead of directly, which is slower. Chats stay end-to-end encrypted. To connect directly, turn on Osaurus in System Settings → Privacy & Security → Local Network.",
                    tone: .info
                ) {
                    SettingsButton(.secondary, "Open System Settings") { model.openLocalNetworkSettings() }
                }
            }
        }
    }
}
