//
//  AgentModeSection.swift
//  osaurus
//
//  Turns the Orchestrator's agent mode on, a beta that is off for everyone
//  until they turn it on here.
//

import Combine
import SwiftUI

struct AgentModeSection: View {
    @State private var isOn = false
    @State private var isBusy = false
    private let busyCheck = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        SettingsSection(title: "Mode") {
            SettingsToggle(
                title: "Agent Mode",
                description:
                    "The Orchestrator does the work itself in one continuous conversation. Each mode keeps its own conversations.",
                badge: L("Beta"),
                anchorId: "settings.orchestrator.agentMode",
                isOn: Binding(
                    get: { isOn },
                    set: {
                        AgentManager.shared.setOrchestratorMode($0 ? .agent : .router)
                        read()
                    })
            )
            // A reply under way was composed for the mode it started in.
            .disabled(isBusy)
            .help(isBusy ? Text("Available once every reply has finished.", bundle: .module) : Text(verbatim: ""))
        }
        .onAppear(perform: read)
        .onReceive(NotificationCenter.default.publisher(for: .appConfigurationChanged)) { _ in read() }
        .onReceive(busyCheck) { _ in read() }
    }

    private func read() {
        isOn = DefaultAgentConfigurationStore.load().orchestratorMode == .agent
        isBusy = CapabilityIndexIdleRebuilder.appIsWorking()
    }
}
