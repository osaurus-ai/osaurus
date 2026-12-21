//
//  NetworkInterfacesTests.swift
//  OsaurusCoreTests
//
//  Adapter filtering, the shown address, and where the server listens for
//  each Expose to Network / Network Adapter / Only Listen on This Adapter
//  combination.
//

import Foundation
import NIOCore
import NIOPosix
import Testing

@testable import OsaurusCore

struct NetworkInterfacesTests {
    private static func raw(
        _ name: String,
        _ ipv4: String,
        up: Bool = true,
        running: Bool = true,
        loopback: Bool = false
    ) -> NetworkInterfaces.RawAddress {
        .init(name: name, ipv4: ipv4, isUp: up, isRunning: running, isLoopback: loopback)
    }

    private static let ports: [String: (displayName: String, kind: NetworkAdapter.Kind)] = [
        "en0": ("Wi-Fi", .wifi),
        "en1": ("Ethernet", .ethernet),
        "bridge0": ("Thunderbolt Bridge", .other),
    ]

    @Test func keepsReachableAdaptersInSystemOrder() {
        let adapters = NetworkInterfaces.adapters(
            from: [
                Self.raw("lo0", "127.0.0.1", loopback: true),
                Self.raw("en1", "10.0.0.5"),
                Self.raw("en0", "192.168.1.20"),
                Self.raw("utun4", "100.101.102.103"),
                Self.raw("bridge0", "169.254.10.2"),
            ],
            hardwarePorts: Self.ports
        )
        #expect(adapters.map(\.name) == ["en1", "en0", "utun4", "bridge0"])
        #expect(adapters[0] == NetworkAdapter(name: "en1", ipv4: "10.0.0.5", displayName: "Ethernet", kind: .ethernet))
        #expect(adapters[1].kind == .wifi)
        #expect(adapters[2].kind == .vpn)
        #expect(adapters[3].displayName == "Thunderbolt Bridge")
    }

    @Test func dropsDownLoopbackAndSystemOnlyAdapters() {
        let adapters = NetworkInterfaces.adapters(
            from: [
                Self.raw("en0", "192.168.1.20", running: false),
                Self.raw("en1", "10.0.0.5", up: false),
                Self.raw("awdl0", "169.254.1.1"),
                Self.raw("llw0", "169.254.1.2"),
                Self.raw("anpi0", "169.254.1.3"),
                Self.raw("gif0", "10.9.9.9"),
                Self.raw("lo0", "127.0.0.1", loopback: true),
            ],
            hardwarePorts: Self.ports
        )
        #expect(adapters.isEmpty)
    }

    @Test func keepsFirstAddressOfAnAdapterWithSeveral() {
        let adapters = NetworkInterfaces.adapters(
            from: [Self.raw("en0", "192.168.1.20"), Self.raw("en0", "192.168.1.21")],
            hardwarePorts: Self.ports
        )
        #expect(adapters.map(\.ipv4) == ["192.168.1.20"])
    }

    @Test func primaryAddressPrefersTheChosenAdapter() {
        let adapters = NetworkInterfaces.adapters(
            from: [Self.raw("utun4", "100.64.0.9"), Self.raw("en0", "192.168.1.20"), Self.raw("en1", "10.0.0.5")],
            hardwarePorts: Self.ports
        )
        #expect(NetworkInterfaces.primaryIPv4(preferred: "en1", among: adapters) == "10.0.0.5")
        #expect(NetworkInterfaces.primaryIPv4(preferred: "utun4", among: adapters) == "100.64.0.9")
        // Automatic, or a chosen adapter that is gone, keeps the first-`en*` rule.
        #expect(NetworkInterfaces.primaryIPv4(preferred: nil, among: adapters) == "192.168.1.20")
        #expect(NetworkInterfaces.primaryIPv4(preferred: "en7", among: adapters) == "192.168.1.20")
        #expect(NetworkInterfaces.primaryIPv4(preferred: nil, among: []) == "127.0.0.1")
    }
}

struct ServerListeningPlanTests {
    private static let adapters = [
        NetworkAdapter(name: "en0", ipv4: "192.168.1.20", displayName: "Wi-Fi", kind: .wifi),
        NetworkAdapter(name: "en1", ipv4: "10.0.0.5", displayName: "Ethernet", kind: .ethernet),
    ]

    private static func config(expose: Bool, adapter: String? = nil, only: Bool = false) -> ServerConfiguration {
        var config = ServerConfiguration.default
        config.exposeToNetwork = expose
        config.networkInterface = adapter
        config.bindToNetworkInterface = only
        return config
    }

