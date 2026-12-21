//
//  DevicesRailButton.swift
//  osaurus
//
//  Devices on the main window's rail, below Lessons. Its dot says how sync is
//  doing at a glance: green up to date, a slow accent pulse while chats
//  cross, amber while no other device is connected, red when sync needs the
//  person. With no other device yet it carries a still accent dot until the
//  card is first opened, so the iPhone app is found. The dot never carries
//  the meaning alone: the tooltip and VoiceOver say it in words.
//
//  A click opens a small card like Usage's: the status, each other device
//  and when it was last seen, Add Device (Settings ▸ Devices, showing the
//  code) and Manage (Settings ▸ Devices).
//

import OsaurusSync
import SwiftUI

struct DevicesRailButton: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var model = SyncStatusModel.shared
    @ObservedObject private var legacy = MobilePairingService.shared
    @AppStorage(DevicesPage.visitedDefaultsKey) private var visited = false
    @State private var interaction = ClickMenuInteraction()

    /// Rows past this are on the Devices page.
    static let maxRows = 5

    var body: some View {
        let dot = Self.dot(for: model.devicesStatus, pageVisited: visited)
        SettingsIconButton(
            "laptopcomputer.and.iphone", help: helpText, size: .regular, isActive: interaction.isPresented,
            role: .tertiary
        ) {
            interaction.clickTrigger()
        }
        .frame(width: theme.space.s32, height: theme.space.s32)
        .settingsLandingAnchor("devices.rail")
        .overlay(alignment: .topTrailing) {
            if let dot {
                statusDot(dot, size: theme.space.s8, outlined: true)
                    .padding(theme.space.s2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
        }
        .animation(theme.motion.quick, value: dot)
        .accessibilityValue(Text(verbatim: statusText))
        .onAppear { model.beginSummaryWatching() }
        .onDisappear { model.endSummaryWatching() }
        .onChange(of: interaction.isPresented) { _, isPresented in
            if isPresented {
                visited = true
                model.start()
                model.beginWatching()
            } else {
                model.endWatching()
            }
        }
        .anchoredCard(
            isPresented: $interaction.isPresented,
            size: CGSize(width: 260, height: cardHeight),
            alignment: .leading, besideAnchor: true, constrainToWindow: true, takesFocus: interaction.takesFocus,
            shadowPadding: 18, accessibilityLabel: L("Devices")
        ) {
            card
        }
    }

    // MARK: - Card

    private var rows: [Row] {
        var rows = model.devices.filter { !$0.isSelf && !$0.revoked }.map { Row(device: $0, model: model) }
        if let phone = legacy.pairedDevice {
            rows.append(Row(id: "legacy-phone", name: phone.name, symbol: "iphone", state: .oldPairing))
        }
        return Array(rows.prefix(Self.maxRows))
    }

    private var attentionMessage: String? {
        guard model.devicesStatus == .attention else { return nil }
        if model.revoked || model.recoveryAvailable { return L("Open Devices to fix this") }
        return model.openError
    }

    /// The card is drawn at a fixed size: a header, the rows (or a line when
    /// there are none), a divider and the footer.
    private var cardHeight: CGFloat {
        let count = rows.count
        let body: CGFloat = count == 0 ? 44 : CGFloat(count) * 18 + CGFloat(count - 1) * 8
        return 104 + body + (attentionMessage == nil ? 0 : 28)
    }

    private var card: some View {
        VStack(spacing: theme.space.s12) {
            HStack(spacing: theme.space.s8) {
                statusDot(Self.dot(for: model.devicesStatus, pageVisited: true) ?? .idle, size: 7, outlined: false)
                    .accessibilityHidden(true)
                Text(verbatim: statusText)
                    .lineLimit(1).truncationMode(.tail)
                    .contentTransition(.opacity)
            }
            .textStyle(.body)
            .foregroundStyle(theme.text.primary)
            .frame(maxWidth: .infinity, minHeight: 30)
            .padding(.horizontal, theme.space.s8)
            .background(theme.surface.subtle, in: RoundedRectangle(cornerRadius: theme.radius.small))
            .animation(theme.motion.quick, value: statusText)

            if let attentionMessage {
                Label {
                    Text(verbatim: attentionMessage).lineLimit(1).truncationMode(.tail)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .textStyle(.caption)
                .foregroundStyle(theme.status.error.foreground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, theme.space.s8)
                .help(attentionMessage)
            }

            if rows.isEmpty {
                Text("Add your iPhone to chat with your agents from anywhere.", bundle: .module)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, theme.space.s8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: theme.space.s8) {
                    ForEach(rows) { row in rowView(row) }
                }
                .padding(.horizontal, theme.space.s8)
                .frame(maxHeight: .infinity, alignment: .top)
            }

            Rectangle().fill(theme.surface.overlay).frame(height: theme.stroke.default)
            HStack {
                SettingsButton(.tertiary, "Add Device", icon: "plus", size: .extraSmall) {
                    interaction.didDismiss()
                    DevicesPage.requestAdd()
                }
                .disabled(model.devicesStatus == .off)
                Spacer()
                Button {
                    interaction.didDismiss()
                    AppDelegate.shared?.showManagementWindow(initialTab: .devices)
                } label: {
                    HStack(spacing: theme.space.s4) {
                        Text("Manage", bundle: .module)
                        Image(systemName: "arrow.right")
                    }
                }
                .buttonStyle(.settings(.tertiary, size: .extraSmall))
            }
        }
        .padding(theme.space.s6 + theme.stroke.default)
        .chatContextMenuSurface()
        .themeElevation(theme.elevation.overlay)
    }

    private func rowView(_ row: Row) -> some View {
        HStack(spacing: theme.space.s8) {
            Image(systemName: row.symbol)
                .frame(width: theme.space.s16)
                .foregroundStyle(theme.text.tertiary)
            Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: theme.space.s4)
            HStack(spacing: theme.space.s4) {
                if let dot = row.state.dot {
                    statusDot(dot, size: 6, outlined: false)
                }
                Text(verbatim: row.state.label).monospacedDigit()
            }
            .fixedSize()
            .foregroundStyle(row.state.isLive ? theme.text.secondary : theme.text.tertiary)
        }
        .textStyle(.caption)
        .foregroundStyle(theme.text.secondary)
        .frame(height: 18)
        .accessibilityElement(children: .combine)
    }

    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            case syncing, connected, lastSeen(Date), notSeen, oldPairing

            var label: String {
                switch self {
                case .syncing: L("Syncing")
                case .connected: L("Up to date")
                case let .lastSeen(date): DevicesRailButton.lastSeen(date)
                case .notSeen: L("Not seen yet")
                case .oldPairing: L("Old pairing")
                }
            }

            var dot: Dot? {
                switch self {
                case .syncing: .syncing
                case .connected: .success
                case .oldPairing: .warning
                case .lastSeen, .notSeen: nil
                }
            }

            var isLive: Bool { self == .syncing || self == .connected }
        }

        let id: String
        let name: String
        let symbol: String
        let state: State
    }

    static func lastSeen(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return L("Just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: now)
    }

    // MARK: - Dot

    enum Dot: Equatable {
        case success, syncing, warning, error, invite, idle
    }

    static func dot(for status: SyncStatusModel.DevicesStatus, pageVisited: Bool) -> Dot? {
        switch status {
        case .attention: .error
        case .waiting: .warning
        case .syncing: .syncing
        case .upToDate: .success
        case .noDevices: pageVisited ? nil : .invite
        case .starting, .off: nil
        }
    }

    private func statusDot(_ dot: Dot, size: CGFloat, outlined: Bool) -> some View {
        let color: Color =
            switch dot {
            case .success: theme.status.success.foreground
            case .warning: theme.status.warning.foreground
            case .error: theme.status.error.foreground
            case .syncing, .invite: theme.action.primary.default.background
            case .idle: theme.text.tertiary
            }
        return TimelineView(.animation(paused: dot != .syncing || reduceMotion)) { context in
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .overlay(
                    Circle().strokeBorder(theme.surface.canvas, lineWidth: outlined ? theme.stroke.knockout : 0)
                )
                .opacity(dot == .syncing && !reduceMotion ? Self.pulse(at: context.date) : 1)
        }
        .frame(width: size, height: size)
    }

    /// 0.45 to 1 and back over two seconds.
    private static func pulse(at date: Date) -> Double {
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
        return 0.45 + 0.55 * (1 + cos(phase * 2 * .pi)) / 2
    }

    private var helpText: String {
        String(format: L("Devices: %@"), statusText)
    }

    private var statusText: String {
        DevicesPage.statusLine(model)
    }
}

extension DevicesRailButton.Row {
    @MainActor init(device: Device, model: SyncStatusModel) {
        let state: State
        if model.isSyncing(device) {
            state = .syncing
        } else if model.isConnected(device) {
            state = .connected
        } else if let ms = device.lastSeenMs {
            state = .lastSeen(Date(timeIntervalSince1970: Double(ms) / 1000))
        } else {
            state = .notSeen
        }
        self.init(id: device.id, name: device.name, symbol: device.devicePlatform.symbol, state: state)
    }
}
