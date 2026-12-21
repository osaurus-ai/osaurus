//
//  AuthenticationSection.swift
//  osaurus
//
//  API key callout, how local callers are let in, plus planned rate-limit /
//  timeout / log-level controls. Access keys are managed in the Overview tab and stored in
//  the macOS Keychain; this section is read-mostly for the daily user.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct AuthenticationSection: View {
    @Binding var draft: VMLXServerRuntimeSettings
    @Environment(\.theme) private var theme

    var body: some View {
        ServerSettingsCard(
            section: .authentication,
            status: .hostOwned,
            blurb: "Who can call your API and how aggressively."
        ) {
            accessKeyCallout

            SettingsCallout(
                icon: "terminal",
                title: "The osaurus Command Asks First",
                message:
                    "Apps and web pages on this Mac can use the models without a key, but everything else needs one. The osaurus command does not: the first time it needs more, Osaurus asks you to allow it. Revoke that in Server → Overview → Command-Line Tool Access.",
                tone: .info
            )

            SettingsFieldRow(label: "Planned Controls") {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    ServerSettingsPlannedBanner(
                        blurb:
                            "Saved today; the request pipeline will start enforcing these in a follow-up."
                    )

                    OptionalIntField(
                        label: "Rate Limit (requests / minute)",
                        placeholder: "Empty = unlimited",
                        help: "Per access key. Blocks excess requests with HTTP 429.",
                        value: $draft.network.rateLimitRequestsPerMinute
                    )

                    OptionalIntField(
                        label: "Request Timeout (seconds)",
                        placeholder: "Empty = unlimited",
                        help: "Drop requests that stall longer than this.",
                        value: $draft.network.timeoutSeconds
                    )

                    SettingsRow(
                        title: "Log Level",
                        description: "Verbosity of the server-side request log."
                    ) {
                        SettingsMenuPicker(selection: $draft.network.logLevel) {
                            ForEach(VMLXServerLogLevel.allCases, id: \.self) { level in
                                Text(level.rawValue.capitalized).tag(level)
                            }
                        }
                    }
                }
            }
        }
    }

    private var accessKeyCallout: some View {
        HStack(alignment: .top, spacing: theme.space.s10) {
            Image(systemName: "key.horizontal")
                .glyphSize(.medium, weight: .semibold)
                .foregroundColor(theme.text.link)
                .padding(.top, theme.space.s2)
            SettingsRowText(compact: true) {
                Text("API access keys", bundle: .module)
            } description: {
                Text(
                    "Manage keys in the Server → Overview tab. They are stored in the macOS Keychain and never leave this device.",
                    bundle: .module
                )
                .foregroundColor(theme.text.secondary)
            }
            Spacer(minLength: 0)
            ServerSettingsStatusBadge(status: .hostOwned)
        }
        .padding(theme.space.s12)
        .settingsChrome(.inset)
    }
}
