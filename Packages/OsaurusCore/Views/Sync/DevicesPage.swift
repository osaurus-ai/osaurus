//
//  DevicesPage.swift
//  osaurus
//
//  Devices, in Settings under Sharing and behind the rail's Devices card:
//  how sync is doing in one line, every device in the account with its
//  state and when it was last seen, and adding one with a single QR code the
//  iPhone's camera reads. Removing a device is in its ⋯ menu. What a
//  developer tunes (how devices find each other, storage, recovery, support,
//  sign-out) is in Developer Tools → Sync.
//

import AppKit
import OsaurusSync
import SwiftUI

/// Add Device on the rail's card, waiting for the Devices page to show the code.
@MainActor
final class DevicesAddRequest: ObservableObject {
    static let shared = DevicesAddRequest()
    @Published var isPending = false

    /// True once per request.
    func take() -> Bool {
        guard isPending else { return false }
        isPending = false
        return true
    }
}

struct DevicesPage: View {
    /// Set once the Devices card or page has been opened: the rail's invite dot goes with it.
    static let visitedDefaultsKey = "devices.pageVisited"

    /// Opens Settings ▸ Devices already showing the code.
    static func requestAdd() {
        DevicesAddRequest.shared.isPending = true
        AppDelegate.shared?.showManagementWindow(initialTab: .devices)
    }

    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var model = SyncStatusModel.shared
    @ObservedObject private var account = SyncAccountModel.shared
    @ObservedObject private var phones = SyncPhoneDevices.shared
    @ObservedObject private var legacy = MobilePairingService.shared
    @StateObject private var flow = PhonePairingFlow()
    @ObservedObject private var addRequest = DevicesAddRequest.shared
    @AppStorage(visitedDefaultsKey) private var visited = false

    @State private var isAdding = false
    /// Account version 2's Add Device (`SyncAddDeviceSheet`) instead of `addSheet`.
    @State private var isAddingByGrant = false
    @State private var listTab: DevicesListTab = .active
    /// The tab the list shows: follows `listTab` without its animation, so the tab's indicator slides but the list
    /// swaps at once.
    @State private var shownTab: DevicesListTab = .active
    @State private var showsMacOptions = false
    @State private var joinLink = ""
    @State private var newPhrase: [String]?
    @State private var removingId: String?
    @State private var actionError: String?
    @State private var isRestoring = false
    @State private var restoreText = ""
    @State private var isMoving = false
    @ObservedObject private var move = SyncMoveModel.shared
    @State private var isReviewingChats = false
    @State private var isRecovering = false
    /// The recovery phrase being asked for one action on the account.
    @State private var phraseRequest: SyncPhraseRequest?

    private var theme: ThemeProtocol { themeManager.currentTheme }

