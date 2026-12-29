//
//  MobilePairingService.swift
//  osaurus
//
//  The one iPhone still paired with this Mac by the retired 6-digit code
//  (docs/MOBILE_PROTOCOL.md §11). This Mac no longer pairs that way: Sync
//  is the only pairing it starts, and `/pair/*` answers 410. What is left
//  is the paired phone itself until it moves to Sync or is unpaired: its
//  key's lifetime, keep-awake, and the relay tunnels it reaches agents by.
//

import Combine
import Foundation

/// What a pairing handed the phone.
struct MobilePairPayload: Codable, Sendable, Equatable {
    struct AgentEntry: Codable, Sendable, Equatable {
        let id: String
        let name: String
        let address: String
        /// Relay base URL (§6.1) when "Reach From Anywhere" is on; nil = LAN only.
        var relayURL: String? = nil
    }

    /// Master-scoped `osk-v1` access key covering every agent on this Mac.
    let apiKey: String
    let keyExpiresAt: Int?
    let hostName: String
    let agents: [AgentEntry]
}

/// The one phone paired with this Mac.
struct PairedMobileDevice: Codable, Sendable, Equatable {
    let deviceId: String
    let name: String
    let keyId: UUID
    let pairedAt: Date
    let keyExpiresAt: Date?
    var isSimulator: Bool? = nil
}

// MARK: - Service

@MainActor
final class MobilePairingService: ObservableObject {
    static let shared = MobilePairingService()

    static let keepAwakeDefaultsKey = "mobileConnectKeepMacAwake"
    static let reachAnywhereDefaultsKey = "mobileConnectReachFromAnywhere"
    /// Agents whose relay tunnel THIS service turned on, so turning the
    /// feature off (or unpairing) never disables a tunnel the user enabled.
    private static let relayManagedAgentsKey = "mobileConnectRelayManagedAgents"
    private nonisolated static let pairedDeviceDefaultsKey = "mobileConnectPairedDevice"
    /// Label of every pairing key minted from now on; phone chats keep it as
    /// their caller name and it is the row label under Identity → Access Keys.
    nonisolated static let keyLabel = "Mobile"
    /// Label pairing keys carried before the tab was renamed from
    /// "Osaurus Connect" to "Mobile". Still recognised so existing pairings
    /// and their chats keep working, and so their old titles can be fixed.
    nonisolated static let legacyKeyLabel = "Osaurus Connect"
    /// Every label a pairing key has ever been minted with.
    nonisolated static let allKeyLabels: Set<String> = [keyLabel, legacyKeyLabel]

    @Published private(set) var pairedDevice: PairedMobileDevice?

