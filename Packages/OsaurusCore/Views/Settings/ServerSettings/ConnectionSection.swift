//
//  ConnectionSection.swift
//  osaurus
//
//  Listening port + who can connect + CORS + served-model alias. Edits
//  `runtimeSettings.network` and projects port/host/CORS back into
//  `ServerConfiguration` on save (handled by the parent's save path).
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct ConnectionSection: View {
    @Binding var draft: VMLXServerRuntimeSettings

    @State private var portText: String = ""
    @State private var corsText: String = ""
    @State private var initialized: Bool = false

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

            SettingsPickerRow(
                title: "Who Can Connect",
                description:
                    "This Mac Only listens on 127.0.0.1. Your Network listens on 0.0.0.0 so phones, iPads, and other devices on your network can connect; apps on this Mac then need an access key too, and the osaurus command asks you to allow it instead.",
                anchorId: "server.connection.expose",
                selection: Binding(
                    get: { exposed },
                    set: { draft.network.host = $0 ? "0.0.0.0" : "127.0.0.1" }
                ),
                options: [.init(false, "This Mac Only"), .init(true, "Your Network")]
            )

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
        .onChange(of: draft.network.port) { _, _ in syncPortFromDraft() }
        .onChange(of: draft.network.corsOrigins) { _, _ in syncCorsFromDraft() }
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