    var body: some View {
        SettingsPage {
            SettingsPageHeader(
                title: "Devices",
                subtitle: "Your Mac, iPhone and other Macs share chats and agents, end-to-end encrypted",
                primary: {
                    // The only way in: the code always opens in a popup (`addSheet`), never on the page.
                    SettingsButton(.primary, "Add Device", icon: "plus") { startAdding() }
                        .disabled(!model.isOpen || (account.isVersion2 && model.revoked) || account.inConflict || account.needsReset)
                        .settingsLandingAnchor("settings.sync.addDevice")
                        .settingsLandingAnchor("settings.devices.iPhoneApp")
                }
            )
        } content: {
            statusLine
            notices
            if !listedDevices.isEmpty || showsLegacyPhone { devicesSection }
        }
        .sheet(isPresented: $isAdding, onDismiss: stopAdding) { addSheet }
        .sheet(isPresented: $isAddingByGrant, onDismiss: account.endAddDevice) {
            SyncAddDeviceSheet(account: account, thisDeviceName: model.deviceName) { isAddingByGrant = false }
        }
        .sheet(isPresented: $isMoving) {
            SyncMoveSheet(account: account, status: model) { isMoving = false }
        }
        .sheet(isPresented: $isRecovering) {
            SyncRecoverySheet(account: account) { isRecovering = false }
        }
        .sheet(item: $phraseRequest) { request in
            SyncPhraseSheet(request: request) { phraseRequest = nil }
        }
        .onChange(of: account.asksToMove, initial: true) { _, asks in
            guard asks else { return }
            account.asksToMove = false
            isMoving = true
        }
        .sheet(isPresented: $isReviewingChats) {
            SyncMoveChatsSheet(move: move) { isReviewingChats = false }
        }
        .onChange(of: listTab) { _, tab in
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { shownTab = tab }
        }
        .environment(\.theme, theme)
        .animation(theme.motion.standard, value: isAdding)
        .animation(theme.motion.standard, value: model.devices.map(\.id))
        .onAppear {
            visited = true
            model.start()
            account.start()
            account.refresh()
            move.start()
            move.refresh()
            model.beginWatching()
            if addRequest.take() { startAdding() }
        }
        .onChange(of: addRequest.isPending) { _, isPending in
            if isPending, addRequest.take() { startAdding() }
        }
        .onDisappear {
            model.endWatching()
            stopAdding()
            isAddingByGrant = false
            newPhrase = nil
        }
        .onChange(of: model.pairing) { _, pairing in
            // A phone that joined while the code was up: the card closes on the device list, which now has it.
            if case .paired = pairing, hasOtherDevices, isAdding, !showsMacOptions {
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    if case .paired = model.pairing { stopAdding() }
                }
            }
        }
    }

    private var hasOtherDevices: Bool {
        model.otherDeviceCount > 0 || legacy.pairedDevice != nil
    }

    // MARK: - Status

    /// One sentence for how sync is doing: this page's first line, and the rail button's tooltip and
    /// VoiceOver value.
    static func statusLine(_ model: SyncStatusModel) -> String {
        switch model.devicesStatus {
        case .attention:
            if model.revoked { return L("This Mac was removed from your devices") }
            if model.recoveryAvailable { return L("Enter your recovery phrase to read your chats") }
            return L("Sync isn't running")
        case .starting: return L("Starting sync…")
        case .off: return L("Sync is off")
        case .noDevices: return L("No other devices yet")
        case .waiting:
            return model.otherDeviceCount == 1
                ? L("Waiting for your other device") : L("Waiting for your devices")
        case .syncing:
            let syncing = model.devices.filter { !$0.isSelf && model.isSyncing($0) }
            if syncing.count == 1, let device = syncing.first {
                return String(format: L("Syncing with %@"), device.name)
            }
            return L("Syncing…")
        case .upToDate:
            if model.connectedDeviceCount == model.otherDeviceCount {
                return model.otherDeviceCount == 1 ? L("Up to date") : L("All devices up to date")
            }
            return String(
                format: L("%lld of %lld connected, up to date"), model.connectedDeviceCount, model.otherDeviceCount)
        }
    }

    private var statusLine: some View {
        HStack(spacing: theme.space.s8) {
            Circle()
                .fill(statusColor)
                .frame(width: theme.space.s8, height: theme.space.s8)
                .accessibilityHidden(true)
            Text(verbatim: Self.statusLine(model))
                .font(SettingsFont.body)
                .foregroundColor(theme.text.primary)
                .contentTransition(.opacity)
            Spacer(minLength: theme.space.s8)
            SettingsButton(.tertiary, "Advanced Sync Settings", icon: "slider.horizontal.3", size: .compact) {
                AppDelegate.shared?.showManagementWindow(initialTab: .syncAdvanced)
            }
            .settingsLandingAnchor("devices.advanced")
        }
        .animation(theme.motion.quick, value: Self.statusLine(model))
        .accessibilityElement(children: .combine)
    }

    private var statusColor: Color {
        switch model.devicesStatus {
        case .attention: theme.status.error.foreground
        case .waiting: theme.status.warning.foreground
        case .syncing: theme.action.primary.default.background
        case .upToDate: theme.status.success.foreground
        case .starting, .off, .noDevices: theme.text.tertiary
        }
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
            SyncRemovedNotice(account: account, onRecover: { isRecovering = true }, onError: { actionError = $0 })
        } else if model.revoked, !account.isVersion2 {
            SettingsCallout(
                icon: "iphone.slash",
                title: "Did You Remove This Mac?",
                message: "It was taken out of your account and no longer syncs. An older version of Osaurus could do that by mistake. Its chats are still here to read. If you didn't remove it, your recovery phrase brings it back. If you did, sign out in Developer Tools → Sync to pair it again, which deletes its copy of them.",
                tone: .warning
            ) {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.primary, "I Didn't: Enter Phrase…") {
                        SyncAccountActions.bringBack { phraseRequest = $0 }
                    }
                    SettingsButton(.secondary, "Open Sync Settings") {
                        AppDelegate.shared?.showManagementWindow(initialTab: .syncAdvanced)
                    }
                }
            }
        }
        SyncAlarmNotice(account: account) { isMoving = true }
        SyncStartOverNotice(account: account, status: model, onError: { actionError = $0 })
        SyncConflictNotice(
            account: account, status: model, onMove: { isMoving = true }, onPhrase: { phraseRequest = $0 })
        SyncAccountNotices(
            account: account, onMove: { isMoving = true }, onRecover: { isRecovering = true },
            onError: { actionError = $0 })
        SyncPhraseAfterLeaving(account: account)
        SyncChatsNotReachedNotice(account: account) { isRecovering = true }
        SyncFinishChatsNotice(account: account) { phraseRequest = $0 }
        SyncMoveChatsNotice(move: move) { isReviewingChats = true }
        if model.recoveryAvailable { recoveryNotice }
        SyncNotRegrantedNotice(account: account, status: model, onRemove: remove)
        SyncUpgradeCard(account: account, status: model, onRemove: remove, onJoin: startAdding)
        if account.isMember {
            SettingsCallout(
                icon: "person.badge.shield.checkmark",
                title: "This Mac Is a Member",
                message: "It syncs your chats. Devices are added and removed on your account's main device.",
                tone: .info
            )
        }
        if let newPhrase {
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Write Down Your New Recovery Phrase",
                    message: "Removing the device changed your recovery phrase. The old one no longer works.",
                    tone: .warning
                ) {
                    SettingsButton(.secondary, "I Wrote It Down") { self.newPhrase = nil }
                }
                SyncPhraseGrid(words: newPhrase)
            }
        }
        if phones.hasPhone, !model.configuration.hostAgentsForOtherDevices {
            SettingsCallout(
                icon: "exclamationmark.triangle.fill",
                title: "Your iPhone Can't Use This Mac's Agents",
                message: "Let your other devices run agents on this Mac so your iPhone can chat with them.",
                tone: .warning
            ) {
                SettingsButton(.primary, "Turn On") { model.setHostAgentsForOtherDevices(true) }
            }
        }
        SyncLocalNetworkCallout(model: model, sameNetworkOnly: true)
        if model.suggestAnywhere, !account.needsReset {
            SettingsCallout(
                icon: "wifi.exclamationmark",
                title: "Your Devices Aren't Connecting",
                message: "This Mac only looks for devices on its own Wi-Fi or Ethernet. If yours are somewhere else, find them anywhere, here and on each of them.",
                tone: .info
            ) {
                SettingsButton(.secondary, "Use Anywhere") { model.setNetworkMode(.anywhere) }
            }
        }
        if let actionError {
            SettingsCallout(icon: "exclamationmark.circle.fill", title: "That Didn't Work", message: actionError, tone: .error) {
                SettingsButton(.tertiary, "Dismiss") { self.actionError = nil }
            }
        }
    }

    @ViewBuilder
    private var recoveryNotice: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            if model.configuration.walletLinked {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Unlock Your Chats",
                    message: "This Mac's sync keys are gone. Your Osaurus recovery phrase restores sync, so it can unlock these chats.",
                    tone: .info
                ) {
                    HStack(spacing: theme.space.s8) {
                        if OsaurusIdentity.existsCached() {
                            SettingsButton(.primary, "Unlock With My Osaurus Recovery Phrase") { useWalletPhrase() }
                        }
                        SettingsButton(.secondary, "Enter phrase") { isRestoring.toggle() }
                        dismissWaitingButton
                    }
                }
            } else if let setAside = SyncStatusModel.setAsideMessage(model.waitingDatabases) {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Enter Your Recovery Phrase",
                    message: setAside,
                    verbatimMessage: true,
                    tone: .info
                ) {
                    HStack(spacing: theme.space.s8) {
                        SettingsButton(.secondary, "Enter phrase") { isRestoring.toggle() }
                        dismissWaitingButton
                    }
                }
            } else {
                SettingsCallout(
                    icon: "key.horizontal.fill",
                    title: "Enter Your Recovery Phrase",
                    message: "This Mac was restored from a backup. Enter the recovery phrase of the account it came from to read its chats.",
                    tone: .info
                ) {
                    SettingsButton(.secondary, "Enter phrase") { isRestoring.toggle() }
                }
            }
            if isRestoring {
                SyncRestoreForm(text: $restoreText) {
                    SyncAccountActions.restore(
                        phrase: restoreText, model: model,
                        onDone: {
                            isRestoring = false
                            restoreText = ""
                        },
                        onError: { actionError = $0 }
                    )
                }
            }
        }
    }

    /// Stops the prompt for set-aside databases without deleting them (`dismissLockedDatabases`).
    @ViewBuilder
    private var dismissWaitingButton: some View {
        if !model.waitingDatabases.isEmpty {
            SettingsButton(.tertiary, "I Don't Have the Phrase") {
                Task {
                    do {
                        try await model.dismissWaitingDatabases()
                        isRestoring = false
                    } catch {
                        actionError = error.syncUserMessage
                    }
                }
            }
        }
    }

    // MARK: - Devices

    /// Devices that sync. This Mac stays here even when removed (its own notice says so).
    private var activeDevices: [Device] {
        model.devices.filter { $0.isSelf || !$0.revoked }
    }

    /// Devices removed from the account: Sync keeps them for good so it can keep turning them away.
    private var removedDevices: [Device] {
        model.devices.filter { $0.revoked && !$0.isSelf }
    }

    /// The selected tab's devices (Active when nothing is removed, so the tab bar is hidden).
    private var listedDevices: [Device] {
        shownTab == .removed && !removedDevices.isEmpty ? removedDevices : activeDevices
    }

    /// The old Relay phone, on Active only.
    private var showsLegacyPhone: Bool {
        legacy.pairedDevice != nil && !(shownTab == .removed && !removedDevices.isEmpty)
    }

    private var devicesSection: some View {
        // Plain, so the tab bar sits between the title and the list's card, outside it.
        SettingsSection(title: "Your Devices", anchorId: "settings.sync.devices", layout: .plain) {
            // Agent detail's tab bar: Active and Removed, once there is a removed device to show.
            if !removedDevices.isEmpty {
                SettingsTabsRow(
                    selection: $listTab,
                    counts: [.active: activeDevices.count, .removed: removedDevices.count],
                    showSearch: false
                )
            }
            SettingsGroup {
                ForEach(listedDevices, id: \.id) { device in
                    deviceRow(device)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if showsLegacyPhone, let phone = legacy.pairedDevice {
                    legacyPhoneRow(phone)
                }
            }
        }
    }

    private func deviceRow(_ device: Device) -> some View {
        SettingsRow(
            title: device.name,
            description: Self.detail(for: device, model: model),
            verbatimTitle: true,
            verbatimDescription: true,
            leading: { SettingsIconTile(icon: device.devicePlatform.symbol) }
        ) {
            HStack(spacing: theme.space.s8) {
                if device.id == account.mainDevice { StatusChip(L("Main Device"), tone: .accent) }
                deviceChip(device)
                if !device.isSelf, !device.revoked {
                    if removingId == device.id {
                        SettingsSpinner(size: .small)
                    } else {
                        SettingsOverflowMenu(help: "Device actions") {
                            let canControl = model.canControl(device)
                            Button { model.setCanControl(!canControl, device: device) } label: {
                                if canControl {
                                    Label(L("Can Use This Mac"), systemImage: "checkmark")
                                } else {
                                    Text(L("Can Use This Mac"))
                                }
                            }
                            // On version 2 only the account's main device takes devices out.
                            if !account.isVersion2 || account.isMainDevice {
                                Divider()
                                Button(role: .destructive) { remove(device) } label: {
                                    Label(L("Remove Device…"), systemImage: "trash")
                                }
                                .disabled(removingId != nil)
                            }
                        }
                    }
                }
                if device.isSelf, account.isVersion2 {
                    if account.isLeaving {
                        SettingsSpinner(size: .small)
                    } else {
                        SettingsOverflowMenu(help: "Device actions") {
                            if account.canRecover {
                                Button { isRecovering = true } label: {
                                    Label(L("Make This the Main Device…"), systemImage: "star.circle")
                                }
                            }
                            Button { isMoving = true } label: {
                                Label(L("Move to a New Account…"), systemImage: "arrow.right.circle")
                            }
                            if account.accountStatus?.standing == .active, !account.inConflict {
                                Divider()
                                Button(role: .destructive) {
                                    SyncAccountActions.leaveAccount(account: account, onError: { actionError = $0 })
                                } label: {
                                    Label(L("Leave Account…"), systemImage: "rectangle.portrait.and.arrow.right")
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func deviceChip(_ device: Device) -> some View {
        if device.isSelf {
            StatusChip(L("This Mac"), tone: .neutral)
        } else if device.revoked {
            StatusChip(L("Removed"), tone: .neutral)
        } else if model.isSyncing(device) {
            StatusChip(L("Syncing"), tone: .accent, showsDot: true, pulses: true)
        } else if model.isConnected(device) {
            StatusChip(L("Connected"), tone: .success, showsDot: true)
        } else {
            StatusChip(L("Offline"), tone: .neutral, showsDot: true)
        }
    }

    /// The device's kind, then how it's doing: in sync and how it's
    /// connected, or when it was last seen. A device that may not steer this Mac says so last.
    static func detail(
        for device: Device, model: SyncStatusModel, now: Date = Date()
    ) -> String {
        let kind = device.devicePlatform.kindLabel
        if device.isSelf { return kind }
        if device.revoked { return String(format: L("%@ · No longer syncs"), kind) }
        let status: String
        if model.isConnected(device) {
            let state = model.isSyncing(device) ? L("Syncing…") : L("Up to date")
            let route = model.isRelayed(device) ? L("Through Osaurus servers") : L("Connected directly")
            status = [kind, state, route].joined(separator: " · ")
        } else if let ms = device.lastSeenMs {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            let relative = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
            status = String(format: L("%@ · Last seen %@"), kind, relative)
        } else {
            status = String(format: L("%@ · Not seen yet"), kind)
        }
        guard !model.canControl(device) else { return status }
        return String(format: L("%@ · Can't use this Mac"), status)
    }

    private func remove(_ device: Device) {
        guard removingId == nil else { return }
        Task { @MainActor in
            removingId = device.id
            defer { removingId = nil }
            do {
                if case let .newPhrase(words) = try await SyncAccountActions.remove(device, model: model) {
                    newPhrase = words
                }
            } catch {
                actionError = error.syncUserMessage
            }
        }
    }

    // MARK: - An iPhone paired the old way

    /// Paired with a 6-digit code before Sync: it keeps working until it joins Sync, which retires the
    /// old pairing by itself (`MobileConnectMigration.phonesChanged`).
    private func legacyPhoneRow(_ phone: PairedMobileDevice) -> some View {
        SettingsRow(
            title: phone.name,
            description: L("iPhone · Paired the old way, with a 6-digit code. Move it to Sync to keep using it with new versions of Osaurus."),
            anchorId: "settings.devices.legacyPhone",
            verbatimTitle: true,
            verbatimDescription: true,
            leading: { SettingsIconTile(icon: "iphone") }
        ) {
            HStack(spacing: theme.space.s8) {
                StatusChip(L("Old Pairing"), tone: .warning)
                SettingsButton(.secondary, "Move to Sync", size: .compact) { startAdding() }
                    .disabled(!model.isOpen || isAdding)
                SettingsOverflowMenu(help: "Device actions") {
                    Button(role: .destructive) { unpairLegacy(phone) } label: {
                        Label(L("Unpair…"), systemImage: "trash")
                    }
                }
            }
        }
    }

    private func unpairLegacy(_ phone: PairedMobileDevice) {
        guard
            SyncAccountActions.confirm(
                String(format: L("Unpair %@?"), phone.name),
                L("It can no longer reach this Mac until you add it again with the QR code."),
                action: L("Unpair")
            )
        else { return }
        legacy.revokeDevice(via: "mac")
    }

    // MARK: - Add Device

    /// The pairing code, its link, and the Mac options, in a popup over the page.
    private var addSheet: some View {
        SettingsSheet(
            icon: "plus",
            title: "Add Device",
            width: SettingsSheetWidth.regular,
            secondary: .init(label: isDone ? "Done" : "Cancel", handler: stopAdding),
            onClose: stopAdding
        ) {
            // Full width, so every state (spinner, code, number) sits centred, not left-aligned while narrower.
            PhonePairingPanel(flow: flow, layout: .stacked)
                .frame(maxWidth: .infinity)
            macOptions
        }
        .environment(\.theme, theme)
    }

    private var isDone: Bool {
        if case .paired = model.pairing { return true }
        return false
    }

    /// Another Mac, or this Mac joining another device's account: the pairing link to paste, and the field
    /// for one.
    @ViewBuilder
    private var macOptions: some View {
        SettingsRow(
            title: "Adding a Mac?",
            description: "Paste this Mac's pairing link on the other Mac, or join another device's account from here."
        ) {
            SettingsButton(.tertiary, showsMacOptions ? "Hide" : "Show", size: .compact) {
                showsMacOptions.toggle()
                if !showsMacOptions { joinLink = "" }
            }
        }
        if showsMacOptions {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                if case let .offering(offer) = model.pairing {
                    ShareCopyRow(label: L("This Mac's pairing link"), value: offer.payload)
                } else if !flow.isActive {
                    SettingsButton(.secondary, "Show Pairing Link", icon: "link") { flow.begin() }
                }
                HStack(spacing: theme.space.s8) {
                    SettingsTextField(
                        placeholder: "Paste another device's pairing link",
                        text: $joinLink,
                        monospaced: true,
                        onSubmit: join
                    )
                    SettingsButton(.secondary, "Join", isLoading: model.pairing == .joining, action: join)
                        .disabled(joinLink.trimmingCharacters(in: .whitespaces).isEmpty || model.pairing == .joining)
                }
                .settingsLandingAnchor("settings.sync.join")
            }
            .padding(theme.space.s16)
            .transition(.opacity)
        }
    }

    /// The popup opens only once Touch ID or the password has said yes; turned down, nothing opens.
    /// On a version 2 account the core says whether this Mac may add devices, and the sheet shows it.
    private func startAdding() {
        Task { @MainActor in
            guard await account.currentVersion() >= 2 else {
                flow.begin { isAdding = true }
                return
            }
            // The page already says this Mac was removed.
            guard !model.revoked, !account.inConflict, !account.needsReset else { return }
            SyncAccountActions.asOwner(L("show a code that adds a device to your sync account")) {
                account.startAddDevice()
                isAddingByGrant = true
            }
        }
    }

    private func stopAdding() {
        flow.end()
        isAdding = false
        showsMacOptions = false
        joinLink = ""
    }

    /// Joining moves this Mac's chats into the other device's account, so it
    /// asks first, and only for a link from the user's own screen.
    private func join() {
        let link = joinLink
        guard SyncStatusModel.isPairingLink(link) else {
            model.join(link: link)
            return
        }
        guard
            SyncAccountActions.confirm(
                L("Join the other device's account?"),
                L("This Mac's chats move to the account of the device that shows this link, and its chats come here. Only use a link shown on your own device's screen."),
                action: L("Join")
            )
        else { return }
        SyncAccountActions.asOwner(L("add this Mac to another device's sync account")) {
            flow.end()
            model.join(link: link)
            joinLink = ""
        }
    }

    private func useWalletPhrase() {
        SyncAccountActions.useWalletPhrase(
            model: model, onDone: { isRestoring = false }, onError: { actionError = $0 })
    }
}

/// Devices' list tabs: the devices that sync, and those removed from the account.
private enum DevicesListTab: String, CaseIterable, AnimatedTabItem {
    case active, removed

    var title: String {
        switch self {
        case .active: return L("Active")
        case .removed: return L("Removed")
        }
    }
}