    private var keepAwakeToken: NSObjectProtocol?
    private let defaults: UserDefaults
    private var agentsCancellable: AnyCancellable?
    /// Custom agents that had an address at the last `$agents` publish, so
    /// only agents that just got one count as new.
    private var addressedAgentIds: Set<UUID>
    private var deviceExpiryTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        addressedAgentIds = Self.addressedAgentIds(in: AgentManager.shared.agents)
        if let data = defaults.data(forKey: Self.pairedDeviceDefaultsKey) {
            pairedDevice = try? JSONDecoder().decode(PairedMobileDevice.self, from: data)
        } else if let adopted = adoptMultiPhonePairing() {
            pairedDevice = adopted
            if let data = try? JSONEncoder().encode(adopted) {
                defaults.set(data, forKey: Self.pairedDeviceDefaultsKey)
            }
            // The relay was turned off while no phone seemed paired.
            syncRelay()
        }
        refreshKeepAwake()
        // A key that lapsed while the app was closed ends the pairing now.
        scheduleDeviceExpiry()
        // Agents created while a phone is paired get the relay too. Their
        // address is assigned after creation, so this watches every publish.
        agentsCancellable = AgentManager.shared.$agents
            .dropFirst()
            .sink { [weak self] agents in
                Task { @MainActor in self?.relayNewlyAddressedAgents(agents) }
            }
    }

    /// An iPhone paired the old way, with a 6-digit code, is still paired.
    /// Read from any thread.
    nonisolated static func isLegacyPhonePaired(in defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: pairedDeviceDefaultsKey) != nil
    }

    /// Agents a paired phone can talk to: custom agents with a derived
    /// address. The built-in Default agent is never reachable remotely.
    static func remoteAgents(includeRelay: Bool = false) -> [MobilePairPayload.AgentEntry] {
        AgentManager.shared.agents.compactMap { agent in
            guard !agent.isBuiltIn, let address = agent.agentAddress, !address.isEmpty else { return nil }
            return .init(
                id: agent.id.uuidString,
                name: agent.name,
                address: address.lowercased(),
                relayURL: includeRelay ? RelayTunnelManager.publicURL(forAddress: address) : nil
            )
        }
    }

    /// Nonce of the paired phone's access key, which run rows carry as their
    /// caller identity — how a chat started on the phone is recognised.
    var pairedKeyNonce: String? {
        guard let device = pairedDevice else { return nil }
        return APIKeyManager.shared.listKeys().first { $0.id == device.keyId }?.nonce
    }

    // MARK: Paired device

    /// Whether `nonce` is the paired phone's access key.
    func isPairedKey(nonce: String) -> Bool {
        guard let device = pairedDevice,
            let info = APIKeyManager.shared.listKeys().first(where: { $0.id == device.keyId })
        else { return false }
        let lhs = Array(info.nonce.utf8)
        let rhs = Array(nonce.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in lhs.indices { diff |= lhs[index] ^ rhs[index] }
        return diff == 0
    }

    /// Builds from the short-lived multi-phone pairing (reverted in
    /// 5b29a6bd9) moved the paired phone into a list under this key and
    /// deleted `pairedDeviceDefaultsKey`, so a Mac that ran one saw no phone
    /// paired at all: the phone's key still worked, but its chats were no
    /// longer recognised (each reply a new chat, without the ones before),
    /// and the relay and keep-awake turned off. One phone per Mac again: the
    /// most recently paired iPhone is kept (a simulator only when there is
    /// nothing else), and the others' keys are revoked, as pairing a new
    /// phone always did.
    private static let multiPhoneDevicesDefaultsKey = "mobileConnectPairedDevices"
    private static let multiPhoneNamesDefaultsKey = "mobileConnectPhoneNames"

    /// The phone to keep from the multi-phone list, if there is one; the
    /// caller records it. Runs as the service is first made, on the main
    /// actor, so the others' keys are revoked off it: that reads and writes
    /// the Keychain.
    private func adoptMultiPhonePairing() -> PairedMobileDevice? {
        guard let data = defaults.data(forKey: Self.multiPhoneDevicesDefaultsKey) else { return nil }
        let devices = (try? JSONDecoder().decode([PairedMobileDevice].self, from: data)) ?? []
        let byRecency = devices.sorted { $0.pairedAt > $1.pairedAt }
        let kept = byRecency.first { $0.isSimulator != true } ?? byRecency.first
        let dropped = devices.filter { $0.keyId != kept?.keyId }
        defaults.removeObject(forKey: Self.multiPhoneDevicesDefaultsKey)
        defaults.removeObject(forKey: Self.multiPhoneNamesDefaultsKey)
        MobileConnectLog.write(
            "pairing: one phone per Mac again, kept \(kept?.name ?? "none") of \(devices.count); "
                + "unpaired \(dropped.isEmpty ? "none" : dropped.map(\.name).joined(separator: ", "))"
        )
        let droppedKeys = dropped.map(\.keyId)
        if !droppedKeys.isEmpty {
            Task.detached(priority: .utility) {
                for keyId in droppedKeys { APIKeyManager.shared.revoke(id: keyId) }
            }
        }
        return kept
    }

    /// `via` is the `phone_unpaired` token.
    func revokeDevice(via: String = "mac") {
        guard let device = pairedDevice else { return }
        APIKeyManager.shared.revoke(id: device.keyId)
        setPairedDevice(nil)
        if device.isSimulator != true { FeatureTelemetry.phoneUnpaired(via: via) }
    }

    /// The iPhone joined Sync (`MobileConnectMigration`), which revoked the
    /// pairing keys and cleared the pairing defaults: drop what this service
    /// still holds: the paired phone with its keep-awake.
    func retire() {
        guard pairedDevice != nil else { return }
        setPairedDevice(nil)
    }

    private func setPairedDevice(_ device: PairedMobileDevice?) {
        pairedDevice = device
        if let device, let data = try? JSONEncoder().encode(device) {
            defaults.set(data, forKey: Self.pairedDeviceDefaultsKey)
        } else {
            defaults.removeObject(forKey: Self.pairedDeviceDefaultsKey)
        }
        refreshKeepAwake()
        syncRelay()
        scheduleDeviceExpiry()
    }

    /// The phone's key lasts 90 days (docs/MOBILE_PROTOCOL.md §11.4); after
    /// that the phone can no longer reach this Mac, so it stops counting as
    /// paired, as if unpaired: the keep-awake assertion and the relay
    /// tunnels this service turned on go with it. Continuous clock, so time
    /// the Mac spends asleep counts.
    private func scheduleDeviceExpiry() {
        deviceExpiryTask?.cancel()
        deviceExpiryTask = nil
        guard let device = pairedDevice, let expiresAt = device.keyExpiresAt else { return }
        let remaining = expiresAt.timeIntervalSinceNow
        guard remaining > 0 else {
            revokeDevice()
            return
        }
        deviceExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(remaining), clock: .continuous)
            guard !Task.isCancelled, let self, self.pairedDevice?.keyId == device.keyId else { return }
            self.revokeDevice()
        }
    }

    // MARK: Keep awake

    static func isKeepAwakeEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: keepAwakeDefaultsKey) as? Bool ?? true
    }

    /// Hold an idle-system-sleep assertion while a phone is paired and the
    /// preference is on, so the Mac stays reachable. Display sleep, lid
    /// close, and explicit Sleep are never overridden.
    func refreshKeepAwake() {
        let shouldHold = pairedDevice != nil && Self.isKeepAwakeEnabled(in: defaults)
        if shouldHold, keepAwakeToken == nil {
            keepAwakeToken = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "Osaurus Mobile: keep this Mac reachable from your iPhone"
            )
        } else if !shouldHold, let token = keepAwakeToken {
            ProcessInfo.processInfo.endActivity(token)
            keepAwakeToken = nil
        }
    }
}

