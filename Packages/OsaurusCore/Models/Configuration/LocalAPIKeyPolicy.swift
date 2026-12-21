//
//  LocalAPIKeyPolicy.swift
//  osaurus
//
//  Which routes a caller on this Mac may reach without proving it is the
//  owner. Inference, model listing and two read-only diagnostics are open;
//  every other route (agents, runs, tools, memory, configuration, and any
//  route added later) needs the in-process app token, an approved `osaurus`
//  CLI token, or an access key, even from 127.0.0.1. Browser requests to
//  those routes are refused unless their `Origin` is listed by name in
//  Allowed Origins (CORS).
//
//  The app's own in-process clients (App Intents via `OsaurusLocalClient`)
//  hold no access key; they present `appSessionToken`, a per-launch secret
//  that never leaves this process.
//

import Foundation
import NIOHTTP1

public enum LocalAPIKeyPolicy {
    public nonisolated static let appTokenHeaderName = "X-Osaurus-App-Token"

    /// Accepted only over a physical loopback connection.
    public nonisolated static let appSessionToken: String = {
        var generator = SystemRandomNumberGenerator()
        return (0 ..< 32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }
            .joined()
    }()

    nonisolated static func isAppSessionToken(_ presented: String?) -> Bool {
        guard let presented else { return false }
        let lhs = Array(presented.utf8)
        let rhs = Array(appSessionToken.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in lhs.indices { diff |= lhs[index] ^ rhs[index] }
        return diff == 0
    }

    private nonisolated static let openReads: Set<String> = [
        "/", "/health", "/mcp/health",
        "/models", "/tags", "/systemone/models",
        "/images/models", "/videos/models",
        "/credits/balance",
        "/admin/cache-stats", "/admin/generation-settings",
    ]

    private nonisolated static let openWrites: Set<String> = [
        "/show",
        "/chat/completions", "/completions", "/generate", "/chat", "/messages", "/responses",
        "/embeddings", "/embed", "/audio/transcriptions", "/systemone",
        "/trex/probes/next-token", "/trex/probes/choice",
        "/images/generations", "/images/edits", "/images/upscale", "/images/cancel",
        "/videos/generations", "/videos/quote", "/videos/cancel",
    ]

    /// Whether a caller on this Mac reaches `path` (normalized: the `/v1`
    /// and `/api` prefixes already stripped) without proof. Default-deny: a
    /// route not listed here is locked.
    nonisolated static func isOpenLocalRoute(method: HTTPMethod, path: String) -> Bool {
        switch method {
        case .GET, .HEAD:
            return openReads.contains(path) || (path.hasPrefix("/videos/jobs/") && path.count > "/videos/jobs/".count)
        case .POST:
            return openWrites.contains(path)
        default:
            return false
        }
    }

    /// A browser origin is admitted to a locked route only when Allowed
    /// Origins names it verbatim; a `*` wildcard does not count.
    nonisolated static func isExplicitlyAllowedOrigin(_ origin: String, allowedOrigins: [String]) -> Bool {
        origin != "*" && allowedOrigins.contains(origin)
    }
}
