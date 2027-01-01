//
//  SyncGoBackCard.swift
//  osaurus
//
//  On the Devices page: an update of the synced chats that didn't go
//  through, and, while the copy from before an update is kept, the way back
//  to the earlier version of Osaurus.
//

import OsaurusSync
import SwiftUI

/// The chats wait for their update. Its window says why and what to do.
struct SyncUpdateWaitingNotice: View {
    let state: SyncStoreUpdate.State

    var body: some View {
        SettingsCallout(
            icon: "exclamationmark.triangle.fill",
            title: SyncUpdateView.title(state),
            message: SyncUpdateView.paragraphs(state).joined(separator: " "),
            verbatimMessage: true,
            tone: .warning
        ) {
            SettingsButton(.primary, "Show Options") { SyncUpdateWindow.show() }
        }
    }
}

struct SyncGoBackCard: View {
    let isOpen: Bool
    /// An account on version 2 can't go back, so it isn't offered there.
    let isVersion2: Bool
    let onError: (String) -> Void

    @State private var backup: UpdateBackup?
    @State private var isGoingBack = false

    var body: some View {
        // A container that is always there, so the copy is looked for while there is none.
        VStack(spacing: 0) {
            if let backup, !isVersion2 {
                SettingsCallout(
                    icon: "clock.arrow.circlepath",
                    title: "Your Chats Were Updated",
                    message: String(
                        format: L("A copy from before is kept on this Mac until %@. If something looks wrong, you can go back to the earlier version."),
                        Self.date(backup.expiresMs)),
                    verbatimMessage: true,
                    tone: .info
                ) {
                    SettingsButton(.secondary, "Go Back…", isLoading: isGoingBack) { goBack(backup) }
                        .disabled(isGoingBack)
                }
            }
        }
        .settingsLandingAnchor("settings.sync.goBack")
        .task(id: isOpen) {
            backup = await Task.detached { try? SyncService.shared.core?.updateBackup() }.value
        }
    }

    private static func date(_ ms: UInt64) -> String {
        Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .long, time: .omitted)
    }

    /// What happens next, for a confirmation.
    static func steps(_ installer: SyncEarlierVersion.Installer?) -> String {
        guard let installer else {
            return L("Osaurus opens the page with its earlier versions and quits. Download the version you had before and drag it to Applications, replacing this one.")
        }
        let steps = String(
            format: L("Osaurus downloads version %@, opens it and quits. Drag Osaurus to Applications, replacing this one. It won't offer this update again, only a newer one."),
            installer.version)
        guard let previous = SyncEarlierVersion.previous, previous != installer else { return steps }
        return String(format: L("Version %@, which you had before, isn't available anymore."), previous.version) + " " + steps
    }

    private func goBack(_ backup: UpdateBackup) {
        let lost = String(
            format: L("Your chats go back to how they were on %@. What you wrote since then comes back from your other devices. What was only on this Mac and hadn't synced won't be there. It is kept on this Mac, and not deleted."),
            Self.date(backup.madeMs))
        isGoingBack = true
        Task { @MainActor in
            defer { isGoingBack = false }
            let installer = await SyncEarlierVersion.available()
            guard
                SyncAccountActions.confirm(
                    L("Go back to the earlier version?"), lost + "\n\n" + Self.steps(installer), action: L("Go Back"))
            else { return }
            do { try await SyncEarlierVersion.goBack(to: installer) } catch { onError(error.syncUserMessage) }
        }
    }
}
