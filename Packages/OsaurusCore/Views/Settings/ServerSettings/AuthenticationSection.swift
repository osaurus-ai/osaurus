//
//  AuthenticationSection.swift
//  osaurus
//
//  How local callers are let in, plus planned rate-limit / timeout /
//  log-level controls. Access keys themselves are managed in the Access
//  Keys section on the same page.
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
            SettingsCallout(
                icon: "terminal",
                title: "The osaurus Command Asks First",
                message:
                    "Apps and web pages on this Mac can use the models without a key, but everything else needs one. The osaurus command does not: the first time it needs more, Osaurus asks you to allow it. Revoke that under Command-Line Tool Access below.",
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
                        placeholder: "Unlimited",
                        help: "Per access key. Blocks excess requests with HTTP 429.",
                        value: $draft.network.rateLimitRequestsPerMinute
                    )

                    OptionalIntField(
                        label: "Request Timeout (seconds)",
                        placeholder: "Unlimited",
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

}
