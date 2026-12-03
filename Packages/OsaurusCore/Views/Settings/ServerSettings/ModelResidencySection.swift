//
//  ModelResidencySection.swift
//  osaurus
//
//  Osaurus-owned model memory policy (eviction + idle residency) for
//  the Server → Settings tab. Persisted to `server.json`.
//

import SwiftUI

struct ModelResidencySection: View {
    @Binding var draft: ServerConfiguration
    @Environment(\.theme) private var theme
    @State private var replacedPolicy = ServerConfigurationStore.residencyDefaultChangedNotice()

    var body: some View {
        ServerSettingsCard(
            section: .modelMemory,
            status: .hostOwned,
            blurb:
                "When to unload a loaded model from RAM, and whether to load it while you type.",
            spacing: theme.space.s16
        ) {
            if let replacedPolicy {
                SettingsCallout(
                    icon: "memorychip",
                    title: "Models Now Stay Loaded",
                    message:
                        "Models stay loaded while you use them and unload for a reason, such as closing the chat or low memory. Your previous setting is shown below.",
                    tone: .info,
                    quote: replacedPolicy.displayName
                ) {
                    HStack(spacing: theme.space.s8) {
                        SettingsButton(.secondary, "Restore Previous Setting", size: .compact) {
                            draft.modelIdleResidencyPolicy = replacedPolicy
                            dismissNotice()
                        }
                        SettingsButton(.tertiary, "OK", size: .compact) { dismissNotice() }
                    }
                }
                .accessibilityIdentifier("server.residency.defaultChangedNotice")
            }

            SettingsFieldRow(label: "Eviction Policy") {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    AssignedBaseSegmentedPicker(
                        selection: $draft.modelEvictionPolicy,
                        options: ModelEvictionPolicy.allCases.map { .init($0, $0.displayName, verbatim: true) }
                    )
                    .fixedSize()
                    .accessibilityLabel(Text("Eviction Policy", bundle: .module))

                    Text(draft.modelEvictionPolicy.description)
                        .font(SettingsFont.rowDescription)
                        .foregroundColor(theme.text.tertiary)
                }
            }

            SettingsPickerRow(
                title: "Unload Model",
                description: draft.modelIdleResidencyPolicy.description,
                style: .menu,
                selection: $draft.modelIdleResidencyPolicy,
                options: unloadOptions
            )
            .accessibilityIdentifier("server.residency.unloadAfter")

            if draft.modelIdleResidencyPolicy == .automatic {
                SettingsPickerRow(
                    title: "Idle Limit",
                    description:
                        "Unloads a chat model that has had no request for this long, including time your Mac was asleep.",
                    anchorId: "server.residency.idleLimit",
                    style: .menu,
                    selection: $draft.modelAutomaticIdleLimitSeconds,
                    options: idleLimitOptions
                )
                .accessibilityIdentifier("server.residency.idleLimit")
            }

            SettingsToggle(
                title: "Load Model While Typing",
                description:
                    "Starts loading the selected local model when you start typing, so the reply doesn't wait for it. Only when no other model is loaded and memory isn't low.",
                isOn: $draft.loadModelWhileTyping
            )
            .accessibilityIdentifier("server.residency.loadWhileTyping")
            .settingsLandingAnchor("server.residency.loadWhileTyping")
        }
        .accessibilityIdentifier("server.residency")
        .settingsLandingAnchor("server.residency")
    }

    private var unloadOptions: [SettingsPickerRow<ModelIdleResidencyPolicy>.Option] {
        var policies = ModelIdleResidencyPolicy.presets
        // Keep an existing custom timeout representable.
        if !policies.contains(draft.modelIdleResidencyPolicy) {
            policies.append(draft.modelIdleResidencyPolicy)
        }
        return policies.map { .init($0, $0.displayName, verbatim: true) }
    }

    private var idleLimitOptions: [SettingsPickerRow<Int?>.Option] {
        var limits = ServerConfiguration.automaticIdleLimitPresets
        if !limits.contains(draft.modelAutomaticIdleLimitSeconds) {
            limits.append(draft.modelAutomaticIdleLimitSeconds)
        }
        return limits.map { .init($0, ServerConfiguration.automaticIdleLimitDisplayName($0), verbatim: true) }
    }

    private func dismissNotice() {
        ServerConfigurationStore.dismissResidencyDefaultChangedNotice()
        replacedPolicy = nil
    }
}
