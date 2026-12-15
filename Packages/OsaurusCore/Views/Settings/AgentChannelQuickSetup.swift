//
//  AgentChannelQuickSetup.swift
//  osaurus
//
//  The first-time path for channels where nothing has to be picked up front:
//  Connect, Say hi (the first message waits here to be allowed), Who answers
//  (pick or create an agent, then a live check that it replied). More options
//  in the sheet footer opens the full sections instead.
//

import SwiftUI

// MARK: - Say hi

struct AgentChannelQuickSayHiStep: View {
    @Environment(\.theme) private var theme

    let kind: AgentChannelKind
    let connectionId: String
    /// "@my_bot" when the provider reports the bot's handle.
    var botHandle: String?
    let allowed: AgentChannelPendingContact?
    let onAllowed: (AgentChannelPendingContact) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            Text(instructions)
                .font(SettingsFont.caption)
                .foregroundColor(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let allowed {
                SettingsCallout(
                    icon: "checkmark.circle.fill",
                    title: L("\(AgentChannelPendingApprovalList.who(allowed)) can reach the bot"),
                    message: L("Their chat can also get replies. Next, choose who answers."),
                    tone: .success
                )
            } else {
                AgentChannelPendingApprovalList(
                    connectionId: connectionId,
                    allowsSending: true,
                    showsWaiting: true,
                    onAllowed: onAllowed
                )
            }
        }
        .settingsLandingAnchor("agentChannels.quickSetup.sayHi")
    }

    private var instructions: String {
        switch kind {
        case .slack:
            return L(
                "In Slack, open a direct message with the app, or invite it to a channel, and send any message. It shows up here so you can allow it. Nothing reaches an agent before you do."
            )
        default:
            if let botHandle, !botHandle.isEmpty {
                return L(
                    "In Telegram, search for \(botHandle) and send it any message. It shows up here so you can allow it. Nothing reaches an agent before you do."
                )
            }
            return L(
                "In Telegram, open your bot and send it any message. It shows up here so you can allow it. Nothing reaches an agent before you do."
            )
        }
    }
}

// MARK: - Who answers

struct AgentChannelQuickWhoAnswersStep: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var agentManager = AgentManager.shared

    let kind: AgentChannelKind
    let connectionId: String
    let connectionName: String
    /// The chat allowed in Say hi; the new rule answers only there.
    let conversationId: String?

    @State private var agentId = ""
    @State private var newAgentName = ""
    @State private var creatingAgent = false
    @State private var check: CheckState = .idle

    enum CheckState: Equatable {
        case idle
        case waiting
        case passed(String)
        case failed(String)
    }

    private var agents: [Agent] { agentManager.agents.filter { !$0.isBuiltIn } }

    private var existingRule: OsaurusEvent? {
        EventManager.shared.events(kind: kind, connectionId: connectionId).first { event in
            guard event.isEnabled, event.reply.replies(for: event.action.kind) else { return false }
            guard case .channelMessage(let source) = event.source else { return false }
            return source.roomIds.isEmpty || conversationId.map(source.roomIds.contains) == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.space.s16) {
            if let rule = existingRule {
                SettingsCallout(
                    icon: "person.crop.circle.badge.checkmark",
                    title: L("\(rule.name) answers"),
                    message: L("Send the bot another message to check that a reply comes back."),
                    tone: .success
                )
                liveCheck
            } else {
                Text("Choose the agent that answers. You can give it instructions later in Agents.", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                agentPicker
            }
        }
        .settingsLandingAnchor("agentChannels.quickSetup.whoAnswers")
        .onAppear {
            if agents.isEmpty { creatingAgent = true }
            if agentId.isEmpty, let first = agents.first { agentId = first.id.uuidString }
        }
    }

    @ViewBuilder
    private var agentPicker: some View {
        if creatingAgent {
            HStack(spacing: theme.space.s8) {
                SettingsTextField(placeholder: L("Agent name, such as Assistant"), text: $newAgentName)
                Button(L("Create Agent"), action: createAgent)
                    .assignedSettingsButtonStyle(.secondary, size: .compact)
                    .disabled(newAgentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            HStack(spacing: theme.space.s8) {
                Picker("", selection: $agentId) {
                    ForEach(agents, id: \.id) { agent in
                        Text(agent.name).tag(agent.id.uuidString)
                    }
                }
                .assignedPickerPopupPresentation()
                .labelsHidden()
                Button {
                    creatingAgent = true
                } label: {
                    Label(L("New Agent…"), systemImage: "plus")
                }
                .buttonStyle(.plain)
                .textStyle(.footnote, weight: 500)
                .foregroundColor(theme.text.link)
            }
        }
        Button(L("Answer with This Agent"), action: addRule)
            .assignedSettingsButtonStyle(.primary, size: .compact)
            .disabled(selectedAgent == nil)
    }

    private var selectedAgent: Agent? {
        agents.first { $0.id.uuidString == agentId }
    }

    @ViewBuilder
    private var liveCheck: some View {
        switch check {
        case .idle:
            Button(L("Check for a Reply"), action: startCheck)
                .assignedSettingsButtonStyle(.secondary, size: .compact)
        case .waiting:
            HStack(spacing: theme.space.s8) {
                SettingsSpinner(size: .mini)
                Text("Waiting for your message and the agent's reply…", bundle: .module)
                    .font(SettingsFont.caption)
                    .foregroundColor(theme.text.secondary)
            }
        case .passed(let text):
            SettingsCallout(icon: "checkmark.seal.fill", title: L("It works"), message: text, tone: .success)
        case .failed(let text):
            VStack(alignment: .leading, spacing: theme.space.s8) {
                SettingsCallout(
                    icon: "exclamationmark.triangle.fill", title: L("No reply yet"), message: text, tone: .warning)
                Button(L("Check Again"), action: startCheck)
                    .assignedSettingsButtonStyle(.secondary, size: .compact)
            }
        }
    }

    private func createAgent() {
        let name = newAgentName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let agent = agentManager.create(name: name)
        agentId = agent.id.uuidString
        newAgentName = ""
        creatingAgent = false
    }

    private func addRule() {
        guard let agent = selectedAgent else { return }
        let event = ChannelAgentRoster.newRule(
            kind: kind, connectionId: connectionId, connectionName: connectionName,
            target: .agent(.local(agent.id)), targetName: agent.name,
            roomIds: conversationId.map { [$0] } ?? [],
            roomName: ChannelRoomChoices.labeler(connectionId: connectionId),
            existingNames: EventManager.shared.events.map(\.name))
        _ = EventManager.shared.create(event, telemetryOrigin: "user")
        startCheck()
    }

    private func startCheck() {
        check = .waiting
        let start = Date()
        Task {
            let outcome = await AgentChannelInboundVerifier.waitForTerminalEvent(
                connectionId: connectionId,
                since: start,
                timeout: 120,
                autoReplyEnabled: true,
                onActivity: {}
            )
            check = Self.checkState(for: outcome)
        }
    }

    static func checkState(for outcome: AgentChannelInboundVerificationOutcome) -> CheckState {
        guard let event = outcome.event else {
            return .failed(L("No message arrived in two minutes. Send the bot a message, then press Check Again."))
        }
        switch event.stage {
        case .replySent, .agentReplied:
            return .passed(L("The agent answered. People you allow can now talk to it here."))
        default:
            let guidance =
                AgentChannelInboundActivityPresentation.guidance(stage: event.stage, reason: event.reason)
                ?? AgentChannelInboundActivityPresentation.label(for: event.stage)
            return .failed(guidance)
        }
    }
}
