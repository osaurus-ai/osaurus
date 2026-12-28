//
//  SyncAdvancedView.swift
//  osaurus
//
//  Developer Tools → Sync: how this Mac syncs with the person's devices.
//  The connection and storage at a glance, how devices find each other,
//  whether chats sync, the iPhone's keep-awake and handoff, whether this Mac
//  runs agents for the others, the recovery phrase, a support report, and
//  sign-out. The devices themselves, and adding one, are on the Devices
//  page (Sharing → Devices).
//

import AppKit
import OsaurusSync
import SwiftUI
import UniformTypeIdentifiers

struct SyncAdvancedView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var model = SyncStatusModel.shared
    @ObservedObject private var account = SyncAccountModel.shared
    @ObservedObject private var importer = SyncLegacyImporter.shared
    @ObservedObject private var phones = SyncPhoneDevices.shared
    @AppStorage(SyncPhoneDevices.keepAwakeDefaultsKey) private var keepMacAwake = true
    @AppStorage(PhoneChatHandoff.defaultsKey) private var continuePhoneChats = true

    @State private var phrase: [String]?
    @State private var restoreText = ""
    @State private var isRestoring = false
    @State private var isSigningOut = false
    @State private var isMoving = false
    @ObservedObject private var move = SyncMoveModel.shared
    @State private var isReviewingChats = false
    @State private var actionError: String?

    var body: some View {
        SettingsPage {
            SettingsPageHeader(
                title: "Sync",
                subtitle: "How this Mac syncs with your devices: connection, storage, recovery and support",
                primary: {
                    SettingsButton(.secondary, "Your Devices", icon: "laptopcomputer.and.iphone") {
                        AppDelegate.shared?.showManagementWindow(initialTab: .devices)
                    }
                }
            )
        } content: {
            notices
            overviewCard
            syncSection
            accountSection
            recoverySection
            supportSection
            signOutSection
        }
        .sheet(isPresented: $isMoving) {
            SyncMoveSheet(account: account, status: model) { isMoving = false }
        }
        .sheet(isPresented: $isReviewingChats) {
            SyncMoveChatsSheet(move: move) { isReviewingChats = false }
        }
        .onAppear {
            model.start()
            account.start()
            account.refresh()
            move.start()
            move.refresh()
            model.beginWatching()
        }
        .onDisappear {
            model.endWatching()
            phrase = nil
        }
        .onChange(of: keepMacAwake) { _, _ in phones.refreshKeepAwake() }
    }

    // MARK: - Notices

    @ViewBuilder
    private var notices: some View {
        if let error = model.openError {
            SettingsCallout(icon: "exclamationmark.triangle.fill", title: "Sync Isn't Running", message: error, tone: .error) {
                SettingsButton(.secondary, "Try again") { model.retryOpen() }
            }
        }
        if account.isRemoved {
            SyncRemovedNotice(account: account, onError: { actionError = $0 })
        } else if model.revoked, !account.isVersion2 {
            SettingsCallout(
                icon: "iphone.slash",
                title: "This Mac Was Removed",
                message: "Its chats stay here to read, but they no longer sync. To pair this Mac again, choose Sign Out and Remove Chats below, which deletes its copy of them.",
                tone: .warning
            )
        }
        SyncPhraseAfterLeaving(account: account)
        SyncLocalNetworkCallout(model: model)
        if let actionError {
            SettingsCallout(icon: "exclamationmark.circle.fill", title: "That Didn't Work", message: actionError, tone: .error) {
                SettingsButton(.tertiary, "Dismiss") { self.actionError = nil }
            }
        }
    }

    // MARK: - Settings

    private var syncSection: some View {
        SettingsSection(title: "Settings") {
            SettingsPickerRow(
                title: "Find Devices",
                description: "Same Network reaches devices on your Wi-Fi or Ethernet. Anywhere also connects through Osaurus servers, so your devices sync on different networks. Chats stay end-to-end encrypted either way.",
                anchorId: "settings.sync.networkMode",
                selection: Binding(get: { model.configuration.networkMode }, set: { model.setNetworkMode($0) }),
                options: [
                    .init(.localNetworkOnly, "Same Network"),
                    .init(.anywhere, "Anywhere (Beta)"),
                ]
            )
            .disabled(!model.configuration.networkEnabled)
            SettingsToggle(
                title: "Keep Mac Awake for iPhone",
                description: "While an iPhone is in your devices, this Mac doesn't go to sleep on its own, so your agents stay reachable. The display may still sleep, and closing a MacBook lid or choosing Sleep always wins.",
                anchorId: "settings.devices.keepAwake",
                isOn: $keepMacAwake
            )
            SettingsToggle(
                title: "Sync Chats",
                description: "Send and receive chats with your other devices. When off, chats stay on this Mac until you turn it back on.",
                anchorId: "settings.sync.network",
                isOn: Binding(get: { model.configuration.networkEnabled }, set: { model.setNetworkEnabled($0) })
            )
            SettingsToggle(
                title: "Continue iPhone Chats on This Mac",
                description: "When you come back to this Mac after this Mac answered a chat from your iPhone, that chat opens in front.",
                anchorId: "settings.devices.continuePhoneChats",
                isOn: $continuePhoneChats
            )
            SettingsToggle(
                title: "Run Agents for My Other Devices",
                description: "Your other devices, your iPhone included, can chat with this Mac's agents. The agents run here, with this Mac's models, tools and files, and ask before using tools on the device you're chatting on. Your iPhone needs this on.",
                anchorId: "settings.sync.hostAgents",
                isOn: Binding(
                    get: { model.configuration.hostAgentsForOtherDevices },
                    set: { model.setHostAgentsForOtherDevices($0) }
                )
            )
            if phones.hasPhone, !model.configuration.hostAgentsForOtherDevices {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill",
                    title: "Your iPhone Can't Use This Mac's Agents",
                    message: "Turn on Run Agents for My Other Devices above so your iPhone can chat with them.",
                    tone: .warning
                )
            }
            if model.chatsDownloading > 0, model.connectedDeviceCount > 0 {
                SettingsValueRow(
                    title: "Older Messages",
                    value: model.historyPaused
                        ? L("Paused on this network or in Low Power Mode")
                        : String(format: L("Downloading for %lld chats"), model.chatsDownloading)
                )
            }
            if model.suggestAnywhere {
                SettingsCallout(
                    icon: "wifi.exclamationmark",
                    title: "Your Devices Aren't Connecting",
                    message: "Same Network only reaches devices on this Mac's Wi-Fi or Ethernet. If your other devices are somewhere else, use Anywhere (Beta) here and on each of them.",
                    tone: .info
                ) {
                    SettingsButton(.secondary, "Use Anywhere") { model.setNetworkMode(.anywhere) }
                }
            }
            importRow
        }
    }

    @ViewBuilder
    private var importRow: some View {
        switch importer.state {
        case .idle:
            EmptyView()
        case let .importing(done, total):
            SettingsRow(
                title: "Earlier Chats",
                description: String(format: L("Copying chats from before sync: %lld of %lld"), done, total),
                verbatimDescription: true
            ) {
                SettingsProgressBar(value: total > 0 ? Double(done) / Double(total) : 0)
                    .frame(maxWidth: 160)
            }
        case let .finished(_, failed) where failed > 0:
            SettingsValueRow(
                title: "Earlier Chats",
                value: String(format: L("%lld couldn't be copied. Osaurus tries again next launch."), failed)
            )
        case let .finished(imported, _) where imported > 0:
            SettingsValueRow(
                title: "Earlier Chats",
                value: String(format: L("%lld chats copied from before sync"), imported)
            )
        case .finished:
            EmptyView()
        }
    }

    // MARK: - Overview

    private var statusText: String {
        if !model.isOpen { return L("Not running") }
        if !model.configuration.networkEnabled { return L("Off") }
        if model.otherDeviceCount == 0 { return L("No devices yet") }
        if model.connectedDeviceCount > 0 {
            return String(format: L("%lld of %lld connected"), model.connectedDeviceCount, model.otherDeviceCount)
        }
        return L("Waiting for devices")
    }

    /// `statusText` for a narrow card: a word or two.
    private var shortStatusText: String {
        if !model.isOpen { return L("Not running") }
        if !model.configuration.networkEnabled { return L("Off") }
        if model.otherDeviceCount == 0 { return L("No devices") }
        if model.connectedDeviceCount > 0 {
            return String(format: L("%lld of %lld"), model.connectedDeviceCount, model.otherDeviceCount)
        }
        return L("Waiting")
    }

    private var statusDot: Color {
        if !model.isOpen { return theme.status.error.foreground }
        if !model.configuration.networkEnabled || model.otherDeviceCount == 0 { return theme.text.tertiary }
        return model.connectedDeviceCount > 0 ? theme.status.success.foreground : theme.status.warning.foreground
    }

    /// Sync's live numbers and its storage, side by side above the settings: how it's doing at a glance.
    private var overviewCard: some View {
        // Side by side where the page is wide enough for both, one above the other where it isn't.
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: theme.space.s16) {
                statusCard
                storageCard
            }
            VStack(spacing: theme.space.s16) {
                statusCard
                storageCard
            }
        }
    }

    /// As Memory's Statistics: a titled strip. Never narrower than this, or the two go one above the other.
    private static let overviewCardMinWidth: CGFloat = 380

    private var statusCard: some View {
        SettingsSection(title: "Connection", anchorId: "settings.sync.status") {
            // The status in full where it fits, else in a word or two.
            ViewThatFits(in: .horizontal) {
                SettingsStatStrip(stats: syncStats(short: false))
                SettingsStatStrip(stats: syncStats(short: true))
            }
        }
        .frame(minWidth: Self.overviewCardMinWidth, maxWidth: .infinity)
    }

    private var storageCard: some View {
        SettingsSection(title: "Storage", anchorId: "settings.sync.storage") {
            SettingsStatStrip(stats: storageStats)
        }
        .frame(minWidth: Self.overviewCardMinWidth, maxWidth: .infinity)
    }

    private func syncStats(short: Bool) -> [SettingsStat] {
        var stats = [
            SettingsStat(label: "Status", value: short ? shortStatusText : statusText, valueTint: statusDot),
            SettingsStat(label: "Waiting to Send", value: String(format: L("%lld messages"), model.pendingMessages)),
        ]
        if model.configuration.networkMode == .anywhere, model.configuration.networkEnabled {
            stats.append(
                SettingsStat(
                    label: "Osaurus Servers",
                    value: model.relays.contains(where: \.connected) ? L("Connected") : L("Not connected")
                )
            )
        }
        return stats
    }

    private var storageStats: [SettingsStat] {
        guard let usage = model.storage else { return [SettingsStat(label: "Total on Disk", value: "—")] }
        return [
            SettingsStat(label: "Synced Chats", value: Self.bytes(usage.syncedEventBytes)),
            SettingsStat(label: "This Mac Only", value: Self.bytes(usage.localEventBytes)),
            SettingsStat(label: "Attachments", value: Self.bytes(usage.attachmentBytes)),
            SettingsStat(
                label: "Total on Disk",
                value: Self.bytes(usage.databaseBytes + usage.attachmentBytes + usage.attachmentCacheBytes)
            ),
        ]
    }

    private static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    // MARK: - Account

    private var accountSection: some View {
        SettingsSection(title: "Account") {
            SettingsValueRow(
                title: "Account Version",
                value: account.isVersion2
                    ? (account.mainDevice != nil && account.mainDevice == model.devices.first(where: \.isSelf)?.id
                        ? L("2: device grants, this Mac is the main device") : L("2: device grants"))
                    : L("1: one shared key")
            )
            SettingsPickerRow(
                title: "Offer Account Version 2",
                description: "Whether the Devices page offers to upgrade a version 1 account to device grants. Nightly builds offer it and release builds don't yet. An account that's already upgraded stays upgraded.",
                anchorId: "settings.sync.accountVersion2",
                style: .menu,
                selection: Binding(
                    get: { SyncVersion2.Choice(model.configuration.offersAccountVersion2) },
                    set: { model.setOffersAccountVersion2($0.override) }
                ),
                options: [
                    .init(.buildDefault, SyncVersion2.offeredByDefault(appVersion: UpdateChannel.appVersion) ? "Build Default (On)" : "Build Default (Off)"),
                    .init(.on, "On"),
                    .init(.off, "Off"),
                ]
            )
        }
    }

    /// Kept here once the Devices page's notice is dismissed.
    @ViewBuilder
    private var oldAccountRow: some View {
        if !move.chats.isEmpty || !move.oldDevices.isEmpty {
            SettingsRow(
                title: "Chats From Your Old Account",
                description: "Move the chats this Mac kept into the account it is in now, and see which devices may still be in the old one."
            ) {
                SettingsButton(.secondary, "Review…") { isReviewingChats = true }
            }
        }
    }

    // MARK: - Recovery

    private var recoverySection: some View {
        SettingsSection(title: "Recovery") {
            if account.isVersion2 {
                version2Recovery
            } else if model.configuration.walletLinked {
                SettingsRow(
                    title: "Recovery Phrase",
                    description: "Your Osaurus recovery phrase restores sync. View it in Osaurus ID → Master Address.",
                    anchorId: "settings.sync.recoveryPhrase"
                ) {
                    EmptyView()
                }
            } else {
                SettingsRow(
                    title: "Recovery Phrase",
                    description: "24 words that bring your chats back if you lose every device. Write them down and keep them somewhere safe.",
                    anchorId: "settings.sync.recoveryPhrase"
                ) {
                    SettingsButton(.secondary, phrase == nil ? "Show" : "Hide") { togglePhrase() }
                        .disabled(!model.isOpen)
                }
                if let phrase {
                    SyncPhraseGrid(words: phrase)
                }
                if OsaurusIdentity.existsCached() {
                    SettingsRow(
                        title: "Use My Osaurus Recovery Phrase",
                        description: "Keep one phrase instead of two: your Osaurus recovery phrase will restore sync too. This Mac keeps its chats.",
                        anchorId: "settings.sync.useWalletPhrase"
                    ) {
                        SettingsButton(.secondary, "Use…") { confirmUseWalletPhrase() }
                            .disabled(!model.isOpen)
                    }
                }
            }
            SettingsRow(
                title: "Restore From Phrase",
                description: "Enter a recovery phrase to read that account's chats on this Mac. This Mac's own chats move to that account.",
                anchorId: "settings.sync.restorePhrase"
            ) {
                SettingsButton(.secondary, isRestoring ? "Cancel" : "Restore…") {
                    isRestoring.toggle()
                    restoreText = ""
                }
                .disabled(!model.isOpen)
            }
            if SyncLegacyImporter.hasOldHistory {
                SettingsRow(
                    title: "Copy Earlier Chats Again",
                    description: "Copies the chats saved before sync from this Mac's old chat history into your chats again. Chats already here, and chats you deleted, are skipped.",
                    anchorId: "settings.sync.reimportEarlierChats"
                ) {
                    SettingsButton(.secondary, "Copy Again") { importer.reimport() }
                        .disabled(!model.isOpen || importer.isImporting)
                }
            }
            if isRestoring {
                SyncRestoreForm(text: $restoreText) {
                    SyncAccountActions.restore(
                        phrase: restoreText, model: model,
                        onDone: {
                            isRestoring = false
                            restoreText = ""
                            phrase = nil
                        },
                        onError: { actionError = $0 }
                    )
                }
            }
        }
    }

    /// Version 2: no device keeps the phrase once it's saved, and the core can't change it yet.
    @ViewBuilder
    private var version2Recovery: some View {
        SettingsRow(
            title: "Recovery Phrase",
            description: model.configuration.walletLinked
                ? "Your sync phrase, or your Osaurus recovery phrase, restores sync. No device keeps the sync phrase once you've saved it."
                : "The 24 words you wrote down restore sync. No device keeps them once you've saved them.",
            anchorId: "settings.sync.recoveryPhrase"
        ) {
            EmptyView()
        }
    }

    private func togglePhrase() {
        if phrase != nil {
            phrase = nil
            return
        }
        SyncAccountActions.asOwner(L("show your sync recovery phrase")) {
            do {
                phrase = try model.recoveryPhrase()
            } catch {
                actionError = error.syncUserMessage
            }
        }
    }

    private func confirmUseWalletPhrase() {
        let message =
            model.otherDeviceCount > 0
            ? L("This Mac's sync account changes to the one your Osaurus recovery phrase restores, and it keeps its chats. Your other devices stop syncing with this Mac until you do the same on each of them.")
            : L("This Mac's sync account changes to the one your Osaurus recovery phrase restores, and it keeps its chats. Your current sync phrase stops working.")
        guard SyncAccountActions.confirm(L("Use your Osaurus recovery phrase for sync?"), message, action: L("Use Phrase"))
        else { return }
        SyncAccountActions.asOwner(L("change your sync recovery phrase")) {
            do {
                try SyncAccountActions.useWalletPhrase(model: model)
                phrase = nil
                isRestoring = false
            } catch {
                actionError = error.syncUserMessage
            }
        }
    }

    // MARK: - Support

    private var supportSection: some View {
        SettingsSection(title: "Support") {
            SettingsRow(
                title: "Support Report",
                description: "Connection details and recent sync logs to send with a bug report. It never includes chat content, titles or keys.",
                anchorId: "settings.sync.supportReport"
            ) {
                SettingsButton(.secondary, "Save…") { saveSupportReport() }
                    .disabled(!model.isOpen)
            }
        }
    }

    private func saveSupportReport() {
        guard let report = model.supportBundle() else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "osaurus-sync-report.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(report.utf8).write(to: url, options: .atomic)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            actionError = error.localizedDescription
        }
    }

    // MARK: - Sign out

    private var signOutSection: some View {
        SettingsDestructiveZone(title: "Sign Out") {
            SettingsDestructiveRow(
                title: "Sign Out and Keep Chats",
                description: cannotKeepChats
                    ? "A Mac that was removed from your devices can't sign out and keep its chats. They stay here to read until you choose Sign Out and Remove Chats."
                    : "This Mac stops syncing. Its chats stay here, on this Mac only, and you can pair it again later.",
                actionTitle: "Sign Out…",
                severity: .warning,
                anchorId: "settings.sync.signOutKeep"
            ) {
                if account.isRemoved {
                    SyncAccountActions.leaveAfterRemoval(account: account, onError: { actionError = $0 })
                } else if account.isVersion2 {
                    SyncAccountActions.leaveAccount(account: account, onError: { actionError = $0 })
                } else {
                    confirmSignOut(keepConversations: true)
                }
            }
            .disabled(!model.isOpen || isSigningOut || account.isLeaving || cannotKeepChats)
            oldAccountRow
            // Nothing erases this Mac's chats on version 2.
            if account.isVersion2 {
                SettingsDestructiveRow(
                    title: "Move to a New Account",
                    description: "For when somebody else may have your recovery phrase, or your account can't be put right. This Mac leaves with its chats.",
                    actionTitle: "Move…",
                    severity: .warning,
                    anchorId: "settings.sync.moveAccount"
                ) {
                    isMoving = true
                }
                .disabled(!model.isOpen || account.isLeaving)
            } else {
                SettingsDestructiveRow(
                    title: "Sign Out and Remove Chats",
                    description: "Deletes this Mac's copy of every chat and its sync keys. Your other devices keep theirs.",
                    actionTitle: "Remove…",
                    anchorId: "settings.sync.signOutRemove"
                ) {
                    confirmSignOut(keepConversations: false)
                }
                .disabled(!model.isOpen || isSigningOut)
            }
        }
    }

    /// The core won't sign a Mac out with its chats once it was removed from a version 1 account.
    private var cannotKeepChats: Bool { model.revoked && !account.isVersion2 }

    private func confirmSignOut(keepConversations: Bool) {
        let confirmed =
            keepConversations
            ? SyncAccountActions.confirm(
                L("Sign out of sync?"),
                L("This Mac stops syncing and keeps its chats. Your other devices keep theirs."),
                action: L("Sign Out")
            )
            : SyncAccountActions.confirm(
                L("Remove chats from this Mac?"),
                L("Every chat on this Mac and its sync keys are deleted, and so are chats set aside to wait for a recovery phrase. Chats that weren't synced to another device are lost."),
                action: L("Remove Chats")
            )
        guard confirmed else { return }
        SyncAccountActions.asOwner(L("sign this Mac out of sync")) {
            isSigningOut = true
            phrase = nil
            Task {
                defer { isSigningOut = false }
                do {
                    try await model.signOut(keepConversations: keepConversations)
                } catch {
                    actionError = error.syncUserMessage
                }
            }
        }
    }
}
