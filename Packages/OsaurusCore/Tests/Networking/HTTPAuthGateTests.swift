//
//  HTTPAuthGateTests.swift
//  OsaurusCoreTests
//
//  HTTP-level tests for the access key authentication gate.
//  Each test boots a real NIO server and makes URLSession requests
//  to verify the auth behavior end-to-end.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Testing

@testable import OsaurusCore

struct HTTPAuthGateTests {

    // MARK: - Public Paths Bypass Auth

    @Test func publicPath_root_returns200_withoutToken() async throws {
        let server = try await startAuthTestServer(validator: .empty)
        defer { Task { await server.shutdown() } }

        let (_, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test func publicPath_health_returns200_withoutToken() async throws {
        let server = try await startAuthTestServer(validator: .empty)
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/health")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        let body = String(decoding: data, as: UTF8.self)
        #expect(body.contains("healthy"))
    }

    // MARK: - No Token → 401

    @Test func protectedPath_noToken_noKeys_returns401() async throws {
        let server = try await startAuthTestServer(validator: .empty)
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 401)
        #expect(body.contains("No access keys configured"))
    }

    @Test func protectedPath_noToken_hasKeys_returns401() async throws {
        let validator = APIKeyValidator.forAlice(hasKeys: true)
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let (data, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 401)
        #expect(body.contains("Invalid access key"))
    }

    // MARK: - Valid Token → Passthrough

    @Test func protectedPath_validBearerToken_returns200() async throws {
        let validator = APIKeyValidator.forAlice()
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress
        )

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (_, resp) = try await URLSession.shared.data(for: request)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    }

    // MARK: - Inbound Attribution (host-side Remote Connections)

