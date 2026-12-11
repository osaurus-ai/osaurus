//
//  SandboxNetworkSubnetTests.swift
//
//  The Subnet setting: parsing, persistence, overlap with host networks,
//  and the boot refusing a value it can't use.
//

import Darwin
import Foundation
import Testing

@testable import OsaurusCore

@Suite("Sandbox network subnet")
struct SandboxNetworkSubnetTests {

    private func subnet(_ text: String) throws -> SandboxNetworkSubnet {
        try SandboxNetworkSubnet.parse(text)
    }

    private func parseError(_ text: String) -> SandboxNetworkSubnet.ParseError? {
        do {
            _ = try SandboxNetworkSubnet.parse(text)
            return nil
        } catch {
            return error
        }
    }

    // MARK: - Parsing

    @Test func parsesPrivateRanges() throws {
        let pinned = try subnet("10.77.0.0/24")
        #expect(pinned.description == "10.77.0.0/24")
        #expect(pinned.gateway == "10.77.0.1")
        #expect(try subnet("172.20.0.0/16").description == "172.20.0.0/16")
        #expect(try subnet("192.168.200.0/29").description == "192.168.200.0/29")
    }

    @Test func clearsHostBitsAndTrims() throws {
        #expect(try subnet(" 192.168.200.9/24 ").description == "192.168.200.0/24")
    }

    @Test func rejectsPublicRanges() {
        #expect(parseError("8.8.8.0/24") == .notPrivate)
        #expect(parseError("172.15.0.0/16") == .notPrivate)
        #expect(parseError("192.169.0.0/16") == .notPrivate)
    }

    @Test func rejectsPrefixOutsideRange() {
        #expect(parseError("10.0.0.0/8") == .prefix(8))
        #expect(parseError("10.0.0.0/30") == .prefix(30))
    }

    @Test(arguments: ["10.0.0.0", "fd00::/64", "abc/24", "10.0.0.0/2a", "10.0.0.256/24", "10.0.0/24", "10.0.0.0/", "/24"])
    func rejectsMalformed(_ text: String) {
        #expect(parseError(text) == .format)
    }

    @Test func blankMeansAutomatic() throws {
        #expect(try SandboxNetworkSubnet.configured(nil) == nil)
        #expect(try SandboxNetworkSubnet.configured("") == nil)
        #expect(try SandboxNetworkSubnet.configured("   ") == nil)
        #expect(try SandboxNetworkSubnet.configured("10.77.0.0/24")?.description == "10.77.0.0/24")
    }

    // MARK: - Overlap

    @Test func overlapCoversContainingAndContainedDeduplicated() throws {
        let candidate = try subnet("192.168.129.0/24")
        let lan = SandboxNetworkSubnet(address: 0xC0A8_0000, prefix: 16)!
        let half = SandboxNetworkSubnet(address: 0xC0A8_8180, prefix: 25)!
        let other = SandboxNetworkSubnet(address: 0x0A00_0000, prefix: 8)!
        let hits = SandboxNetworkSubnet.overlaps(candidate, with: [half, other, lan, lan])
        #expect(hits.map(\.description) == ["192.168.0.0/16", "192.168.129.128/25"])
        #expect(SandboxNetworkSubnet.overlaps(candidate, with: [other]).isEmpty)
    }

    @Test func hostNetworksSkipLoopbackAndExcludeOwnBridge() {
        let all = SandboxNetworkSubnet.hostNetworks()
        #expect(!all.contains { $0.network >> 24 == 127 })
        if let own = all.first {
            #expect(!SandboxNetworkSubnet.hostNetworks(excluding: own).contains(own))
        }
    }

    @Test func routeDumpKeepsNetworkRoutesOnly() {
        let buffer =
            Self.routeMessage(flags: RTF_UP | RTF_GATEWAY | RTF_STATIC, destination: [10, 8, 0, 0], mask: [255, 255])
            + Self.routeMessage(flags: RTF_UP, destination: [192, 168, 1, 0], mask: [255, 255, 255])
            + Self.routeMessage(flags: RTF_UP | RTF_HOST, destination: [192, 168, 1, 7], mask: nil)
            + Self.routeMessage(flags: RTF_UP | RTF_GATEWAY, destination: [0, 0, 0, 0], mask: [])
            + Self.routeMessage(flags: RTF_UP | RTF_STATIC, destination: [127, 0, 0, 0], mask: [255])
        let routes = SandboxNetworkSubnet.parseRouteDump(buffer)
        #expect(routes.map(\.description) == ["10.8.0.0/16", "192.168.1.0/24"])
    }

    /// One `RTM_GET` message: destination, a link-layer gateway, and a
    /// netmask trimmed of trailing zero bytes the way the kernel writes it.
    private static func routeMessage(flags: Int32, destination: [UInt8], mask: [UInt8]?) -> [UInt8] {
        func padded(_ bytes: [UInt8]) -> [UInt8] {
            let size = bytes.isEmpty ? 4 : 1 + ((bytes.count - 1) | 3)
            return bytes + [UInt8](repeating: 0, count: size - bytes.count)
        }
        var addrs = RTA_DST | RTA_GATEWAY
        var body = padded([16, UInt8(AF_INET), 0, 0] + destination + [UInt8](repeating: 0, count: 8))
        body += padded([20, UInt8(AF_LINK)] + [UInt8](repeating: 0, count: 18))
        if let mask {
            addrs |= RTA_NETMASK
            body += mask.isEmpty ? padded([0]) : padded([UInt8(4 + mask.count), 0, 0, 0] + mask)
        }
        var header = rt_msghdr()
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + body.count)
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_flags = flags
        header.rtm_addrs = addrs
        return withUnsafeBytes(of: header) { Array($0) } + body
    }

    // MARK: - Persistence

    private let base = #""cpus":2,"memoryGB":2,"network":"outbound","autoStart":true"#

    @Test func olderFilesDecodeAsAutomatic() throws {
        let config = try JSONDecoder().decode(SandboxConfiguration.self, from: Data("{\(base)}".utf8))
        #expect(config.networkSubnet == nil)
    }

    @Test func subnetSurvivesRoundTrip() throws {
        var config = SandboxConfiguration.default
        config.networkSubnet = "10.77.0.0/24"
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(SandboxConfiguration.self, from: data)
        #expect(decoded.networkSubnet == "10.77.0.0/24")
    }

    // MARK: - Boot

    @Test func bootRefusesInvalidSubnetWithoutFallingBack() throws {
        do {
            _ = try SandboxManager.vmnetRequest(mode: .shared, configuredSubnet: "8.8.8.0/24")
            Issue.record("an invalid subnet must not boot")
        } catch let error as SandboxError {
            guard case .networkSubnet(let value, let reason) = error else {
                Issue.record("expected networkSubnet, got \(error)")
                return
            }
            #expect(value == "8.8.8.0/24")
            #expect(reason == SandboxNetworkSubnet.ParseError.notPrivate.errorDescription)
            #expect(error.errorDescription?.contains("Developer Tools → Sandbox → Settings") == true)
            #expect(SandboxToolRegistrar.failureErrorClass(for: error) == "sandbox_network_subnet")
        }
    }

    @Test func requestKeepsModeAndParsedSubnet() throws {
        let pinned = try SandboxManager.vmnetRequest(mode: .hostOnly, configuredSubnet: " 10.77.0.9/24 ")
        #expect(pinned == SandboxVmnetRequest(mode: .hostOnly, subnet: try subnet("10.77.0.0/24")))
        #expect(try SandboxManager.vmnetRequest(mode: .shared, configuredSubnet: nil).subnet == nil)
    }
}
