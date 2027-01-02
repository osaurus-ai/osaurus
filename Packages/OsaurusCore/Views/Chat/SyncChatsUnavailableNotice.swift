//
//  SyncChatsUnavailableNotice.swift
//  osaurus
//
//  The chat sidebar's notice when the synced chats can't be read: the sync
//  store didn't open, or a database of chats was set aside to wait for a
//  recovery phrase. Without it the sidebar only looks empty, as if the
//  history were gone.
//

import SwiftUI

struct SyncChatsUnavailableNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var status = SyncStatusModel.shared
    @ObservedObject private var update = SyncStoreUpdate.shared

    enum Problem: Equatable {
        /// The sync store didn't open (Data & Storage → Stores Needing Attention has Retry).
        case notOpened
        /// The sync store is from a newer version of Osaurus.
        case needsUpdate
        /// The chats are being updated, which shows none of them for a while.
        case updating
        /// Their update didn't go through: they can only be read.
        case notUpdated
        /// The person went back to an earlier version, and opened this one again: they can only be read.
        case wentBack
        /// A database of chats waits for its recovery phrase (the Devices page asks for it).
        case setAside
    }

    static func problem(
        openError: String?, needsUpdate: Bool = false, waitingDatabases: Int, update: SyncStoreUpdate.State = .none
    ) -> Problem? {
        switch update {
        case .running: return .updating
        case .failed(let failure): return failure.wentBack ? .wentBack : .notUpdated
        case .noRoom: return .notUpdated
        case .none, .done: break
        }
        if openError != nil { return needsUpdate ? .needsUpdate : .notOpened }
        if waitingDatabases > 0 { return .setAside }
        return nil
    }

    var body: some View {
        if let problem = Self.problem(
            openError: status.openError, needsUpdate: status.openNeedsUpdate,
            waitingDatabases: status.waitingDatabases.count, update: update.state)
        {
            Button { Self.open(problem) } label: {
                InlineBanner(kind: problem == .updating ? .info : .warning, title: Self.title(problem), caption: Self.caption(problem))
            }
            .buttonStyle(.plain)
            .padding(.bottom, theme.space.s8)
        }
    }

    static func title(_ problem: Problem) -> String {
        switch problem {
        case .notOpened: L("Your chats couldn't be opened")
        case .needsUpdate: L("Update Osaurus to open your chats")
        case .updating: L("Updating your chats")
        case .notUpdated, .wentBack: L("Your chats can only be read for now")
        case .setAside: L("Some chats are waiting for a recovery phrase")
        }
    }

    static func caption(_ problem: Problem) -> String {
        switch problem {
        case .notOpened: L("Nothing was deleted. Open Data & Storage to retry.")
        case .needsUpdate: L("A newer version saved them. Nothing was deleted. Click to update.")
        case .updating: L("They show when it's done. Click to see how far it is.")
        case .notUpdated: L("Their update didn't finish. Click to see what you can do.")
        case .wentBack: L("You went back to an earlier version. Click to see what you can do.")
        case .setAside: L("Nothing was deleted. Open Devices to unlock them.")
        }
    }

    static func open(_ problem: Problem) {
        switch problem {
        case .notOpened:
            ManagementStateManager.shared.privacySubTabRequest = PrivacyTab.storage.rawValue
            AppDelegate.shared?.showManagementWindow(initialTab: .privacy)
        case .needsUpdate:
            AppDelegate.shared?.checkForUpdates()
        case .updating, .notUpdated, .wentBack:
            SyncUpdateWindow.show()
        case .setAside:
            AppDelegate.shared?.showManagementWindow(initialTab: .devices)
        }
    }
}
