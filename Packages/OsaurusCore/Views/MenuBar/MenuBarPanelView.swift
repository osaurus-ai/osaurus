//
//  MenuBarPanelView.swift
//  osaurus
//
//  The menu-bar popover: what is waiting on you, answerable in place.
//
//  - Header: server state and the app menu (open, copy URL, docs, quit).
//  - Needs You: every blocking request (`ApprovalPresentation.waiting`),
//    oldest first, as cards with their answers.
//  - Updates: messages and notices still pending, newest first.
//  - Footer: live CPU and RAM, and the loaded models.
//
//  Requests come from `AttentionCenter`, the queue the Inbox page, the chat
//  cards and the notifications answer, so an answer here clears them all.
//

import AppKit
import SwiftUI

struct MenuBarPanelView: View {
    @EnvironmentObject var server: ServerController
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var center: AttentionCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var theme: ThemeProtocol { themeManager.currentTheme }

    init(center: AttentionCenter = .shared) {
        self.center = center
    }

    static let width: CGFloat = 360
    /// The list scrolls past this, so the popover fits a small display.
    static let maxListHeight: CGFloat = 460

    @State private var showError = false
    @State private var listHeight: CGFloat = 0

    private var waiting: [AttentionItem] { ApprovalPresentation.waiting(in: center) }
    private var updates: [AttentionItem] { ApprovalPresentation.updates(in: center) }

    var body: some View {
        VStack(spacing: theme.space.s0) {
            MenuBarHeader(onRetry: retryServer)
                .padding(.horizontal, theme.space.s16)
                .padding(.vertical, theme.space.s12)
            MenuBarRule()
            list
            MenuBarRule()
            MenuBarLoadedModels()
            SystemResourceMonitor()
                .padding(theme.space.s12)
        }
        .frame(width: Self.width)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
        .tint(theme.action.primary.default.background)
        .themedAlert(
            "Server Error",
            isPresented: $showError,
            message: server.lastErrorMessage ?? "An error occurred while managing the server.",
            primaryButton: .primary("OK") {}
        )
        .themedAlertScope(.content)
        .overlay(ThemedAlertHost(scope: .content))
    }

    @ViewBuilder
    private var list: some View {
        if waiting.isEmpty && updates.isEmpty {
            SettingsEmptyState(
                icon: "checkmark.circle",
                title: "You're all caught up",
                subtitle: "Agent questions and approvals show up here.",
                style: .inline
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, theme.space.s24)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: theme.space.s16) {
                    needsYou
                    if !updates.isEmpty {
                        MenuBarUpdatesSection(items: updates, center: center)
                    }
                }
                .padding(theme.space.s12)
                .animation(reduceMotion ? nil : theme.motion.standard, value: waiting.map(\.id))
                .animation(reduceMotion ? nil : theme.motion.standard, value: updates.map(\.id))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            }
            .scrollIndicators(.automatic)
            .frame(height: min(listHeight, Self.maxListHeight))
            .clipped()
        }
    }

    @ViewBuilder
    private var needsYou: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            MenuBarSectionHeader(title: "Needs You", badge: waiting.count, prominence: .attention) {
                SettingsButton(.tertiary, "Open Inbox", icon: "arrow.up.right", size: .compact) {
                    AppDelegate.shared?.showManagementWindow(initialTab: .approvals)
                }
            }
            if waiting.isEmpty {
                Text(localized: "Nothing needs you right now.")
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.tertiary)
            }
            ForEach(waiting) { item in
                MenuBarInboxCard(item: item, center: center)
                    .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            }
        }
    }

    private func retryServer() {
        guard server.serverHealth != .running else { return }
        Task { @MainActor in
            await server.startServer()
            if server.lastErrorMessage != nil { showError = true }
        }
    }
}

// MARK: - Header

