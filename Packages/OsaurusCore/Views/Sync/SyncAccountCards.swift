//
//  SyncAccountCards.swift
//  osaurus
//
//  The Devices page's account version 2 cards: the upgrade (and the devices
//  holding it up), the new phrase to write down, a phrase-signed request to
//  remove devices that waits before it takes effect, and the notice after
//  an admin removed this Mac.
//

import OsaurusSync
import SwiftUI

/// Upgrade Account Security: what changes, the devices to update first, then the new phrase.
struct SyncUpgradeCard: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    /// Removes a device that blocks the upgrade, through the page's usual Remove flow.
    let onRemove: (Device) -> Void
    @State private var savedTicked = false

    private var isEmpty: Bool {
        guard case .hidden = account.card else { return false }
        return account.upgradeError == nil
    }

    var body: some View {
        if !isEmpty { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            switch account.card {
            case .hidden:
                EmptyView()
            case .ready:
                ready
            case let .blocked(blockers):
                blocked(blockers)
            case let .savePhrase(words):
                savePhrase(words)
            }
            if let error = account.upgradeError {
                SettingsCallout(
                    icon: "exclamationmark.circle.fill", title: "The Upgrade Didn't Finish", message: error,
                    verbatimMessage: true, tone: .error
                ) {
                    SettingsButton(.tertiary, "Dismiss") { account.dismissUpgradeError() }
                }
            }
        }
    }

    private var ready: some View {
        SettingsCallout(
            icon: "lock.shield.fill",
            title: "Upgrade Account Security (Beta)",
            message: OsaurusIdentity.existsCached()
                ? "Each device gets its own key instead of sharing one, and this Mac becomes your account's main device, the only one that adds devices. You get a new sync recovery phrase to write down; your Osaurus recovery phrase restores sync too. Nothing is paired again and no chat moves."
                : "Each device gets its own key instead of sharing one, and this Mac becomes your account's main device, the only one that adds devices. You get a new sync recovery phrase to write down, and the old one stops working. Nothing is paired again and no chat moves.",
            tone: .info
        ) {
            SettingsButton(.primary, "Upgrade…", isLoading: account.isUpgrading) { confirmUpgrade() }
                .disabled(account.isUpgrading)
        }
    }

    private func confirmUpgrade() {
        guard
            SyncAccountActions.confirm(
                L("Upgrade your sync account?"),
                L("Account version 2 is in beta. Your devices move to it, which can't be undone. Devices that are offline get it when they next connect. After 30 days, versions of Osaurus from before the upgrade stop syncing."),
                action: L("Upgrade")
            )
        else { return }
        savedTicked = false
        account.upgrade()
    }

    private func blocked(_ blockers: [UpgradeBlocker]) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            SettingsCallout(
                icon: "arrow.down.circle.fill",
                title: "Update Osaurus on These Devices First",
                message: "Your sync account can get its security upgrade once every device runs the latest Osaurus and has connected since. A device you haven't used in 30 days can be removed instead.",
                tone: .info
            )
            SettingsGroup {
                ForEach(blockers, id: \.device) { blocker in
                    blockerRow(blocker)
                }
            }
        }
    }

    private func blockerRow(_ blocker: UpgradeBlocker) -> some View {
        let device = status.devices.first { $0.id == blocker.device }
        return SettingsRow(
            title: blocker.name,
            description: Self.blockerDetail(blocker),
            verbatimTitle: true,
            verbatimDescription: true,
            leading: { SettingsIconTile(icon: SyncDevicePlatform(blocker.platform).symbol) }
        ) {
            if SyncVersion2.isStale(blocker), let device {
                SettingsButton(.secondary, "Remove…", size: .compact) { onRemove(device) }
            } else {
                StatusChip(L("Needs Update"), tone: .warning)
            }
        }
    }

    static func blockerDetail(_ blocker: UpgradeBlocker, now: Date = Date()) -> String {
        let kind = SyncDevicePlatform(blocker.platform).kindLabel
        guard let ms = blocker.lastSeenMs else {
            return String(format: L("%@ · Not seen yet. Remove it if you no longer use it."), kind)
        }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let relative = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
        if SyncVersion2.isStale(blocker, now: now) {
            return String(format: L("%@ · Last seen %@. Remove it if you no longer use it."), kind, relative)
        }
        return String(format: L("%@ · Last seen %@. Update Osaurus on it, then open it."), kind, relative)
    }

    @ViewBuilder
    private func savePhrase(_ words: [String]) -> some View {
        SettingsCallout(
            icon: "key.horizontal.fill",
            title: "Write Down Your New Recovery Phrase",
            message: (account.rootSource.map { $0 == .wallet } ?? status.configuration.walletLinked)
                ? "Your sync account is upgraded. These 24 words restore it, and so does your Osaurus recovery phrase. Your old sync phrase no longer works. This Mac keeps the new phrase only until you say you saved it."
                : "Your sync account is upgraded. These 24 words restore it, and your old sync phrase no longer works. This Mac keeps the new phrase only until you say you saved it.",
            tone: .warning
        ) {
            if words.isEmpty {
                SettingsButton(.primary, "Show Phrase") { account.revealPhrase() }
            }
        }
        if !words.isEmpty {
            SyncPhraseGrid(words: words)
            SettingsGroup {
                SettingsToggle(
                    title: "I wrote down all 24 words",
                    description: "Keep them somewhere safe. Anyone with them can add a device to your account.",
                    isOn: $savedTicked
                )
            }
            HStack {
                Spacer()
                SettingsButton(.primary, "I Saved It") { account.confirmPhraseSaved() }
                    .disabled(!SyncVersion2.canConfirmPhrase(words: words, ticked: savedTicked))
            }
        }
    }
}

