//
//  BrowserSettingsView.swift
//  OsaurusCore — Native Browser Use
//
//  Capabilities → Browser Use, laid out like Computer Use: a switch per
//  custom agent (the Default agent browses through its built-in Browser
//  worker), the session catalog — one row per agent profile with its
//  live/saved state, last page, observed sign-in badges, and open/close/reset
//  controls — then how it works and stays in your control. Reset is
//  destructive (wipes the WebKit profile) and always confirms first.
//

import SwiftUI

struct BrowserSettingsView: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var agentManager = AgentManager.shared
    @ObservedObject private var managementState = ManagementStateManager.shared

    private var theme: ThemeProtocol { themeManager.currentTheme }

    /// Session catalog snapshot. The catalog is a plain file store (not
    /// observable), so the view snapshots it on appear and re-snapshots after
    /// every action and on the refresh button.
    @State private var records: [BrowserSessionRecord] = []

    /// Pending destructive confirmations.
    @State private var agentPendingReset: BrowserSessionRecord?
    @State private var showResetAllConfirm = false

    @State private var maxStepsPerRun = BrowserConfigurationStore.load().maxStepsPerRun

    var body: some View {
        SettingsPage {
            headerView
        } content: {
            CapabilityAgentToggles(
                flag: .browserUse,
                subtitle: L(
                    "Turn Browser Use on for each custom agent that should browse. The Default agent hands browsing to its built-in Browser worker."
                ),
                emptyHint: L("Create an agent in the Agents tab, then turn Browser Use on for it here.")
            )
            .settingsLandingAnchor("browser.enable")
            sessionsCard
                .settingsLandingAnchor("browser.sessions")
            runsCard
            howItWorksCard
        }
        .environment(\.theme, themeManager.currentTheme)
        .onAppear { refreshRecords() }
        .alert(
            Text("Reset this browser session?", bundle: .module),
            isPresented: Binding(
                get: { agentPendingReset != nil },
                set: { if !$0 { agentPendingReset = nil } }
            ),
            presenting: agentPendingReset
        ) { record in
            Button(role: .destructive) {
                let agentId = record.agentId
                agentPendingReset = nil
                Task {
                    await BrowserSessionManager.shared.resetSession(for: agentId)
                    refreshRecords()
                }
            } label: {
                Text("Reset Session", bundle: .module)
            }
            Button(role: .cancel) {
                agentPendingReset = nil
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: { record in
            Text(
                "This permanently deletes \(agentDisplayName(for: record.agentId))'s browsing data — cookies, sign-ins, and history. The agent starts over with a fresh profile.",
                bundle: .module
            )
        }
        .alert(
            Text("Reset all browser sessions?", bundle: .module),
            isPresented: $showResetAllConfirm
        ) {
            Button(role: .destructive) {
                showResetAllConfirm = false
                Task {
                    await BrowserSessionManager.shared.resetAllSessions()
                    refreshRecords()
                }
            } label: {
                Text("Reset All", bundle: .module)
            }
            Button(role: .cancel) {
                showResetAllConfirm = false
            } label: {
                Text("Cancel", bundle: .module)
            }
        } message: {
            Text(
                "This permanently deletes every agent's browsing data — all cookies, sign-ins, and history.",
                bundle: .module
            )
        }
    }

    private func refreshRecords() {
        records = BrowserSessionCatalog.allRecords()
    }

    // MARK: - Header

    private var headerView: some View {
        SettingsPageHeader(
            title: "Browser Use",
            subtitle: "Let agents browse the web in their own persistent sessions",
            onRefresh: { refreshRecords() },
            refreshHelp: "Refresh session list"
        )
    }

    // MARK: - Sessions

    private var sessionsCard: some View {
        SettingsSection(
            title: "Sessions",
            subtitle: L(
                "One browser profile per agent. Open shows that agent's browser: read-only while the agent is using it, otherwise you can browse as the agent from its last page."
            ),
            footer: records.isEmpty
                ? nil
                : L("Sign-in badges show what Osaurus has actually observed, never guessed from cookies.")
        ) {
            if !records.isEmpty {
                Button {
                    showResetAllConfirm = true
                } label: {
                    Label(L("Reset All"), systemImage: "trash")
                }
                .assignedSettingsButtonStyle(.destructive, size: .compact)
                .localizedHelp("Reset every agent's browser session (deletes all browsing data)")
            }
        } content: {
            if records.isEmpty {
                SettingsEmptyState(
                    inline: "globe",
                    title: "No sessions yet",
                    hint: "A session appears here the first time an agent uses the browser."
                )
            } else {
                ForEach(records) { record in
                    sessionRow(record)
                }
            }
        }
    }

    private func sessionRow(_ record: BrowserSessionRecord) -> some View {
        let agent = agentManager.agent(for: record.agentId)
        let name = agentDisplayName(for: record.agentId)
        return VStack(alignment: .leading, spacing: theme.space.s8) {
            SettingsRow(
                title: name,
                badge: record.isActive ? L("Active") : nil,
                verbatimTitle: true,
                leading: {
                    AgentPickerAvatar(
                        name: name,
                        art: agent.map { .agent(mascotId: $0.avatar, customImageURL: $0.customAvatarURL) }
                            ?? .symbol("person.crop.circle")
                    )
                },
                description: {
                    Text(verbatim: sessionSubtitle(record))
                        .lineLimit(1)
                },
                trailing: { sessionActions(record) }
            )

            if !record.services.isEmpty {
                serviceBadges(record)
            }
        }
    }

    @ViewBuilder
    private func sessionActions(_ record: BrowserSessionRecord) -> some View {
        HStack(spacing: theme.space.s6) {
            Button {
                BrowserSessionManager.shared.openSessionWindow(for: record.agentId)
                refreshRecords()
            } label: {
                Label(L("Open"), systemImage: "macwindow")
            }
            .assignedSettingsButtonStyle(.secondary, size: .compact)
            .localizedHelp("Show this agent's browser. Read-only while the agent is using it.")

            SettingsOverflowMenu(help: "More actions", size: .compact) {
                if record.isActive {
                    Button {
                        BrowserSessionManager.shared.closeSession(for: record.agentId)
                        refreshRecords()
                    } label: {
                        Label(L("Close Session"), systemImage: "xmark")
                    }
                }
                Button(role: .destructive) {
                    agentPendingReset = record
                } label: {
                    Label(L("Reset Session…"), systemImage: "trash")
                }
            }
        }
    }

    /// Observed per-service sign-in badges, most recently defined first.
    private func serviceBadges(_ record: BrowserSessionRecord) -> some View {
        // Wrapping flow isn't needed for the handful of hosts a session
        // typically touches; a simple wrapping HStack via LazyVGrid keeps it
        // dependency-free.
        let hosts = record.services.keys.sorted()
        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)],
            alignment: .leading,
            spacing: theme.space.s6
        ) {
            ForEach(hosts, id: \.self) { host in
                let status = record.services[host] ?? .unknown
                HStack(spacing: theme.space.s4) {
                    Image(systemName: authIcon(status))
                        .glyphSize(.tiny)
                        .foregroundColor(authColor(status))
                    Text(host)
                        .font(SettingsFont.chip)
                        .foregroundColor(theme.text.secondary)
                        .lineLimit(1)
                    Text(status.displayLabel)
                        .font(SettingsFont.chip)
                        .foregroundColor(authColor(status))
                }
                .padding(.horizontal, theme.space.s8)
                .padding(.vertical, theme.space.s4)
                .settingsChrome(.subtle, radius: theme.radius.small)
            }
        }
    }

    private func authIcon(_ status: BrowserAuthStatus) -> String {
        switch status {
        case .observedSignedIn: return "checkmark.seal.fill"
        case .signInRequired: return "lock.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private func authColor(_ status: BrowserAuthStatus) -> Color {
        switch status {
        case .observedSignedIn: return theme.status.success.foreground
        case .signInRequired: return theme.status.warning.foreground
        case .unknown: return theme.text.tertiary
        }
    }

    // MARK: - Runs

    private var runsCard: some View {
        SettingsSection(title: "Runs") {
            SettingsStepperRow(
                label: "Max Steps per Run",
                help:
                    "How many actions one Browser Use run may take before it stops and reports its progress. Agents can ask for fewer, never more.",
                value: Binding(
                    get: { maxStepsPerRun },
                    set: {
                        maxStepsPerRun = DelegatedStepLimit.clamp($0)
                        var config = BrowserConfigurationStore.load()
                        config.maxStepsPerRun = maxStepsPerRun
                        BrowserConfigurationStore.save(config)
                    }
                ),
                range: DelegatedStepLimit.range,
                step: 10,
                anchorId: "browser.maxSteps"
            )
        }
    }

    // MARK: - How it works

    private var howItWorksCard: some View {
        SettingsSection(title: "How It Works") {
            CapabilityExplainerRow(
                icon: "safari",
                title: "Browses for you",
                text: L(
                    "Opens pages, reads them, fills forms, and works through a goal step by step. Its card in chat shows the page and what it is doing."
                )
            )
            CapabilityExplainerRow(
                icon: "person.crop.rectangle",
                title: "Its own browser profile",
                text: L(
                    "Cookies and sign-ins persist between chats but are never shared with other agents or your regular browser."
                )
            )
            CapabilityExplainerRow(
                icon: "pip",
                title: "Watch or take over",
                text: L(
                    "Watch Live opens a small window with the live page. It stays open between runs until you close it. Take Over pauses the agent and gives you the page; Resume hands it back. Stop a run from its card in chat or from that window."
                )
            )
            CapabilityExplainerRow(
                icon: "key",
                title: "Your passwords stay yours",
                text: L(
                    "For sign-ins and CAPTCHAs the agent hands you the page — it never sees or asks for your passwords."
                )
            )
            SettingsNavigationRow(
                icon: ComputerUseTab.autonomy.icon,
                title: L("Approvals"),
                subtitle: L(
                    "Reading and ordinary navigation run on their own. Typing, submitting, buying, sending, deleting, and signing in follow your Autonomy level."
                )
            ) {
                managementState.computerUseSubTabRequest = ComputerUseTab.autonomy.rawValue
                managementState.selectedTab = .computerUse
            }
        }
    }

    // MARK: - Row copy helpers

    private func agentDisplayName(for agentId: UUID) -> String {
        BrowserSessionManager.agentName(for: agentId)
    }

    private func sessionSubtitle(_ record: BrowserSessionRecord) -> String {
        var parts: [String] = []
        if let title = record.lastTitle, !title.isEmpty {
            parts.append(title)
        }
        if let domain = record.lastDomain, !domain.isEmpty {
            parts.append(domain)
        }
        if let activity = record.lastActivity {
            parts.append(Self.relativeFormatter.localizedString(for: activity, relativeTo: Date()))
        }
        if parts.isEmpty { return L("Never used") }
        return parts.joined(separator: " · ")
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
}
