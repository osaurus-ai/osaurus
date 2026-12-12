//
//  SandboxEnvironmentsSection.swift
//  osaurus
//
//  Sandbox page → Agents & Environments: every agent environment on disk
//  (its own container in the pod while running), with its Linux user,
//  network, packages and size, and a per-agent Reset Environment.
//

import AppKit
import SwiftUI

struct SandboxEnvironmentEntry: Identifiable, Equatable {
    enum Kind: Equatable {
        case agent(UUID)
        case workflow
        /// Neither an agent's nor a workflow's, e.g. left by an older build.
        case unused
    }

    /// Linux name: the agent's lowercased UUID, or `wf-<template id>`.
    let name: String
    let kind: Kind
    /// Agent name; nil for a workflow or an agent that no longer exists.
    let displayName: String?
    let isRunning: Bool
    let allocatedBytes: Int64?
    let lastUsedAt: Date?

    var id: String { name }
    var linuxUser: String { "agent-\(name)" }

    /// Running containers first, then agents before workflows before unused
    /// environments, then most recently used.
    static func entries(
        environments: [(name: String, lastUsedAt: Date?)],
        runningMembers: Set<String>,
        agentNames: [UUID: String],
        allocatedBytes: (String) -> Int64?
    ) -> [SandboxEnvironmentEntry] {
        environments
            .filter { SandboxPodLayout.isAgentName($0.name) }
            .map { env in
                let id = UUID(uuidString: env.name)
                return SandboxEnvironmentEntry(
                    name: env.name,
                    kind: id.map(Kind.agent) ?? (env.name.hasPrefix("wf-") ? .workflow : .unused),
                    displayName: id.flatMap { agentNames[$0] },
                    isRunning: runningMembers.contains(env.name),
                    allocatedBytes: allocatedBytes(env.name),
                    lastUsedAt: env.lastUsedAt
                )
            }
            .sorted {
                if $0.isRunning != $1.isRunning { return $0.isRunning }
                if $0.kind.sortRank != $1.kind.sortRank { return $0.kind.sortRank < $1.kind.sortRank }
                return ($0.lastUsedAt ?? .distantPast) > ($1.lastUsedAt ?? .distantPast)
            }
    }
}

private extension SandboxEnvironmentEntry.Kind {
    var sortRank: Int {
        switch self {
        case .agent: return 0
        case .workflow: return 1
        case .unused: return 2
        }
    }
}

/// An agent's sandbox network as a pill: colored when commands can reach
/// the internet, plain when they can't. With a count it summarizes agents.
struct SandboxNetworkPill: View {
    enum Kind: CaseIterable, Hashable {
        case open, limited, off

        init(_ mode: SandboxEgressMode) {
            switch mode {
            case .open: self = .open
            case .allowlist: self = .limited
            case .none: self = .off
            }
        }
    }

    let kind: Kind
    var count: Int? = nil
    /// The allowlist size, for a single agent's limited pill.
    var domainCount: Int? = nil

    var body: some View {
        StatusChip(text, tone: tone, icon: icon, help: help)
    }

    private var text: String {
        if let count {
            switch kind {
            case .open: return L("\(count) open")
            case .limited: return L("\(count) limited")
            case .off: return L("\(count) off")
            }
        }
        switch kind {
        case .open: return L("Network on")
        case .limited:
            guard let domainCount else { return L("Some domains") }
            return domainCount == 1 ? L("1 domain") : L("\(domainCount) domains")
        case .off: return L("Network off")
        }
    }

    private var tone: StatusChip.Tone {
        switch kind {
        case .open: return .accent
        case .limited: return .info
        case .off: return .neutral
        }
    }

    private var icon: String {
        switch kind {
        case .open: return "network"
        case .limited: return "network.badge.shield.half.filled"
        case .off: return "network.slash"
        }
    }

    private var help: String {
        switch kind {
        case .open: return L("Commands can reach the internet.")
        case .limited: return L("Web traffic only to the allowed domains; other connections are blocked.")
        case .off: return L("Commands have no network.")
        }
    }

    static func forMode(_ mode: SandboxEgressMode) -> SandboxNetworkPill {
        if case .allowlist(let domains) = mode {
            return SandboxNetworkPill(kind: .limited, domainCount: domains.count)
        }
        return SandboxNetworkPill(kind: Kind(mode))
    }
}