/// Devices waiting for approval: recovered with the phrase, or added by the root alone. Each waits
/// 72 hours before it gets any keys, unless an admin device lets it in sooner.
struct SyncPendingSection: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onRemove: (Device) -> Void
    let onError: (String) -> Void
    @State private var approving: String?

    private var waiting: [Device] {
        status.devices.filter { $0.pending && !$0.revoked && !$0.isSelf }
    }

    var body: some View {
        if !waiting.isEmpty {
            SettingsSection(title: "Waiting for Approval", anchorId: "settings.sync.pending", layout: .plain) {
                if waiting.contains(where: { account.pendingDevice(for: $0)?.recovery == true }) {
                    SettingsCallout(
                        icon: "exclamationmark.shield.fill",
                        title: "A Device Used Your Recovery Phrase",
                        message: account.isAdmin
                            ? "If it's yours, allow it. If you don't recognise it, someone has your recovery phrase: remove the device. The phrase can't be changed yet."
                            : "If it's yours, allow it on an admin device. If you don't recognise it, someone has your recovery phrase: remove it from an admin device. The phrase can't be changed yet.",
                        tone: .warning
                    )
                }
                SettingsGroup {
                    ForEach(waiting, id: \.id) { device in
                        row(device)
                    }
                }
            }
        }
    }

    private func row(_ device: Device) -> some View {
        SettingsRow(
            title: device.name,
            description: Self.detail(device, pending: account.pendingDevice(for: device)),
            verbatimTitle: true,
            verbatimDescription: true,
            leading: { SettingsIconTile(icon: device.devicePlatform.symbol) }
        ) {
            HStack(spacing: theme.space.s8) {
                if account.isAdmin {
                    SettingsButton(.primary, "Allow", isLoading: approving == device.id, size: .compact) {
                        approve(device)
                    }
                    .disabled(approving != nil)
                    SettingsOverflowMenu(help: "Device actions") {
                        Button(role: .destructive) { onRemove(device) } label: {
                            Label(L("Remove Device…"), systemImage: "trash")
                        }
                    }
                } else {
                    StatusChip(L("Waiting for Approval"), tone: .warning)
                }
            }
        }
    }

    /// How it came, and when it gets the chats if nobody acts.
    static func detail(_ device: Device, pending: PendingDevice?, now: Date = Date()) -> String {
        let kind = device.devicePlatform.kindLabel
        let how = pending?.recovery == true ? L("Recovered with your recovery phrase") : L("Waiting for approval")
        guard let until = pending?.untilMs else { return "\(kind) · \(how)" }
        let date = Date(timeIntervalSince1970: Double(until) / 1000)
        guard date > now else { return "\(kind) · \(how)" }
        let relative = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
        return String(format: L("%@ · %@ · Gets your chats %@"), kind, how, relative)
    }

    private func approve(_ device: Device) {
        guard
            SyncAccountActions.confirm(
                String(format: L("Allow %@?"), device.name),
                L("It gets your chats and agents now instead of after the wait. Only allow a device you recognise."),
                action: L("Allow")
            )
        else { return }
        approving = device.id
        Task { @MainActor in
            defer { approving = nil }
            do {
                try await account.approveDevice(device.id)
            } catch {
                onError(error.syncUserMessage)
            }
        }
    }
}

