//
//  SyncMoveSheet.swift
//  osaurus
//
//  Move to a New Account: what it does to this Mac, its chats and the other
//  devices, then the owner check and the move. Where the core says that the
//  account may be left without its main device, it asks a second time. The
//  new recovery phrase and what comes next are on the Devices page
//  (`SyncPhraseAfterLeaving`, `SyncUpgradeCard`).
//

import OsaurusSync
import SwiftUI

struct SyncMoveSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onClose: () -> Void

    private enum Step { case explain, withoutMain }
    @State private var step: Step = .explain
    @State private var error: String?

    var body: some View {
        SettingsSheet(
            icon: "arrow.right.circle",
            title: "Move to a New Account",
            width: SettingsSheetWidth.regular,
            primary: .init(
                label: step == .explain ? "Move…" : "Move Anyway",
                isEnabled: !account.isLeaving && !status.recoveryAvailable,
                isLoading: account.isLeaving,
                handler: step == .explain ? start : { move(withoutMain: true) }),
            secondary: .init(label: "Cancel", isEnabled: !account.isLeaving, handler: onClose),
            onClose: onClose
        ) {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                switch step {
                case .explain: explanation
                case .withoutMain: withoutMain
                }
                if let error {
                    SettingsCallout(
                        icon: "exclamationmark.circle.fill", title: "This Mac Didn't Move", message: error,
                        verbatimMessage: true, tone: .error)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .interactiveDismissDisabled(account.isLeaving)
        .environment(\.theme, theme)
    }

    @ViewBuilder
    private var explanation: some View {
        if status.recoveryAvailable {
            SettingsCallout(
                icon: "key.horizontal.fill", title: "Enter Your Recovery Phrase First",
                message: "Some chats on this Mac wait for a recovery phrase, and moving would lock them. Enter it on the Devices page, then move.",
                tone: .warning)
        } else if !account.isOffered {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill", title: "This Mac Can't Start the New Account",
                message: "This version of Osaurus can't join one on version 2 either, only an account that isn't on version 2. Wait for a version that can before you move.",
                tone: .warning)
        }
        SettingsGroup {
            SettingsRow(
                title: "Your chats stay on this Mac",
                description: "The ones that synced can only be read, until you move them into the new account one by one.",
                leading: { SettingsIconTile(icon: "bubble.left.and.bubble.right") }
            ) { EmptyView() }
            SettingsRow(
                title: "Your other devices stay behind",
                description: "Move each one you still have in the same way. One of them starts the new account and the others join it.",
                leading: { SettingsIconTile(icon: "laptopcomputer.and.iphone") }
            ) { EmptyView() }
            SettingsRow(
                title: "The old account isn't told",
                description: "It goes on listing this Mac until someone removes it there.",
                leading: { SettingsIconTile(icon: "list.bullet") }
            ) { EmptyView() }
            SettingsRow(
                title: "You get a new recovery phrase",
                description: "Whoever has the old one can't use it in the new account. This can't be undone.",
                leading: { SettingsIconTile(icon: "key.horizontal") }
            ) { EmptyView() }
        }
    }

    private var withoutMain: some View {
        SettingsCallout(
            icon: "exclamationmark.triangle.fill",
            title: "This Mac May Be the Old Account's Main Device",
            message: "Only the main device adds and removes devices. If this Mac moves, the devices that stay behind can't do either.",
            tone: .warning)
    }

    private func start() {
        SyncAccountActions.asOwner(L("move to a new sync account")) { move(withoutMain: false) }
    }

    private func move(withoutMain: Bool) {
        error = nil
        Task {
            do {
                try await account.moveToNewAccount(withoutMain: withoutMain)
                onClose()
            } catch let failure as SyncError where failure.code == SyncErrorCode.mainDeviceCantLeave && !withoutMain {
                step = .withoutMain
            } catch {
                self.error = error.syncUserMessage
            }
        }
    }
}