    /// A valid inbound request must stamp the matched access key's nonce +
    /// audience + transport onto its `RequestLog`, so the host's Remote
    /// Connections view can attribute `.httpAPI` traffic to a specific paired
    /// peer. Drives a real authed `GET /v1/models` and asserts the resulting
    /// Insights log carries the attribution. The token nonce is unique per run
    /// so we can find our own row in the shared ring buffer.
    @Test func validInboundRequest_stampsAccessKeyAndAudienceOntoLog() async throws {
        let validator = APIKeyValidator.forAlice()
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let nonce = "inbound-attribution-\(UUID().uuidString)"
        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress,
            nonce: nonce
        )

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (_, resp) = try await URLSession.shared.data(for: request)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)

        // The request log is appended via an async main-actor hop, so poll the
        // shared buffer briefly for our uniquely-nonced row.
        let log = await Self.findInboundLog(accessKeyId: nonce)
        let found = try #require(
            log,
            "inbound request did not stamp accessKeyId=\(nonce) onto a RequestLog"
        )
        #expect(found.source == .httpAPI)
        #expect(found.connection?.accessKeyId == nonce)
        #expect(found.connection?.audience == TestKeys.aliceAddress.lowercased())
        // Plain HTTP (no Secure Channel handshake) is attributed as direct.
        #expect(found.connection?.transport == .direct)
    }

    /// Polls `InsightsService` (main-actor) for an inbound log stamped with the
    /// given access-key nonce. Returns nil if it never appears within ~1s.
    private static func findInboundLog(accessKeyId: String) async -> RequestLog? {
        for _ in 0 ..< 40 {
            let match = await MainActor.run {
                InsightsService.shared.logs.first {
                    $0.connection?.accessKeyId == accessKeyId
                }
            }
            if let match { return match }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return nil
    }

    // MARK: - Expired Token → 401

    @Test func protectedPath_expiredToken_returns401() async throws {
        let validator = APIKeyValidator.forAlice()
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress,
            exp: Int(Date().timeIntervalSince1970) - 3600
        )

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 401)
        #expect(body.contains("expired"))
    }

    // MARK: - Revoked Token → 401

    @Test func protectedPath_revokedToken_returns401() async throws {
        let nonce = "http_revoked_nonce"
        let revokedKey = RevocationSnapshot.revocationKey(address: TestKeys.aliceAddress, nonce: nonce)
        let snapshot = RevocationSnapshot(revokedKeys: [revokedKey], counterThresholds: [:])
        let validator = APIKeyValidator.forAlice(revocations: snapshot)
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress,
            nonce: nonce
        )

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 401)
        #expect(body.contains("revoked"))
    }

    // MARK: - Tampered Token → 401

    @Test func protectedPath_tamperedToken_returns401() async throws {
        let validator = APIKeyValidator.forAlice()
        let server = try await startAuthTestServer(validator: validator)
        defer { Task { await server.shutdown() } }

        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey,
            iss: TestKeys.aliceAddress,
            aud: TestKeys.aliceAddress
        )
        let parts = token.split(separator: ".", maxSplits: 2)
        var sigChars = Array(String(parts[2]))
        sigChars[10] = sigChars[10] == "a" ? "b" : "a"
        let tampered = "osk-v1.\(parts[1]).\(String(sigChars))"

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("Bearer \(tampered)", forHTTPHeaderField: "Authorization")

        let (data, resp) = try await URLSession.shared.data(for: request)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(decoding: data, as: UTF8.self)
        #expect(status == 401)
        #expect(body.contains("Invalid access key"))
    }

    // MARK: - Relay Loopback Bypass Regression

    /// Baseline: with loopback trust enabled, a plain local request needs no token.
    @Test func loopbackTrusted_noToken_returns200() async throws {
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true)
        defer { Task { await server.shutdown() } }

        let (_, resp) = try await URLSession.shared.data(
            from: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    }

    /// Regression for the relay loopback auth bypass: traffic proxied by
    /// `RelayTunnelManager` arrives over 127.0.0.1 but carries the relay-origin
    /// marker, so it must NOT inherit loopback trust — a request without a
    /// Bearer token has to 401 even when `trustLoopback` is on.
    @Test func relayOriginHeader_disablesLoopbackTrust_returns401() async throws {
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true)
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("1", forHTTPHeaderField: HTTPHandler.relayOriginHeaderName)

        let (_, resp) = try await URLSession.shared.data(for: request)
        #expect((resp as? HTTPURLResponse)?.statusCode == 401)
    }

    /// Relayed traffic with a valid Bearer token still passes the gate.
    @Test func relayOriginHeader_withValidToken_returns200() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }

        var request = URLRequest(
            url: URL(string: "http://\(server.host):\(server.port)/v1/models")!
        )
        request.setValue("1", forHTTPHeaderField: HTTPHandler.relayOriginHeaderName)
        request.authenticate()

        let (_, resp) = try await URLSession.shared.data(for: request)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)
    }

    // MARK: - Credits Balance Gate

    /// Loopback skips the global gate, so the credits endpoint must refuse a
    /// key-less local caller itself unless the user opted in.
    @Test func creditsBalance_trustedLoopbackWithoutKey_returns403() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
        defaults.removeObject(forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
            }
        }

        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true)
        defer { Task { await server.shutdown() } }

        for path in ["/credits/balance", "/v1/credits/balance"] {
            let (data, resp) = try await URLSession.shared.data(
                from: URL(string: "http://\(server.host):\(server.port)\(path)")!
            )
            #expect((resp as? HTTPURLResponse)?.statusCode == 403)
            #expect(String(decoding: data, as: UTF8.self).contains("credits_access_not_authorized"))
        }
    }

    /// Trusted loopback skips scope confinement, so the endpoint itself must
    /// refuse a valid key that is not master-scoped, on either transport.
    @Test func creditsBalance_agentScopedKey_returns403_onLoopbackAndRemote() async throws {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
        defaults.removeObject(forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
        defer {
            if let previous {
                defaults.set(previous, forKey: OsaurusRouter.allowUnkeyedLoopbackSpendDefaultsKey)
            }
        }

        let fixture = try Self.agentScopedFixture()
        for trustLoopback in [true, false] {
            let server = try await startAuthTestServer(validator: fixture.validator, trustLoopback: trustLoopback)
            let result = try await Self.send("GET", "/credits/balance", token: fixture.token, server: server)
            await server.shutdown()
            #expect(result.status == 403)
        }
    }

    // MARK: - Agent-Scoped Key Confinement (by key origin)

    /// Builds a validator that knows Alice's master + one derived agent, and an
    /// agent-scoped token for that agent. With `workspaceMinted`, the token's
    /// nonce is registered in the host's workspace-key index (what the
    /// Workspaces redeem does) so the gate applies the strict allowlist;
    /// otherwise it is classified as a legacy `/pair` / invite key.
    private static func agentScopedFixture(
        workspaceMinted: Bool = false
    ) throws -> (validator: APIKeyValidator, token: String, agent: String, nonce: String) {
        let agent = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 3)
        let agentKey = AgentKey.derive(masterKey: TestKeys.alicePrivateKey, index: 3)
        let validator = APIKeyValidator(
            agentAddresses: [agent],
            masterAddress: TestKeys.aliceAddress,
            effectiveWhitelist: [TestKeys.aliceAddress.lowercased(), agent.lowercased()],
            revocationSnapshot: RevocationSnapshot(revokedKeys: [], counterThresholds: [:]),
            hasKeys: true
        )
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let token = try TokenBuilder.build(privateKey: agentKey, iss: agent, aud: agent, nonce: nonce)
        if workspaceMinted {
            WorkspaceAgentAccessHost.shared.nonceIndex.insert(nonce)
        }
        return (validator, token, agent, nonce)
    }

    private static func send(
        _ method: String, _ path: String, token: String, server: AuthTestServer, body: Data? = nil
    ) async throws -> (status: Int, body: String) {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // URLSession refuses a GET/DELETE carrying a body (-1103), so only
        // attach it to methods that actually send one.
        if let body, method != "GET", method != "DELETE" {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: request)
        return ((resp as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
    }

    /// A workspace-minted agent-scoped key used to reach every Bearer-gated
    /// route while the owner has NOT shared inference (the default). The gate
    /// confines it: enumeration, memory writes, tool execution, and server
    /// administration 403 as `agent_scope_denied`; the inference routes 403 as
    /// `peer_inference_disabled`; the teammate client's `/models` probe still
    /// answers 200 — with an empty catalog, so the peer connects for Mode 2
    /// without seeing anything to run inference on.
    @Test func workspaceKey_isConfinedToItsAgentSurface() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: true)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(fixture.nonce) }
        let server = try await startAuthTestServer(validator: fixture.validator)
        defer { Task { await server.shutdown() } }

        let allowed = try await Self.send("GET", "/v1/models", token: fixture.token, server: server)
        #expect(allowed.status == 200)
        let catalog = try JSONDecoder().decode(ModelsResponse.self, from: Data(allowed.body.utf8))
        #expect(catalog.data.isEmpty, "peer must see an empty catalog while sharing is off: \(allowed.body)")

        let scopeDenied: [(String, String)] = [
            ("GET", "/agents"),
            ("GET", "/v1/agents"),
            ("POST", "/memory/ingest"),
            ("POST", "/memory/context"),
            ("POST", "/mcp/call"),
            ("GET", "/mcp/tools"),
            ("GET", "/admin/runtime-settings"),
            ("PUT", "/admin/runtime-settings"),
            ("GET", "/admin/cache-stats"),
            ("GET", "/v1/tasks/not-a-task"),
        ]
        for (method, path) in scopeDenied {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("agent_scope_denied"), "\(method) \(path): \(result.body)")
        }
        let inferenceDenied: [(String, String)] = [
            ("POST", "/v1/chat/completions"),
            ("POST", "/v1/embeddings"),
            ("POST", "/v1/images/generations"),
        ]
        for (method, path) in inferenceDenied {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("peer_inference_disabled"), "\(method) \(path): \(result.body)")
        }
    }

    /// Owner opted in: a workspace key now reaches `POST /chat/completions`
    /// (Mode 1 against a teammate's host) and the catalog is real — but the
    /// rest of the strict allowlist is unchanged.
    @Test func workspaceKey_gainsOnlyChatCompletionsWhenOwnerShares() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: true)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(fixture.nonce) }
        let server = try await startAuthTestServer(validator: fixture.validator, peerInferenceSharing: true)
        defer { Task { await server.shutdown() } }

        // `{}` is not a valid chat request; the point is that the gate no
        // longer turns it away (whatever the handler answers is not a 403).
        let chat = try await Self.send(
            "POST", "/v1/chat/completions", token: fixture.token, server: server, body: Data("{}".utf8)
        )
        #expect(
            chat.status != 403,
            "chat/completions must reach the handler when sharing: \(chat.status) \(chat.body)"
        )

        let stillDenied: [(String, String)] = [
            ("POST", "/v1/embeddings"),
            ("POST", "/v1/images/generations"),
            ("GET", "/agents"),
            ("POST", "/mcp/call"),
        ]
        for (method, path) in stillDenied {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("agent_scope_denied"), "\(method) \(path): \(result.body)")
        }
    }

    /// A legacy `/pair` / invite key (not in the workspace-key index) keeps
    /// reaching the agent routes existing paired peers use and is never
    /// handed an `agent_scope_denied` for them. `/admin/*` is closed, and the
    /// inference routes — including raw `/chat/completions` (Mode 1) — are
    /// closed as `peer_inference_disabled` until the owner shares.
    @Test func legacyPairingKey_keepsItsAgentSurfaceExceptServerAdministration() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: false)
        let server = try await startAuthTestServer(validator: fixture.validator)
        defer { Task { await server.shutdown() } }

        // Reaches the handler (whatever the handler says about an empty
        // body, it is not the gate's 403).
        let stillOpen: [(String, String)] = [
            ("GET", "/v1/models"),
            ("GET", "/api/tags"),
            ("GET", "/agents"),
            ("GET", "/mcp/tools"),
        ]
        for (method, path) in stillOpen {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(
                !(result.status == 403),
                "\(method) \(path) must not be gate-denied for a legacy key: \(result.status) \(result.body)"
            )
        }
        // The catalogs answer, but empty, while sharing is off.
        let models = try await Self.send("GET", "/v1/models", token: fixture.token, server: server)
        let parsedModels = try JSONDecoder().decode(ModelsResponse.self, from: Data(models.body.utf8))
        #expect(parsedModels.data.isEmpty, "\(models.body)")
        let tags = try await Self.send("GET", "/api/tags", token: fixture.token, server: server)
        let tagsObject = try JSONSerialization.jsonObject(with: Data(tags.body.utf8)) as? [String: Any]
        #expect((tagsObject?["models"] as? [Any])?.isEmpty == true, "\(tags.body)")

        for (method, path) in [("POST", "/v1/chat/completions"), ("POST", "/v1/embeddings")] {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("peer_inference_disabled"), "\(method) \(path): \(result.body)")
        }

        for (method, path) in [("GET", "/admin/runtime-settings"), ("PUT", "/admin/runtime-settings"), ("GET", "/admin/cache-stats"),
        ] {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("agent_scope_denied"), "\(method) \(path): \(result.body)")
        }
    }

    /// Owner opted in: a legacy key regains raw inference (`/chat/completions`,
    /// `/embeddings` reach their handlers) while `/admin/*` stays closed.
    @Test func legacyPairingKey_regainsInferenceWhenOwnerShares() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: false)
        let server = try await startAuthTestServer(validator: fixture.validator, peerInferenceSharing: true)
        defer { Task { await server.shutdown() } }

        for (method, path) in [("POST", "/v1/chat/completions"), ("POST", "/v1/embeddings")] {
            let result = try await Self.send(
                method, path, token: fixture.token, server: server, body: Data("{}".utf8)
            )
            #expect(
                result.status != 403,
                "\(method) \(path) must reach the handler when sharing: \(result.status) \(result.body)"
            )
        }
        let admin = try await Self.send("GET", "/admin/runtime-settings", token: fixture.token, server: server)
        #expect(admin.status == 403 && admin.body.contains("agent_scope_denied"), "\(admin.body)")
    }

    /// The owner's own key never sees the peer gate. With sharing off and
    /// loopback trust off, the master-scoped key gets the real catalog —
    /// whatever this machine exposes, so it is compared against a
    /// loopback-trusted read rather than pinned — while the agent-scoped key
    /// gets nothing. (Test servers are serialized by `HTTPServerTestLock`, so
    /// the loopback-trusted reference read runs on its own server first.)
    @Test func masterScopedKey_isNotSubjectToThePeerCatalogGate() async throws {
        func catalog(_ body: String) throws -> [String] {
            try JSONDecoder().decode(ModelsResponse.self, from: Data(body.utf8)).data.map(\.id)
        }
        let fixture = try Self.agentScopedFixture(workspaceMinted: false)

        let trusted = try await startAuthTestServer(validator: fixture.validator, trustLoopback: true)
        let (loopbackData, loopbackResp) = try await URLSession.shared.data(
            from: URL(string: "http://\(trusted.host):\(trusted.port)/v1/models")!
        )
        await trusted.shutdown()
        #expect((loopbackResp as? HTTPURLResponse)?.statusCode == 200)
        let reference = try catalog(String(decoding: loopbackData, as: UTF8.self))

        let server = try await startAuthTestServer(validator: fixture.validator)
        defer { Task { await server.shutdown() } }
        let master = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey, iss: TestKeys.aliceAddress, aud: TestKeys.aliceAddress
        )
        let owner = try await Self.send("GET", "/v1/models", token: master, server: server)
        #expect(owner.status == 200)
        #expect(try catalog(owner.body) == reference)

        let peer = try await Self.send("GET", "/v1/models", token: fixture.token, server: server)
        #expect(peer.status == 200)
        #expect(try catalog(peer.body).isEmpty, "\(peer.body)")
    }

    /// The same routes stay open to a master-scoped key (unchanged contract),
    /// including `PUT /admin/runtime-settings` from a relayed (non-loopback)
    /// origin — remote automation with the owner's key is not disrupted.
    @Test func masterScopedKey_isNotConfinedByRoutePolicy() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let token = try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey, iss: TestKeys.aliceAddress, aud: TestKeys.aliceAddress
        )
        let agents = try await Self.send("GET", "/agents", token: token, server: server)
        #expect(agents.status == 200)
        let settings = try await Self.send("GET", "/admin/runtime-settings", token: token, server: server)
        #expect(settings.status == 200)

        var relayedPut = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/admin/runtime-settings")!)
        relayedPut.httpMethod = "PUT"
        relayedPut.httpBody = Data("{}".utf8)
        relayedPut.setValue("application/json", forHTTPHeaderField: "Content-Type")
        relayedPut.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        relayedPut.setValue("1", forHTTPHeaderField: HTTPHandler.relayOriginHeaderName)
        let (putData, putResp) = try await URLSession.shared.data(for: relayedPut)
        let putStatus = (putResp as? HTTPURLResponse)?.statusCode ?? -1
        // The handler decides what to do with `{}` (validation), but the gate
        // must not turn the owner away.
        #expect(putStatus != 403 && putStatus != 401, "\(putStatus) \(String(decoding: putData, as: UTF8.self))")
    }

    /// `X-Osaurus-Agent-Id` naming an agent other than the key's own is refused
    /// at the gate for every agent-scoped key, so a paired peer can't persist
    /// into (or act as) another agent through `/chat/completions`, `/memory/*`
    /// or `/mcp/call`. Naming its own agent passes through. Exercised with the
    /// owner sharing inference so `/chat/completions` reaches the header check
    /// rather than the (earlier) `peer_inference_disabled` gate.
    @Test func agentScopedKey_cannotNameAnotherAgentInHeader() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: false)
        let mine = UUID()
        let theirs = UUID()
        let theirAddress = try AgentKey.deriveAddress(masterKey: TestKeys.alicePrivateKey, index: 4)
        let addresses = [mine: fixture.agent, theirs: theirAddress]
        let server = try await startAuthTestServer(
            validator: fixture.validator,
            peerInferenceSharing: true,
            agentAddresses: addresses
        )
        defer { Task { await server.shutdown() } }

        func send(agentHeader: String) async throws -> (status: Int, body: String) {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/v1/chat/completions")!)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(fixture.token)", forHTTPHeaderField: "Authorization")
            request.setValue(agentHeader, forHTTPHeaderField: "X-Osaurus-Agent-Id")
            let (data, resp) = try await URLSession.shared.data(for: request)
            return ((resp as? HTTPURLResponse)?.statusCode ?? -1, String(decoding: data, as: UTF8.self))
        }

        let foreign = try await send(agentHeader: theirs.uuidString)
        #expect(foreign.status == 403, "\(foreign.status) \(foreign.body)")
        #expect(foreign.body.contains("X-Osaurus-Agent-Id"), "\(foreign.body)")

        let own = try await send(agentHeader: mine.uuidString)
        #expect(!(own.status == 403 && own.body.contains("agent_scope_denied")), "\(own.status) \(own.body)")
    }

    /// `/tasks/{id}` is reachable, but only for the task's creator: an
    /// agent-scoped key (either origin) that did not dispatch the task is
    /// refused.
    @Test func agentScopedKey_cannotTouchForeignTasks() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: false)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(fixture.nonce) }
        let server = try await startAuthTestServer(validator: fixture.validator)
        defer { Task { await server.shutdown() } }

        let foreign = UUID()
        HTTPHandler.DispatchTaskOwnership.shared.record(taskId: foreign, audience: "0x000000000000000000000000000000000000beef",
            keyNonce: "other")
        defer { HTTPHandler.DispatchTaskOwnership.shared.removeAll() }

        for (method, suffix) in [("GET", ""), ("DELETE", ""), ("POST", "/clarify")] {
            let result = try await Self.send(
                method, "/v1/tasks/\(foreign.uuidString)\(suffix)", token: fixture.token, server: server,
                body: Data(#"{"response":"x"}"#.utf8)
            )
            #expect(result.status == 403, "\(method) tasks\(suffix) returned \(result.status)")
            #expect(result.body.contains("did not create"), "\(result.body)")
        }

        // A task it created itself is reachable (404: nothing is actually running).
        let own = UUID()
        HTTPHandler.DispatchTaskOwnership.shared.record(taskId: own, audience: fixture.agent, keyNonce: fixture.nonce)
        let ownResult = try await Self.send("GET", "/v1/tasks/\(own.uuidString)", token: fixture.token, server: server)
        #expect(ownResult.status == 404)
    }

    // MARK: - Local callers (`LocalAPIKeyPolicy`)

    private struct LocalResult {
        let status: Int
        let body: String
        let allowOrigin: String?
    }

    private static func sendLocal(
        _ method: String,
        _ path: String,
        server: AuthTestServer,
        token: String? = nil,
        origin: String? = nil,
        headers: [String: String] = [:]
    ) async throws -> LocalResult {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if method == "POST" {
            request.httpBody = Data("{}".utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: request)
        let http = resp as? HTTPURLResponse
        return LocalResult(
            status: http?.statusCode ?? -1,
            body: String(decoding: data, as: UTF8.self),
            allowOrigin: http?.value(forHTTPHeaderField: "Access-Control-Allow-Origin")
        )
    }

    private static func aliceMasterToken() throws -> String {
        try TokenBuilder.build(
            privateKey: TestKeys.alicePrivateKey, iss: TestKeys.aliceAddress, aud: TestKeys.aliceAddress
        )
    }

    private static let lockedLocalRoutes: [(String, String)] = [
        ("GET", "/agents"),
        ("GET", "/v1/agents"),
        ("POST", "/agents/00000000-0000-0000-0000-000000000001/run"),
        ("GET", "/sessions"),
        ("GET", "/attention"),
        ("GET", "/workflows"),
        ("POST", "/memory/ingest"),
        ("GET", "/mcp/tools"),
        ("POST", "/mcp/call"),
        ("GET", "/admin/config/schema"),
        ("GET", "/admin/runtime-settings"),
        ("POST", "/admin/import/plan"),
        ("GET", "/conversations/00000000-0000-0000-0000-000000000001/events"),
        ("DELETE", "/tasks/00000000-0000-0000-0000-000000000001"),
    ]

    /// With loopback trusted, a caller on this Mac with no credentials keeps
    /// the inference routes, with `*` CORS for a local web UI, and nothing else.
    @Test func keylessLoopbackReachesOnlyTheOpenRoutes() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }

        for (method, path) in Self.lockedLocalRoutes {
            let result = try await Self.sendLocal(method, path, server: server)
            #expect(result.status == 401, "\(method) \(path) returned \(result.status): \(result.body)")
            #expect(result.body.contains("authentication_error"), "\(method) \(path): \(result.body)")
        }
        for path in ["/health", "/v1/models", "/api/tags", "/mcp/health"] {
            let result = try await Self.sendLocal("GET", path, server: server)
            #expect(result.status == 200, "\(path) returned \(result.status)")
        }
        let browser = try await Self.sendLocal("GET", "/v1/models", server: server, origin: "https://any.example")
        #expect(browser.status == 200)
        #expect(browser.allowOrigin == "*")
    }

    @Test func noKeysConfigured_explains401() async throws {
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true)
        defer { Task { await server.shutdown() } }

        let result = try await Self.sendLocal("GET", "/agents", server: server)
        #expect(result.status == 401)
        #expect(result.body.contains("No access keys configured"))
    }

    /// An owner key keeps the full local surface, including plaintext
    /// `/agents/{id}/run` (no 426).
    @Test func ownerKeyKeepsLocalBehavior() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let token = try Self.aliceMasterToken()

        for path in ["/agents", "/mcp/tools", "/admin/config/schema"] {
            let result = try await Self.sendLocal("GET", path, server: server, token: token)
            #expect(result.status == 200, "\(path) returned \(result.status): \(result.body)")
        }
        // Past the gate: the import endpoint itself rejects the request.
        let importPlan = try await Self.sendLocal("POST", "/admin/import/plan", server: server, token: token)
        #expect(importPlan.status == 400, "\(importPlan.status): \(importPlan.body)")
        #expect(importPlan.body.contains("bundle_path"), "\(importPlan.body)")
    }

    /// The routes only the 6-digit-paired iPhone called are gone: an owner
    /// gets 404 for them, not chat history.
    @Test func removedPhoneRoutesAreNotFoundForTheOwner() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let token = try Self.aliceMasterToken()

        for (method, path) in [
            ("GET", "/sessions"), ("GET", "/sessions/00000000-0000-0000-0000-000000000001"),
            ("DELETE", "/sessions/00000000-0000-0000-0000-000000000001"), ("GET", "/projects"),
            ("GET", "/models/picker"), ("GET", "/privacy/reviews"), ("GET", "/config/approvals"),
            ("GET", "/computer-use/prompts"), ("GET", "/secrets/prompts"), ("GET", "/workspaces/agents"),
            ("POST", "/agents"), ("DELETE", "/agents/00000000-0000-0000-0000-000000000001"),
        ] {
            let result = try await Self.sendLocal(method, path, server: server, token: token)
            #expect(result.status == 404 || result.status == 405, "\(method) \(path) returned \(result.status)")
        }
    }

    /// An agent-scoped key on loopback is confined exactly as it is remotely:
    /// the workspace allowlist denies enumeration, tools and import.
    @Test func agentScopedKeyIsConfinedLikeARemoteCaller() async throws {
        let fixture = try Self.agentScopedFixture(workspaceMinted: true)
        defer { WorkspaceAgentAccessHost.shared.nonceIndex.remove(fixture.nonce) }
        let server = try await startAuthTestServer(validator: fixture.validator, trustLoopback: true)
        defer { Task { await server.shutdown() } }

        for (method, path) in [("GET", "/agents"), ("GET", "/mcp/tools"), ("POST", "/mcp/call")] {
            let result = try await Self.sendLocal(method, path, server: server, token: fixture.token)
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("agent_scope_denied"), "\(method) \(path): \(result.body)")
        }
        let importPlan = try await Self.sendLocal("POST", "/admin/import/plan", server: server, token: fixture.token)
        #expect(importPlan.status == 403, "\(importPlan.status): \(importPlan.body)")
    }

    @Test func unlistedBrowserOriginIsRefusedEvenWithKey() async throws {
        let server = try await startAuthTestServer(
            validator: .forAlice(), trustLoopback: true, allowedOrigins: ["https://app.example.com"]
        )
        defer { Task { await server.shutdown() } }
        let token = try Self.aliceMasterToken()

        for (method, path) in Self.lockedLocalRoutes {
            let result = try await Self.sendLocal(
                method, path, server: server, token: token, origin: "https://evil.example"
            )
            #expect(result.status == 403, "\(method) \(path) returned \(result.status)")
            #expect(result.body.contains("browser_origin_refused"), "\(method) \(path): \(result.body)")
            #expect(result.allowOrigin == nil, "\(method) \(path) leaked CORS: \(result.allowOrigin ?? "")")
        }
        // Open routes keep loopback CORS.
        let models = try await Self.sendLocal("GET", "/v1/models", server: server, origin: "https://evil.example")
        #expect(models.status == 200)
        #expect(models.allowOrigin == "*")
    }

    /// The app token does not let a web page through either: the origin is
    /// refused before any credential is looked at.
    @Test func unlistedBrowserOriginIsRefusedEvenWithTheAppToken() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }

        let result = try await Self.sendLocal(
            "GET", "/agents", server: server, origin: "https://evil.example",
            headers: [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]
        )
        #expect(result.status == 403, "\(result.status): \(result.body)")
        #expect(result.body.contains("browser_origin_refused"))
    }

    @Test func listedOriginStillNeedsAKey() async throws {
        let listed = "https://app.example.com"
        let server = try await startAuthTestServer(
            validator: .forAlice(), trustLoopback: true, allowedOrigins: [listed]
        )
        defer { Task { await server.shutdown() } }

        let keyless = try await Self.sendLocal("GET", "/agents", server: server, origin: listed)
        #expect(keyless.status == 401, "\(keyless.status): \(keyless.body)")
        #expect(keyless.allowOrigin == listed)

        let keyed = try await Self.sendLocal(
            "GET", "/agents", server: server, token: try Self.aliceMasterToken(), origin: listed
        )
        #expect(keyed.status == 200, "\(keyed.status): \(keyed.body)")
        #expect(keyed.allowOrigin == listed)
    }

    @Test func wildcardAllowedOriginsExemptsNothing() async throws {
        let server = try await startAuthTestServer(
            validator: .forAlice(), trustLoopback: true, allowedOrigins: ["*"]
        )
        defer { Task { await server.shutdown() } }
        let token = try Self.aliceMasterToken()

        let browser = try await Self.sendLocal(
            "GET", "/agents", server: server, token: token, origin: "https://app.example.com"
        )
        #expect(browser.status == 403, "\(browser.status): \(browser.body)")
        #expect(browser.body.contains("browser_origin_refused"))

        let script = try await Self.sendLocal("GET", "/agents", server: server, token: token)
        #expect(script.status == 200)
        #expect(script.allowOrigin == nil)
    }

    @Test func preflightOnlyAdmitsListedOrigins() async throws {
        let listed = "https://app.example.com"
        let server = try await startAuthTestServer(
            validator: .forAlice(), trustLoopback: true, allowedOrigins: [listed, "*"]
        )
        defer { Task { await server.shutdown() } }
        let preflight = ["Access-Control-Request-Method": "POST", "Access-Control-Request-Headers": "authorization"]

        let unlisted = try await Self.sendLocal(
            "OPTIONS", "/admin/config/apply", server: server, origin: "https://evil.example", headers: preflight
        )
        #expect(unlisted.status == 204)
        #expect(unlisted.allowOrigin == nil)

        let admitted = try await Self.sendLocal(
            "OPTIONS", "/admin/config/apply", server: server, origin: listed, headers: preflight
        )
        #expect(admitted.status == 204)
        #expect(admitted.allowOrigin == listed)

        // An open route's preflight keeps the loopback wildcard.
        let open = try await Self.sendLocal(
            "OPTIONS", "/v1/chat/completions", server: server, origin: "https://evil.example", headers: preflight
        )
        #expect(open.status == 204)
        #expect(open.allowOrigin == "*")
    }

    /// App Intents (`OsaurusLocalClient`) present the in-process app token
    /// instead of a key; a wrong token, or one replayed through the relay,
    /// does not count.
    @Test func appSessionTokenStandsInForAKeyOverLoopbackOnly() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let header = LocalAPIKeyPolicy.appTokenHeaderName

        let app = try await Self.sendLocal(
            "GET", "/agents", server: server, headers: [header: LocalAPIKeyPolicy.appSessionToken]
        )
        #expect(app.status == 200, "\(app.status): \(app.body)")

        let wrong = try await Self.sendLocal("GET", "/agents", server: server, headers: [header: "not-the-token"])
        #expect(wrong.status == 401)

        let relayed = try await Self.sendLocal(
            "GET", "/agents", server: server,
            headers: [header: LocalAPIKeyPolicy.appSessionToken, HTTPHandler.relayOriginHeaderName: "1"]
        )
        #expect(relayed.status == 401)
    }

    @Test func harnessTokenStillReachesMCP() async throws {
        let server = try await startAuthTestServer(validator: .forAlice(), trustLoopback: true)
        defer { Task { await server.shutdown() } }
        let token = HarnessGrantStore.shared.mint(agentId: UUID(), allowsConfigWrites: false)
        defer { HarnessGrantStore.shared.revoke(token) }

        let tools = try await Self.sendLocal("GET", "/mcp/tools", server: server, token: token)
        #expect(tools.status == 200, "\(tools.status): \(tools.body)")
        let agents = try await Self.sendLocal("GET", "/agents", server: server, token: token)
        #expect(agents.status == 403)
        #expect(agents.body.contains("harness_token_scope"))
    }
}

