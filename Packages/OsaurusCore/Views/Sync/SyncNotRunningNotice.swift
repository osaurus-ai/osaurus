//
//  SyncNotRunningNotice.swift
//  osaurus
//
//  Why sync didn't open, on the Devices page.
//

import SwiftUI

/// Why sync isn't running, with what helps: an update when a newer version saved the chats, else another try.
struct SyncNotRunningNotice: View {
    let error: String
    let needsUpdate: Bool
    let onRetry: () -> Void

    var body: some View {
        SettingsCallout(
            icon: needsUpdate ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill",
            title: needsUpdate ? "Update Osaurus to Open Your Chats" : "Sync Isn't Running",
            message: error,
            tone: needsUpdate ? .warning : .error
        ) {
            if needsUpdate {
                SettingsButton(.primary, "Check for Updates") { AppDelegate.shared?.checkForUpdates() }
            } else {
                SettingsButton(.secondary, "Try again", action: onRetry)
            }
        }
    }
}
