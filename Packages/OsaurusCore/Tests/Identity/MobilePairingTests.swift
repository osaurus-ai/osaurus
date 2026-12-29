//
//  MobilePairingTests.swift
//  OsaurusCoreTests
//
//  What is left of Osaurus Connect's legacy pairing: the stored phone,
//  its relay settings and its connect identity. The 6-digit code is gone.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct MobilePairingServiceTests {
    /// Keep-awake and relay are off so tests never hold power assertions or
    /// open real relay tunnels.
    private func makeService(defaults: UserDefaults? = nil) -> MobilePairingService {
        let defaults = defaults ?? UserDefaults(suiteName: "MobilePairingTests.\(UUID().uuidString)")!
        defaults.set(false, forKey: MobilePairingService.keepAwakeDefaultsKey)
        defaults.set(false, forKey: MobilePairingService.reachAnywhereDefaultsKey)
        return MobilePairingService(defaults: defaults)
    }

    /// A Mac that ran the reverted multi-phone pairing keeps its iPhone: the
    /// latest real one, over a simulator paired since, and the list is gone.
    @Test func multiPhoneListIsCarriedBackToOnePairedPhone() throws {
        let defaults = UserDefaults(suiteName: "MobilePairingTests.\(UUID().uuidString)")!
        func device(_ id: String, pairedAt: TimeInterval, simulator: Bool) -> PairedMobileDevice {
            PairedMobileDevice(
                deviceId: id,
                name: id,
                keyId: UUID(),
                pairedAt: Date(timeIntervalSince1970: pairedAt),
                keyExpiresAt: nil,
                isSimulator: simulator ? true : nil
            )
        }
        let devices = [
            device("old-iphone", pairedAt: 1_000, simulator: false),
            device("iphone", pairedAt: 2_000, simulator: false),
            device("simulator", pairedAt: 3_000, simulator: true),
        ]
        defaults.set(try JSONEncoder().encode(devices), forKey: "mobileConnectPairedDevices")
        defaults.set(["iphone": "iPhone"], forKey: "mobileConnectPhoneNames")

        let service = makeService(defaults: defaults)

        #expect(service.pairedDevice?.deviceId == "iphone")
        #expect(defaults.data(forKey: "mobileConnectPairedDevice") != nil)
        #expect(defaults.data(forKey: "mobileConnectPairedDevices") == nil)
        #expect(defaults.dictionary(forKey: "mobileConnectPhoneNames") == nil)
    }

    /// Chats started while several phones could pair are tagged with the
    /// phone's id, and are still the phone's chats.
    @Test func deviceTaggedPhoneChatKeysAreRecognised() {
        #expect(RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phone"))
        #expect(RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phone:device-1"))
        #expect(!RemoteSessionContinuation.isPhoneChatKey("osaurus-connect-phoney"))
        #expect(!RemoteSessionContinuation.isPhoneChatKey(nil))
    }

    @Test func pairedDeviceWithoutSimulatorFieldDecodes() throws {
        let json = #"{"deviceId":"d","name":"n","keyId":"6F9619FF-8B86-D011-B42D-00C04FC964FF","pairedAt":0}"#
        let device = try JSONDecoder().decode(PairedMobileDevice.self, from: Data(json.utf8))
        #expect(device.isSimulator == nil)
    }
}

@MainActor
struct MobileConnectRelayTests {
    @Test func relayURLFollowsTheDocumentedFormat() {
        #expect(
            RelayTunnelManager.publicURL(forAddress: "0xABCdef0000000000000000000000000000000001")
                == "https://0xabcdef0000000000000000000000000000000001.agent.osaurus.ai"
        )
    }

    @Test func reachFromAnywhereDefaultsOn() {
        let defaults = UserDefaults(suiteName: "MobileConnectRelayTests.\(UUID().uuidString)")!
        #expect(MobilePairingService.isReachAnywhereEnabled(in: defaults))
        defaults.set(false, forKey: MobilePairingService.reachAnywhereDefaultsKey)
        #expect(!MobilePairingService.isReachAnywhereEnabled(in: defaults))
    }

    @Test func agentEntryWithoutRelayURLDecodes() throws {
        let json = #"{"id":"a","name":"n","address":"0x1"}"#
        let entry = try JSONDecoder().decode(MobilePairPayload.AgentEntry.self, from: Data(json.utf8))
        #expect(entry.relayURL == nil)
    }
}