struct LocalAPIKeyPolicyTests {
    @Test func onlyTheInferenceRoutesAreOpen() {
        for (method, path) in [
            (HTTPMethod.GET, "/"), (.GET, "/health"), (.HEAD, "/health"), (.GET, "/models"), (.GET, "/tags"),
            (.GET, "/mcp/health"), (.GET, "/images/models"), (.GET, "/videos/jobs/abc"),
            (.GET, "/admin/cache-stats"), (.POST, "/chat/completions"), (.POST, "/messages"),
            (.POST, "/responses"), (.POST, "/embeddings"), (.POST, "/show"), (.POST, "/images/generations"),
            (.POST, "/audio/transcriptions"),
        ] {
            #expect(LocalAPIKeyPolicy.isOpenLocalRoute(method: method, path: path), "\(method) \(path)")
        }
        for (method, path) in [
            (HTTPMethod.GET, "/agents"), (.GET, "/sessions"), (.GET, "/mcp/tools"), (.POST, "/mcp/call"),
            (.GET, "/attention"), (.GET, "/workflows"), (.POST, "/memory/ingest"), (.GET, "/admin/config/export"),
            (.GET, "/admin/runtime-settings"), (.POST, "/admin/import/apply"), (.GET, "/videos/jobs/"),
            (.GET, "/chat/completions"), (.DELETE, "/models"), (.PUT, "/show"), (.GET, "/healthx"),
            (.OPTIONS, "/models"),
        ] {
            #expect(!LocalAPIKeyPolicy.isOpenLocalRoute(method: method, path: path), "\(method) \(path)")
        }
    }