private struct MenuBarHeader: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var server: ServerController
    let onRetry: () -> Void

    static let iconSide: CGFloat = 32

    @State private var copied = false

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    private var serverURL: String { "http://\(server.localNetworkAddress):\(String(server.port))" }

    var body: some View {
        HStack(spacing: theme.space.s10) {
            Button(action: openApp) {
                Image(nsImage: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: Self.iconSide, height: Self.iconSide)
                    .clipShape(RoundedRectangle(cornerRadius: theme.radius.medium, style: .continuous))
            }
            .buttonStyle(.plain)
            .localizedHelp("Open Osaurus")

            VStack(alignment: .leading, spacing: theme.space.s2) {
                HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                    Text(verbatim: "Osaurus")
                        .font(SettingsFont.cardTitle)
                        .foregroundColor(theme.text.primary)
                    Text(verbatim: appVersion)
                        .font(SettingsFont.caption)
                        .foregroundColor(theme.text.tertiary)
                }
                serverLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            serverState
            SettingsOverflowMenu(help: "Osaurus", size: .compact) { menu }
        }
    }

    @ViewBuilder
    private var serverLine: some View {
        if server.isRunning || server.isRestarting {
            HStack(spacing: theme.space.s4) {
                Text(verbatim: serverURL)
                    .font(SettingsFont.monoSmall)
                    .foregroundColor(theme.text.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button(action: copyURL) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .glyphSize(.micro)
                        .foregroundColor(copied ? theme.status.success.foreground : theme.text.tertiary)
                }
                .buttonStyle(.plain)
                .localizedHelp("Copy URL")
            }
        } else {
            Text(verbatim: statusLine)
                .font(SettingsFont.monoSmall)
                .foregroundColor(theme.text.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(statusLine)
        }
    }

    @ViewBuilder
    private var serverState: some View {
        switch server.serverHealth {
        case .running:
            StatusChip(L("Server On"), tone: .success, showsDot: true)
        case .starting:
            StatusChip(L("Starting"), tone: .warning, showsDot: true, pulses: true)
        case .restarting:
            StatusChip(L("Restarting"), tone: .warning, showsDot: true, pulses: true)
        case .stopping:
            StatusChip(L("Stopping"), tone: .warning, showsDot: true, pulses: true)
        case .stopped:
            StatusChip(L("Server Off"), tone: .neutral, showsDot: true)
        case .error:
            SettingsButton(.destructive, "Retry", icon: "arrow.clockwise", size: .compact, action: onRetry)
                .localizedHelp("Retry starting the server")
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button(L("Open Osaurus")) { AppDelegate.shared?.showChatWindowFromMenuBar() }
        Button(L("Copy Server URL")) { copyURL() }
            .disabled(!server.isRunning)
        if server.serverHealth == .running {
            Button(L("Turn Server Off")) { Task { await server.stopServer() } }
        } else if server.serverHealth == .stopped {
            Button(L("Turn Server On")) { Task { await server.startServer() } }
        }
        Button(L("Documentation")) {
            if let url = URL(string: "https://docs.osaurus.ai/") {
                // Async variant avoids a synchronous LaunchServices XPC
                // round-trip that can hang the main thread.
                NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
        Divider()
        Button(L("Quit Osaurus")) { NSApp.terminate(nil) }
    }

    private var statusLine: String {
        switch server.serverHealth {
        case .stopped: return L("Server is off")
        case .starting: return L("Starting...")
        case .running: return L("Running on port \(String(server.port))")
        case .restarting: return L("Restarting...")
        case .stopping: return L("Stopping...")
        case .error(let message): return L("Error: \(message)")
        }
    }

    private func openApp() {
        AppDelegate.shared?.showChatWindowFromMenuBar()
    }

    private func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(serverURL, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}

// MARK: - Loaded models

/// The local models holding memory right now, with their size and an
/// Unload button. Reads and unloads through the same calls as the loaded
/// models inspector, which "+N more" opens.
private struct MenuBarLoadedModels: View {
    @Environment(\.theme) private var theme
    @State private var items: [ModelRuntime.ModelCacheSummary] = []
    @State private var unloadingNames: Set<String> = []
    @State private var showInspector = false

    static let visibleLimit = 2

    var body: some View {
        Group {
            if !items.isEmpty {
                VStack(alignment: .leading, spacing: theme.space.s6) {
                    Text("Loaded", bundle: .module)
                        .font(SettingsFont.smallLabel)
                        .foregroundColor(theme.text.secondary)
                    ForEach(items.prefix(Self.visibleLimit), id: \.name) { item in
                        row(item)
                    }
                    if items.count > Self.visibleLimit {
                        Button(action: { showInspector = true }) {
                            Text(localized: "+\(items.count - Self.visibleLimit) more")
                        }
                        .assignedSettingsButtonStyle(.tertiary, size: .extraExtraSmall)
                        .accessibilityIdentifier("menubar.loaded.more")
                        .popover(isPresented: $showInspector, arrowEdge: .top) {
                            ModelCacheInspectorView(onRefresh: { Task { await refresh() } })
                        }
                    }
                }
                .padding(.horizontal, theme.space.s12)
                .padding(.top, theme.space.s12)
            }
        }
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .modelRuntimeResidencyChanged)) { _ in
            Task { await refresh() }
        }
    }

    private static func engineBadgeText(for item: ModelRuntime.ModelCacheSummary) -> String? {
        guard let label = item.engineLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
            !label.isEmpty
        else { return nil }
        return label
    }

    private static func speculationBadgeText(for item: ModelRuntime.ModelCacheSummary) -> String? {
        guard let raw = item.draftStrategyDescription?.trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty
        else { return nil }
        let lower = raw.lowercased()
        if lower == "none" || lower == "off" || lower == "disabled" {
            return nil
        }
        if lower.hasPrefix("trex:") {
            let suffix = raw.dropFirst("trex:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffixLower = suffix.lowercased()
            if suffixLower.isEmpty || suffixLower == "none" || suffixLower == "off" || suffixLower == "disabled" {
                return nil
            }
            return suffixLower == "auto" ? "Spec" : suffix
        }
        return raw
    }

    private func row(_ item: ModelRuntime.ModelCacheSummary) -> some View {
        let isUnloading = unloadingNames.contains(item.name)
        let engineBadge = Self.engineBadgeText(for: item)
        let speculationBadge = Self.speculationBadgeText(for: item)
        return HStack(spacing: theme.space.s8) {
            VStack(alignment: .leading, spacing: theme.space.s2) {
                HStack(spacing: theme.space.s4) {
                    Text(verbatim: item.name)
                        .font(SettingsFont.compactLabel)
                        .foregroundColor(theme.text.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(item.name)
                    if let engineBadge {
                        StatusChip(
                            engineBadge,
                            tone: engineBadge.caseInsensitiveCompare("TREX") == .orderedSame
                                ? .info : .neutral
                        )
                    }
                }
                if let speculationBadge {
                    StatusChip(speculationBadge, tone: .accent, icon: "hare")
                }
            }
            Spacer(minLength: theme.space.s4)
            Text(verbatim: ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .memory))
                .font(SettingsFont.monoSmall)
                .foregroundColor(theme.text.tertiary)
            Button(action: { Task { await unload(item) } }) {
                Text(isUnloading ? "Unloading…" : "Unload", bundle: .module)
            }
            .assignedSettingsButtonStyle(.secondary, isLoading: isUnloading, size: .compact)
            .disabled(isUnloading)
            .accessibilityIdentifier("menubar.loaded.unload-\(item.name)")
        }
    }

    @MainActor
    private func refresh() async {
        items = await MLXService.shared.cachedRuntimeSummaries().sorted {
            $0.isCurrent != $1.isCurrent ? $0.isCurrent : $0.name < $1.name
        }
    }

    @MainActor
    private func unload(_ item: ModelRuntime.ModelCacheSummary) async {
        guard unloadingNames.insert(item.name).inserted else { return }
        _ = await MLXService.shared.unloadRuntimeModel(named: item.name)
        unloadingNames.remove(item.name)
        await refresh()
    }
}

// MARK: - Shared pieces

/// A section title with its count and a trailing action.
struct MenuBarSectionHeader<Trailing: View>: View {
    @Environment(\.theme) private var theme
    /// Catalog key.
    let title: String
    let badge: Int
    var prominence: CountBadge.Prominence = .neutral
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(spacing: theme.space.s6) {
            Text(LocalizedStringKey(title), bundle: .module)
                .font(SettingsFont.sectionTitle)
                .foregroundColor(theme.text.primary)
            if badge > 0 {
                CountBadge(badge, prominence: prominence)
            }
            Spacer(minLength: theme.space.s8)
            trailing()
        }
    }
}

/// One physical pixel between the popover's zones.
struct MenuBarRule: View {
    @Environment(\.theme) private var theme

    var body: some View {
        Rectangle()
            .fill(theme.border.subtle)
            .frame(height: theme.hairline)
    }
}

extension AttentionItem {
    /// "Osaurus · i need a website": who asked and in which chat, by name
    /// only; `ApprovalPresentation.whoLine` has the addresses.
    @MainActor var menuBarSource: String {
        var parts: [String] = []
        let requester = requester.map { ParticipantFormatter.compact($0) }
        let agent = agent.map { ParticipantFormatter.compact($0) }
        switch (requester, agent) {
        case (let r?, let a?): parts.append("\(r) → \(a)")
        case (let r?, nil): parts.append(r)
        case (nil, let a?): parts.append(a)
        case (nil, nil): break
        }
        if let chat = menuBarChatTitle { parts.append(chat) }
        return parts.isEmpty ? kind.displayName : parts.joined(separator: " · ")
    }

    @MainActor private var menuBarChatTitle: String? {
        guard let sessionId else { return nil }
        let title =
            ChatSessionsManager.shared.session(for: sessionId)?.title
            ?? ChatWindowManager.shared.session(forSessionId: sessionId)?.title
        guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty,
            title != "New Chat"
        else { return nil }
        return title
    }

    var menuBarAge: String {
        createdAt.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}
