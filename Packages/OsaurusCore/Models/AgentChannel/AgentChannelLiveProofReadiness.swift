//
//  AgentChannelLiveProofReadiness.swift
//  osaurus
//
//  Release-proof readiness classification for native Agent Channels.
//

import Foundation

enum AgentChannelLiveProofStatus: String, Equatable, Sendable {
    case ready
    case blocked
}

struct AgentChannelLiveProofReadinessReport: Equatable, Sendable {
    let kind: AgentChannelKind
    let status: AgentChannelLiveProofStatus
    /// Release-proof wording, for diagnostics and the proof harness.
    let blockers: [String]
    /// The same gaps in plain words, naming the on-screen controls. Shown in
    /// the setup sheets.
    let steps: [String]
    let manualProof: [String]
    let notes: [String]

    init(
        kind: AgentChannelKind, status: AgentChannelLiveProofStatus, blockers: [String], steps: [String],
        manualProof: [String], notes: [String]
    ) {
        self.kind = kind
        self.status = status
        self.blockers = blockers
        var seen = Set<String>()
        self.steps = steps.filter { seen.insert($0).inserted }
        self.manualProof = manualProof
        self.notes = notes
    }

    var isReadyForLiveProof: Bool {
        status == .ready
    }
}

enum AgentChannelFeedbackSource: Equatable, Sendable {
    case nativeAgentChannel(AgentChannelKind)
    case legacyTelegramPlugin
    case unknown
}

struct AgentChannelFeedbackRouting: Equatable, Sendable {
    let source: AgentChannelFeedbackSource
    let appliesToNativeChannels: Bool
    let guidance: String
}

