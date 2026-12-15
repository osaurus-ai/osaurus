//
//  BrowserPreviewBar.swift
//  OsaurusCore — Native Browser Use
//
//  The top of the browser preview window. While the agent drives: what it
//  is doing, Take Over and Stop. While the user has the page: a banner that
//  says why, the way back to the agent, and back / forward / reload / an
//  address field.
//

import SwiftUI

/// Supplies the app theme to the bar hosted in the AppKit panel.
struct HostedBrowserPreviewBar: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    let model: BrowserPreviewModel
    let actions: BrowserPreviewActions

    var body: some View {
        BrowserPreviewBar(model: model, actions: actions)
            .environment(\.theme, themeManager.currentTheme)
    }
}

struct BrowserPreviewBar: View {
    @Environment(\.theme) private var theme
    @ObservedObject var model: BrowserPreviewModel
    let actions: BrowserPreviewActions

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s0) {
            switch model.mode {
            case .watching:
                watchingRow
            case .userControl:
                banner(
                    icon: "hand.raised.fill",
                    title: L("You have the browser"),
                    detail: L("The agent waits until you hand it back."),
                    color: theme.status.info.foreground
                ) {
                    SettingsButton(.primary, "Resume", icon: "play.fill", size: .compact, action: actions.resume)
                    SettingsButton(.destructive, "Stop", icon: "stop.fill", size: .compact, action: actions.stop)
                }
                ThemeHairlineDivider()
                toolbar
            case .asking(let reason):
                banner(
                    icon: "person.fill.questionmark",
                    title: L("The agent needs you"),
                    detail: reason,
                    color: theme.status.warning.foreground
                ) {
                    SettingsButton(.primary, "Done", icon: "checkmark", size: .compact, action: actions.done)
                    SettingsButton(.secondary, "Decline", size: .compact, action: actions.decline)
                }
                ThemeHairlineDivider()
                toolbar
            case .browsing:
                toolbar
            }
            ThemeHairlineDivider()
        }
        .background(theme.surface.raised)
    }

    @ViewBuilder
    private var watchingRow: some View {
        HStack(spacing: theme.space.s8) {
            if let presence = model.presence {
                BrowserPreviewStepLine(presence: presence, isStopping: model.isStopping)
            }
            Spacer(minLength: theme.space.s4)
            if !model.isStopping {
                SettingsButton(
                    .secondary,
                    "Take Over",
                    icon: "hand.raised",
                    size: .compact,
                    help: "Pause the agent and use this page yourself",
                    action: actions.takeOver
                )
                SettingsButton(.destructive, "Stop", icon: "stop.fill", size: .compact, action: actions.stop)
            }
        }
        .padding(.horizontal, theme.space.s10)
        .padding(.vertical, theme.space.s6)
    }

    private func banner<Buttons: View>(
        icon: String,
        title: String,
        detail: String,
        color: Color,
        @ViewBuilder buttons: () -> Buttons
    ) -> some View {
        HStack(alignment: .top, spacing: theme.space.s8) {
            Image(systemName: icon)
                .glyphSize(.label)
                .foregroundColor(color)
            VStack(alignment: .leading, spacing: theme.space.s2) {
                Text(title)
                    .textStyle(.label, weight: 600, theme: theme)
                    .foregroundColor(theme.text.primary)
                Text(detail)
                    .textStyle(.footnote, theme: theme)
                    .foregroundColor(theme.text.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: theme.space.s8)
            buttons()
        }
        .padding(.horizontal, theme.space.s10)
        .padding(.vertical, theme.space.s8)
    }

    private var toolbar: some View {
        HStack(spacing: theme.space.s6) {
            SettingsIconButton("chevron.left", help: "Back", size: .compact, action: actions.back)
                .disabled(!model.canGoBack)
            SettingsIconButton("chevron.right", help: "Forward", size: .compact, action: actions.forward)
                .disabled(!model.canGoForward)
            SettingsIconButton("arrow.clockwise", help: "Reload", size: .compact, action: actions.reload)
            SettingsTextField(
                placeholder: L("Enter a web address"),
                text: $model.address,
                icon: "globe",
                onSubmit: { actions.go(model.address) }
            )
        }
        .padding(.horizontal, theme.space.s10)
        .padding(.vertical, theme.space.s6)
    }
}

/// What the agent is doing, for the watching panel.
private struct BrowserPreviewStepLine: View {
    @Environment(\.theme) private var theme
    @ObservedObject var presence: BrowserRunPresence
    let isStopping: Bool

    var body: some View {
        HStack(spacing: theme.space.s6) {
            SettingsSpinner(size: .mini, tint: theme.status.info.foreground)
            Text(text)
                .textStyle(.footnote, theme: theme)
                .foregroundColor(color)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
        }
    }

    private var text: String {
        if isStopping { return L("Stopping…") }
        switch presence.state {
        case .waitingForApproval: return L("Waiting for your approval in the chat")
        case .waitingForUser(let reason): return L("Waiting for you: \(reason)")
        case .userInControl: return L("Paused while you have the browser")
        case .queued: return L("Waiting for another browser run to finish")
        case .running, .finished: return presence.step
        }
    }

    private var color: Color {
        switch presence.state {
        case .waitingForApproval, .waitingForUser: return theme.status.warning.foreground
        default: return theme.text.secondary
        }
    }
}