struct SandboxEnvironmentsSection: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var sandboxState = SandboxManager.State.shared

    @State private var entries: [SandboxEnvironmentEntry] = []
    @State private var pendingReset: SandboxEnvironmentEntry?
    @State private var resettingName: String?

    var body: some View {
        SettingsSection(
            title: "Agents & Environments",
            subtitle: "Each agent gets its own Linux container and user. Its home folder is on this Mac; the rest of its environment, such as apk packages, lives in the sandbox.",
            anchorId: "sandbox.environments"
        ) {
            if entries.isEmpty {
                SettingsEmptyState(
                    inline: "person.2",
                    title: "No agent environments yet",
                    hint: "An agent gets one the first time it runs a command in the sandbox."
                )
            } else {
                ForEach(entries) { entry in
                    row(entry)
                }
            }
        }
        .task(id: sandboxState.status) { await reload() }
        .alert(
            Text(verbatim: resetTitle),
            isPresented: Binding(get: { pendingReset != nil }, set: { if !$0 { pendingReset = nil } })
        ) {
            Button(role: .cancel) {} label: { Text("Cancel", bundle: .module) }
            Button(role: .destructive) {
                if let entry = pendingReset { reset(entry) }
            } label: {
                Text("Reset Environment", bundle: .module)
            }
        } message: {
            Text(verbatim: resetMessage)
        }
    }

    /// Every row has the same trailing pair, a status chip and one menu,
    /// so the controls line up whatever kind of environment a row is.
    private func row(_ entry: SandboxEnvironmentEntry) -> some View {
        SettingsRow(
            title: title(for: entry),
            description: detail(for: entry),
            verbatimTitle: true,
            verbatimDescription: true
        ) {
            HStack(spacing: theme.space.s8) {
                if entry.kind != .unused {
                    SandboxNetworkPill.forMode(SandboxManager.egressMode(forMember: entry.name))
                }
                statusSlot(for: entry)
                SettingsOverflowMenu(help: "Environment actions", size: .compact) {
                    Button {
                        OsaurusPaths.revealInFinder(OsaurusPaths.containerAgentDir(entry.name))
                    } label: {
                        Label(L("Open in Finder"), systemImage: "folder")
                    }
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.linuxUser, forType: .string)
                    } label: {
                        Label(L("Copy Linux User"), systemImage: "doc.on.doc")
                    }
                    if case .agent = entry.kind {
                        Divider()
                        Button(role: .destructive) {
                            pendingReset = entry
                        } label: {
                            Label(L("Reset Environment…"), systemImage: "arrow.counterclockwise")
                        }
                        .disabled(resettingName != nil)
                    }
                }
            }
        }
        .help(Text(verbatim: entry.linuxUser))
    }

    /// The chip sits in a slot as wide as its widest state, so a row's
    /// menu doesn't move when its environment starts or stops.
    private func statusSlot(for entry: SandboxEnvironmentEntry) -> some View {
        ZStack(alignment: .trailing) {
            ForEach(Self.statusStates, id: \.self) { state in
                statusChip(state).hidden()
            }
            statusChip(status(of: entry))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: statusTitle(status(of: entry))))
    }

    private enum EnvironmentStatus: CaseIterable { case running, stopped, resetting }
    private static let statusStates = EnvironmentStatus.allCases

    private func status(of entry: SandboxEnvironmentEntry) -> EnvironmentStatus {
        if resettingName == entry.name { return .resetting }
        return entry.isRunning ? .running : .stopped
    }

    private func statusTitle(_ status: EnvironmentStatus) -> String {
        switch status {
        case .running: return L("Running")
        case .stopped: return L("Stopped")
        case .resetting: return L("Resetting…")
        }
    }

    private func statusChip(_ status: EnvironmentStatus) -> StatusChip {
        switch status {
        case .running: return StatusChip(statusTitle(status), tone: .success, showsDot: true)
        case .stopped: return StatusChip(statusTitle(status), tone: .neutral, showsDot: true)
        case .resetting: return StatusChip(statusTitle(status), tone: .info, showsDot: true, pulses: true)
        }
    }

    private func title(for entry: SandboxEnvironmentEntry) -> String {
        switch entry.kind {
        case .agent: return entry.displayName ?? L("Deleted agent")
        case .workflow: return L("Workflow environment")
        case .unused: return L("Unused environment")
        }
    }

    /// The Linux user is left to the row's tooltip and menu, and the network
    /// to its pill: both pushed the other facts off the line.
    private func detail(for entry: SandboxEnvironmentEntry) -> String {
        var parts: [String] = []
        if case .agent(let id) = entry.kind {
            let installed = SandboxPackageManifest.shared.installed(agentId: id)
            let count = installed.apk.count + installed.pip.count + installed.npm.count
            if count > 0 { parts.append(count == 1 ? L("1 package") : L("\(count) packages")) }
        }
        if let bytes = entry.allocatedBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        if let used = entry.lastUsedAt {
            parts.append(L("used \(used.formatted(.relative(presentation: .named)))"))
        }
        return parts.joined(separator: " · ")
    }

    private var resetTitle: String {
        guard let entry = pendingReset else { return "" }
        return L("Reset \(title(for: entry))'s environment?")
    }

    private var resetMessage: String {
        guard let entry = pendingReset else { return "" }
        let base = L(
            "Removes apk packages and anything else this agent changed outside its home folder. Its home folder stays, including its files, SOUL.md, and pip and npm packages."
        )
        guard entry.isRunning else { return base }
        return base + " " + L("The sandbox restarts once running commands finish.")
    }

    private func reset(_ entry: SandboxEnvironmentEntry) {
        pendingReset = nil
        resettingName = entry.name
        Task {
            do {
                try await SandboxManager.shared.resetAgentEnvironmentNow(agentName: entry.name)
                _ = ToastManager.shared.success(L("Reset \(title(for: entry))'s environment"))
            } catch {
                _ = ToastManager.shared.error(
                    L("Couldn't reset \(title(for: entry))'s environment"),
                    message: error.localizedDescription
                )
            }
            resettingName = nil
            await reload()
        }
    }

    private func reload() async {
        let members = await SandboxManager.shared.podMemberNames
        let running = sandboxState.status.isRunning ? Set(members) : []
        let agentNames = Dictionary(
            AgentManager.shared.agents.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        // Listing and sizing both hit the disk (sizing is a getattrlist per
        // clone that APFS answers by walking extents), so do all of it off
        // the main actor and hand back plain data.
        let (loaded, sizes) = await Task.detached(priority: .utility) {
            let environments = SandboxRootfsTemplateStore.listEnvironments().map {
                (name: $0.name, lastUsedAt: $0.stamp?.lastUsedAt)
            }
            var sizes: [String: Int64] = [:]
            for env in environments where SandboxPodLayout.isAgentName(env.name) {
                sizes[env.name] = SandboxRootfsTemplateStore.allocatedBytes(agentName: env.name)
            }
            return (environments, sizes)
        }.value
        entries = SandboxEnvironmentEntry.entries(
            environments: loaded,
            runningMembers: running,
            agentNames: agentNames,
            allocatedBytes: { sizes[$0] }
        )
    }
}