/// Suites that keep a paired `MobilePairingService` alive. Its agents
/// subscription turns the relay on for any agent that gets an address, so
/// two of them running at once enable each other's agents.
@Suite(.serialized)
@MainActor
enum PairedRelaySuites {}

/// Issue #3386: with a legacy phone pairing stored and "Remote Access for
/// This iPhone" on, every agent edit turned Remote Access back on for every
/// custom agent, including ones someone turned off. Agents that just got an
/// address still go onto the relay, so the phone reaches them off Wi-Fi.
extension PairedRelaySuites {
    @Suite(.serialized)
    @MainActor
    struct MobilePairingRelayExposureTests {
        private func pairedDevice() -> PairedMobileDevice {
            PairedMobileDevice(deviceId: "iphone", name: "iPhone", keyId: UUID(), pairedAt: Date(), keyExpiresAt: nil)
        }

        private func reachableDefaults() -> UserDefaults {
            let defaults = UserDefaults(suiteName: "MobilePairingRelayExposureTests.\(UUID().uuidString)")!
            defaults.set(false, forKey: MobilePairingService.keepAwakeDefaultsKey)
            defaults.set(true, forKey: MobilePairingService.reachAnywhereDefaultsKey)
            return defaults
        }

        private func randomAddress() -> String {
            "0x\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())00000000"
        }

        private func addRemoteAgent() -> Agent {
            let agent = Agent(
                name: "Relay Exposure Probe \(UUID().uuidString.prefix(6))",
                agentAddress: randomAddress()
            )
            AgentManager.shared.add(agent)
            return agent
        }

        private func pairedService(_ defaults: UserDefaults) throws -> MobilePairingService {
            defaults.set(try JSONEncoder().encode(pairedDevice()), forKey: "mobileConnectPairedDevice")
            return MobilePairingService(defaults: defaults)
        }

        /// Turns off every tunnel the service turned on, so later tests start clean.
        private func releaseRelay(_ service: MobilePairingService, _ defaults: UserDefaults) {
            defaults.set(false, forKey: MobilePairingService.reachAnywhereDefaultsKey)
            service.syncRelay()
        }

        private func cleanUp(_ agent: Agent) async {
            if RelayTunnelManager.shared.isTunnelEnabled(for: agent.id) {
                RelayTunnelManager.shared.setTunnelEnabled(false, for: agent.id)
            }
            _ = await AgentManager.shared.delete(id: agent.id)
        }

        /// Lets any `Task { @MainActor }` hop scheduled by an agents publish run.
        private func drainMainActor() async {
            for _ in 0 ..< 5 { await Task.yield() }
            try? await Task.sleep(for: .milliseconds(50))
        }

