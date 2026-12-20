//
//  SocketAddress+Loopback.swift
//  osaurus
//
//  Tiny `SocketAddress` extension lifted out of `HTTPHandler.swift` so the
//  loopback test stands on its own and HTTPHandler.swift stays focused on
//  the channel-handler surface.
//

import NIOCore

extension SocketAddress {
    /// Read from the address bytes, not `host`: `host` is a label NIO fills
    /// in for accepted sockets and leaves empty for addresses built from an
    /// IP, so it is not the address the peer connected from.
    var isLoopback: Bool {
        switch self {
        case .v4: return ipAddress == "127.0.0.1"
        case .v6: return ipAddress == "::1"
        default: return false
        }
    }
}
