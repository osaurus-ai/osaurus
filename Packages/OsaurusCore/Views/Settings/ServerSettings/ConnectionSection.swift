//
//  ConnectionSection.swift
//  osaurus
//
//  Listening port + LAN exposure + network adapter + CORS + served-model
//  alias. Edits `runtimeSettings.network` and projects port/host/CORS back
//  into `ServerConfiguration` on save (handled by the parent's save path).
//  The adapter choice lives on `ServerConfiguration` only.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct ConnectionSection: View {
    @Binding var draft: VMLXServerRuntimeSettings
    @Binding var legacy: ServerConfiguration
    @EnvironmentObject private var server: ServerController

    @State private var portText: String = ""
    @State private var corsText: String = ""
    @State private var initialized: Bool = false
    @State private var adapters: [NetworkAdapter] = []

    private var exposed: Bool { draft.network.host == "0.0.0.0" }

    var body: some View {
        ServerSettingsCard(
            section: .connection,
            status: .engineReady,
            blurb: "Where Osaurus listens for client requests. Changes restart the server."
        ) {
            SettingsStepperRow(
                label: "Listening Port",
                help: "Most clients default to 1337 (Osaurus) or 11434 (Ollama-compatible).",
                text: $portText,
                range: 1 ... 65535,
                step: 1,
                defaultValue: 1337
            )
            .onChange(of: portText) { _, _ in commitPort() }
            .settingsLandingAnchor("server.connection.port")

            SettingsToggle(
                title: "Expose to Network",
                description:
                    "Off binds to 127.0.0.1 (this Mac only). On binds to 0.0.0.0 so phones, iPads, and other devices on your network can connect. While on, apps on this Mac need an access key too; the osaurus command asks you to allow it instead.",
                anchorId: "server.connection.expose",
                isOn: Binding(
                    get: { exposed },
                    set: { draft.network.host = $0 ? "0.0.0.0" : "127.0.0.1" }
                )
            )

            if exposed {
                SettingsPickerRow(
                    title: "Network Adapter",
                    description:
                        "Which adapter's address Osaurus shows and shares, for example in the server URL and pairing codes. Automatic uses the first Wi-Fi or Ethernet adapter.",
                    anchorId: "server.connection.networkAdapter",
                    style: .menu,
                    selection: $legacy.networkInterface,
                    options: adapterOptions
                )
                .accessibilityIdentifier("server.connection.networkAdapter")

                SettingsToggle(
                    title: "Only Listen on This Adapter",
                    description:
                        "Off, other devices can reach Osaurus through any adapter. On, only through the chosen adapter; apps on this Mac still connect through 127.0.0.1. If the adapter disconnects, Osaurus serves this Mac only until it reconnects.",
                    anchorId: "server.connection.listenOnlyOnAdapter",
                    isOn: $legacy.bindToNetworkInterface
                )
                .disabled(legacy.networkInterface == nil)
                .accessibilityIdentifier("server.connection.listenOnlyOnAdapter")

                if let warning = server.networkAdapterWarning {
                    SettingsCallout(
                        icon: "network.slash",
                        title: "Adapter Not Connected",
                        message: warning,
                        verbatimMessage: true,
                        tone: .warning
                    )
                }
            }

            SettingsTextFieldRow(
                label: "Allowed Origins (CORS)",
                text: $corsText,
                placeholder: "* or https://app.example.com, https://other.example.com",
                help:
                    "Browser apps only. Loopback is always allowed. Use * to allow any origin; comma-separated otherwise.",
                monospaced: true
            )
            .onChange(of: corsText) { _, _ in commitCors() }


            OptionalStringField(
                label: "Served Model Name",
                placeholder: "Optional. Leave blank to advertise the model id directly.",
                help: "Alias the server reports to OpenAI / Ollama / Anthropic clients.",
                value: $draft.network.servedModelName
            )
        }
        .onAppear {
            guard !initialized else { return }
            initialized = true
            syncPortFromDraft()
            syncCorsFromDraft()
        }
        .task(id: server.localNetworkAddress) { await loadAdapters() }
        .onChange(of: exposed) { _, isExposed in
            if isExposed { Task { await loadAdapters() } }
        }
        .onChange(of: draft.network.port) { _, _ in syncPortFromDraft() }
        .onChange(of: draft.network.corsOrigins) { _, _ in syncCorsFromDraft() }
    }

    private var adapterOptions: [SettingsPickerRow<String?>.Option] {
        var options: [SettingsPickerRow<String?>.Option] = [.init(nil, L("Automatic"), verbatim: true)]
        options += adapters.map { .init($0.name, Self.label(for: $0), verbatim: true) }
        if let saved = legacy.networkInterface, !adapters.contains(where: { $0.name == saved }) {
            options.append(.init(saved, String(format: L("%@ (Not connected)"), saved), verbatim: true))
        }
        return options
    }

    static func label(for adapter: NetworkAdapter) -> String {
        adapter.displayName == adapter.name
            ? "\(adapter.name) – \(adapter.ipv4)"
            : "\(adapter.displayName) (\(adapter.name)) – \(adapter.ipv4)"
    }

    private func loadAdapters() async {
        let list = await Task.detached { NetworkInterfaces.list() }.value
        if adapters != list { adapters = list }
    }

    private func syncPortFromDraft() {
        let desired = draft.network.port.map(String.init) ?? "1337"
        if portText != desired { portText = desired }
    }

    private func syncCorsFromDraft() {
        let desired = draft.network.corsOrigins.joined(separator: ", ")
        if corsText != desired { corsText = desired }
    }

    private func commitPort() {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), (1 ..< 65536).contains(parsed) else { return }
        if draft.network.port != parsed { draft.network.port = parsed }
    }

    private func commitCors() {
        let parsed: [String] =
            corsText
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let normalized = parsed.isEmpty ? ["*"] : parsed
        if draft.network.corsOrigins != normalized { draft.network.corsOrigins = normalized }
    }
}
