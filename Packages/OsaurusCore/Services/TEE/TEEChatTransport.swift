//
//  TEEChatTransport.swift
//  osaurus
//
//  End-to-end encrypted chat with attested Osaurus Router models (NEAR AI
//  E2EE v4, ECDSA suite). The whole request is sealed to the enclave's attested
//  key, which is checked before anything is sealed to it; the router relays
//  ciphertext it cannot read, and every response frame is authenticated in
//  order. The enclave-signed receipt is checked after the stream
//  (`TEEVerificationCenter`).
//

import Foundation
import os

private let teeLogger = Logger(subsystem: "ai.osaurus", category: "tee")

enum TEETransportError: Error, Equatable, CustomStringConvertible, LocalizedError {
    /// Nothing reached the caller yet, so the turn can be resent on the plaintext
    /// route (through the full Privacy Filter).
    case fallback(String)
    /// Output already streamed, so the turn fails rather than being resent.
    case streamFailed(String)
    /// The request asks for something the model does not offer. Nothing was sent,
    /// and the turn fails rather than leaving the encrypted route.
    case unsupportedRequest(String)

    var description: String {
        switch self {
        case .fallback(let reason): return "encrypted chat unavailable: \(reason)"
        case .streamFailed(let reason): return "The encrypted response failed: \(reason)"
        case .unsupportedRequest(let reason): return reason
        }
    }

    var errorDescription: String? { description }
}

/// An attested enclave key ready to seal one or more turns to.
struct TEEChatSession: Sendable {
    let upstreamModel: String
    let attestation: TEEVerifiedAttestation
    /// 64 bytes, no `04` prefix: the `model_pub_key` the router forwards.
    let modelPublicKey: Data
    /// The router's reasoning contract for this model. The router cannot rewrite
    /// a sealed body, so `reasoning_effort` becomes these upstream fields here.
    var reasoning: OsaurusRouterReasoningControls? = nil
}

enum TEEChatTransport {
    /// Set while resending a turn in plaintext so the retry cannot pick the
    /// encrypted route again.
    @TaskLocal static var plaintextOnly = false

    static let defaultMaxTokens = 16_384
    static let maxTokensCap = 131_072

    static let protocolVersion = 4