enum AgentChannelLiveProofReadiness {
    static func telegram(_ diagnostics: TelegramConnectionDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = diagnostics.notes
        let readableChatIds = nonEmptyEntries(diagnostics.readableChatIds)
        let writableChatIds = nonEmptyEntries(diagnostics.writableChatIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if !diagnostics.tokenSaved {
            blockers.append("Save a Telegram bot token.")
            steps.append(L("Paste the bot token in Connect, then press Connect."))
        }
        if diagnostics.bot == nil {
            blockers.append("Run Test Connection until Telegram accepts the bot token.")
            steps.append(L("Telegram has not accepted the bot token yet. Check it in Connect, then press Test Connection."))
        }
        if !diagnostics.receiveStorageEnabled {
            blockers.append("Enable Store Incoming Messages for receive proof.")
            steps.append(L("Turn on Store Incoming Messages in Receiving."))
        }
        if !diagnostics.longPollingEnabled {
            blockers.append("Enable Long Polling for local desktop receive proof.")
            steps.append(L("Turn on Receive Messages in Receiving."))
        }
        if diagnostics.webhook?.registered == true {
            blockers.append("Remove the registered Telegram webhook before long polling.")
            steps.append(L("This bot already sends its messages to another service. Disconnect that service (or delete its webhook), then press Test Connection."))
        }
        if diagnostics.bot != nil && diagnostics.longPollingEnabled && diagnostics.webhook == nil {
            blockers.append("Verify no Telegram webhook is registered before long polling proof.")
            steps.append(L("Press Test Connection so Osaurus can check that the bot is free to receive."))
        }
        if let probeError = diagnostics.webhook?.probeError {
            blockers.append("Verify Telegram webhook state before long polling proof: \(probeError)")
            steps.append(L("Press Test Connection so Osaurus can check that the bot is free to receive."))
        }
        if readableChatIds.isEmpty {
            blockers.append("Add at least one readable Telegram chat id.")
            steps.append(L("Choose at least one chat in Receiving."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one authorized Telegram sender id.")
            steps.append(L("Choose at least one person who can reach the bot in Receiving."))
        }
        if diagnostics.writeEnabled && writableChatIds.isEmpty {
            blockers.append("Add at least one writable Telegram chat id or turn writes off.")
            steps.append(L("Tick Write on a chat in Sending, or turn off Allow Sending on Telegram."))
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)

        if diagnostics.writeEnabled {
            manualProof.append("Send one confirmed message to a write-allowlisted Telegram chat.")
        } else {
            notes.append("Telegram writes are off; live proof can cover receive/read-only behavior.")
        }
        manualProof.append("Send one inbound Telegram message from an authorized sender.")
        manualProof.append("Confirm an unauthorized sender in the same group is ignored.")
        manualProof.append("Restart Osaurus and confirm the Telegram inbox and configuration persist.")

        return AgentChannelLiveProofReadinessReport(
            kind: .telegram,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func slack(_ diagnostics: SlackConnectionDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = []
        let readableChannelIds = nonEmptyEntries(diagnostics.readableChannelIds)
        let writableChannelIds = nonEmptyEntries(diagnostics.writableChannelIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if !diagnostics.botTokenSaved {
            blockers.append("Save a Slack bot token.")
            steps.append(L("Paste the Bot Token in Connect."))
        }
        if !diagnostics.signingSecretSaved {
            notes.append("Signed Slack HTTP event proof is unavailable until a signing secret is saved.")
        }
        if !diagnostics.appTokenSaved {
            blockers.append("Save a Slack Socket Mode app token for local desktop receive proof.")
            steps.append(L("Paste the App-Level Token in Connect so Osaurus can receive messages."))
        }
        if diagnostics.identity == nil {
            blockers.append("Run Test Connection until Slack accepts the bot token.")
            steps.append(L("Slack has not accepted the Bot Token yet. Check it in Connect, then press Test Connection."))
        }
        if diagnostics.configuredTeams.isEmpty {
            blockers.append("Add the Slack workspace/team id to the configured team allowlist.")
            steps.append(L("Press Test Connection so Osaurus can find your workspace."))
        } else {
            let rejectedTeams = diagnostics.configuredTeams.filter { $0.status != "accessible" }
            for team in rejectedTeams {
                blockers.append("Allowlisted Slack team \(team.id) is not usable: \(team.reason ?? team.status).")
                steps.append(L("Osaurus can't use the workspace \(team.id). Install the app in that workspace again, then press Test Connection."))
            }
        }
        if readableChannelIds.isEmpty {
            blockers.append("Add at least one readable Slack channel id.")
            steps.append(L("Choose at least one conversation in Receiving."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one authorized Slack sender id.")
            steps.append(L("Choose at least one person who can reach the bot in Receiving."))
        }
        if diagnostics.writeEnabled && writableChannelIds.isEmpty {
            blockers.append("Add at least one writable Slack channel id or turn writes off.")
            steps.append(L("Tick Write on a conversation in Sending, or turn off Allow Sending on Slack."))
        }
        if diagnostics.allowBroadcastMentions {
            notes.append("Broadcast mentions are enabled; release proof should confirm this is intentional.")
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)
        notes.append(contentsOf: diagnostics.warnings)

        if diagnostics.writeEnabled {
            manualProof.append("Send one confirmed message to a write-allowlisted Slack channel.")
        } else {
            notes.append("Slack writes are off; live proof can cover receive/read-only behavior.")
        }
        manualProof.append("Receive one Slack message through Socket Mode from an authorized sender.")
        manualProof.append("Confirm an unauthorized sender in the same channel is ignored.")
        manualProof.append("Restart Osaurus and confirm Slack transport health and configuration persist.")

        return AgentChannelLiveProofReadinessReport(
            kind: .slack,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func discord(_ diagnostics: DiscordConnectionDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = []
        let readableChannelIds = nonEmptyEntries(diagnostics.readableChannelIds)
        let writableChannelIds = nonEmptyEntries(diagnostics.writableChannelIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if !diagnostics.tokenSaved {
            blockers.append("Save a Discord bot token.")
            steps.append(L("Paste the bot token in Connect, then press Connect."))
        }
        if diagnostics.bot == nil {
            blockers.append("Run Test Connection until Discord accepts the bot token.")
            steps.append(L("Discord has not accepted the bot token yet. Check it in Connect, then press Test Connection."))
        }
        if readableChannelIds.isEmpty {
            blockers.append("Mark at least one Discord channel as readable.")
            steps.append(L("Choose at least one channel in Receiving."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one authorized Discord sender.")
            steps.append(L("Choose at least one person who can reach the bot in Receiving."))
        }
        if diagnostics.writeEnabled && writableChannelIds.isEmpty {
            blockers.append("Mark at least one Discord channel as writable or turn writes off.")
            steps.append(L("Tick Write on a channel in Sending, or turn off Allow Sending on Discord."))
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)
        notes.append(contentsOf: diagnostics.warnings)

        if diagnostics.writeEnabled {
            manualProof.append("Send one confirmed message to a write-allowlisted Discord channel.")
        } else {
            notes.append("Discord writes are off; live proof can cover receive/read-only behavior.")
        }
        manualProof.append("Receive one Discord message through polling from an authorized sender.")
        manualProof.append("Confirm an unauthorized sender in the same channel is ignored.")
        manualProof.append("Restart Osaurus and confirm Discord transport health and configuration persist.")

        return AgentChannelLiveProofReadinessReport(
            kind: .discord,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func imessage(_ diagnostics: IMessageConnectionDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = diagnostics.notes
        let readableChatIds = nonEmptyEntries(diagnostics.readableChatIds)
        let writableChatIds = nonEmptyEntries(diagnostics.writableChatIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if !diagnostics.helperVerified {
            blockers.append(
                "Install and verify the imsg helper — bundled or downloaded from iMessage settings (state: \(diagnostics.helperState))."
            )
            steps.append(L("Install the Messages helper in Connect."))
        }
        if !diagnostics.fullDiskAccess {
            blockers.append("Grant Full Disk Access so Osaurus can read the Messages database.")
            steps.append(L("Give Osaurus Full Disk Access under macOS permissions in Connect."))
        }
        // imsg exposes no sign-in probe; only a future helper release could
        // report a definite signed-out state.
        if diagnostics.messagesSignedIn == false {
            blockers.append("Sign in to Messages.app with an iMessage account on this Mac.")
            steps.append(L("Sign in to the Messages app on this Mac."))
        } else if diagnostics.messagesSignedIn == nil {
            manualProof.append(
                "Confirm Messages.app is signed in with an Apple Account on this Mac (Osaurus cannot probe this)."
            )
        }
        if !diagnostics.receiveStorageEnabled {
            blockers.append("Enable Store Incoming Messages for receive proof.")
            steps.append(L("Turn on Store Incoming Messages in Receiving."))
        }
        if !diagnostics.receivePollingEnabled {
            blockers.append("Enable iMessage receive polling for local desktop receive proof.")
            steps.append(L("Turn on Receive Messages in Receiving."))
        }
        if readableChatIds.isEmpty {
            blockers.append("Add at least one readable iMessage chat.")
            steps.append(L("Choose at least one chat in Receiving."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one authorized iMessage sender.")
            steps.append(L("Choose at least one person who can reach agents in Receiving."))
        }
        if diagnostics.writeEnabled {
            if writableChatIds.isEmpty {
                blockers.append("Add at least one writable iMessage chat or turn writes off.")
                steps.append(L("Tick Write on a chat in Sending, or turn off Allow Sending on iMessage."))
            }
            if !diagnostics.automationMessages {
                blockers.append("Grant Messages Automation so Osaurus can send through Messages.app.")
                steps.append(L("Allow Osaurus to control Messages under macOS permissions in Connect."))
            }
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)

        if diagnostics.writeEnabled {
            manualProof.append("Send one confirmed message to a write-allowlisted iMessage chat.")
        } else {
            notes.append("iMessage writes are off; live proof can cover receive/read-only behavior.")
        }
        manualProof.append("Receive one inbound iMessage from an authorized sender.")
        manualProof.append("Confirm an unauthorized sender in the same chat is ignored.")
        manualProof.append("Restart Osaurus and confirm the iMessage cursor, inbox, and configuration persist.")
        if diagnostics.advancedActionsEnabled {
            if diagnostics.bridgeAvailable {
                manualProof.append(
                    "Exercise each enabled advanced action (edit, unsend, tapback, typing, attachments) against a write-allowlisted chat."
                )
                manualProof.append(
                    "Restart Messages.app and confirm the bridge re-injects before calling advanced actions again."
                )
            } else {
                notes.append(
                    "Advanced actions are enabled but the private-API bridge is not active; advanced live proof is blocked until the operator disables SIP and Library Validation on a dedicated Mac."
                )
            }
        }

        return AgentChannelLiveProofReadinessReport(
            kind: .imessage,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func whatsApp(_ diagnostics: WhatsAppConnectionDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = diagnostics.notes
        let readableChatIds = nonEmptyEntries(diagnostics.readableChatIds)
        let writableChatIds = nonEmptyEntries(diagnostics.writableChatIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if !diagnostics.helperVerified {
            blockers.append(
                "Build and install the osaurus-wa helper — `make wa-helper` or a verified download (state: \(diagnostics.helperState))."
            )
            steps.append(L("Install the WhatsApp bridge helper in Connect."))
        }
        if !diagnostics.linked {
            blockers.append("Link a WhatsApp account by scanning the QR code in WhatsApp settings.")
            steps.append(L("Link your WhatsApp account in Connect by scanning the QR code."))
        }
        if !diagnostics.receiveEnabled {
            blockers.append("Enable WhatsApp receive for local desktop receive proof.")
            steps.append(L("Turn on Receive Messages in Receiving."))
        }
        if readableChatIds.isEmpty {
            blockers.append("Add at least one readable WhatsApp chat.")
            steps.append(L("Choose at least one chat in Receiving."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one authorized WhatsApp sender (E.164 phone number).")
            steps.append(L("Choose at least one person who can reach agents in Receiving."))
        }
        if diagnostics.writeEnabled && writableChatIds.isEmpty {
            blockers.append("Add at least one writable WhatsApp chat or turn writes off.")
            steps.append(L("Tick Write on a chat in Sending, or turn off Allow Sending on WhatsApp."))
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)

        if diagnostics.writeEnabled {
            manualProof.append("Send one confirmed message to a write-allowlisted WhatsApp chat.")
        } else {
            notes.append("WhatsApp writes are off; live proof can cover receive/read-only behavior.")
        }
        manualProof.append("Receive one inbound WhatsApp message from an authorized sender.")
        manualProof.append("Confirm an unauthorized sender in the same chat is ignored.")
        manualProof.append(
            "Restart Osaurus and confirm the WhatsApp link, inbox, and configuration persist."
        )
        notes.append(
            "WhatsApp uses the unofficial Web multi-device protocol; the account can be logged out remotely, so re-link readiness is part of live proof."
        )

        return AgentChannelLiveProofReadinessReport(
            kind: .whatsapp,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func email(_ diagnostics: EmailChannelDiagnostics) -> AgentChannelLiveProofReadinessReport {
        var blockers: [String] = []
        var steps: [String] = []
        var manualProof: [String] = []
        var notes: [String] = diagnostics.notes
        let rooms = nonEmptyEntries(diagnostics.readableRoomIds)
        let senderAllowlist = nonEmptyEntries(diagnostics.senderAllowlist)

        if diagnostics.accountCount == 0 {
            blockers.append("Add a mail account (Mail app or IMAP) in Email settings.")
            steps.append(L("Choose a mail account in Connect."))
        }
        if !diagnostics.receiveEnabled {
            blockers.append("Turn on Receive Mail for local desktop receive proof.")
            steps.append(L("Turn on Receive Mail in Receiving."))
        }
        if rooms.isEmpty {
            blockers.append("Watch at least one mailbox.")
            steps.append(L("Watch at least one mailbox."))
        }
        if senderAllowlist.isEmpty {
            blockers.append("Add at least one allowed sender address or @domain.")
            steps.append(L("Add at least one allowed sender address or @domain in Receiving."))
        }
        if diagnostics.usesMailApp {
            if diagnostics.mailRunning == false {
                blockers.append("Open the Mail app; checks wait while it is closed.")
                steps.append(L("Open the Mail app; Osaurus checks mail only while it is open."))
            }
            if diagnostics.automationDenied {
                blockers.append(
                    "Allow Osaurus to control Mail in System Settings → Privacy & Security → Automation.")
                steps.append(L("Allow Osaurus to control Mail in System Settings → Privacy & Security → Automation."))
            }
        }
        if diagnostics.writeEnabled {
            for account in diagnostics.accountsWithoutSending {
                blockers.append("Add an SMTP server to \(account) or turn sending off.")
                steps.append(L("Add an outgoing (SMTP) server to \(account), or turn off Allow Sending Email."))
            }
        }
        appendDiagnosticFailures(diagnostics.failures, to: &blockers, steps: &steps)

        if diagnostics.writeEnabled {
            manualProof.append("Receive one email from an allowed sender and confirm the reply arrives in the same thread.")
        } else {
            notes.append("Email sending is off; live proof can cover receive and drafts only.")
        }
        manualProof.append("Confirm mail from a sender that is not allowed is recorded as denied, not answered.")
        manualProof.append("Restart Osaurus and confirm no message is answered twice and the position is kept.")

        return AgentChannelLiveProofReadinessReport(
            kind: .email,
            status: blockers.isEmpty ? .ready : .blocked,
            blockers: blockers,
            steps: steps,
            manualProof: manualProof,
            notes: notes
        )
    }

    static func routeFeedback(source: AgentChannelFeedbackSource) -> AgentChannelFeedbackRouting {
        switch source {
        case .nativeAgentChannel(let kind):
            return AgentChannelFeedbackRouting(
                source: source,
                appliesToNativeChannels: true,
                guidance: "Investigate the native \(providerName(kind)) Agent Channel path."
            )
        case .legacyTelegramPlugin:
            return AgentChannelFeedbackRouting(
                source: source,
                appliesToNativeChannels: false,
                guidance: "Investigate the legacy Telegram plugin separately. Do not claim the native Telegram Agent Channel fixed this path until the plugin is tested or a migration is complete."
            )
        case .unknown:
            return AgentChannelFeedbackRouting(
                source: source,
                appliesToNativeChannels: false,
                guidance: "Clarify whether the report came from native Agent Channels or a legacy plugin before assigning it to the channel implementation."
            )
        }
    }

    private static func providerName(_ kind: AgentChannelKind) -> String {
        switch kind {
        case .discord:
            return "Discord"
        case .slack:
            return "Slack"
        case .telegram:
            return "Telegram"
        case .imessage:
            return "iMessage"
        case .whatsapp:
            return "WhatsApp"
        case .email:
            return "Email"
        case .n8n:
            return "n8n"
        case .customHTTP:
            return "Custom HTTP"
        }
    }

    private static func nonEmptyEntries(_ values: [String]) -> [String] {
        values.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func appendDiagnosticFailures(
        _ failures: [String], to blockers: inout [String], steps: inout [String]
    ) {
        for failure in failures where !failure.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blockers.append(failure)
            steps.append(failure)
        }
    }
}
