//
//  PhonePairingPanel.swift
//  osaurus
//
//  The pairing code every surface shows, and what follows it: one QR code
//  for the Osaurus app on the iPhone to scan (`PhonePairingLink.qrText`), the
//  number both devices show, then the device added. The Devices page and the
//  last onboarding step embed it; `PhonePairingFlow` runs it.
//

import AppKit
import OsaurusSync
import SwiftUI

struct PhonePairingPanel: View {
    enum Layout {
        /// The code beside its words (the Devices page).
        case beside
        /// The words under the code, centered (onboarding).
        case stacked
    }

    @Environment(\.theme) private var theme
    @ObservedObject var flow: PhonePairingFlow
    var layout: Layout = .beside
    var qrSide: CGFloat = PhonePairingPanel.defaultQRSide
    /// Offers another code once a device is added.
    var offersAnother = true

    static let defaultQRSide: CGFloat = 168

    var body: some View {
        let phase = flow.phase
        Group {
            switch layout {
            case .beside:
                HStack(alignment: .center, spacing: theme.space.s24) {
                    codeArea(phase)
                    details(phase)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .stacked:
                VStack(spacing: theme.space.s16) {
                    codeArea(phase)
                    details(phase)
                }
            }
        }
        .animation(theme.motion.standard, value: Self.key(phase))
    }

    // MARK: Code

    @ViewBuilder
    private func codeArea(_ phase: PhonePairingFlow.Phase) -> some View {
        switch phase {
        case let .showingCode(offer):
            ShareQRCardView(text: PhonePairingLink.qrText(for: offer.payload, hints: PhonePairingLink.currentHints()))
                .frame(width: qrSide, height: qrSide)
                .accessibilityLabel(Text("Pairing code for the Osaurus app on your iPhone", bundle: .module))
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
        case let .checkNumber(confirmation):
            square {
                Text(verbatim: SyncStatusModel.groupedConfirmationCode(confirmation.code))
                    .font(SettingsFont.pageTitle)
                    .monospaced()
                    .foregroundColor(theme.text.primary)
                    .accessibilityLabel(Text(verbatim: confirmation.code.map(String.init).joined(separator: " ")))
            }
            .modifier(AwaitingAnswerBorder(active: !confirmation.confirmed, radius: theme.radius.medium))
        case .paired:
            square {
                Image(systemName: "checkmark.circle.fill")
                    .glyphSize(.hero, weight: .semibold)
                    .foregroundColor(theme.status.success.foreground)
            }
        case .preparing:
            square { SettingsSpinner() }
        case .failed, .unavailable:
            square {
                Image(systemName: "exclamationmark.triangle.fill")
                    .glyphSize(.hero, weight: .semibold)
                    .foregroundColor(theme.status.warning.foreground)
            }
        case .ready:
            square {
                Image(systemName: "qrcode")
                    .glyphSize(.jumbo, weight: .regular)
                    .foregroundColor(theme.text.tertiary)
            }
        case .needsOwner:
            square {
                Image(systemName: "lock.fill")
                    .glyphSize(.hero, weight: .semibold)
                    .foregroundColor(theme.text.tertiary)
            }
        }
    }

    private func square(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .frame(width: qrSide, height: qrSide)
            .settingsChrome(.inset)
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    // MARK: Words

    private func details(_ phase: PhonePairingFlow.Phase) -> some View {
        let alignment: HorizontalAlignment = layout == .beside ? .leading : .center
        return VStack(alignment: alignment, spacing: theme.space.s12) {
            VStack(alignment: alignment, spacing: theme.space.s6) {
                Text(verbatim: title(phase))
                    .font(SettingsFont.cardTitle)
                    .foregroundColor(theme.text.primary)
                Text(verbatim: message(phase))
                    .font(SettingsFont.rowDescription)
                    .foregroundColor(theme.text.secondary)
            }
            .multilineTextAlignment(layout == .beside ? .leading : .center)
            .fixedSize(horizontal: false, vertical: true)
            .id(Self.key(phase))
            .transition(.opacity)
            actions(phase)
            if case .showingCode = phase {
                SyncLocalNetworkCallout(model: flow.model, sameNetworkOnly: true)
            }
        }
    }

    private func title(_ phase: PhonePairingFlow.Phase) -> String {
        switch phase {
        case .ready: return L("Add your iPhone")
        case .preparing: return L("Getting a code ready…")
        case .showingCode: return L("Scan this code in the Osaurus app on your iPhone")
        case let .checkNumber(confirmation) where confirmation.otherTypesCode:
            return confirmation.confirmed
                ? String(format: L("Waiting for %@"), confirmation.name)
                : String(format: L("Type these digits on %@"), confirmation.name)
        case let .checkNumber(confirmation):
            return confirmation.confirmed
                ? String(format: L("Waiting for %@"), confirmation.name)
                : String(
                    format: L("Does %@ show %@?"), confirmation.name,
                    SyncStatusModel.groupedConfirmationCode(confirmation.code))
        case let .paired(name): return String(format: L("%@ is added"), name)
        case .failed: return L("Pairing didn't finish")
        case .unavailable: return L("Sync isn't running")
        case .needsOwner: return L("Confirm it's you")
        }
    }

    private func message(_ phase: PhonePairingFlow.Phase) -> String {
        switch phase {
        case .ready:
            return L("Show a code here, then scan it with the Osaurus app on your iPhone. Chats and agents follow, end-to-end encrypted.")
        case .preparing:
            return L("This takes a moment the first time.")
        case let .showingCode(offer)
        where (PhonePairingLink.offerVersion(offer.payload) ?? 0) >= PhonePairingLink.accountVersion2Offer:
            return L("Open Osaurus on your iPhone and scan this code on its pairing screen. If nothing happens, update Osaurus on your iPhone. No app yet? Get the iPhone App first.")
        case .showingCode:
            return L("Open Osaurus on your iPhone and scan this code on its pairing screen. No app yet? Get the iPhone App first.")
        case let .checkNumber(confirmation) where confirmation.otherTypesCode:
            return confirmation.confirmed
                ? String(format: L("Keep these digits up until %@ adds this Mac."), confirmation.name)
                : String(format: L("Then choose Join %@ here. Only join a device that's yours."), confirmation.name)
        case let .checkNumber(confirmation):
            return confirmation.confirmed
                ? String(format: L("Tap Yes on %@ to finish."), confirmation.name)
                : L("Only confirm if both show the same number. Anyone who gets past this joins your devices.")
        case .paired:
            return L("Your chats and agents now reach it, end-to-end encrypted.")
        case let .failed(message), let .unavailable(message):
            return message
        case .needsOwner:
            return L("Osaurus asks before showing a code, since a device that scans it joins your devices.")
        }
    }

    @ViewBuilder
    private func actions(_ phase: PhonePairingFlow.Phase) -> some View {
        switch phase {
        case .showingCode, .preparing:
            SettingsButton(.tertiary, "Get the iPhone App", icon: "arrow.up.right", size: .compact) {
                NSWorkspace.shared.open(PhonePairingLink.appURL)
            }
            .help(L("Osaurus for iPhone and iPad"))
        case let .checkNumber(confirmation):
            HStack(spacing: theme.space.s8) {
                if confirmation.confirmed {
                    SettingsButton(.tertiary, "Cancel") { flow.model.rejectPairing() }
                } else if confirmation.otherTypesCode {
                    SettingsButton(
                        .primary, String(format: L("Join %@"), confirmation.name), verbatim: true
                    ) { flow.model.confirmPairing() }
                    SettingsButton(.secondary, "Cancel") { flow.model.rejectPairing() }
                } else {
                    SettingsButton(.primary, "Numbers Match") { flow.model.confirmPairing() }
                    SettingsButton(.secondary, "They're Different") { flow.model.rejectPairing() }
                }
            }
        case .paired:
            if offersAnother {
                SettingsButton(.secondary, "Add Another Device", icon: "plus") { flow.again() }
            }
        case .failed:
            SettingsButton(.primary, "Try Again") { flow.again() }
        case .unavailable:
            SettingsButton(.primary, "Try Again") { flow.model.retryOpen() }
        case .ready:
            HStack(spacing: theme.space.s8) {
                SettingsButton(.primary, "Show Code", icon: "qrcode") { flow.begin() }
                SettingsButton(.tertiary, "Get the iPhone App", icon: "arrow.up.right") {
                    NSWorkspace.shared.open(PhonePairingLink.appURL)
                }
            }
        case .needsOwner:
            SettingsButton(.primary, "Show Code", icon: "qrcode") { flow.begin() }
        }
    }

    private static func key(_ phase: PhonePairingFlow.Phase) -> String {
        switch phase {
        case .ready: "ready"
        case .preparing: "preparing"
        case let .showingCode(offer): "code-\(offer.code)"
        case let .checkNumber(confirmation): "number-\(confirmation.confirmed)"
        case .paired: "paired"
        case .failed: "failed"
        case .unavailable: "unavailable"
        case .needsOwner: "owner"
        }
    }
}

/// A slow pulse of a card's border while it waits on the person (the number check). Still, at its brighter
/// edge, with Reduce Motion.
struct AwaitingAnswerBorder: ViewModifier {
    let active: Bool
    let radius: CGFloat

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// One fade in and out, in seconds.
    private static let period: Double = 2.4

    func body(content: Content) -> some View {
        content.overlay {
            if active {
                // Drawn from the clock, not a repeating animation: `withAnimation(.repeatForever)` ran in the
                // transaction that also laid out the surrounding view, so all of it kept animating with it.
                TimelineView(.animation(paused: reduceMotion)) { context in
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(theme.status.info.foreground, lineWidth: theme.stroke.focus)
                        .opacity(reduceMotion ? 0.7 : Self.opacity(at: context.date))
                }
                .allowsHitTesting(false)
            }
        }
    }

    /// 0.2 to 0.85 and back, eased.
    private static func opacity(at date: Date) -> Double {
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
        let wave = (1 - cos(phase * 2 * .pi)) / 2
        return 0.2 + 0.65 * wave
    }
}
