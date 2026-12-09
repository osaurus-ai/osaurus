//
//  TEETransportTests.swift
//  osaurusTests
//
//  The v4 encrypted chat envelope (opened as the enclave would), the stream
//  decoder's frame and trailer checks, the plaintext fallback, privacy decoding
//  and receipt verification state.
//

import Foundation
import Testing

@testable import OsaurusCore

struct TEETransportTests {
    private let model = try! TEEReplyKey.generate()
    private let reply = try! TEEReplyKey.generate()

    private var session: TEEChatSession {
        let signer = TEEVerifiedSigner(address: "0x00", publicKey: model.publicKey.dropFirst(), tcbStatus: "UpToDate", advisoryIDs: [])
        return TEEChatSession(
            upstreamModel: "z-ai/glm-5.3-flash",
            attestation: TEEVerifiedAttestation(upstreamModel: "z-ai/glm-5.3-flash", model: signer, verifiedAt: Date()),
            modelPublicKey: Data(model.publicKey.dropFirst())
        )
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: Envelope

    private let plainBody: [String: Any] = [
        "model": "near/glm-5.3-flash",
        "idempotency_key": "turn-1",
        "workspace_context": ["workspace_id": "w1"],
        "max_tokens": 512,
        "temperature": 0.5,
        "stream": true,
        "top_k": 40,
        "chat_template_kwargs": ["enable_thinking": true],
        "tool_choice": "auto",
        "messages": [
            ["role": "system", "content": "Be brief."],
            ["role": "user", "content": [["type": "text", "text": "Hi, I'm Ada"], ["type": "text", "text": "Lovelace"]]],
            [
                "role": "assistant", "content": NSNull(), "reasoning_content": "secret thoughts",
                "tool_calls": [["id": "c1", "type": "function", "function": ["name": "lookup", "arguments": #"{"q":"ada"}"#]]],
            ],
            ["role": "tool", "tool_call_id": "c1", "content": "found"],
        ],
        "tools": [["type": "function", "function": ["name": "lookup", "description": "Look up", "parameters": ["type": "object"]]]],
    ]

    private struct Sealed {
        let envelope: [String: Any]
        let e2ee: [String: Any]
        let upstream: [String: Any]
        let inner: [String: Any]
        let wire: String
        let opener: TEEResponseOpener
    }

    /// Builds the envelope, then opens it the way NEAR's enclave would.
    private func seal(_ body: [String: Any]) throws -> Sealed {
        let (envelopeData, upstreamData, opener) = try TEEChatTransport.envelope(
            plainBody: JSONSerialization.data(withJSONObject: body), session: session, reply: reply
        )
        let envelope = try json(envelopeData)
        let e2ee = try #require(envelope["e2ee"] as? [String: Any])
        #expect(e2ee["upstream_body"] as? String == String(decoding: upstreamData, as: UTF8.self))
        let upstream = try json(upstreamData)
        let hex = try #require(upstream["encrypted_request"] as? String)
        let ciphertext = try #require(Data(hexEncoded: hex))
        let aad = TEECipher.requestAAD(
            reply: reply.publicKey, endpoint: TEECipher.chatEndpoint, model: "z-ai/glm-5.3-flash", stream: true
        )
        let opened = try TEECipher.openRequest(ciphertext, modelSecret: model.secret, aad: aad)
        #expect(opened.sharedSecret == opener.sharedSecret)
        #expect(opened.requestNonce == opener.requestNonce)
        return Sealed(
            envelope: envelope, e2ee: e2ee, upstream: upstream, inner: try json(opened.innerJSON),
            wire: String(decoding: envelopeData, as: UTF8.self), opener: opener
        )
    }

    /// The shape `RemoteProviderManager` gives the managed router: no base
    /// path, the `/v1` lives in the chat endpoint.
    static let managedRouterProvider = RemoteProvider(
        name: "Osaurus", host: "router.osaurus.ai", providerProtocol: .https, port: nil, basePath: "",
        authType: .none, providerType: .osaurusRouter)

    @Test func teeRoutesSitBesideTheChatRoute() {
        let provider = Self.managedRouterProvider
        #expect(
            provider.url(for: provider.providerType.chatEndpoint)?.absoluteString
                == "https://router.osaurus.ai/v1/chat/completions")
        #expect(
            TEEChatTransport.teeURL(provider: provider, path: "/attestation")?.absoluteString
                == "https://router.osaurus.ai/v1/tee/attestation")
        #expect(
            TEEChatTransport.teeURL(provider: provider, path: "signature/chatcmpl-9")?.absoluteString
                == "https://router.osaurus.ai/v1/tee/signature/chatcmpl-9")
    }

    @Test func envelopeSealsTheWholeRequest() throws {
        let sealed = try seal(plainBody)
        #expect(sealed.envelope["model"] as? String == "near/glm-5.3-flash")
        #expect(sealed.envelope["idempotency_key"] as? String == "turn-1")
        #expect((sealed.envelope["workspace_context"] as? [String: Any])?["workspace_id"] as? String == "w1")
        #expect(sealed.e2ee["version"] as? Int == 4)
        #expect(sealed.e2ee["signing_algo"] as? String == "ecdsa")
        #expect(sealed.e2ee["client_pub_key"] as? String == reply.publicKey.hexEncodedString)
        #expect(sealed.e2ee["model_pub_key"] as? String == Data(model.publicKey.dropFirst()).hexEncodedString)
        #expect(sealed.e2ee["max_tokens"] as? Int == 512)
        #expect(Set(sealed.upstream.keys) == ["model", "stream", "encrypted_request"])
        #expect(sealed.upstream["model"] as? String == "z-ai/glm-5.3-flash")
        #expect(sealed.upstream["stream"] as? Bool == true)

        let inner = sealed.inner
        #expect(Set(inner.keys) == ["model", "messages", "stream", "stream_options", "max_tokens", "temperature", "tools", "tool_choice"])
        #expect(inner["model"] as? String == "z-ai/glm-5.3-flash")
        #expect(inner["max_tokens"] as? Int == 512)
        #expect((inner["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true)
        let messages = try #require(inner["messages"] as? [[String: Any]])
        #expect(messages[0]["content"] as? String == "Be brief.")
        #expect((messages[1]["content"] as? [[String: Any]])?.first?["text"] as? String == "Hi, I'm Ada")
        #expect(messages[2]["reasoning_content"] == nil)
        #expect((messages[2]["tool_calls"] as? [[String: Any]])?.first?["id"] as? String == "c1")
        #expect(messages[3]["tool_call_id"] as? String == "c1")
        #expect(((inner["tools"] as? [[String: Any]])?.first?["function"] as? [String: Any])?["description"] as? String == "Look up")

        // Nothing from the prompt, the tools or the sampling settings is readable on the wire.
        for leak in ["Ada", "Be brief", "lookup", "Look up", "secret thoughts", "found", "enable_thinking", "temperature", "tool_choice"] {
            #expect(!sealed.wire.contains(leak), "\(leak) leaked")
        }
    }

    @Test func envelopeDefaultsAndClampsMaxTokens() throws {
        var body = plainBody
        body["max_tokens"] = nil
        var sealed = try seal(body)
        #expect(sealed.e2ee["max_tokens"] as? Int == TEEChatTransport.defaultMaxTokens)
        #expect(sealed.inner["max_tokens"] as? Int == TEEChatTransport.defaultMaxTokens)
        body["max_tokens"] = 10_000_000
        sealed = try seal(body)
        #expect(sealed.e2ee["max_tokens"] as? Int == TEEChatTransport.maxTokensCap)
        #expect(sealed.inner["max_tokens"] as? Int == TEEChatTransport.maxTokensCap)
    }

    @Test func envelopeCarriesImagesSchemasAndForcedTools() throws {
        var body = plainBody
        body["messages"] = [["role": "user", "content": [["type": "image_url", "image_url": ["url": "data:image/png;base64,QUJD"]]]]]
        body["response_format"] = ["type": "json_schema", "json_schema": ["name": "Patient"]]
        body["tool_choice"] = ["type": "function", "function": ["name": "lookup"]]
        let sealed = try seal(body)
        #expect((sealed.inner["response_format"] as? [String: Any])?["type"] as? String == "json_schema")
        #expect((sealed.inner["tool_choice"] as? [String: Any])?["type"] as? String == "function")
        #expect(((sealed.inner["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])?.first?["type"] as? String == "image_url")
        for leak in ["Patient", "image_url", "json_schema"] { #expect(!sealed.wire.contains(leak)) }
    }

    @Test func eligibility() throws {
        let decoder = JSONDecoder()
        func model(_ privacy: String) throws -> OsaurusRouterModel {
            try decoder.decode(OsaurusRouterModel.self, from: Data("""
                {"id":"near/glm","provider":"nearai","context_length":1,"input_micro_per_mtok":"1","output_micro_per_mtok":"1",
                 "input_display":"","output_display":"","stale":false\(privacy)}
                """.utf8))
        }
        let e2ee = try model(#","privacy":{"level":"tee","e2ee":{"version":4,"signing_algo":"ecdsa","upstream_model":"z-ai/glm"}}"#)
        #expect(TEEChatTransport.isEligible(model: e2ee))
        #expect(!TEEChatTransport.isEligible(model: try model(#","privacy":{"level":"tee"}"#)))
        #expect(!TEEChatTransport.isEligible(model: try model("")))
        let v3 = try model(#","privacy":{"level":"tee","e2ee":{"version":3,"signing_algo":"ecdsa","upstream_model":"z"}}"#)
        #expect(!TEEChatTransport.isEligible(model: v3))
        let ed = try model(#","privacy":{"level":"tee","e2ee":{"version":4,"signing_algo":"ed25519","upstream_model":"z"}}"#)
        #expect(!TEEChatTransport.isEligible(model: ed))
        #expect(e2ee.privacyLevel == .tee)
        #expect(try model(#","privacy":{"level":"quantum"}"#).privacyLevel == .standard)
        #expect(try model("").privacyLevel == .standard)
    }

    /// Insights labels a Router turn by the route it takes: `/v1/tee/…` for an
    /// encrypted model, `/v1/chat/completions` otherwise.
    @Test func encryptedRouteFollowsTheCatalog() throws {
        let e2ee = try JSONDecoder().decode(OsaurusRouterModel.self, from: Data("""
            {"id":"near/glm","provider":"nearai","context_length":1,"input_micro_per_mtok":"1","output_micro_per_mtok":"1",
             "input_display":"","output_display":"","stale":false,
             "privacy":{"level":"tee","e2ee":{"version":4,"signing_algo":"ecdsa","upstream_model":"z-ai/glm"}}}
            """.utf8))
        let provider = Self.managedRouterProvider
        TEEChatTransport.noteCatalog(["near/glm": e2ee])
        defer { TEEChatTransport.noteCatalog([:]) }

        #expect(TEEChatTransport.wouldEncrypt(provider: provider, model: "osaurus/near/glm", encryptedChatEnabled: true))
        #expect(TEEChatTransport.wouldEncrypt(provider: provider, model: "near/glm", encryptedChatEnabled: true))
        #expect(!TEEChatTransport.wouldEncrypt(provider: provider, model: "osaurus/near/glm", encryptedChatEnabled: false))
        #expect(!TEEChatTransport.wouldEncrypt(provider: provider, model: "osaurus/other", encryptedChatEnabled: true))
        TEEChatTransport.$plaintextOnly.withValue(true) {
            #expect(!TEEChatTransport.wouldEncrypt(provider: provider, model: "osaurus/near/glm", encryptedChatEnabled: true))
        }

        let service = RemoteProviderService(provider: provider, models: ["near/glm", "other"], resolvedHeaders: [:])
        let plain = try #require(ChatEngine.remoteConnectionInfo(for: service, runAsRemoteAgent: false, model: "osaurus/other"))
        #expect(plain.path == "/v1/chat/completions")
        #expect(plain.info.remoteEndpoint == "https://router.osaurus.ai/v1/chat/completions")
        if OsaurusRouter.isEncryptedChatEnabled {
            let sealed = try #require(ChatEngine.remoteConnectionInfo(for: service, runAsRemoteAgent: false, model: "osaurus/near/glm"))
            #expect(sealed.path == "/v1/tee/chat/completions")
            #expect(sealed.info.remoteEndpoint == "https://router.osaurus.ai/v1/tee/chat/completions")
        }
    }

    // MARK: Stream decoder

    /// The enclave side of one response run.
    private struct Enclave {
        let opener: TEEResponseOpener
        let salt = try! TEECipher.randomBytes(16)
        var seq: UInt64 = 0

        mutating func frame(_ json: [String: Any], _ kind: TEECipher.FrameKind, key: String, outer: String = #""id":"chatcmpl-1","#) throws -> String {
            let aad = TEECipher.responseAAD(
                reply: opener.reply, requestNonce: opener.requestNonce, salt: salt, endpoint: TEECipher.chatEndpoint,
                stream: true, kind: kind, seq: seq, isFinal: kind != .streamEvent
            )
            let responseKey = TEECipher.responseKey(
                sharedSecret: opener.sharedSecret, salt: salt, reply: opener.reply, requestNonce: opener.requestNonce
            )
            let blob = try TEECipher.sealResponse(
                json: JSONSerialization.data(withJSONObject: json), key: responseKey, salt: salt, aad: aad
            )
            seq += 1
            return "data: {\(outer)\"\(key)\":\"\(blob.hexEncodedString)\"}\n\n"
        }

        mutating func event(_ json: [String: Any]) throws -> String { try frame(json, .streamEvent, key: "encrypted_event") }
        mutating func end() throws -> String { try frame(["chunk_count": seq], .streamEnd, key: "encrypted_end") }
        mutating func abort(_ message: String) throws -> String {
            try frame(["chunk_count": seq, "error": ["message": message, "type": "upstream_error", "code": 502]], .streamAbort, key: "encrypted_abort")
        }
    }

    private func pair() throws -> (TEEStreamDecoder, Enclave) {
        let opener = try seal(plainBody).opener
        return (TEEStreamDecoder(opener: opener, requestBody: Data("req".utf8)), Enclave(opener: opener))
    }

    private static var contentChunk: [String: Any] {
        [
            "id": "chatcmpl-1", "choices": [["index": 0, "delta": ["role": "assistant", "content": "Hello Ada"]]],
        ]
    }
    private static var toolChunk: [String: Any] {
        [
            "id": "chatcmpl-1",
            "choices": [["index": 0, "delta": ["tool_calls": [["index": 0, "id": "c1", "type": "function", "function": ["name": "lookup", "arguments": #"{"q":1}"#]]]]]],
        ]
    }
    private static var usageChunk: [String: Any] {
        [
            "id": "chatcmpl-1", "choices": [], "usage": ["prompt_tokens": 3, "completion_tokens": 2],
        ]
    }

    private func nearStream(_ enclave: inout Enclave) throws -> String {
        try enclave.event(Self.contentChunk) + enclave.event(Self.toolChunk) + enclave.event(Self.usageChunk)
            + enclave.end() + "data: [DONE]\n\n"
    }

    private func trailer(near: String, extra: String = "", bytes: Int? = nil, sha: String? = nil) -> String {
        let data = Data(near.utf8)
        let summary = """
            {"osaurus":{"request_id":"turn-1","cost_micro":"5","status":"completed","token_source":"provider","input_tokens":3,"output_tokens":2,"privacy":{"level":"e2ee"},"upstream":{"id":"chatcmpl-1","bytes":\(bytes ?? data.count),"sha256":"\(sha ?? TEEReceiptVerifier.sha256Hex(data))"}\(extra)}}
            """
        return "event: osaurus\ndata: \(summary)\n\ndata: [DONE]\n\n"
    }

    /// Feeds `wire` in awkward slices; returns the plaintext SSE events.
    private func decode(_ wire: String, _ decoder: TEEStreamDecoder) throws -> [String] {
        let bytes = Data(wire.utf8)
        var out = Data()
        var i = 0
        while i < bytes.count {
            let end = min(bytes.count, i + 97)
            out.append(try decoder.feed(bytes[i ..< end]))
            i = end
        }
        return String(decoding: out, as: UTF8.self).components(separatedBy: "\n\n").filter { !$0.isEmpty }
    }

    @Test func decoderOpensFramesAndVerifiesTheTrailer() throws {
        var (decoder, enclave) = try pair()
        let near = try nearStream(&enclave)
        let events = try decode(near + trailer(near: near), decoder)
        #expect(events.count == 5)
        let first = try json(Data(events[0].dropFirst(6).utf8))
        let delta = try #require(((first["choices"] as? [[String: Any]])?.first)?["delta"] as? [String: Any])
        #expect(delta["content"] as? String == "Hello Ada")
        let second = try json(Data(events[1].dropFirst(6).utf8))
        let call = try #require(((((second["choices"] as? [[String: Any]])?.first)?["delta"] as? [String: Any])?["tool_calls"] as? [[String: Any]])?.first)
        #expect((call["function"] as? [String: Any])?["arguments"] as? String == #"{"q":1}"#)
        #expect((try json(Data(events[2].dropFirst(6).utf8))["usage"] as? [String: Any])?["prompt_tokens"] as? Int == 3)
        #expect(events[3].hasPrefix(#"data: {"osaurus":"#))
        #expect(events[4] == "data: [DONE]")
        #expect(decoder.producedOutput)
        try decoder.verifyCompleted()

        let completion = try #require(decoder.takeCompletion())
        #expect(completion.upstreamId == "chatcmpl-1")
        #expect(completion.requestId == "turn-1")
        #expect(completion.responseBytes == Data(near.utf8))
        #expect(completion.requestBody == Data("req".utf8))
        #expect(decoder.takeCompletion() == nil)
    }

    @Test func decoderAcceptsTheSeparatorAfterAMidEventCut() throws {
        var (decoder, enclave) = try pair()
        let near = String(try nearStream(&enclave).dropLast())
        let events = try decode(near + "\n\n" + trailer(near: near), decoder)
        #expect(events.last == "data: [DONE]")
        #expect(decoder.takeCompletion()?.responseBytes == Data(near.utf8))
    }

    @Test func decoderCatchesTruncation() throws {
        // The router cuts NEAR's stream after two events: no authenticated end.
        var (decoder, enclave) = try pair()
        let near = try enclave.event(Self.contentChunk) + enclave.event(Self.toolChunk)
        #expect(throws: TEETransportError.streamFailed("the encrypted stream ended without its authenticated end")) {
            _ = try decode(near + trailer(near: near), decoder)
        }
        // A forged [DONE] before the end frame.
        var (forged, enclave2) = try pair()
        let early = try enclave2.event(Self.contentChunk) + "data: [DONE]\n\n"
        #expect(throws: TEETransportError.streamFailed("the encrypted stream ended without its authenticated end")) {
            _ = try decode(early, forged)
        }
        _ = forged
        // An end frame that commits to more chunks than arrived.
        var (short, enclave3) = try pair()
        _ = try enclave3.event(Self.contentChunk)
        let skipped = try enclave3.event(Self.toolChunk) + enclave3.end()
        #expect(throws: TEETransportError.fallback("a response frame did not authenticate")) { _ = try decode(skipped, short) }
        _ = short
    }

    @Test func decoderRejectsReorderedAndPlaintextFrames() throws {
        var (decoder, enclave) = try pair()
        let first = try enclave.event(Self.contentChunk)
        let second = try enclave.event(Self.toolChunk)
        #expect(throws: TEETransportError.fallback("a response frame did not authenticate")) { _ = try decode(second + first, decoder) }

        for wire in [
            #"data: {"choices":[{"delta":{"content":"plain text"}}]}"# + "\n\n",
            #"data: {"id":"x","error":{"message":"boom"}}"# + "\n\n",
            "data: not json\n\n",
        ] {
            let (fresh, _) = try pair()
            #expect(throws: TEETransportError.self) { _ = try decode(wire, fresh) }
        }
        let (named, _) = try pair()
        #expect(throws: TEETransportError.fallback("unauthenticated stream event")) {
            _ = try decode("event: error\ndata: {\"error\":{\"message\":\"x\"}}\n\n", named)
        }
        // Plaintext beside the ciphertext is refused too.
        var (mixed, enclave2) = try pair()
        let smuggled = try enclave2.frame(Self.contentChunk, .streamEvent, key: "encrypted_event", outer: #""choices":[],"#)
        #expect(throws: TEETransportError.fallback("plaintext in the encrypted stream")) { _ = try decode(smuggled, mixed) }
        _ = mixed
    }

    @Test func decoderRejectsTrailerMismatches() throws {
        var (_, enclave) = try pair()
        let near = try nearStream(&enclave)
        for wire in [
            near + trailer(near: near, sha: String(repeating: "0", count: 64)),
            near + trailer(near: near, bytes: 10),
            near + "data: {\"choices\":[]}\n\n" + trailer(near: near),
        ] {
            let decoder = TEEStreamDecoder(opener: enclave.opener, requestBody: Data())
            #expect(throws: TEETransportError.self) { _ = try decode(wire, decoder) }
        }
        let early = TEEStreamDecoder(opener: enclave.opener, requestBody: Data())
        #expect(throws: TEETransportError.fallback("the router trailer does not match the relayed bytes")) {
            _ = try decode(trailer(near: "data: x\n\n"), early)
        }
        let late = TEEStreamDecoder(opener: enclave.opener, requestBody: Data())
        #expect(throws: TEETransportError.streamFailed("the relayed bytes do not match the router's hash")) {
            _ = try decode(near + trailer(near: near, sha: String(repeating: "0", count: 64)), late)
        }
    }

    @Test func decoderSurfacesAuthenticatedAborts() throws {
        var (decoder, enclave) = try pair()
        let partial = try enclave.event(Self.contentChunk) + enclave.abort("Upstream request failed")
        #expect(throws: TEETransportError.streamFailed("Upstream request failed")) { _ = try decode(partial, decoder) }

        var (fresh, enclave2) = try pair()
        #expect(throws: TEETransportError.fallback("Upstream request failed")) {
            _ = try decode(try enclave2.abort("Upstream request failed"), fresh)
        }
        _ = fresh
    }

    @Test func decoderErroredTrailer() throws {
        let error = #","error":{"code":"PROVIDER_ERROR","message":"enclave busy"}"#
        let (empty, _) = try pair()
        #expect(throws: TEETransportError.fallback("enclave busy")) {
            _ = try decode(trailer(near: "", extra: error), empty)
        }

        var (partial, enclave) = try pair()
        let near = try enclave.event(Self.contentChunk)
        let events = try decode(near + trailer(near: near, extra: error), partial)
        #expect(events.last?.hasPrefix(#"data: {"osaurus":"#) == true)
        #expect(partial.takeCompletion() == nil)
        #expect(throws: TEETransportError.streamFailed("enclave busy")) { try partial.verifyCompleted() }
        _ = partial
    }

    @Test func decoderNeedsTheTrailer() throws {
        var (decoder, enclave) = try pair()
        _ = try decode(try nearStream(&enclave), decoder)
        #expect(throws: TEETransportError.streamFailed("the stream ended before the router's trailer")) {
            try decoder.verifyCompleted()
        }
        _ = decoder
    }

    @Test func idempotentReplayTrailerOnly() throws {
        let (decoder, _) = try pair()
        let summary = #"{"osaurus":{"request_id":"turn-1","cost_micro":"5","status":"completed","token_source":"provider","input_tokens":3,"output_tokens":2}}"#
        let events = try decode("event: osaurus\ndata: \(summary)\n\ndata: [DONE]\n\n", decoder)
        #expect(events == ["data: \(summary)", "data: [DONE]"])
        #expect(decoder.takeCompletion() == nil)
    }

    // MARK: Fallback

    private static func stream(_ values: [String], then error: Error?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { c in
            for v in values { c.yield(v) }
            c.finish(throwing: error)
        }
    }

    private static func collect(_ stream: AsyncThrowingStream<String, Error>) async -> (values: [String], error: Error?) {
        var values: [String] = []
        do {
            for try await v in stream { values.append(v) }
            return (values, nil)
        } catch { return (values, error) }
    }

    @Test func fallsBackBeforeOutputOnly() async throws {
        let early = TEEChatTransport.withPlaintextFallback(Self.stream([], then: TEETransportError.fallback("no")), session: nil) {
            Self.stream([TEEChatTransport.plaintextOnly ? "plain" : "encrypted"], then: nil)
        }
        let earlyResult = await Self.collect(early)
        #expect(earlyResult.values == ["plain"])
        #expect(earlyResult.error == nil)

        let late = TEEChatTransport.withPlaintextFallback(Self.stream(["a"], then: TEETransportError.fallback("no")), session: nil) {
            Self.stream(["plain"], then: nil)
        }
        let lateResult = await Self.collect(late)
        #expect(lateResult.values == ["a"])
        #expect(lateResult.error as? TEETransportError == .fallback("no"))

        let failed = TEEChatTransport.withPlaintextFallback(Self.stream([], then: TEETransportError.streamFailed("x")), session: nil) {
            Self.stream(["plain"], then: nil)
        }
        #expect(await Self.collect(failed).values.isEmpty)

        let plain = Self.stream(["p"], then: nil)
        #expect(await Self.collect(TEEChatTransport.guarded(plain, session: nil) { Self.stream([], then: nil) }).values == ["p"])
    }

    @Test func fallbackDropsTheCachedAttestation() async throws {
        let upstream = "test/\(UUID().uuidString)"
        let cached = TEEVerifiedAttestation(upstreamModel: upstream, model: session.attestation.model, verifiedAt: Date())
        _ = try await TEEAttestationCache.shared.attestation(for: upstream) { cached }
        let rotated = TEEChatSession(upstreamModel: upstream, attestation: cached, modelPublicKey: session.modelPublicKey)
        let stream = TEEChatTransport.withPlaintextFallback(
            Self.stream([], then: TEETransportError.fallback("decryption failed")), session: rotated
        ) { Self.stream(["plain"], then: nil) }
        #expect(await Self.collect(stream).values == ["plain"])
        let reloaded = try await TEEAttestationCache.shared.attestation(for: upstream) {
            TEEVerifiedAttestation(upstreamModel: upstream, model: cached.model, verifiedAt: Date.distantFuture)
        }
        #expect(reloaded.verifiedAt == Date.distantFuture)
    }

    // MARK: Privacy level on the billing hint

    @Test func summaryPrivacyReachesTheBillingHint() async throws {
        var state = RemoteProviderService.StreamingState(stopSequences: [], trackContent: false)
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        _ = RemoteProviderService.processEventPayload(
            #"{"osaurus":{"request_id":"r","cost_micro":"1","status":"completed","token_source":"provider","input_tokens":1,"output_tokens":1,"privacy":{"level":"e2ee"},"upstream":{"id":"x","bytes":0,"sha256":""}}}"#,
            state: &state, providerType: .osaurusRouter, tools: [], continuation: continuation
        )
        continuation.finish()
        var billing: RouterBillingSummary?
        for try await delta in stream { billing = StreamingBillingHint.decode(delta) ?? billing }
        #expect(billing?.privacyLevel == .e2ee)
        let roundTrip = try JSONDecoder().decode(RouterBillingSummary.self, from: JSONEncoder().encode(try #require(billing)))
        #expect(roundTrip.privacyLevel == .e2ee)
        let legacy = try JSONDecoder().decode(RouterBillingSummary.self, from: Data(
            #"{"costMicro":"1","status":"completed","tokenSource":"provider","inputTokens":1,"outputTokens":1}"#.utf8))
        #expect(legacy.privacyLevel == nil)
    }

    // MARK: Receipt state

    @Test func receiptVerificationState() async throws {
        let signer = try TEEReplyKey.generate()
        let address = "0x" + Keccak256.hash(data: signer.publicKey.dropFirst()).suffix(20).hexEncodedString
        let attestation = TEEVerifiedAttestation(
            upstreamModel: "z-ai/glm-5.3-flash",
            model: TEEVerifiedSigner(address: address, publicKey: Data(count: 64), tcbStatus: "UpToDate", advisoryIDs: []),
            verifiedAt: Date()
        )
        let teeSession = TEEChatSession(upstreamModel: "z-ai/glm-5.3-flash", attestation: attestation, modelPublicKey: Data(count: 64))
        let requestId = "receipt-\(UUID().uuidString)"
        let completion = TEEStreamDecoder.Completion(
            requestId: requestId, upstreamId: "chatcmpl-9", requestBody: Data("req".utf8), responseBytes: Data("resp".utf8))
        let text = "z-ai/glm-5.3-flash:\(TEEReceiptVerifier.sha256Hex(Data("req".utf8))):\(TEEReceiptVerifier.sha256Hex(Data("resp".utf8)))"
        let record = try JSONSerialization.data(withJSONObject: [
            "text": text, "signature": "0x" + (try signEIP191Message(text, privateKey: signer.secret)).hexEncodedString,
        ])
        let provider = Self.managedRouterProvider

        let calls = Counter()
        await TEEVerificationCenter.verifyReceipt(
            completion, session: teeSession, provider: provider,
            fetch: { request in
                let n = calls.increment()
                #expect(request.url?.absoluteString == "https://router.osaurus.ai/v1/tee/signature/chatcmpl-9")
                let status = n == 1 ? 404 : 200
                return (n == 1 ? Data() : record, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            },
            retryDelays: [.milliseconds(1)]
        )
        #expect(calls.value == 2)
        let verified = await TEEVerificationCenter.shared.state(for: requestId)
        #expect(verified == .verified(tcbStatus: "UpToDate", upstreamModel: "z-ai/glm-5.3-flash"))

        let wrongId = "receipt-\(UUID().uuidString)"
        await TEEVerificationCenter.verifyReceipt(
            TEEStreamDecoder.Completion(requestId: wrongId, upstreamId: "chatcmpl-9", requestBody: Data("other".utf8), responseBytes: Data("resp".utf8)),
            session: teeSession, provider: provider,
            fetch: { request in (record, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!) },
            retryDelays: []
        )
        guard case .failed = await TEEVerificationCenter.shared.state(for: wrongId) else {
            Issue.record("a receipt over other bytes must fail")
            return
        }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func increment() -> Int { lock.withLock { n += 1; return n } }
}
