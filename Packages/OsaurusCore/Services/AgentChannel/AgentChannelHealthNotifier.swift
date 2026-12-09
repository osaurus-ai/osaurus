//
//  AgentChannelHealthNotifier.swift
//  osaurus
//
//  A channel that stops receiving used to fail silently: the health state
//  was visible only inside its settings sheet. This observer waits out
//  short blips, then raises one attention item and one toast with Open
//  Channels, highlights the Channels tab, and withdraws all of it when the
//  transport recovers.
//

import Foundation

@MainActor
final class AgentChannelHealthNotifier {
    static let shared = AgentChannelHealthNotifier()

    /// A problem must last this long before anyone is told; reconnects
    /// after sleep or a network switch usually finish well within it.
    let settleDelay: TimeInterval
    private let currentState: @Sendable (String, String) async -> AgentChannelTransportHealthState?
    private let channelName: (AgentChannelTransportHealthState) -> String
    private let deliver: (_ title: String, _ body: String) -> UUID?
    private let withdraw: (UUID) -> Void
    private let setNeedsAttention: (Bool) -> Void

    private var observer: NSObjectProtocol?
    private var pendingChecks: [String: Task<Void, Never>] = [:]
    /// Attention item per failing transport; nil value when delivery made
    /// no item.
    private var raised: [String: UUID?] = [:]

    init(
        settleDelay: TimeInterval = 90,
        currentState: @escaping @Sendable (String, String) async -> AgentChannelTransportHealthState? = {
            await AgentChannelTransportHealthCenter.shared.state(connectionId: $0, transportId: $1)
        },
        channelName: @escaping (AgentChannelTransportHealthState) -> String = { state in
            ChannelAccounts.displayName(connectionId: state.connectionId) ?? state.provider.displayName
        },
        deliver: @escaping (_ title: String, _ body: String) -> UUID? = { title, body in
            _ = ToastManager.shared.action(
                title,
                message: body,
                action: .openSettings(tab: "channels"),
                buttonTitle: L("Open Channels"),
                timeout: 12
            )
            return AttentionCenter.shared.raise(
                AttentionItem(kind: .agentNotice, title: title, body: body, link: .management(.agentChannels))
            )
        },
        withdraw: @escaping (UUID) -> Void = { AttentionCenter.shared.retract(id: $0) },
        setNeedsAttention: @escaping (Bool) -> Void = { ManagementBadgeStore.shared.setChannelsNeedAttention($0) }
    ) {
        self.settleDelay = settleDelay
        self.currentState = currentState
        self.channelName = channelName
        self.deliver = deliver
        self.withdraw = withdraw
        self.setNeedsAttention = setNeedsAttention
    }

    /// Starts listening. Idempotent.
    func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .agentChannelTransportHealthChanged,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let state = notification.object as? AgentChannelTransportHealthState else { return }
            MainActor.assumeIsolated {
                self?.handle(state)
            }
        }
    }

    var failingTransportCount: Int { raised.count }

    static func needsAttention(_ state: AgentChannelTransportHealthState) -> Bool {
        switch state.status {
        case .degraded, .failed, .conflict:
            return true
        case .disabled, .idle, .healthy:
            return false
        }
    }

    func handle(_ state: AgentChannelTransportHealthState) {
        let key = Self.key(state)
        guard Self.needsAttention(state) else {
            pendingChecks.removeValue(forKey: key)?.cancel()
            if let entry = raised.removeValue(forKey: key) {
                if let id = entry { withdraw(id) }
                setNeedsAttention(!raised.isEmpty)
            }
            return
        }
        guard raised[key] == nil, pendingChecks[key] == nil else { return }
        let connectionId = state.connectionId
        let transportId = state.transportId
        let delay = settleDelay
        let currentState = currentState
        pendingChecks[key] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            let latest = await currentState(connectionId, transportId)
            self?.settle(key: key, latest: latest)
        }
    }

    private func settle(key: String, latest: AgentChannelTransportHealthState?) {
        pendingChecks[key] = nil
        guard let latest, Self.needsAttention(latest), raised[key] == nil else { return }
        let text = message(for: latest)
        raised[key] = deliver(text.title, text.body)
        setNeedsAttention(true)
    }

    /// The notice for a transport that stopped receiving, exposed for tests.
    func message(for state: AgentChannelTransportHealthState) -> (title: String, body: String) {
        (
            title: L("\(channelName(state)) stopped receiving messages"),
            body: AgentChannelStatusPresentation.transportSentence(for: state, now: Date())
        )
    }

    private static func key(_ state: AgentChannelTransportHealthState) -> String {
        "\(state.connectionId)\u{1F}\(state.transportId)"
    }
}
