//
//  SyncAddDeviceSheet.swift
//  osaurus
//
//  Add Device on a version 2 account. The new device scans the QR code, or
//  picks this Mac nearby and types the six-digit code; either way this Mac
//  approves it by name and picks its role, and on the QR route types the
//  digits the new device shows. This Mac never shows those digits. Runs
//  `SyncAddDevice` through `SyncAccountModel`.
//

import OsaurusSync
import SwiftUI

struct SyncAddDeviceSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject var account: SyncAccountModel
    let thisDeviceName: String
    let onClose: () -> Void

    var body: some View {
        let screen = account.addDevice?.screen ?? .preparing
        SettingsSheet(
            icon: "plus",
            title: "Add Device",
            width: SettingsSheetWidth.regular,
            primary: primary(screen),
            secondary: secondary(screen),
            onClose: onClose
        ) {
            content(screen)
                .frame(maxWidth: .infinity)
                .animation(theme.motion.standard, value: Self.key(screen))
        }
        .environment(\.theme, theme)
    }

    // MARK: - Footer

    private func primary(_ screen: SyncAddDevice.Screen) -> SettingsSheetFooter.Action? {
        switch screen {
        case let .approval(approval):
            return .init(
                label: "Add",
                // One call per device: the core keeps the first approval and refuses another.
                isEnabled: (!approval.enterDigits || !approval.digits.isEmpty) && !account.isApproving,
                isLoading: account.isApproving,
                handler: account.approve)
        case .paired:
            return .init(label: "Done", handler: onClose)
        case let .closed(_, canRetry) where canRetry:
            return .init(label: "Show New Code", handler: account.startAddDevice)
        default:
            return nil
        }
    }

    private func secondary(_ screen: SyncAddDevice.Screen) -> SettingsSheetFooter.Action? {
        switch screen {
        case .approval:
            return .init(label: "Decline", isEnabled: !account.isApproving, handler: account.decline)
        case .paired:
            return nil
        case .closed:
            return .init(label: "Close", handler: onClose)
        default:
            return .init(label: "Cancel", handler: onClose)
        }
    }

    // MARK: - Screens

    @ViewBuilder
    private func content(_ screen: SyncAddDevice.Screen) -> some View {
        switch screen {
        case .preparing:
            status(.working, title: L("Getting a code ready…"), message: "")
        case let .offer(offer):
            offerScreen(offer)
        case let .approval(approval):
            approvalScreen(approval)
        case let .waiting(name, _):
            status(
                .working,
                title: String(format: L("Waiting for %@"), name),
                message: String(format: L("Choose Join on %@ to finish."), name))
        case let .paired(name):
            status(
                .done,
                title: String(format: L("%@ is added"), name),
                message: L("Your chats and agents now reach it, end-to-end encrypted."))
        case let .closed(message, _):
            status(
                .failed,
                title: L("Pairing didn't finish"),
                message: message.isEmpty ? L("No device was added.") : message)
        }
    }

    private func offerScreen(_ offer: SyncAddDevice.Offer) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            HStack(alignment: .center, spacing: theme.space.s24) {
                ShareQRCardView(text: link(offer))
                    .frame(width: PhonePairingPanel.defaultQRSide, height: PhonePairingPanel.defaultQRSide)
                    .accessibilityLabel(Text("Pairing code for the new device's camera", bundle: .module))
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    Text(
                        verbatim: String(
                            format: L("Scan this code with the new device. Or, on the same network, choose %@ on it and type these digits. If nothing happens when it scans, update Osaurus on that device."),
                            thisDeviceName)
                    )
                    .font(SettingsFont.body)
                    .foregroundColor(theme.text.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    if let typed = offer.offer.typedCode {
                        Text(verbatim: SyncAddDevice.grouped(typed))
                            .font(SettingsFont.pageTitle)
                            .monospaced()
                            .foregroundColor(theme.text.primary)
                            .textSelection(.enabled)
                            .accessibilityLabel(Text(verbatim: typed.map(String.init).joined(separator: " ")))
                    }
                    countdown(until: offer.expiresAt)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let notice = offer.notice {
                SettingsCallout(
                    icon: "exclamationmark.circle.fill", title: "That Attempt Didn't Work", message: notice,
                    verbatimMessage: true, tone: .warning)
            }
            SyncLocalNetworkCallout(model: SyncStatusModel.shared, sameNetworkOnly: true)
            ShareCopyRow(label: L("Pairing link, to paste on another Mac or iPhone"), value: link(offer))
        }
    }

    /// The QR code's link, with where this Mac listens (`PhonePairingLink.AddressHints`).
    private func link(_ offer: SyncAddDevice.Offer) -> String {
        PhonePairingLink.qrText(for: offer.offer.payload, hints: PhonePairingLink.currentHints())
    }

    private func countdown(until expiry: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(expiry.timeIntervalSince(context.date).rounded(.up)))
            Text(verbatim: String(format: L("Expires in %@"), String(format: "%d:%02d", left / 60, left % 60)))
                .font(SettingsFont.caption)
                .monospacedDigit()
                .foregroundColor(theme.text.secondary)
        }
    }

    private func approvalScreen(_ approval: SyncAddDevice.Approval) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            HStack(spacing: theme.space.s12) {
                SettingsIconTile(icon: SyncDevicePlatform(approval.platform).symbol)
                Text(verbatim: String(format: L("Add %@?"), approval.name))
                    .font(SettingsFont.cardTitle)
                    .foregroundColor(theme.text.primary)
            }
            SettingsGroup {
                SettingsPickerRow(
                    title: "Role",
                    description: approval.role == .admin
                        ? "Admin devices can add and remove devices." : "Member devices sync chats but can't add or remove devices.",
                    style: .menu,
                    selection: Binding(get: { approval.role }, set: { account.setApprovalRole($0) }),
                    options: [
                        .init(.admin, "Admin"),
                        .init(.member, "Member"),
                    ]
                )
                if approval.enterDigits {
                    SettingsRow(
                        title: String(format: L("Type the digits shown on %@"), approval.name),
                        description: "",
                        verbatimTitle: true
                    ) {
                        SettingsTextField(
                            placeholder: "123 456",
                            text: Binding(get: { approval.digits }, set: { account.setApprovalDigits($0) }),
                            monospaced: true,
                            isInvalid: approval.notice != nil,
                            autofocus: true,
                            onSubmit: account.approve
                        )
                        .frame(width: theme.space.s64 * 2)
                    }
                }
            }
            if !approval.enterDigits {
                SettingsCallout(
                    icon: "hand.raised.fill",
                    title: "Only Add It If It's the Device in Front of You",
                    message: "Anyone on this network who sees the code can try it.",
                    tone: .warning)
            }
            if let notice = approval.notice {
                SettingsCallout(
                    icon: "exclamationmark.circle.fill", title: "Check and Try Again", message: notice,
                    verbatimMessage: true, tone: .error)
            }
        }
    }

    private enum Status { case working, done, failed }

    private func status(_ kind: Status, title: String, message: String) -> some View {
        VStack(spacing: theme.space.s12) {
            Group {
                switch kind {
                case .working:
                    SettingsSpinner()
                case .done:
                    Image(systemName: "checkmark.circle.fill")
                        .glyphSize(.hero, weight: .semibold)
                        .foregroundColor(theme.status.success.foreground)
                case .failed:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .glyphSize(.hero, weight: .semibold)
                        .foregroundColor(theme.status.warning.foreground)
                }
            }
            .frame(height: PhonePairingPanel.defaultQRSide / 2)
            Text(verbatim: title)
                .font(SettingsFont.cardTitle)
                .foregroundColor(theme.text.primary)
            if !message.isEmpty {
                Text(verbatim: message)
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
    }

    private static func key(_ screen: SyncAddDevice.Screen) -> String {
        switch screen {
        case .preparing: "preparing"
        case let .offer(offer): "offer-\(offer.offer.payload.hashValue)-\(offer.attemptsUsed)"
        case let .approval(approval): "approval-\(approval.device)"
        case .waiting: "waiting"
        case .paired: "paired"
        case .closed: "closed"
        }
    }
}