// MARK: - Reach From Anywhere (relay)

extension MobilePairingService {
    static func isReachAnywhereEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: reachAnywhereDefaultsKey) as? Bool ?? true
    }

    /// Agent ids whose tunnel this service enabled (see `relayManagedAgentsKey`).
    var relayManagedAgentIds: Set<UUID> {
        Set((defaults.stringArray(forKey: Self.relayManagedAgentsKey) ?? []).compactMap { UUID(uuidString: $0) })
    }

    /// Turns the relay tunnel on for every remote agent not kept off on
    /// purpose while a phone is paired and "Remote Access for This iPhone" is
    /// on; otherwise turns off exactly the tunnels this service turned on.
    ///
    /// Runs only on one-off events: a pairing change, the toggle in
    /// `OsaurusConnectView`, or adopting a migrated pairing. Agent edits go
    /// through `relayNewlyAddressedAgents`, which never touches an agent
    /// that already had an address, so a tunnel someone turned off stays off.
    func syncRelay() {
        let relay = RelayTunnelManager.shared
        var managed = relayManagedAgentIds
        let shouldReach = pairedDevice != nil && Self.isReachAnywhereEnabled(in: defaults)

        if shouldReach {
            let remoteIds = Set(Self.remoteAgents().compactMap { UUID(uuidString: $0.id) })
            for agentId in remoteIds where !relay.isTunnelEnabled(for: agentId) && !relay.isTunnelKeptOff(for: agentId) {
                relay.setTunnelEnabled(true, for: agentId)
                managed.insert(agentId)
            }
            // Forget agents that were deleted.
            managed.formIntersection(remoteIds)
        } else {
            for agentId in managed where relay.isTunnelEnabled(for: agentId) {
                relay.setTunnelEnabled(false, for: agentId)
            }
            managed.removeAll()
        }
        defaults.set(managed.map(\.uuidString).sorted(), forKey: Self.relayManagedAgentsKey)
    }

    /// Turns the relay on for agents that just got an address while a phone
    /// is paired and "Remote Access for This iPhone" is on, unless they were
    /// kept off on purpose (`RelayTunnelManager.keepTunnelOff`).
    func relayNewlyAddressedAgents(_ agents: [Agent]) {
        let addressed = Self.addressedAgentIds(in: agents)
        let fresh = addressed.subtracting(addressedAgentIds)
        addressedAgentIds = addressed
        guard !fresh.isEmpty, pairedDevice != nil, Self.isReachAnywhereEnabled(in: defaults) else { return }
        let relay = RelayTunnelManager.shared
        var managed = relayManagedAgentIds
        for agentId in fresh.sorted(by: { $0.uuidString < $1.uuidString })
        where !relay.isTunnelEnabled(for: agentId) && !relay.isTunnelKeptOff(for: agentId) {
            relay.setTunnelEnabled(true, for: agentId)
            managed.insert(agentId)
        }
        defaults.set(managed.map(\.uuidString).sorted(), forKey: Self.relayManagedAgentsKey)
    }

    private static func addressedAgentIds(in agents: [Agent]) -> Set<UUID> {
        Set(agents.compactMap { agent in
            guard !agent.isBuiltIn, let address = agent.agentAddress, !address.isEmpty else { return nil }
            return agent.id
        })
    }
}