    /// OpenAI chat keys sealed into the inner request; router-only keys never reach the enclave.
    private static let innerKeys = [
        "tools", "tool_choice", "parallel_tool_calls", "response_format", "temperature", "top_p", "stop", "seed",
        "presence_penalty", "frequency_penalty", "reasoning_effort", "logprobs", "top_logprobs",
    ]
    private static let messageKeys = ["role", "content", "name", "tool_calls", "tool_call_id"]
    private static let http: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        return URLSession(configuration: config)
    }()

    // MARK: Eligibility

    /// The whole request is sealed, so any turn qualifies once the model speaks this protocol.
    static func isEligible(model: OsaurusRouterModel?) -> Bool {
        model?.privacy?.supportsEncryptedChat == true
    }

    /// Unprefixed ids of the Router models that speak this protocol, for
    /// callers that cannot hop to the main actor for the catalog.
    private static let eligibleModels = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    static func noteCatalog(_ catalog: [String: OsaurusRouterModel]) {
        let ids = Set(catalog.filter { isEligible(model: $0.value) }.keys)
        eligibleModels.withLock { $0 = ids }
    }

    /// Whether a turn on `model` (prefixed or not) takes the encrypted route,
    /// attestation permitting.
    static func wouldEncrypt(
        provider: RemoteProvider, model: String, encryptedChatEnabled: Bool = OsaurusRouter.isEncryptedChatEnabled
    ) -> Bool {
        guard provider.providerType == .osaurusRouter, encryptedChatEnabled, !plaintextOnly else { return false }
        let ids = eligibleModels.withLock { $0 }
        return ids.contains(model) || ids.contains(ModelPickerItemCache.unprefixedRouterModelId(model))
    }

    /// A verified session when this turn can go end-to-end encrypted, nil to use
    /// the plaintext route. Attestation failures are logged and fall back.
    static func session(provider: RemoteProvider, model: String) async -> TEEChatSession? {
        guard provider.providerType == .osaurusRouter, OsaurusRouter.isEncryptedChatEnabled, !plaintextOnly
        else { return nil }
        let metadata = await MainActor.run { RemoteProviderManager.shared.osaurusRouterMetadata(for: model) }
        guard isEligible(model: metadata), let upstreamModel = metadata?.privacy?.e2ee?.upstreamModel
        else { return nil }
        do {
            let attestation = try await TEEAttestationCache.shared.attestation(for: upstreamModel) {
                try await fetchAttestation(provider: provider, model: model, upstreamModel: upstreamModel)
            }
            return TEEChatSession(
                upstreamModel: upstreamModel, attestation: attestation, modelPublicKey: attestation.model.publicKey,
                reasoning: metadata?.reasoning
            )
        } catch {
            teeLogger.error("attestation for \(model, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            await TEEVerificationCenter.shared.setFellBack(true, upstreamModel: upstreamModel)
            return nil
        }
    }

    /// `/tee/<path>` beside the provider's chat route (`…/v1/chat/completions`
    /// gives `…/v1/tee/<path>`). The managed router has an empty base path and
    /// a `/v1`-prefixed chat endpoint, so `provider.url(for:)` alone drops `/v1`.
    static func teeURL(provider: RemoteProvider, path: String) -> URL? {
        let suffix = "/chat/completions"
        guard let chat = provider.url(for: provider.providerType.chatEndpoint)?.absoluteString,
            chat.hasSuffix(suffix)
        else { return nil }
        return URL(string: String(chat.dropLast(suffix.count)) + "/tee" + (path.hasPrefix("/") ? path : "/" + path))
    }

    static func fetchAttestation(
        provider: RemoteProvider,
        model: String,
        upstreamModel: String,
        verifier: TEEAttestationVerifier = TEEAttestationVerifier()
    ) async throws -> TEEVerifiedAttestation {
        let nonce = try TEECipher.randomBytes(32)
        guard let base = teeURL(provider: provider, path: "/attestation"),
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw URLError(.badURL) }
        components.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "nonce", value: nonce.hexEncodedString),
        ]
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try await OsaurusRouterAuthSigner().sign(request: &request)
        let (data, response) = try await http.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw TEETransportError.fallback("attestation unavailable (HTTP \(status))") }
        return try await verifier.verify(report: data, nonce: nonce, upstreamModel: upstreamModel)
    }

    // MARK: Request

    struct PreparedRequest: Sendable {
        let request: URLRequest
        /// The exact `upstream_body` bytes; the receipt's request hash covers them.
        let upstreamBody: Data
        /// Keys the authenticated response frames.
        let opener: TEEResponseOpener
    }

    /// Re-targets a built plaintext router request at `/tee/chat/completions`,
    /// sealing the whole request to the attested enclave key.
    static func prepare(
        plain: URLRequest,
        session: TEEChatSession,
        reply: TEEReplyKey? = nil
    ) async throws -> PreparedRequest {
        let suffix = "/chat/completions"
        guard let body = plain.httpBody, let url = plain.url,
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            components.path.hasSuffix(suffix)
        else { throw TEETransportError.fallback("unexpected plaintext request") }
        components.path = String(components.path.dropLast(suffix.count)) + "/tee" + suffix
        guard let teeURL = components.url else { throw TEETransportError.fallback("unexpected plaintext request") }

        let sealed = try envelope(plainBody: body, session: session, reply: reply ?? TEEReplyKey.generate())
        var request = URLRequest(url: teeURL, timeoutInterval: plain.timeoutInterval)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = sealed.envelope
        try await OsaurusRouterAuthSigner().sign(request: &request, body: sealed.envelope)
        return PreparedRequest(request: request, upstreamBody: sealed.upstreamBody, opener: sealed.opener)
    }

    /// The inner request NEAR's enclave decrypts: the plaintext router body
    /// re-targeted at the upstream model, streaming with usage, router-only keys
    /// dropped. Nothing in it is visible to the router.
    static func innerRequest(plain: [String: Any], session: TEEChatSession) throws -> (json: Data, maxTokens: Int) {
        guard let messages = plain["messages"] as? [[String: Any]], !messages.isEmpty else {
            throw TEETransportError.fallback("unexpected plaintext body")
        }
        let maxTokens = min(
            maxTokensCap,
            max(1, (plain["max_tokens"] ?? plain["max_completion_tokens"]) as? Int ?? defaultMaxTokens)
        )
        var inner: [String: Any] = [
            "model": session.upstreamModel,
            "messages": messages.map { message in message.filter { messageKeys.contains($0.key) } },
            "stream": true,
            "stream_options": ["include_usage": true],
            "max_tokens": maxTokens,
        ]
        for key in innerKeys {
            if let value = plain[key], !(value is NSNull) { inner[key] = value }
        }
        try applyReasoning(to: &inner, contract: session.reasoning)
        return (try JSONSerialization.data(withJSONObject: inner, options: .osaurusCanonical), maxTokens)
    }

    /// Swap `reasoning_effort` for the upstream fields the router's contract names.
    /// An effort the contract does not offer fails the turn: resending it in
    /// plaintext would trade the user's privacy for a settings mismatch.
    static func applyReasoning(to inner: inout [String: Any], contract: OsaurusRouterReasoningControls?) throws {
        guard let contract, let effort = inner["reasoning_effort"] as? String else { return }
        guard let fields = contract.upstream[effort] else {
            let offered = contract.efforts.joined(separator: ", ")
            let model = inner["model"] as? String ?? "This model"
            throw TEETransportError.unsupportedRequest(
                "\(model) does not offer reasoning effort '\(effort)' (offers: \(offered))")
        }
        inner.removeValue(forKey: "reasoning_effort")
        for (key, value) in fields {
            if case .object(let object) = value, let existing = inner[key] as? [String: Any] {
                inner[key] = existing.merging(object.mapValues(\.anyValue)) { _, contractValue in contractValue }
            } else {
                inner[key] = value.anyValue
            }
        }
    }

    /// Builds `{model, idempotency_key, workspace_context, e2ee}`. `upstream_body`
    /// is NEAR's v4 outer body (`model`, `stream`, `encrypted_request`), sent on
    /// unchanged; `max_tokens` is declared in the clear so the router can size the
    /// hold and cap the stream, and the enclave enforces the sealed copy.
    static func envelope(
        plainBody: Data,
        session: TEEChatSession,
        reply: TEEReplyKey
    ) throws -> (envelope: Data, upstreamBody: Data, opener: TEEResponseOpener) {
        guard let plain = try? JSONSerialization.jsonObject(with: plainBody) as? [String: Any],
            let model = plain["model"] as? String
        else { throw TEETransportError.fallback("unexpected plaintext body") }
        let inner = try innerRequest(plain: plain, session: session)
        let sealed = try TEECipher.sealRequest(
            innerJSON: inner.json, modelPublicKey: session.modelPublicKey, reply: reply,
            model: session.upstreamModel, stream: true
        )
        let upstream: [String: Any] = [
            "model": session.upstreamModel,
            "stream": true,
            "encrypted_request": TEECipher.hex(sealed.ciphertext),
        ]
        let upstreamBody = try JSONSerialization.data(withJSONObject: upstream, options: .osaurusCanonical)

        var envelope: [String: Any] = [
            "model": model,
            "e2ee": [
                "version": protocolVersion,
                "signing_algo": "ecdsa",
                "client_pub_key": reply.publicKey.hexEncodedString,
                "model_pub_key": session.modelPublicKey.hexEncodedString,
                "max_tokens": inner.maxTokens,
                "upstream_body": String(decoding: upstreamBody, as: UTF8.self),
            ] as [String: Any],
        ]
        for key in ["idempotency_key", "workspace_context"] {
            if let value = plain[key], !(value is NSNull) { envelope[key] = value }
        }
        let envelopeData = try JSONSerialization.data(withJSONObject: envelope, options: .osaurusCanonical)
        return (envelopeData, upstreamBody, TEEResponseOpener(sealed: sealed, reply: reply.publicKey, stream: true))
    }

    /// Statuses where the router or NEAR rejected the encrypted request itself,
    /// so a plaintext resend can still succeed. Auth, balance and rate limits
    /// would fail the same way and surface as-is.
    static func fallsBack(status: Int) -> Bool {
        status == 400 || status == 404 || status == 409 || status == 422 || status >= 500
    }

    // MARK: Fallback

    /// `stream` unchanged for plaintext turns; encrypted turns get the
    /// before-any-output plaintext fallback.
    static func guarded<Element: Sendable>(
        _ stream: AsyncThrowingStream<Element, Error>,
        session: TEEChatSession?,
        plaintext: @escaping @Sendable () async throws -> AsyncThrowingStream<Element, Error>
    ) -> AsyncThrowingStream<Element, Error> {
        guard let session else { return stream }
        return withPlaintextFallback(stream, session: session, plaintext: plaintext)
    }

    /// Also drops the cached attestation, so a rotated enclave key is picked up
    /// by the next turn instead of failing every turn until the cache expires.
    static func resendInPlaintext<Element: Sendable>(
        reason: String,
        session: TEEChatSession?,
        _ plaintext: @Sendable () async throws -> AsyncThrowingStream<Element, Error>
    ) async throws -> AsyncThrowingStream<Element, Error> {
        teeLogger.notice("encrypted chat fell back to plaintext: \(reason, privacy: .public)")
        if let session {
            await TEEAttestationCache.shared.invalidate(session.upstreamModel)
            await TEEVerificationCenter.shared.setFellBack(true, upstreamModel: session.upstreamModel)
        }
        return try await TEEChatTransport.$plaintextOnly.withValue(true) { try await plaintext() }
    }

    /// Forwards `primary`; if it fails with `.fallback` before yielding anything,
    /// switches to `plaintext()` (built under `plaintextOnly`, so it goes through
    /// the full Privacy Filter and the plaintext route).
    static func withPlaintextFallback<Element: Sendable>(
        _ primary: AsyncThrowingStream<Element, Error>,
        session: TEEChatSession?,
        plaintext: @escaping @Sendable () async throws -> AsyncThrowingStream<Element, Error>
    ) -> AsyncThrowingStream<Element, Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, Error>.makeStream()
        let task = Task {
            var yielded = false
            do {
                do {
                    for try await element in primary {
                        yielded = true
                        continuation.yield(element)
                    }
                } catch TEETransportError.fallback(let reason) where !yielded {
                    let retry = try await resendInPlaintext(reason: reason, session: session, plaintext)
                    for try await element in retry { continuation.yield(element) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: Task.isCancelled ? CancellationError() : error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}

/// Turns the router's encrypted stream (NEAR's v4 SSE bytes, then an
/// `event: osaurus` trailer, then `[DONE]`) into the plaintext SSE the shared
/// pipeline parses. Every NEAR event must be an authenticated frame in sequence,
/// ending in `encrypted_end`; anything in the clear is refused. Not thread-safe;
/// owned by one producer.
final class TEEStreamDecoder {
    struct Completion: Sendable {
        let requestId: String?
        /// NEAR's chat id, the receipt lookup key.
        let upstreamId: String
        let requestBody: Data
        /// Every byte NEAR sent; the receipt's response hash covers them.
        let responseBytes: Data
    }

    /// Plaintext routing and billing metadata NEAR may put beside the ciphertext.
    private static let outerKeys: Set<String> = ["id", "object", "created", "model", "service_tier", "usage"]
    private static let cipherKeys: [(String, TEECipher.FrameKind)] = [
        ("encrypted_event", .streamEvent), ("encrypted_end", .streamEnd), ("encrypted_abort", .streamAbort),
    ]

    private var opener: TEEResponseOpener
    private let requestBody: Data
    private var raw = Data()
    private var lineStart = 0
    private var eventStart: Int?
    private var eventName: String?
    private var dataLines: [String] = []
    private var seq: UInt64 = 0
    private var upstreamId: String?
    /// Set by an authenticated `encrypted_end`.
    private var ended = false
    private var nearDone = false
    private var trailerSeen = false
    private var deferredFailure: String?
    /// True once any decrypted text or tool call was emitted.
    private(set) var producedOutput = false
    /// Set when the stream and trailer checked out and named a receipt to verify.
    private var completion: Completion?

    init(opener: TEEResponseOpener, requestBody: Data) {
        self.opener = opener
        self.requestBody = requestBody
    }

    /// The receipt to verify, once; nil until the stream checked out.
    func takeCompletion() -> Completion? {
        defer { completion = nil }
        return completion
    }

    func feed(_ chunk: Data) throws -> Data {
        guard !trailerSeen else { return Data() }
        raw.append(chunk)
        var out = Data()
        while !trailerSeen, let newline = raw[lineStart...].firstIndex(of: 0x0A) {
            let start = lineStart
            var end = newline
            if end > start, raw[end - 1] == 0x0D { end -= 1 }
            lineStart = newline + 1
            let line = String(decoding: raw[start ..< end], as: UTF8.self)
            if line.isEmpty {
                if eventStart != nil { try dispatch(into: &out) }
                eventStart = nil
                eventName = nil
                dataLines = []
                continue
            }
            if eventStart == nil { eventStart = start }
            if line.hasPrefix(":") { continue }
            let field: Substring
            var value: Substring
            if let colon = line.firstIndex(of: ":") {
                field = line[..<colon]
                value = line[line.index(after: colon)...]
                if value.hasPrefix(" ") { value = value.dropFirst() }
            } else {
                field = Substring(line)
                value = ""
            }
            switch field {
            case "event": eventName = String(value)
            case "data": dataLines.append(String(value))
            default: break
            }
        }
        return out
    }

    /// Call at end of stream: a stream that never delivered a clean trailer failed.
    func verifyCompleted() throws {
        if let deferredFailure { throw TEETransportError.streamFailed(deferredFailure) }
        guard trailerSeen else { throw failure("the stream ended before the router's trailer") }
    }

    private func failure(_ reason: String) -> TEETransportError {
        producedOutput ? .streamFailed(reason) : .fallback(reason)
    }

    private func dispatch(into out: inout Data) throws {
        let data = dataLines.joined(separator: "\n")
        if eventName == "osaurus" {
            try finish(trailer: data, at: eventStart ?? lineStart, into: &out)
            return
        }
        // NEAR's own `event: error` frames are unauthenticated; only `encrypted_abort` counts.
        guard eventName == nil || eventName == "message" else { throw failure("unauthenticated stream event") }
        guard !data.isEmpty else { return }
        guard !nearDone else { throw failure("data after the end of the encrypted stream") }
        if data == "[DONE]" {
            guard ended else { throw failure("the encrypted stream ended without its authenticated end") }
            nearDone = true
            return
        }
        guard !ended else { throw failure("data after the end of the encrypted stream") }
        guard let outer = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any] else {
            throw failure("unreadable stream event")
        }
        let ciphers = Self.cipherKeys.filter { outer[$0.0] != nil }
        guard ciphers.count == 1, let (cipherKey, kind) = ciphers.first, let hex = outer[cipherKey] as? String,
            outer.keys.allSatisfy({ $0 == cipherKey || Self.outerKeys.contains($0) })
        else { throw failure("plaintext in the encrypted stream") }
        let outerId = outer["id"] as? String

        let frame: Data
        do {
            frame = try opener.open(hex, kind: kind, seq: seq, isFinal: kind != .streamEvent)
        } catch {
            throw failure("a response frame did not authenticate")
        }
        guard let inner = try? JSONSerialization.jsonObject(with: frame) as? [String: Any] else {
            throw failure("unreadable response frame")
        }
        switch kind {
        case .streamEvent:
            if let outerId, let innerId = inner["id"] as? String, outerId != innerId {
                throw failure("stream id mismatch")
            }
            upstreamId = upstreamId ?? (inner["id"] as? String)
            seq += 1
            if Self.carriesOutput(inner) { producedOutput = true }
            out.append(contentsOf: "data: ".utf8)
            out.append(frame)
            out.append(contentsOf: "\n\n".utf8)
        case .streamEnd:
            guard inner.count == 1, (inner["chunk_count"] as? NSNumber)?.uint64Value == seq else {
                throw failure("the encrypted stream's end does not match what arrived")
            }
            ended = true
        case .streamAbort:
            let error = inner["error"] as? [String: Any]
            throw failure(error?["message"] as? String ?? "the model enclave aborted the response")
        case .response:
            throw failure("unexpected response frame")
        }
    }

    private static func carriesOutput(_ chunk: [String: Any]) -> Bool {
        (chunk["choices"] as? [[String: Any]] ?? []).contains { choice in
            guard let delta = choice["delta"] as? [String: Any] else { return false }
            let text = ["content", "reasoning_content", "reasoning"].contains { !((delta[$0] as? String) ?? "").isEmpty }
            return text || !((delta["tool_calls"] as? [Any]) ?? []).isEmpty
        }
    }

    private func finish(trailer data: String, at start: Int, into out: inout Data) throws {
        trailerSeen = true
        guard let object = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
            let summary = object["osaurus"] as? [String: Any]
        else { throw failure("malformed router trailer") }
        let upstream = summary["upstream"] as? [String: Any]
        let relayed = (upstream?["bytes"] as? Int) ?? 0
        // The router may add a blank line when NEAR's stream ended mid-event.
        guard relayed >= 0, relayed <= start,
            raw[relayed ..< start].allSatisfy({ $0 == 0x0A || $0 == 0x0D })
        else { throw failure("the router trailer does not match the relayed bytes") }
        let nearBytes = Data(raw.prefix(relayed))
        if let upstream {
            guard let sha = upstream["sha256"] as? String,
                sha.lowercased() == TEEReceiptVerifier.sha256Hex(nearBytes)
            else { throw failure("the relayed bytes do not match the router's hash") }
        }
        if let error = summary["error"] as? [String: Any] {
            let message = error["message"] as? String ?? "the encrypted request failed"
            guard producedOutput else { throw TEETransportError.fallback(message) }
            deferredFailure = message
            out.append(contentsOf: "data: \(data)\n\n".utf8)
            return
        }
        // An idempotent replay carries the summary alone, with no NEAR bytes.
        if relayed > 0 {
            guard ended, nearDone else { throw failure("the encrypted stream ended without its authenticated end") }
            if let id = upstreamId ?? (upstream?["id"] as? String), !id.isEmpty {
                completion = Completion(
                    requestId: summary["request_id"] as? String,
                    upstreamId: id,
                    requestBody: requestBody,
                    responseBytes: nearBytes
                )
            }
        }
        out.append(contentsOf: "data: \(data)\n\ndata: [DONE]\n\n".utf8)
    }
}