    @Test func onlyOriginsListedByNameAreExplicitlyAllowed() {
        #expect(LocalAPIKeyPolicy.isExplicitlyAllowedOrigin("https://a.example", allowedOrigins: ["https://a.example"]))
        #expect(!LocalAPIKeyPolicy.isExplicitlyAllowedOrigin("https://a.example", allowedOrigins: ["*"]))
        #expect(!LocalAPIKeyPolicy.isExplicitlyAllowedOrigin("*", allowedOrigins: ["*"]))
        #expect(!LocalAPIKeyPolicy.isExplicitlyAllowedOrigin("null", allowedOrigins: []))
    }

    @Test func appSessionTokenComparesExactly() {
        let token = LocalAPIKeyPolicy.appSessionToken
        #expect(token.count == 64)
        #expect(LocalAPIKeyPolicy.isAppSessionToken(token))
        #expect(!LocalAPIKeyPolicy.isAppSessionToken(nil))
        #expect(!LocalAPIKeyPolicy.isAppSessionToken(""))
        #expect(!LocalAPIKeyPolicy.isAppSessionToken(String(token.dropLast()) + "x"))
    }
}

// MARK: - CLI Access Approval

/// The `osaurus` CLI's approval token (`X-Osaurus-CLI-Token`) and the
/// `POST /cli/access` prompt route.
struct CLIAccessGateTests {
    private func get(
        _ server: AuthTestServer,
        _ path: String,
        headers: [String: String] = [:]
    ) async throws -> Int {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)\(path)")!)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (_, resp) = try await URLSession.shared.data(for: request)
        return (resp as? HTTPURLResponse)?.statusCode ?? -1
    }

    private func askForAccess(
        _ server: AuthTestServer,
        headers: [String: String] = [:]
    ) async throws -> (status: Int, body: [String: Any]) {
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/cli/access")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = Data(#"{"command":"list"}"#.utf8)
        let (data, resp) = try await URLSession.shared.data(for: request)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((resp as? HTTPURLResponse)?.statusCode ?? -1, body)
    }

    @Test func exposedServerRefusesTheCLIWithoutAToken() async throws {
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false)
        defer { Task { await server.shutdown() } }
        #expect(try await get(server, "/v1/models") == 401)
    }

    @Test func approvedTokenStandsInForLoopbackTrust() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "list")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        #expect(try await get(server, "/v1/models", headers: [CLIAccessStore.headerName: token]) == 200)
    }

    @Test func tokenIsIgnoredFromABrowserPage() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "list")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        let status = try await get(
            server, "/v1/models",
            headers: [CLIAccessStore.headerName: token, "Origin": "https://evil.example"]
        )
        #expect(status == 401)
    }

    @Test func tokenIsIgnoredFromTheRelay() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "list")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        let status = try await get(
            server, "/v1/models",
            headers: [CLIAccessStore.headerName: token, HTTPHandler.relayOriginHeaderName: "1"]
        )
        #expect(status == 401)
    }

    @Test func revokedTokenIsRefused() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "list")
        store.revokeAll()
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        #expect(try await get(server, "/v1/models", headers: [CLIAccessStore.headerName: token]) == 401)
    }

    @Test func unknownTokenIsRefused() async throws {
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: false)
        defer { Task { await server.shutdown() } }
        let status = try await get(server, "/v1/models", headers: [CLIAccessStore.headerName: "osc_not-a-real-token"])
        #expect(status == 401)
    }

    @Test func tokenOpensTheLockedRoutes() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "mcp")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        #expect(try await get(server, "/mcp/tools") == 401)
        let status = try await get(server, "/mcp/tools", headers: [CLIAccessStore.headerName: token])
        #expect(status != 401 && status != 403)
    }

    @Test func allowReturnsAWorkingToken() async throws {
        let store = makeTemporaryCLIAccessStore()
        let server = try await startAuthTestServer(
            validator: .empty, trustLoopback: false, cliAccessStore: store,
            cliAccessPrompter: CLIAccessPrompter { label, _, _ in label == "list" ? .allowed : .denied }
        )
        defer { Task { await server.shutdown() } }
        let (status, body) = try await askForAccess(server)
        #expect(status == 200)
        let token = try #require(body["token"] as? String)
        #expect(token.hasPrefix(CLIAccessStore.tokenPrefix))
        #expect(store.list().count == 1)
        #expect(!(store.list().first?.hash.contains(token) ?? true))
        #expect(try await get(server, "/v1/models", headers: [CLIAccessStore.headerName: token]) == 200)
    }

    @Test func denyThenCooldown() async throws {
        let server = try await startAuthTestServer(
            validator: .empty, trustLoopback: false,
            cliAccessPrompter: CLIAccessPrompter { _, _, _ in .denied }
        )
        defer { Task { await server.shutdown() } }
        let first = try await askForAccess(server)
        #expect(first.status == 403)
        #expect(first.body["error"] as? String == "cli_access_denied")
        let second = try await askForAccess(server)
        #expect(second.status == 429)
    }

    @Test func unansweredPromptTimesOutWithoutCooldown() async throws {
        let server = try await startAuthTestServer(
            validator: .empty, trustLoopback: false,
            cliAccessPrompter: CLIAccessPrompter { _, _, _ in .closed }
        )
        defer { Task { await server.shutdown() } }
        #expect(try await askForAccess(server).status == 408)
        #expect(try await askForAccess(server).status == 408)
    }

    @Test func browserPagesCannotRaiseThePrompt() async throws {
        let server = try await startAuthTestServer(
            validator: .empty, trustLoopback: false,
            cliAccessPrompter: CLIAccessPrompter { _, _, _ in
                Issue.record("prompt must not be raised for a browser origin")
                return .allowed
            }
        )
        defer { Task { await server.shutdown() } }
        let (status, _) = try await askForAccess(server, headers: ["Origin": "https://evil.example"])
        #expect(status == 403)
    }

    @Test func relayCannotRaiseThePrompt() async throws {
        let server = try await startAuthTestServer(
            validator: .empty, trustLoopback: false,
            cliAccessPrompter: CLIAccessPrompter { _, _, _ in
                Issue.record("prompt must not be raised for relay traffic")
                return .allowed
            }
        )
        defer { Task { await server.shutdown() } }
        let (status, _) = try await askForAccess(server, headers: [HTTPHandler.relayOriginHeaderName: "1"])
        #expect(status == 403)
    }

    @Test func onlyTheApprovedCLIListsATerminalSessionsApprovals() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "agent")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        let session = "cli-" + UUID().uuidString
        #expect(try await get(server, "/approvals?session=\(session)") == 401, "loopback trust is not enough")
        #expect(
            try await get(server, "/approvals?session=\(session)", headers: [LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]) == 403,
            "the app's token is not the command's approval")
        #expect(
            try await get(server, "/approvals?session=bad id", headers: [CLIAccessStore.headerName: token]) == 403)
        var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/approvals?session=\(session)")!)
        request.setValue(token, forHTTPHeaderField: CLIAccessStore.headerName)
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((body["approvals"] as? [Any])?.isEmpty == true)
    }

    @Test func onlyTheApprovedCLIAnswersForATerminalSession() async throws {
        let store = makeTemporaryCLIAccessStore()
        let token = store.mint(label: "agent")
        let server = try await startAuthTestServer(validator: .empty, trustLoopback: true, cliAccessStore: store)
        defer { Task { await server.shutdown() } }
        func answer(_ headers: [String: String]) async throws -> Int {
            var request = URLRequest(url: URL(string: "http://\(server.host):\(server.port)/approvals/\(UUID())")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            request.httpBody = Data(#"{"decision":"allow_once","session":"cli-12345678"}"#.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? -1
        }
        #expect(try await answer([:]) == 401)
        #expect(try await answer([LocalAPIKeyPolicy.appTokenHeaderName: LocalAPIKeyPolicy.appSessionToken]) == 403)
        #expect(try await answer([CLIAccessStore.headerName: token]) == 404, "approved, but no such card")
    }
}

private func makeTemporaryCLIAccessStore() -> CLIAccessStore {
    CLIAccessStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-access-\(UUID().uuidString).json")
    )
}

