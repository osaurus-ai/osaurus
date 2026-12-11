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
    @ObservedObject private var phones = SyncPhoneDevices.shared
    @ObservedObject private var legacy = MobilePairingService.shared
    @StateObject private var flow = PhonePairingFlow()
    @ObservedObject private var addRequest = DevicesAddRequest.shared
    @AppStorage(visitedDefaultsKey) private var visited = false

    @State private var isAdding = false
    @State private var showsMacOptions = false
    @State private var joinLink = ""
    @State private var newPhrase: [String]?
    @State private var removingId: String?
    @State private var actionError: String?
    @State private var isRestoring = false
    @State private var restoreText = ""

    private var theme: ThemeProtocol { themeManager.currentTheme }

    var body: some View {
        SettingsPage {
            SettingsPageHeader(
                title: "Devices",
                subtitle: "Your Mac, iPhone and other Macs share chats and agents, end-to-end encrypted",
                primary: {
                    if hasOtherDevices, !isAdding {
                        SettingsButton(.primary, "Add Device", icon: "plus") { startAdding() }
                            .disabled(!model.isOpen)
                    }
                }
            )
        } content: {
            statusLine
            notices
            if hasOtherDevices {
                devicesSection
                if isAdding { addSection }
            } else {
                addSection
                if !model.devices.isEmpty { devicesSection }
            }
        }
        .environment(\.theme, theme)
        .animation(theme.motion.standard, value: isAdding)
        .animation(theme.motion.standard, value: model.devices.map(\.id))
        .onAppear {
            visited = true
            model.start()
            model.beginWatching()
            if addRequest.take() { startAdding() }
        }
        .onChange(of: addRequest.isPending) { _, isPending in
            if isPending, addRequest.take() { startAdding() }
        }
        .onDisappear {
            model.endWatching()
            stopAdding()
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
        if model.revoked {
            SettingsCallout(
                icon: "iphone.slash",
                title: "This Mac Was Removed",
                message: "Its chats stay here, but they no longer sync. Sign out in Developer Tools → Sync to pair this Mac again.",
                tone: .warning
            ) {
                SettingsButton(.secondary, "Open Sync Settings") {
                    AppDelegate.shared?.showManagementWindow(initialTab: .syncAdvanced)
                }
            }
        }
        if model.recoveryAvailable { recoveryNotice }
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
        if model.suggestAnywhere {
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

    // MARK: - Devices

    private var devicesSection: some View {
        SettingsSection(title: "Your Devices", anchorId: "settings.sync.devices") {
            ForEach(model.devices, id: \.id) { device in
                deviceRow(device)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if let phone = legacy.pairedDevice {
                legacyPhoneRow(phone)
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
                deviceChip(device)
                if !device.isSelf, !device.revoked {
                    if removingId == device.id {
                        SettingsSpinner(size: .small)
                    } else {
                        SettingsOverflowMenu(help: "Device actions") {
                            Button(role: .destructive) { remove(device) } label: {
                                Label(L("Remove Device…"), systemImage: "trash")
                            }
                            .disabled(removingId != nil)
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

    /// The device's kind, then how it's doing: in sync and how it's connected, or when it was last seen.
    static func detail(for device: Device, model: SyncStatusModel, now: Date = Date()) -> String {
        let kind = device.devicePlatform.kindLabel
        if device.isSelf { return kind }
        if device.revoked { return String(format: L("%@ · No longer syncs"), kind) }
        if model.isConnected(device) {
            let state = model.isSyncing(device) ? L("Syncing…") : L("Up to date")
            let route = model.isRelayed(device) ? L("Through Osaurus servers") : L("Connected directly")
            return [kind, state, route].joined(separator: " · ")
        }
        guard let ms = device.lastSeenMs else { return String(format: L("%@ · Not seen yet"), kind) }
        let date = Date(timeIntervalSince1970: Double(ms) / 1000)
        let relative = RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
        return String(format: L("%@ · Last seen %@"), kind, relative)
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

    private var addSection: some View {
        SettingsSection(
            title: hasOtherDevices ? "Add Device" : "Add Your iPhone",
            subtitle: hasOtherDevices
                ? nil : "Chat with your agents from your iPhone. They run on this Mac, with its models, tools and files.",
            anchorId: "settings.sync.addDevice",
            accessory: {
                if hasOtherDevices {
                    SettingsButton(.tertiary, isDone ? "Done" : "Cancel", size: .compact) { stopAdding() }
                }
            }
        ) {
            PhonePairingPanel(flow: flow)
                .padding(theme.space.s16)
            macOptions
        }
        .transition(.opacity.combined(with: .move(edge: .top)))
        .settingsLandingAnchor("settings.devices.iPhoneApp")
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

    private func startAdding() {
        isAdding = true
        flow.begin()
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
        do {
            try SyncAccountActions.useWalletPhrase(model: model)
            isRestoring = false
        } catch {
            actionError = error.syncUserMessage
        }
    }
}
