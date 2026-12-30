//
//  SyncWayBackViews.swift
//  osaurus
//
//  A Mac signed out of its version 1 account (`SyncWayBack`): the notice on
//  the Devices page and in Developer Tools → Sync, and the sheet that pairs
//  it again with a link from one of the account's devices.
//

import SwiftUI

struct SyncWayBackNotice: View {
    @Environment(\.theme) private var theme
    @ObservedObject var model: SyncStatusModel
    let onPair: () -> Void
    /// Nil in Developer Tools → Sync itself.
    var onOpenSettings: (() -> Void)?
    let onError: @MainActor (String) -> Void

    @State private var isEntering = false
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            switch model.wayBack {
            case .untried:
                SettingsCallout(
                    icon: "iphone.slash",
                    title: "Did You Remove This Mac?",
                    message: SyncWayBack.message(.untried),
                    verbatimMessage: true,
                    tone: .warning
                ) {
                    HStack(spacing: theme.space.s8) {
                        SettingsButton(.primary, "Restore From Phrase…") { isEntering.toggle() }
                        SettingsButton(.secondary, "Pair Again…", action: onPair)
                    }
                    .disabled(!model.isOpen)
                }
                if isEntering {
                    SyncRestoreForm(text: $text) {
                        SyncAccountActions.restore(
                            phrase: text,
                            model: model,
                            onDone: {
                                isEntering = false
                                text = ""
                            },
                            onError: { onError($0) }
                        )
                    }
                }
            case .stillRemoved:
                SettingsCallout(
                    icon: "iphone.slash",
                    title: "Your Account Removed This Mac",
                    message: SyncWayBack.message(.stillRemoved),
                    verbatimMessage: true,
                    tone: .warning
                ) {
                    if let onOpenSettings {
                        SettingsButton(.secondary, "Open Sync Settings", action: onOpenSettings)
                    }
                }
            }
        }
    }
}

/// This Mac joins again with a link from the other device. It shows no code of its own: nobody can join a Mac that is
/// signed out.
struct SyncPairAgainSheet: View {
    @Environment(\.theme) private var theme
    @ObservedObject var model: SyncStatusModel
    @ObservedObject var flow: PhonePairingFlow
    let onClose: () -> Void

    @State private var link = ""

    private var isPaired: Bool {
        if case .paired = model.pairing { return true }
        return false
    }

    var body: some View {
        SettingsSheet(
            icon: "link",
            title: "Pair This Mac Again",
            width: SettingsSheetWidth.regular,
            secondary: .init(label: isPaired ? "Done" : "Cancel", handler: close),
            onClose: close
        ) {
            switch model.pairing {
            case .confirming, .paired:
                PhonePairingPanel(flow: flow, layout: .stacked, offersAnother: false)
                    .frame(maxWidth: .infinity)
            default:
                Text(
                    "On another Mac or PC in the account, open Devices, choose Add Device, and copy the pairing link under Adding a Mac? Then paste it here.",
                    bundle: .module
                )
                .font(SettingsFont.rowDescription)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: theme.space.s8) {
                    SettingsTextField(
                        placeholder: "Paste another device's pairing link",
                        text: $link,
                        monospaced: true,
                        onSubmit: join
                    )
                    SettingsButton(.primary, "Join", isLoading: model.pairing == .joining, action: join)
                        .disabled(link.trimmingCharacters(in: .whitespaces).isEmpty || model.pairing == .joining)
                }
                if case let .failed(message) = model.pairing {
                    SettingsCallout(
                        icon: "exclamationmark.circle.fill",
                        title: "Pairing didn't finish",
                        message: message,
                        verbatimMessage: true,
                        tone: .error
                    )
                }
            }
        }
    }

    private func join() {
        guard model.pairing != .joining else { return }
        guard SyncStatusModel.isPairingLink(link) else { return model.join(link: link) }
        SyncAccountActions.asOwner(L("add this Mac to another device's sync account")) { model.join(link: link) }
    }

    private func close() {
        flow.end()
        onClose()
    }
}
