//
//  ServerNetworkContractTests.swift
//  OsaurusCoreTests
//
//  What every listening mode has to keep: configurations saved before
//  adapters could be chosen behave exactly as they did, the CLI and the
//  relay tunnel (both dial 127.0.0.1) always reach the server, loopback
//  callers are trusted only while nothing else can connect, and the iPhone
//  pairing service is never advertised where the server does not listen.
//

import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import OsaurusCore

/// Deterministic generator so a failing random case reproduces.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private enum Fixtures {
    static let adapterSets: [[NetworkAdapter]] = [
        [],
        [NetworkAdapter(name: "en0", ipv4: "192.168.1.20", displayName: "Wi-Fi", kind: .wifi)],
        [
            NetworkAdapter(name: "en0", ipv4: "192.168.1.20", displayName: "Wi-Fi", kind: .wifi),
            NetworkAdapter(name: "en1", ipv4: "10.0.0.5", displayName: "Ethernet", kind: .ethernet),
            NetworkAdapter(name: "utun4", ipv4: "100.64.0.9", displayName: "VPN", kind: .vpn),
        ],
    ]

    /// Every Expose to Network / Network Adapter / Only Listen on This
    /// Adapter combination, including an adapter that is not present.
    static var configurations: [ServerConfiguration] {
        var result: [ServerConfiguration] = []
        for expose in [false, true] {
            for adapter in [nil, "en0", "en1", "utun4", "en9"] as [String?] {
                for only in [false, true] {
                    var config = ServerConfiguration.default
                    config.exposeToNetwork = expose
                    config.networkInterface = adapter
                    config.bindToNetworkInterface = only
                    result.append(config)
                }
            }
        }
        return result
    }

    static func eachCase(_ body: (ServerConfiguration, [NetworkAdapter], ServerController.ListeningPlan) -> Void) {
        for config in configurations {
            for adapters in adapterSets {
                body(config, adapters, ServerController.listeningPlan(for: config, adapters: adapters))
            }
        }
    }

    static func describe(_ config: ServerConfiguration, _ adapters: [NetworkAdapter]) -> String {
        "expose=\(config.exposeToNetwork) adapter=\(config.networkInterface ?? "automatic") only=\(config.bindToNetworkInterface) adapters=\(adapters.map(\.name))"
    }
}

// MARK: - Existing users

struct ServerNetworkLegacyParityTests {
    /// The rule Osaurus shipped before adapters could be chosen
    /// (`LocalNetworkAddress.primaryIPv4`): the first up, running,
    /// non-loopback IPv4 address on an `en*` adapter, else 127.0.0.1.
    private static func legacyPrimaryIPv4(_ raw: [NetworkInterfaces.RawAddress]) -> String {
        raw.first { $0.isUp && $0.isRunning && !$0.isLoopback && $0.name.hasPrefix("en") }?.ipv4 ?? "127.0.0.1"
    }

    @Test func automaticShowsTheSameAddressAsBefore() {
        let names = ["lo0", "en0", "en1", "en5", "utun3", "bridge0", "awdl0", "llw0", "ppp0", "ipsec0", "gif0", "anpi0"]
        var generator = SplitMix64(state: 0x05A0_2026)
        for _ in 0 ..< 500 {
            let raw = (0 ..< Int.random(in: 0 ... 7, using: &generator)).map { _ in
                let name = names.randomElement(using: &generator)!
                return NetworkInterfaces.RawAddress(
                    name: name,
                    ipv4: "10.\(Int.random(in: 0 ... 255, using: &generator)).\(Int.random(in: 0 ... 255, using: &generator)).1",
                    isUp: Int.random(in: 0 ..< 5, using: &generator) > 0,
                    isRunning: Int.random(in: 0 ..< 5, using: &generator) > 0,
                    isLoopback: name == "lo0"
                )
            }
            let adapters = NetworkInterfaces.adapters(from: raw, hardwarePorts: [:])
            #expect(NetworkInterfaces.primaryIPv4(preferred: nil, among: adapters) == Self.legacyPrimaryIPv4(raw), "\(raw)")
        }
    }

    @Test func configWithoutAdapterKeysListensWhereItDidBefore() throws {
        for expose in [false, true] {
            let saved = try JSONSerialization.data(withJSONObject: [
                "port": 1337, "exposeToNetwork": expose, "startAtLogin": false, "allowedOrigins": [String](),
            ])
            let config = try JSONDecoder().decode(ServerConfiguration.self, from: saved)
            #expect(config.networkInterface == nil)
            #expect(!config.bindToNetworkInterface)
            for adapters in Fixtures.adapterSets {
                let plan = ServerController.listeningPlan(for: config, adapters: adapters)
                #expect(plan.hosts == [expose ? "0.0.0.0" : "127.0.0.1"])
                #expect(plan.unavailableAdapter == nil)
                #expect(ServerController.serverConfig(for: plan, configuration: config).trustLoopback == !expose)
                #expect(ServerController.bonjourAdvertising(for: config, plan: plan) == .everyAdapter)
            }
        }
    }

