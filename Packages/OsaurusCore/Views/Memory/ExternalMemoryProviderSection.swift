//
//  ExternalMemoryProviderSection.swift
//  osaurus
//
//  Memory → Settings → External Memory Provider: one local MCP server that
//  adds its own recall to the built-in memory (inside the same Memory
//  Budget) and optionally receives the user's exchanges.
//

import SwiftUI

struct ExternalMemoryProviderSection: View {
    @Binding var config: MemoryConfiguration
    @ObservedObject private var mcpManager = MCPProviderManager.shared
    @ObservedObject private var managementState = ManagementStateManager.shared
    @Environment(\.theme) private var theme

    @State private var health: MemoryProviderHealth?
    @State private var status = ExternalMemoryStatus()
    @State private var tempTimeout: String = ""

    private var external: ExternalMemoryProviderConfiguration { config.externalProvider }

    /// Servers that keep memory on this Mac: stdio subprocesses and
    /// loopback HTTP. Remote servers are not offered.
    private var localServers: [MCPProvider] {
        mcpManager.configuration.providers.filter { (try? MCPMemoryProvider.requireLocal($0)) != nil }
    }

    var body: some View {
        SettingsSection(
            title: "External Memory Provider",
            caption:
                "Add recall from a local MCP memory server. Its results appear in their own section, inside the Memory Budget. One store is shared by every agent with memory on.",
            anchorId: "memory.settings.externalProvider"
        ) {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: theme.space.s12) {
                SettingsToggle(
                    title: "Use External Memory Provider",
                    description: "If the server is slow or fails, the turn continues with built-in memory",
                    isOn: binding(\.enabled)
                )

                if localServers.isEmpty {
                    SettingsCallout(
                        icon: "server.rack",
                        title: "No local MCP servers",
                        message:
                            "Add a memory server such as Basic Memory under Tools first. Only stdio servers and servers on localhost can be used."
                    ) {
                        SettingsButton(.secondary, "Open Tools", size: .compact) {
                            managementState.selectedTab = .tools
                        }
                    }
                } else {
                    SettingsPickerRow(
                        title: "Server",
                        description: "Local MCP servers only",
                        style: .menu,
                        selection: binding(\.mcpProviderId),
                        options: [.init(UUID?.none, "None")]
                            + localServers.map { .init(Optional($0.id), $0.name, verbatim: true) }
                    )
                }

                SettingsPickerRow(
                    title: "Preset",
                    description: "Fills in the tool names and arguments for a known server",
                    style: .menu,
                    selection: Binding(
                        get: { external.preset },
                        set: { preset in update { $0 = $0.applying(preset: preset) } }
                    ),
                    options: ExternalMemoryPreset.allCases.map { .init($0, $0.displayName, verbatim: true) }
                )

                SettingsToggle(
                    title: "Save Conversations to Provider",
                    description: "Send each of your exchanges to the server's store tool",
                    isOn: binding(\.recordTurns)
                )
                .disabled(external.storeTool.isEmpty)

                SettingsAdvancedDisclosure(title: "Tools") {
                    VStack(alignment: .leading, spacing: theme.space.s12) {
                        SettingsTextFieldRow(
                            label: "Recall Tool",
                            text: binding(\.recallTool),
                            placeholder: "search_notes",
                            monospaced: true
                        )
                        SettingsTextFieldRow(
                            label: "Recall Arguments",
                            text: binding(\.recallArguments),
                            placeholder: "{\"query\": \"{{query}}\"}",
                            help: "JSON object. {{query}} is replaced with the user's message",
                            monospaced: true
                        )
                        SettingsTextFieldRow(
                            label: "Store Tool",
                            text: binding(\.storeTool),
                            placeholder: "write_note",
                            help: "Leave empty to only read from the server",
                            monospaced: true
                        )
                        SettingsTextFieldRow(
                            label: "Store Arguments",
                            text: binding(\.storeArguments),
                            placeholder: "{\"content\": \"{{content}}\"}",
                            help: "JSON object. {{content}}, {{date}} and {{id}} are replaced",
                            monospaced: true
                        )
                        SettingsStepperRow(
                            label: "Recall Timeout",
                            help: "Milliseconds to wait for recall before continuing without it",
                            text: $tempTimeout,
                            range: 250 ... 10_000,
                            step: 250,
                            defaultValue: ExternalMemoryProviderConfiguration.defaultRecallTimeoutMs
                        )
                        .onChange(of: tempTimeout) { _, newValue in
                            guard let value = Int(newValue.trimmingCharacters(in: .whitespaces)) else { return }
                            let clamped = min(max(value, 250), 10_000)
                            guard clamped != external.recallTimeoutMs else { return }
                            update { $0.recallTimeoutMs = clamped }
                        }
                    }
                }

                if external.enabled {
                    statusRow
                }
            }
        }
        .onAppear {
            tempTimeout = String(external.recallTimeoutMs)
            refreshStatus()
        }
        .onChange(of: external) { _, _ in refreshStatus() }
        .onChange(of: mcpManager.providerStates.values.map(\.isConnected)) { _, _ in refreshStatus() }
    }

    @ViewBuilder
    private var statusRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
            Image(systemName: statusIcon)
                .foregroundColor(statusColor)
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text(verbatim: statusText)
                    .catalogTypography(.body, theme: theme, fallback: SettingsFont.rowDescription)
                    .foregroundColor(theme.text.secondary)
                if status.recalls + status.recallFailures + status.writes + status.writeFailures > 0 {
                    Text(
                        verbatim: String(
                            format: L(
                                "Since launch: %lld recalls, %lld failed; %lld saves, %lld failed; last recall %lld ms"
                            ),
                            Int64(status.recalls),
                            Int64(status.recallFailures),
                            Int64(status.writes),
                            Int64(status.writeFailures),
                            Int64(status.lastLatencyMs ?? 0)
                        )
                    )
                    .catalogTypography(.body, theme: theme, fallback: SettingsFont.rowDescription)
                    .foregroundColor(theme.text.tertiary)
                }
            }
            Spacer()
            SettingsButton(.tertiary, "Check", size: .compact) { refreshStatus() }
        }
    }

    private var statusText: String {
        if let error = status.lastError, health == .ready {
            return String(format: L("Ready. Last error: %@"), error)
        }
        switch health {
        case .ready: return L("Ready")
        case .degraded(let reason), .unavailable(let reason): return reason
        case nil: return L("Checking…")
        }
    }

    private var statusIcon: String {
        switch health {
        case .ready: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .unavailable: return "xmark.octagon.fill"
        case nil: return "circle.dotted"
        }
    }

    private var statusColor: Color {
        switch health {
        case .ready: return theme.status[.success].foreground
        case .degraded: return theme.status[.warning].foreground
        case .unavailable: return theme.status[.error].foreground
        case nil: return theme.text.tertiary
        }
    }

    private func binding<T>(_ keyPath: WritableKeyPath<ExternalMemoryProviderConfiguration, T>) -> Binding<T> {
        Binding(
            get: { config.externalProvider[keyPath: keyPath] },
            set: { value in update { $0[keyPath: keyPath] = value } }
        )
    }

    /// Applies `change` to the stored configuration, not to `config`: the
    /// menu pickers call their setters from their own hosting view, where
    /// reading `config` back returns the value from the last render.
    private func update(_ change: (inout ExternalMemoryProviderConfiguration) -> Void) {
        var next = MemoryConfigurationStore.load()
        change(&next.externalProvider)
        MemoryConfigurationStore.save(next)
        config = next
    }

    private func refreshStatus() {
        let current = external
        Task {
            let provider = MCPMemoryProvider(config: current, displayName: "")
            let result = current.enabled ? await provider.health() : nil
            let counters = await MemoryCoordinator.shared.externalStatus()
            await MainActor.run {
                health = result
                status = counters
            }
        }
    }
}
