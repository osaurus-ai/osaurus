//
//  SyncAccountActions.swift
//  osaurus
//
//  What the Devices page and Developer Tools → Sync both ask before acting on
//  the sync account: an alert to confirm, the owner check, removing a
//  device, restoring from a phrase, and the phrase's word grid.
//

import AppKit
import OsaurusSync
import SwiftUI

@MainActor
enum SyncAccountActions {
    static func confirm(_ title: String, _ message: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Runs `action` once Touch ID or the login password confirms the owner
    /// is at this Mac.
    static func asOwner(_ reason: String, _ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            guard await CredentialReveal.confirmOwner(reason: reason) else { return }
            action()
        }
    }

    /// Leaving a version 2 account after this Mac was removed: says what it does, checks the owner,
    /// then leaves. The new phrase shows on the page (`SyncPhraseAfterLeaving`).
    static func leaveAfterRemoval(account: SyncAccountModel, onError: @escaping @MainActor (String) -> Void) {
        guard
            confirm(
                L("Leave this account?"),
                L("This Mac leaves the account and keeps its chats to read. Some chats that never synced can still be continued. Kept chats don't sync again, even if you pair this Mac with the same account. This Mac gets its own recovery phrase to write down. This can't be undone."),
                action: L("Leave and Keep Chats")
            )
        else { return }
        asOwner(L("leave your sync account")) {
            Task { @MainActor in
                do {
                    try await account.leaveAfterRemoval()
                } catch {
                    onError(error.syncUserMessage)
                }
            }
        }
    }

    /// Leaving a version 2 account this Mac is in: says what it does, checks the owner, tells the account's
    /// other devices, then leaves. The new phrase shows on the page (`SyncPhraseAfterLeaving`).
    static func leaveAccount(account: SyncAccountModel, onError: @escaping @MainActor (String) -> Void) {
        guard
            confirm(
                L("Leave your sync account?"),
                L("This Mac stops syncing and keeps its chats. The ones that synced can be read but not continued. Your other devices keep theirs. This Mac gets its own recovery phrase to write down. To sync again, add it from your account's main device."),
                action: L("Leave and Keep Chats")
            )
        else { return }
        asOwner(L("leave your sync account")) {
            Task { @MainActor in
                do {
                    try await account.leaveAccount()
                } catch {
                    onError(error.syncUserMessage)
                }
            }
        }
    }

    /// Starting over: says what it does for `reason`, checks the owner, then does it. The new phrase shows
    /// on the page (`SyncPhraseAfterLeaving`).
    static func startOver(
        _ reason: SyncVersion2.StartOver, account: SyncAccountModel, onError: @escaping @MainActor (String) -> Void
    ) {
        let message =
            switch reason {
            case .earlierBeta:
                L("This Mac leaves the account and keeps its chats. The ones that synced can be read but not continued, and don't sync again. This Mac gets its own recovery phrase to write down. Do the same on each of your devices, then add them to each other again. This can't be undone.")
            case .pairingUnfinished:
                L("This Mac keeps its chats and gets a new identity and its own recovery phrase to write down. Chats other devices shared with it can be read but not continued. Then add it again. If your account lists this Mac twice afterwards, remove the older one. This can't be undone.")
            }
        guard confirm(L("Start over on this Mac?"), message, action: L("Start Over")) else { return }
        asOwner(L("start over with your sync account")) {
            Task { @MainActor in
                do {
                    try await account.startOver()
                } catch {
                    onError(error.syncUserMessage)
                }
            }
        }
    }

    /// One flow for every removal, with the dialog the account's version
    /// calls for. Returns the new phrase when it changed; throws what went
    /// wrong; `nil` when the person said no.
    static func remove(_ device: Device, model: SyncStatusModel) async throws -> RemovalOutcome? {
        switch RemovalDialog(accountVersion: try await model.accountVersion()) {
        case .grant: return try await removeWithGrant(device, model: model)
        case .rotation: return try await removeAndRotate(device, model: model)
        }
    }

    /// Which Remove Device dialog an account gets: by its version, never by the app's.
    enum RemovalDialog: Equatable {
        /// Version 1: Remove and Change Phrase, or Remove Only.
        case rotation
        /// Version 2: one Remove that revokes the device's grant.
        case grant