    @Test func wrongTypedAdapterKeysFallBackWithoutLosingTheRest() throws {
        let saved = try JSONSerialization.data(withJSONObject: [
            "port": 1400, "exposeToNetwork": true, "networkInterface": 7, "bindToNetworkInterface": "yes",
        ])
        let config = try JSONDecoder().decode(ServerConfiguration.self, from: saved)
        #expect(config.port == 1400)
        #expect(config.exposeToNetwork)
        #expect(config.networkInterface == nil)
        #expect(!config.bindToNetworkInterface)
    }

    /// An older build, or the CLI's partial read, opening a file this build
    /// wrote: the new keys are ignored, the old ones read as before.
    @Test func olderReadersIgnoreTheAdapterKeys() throws {
        struct OlderServerConfiguration: Decodable {
            let port: Int
            let exposeToNetwork: Bool
        }
        var config = ServerConfiguration.default
        config.port = 1500
        config.exposeToNetwork = true
        config.networkInterface = "utun4"
        config.bindToNetworkInterface = true
        let older = try JSONDecoder().decode(OlderServerConfiguration.self, from: JSONEncoder().encode(config))
        #expect(older.port == 1500)
        #expect(older.exposeToNetwork)
    }
}

// MARK: - Every mode

struct ServerNetworkContractTests {
    /// `osaurus` CLI commands and the relay tunnel both dial 127.0.0.1.
    @Test func everyModeKeepsLoopbackForTheCLIAndTheRelay() {
        Fixtures.eachCase { config, adapters, plan in
            #expect(
                plan.hosts.contains("127.0.0.1") || plan.hosts.contains("0.0.0.0"),
                "\(Fixtures.describe(config, adapters))"
            )
        }
    }

    @Test func thisMacOnlyNeverListensBeyondLoopback() {
        Fixtures.eachCase { config, adapters, plan in
            guard !config.exposeToNetwork else { return }
            #expect(plan.hosts == ["127.0.0.1"], "\(Fixtures.describe(config, adapters))")
            #expect(plan.displayAddress == "127.0.0.1")
        }
    }

    @Test func onlyThisAdapterNeverListensOnAnotherAdapter() {
        Fixtures.eachCase { config, adapters, plan in
            guard config.restrictsToNetworkInterface else { return }
            let chosen = adapters.first { $0.name == config.networkInterface }?.ipv4
            let others = plan.hosts.filter { $0 != "127.0.0.1" }
            #expect(!plan.hosts.contains("0.0.0.0"), "\(Fixtures.describe(config, adapters))")
            #expect(others == (chosen.map { [$0] } ?? []), "\(Fixtures.describe(config, adapters))")
            #expect((plan.unavailableAdapter != nil) == (chosen == nil))
        }
    }

    @Test func loopbackIsTrustedOnlyWhileNothingElseCanConnect() {
        Fixtures.eachCase { config, adapters, plan in
            let server = ServerController.serverConfig(for: plan, configuration: config)
            #expect(server.trustLoopback == !config.exposeToNetwork, "\(Fixtures.describe(config, adapters))")
            #expect(server.hosts == plan.hosts)
            #expect(server.port == config.port)
        }
    }

    @Test func pairingServiceIsNeverAdvertisedWhereTheServerDoesNotListen() {
        Fixtures.eachCase { config, adapters, plan in
            guard config.exposeToNetwork else { return }
            let context = Fixtures.describe(config, adapters)
            switch ServerController.bonjourAdvertising(for: config, plan: plan) {
            case .everyAdapter:
                #expect(plan.hosts == ["0.0.0.0"], "\(context)")
            case .onlyOn(let name):
                let ipv4 = adapters.first { $0.name == name }?.ipv4
                #expect(name == config.networkInterface, "\(context)")
                #expect(ipv4.map(plan.hosts.contains) == true, "\(context)")
            case .nowhere:
                #expect(plan.unavailableAdapter != nil, "\(context)")
            }
        }
    }
}

// MARK: - Real sockets

@Suite(.serialized)
struct ServerNetworkSocketTests {
    private static func startError(_ config: OsaurusServer.Config) async -> (any Error)? {
        let server = OsaurusServer()
        do {
            try await server.start(config, serverConfiguration: .default)
            await server.stop(gracefully: false)
            return nil
        } catch {
            return error
        }
    }

    private static func restricted(to name: String) -> ServerConfiguration {
        var config = ServerConfiguration.default
        config.exposeToNetwork = true
        config.networkInterface = name
        config.bindToNetworkInterface = true
        return config
    }

    /// The adapter lost its address between listing and binding.
    @Test func vanishedAdapterAddressFallsBackToThisMacOnly() async throws {
        // 203.0.113.0/24 is a documentation range no adapter holds.
        let error = try #require(
            await Self.startError(.init(host: "127.0.0.1", additionalHosts: ["203.0.113.7"], port: 0))
        )
        #expect(ServerController.isAddressNotAvailable(error))
        #expect(!ServerController.isAddressInUse(error))

