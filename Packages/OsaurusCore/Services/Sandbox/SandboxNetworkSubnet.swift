//
//  SandboxNetworkSubnet.swift
//  osaurus
//
//  The IPv4 range the sandbox VM's vmnet bridge uses when the user pins
//  one in Developer Tools → Sandbox → Settings → Subnet, and the host
//  networks (interfaces and routes, VPN included) it could collide with.
//

import Darwin
import Foundation

public struct SandboxNetworkSubnet: Sendable, Hashable, CustomStringConvertible {
    /// Network address in host byte order; host bits are always zero.
    public let network: UInt32
    public let prefix: Int

    /// vmnet needs room for the gateway, the pod and broadcast; anything
    /// wider than a /16 only invites collisions.
    public static let prefixRange = 16 ... 29

    public init?(address: UInt32, prefix: Int) {
        guard (0 ... 32).contains(prefix) else { return nil }
        self.prefix = prefix
        self.network = address & Self.mask(prefix)
    }

    static func mask(_ prefix: Int) -> UInt32 {
        prefix == 0 ? 0 : UInt32.max << UInt32(32 - prefix)
    }

    var mask: UInt32 { Self.mask(prefix) }
    var broadcast: UInt32 { network | ~mask }

    /// First usable address, which vmnet assigns to the host bridge.
    public var gateway: String { Self.dotted(network &+ 1) }

    public var description: String { "\(Self.dotted(network))/\(prefix)" }

    public func overlaps(_ other: SandboxNetworkSubnet) -> Bool {
        network <= other.broadcast && other.network <= broadcast
    }

    static func dotted(_ value: UInt32) -> String {
        "\(value >> 24).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }

    // MARK: - Parsing

    public enum ParseError: Error, Equatable, LocalizedError {
        case format
        case prefix(Int)
        case notPrivate

        public var errorDescription: String? {
            switch self {
            case .format:
                L("Enter an IPv4 range like 10.77.0.0/24.")
            case .prefix(let prefix):
                L("A /\(prefix) range isn't supported. Use a prefix from /16 to /29.")
            case .notPrivate:
                L("Use a private range: 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.")
            }
        }
    }

    private static let privateRanges: [SandboxNetworkSubnet] = [
        SandboxNetworkSubnet(address: 0x0A00_0000, prefix: 8)!,
        SandboxNetworkSubnet(address: 0xAC10_0000, prefix: 12)!,
        SandboxNetworkSubnet(address: 0xC0A8_0000, prefix: 16)!,
    ]

    /// Parses `a.b.c.d/p`. Host bits are cleared, so `10.77.0.9/24`
    /// becomes `10.77.0.0/24`.
    public static func parse(_ text: String) throws(ParseError) -> SandboxNetworkSubnet {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty, parts[1].allSatisfy(\.isASCII), let prefix = Int(parts[1])
        else { throw .format }
        var addr = in_addr()
        guard inet_pton(AF_INET, String(parts[0]), &addr) == 1 else { throw .format }
        guard prefixRange.contains(prefix) else { throw .prefix(prefix) }
        guard let subnet = SandboxNetworkSubnet(address: UInt32(bigEndian: addr.s_addr), prefix: prefix)
        else { throw .format }
        guard privateRanges.contains(where: { $0.network <= subnet.network && subnet.broadcast <= $0.broadcast })
        else { throw .notPrivate }
        return subnet
    }

    /// The stored setting: `nil` when blank (vmnet picks a range).
    public static func configured(_ raw: String?) throws(ParseError) -> SandboxNetworkSubnet? {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return try parse(raw)
    }

    // MARK: - Host networks

    /// Host networks that share addresses with `candidate`, deduplicated.
    public static func overlaps(_ candidate: SandboxNetworkSubnet, with hosts: [SandboxNetworkSubnet])
        -> [SandboxNetworkSubnet]
    {
        var seen = Set<SandboxNetworkSubnet>()
        return hosts.filter { candidate.overlaps($0) && seen.insert($0).inserted }
            .sorted { ($0.network, $0.prefix) < ($1.network, $1.prefix) }
    }

    /// IPv4 networks this Mac reaches directly: up, non-loopback interface
    /// subnets plus non-default subnet routes (VPN and static routes).
    /// `excluding` drops the running sandbox's own bridge.
    public static func hostNetworks(excluding own: SandboxNetworkSubnet? = nil) -> [SandboxNetworkSubnet] {
        (interfaceNetworks() + routedNetworks()).filter { $0 != own }
    }

    static func interfaceNetworks() -> [SandboxNetworkSubnet] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var result: [SandboxNetworkSubnet] = []
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            var prefix = 32
            if let netmask = ifa.pointee.ifa_netmask {
                prefix = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt32(bigEndian: $0.pointee.sin_addr.s_addr).nonzeroBitCount
                }
            }
            if let subnet = SandboxNetworkSubnet(address: address, prefix: prefix) { result.append(subnet) }
        }
        return result
    }

    static func routedNetworks() -> [SandboxNetworkSubnet] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: length)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &length, nil, 0) == 0 else { return [] }
        return parseRouteDump(Array(buffer.prefix(length)))
    }

    /// Network routes from a `NET_RT_DUMP` buffer. Host, default and
    /// loopback routes are skipped: a host route is one address already
    /// covered by its interface, the default route overlaps everything, and
    /// 127.0.0.0/8 never leaves the Mac.
    static func parseRouteDump(_ buffer: [UInt8]) -> [SandboxNetworkSubnet] {
        let headerSize = MemoryLayout<rt_msghdr>.size
        var result: [SandboxNetworkSubnet] = []
        var offset = 0
        buffer.withUnsafeBytes { raw in
            while offset + headerSize <= raw.count {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self)
                let messageLength = Int(header.rtm_msglen)
                guard messageLength > 0, offset + messageLength <= raw.count else { break }
                defer { offset += messageLength }
                guard header.rtm_flags & RTF_HOST == 0 else { continue }

                var destination: UInt32?
                var netmask: UInt32?
                var cursor = offset + headerSize
                let end = offset + messageLength
                for index in 0 ..< Int(RTAX_MAX) where header.rtm_addrs & (1 << index) != 0 {
                    guard cursor < end else { break }
                    let saLength = Int(raw[cursor])
                    let family = cursor + 1 < end ? Int32(raw[cursor + 1]) : 0
                    if index == Int(RTAX_DST), family == AF_INET {
                        destination = readAddress(raw, at: cursor, saLength: saLength, end: end)
                    } else if index == Int(RTAX_NETMASK) {
                        // Netmask sockaddrs are trimmed of trailing zero
                        // bytes and may carry no family.
                        netmask = readAddress(raw, at: cursor, saLength: saLength, end: end)
                    }
                    cursor += saLength > 0 ? (1 + ((saLength - 1) | 3)) : 4
                }
                guard let destination, let netmask, netmask != 0, destination >> 24 != 127 else { continue }
                if let subnet = SandboxNetworkSubnet(address: destination, prefix: netmask.nonzeroBitCount) {
                    result.append(subnet)
                }
            }
        }
        return result
    }

    /// The `sin_addr` of a possibly truncated `sockaddr_in`; missing
    /// bytes are zero.
    private static func readAddress(_ raw: UnsafeRawBufferPointer, at start: Int, saLength: Int, end: Int) -> UInt32 {
        var value: UInt32 = 0
        for byte in 0 ..< 4 {
            let index = start + 4 + byte
            let present = 4 + byte < saLength && index < end
            value = (value << 8) | UInt32(present ? raw[index] : 0)
        }
        return value
    }
}
