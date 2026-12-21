//
//  NetworkInterfaces.swift
//  osaurus
//
//  The network adapters other machines can use to reach this Mac, and the
//  IPv4 address Osaurus shows for the server. Shared by the server status
//  panel, the Server settings adapter picker, and the n8n pairing code so
//  they all agree on one address.
//

import Darwin
import Foundation
import Network
import SystemConfiguration

/// One running IPv4 network adapter.
struct NetworkAdapter: Equatable, Hashable, Identifiable, Sendable {
    enum Kind: String, Sendable {
        case wifi
        case ethernet
        case vpn
        case other
    }

    /// BSD name (`en0`, `utun4`). Stable across DHCP changes, so it is what
    /// settings store.
    let name: String
    let ipv4: String
    /// macOS's name for the hardware port ("Wi-Fi", "Thunderbolt Bridge").
    let displayName: String
    let kind: Kind

    var id: String { name }
}

enum NetworkInterfaces {
    /// One `getifaddrs` IPv4 entry, kept separate from the C API so the
    /// selection rules can be tested.
    struct RawAddress: Equatable, Sendable {
        let name: String
        let ipv4: String
        let isUp: Bool
        let isRunning: Bool
        let isLoopback: Bool
    }

    /// Prefixes of adapters another device can reach. AWDL (`awdl`, `llw`),
    /// Apple internal (`anpi`, `ap`) and tunnel scaffolding (`gif`, `stf`)
    /// never carry a LAN address worth offering.
    private static let reachablePrefixes = ["en", "bridge", "utun", "ipsec", "ppp"]
    private static let vpnPrefixes = ["utun", "ipsec", "ppp"]

    // MARK: - Live

    /// Running, non-loopback IPv4 adapters in `getifaddrs` order. VPN adapters
    /// appear only when they hold an IPv4 address, which leaves out the
    /// IPv6-only system tunnels macOS keeps up.
    static func list() -> [NetworkAdapter] {
        adapters(from: rawAddresses(), hardwarePorts: hardwarePorts())
    }

    /// The IPv4 address of adapter `name`, or nil when it is down or has none.
    static func ipv4Address(of name: String) -> String? {
        list().first { $0.name == name }?.ipv4
    }

    /// The address to show for the server: the chosen adapter's when it is
    /// up, otherwise the first `en*` adapter. Falls back to `127.0.0.1` when
    /// none is up, so callers can compare against loopback to detect "not on
    /// a LAN".
    static func primaryIPv4(preferred: String? = nil) -> String {
        primaryIPv4(preferred: preferred, among: list())
    }

    // MARK: - Rules

    static func adapters(
        from raw: [RawAddress],
        hardwarePorts: [String: (displayName: String, kind: NetworkAdapter.Kind)]
    ) -> [NetworkAdapter] {
        var seen = Set<String>()
        var result: [NetworkAdapter] = []
        for entry in raw {
            guard entry.isUp, entry.isRunning, !entry.isLoopback,
                reachablePrefixes.contains(where: { entry.name.hasPrefix($0) }),
                seen.insert(entry.name).inserted
            else { continue }
            let port = hardwarePorts[entry.name]
            let isVPN = vpnPrefixes.contains { entry.name.hasPrefix($0) }
            let kind: NetworkAdapter.Kind = isVPN ? .vpn : (port?.kind ?? .other)
            let displayName = port?.displayName ?? (isVPN ? L("VPN") : entry.name)
            result.append(NetworkAdapter(name: entry.name, ipv4: entry.ipv4, displayName: displayName, kind: kind))
        }
        return result
    }

    static func primaryIPv4(preferred: String?, among adapters: [NetworkAdapter]) -> String {
        if let preferred, let match = adapters.first(where: { $0.name == preferred }) {
            return match.ipv4
        }
        return adapters.first { $0.name.hasPrefix("en") }?.ipv4 ?? "127.0.0.1"
    }

    // MARK: - System reads

    private static func rawAddresses() -> [RawAddress] {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var result: [RawAddress] = []
        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            guard let sockaddr = ptr.pointee.ifa_addr, sockaddr.pointee.sa_family == AF_INET else { continue }
            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    sockaddr,
                    socklen_t(sockaddr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    socklen_t(0),
                    NI_NUMERICHOST
                ) == 0
            else { continue }
            let nulTrimmed = hostname.prefix { $0 != 0 }
            let flags = Int32(ptr.pointee.ifa_flags)
            result.append(
                RawAddress(
                    name: String(cString: ptr.pointee.ifa_name),
                    ipv4: String(decoding: nulTrimmed.map { UInt8(bitPattern: $0) }, as: UTF8.self),
                    isUp: flags & IFF_UP != 0,
                    isRunning: flags & IFF_RUNNING != 0,
                    isLoopback: flags & IFF_LOOPBACK != 0
                )
            )
        }
        return result
    }

    private static func hardwarePorts() -> [String: (displayName: String, kind: NetworkAdapter.Kind)] {
        guard let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] else { return [:] }
        var result: [String: (displayName: String, kind: NetworkAdapter.Kind)] = [:]
        for interface in interfaces {
            guard let bsdName = SCNetworkInterfaceGetBSDName(interface) as String? else { continue }
            let type = SCNetworkInterfaceGetInterfaceType(interface) as String?
            let kind: NetworkAdapter.Kind
            if type == kSCNetworkInterfaceTypeIEEE80211 as String {
                kind = .wifi
            } else if type == kSCNetworkInterfaceTypeEthernet as String {
                kind = .ethernet
            } else {
                kind = .other
            }
            let name = SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? bsdName
            result[bsdName] = (name, kind)
        }
        return result
    }
}

/// Calls `onChange` on the main queue whenever an adapter comes, goes or
/// changes address. Cancelled when released.
final class NetworkChangeWatcher {
    private let monitor = NWPathMonitor()

    init(onChange: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { _ in onChange() }
        monitor.start(queue: .main)
    }

    deinit { monitor.cancel() }
}