        let plan = ServerController.ListeningPlan(
            hosts: ["127.0.0.1", "203.0.113.7"], displayAddress: "203.0.113.7", unavailableAdapter: nil)
        let fallback = ServerController.fallbackPlan(after: error, from: plan, configuration: Self.restricted(to: "en7"))
        #expect(fallback == .init(hosts: ["127.0.0.1"], displayAddress: "127.0.0.1", unavailableAdapter: "en7"))
        #expect(ServerController.fallbackPlan(after: error, from: fallback!, configuration: Self.restricted(to: "en7")) == nil)

        var everyAdapter = Self.restricted(to: "en7")
        everyAdapter.bindToNetworkInterface = false
        #expect(ServerController.fallbackPlan(after: error, from: plan, configuration: everyAdapter) == nil)
    }

    /// A busy port keeps the existing retry; it is not an adapter problem.
    @Test func busyPortIsNotTreatedAsAVanishedAdapter() async throws {
        let holder = OsaurusServer()
        try await holder.start(.init(host: "127.0.0.1", port: 0), serverConfiguration: .default)
        let port = try #require(await holder.boundPort())
        let error = try #require(await Self.startError(.init(host: "127.0.0.1", port: port)))
        await holder.stop(gracefully: false)

        #expect(ServerController.isAddressInUse(error))
        #expect(!ServerController.isAddressNotAvailable(error))
        let plan = ServerController.ListeningPlan(
            hosts: ["127.0.0.1", "192.168.1.20"], displayAddress: "192.168.1.20", unavailableAdapter: nil)
        #expect(ServerController.fallbackPlan(after: error, from: plan, configuration: Self.restricted(to: "en0")) == nil)
    }

    /// Judged on the address itself, however the `SocketAddress` was made.
    @Test func onlyExactLoopbackAddressesCountAsLoopback() throws {
        #expect(try SocketAddress(ipAddress: "127.0.0.1", port: 1).isLoopback)
        #expect(try SocketAddress(ipAddress: "::1", port: 1).isLoopback)
        for address in ["192.168.1.20", "10.0.0.5", "100.64.0.9", "0.0.0.0", "127.0.0.2", "::ffff:127.0.0.1", "::"] {
            #expect(try !SocketAddress(ipAddress: address, port: 1).isLoopback, "\(address)")
        }
    }

    /// Accepted sockets carry the address form `isLoopback` matches.
    @Test func realLoopbackConnectionsAreRecognised() async throws {
        let server = OsaurusServer()
        try await server.start(.init(host: "127.0.0.1", additionalHosts: ["::1"], port: 0), serverConfiguration: .default)
        let port = try #require(await server.boundPort())
        for host in ["127.0.0.1", "::1"] {
            let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .connect(host: host, port: port).get()
            #expect(channel.localAddress?.isLoopback == true, "\(host)")
            try await channel.close()
        }
        await server.stop(gracefully: false)
    }

    private static func status(_ url: String, headers: [String: String] = [:]) async throws -> Int {
        var request = URLRequest(url: URL(string: url)!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (_, response) = try await URLSession.shared.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? -1
    }

    /// The real server, started the way `ServerController` starts it.
    @Test func loopbackTrustFollowsTheModeOnTheRealServer() async throws {
        var thisMacOnly = ServerConfiguration.default
        thisMacOnly.port = 0
        var exposed = Self.restricted(to: "en0")
        exposed.port = 0
        // An exposed, single-adapter plan whose "adapter" is loopback, so no
        // real adapter is opened to the network by the test.
        let loopbackAdapter = [NetworkAdapter(name: "en0", ipv4: "::1", displayName: "Wi-Fi", kind: .wifi)]

        for (config, adapters) in [(thisMacOnly, [NetworkAdapter]()), (exposed, loopbackAdapter)] {
            let plan = ServerController.listeningPlan(for: config, adapters: adapters)
            let server = OsaurusServer()
            try await server.start(ServerController.serverConfig(for: plan, configuration: config), serverConfiguration: config)
            let base = "http://127.0.0.1:\(try #require(await server.boundPort()))"

            #expect(try await Self.status("\(base)/health") == 200)
            let keyless = try await Self.status("\(base)/v1/models")
            if config.exposeToNetwork {
                #expect(keyless == 401, "exposed: loopback callers need a key")
            } else {
                #expect(keyless != 401 && keyless != 403, "this Mac only: loopback callers are trusted")
            }
            let relayed = try await Self.status("\(base)/v1/models", headers: [HTTPHandler.relayOriginHeaderName: "1"])
            #expect(relayed == 401, "relayed traffic is never loopback-trusted")

            await server.stop(gracefully: false)
        }
    }
}