        init(accountVersion: UInt32) {
            self = accountVersion >= 2 ? .grant : .rotation
        }
    }

    /// Account version 1. Changing the phrase is recommended: a removed
    /// device that wasn't wiped still holds the account secret.
    private static func removeAndRotate(_ device: Device, model: SyncStatusModel) async throws -> RemovalOutcome? {
        let alert = rotationAlert(for: device, walletLinked: model.configuration.walletLinked)
        let rotate: Bool
        switch alert.runModal() {
        case .alertFirstButtonReturn: rotate = true
        case .alertThirdButtonReturn: rotate = false
        default: return nil
        }
        guard await CredentialReveal.confirmOwner(reason: L("remove a device from your sync account")) else {
            return nil
        }
        if rotate { return .newPhrase(try await model.revokeAndRotate(device)) }
        try await model.revoke(device)
        return .removed
    }

    static func rotationAlert(for device: Device, walletLinked: Bool) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(format: L("Remove %@?"), device.name)
        let phraseNote =
            walletLinked
            ? L("Sync then gets its own recovery phrase again, since anyone with your Osaurus recovery phrase could derive the old one.")
            : L("The old recovery phrase stops working.")
        alert.informativeText = String(
            format: L("It stops receiving your chats. Unless it was wiped, it still holds your account's keys, so changing the recovery phrase is what keeps it out. %@ Your other devices pick up the change the next time they connect. Choose Remove Only for a device you've wiped."),
            phraseNote
        )
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("Remove and Change Phrase")).keyEquivalent = ""
        alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L("Remove Only")).keyEquivalent = ""
        return alert
    }

    /// Account version 2: removal revokes the device's grant and rotates
    /// the conversations' keys. The phrase and the wallet link don't change,
    /// so this never calls `revokeAndRotate`. Removing an admin can take the
    /// devices it added along, ticked in the dialog.
    private static func removeWithGrant(_ device: Device, model: SyncStatusModel) async throws -> RemovalOutcome? {
        let added = device.role == .admin ? try await model.devicesAdded(by: device) : []
        let checklist = SyncRemovalChecklist(devices: added.filter { !$0.isSelf })
        guard grantAlert(for: device, checklist: checklist).runModal() == .alertFirstButtonReturn else {
            return nil
        }
        guard await CredentialReveal.confirmOwner(reason: L("remove a device from your sync account")) else {
            return nil
        }
        SyncAccountModel.shared.removalLeft(try await model.remove(checklist.removing(device)))
        return .removed
    }

    static func grantAlert(for device: Device, checklist: SyncRemovalChecklist) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(format: L("Remove %@?"), device.name)
        var message = L("It stops receiving your chats. It keeps the chats it already has.")
        if !checklist.devices.isEmpty {
            message += "\n\n" + L("If you no longer control this device, also remove anything it added that you don't recognise.")
            alert.accessoryView = SyncRemovalChecklistView.hosted(checklist)
        }
        alert.informativeText = message
        alert.alertStyle = .warning
        let remove = alert.addButton(withTitle: L("Remove"))
        remove.hasDestructiveAction = true
        remove.keyEquivalent = ""
        alert.addButton(withTitle: L("Cancel")).keyEquivalent = "\u{1b}"
        return alert
    }

    enum RemovalOutcome {
        case removed
        /// The removal changed the recovery phrase: these words, to write down.
        case newPhrase([String])
    }

    /// Restoring moves this Mac into the phrase's account, so it asks twice.
    /// `onDone` runs once restored; errors go to `onError`.
    static func restore(
        phrase: String, model: SyncStatusModel, onDone: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        guard
            confirm(
                L("Restore from this phrase?"),
                L("This Mac joins the account the phrase belongs to, and its own chats move to that account."),
                action: L("Restore")
            )
        else { return }
        asOwner(L("move this Mac to another sync account")) {
            do {
                switch try model.recover(phrase: phrase) {
                case .restored: onDone()
                case .stillRemoved: onError(stillRemoved)
                case .opensOldChats: openOldChats(onDone: onDone, onError: onError) { phrase }
                }
            } catch {
                onError(error.syncUserMessage)
            }
        }
    }

    private static var stillRemoved: String {
        L("One of your own devices removed this Mac, so the phrase can't bring it back. Its chats are still here to read.")
    }

    /// Says what the phrase of a version 2 account can't do and what opening its old chats costs.
    private static func agreesToOldChats() -> Bool {
        confirm(
            L("Open the Old Chats?"),
            SyncOldPhrase.warning(inAccount: SyncStatusModel.shared.otherDeviceCount > 0),
            action: L("Open the Old Chats"))
    }

    private static func openOldChats(
        onDone: @escaping @MainActor () -> Void, onError: @escaping @MainActor (String) -> Void,
        phrase: () throws -> String
    ) {
        guard agreesToOldChats() else { return }
        do {
            let phrase = try phrase()
            Task { @MainActor in
                do {
                    try await SyncAccountModel.shared.openOldChats(phrase: phrase)
                    onDone()
                } catch {
                    onError(error.syncUserMessage)
                }
            }
        } catch {
            onError(error.syncUserMessage)
        }
    }

    /// For a Mac its version 1 account signed out, which an older version could do by mistake.
    static func bringBack(onPhrase: @escaping (SyncPhraseRequest) -> Void) {
        asOwner(L("enter your recovery phrase")) {
            onPhrase(
                SyncPhraseRequest(
                    title: "Bring This Mac Back",
                    note: "Enter your account's recovery phrase. It works on each device that was signed out by mistake.",
                    action: "Bring Back"
                ) { typed in
                    do {
                        switch try SyncStatusModel.shared.recover(phrase: typed) {
                        case .restored:
                            return .done(
                                title: L("This Mac Is Back"), message: L("It syncs with your account again. If it doesn't with one of your devices, update Osaurus there."), isGood: true)
                        case .stillRemoved:
                            return .done(
                                title: L("Your Account Removed This Mac"), message: stillRemoved, isGood: false)
                        case .opensOldChats:
                            guard agreesToOldChats() else { return .failed(L("Nothing was changed.")) }
                            try await SyncAccountModel.shared.openOldChats(phrase: typed)
                            return .done(
                                title: L("The Old Chats Are Open"),
                                message: L("This Mac is in no account now. You can read the chats here."), isGood: true)
                        }
                    } catch let error as SyncError where error.code == SyncErrorCode.invalidInput {
                        return .failed(SyncAccountPhrase.wrong)
                    } catch {
                        return .failed(error.syncUserMessage)
                    }
                })
        }
    }

    /// Sync takes the Osaurus recovery phrase: no confirmation, for a notice
    /// that already asked.
    static func useWalletPhrase(
        model: SyncStatusModel, onDone: @escaping @MainActor () -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) {
        do {
            try SyncWalletLink.useWalletPhrase()
            model.refresh()
            onDone()
        } catch let error as SyncError where error.code == SyncErrorCode.startOverFromPhrase {
            openOldChats(onDone: onDone, onError: onError) { try SyncWalletLink.rootPhrase() }
        } catch {
            onError(error.syncUserMessage)
        }
    }
}

/// A recovery phrase's words, numbered, four to a row.
struct SyncPhraseGrid: View {
    @Environment(\.theme) private var theme
    let words: [String]

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 4), spacing: theme.space.s8) {
            ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                HStack(spacing: theme.space.s6) {
                    Text(verbatim: "\(index + 1).")
                        .font(SettingsFont.monoSmall)
                        .foregroundColor(theme.text.tertiary)
                    Text(verbatim: word)
                        .font(SettingsFont.monoSmall)
                        .foregroundColor(theme.text.primary)
                }
            }
        }
        .textSelection(.enabled)
        .padding(theme.space.s12)
        .settingsChrome(.inset)
    }
}

/// The field for a recovery phrase and its Restore button.
struct SyncRestoreForm: View {
    @Environment(\.theme) private var theme
    @Binding var text: String
    let onRestore: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: theme.space.s8) {
            SettingsTextField(
                placeholder: "Enter the 24 words, separated by spaces",
                text: $text,
                axis: .vertical,
                lineLimit: 3,
                monospaced: true
            )
            SettingsButton(.primary, "Restore", action: onRestore)
                .disabled(text.split(whereSeparator: \.isWhitespace).count < 12)
        }
    }
}