    @Test func notExposedListensOnLoopbackWhateverTheAdapter() {
        let plan = ServerController.listeningPlan(for: Self.config(expose: false, adapter: "en1", only: true), adapters: Self.adapters)
        #expect(plan == .init(hosts: ["127.0.0.1"], displayAddress: "127.0.0.1", unavailableAdapter: nil))
    }

    @Test func exposedListensOnEveryAdapterAndShowsTheChosenOne() {
        #expect(
            ServerController.listeningPlan(for: Self.config(expose: true), adapters: Self.adapters)
                == .init(hosts: ["0.0.0.0"], displayAddress: "192.168.1.20", unavailableAdapter: nil)
        )
        #expect(
            ServerController.listeningPlan(for: Self.config(expose: true, adapter: "en1"), adapters: Self.adapters)
                == .init(hosts: ["0.0.0.0"], displayAddress: "10.0.0.5", unavailableAdapter: nil)
        )
    }

    @Test func onlyThisAdapterListensOnLoopbackAndTheAdapter() {
        let plan = ServerController.listeningPlan(
            for: Self.config(expose: true, adapter: "en1", only: true), adapters: Self.adapters)
        #expect(plan == .init(hosts: ["127.0.0.1", "10.0.0.5"], displayAddress: "10.0.0.5", unavailableAdapter: nil))
    }

    @Test func onlyThisAdapterIgnoredUnderAutomatic() {
        let plan = ServerController.listeningPlan(for: Self.config(expose: true, only: true), adapters: Self.adapters)
        #expect(plan.hosts == ["0.0.0.0"])
    }

    @Test func missingAdapterFallsBackToThisMacOnlyNeverEveryAdapter() {
        let plan = ServerController.listeningPlan(
            for: Self.config(expose: true, adapter: "en5", only: true), adapters: Self.adapters)
        #expect(plan == .init(hosts: ["127.0.0.1"], displayAddress: "127.0.0.1", unavailableAdapter: "en5"))
    }

    @Test func restartOnlyWhenWhereItListensChanges() {
        let all = Self.config(expose: true, adapter: "en0")
        let onlyEn0 = Self.config(expose: true, adapter: "en0", only: true)
        let onlyEn1 = Self.config(expose: true, adapter: "en1", only: true)
        // Display-only: shown address changes, listener does not.
        #expect(!ServerController.networkAdapterChangeRequiresRestart(previous: all, next: Self.config(expose: true, adapter: "en1")))
        #expect(!ServerController.networkAdapterChangeRequiresRestart(previous: all, next: Self.config(expose: true)))
        #expect(ServerController.networkAdapterChangeRequiresRestart(previous: all, next: onlyEn0))
        #expect(ServerController.networkAdapterChangeRequiresRestart(previous: onlyEn0, next: all))
        #expect(ServerController.networkAdapterChangeRequiresRestart(previous: onlyEn0, next: onlyEn1))
        #expect(!ServerController.networkAdapterChangeRequiresRestart(previous: onlyEn0, next: onlyEn0))
        // Not exposed: the adapter fields do not reach the listener.
        #expect(
            !ServerController.networkAdapterChangeRequiresRestart(
                previous: Self.config(expose: false), next: Self.config(expose: false, adapter: "en1", only: true)))
    }
}

@Suite(.serialized)
struct OsaurusServerMultiAddressTests {
    private static func connects(host: String, port: Int) async -> Bool {
        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(2))
        guard let channel = try? await bootstrap.connect(host: host, port: port).get() else { return false }
        try? await channel.close()
        return true
    }

    @Test func listensOnEveryHostOnOnePortAndStopClosesAll() async throws {
        let server = OsaurusServer()
        try await server.start(
            .init(host: "127.0.0.1", additionalHosts: ["::1"], port: 0),
            serverConfiguration: .default
        )
        let port = try #require(await server.boundPort())
        #expect(await server.boundHosts() == ["127.0.0.1", "::1"])
        #expect(await Self.connects(host: "127.0.0.1", port: port))
        #expect(await Self.connects(host: "::1", port: port))

        await server.stop(gracefully: false)
        #expect(await server.boundHosts().isEmpty)
        #expect(await !Self.connects(host: "127.0.0.1", port: port))
        #expect(await !Self.connects(host: "::1", port: port))
    }

    @Test func failedExtraBindReleasesTheFirst() async throws {
        let server = OsaurusServer()
        // 203.0.113.0/24 is a documentation range no adapter holds.
        await #expect(throws: (any Error).self) {
            try await server.start(
                .init(host: "127.0.0.1", additionalHosts: ["203.0.113.7"], port: 0),
                serverConfiguration: .default
            )
        }
        #expect(await server.boundPort() == nil)

        try await server.start(.init(host: "127.0.0.1", port: 0), serverConfiguration: .default)
        #expect(await server.boundPort() != nil)
        await server.stop(gracefully: false)
    }
}