/// After removing an admin: the devices it added that the removal didn't re-grant
/// (`SyncVersion2.notRegranted`), with a way to remove each.
struct SyncNotRegrantedNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onRemove: (Device) -> Void
    @AppStorage(SyncVersion2.dismissedNotRegrantedKey) private var dismissed = ""

    private var devices: [Device] {
        let closed = Set(dismissed.split(separator: ",").map(String.init))
        return SyncVersion2.notRegranted(status.devices).filter { !closed.contains($0.id) }
    }

    var body: some View {
        let devices = devices
        if account.isVersion2, account.isAdmin, !devices.isEmpty {
            SettingsCallout(
                icon: "person.crop.circle.badge.exclamationmark",
                title: "Check Devices Added by a Removed Device",
                message: SyncVersion2.notRegrantedMessage(devices.map(\.name)),
                verbatimMessage: true,
                tone: .warning
            ) {
                HStack(spacing: theme.space.s8) {
                    ForEach(devices, id: \.id) { device in
                        SettingsButton(.secondary, String(format: L("Remove %@"), device.name), verbatim: true) {
                            onRemove(device)
                        }
                    }
                }
            }
            .dismissible {
                let closed = dismissed.split(separator: ",").map(String.init) + devices.map(\.id)
                dismissed = closed.joined(separator: ",")
            }
        }
    }
}

/// Phrase-signed requests to remove devices, held back because a waiting device sent them.
struct SyncRootResetNotices: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onError: (String) -> Void
    @State private var ignored: Set<String> = []
    @State private var confirming: String?

    var body: some View {
        ForEach(account.pendingRootResets.filter { !ignored.contains($0.hash) }, id: \.hash) { reset in
            SettingsCallout(
                icon: "exclamationmark.octagon.fill",
                title: "Your Recovery Phrase Was Used to Remove Devices",
                message: Self.message(reset, names: names(reset.revoke), presenter: name(reset.presentedBy)),
                verbatimMessage: true,
                tone: .error
            ) {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.destructive, "Confirm", isLoading: confirming == reset.hash) { confirm(reset) }
                        .disabled(confirming != nil)
                    SettingsButton(.tertiary, "Ignore") { ignored.insert(reset.hash) }
                }
            }
        }
    }

    static func message(_ reset: PendingRootReset, names: [String], presenter: String, now: Date = Date()) -> String {
        let date = Date(timeIntervalSince1970: Double(reset.untilMs) / 1000)
        let when = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
        return String(
            format: L("%@ asked to remove %@. It takes effect %@. Confirm only if you did this. If you didn't, someone has your recovery phrase. The phrase can't be changed yet."),
            presenter, names.formatted(.list(type: .and)), when)
    }

    private func names(_ keys: [String]) -> [String] {
        keys.map(name)
    }

    private func name(_ key: String) -> String {
        status.devices.first { $0.id == key }?.name ?? L("an unknown device")
    }

    private func confirm(_ reset: PendingRootReset) {
        guard
            SyncAccountActions.confirm(
                L("Remove these devices now?"),
                String(
                    format: L("%@ will be removed from your account. Do this only if you asked for it."),
                    names(reset.revoke).formatted(.list(type: .and))),
                action: L("Remove Now")
            )
        else { return }
        confirming = reset.hash
        Task { @MainActor in
            defer { confirming = nil }
            do {
                try await account.confirmRootReset(reset.hash)
            } catch {
                onError(error.syncUserMessage)
            }
        }
    }
}

/// An account from an earlier beta, or adding this Mac to one that was cut off: what happened, and Start
/// Over, which keeps this Mac's chats. With chats a recovery phrase would unlock, the phrase comes first.
struct SyncStartOverNotice: View {
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel
    let onError: @MainActor (String) -> Void

