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

    enum Problem: Equatable {
        /// The sync store didn't open (Data & Storage → Stores Needing Attention has Retry).
        case notOpened
        /// A database of chats waits for its recovery phrase (the Devices page asks for it).
        case setAside
    }

    static func problem(openError: String?, waitingDatabases: Int) -> Problem? {
        if openError != nil { return .notOpened }
        if waitingDatabases > 0 { return .setAside }
        return nil
    }

    var body: some View {
        if let problem = Self.problem(openError: status.openError, waitingDatabases: status.waitingDatabases.count) {
            Button { Self.open(problem) } label: {
                InlineBanner(kind: .warning, title: Self.title(problem), caption: Self.caption(problem))
            }
            .buttonStyle(.plain)
            .padding(.bottom, theme.space.s8)
        }
    }

    static func title(_ problem: Problem) -> String {
        switch problem {
        case .notOpened: L("Your chats couldn't be opened")
        case .setAside: L("Some chats are waiting for a recovery phrase")
        }
    }

    static func caption(_ problem: Problem) -> String {
        switch problem {
        case .notOpened: L("Nothing was deleted. Open Data & Storage to retry.")
        case .setAside: L("Nothing was deleted. Open Devices to unlock them.")
        }
    }

    static func open(_ problem: Problem) {
        switch problem {
        case .notOpened:
            ManagementStateManager.shared.privacySubTabRequest = PrivacyTab.storage.rawValue
            AppDelegate.shared?.showManagementWindow(initialTab: .privacy)
        case .setAside:
            AppDelegate.shared?.showManagementWindow(initialTab: .devices)
        }
    }
}