// MARK: - Test Server Bootstrap

private struct AuthTestServer {
    let group: MultiThreadedEventLoopGroup
    let channel: Channel
    let lease: HTTPServerTestLease
    let host: String
    let port: Int

    func shutdown() async {
        _ = try? await channel.close()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
    }
}

private func startAuthTestServer(
    validator: APIKeyValidator,
    trustLoopback: Bool = false,
    peerInferenceSharing: Bool = false,
    allowedOrigins: [String] = [],
    cliAccessStore: CLIAccessStore = makeTemporaryCLIAccessStore(),
    cliAccessPrompter: CLIAccessPrompter = CLIAccessPrompter { _, _, _ in .denied },
    agentAddresses: [UUID: String]? = nil
) async throws -> AuthTestServer {
    var config = ServerConfiguration.default
    config.allowedOrigins = allowedOrigins

    let lease = await HTTPServerTestLock.shared.acquire()
    let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    do {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 256)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(
                        HTTPHandler(
                            configuration: config,
                            apiKeyValidator: validator,
                            eventLoop: channel.eventLoop,
                            trustLoopback: trustLoopback,
                            peerInferenceSharingProvider: { peerInferenceSharing },
                            cliAccessStore: cliAccessStore,
                            cliAccessPrompter: cliAccessPrompter,
                            agentAddressProvider: { id in
                                guard let agentAddresses else {
                                    return AgentIdentityRegistry.shared.address(forAgentId: id)
                                }
                                return agentAddresses[id]
                            }
                        )
                    )
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
            .childChannelOption(ChannelOptions.maxMessagesPerRead, value: 16)
            .childChannelOption(ChannelOptions.recvAllocator, value: AdaptiveRecvByteBufferAllocator())

        let ch = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        let port = ch.localAddress?.port ?? 0
        return AuthTestServer(group: group, channel: ch, lease: lease, host: "127.0.0.1", port: port)
    } catch {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            group.shutdownGracefully { _ in cont.resume() }
        }
        await lease.release()
        throw error
    }
}