    var body: some View {
        switch SyncVersion2.startOver(account.accountStatus, isPairing: status.pairing == .joining) {
        case nil:
            EmptyView()
        case .earlierBeta?:
            SettingsCallout(
                icon: "arrow.counterclockwise.circle.fill",
                title: "Your Account Is From an Earlier Beta",
                message: status.recoveryAvailable
                    ? "It doesn't sync with this version of Osaurus, so each of your devices has to start over. Your chats stay on each one. Enter your recovery phrase first: starting over would lock the chats it opens."
                    : "It doesn't sync with this version of Osaurus, so each of your devices has to start over. Your chats stay on each one.",
                tone: .warning
            ) {
                if !status.recoveryAvailable { button(.earlierBeta, role: .primary) }
            }
        case .pairingUnfinished?:
            SettingsCallout(
                icon: "link.badge.plus",
                title: "Adding This Mac Didn't Finish",
                message: status.recoveryAvailable
                    ? "Add it again with the same device, which usually finishes it."
                    : "Add it again with the same device, which usually finishes it. If that keeps failing, start over on this Mac and then add it.",
                tone: .info
            ) {
                if !status.recoveryAvailable { button(.pairingUnfinished, role: .secondary) }
            }
        }
    }

    private func button(_ reason: SyncVersion2.StartOver, role: SettingsButtonRole) -> some View {
        SettingsButton(role, "Start Over…", isLoading: account.isLeaving) {
            SyncAccountActions.startOver(reason, account: account, onError: onError)
        }
        .disabled(account.isLeaving)
    }
}

/// The account is in conflict: what that means, and each device list the core reports. The core has no
/// way to settle one yet, so nothing here offers to.
struct SyncConflictNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    @ObservedObject var status: SyncStatusModel

    var body: some View {
        if account.inConflict {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: "Your Devices Don't Agree on Your Account",
                    message: "There is more than one list of the devices in your account. Until one is chosen, only devices on every list sync, and no device can be added or removed. Your chats are safe. This version of Osaurus can't choose a list yet.",
                    tone: .warning
                )
                if !lists.isEmpty {
                    SettingsGroup {
                        ForEach(lists) { list in
                            SettingsRow(
                                title: list.title,
                                description: list.detail,
                                verbatimTitle: true,
                                verbatimDescription: true,
                                leading: { SettingsIconTile(icon: "list.bullet") }
                            ) {
                                EmptyView()
                            }
                        }
                    }
                }
            }
        }
    }

    private var lists: [SyncVersion2.ConflictList] {
        SyncVersion2.conflictLists(account.accountStatus) { key in
            status.devices.first { $0.id == key }?.name
                ?? account.accountStatus?.members.first { $0.device == key }?.name
        }
    }
}

/// On a Mac removed from its version 2 account: what happened, that its chats are read-only, and the
/// way out that keeps them.
struct SyncRemovedNotice: View {
    @ObservedObject var account: SyncAccountModel
    let onError: @MainActor (String) -> Void

    var body: some View {
        SettingsCallout(
            icon: "iphone.slash",
            title: "This Mac Was Removed",
            message: "Another of your devices removed it, so it no longer syncs. Its chats are still here to read. To write chats or pair this Mac again, leave the account first.",
            tone: .warning
        ) {
            SettingsButton(.primary, "Leave and Keep Chats…", isLoading: account.isLeaving) {
                SyncAccountActions.leaveAfterRemoval(account: account, onError: onError)
            }
            .disabled(account.isLeaving)
        }
    }
}

/// This Mac's own recovery phrase, after it left the account it was removed from.
struct SyncPhraseAfterLeaving: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel

    var body: some View {
        if !account.phraseAfterLeaving.isEmpty {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Write Down Your New Recovery Phrase",
                    message: "This Mac left the account and has its own recovery phrase. These 24 words open its chats if its sync keys are ever lost. To see them again, go to Developer Tools → Sync.",
                    tone: .warning
                ) {
                    SettingsButton(.secondary, "I Wrote It Down") { account.dismissPhraseAfterLeaving() }
                }
                SyncPhraseGrid(words: account.phraseAfterLeaving)
            }
        }
    }
}