        @Test func agentCreatedWhilePairedGetsRemoteAccessOnceAddressed() async throws {
            try await SandboxTestLock.runWithStoragePaths {
                let defaults = reachableDefaults()
                let service = try pairedService(defaults)

                let agent = Agent(name: "Relay New Agent \(UUID().uuidString.prefix(6))")
                AgentManager.shared.add(agent)
                await drainMainActor()
                #expect(!RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))

                var addressed = try #require(AgentManager.shared.agent(for: agent.id))
                addressed.agentAddress = randomAddress()
                AgentManager.shared.update(addressed)
                await drainMainActor()

                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))
                #expect(service.relayManagedAgentIds.contains(agent.id))
                releaseRelay(service, defaults)
                #expect(!RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))
                await cleanUp(agent)
            }
        }

        @Test func turnedOffAgentStaysOffWhenAnotherAgentIsEdited() async throws {
            try await SandboxTestLock.runWithStoragePaths {
                let defaults = reachableDefaults()
                let service = try pairedService(defaults)
                let first = addRemoteAgent()
                let second = addRemoteAgent()
                await drainMainActor()
                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: first.id))
                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: second.id))

                RelayTunnelManager.shared.setTunnelEnabled(false, for: first.id)
                var edited = try #require(AgentManager.shared.agent(for: second.id))
                edited.description = "Edited while a phone is paired."
                AgentManager.shared.update(edited)
                await drainMainActor()

                #expect(!RelayTunnelManager.shared.isTunnelEnabled(for: first.id))
                #expect(!RelayConfigurationStore.load().isEnabled(for: first.id))
                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: second.id))
                releaseRelay(service, defaults)
                await cleanUp(first)
                await cleanUp(second)
            }
        }

        @Test func adoptingMultiPhonePairingTurnsOnRemoteAccess() async throws {
            try await SandboxTestLock.runWithStoragePaths {
                let agent = addRemoteAgent()
                let keptOff = addRemoteAgent()
                RelayTunnelManager.shared.keepTunnelOff(for: keptOff.id)
                let defaults = reachableDefaults()
                defaults.set(try JSONEncoder().encode([pairedDevice()]), forKey: "mobileConnectPairedDevices")

                let service = MobilePairingService(defaults: defaults)
                await drainMainActor()

                #expect(service.pairedDevice?.deviceId == "iphone")
                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))
                #expect(RelayConfigurationStore.load().isEnabled(for: agent.id))
                #expect(!RelayTunnelManager.shared.isTunnelEnabled(for: keptOff.id))
                releaseRelay(service, defaults)
                await cleanUp(agent)
                await cleanUp(keptOff)
            }
        }

        @Test func explicitToggleStillControlsRemoteAccess() async throws {
            try await SandboxTestLock.runWithStoragePaths {
                let agent = addRemoteAgent()
                let defaults = reachableDefaults()
                defaults.set(try JSONEncoder().encode(pairedDevice()), forKey: "mobileConnectPairedDevice")
                let service = MobilePairingService(defaults: defaults)

                service.syncRelay()
                #expect(RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))

                defaults.set(false, forKey: MobilePairingService.reachAnywhereDefaultsKey)
                service.syncRelay()
                #expect(!RelayTunnelManager.shared.isTunnelEnabled(for: agent.id))
                await cleanUp(agent)
            }
        }
    }
}

struct MobileConnectIdentityTests {
    private let master = Data(repeating: 0x42, count: 32)

    @Test func derivationIsDeterministicAndDeviceScoped() {
        let a = MobileConnectIdentity.derivePrivateKey(masterKey: master, deviceScope: "mac-1")
        #expect(a == MobileConnectIdentity.derivePrivateKey(masterKey: master, deviceScope: "mac-1"))
        #expect(a != MobileConnectIdentity.derivePrivateKey(masterKey: master, deviceScope: "mac-2"))
        #expect(a.count == 32)
    }

    @Test func neverCollidesWithAnAgentKey() {
        let connect = MobileConnectIdentity.derivePrivateKey(masterKey: master, deviceScope: "mac-1")
        for index in UInt32(0) ..< 64 {
            let scoped = AgentKeyPath.deviceScoped(index: index, deviceScope: "mac-1")
            #expect(connect != AgentKey.derive(masterKey: master, path: scoped))
            #expect(connect != AgentKey.derive(masterKey: master, path: .legacy(index: index)))
        }
    }

    @Test func derivesAValidAddress() throws {
        let key = MobileConnectIdentity.derivePrivateKey(masterKey: master, deviceScope: nil)
        let address = try deriveOsaurusId(from: key)
        #expect(address.count == 42 && address.hasPrefix("0x"))
    }
}
