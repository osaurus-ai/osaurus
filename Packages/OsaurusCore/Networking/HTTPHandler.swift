//
//  HTTPHandler.swift
//  osaurus
//
//  Created by Terence on 8/17/25.
//

import Foundation
import ImageIO
import UniformTypeIdentifiers
import LocalAuthentication
import MLX
@preconcurrency import MLXLMCommon
import NIOCore
import NIOHTTP1
import NIOPosix
import OsaurusRepository

private final class SendableBool: @unchecked Sendable {
    private var _value: Bool
    private let _lock = NSLock()
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

/// Thread-safe counter for cross-closure capture (e.g. how many loop
/// messages the agent-run route has already mirrored into a hosted tab).
private final class SendableInt: @unchecked Sendable {
    private var _value: Int
    private let _lock = NSLock()
    init(_ value: Int) { _value = value }
    var value: Int {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

/// Thread-safe optional-string holder for cross-closure model capture on the
/// agent-run streaming route, where the model name isn't known until after
/// agent resolution but the close hook (a different closure) needs it.
private final class SendableStringBox: @unchecked Sendable {
    private var _value: String?
    private let _lock = NSLock()
    var value: String? {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

/// Thread-safe holder for the inbound request's attribution metadata
/// (paired-key nonce + audience + transport). The auth gate sets it on the
/// event loop; the request log can be emitted off-loop from inside
/// `runRequestTask`, where touching the `NIOLoopBound` `RequestState` would
/// trap — so the snapshot is read through this lock instead.
private final class SendableConnectionBox: @unchecked Sendable {
    private var _value: RequestConnectionInfo?
    private let _lock = NSLock()
    var value: RequestConnectionInfo? {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

/// Off-loop-readable client address for the current request (set at `.head`,
/// read by `logRequest` from inside `runRequestTask`). Same reasoning as
/// `SendableConnectionBox`: the `NIOLoopBound` state traps off the loop.
private final class SendableClientIPBox: @unchecked Sendable {
    private var _value: String = "unknown"
    private let _lock = NSLock()
    var value: String {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

private final class SendableFlagBox: @unchecked Sendable {
    private var _value = false
    private let _lock = NSLock()
    var value: Bool {
        get { _lock.withLock { _value } }
        set { _lock.withLock { _value = newValue } }
    }
}

private final class ChannelCloseFutureBox: @unchecked Sendable {
    private var future: EventLoopFuture<Void>?
    private let lock = NSLock()

    func set(_ value: EventLoopFuture<Void>) {
        lock.withLock { future = value }
    }

    func snapshot() -> EventLoopFuture<Void>? {
        lock.withLock { future }
    }
}

private final class LockedStringAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""

    func append(_ value: String) {
        lock.withLock {
            storage += value
        }
    }

    var value: String {
        lock.withLock { storage }
    }
}

private final class OpenResponsesContextStore: @unchecked Sendable {
    private struct Entry {
        let model: String
        let messages: [ChatMessage]
        let chainId: String
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var insertionOrder: [String] = []
    private let maxEntries = 128

    func transcript(for responseId: String?, model: String) throws -> (messages: [ChatMessage], chainId: String?) {
        guard let responseId, !responseId.isEmpty else { return ([], nil) }
        return try lock.withLock {
            guard let entry = entries[responseId], entry.model == model else {
                throw NSError(domain: "OsaurusResponsesContext", code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "The previous response is unavailable for this model. Send the complete input history to continue."])
            }
            return (entry.messages, entry.chainId)
        }
    }

    func store(responseId: String, model: String, messages: [ChatMessage], chainId: String? = nil) {
        guard !responseId.isEmpty, !messages.isEmpty else { return }
        lock.withLock {
            if entries[responseId] == nil {
                insertionOrder.append(responseId)
            }
            let resolvedChain = chainId ?? "responses-chain:\(responseId)"
            entries[responseId] = Entry(model: model, messages: messages, chainId: resolvedChain)

            while insertionOrder.count > maxEntries {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
    }
}

private final class OneShotContinuation<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func resume(_ continuation: CheckedContinuation<Value, Never>, returning value: Value) -> Bool {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return false
        }
        didResume = true
        lock.unlock()
        continuation.resume(returning: value)
        return true
    }
}

private final class HTTPTraceRecorder: @unchecked Sendable {
    private let trace: TTFTTrace?
    private let lock = NSLock()
    private var emitted = false
    private var markedFirstSemanticDelta = false

    init(_ trace: TTFTTrace?) {
        self.trace = trace
    }

    func mark(_ name: String) {
        trace?.mark(name)
    }

    func set(_ key: String, _ value: Any) {
        trace?.set(key, value)
    }

    func markFirstSemanticDelta(_ kind: String) {
        guard trace != nil else { return }
        lock.lock()
        let shouldMark = !markedFirstSemanticDelta
        if shouldMark {
            markedFirstSemanticDelta = true
        }
        lock.unlock()
        guard shouldMark else { return }
        trace?.set("http_first_semantic_delta_kind", kind)
        trace?.mark("http_first_semantic_delta")
    }

    func emit(finishReason: String, responseStatus: Int, errorMessage: String? = nil) {
        guard trace != nil else { return }
        lock.lock()
        let shouldEmit = !emitted
        if shouldEmit {
            emitted = true
        }
        lock.unlock()
        guard shouldEmit else { return }
        trace?.set("http_finish_reason", finishReason)
        trace?.set("http_response_status", responseStatus)
        if let errorMessage {
            trace?.set("http_error", errorMessage)
        }
        trace?.mark("http_trace_emit")
        trace?.emit()
    }
}

/// SwiftNIO HTTP request handler
final class HTTPHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private let configuration: ServerConfiguration
    private let apiKeyValidatorProvider: @Sendable () -> APIKeyValidator
    private var apiKeyValidator: APIKeyValidator { apiKeyValidatorProvider() }
    private let chatEngine: ChatEngineProtocol
    private let trustLoopback: Bool
    private let cliAccessStore: CLIAccessStore
    private let cliAccessPrompter: CLIAccessPrompter
    private let _isChannelActive = SendableBool(false)
    private let requestTasks = HTTPRequestTaskRegistry()
    private let channelCloseFuture = ChannelCloseFutureBox()
    /// Off-loop-readable mirror of the current request's inbound attribution
    /// (set by the auth gate, cleared on each `.head`). See
    /// `SendableConnectionBox` for why this isn't read off the `RequestState`.
    private let _inboundConnection = SendableConnectionBox()
    /// Off-loop-readable mirror of the current request's client address
    /// (loopback / LAN peer / first `X-Forwarded-For` hop for relay traffic).
    /// Attribution hint for Insights `inboundAPI` rows, never an identity claim.
    private let _clientIP = SendableClientIPBox()
    /// Off-loop-readable mirror of `RequestState.isSecureChannel`, for
    /// `logRequest`, which also runs from request tasks off the event loop.
    private let _isSecureChannel = SendableFlagBox()
    private static let openResponsesContextStore = OpenResponsesContextStore()

    /// Internal marker header stamped by `RelayTunnelManager` on every request
    /// it proxies from the relay tunnel to the loopback server. Such requests
    /// arrive over 127.0.0.1 but ORIGINATE from the public internet, so they
    /// must never inherit the loopback auth/CORS trust that genuine local
    /// callers (CLI, App Intents) get. The relay sets this header AFTER copying
    /// the external caller's headers, so a remote caller cannot suppress it.
    static let relayOriginHeaderName = "X-Osaurus-Relay-Origin"
    /// Per-request scratch state. `internal` so peer-file helpers (e.g.
    /// `HTTPRequestParse.readRequestBody()`) can drain the buffered body
    /// without going through a private accessor.
    final class RequestState {
        var requestHead: HTTPRequestHead?
        var requestBodyBuffer: ByteBuffer?
        var corsHeaders: [(String, String)] = []
        var requestStartTime: Date = Date()
        var normalizedPath: String = ""
        /// Cached body-size cap for the current request (route-aware).
        /// `Int.max` means "no in-handler cap"; tests that want disable can
        /// also rely on this. Set at `.head`.
        var bodyByteLimit: Int = Int.max
        /// Running total of accumulated body bytes. Used by the streaming
        /// guard so a chunked client cannot bypass the Content-Length check.
        var bodyBytesSeen: Int = 0
        /// Set when the request has already been rejected with 413 so any
        /// subsequent `.body` / `.end` parts are dropped without further
        /// allocation or routing.
        var rejectedTooLarge: Bool = false
        /// Set at `.head` when the request carries the relay-origin marker.
        /// Forces `isLoopbackConnection` to report `false` so relayed internet
        /// traffic is auth-gated even when `trustLoopback` is on.
        var isRelayOrigin: Bool = false
        /// The validated access key's audience (lowercased), set by the auth
        /// gate when a Bearer token validates. `nil` means the caller was
        /// loopback-trusted or hit a public route (no per-agent restriction).
        var authedAudience: String?
        /// `true` when `authedAudience` is the master address — an unrestricted
        /// all-agent key. Agent-scoped keys (`false`) are confined to their
        /// own agent's routes.
        var authedScopeIsMaster: Bool = false
        /// `true` when the validated agent-scoped key was minted by the
        /// Workspaces attestation handshake (vs. a legacy `/pair` or
        /// `AgentInvite` key). Workspace keys get the strict route allowlist;
        /// legacy keys keep their pre-existing surface so paired peers are not
        /// disrupted. See `agentScopedRouteRejection`.
        var authedKeyIsWorkspaceMinted: Bool = false
        /// `true` when the caller presented a Bearer token that validated
        /// against the configured access keys. Set by the global auth gate
        /// (non-loopback) or by the opportunistic loopback validation, and
        /// carried into request tasks via `HTTPCallerContext` so credit-spend
        /// gates (Osaurus Router) can tell keyed callers from key-less
        /// loopback-trusted ones.
        var callerHasVerifiedAccessKey: Bool = false
        /// `true` when that verified key is master-scoped. Unlike
        /// `authedScopeIsMaster` this is also set by the opportunistic
        /// loopback validation, so owner-only routes (`/credits/*`) can
        /// refuse agent-scoped keys that loopback trust lets past the gate.
        var callerAccessKeyIsMaster: Bool = false
        /// Set when the request arrived as an encrypted `/secure/call`
        /// envelope and was rewritten to its inner request. Routes that
        /// hard-require end-to-end encryption (`/agents/{id}/run`,
        /// `/agents/{id}/dispatch`) check this to reject non-loopback
        /// plaintext with 426.
        var isSecureChannel: Bool = false
        /// The address that Secure Channel was opened with: the agent (or
        /// the connect identity) the caller reaches this Mac through.
        var secureChannelAgentAddress: String?
        /// Set by the auth gate when a local harness presented its live
        /// agent token. Confines the request to `HarnessGrantStore.allowedRoutes`
        /// and that agent's tools.
        var harnessGrant: HarnessGrant?
        /// Set by the auth gate when `LocalAPIKeyPolicy` made a loopback
        /// caller present an agent-scoped key: that caller is held to the
        /// remote contract, so `isLoopbackConnection` reports `false`.
        var loopbackTrustWithdrawn: Bool = false
        /// Set by the auth gate when a physical-loopback caller with no
        /// browser `Origin` presented an approved `osaurus` CLI token
        /// (`CLIAccessStore`). Such a caller counts as loopback-trusted
        /// even while Expose to Network turns loopback trust off, and the
        /// token stands in for a key on `LocalAPIKeyPolicy` routes.
        var cliAccessGranted: Bool = false
    }
    let stateRef: NIOLoopBound<RequestState>

    /// The outbound encryption stage for Secure Channel responses. Lives in
    /// the same pipeline (same event loop); armed when a `/secure/call`
    /// envelope is decrypted so the response is sealed on the way out.
    let responseEncryptor: SecureChannelResponseEncryptor?

    /// Live read of the owner's "share my models for inference with paired
    /// agents" switch (`PeerInferenceSharing`). Read per request so a toggle
    /// takes effect without a server restart; injectable so the gate can be
    /// tested in both positions without touching global defaults.
    private let peerInferenceSharingProvider: @Sendable () -> Bool
    private var peerInferenceEnabled: Bool { peerInferenceSharingProvider() }

    /// Live read of the owner's "require an access key from this Mac too"
    /// switch (`LocalAPIKeyPolicy`), injectable for the same reason.
    private let localKeyRequiredProvider: @Sendable () -> Bool

    /// Whether the 6-digit pairing routes are closed, injectable for the same reason. Open by default: kept beside
    /// Sync, also once an iPhone has joined it, so an iPhone still on Classic can pair.
    private let pairingRetiredProvider: @Sendable () -> Bool

    /// The crypto address of a local agent, for the `X-Osaurus-Agent-Id`
    /// check. Injectable because `AgentManager` rewrites the shared
    /// registry whenever any agent is added or removed.
    private let agentAddressProvider: @Sendable (UUID) -> String?

    private func localKeyRequired(for normalizedPath: String) -> Bool {
        LocalAPIKeyPolicy.isProtectedRoute(normalizedPath) && localKeyRequiredProvider()
    }

    init(
        configuration: ServerConfiguration,
        apiKeyValidator: APIKeyValidator = .empty,
        apiKeyValidatorProvider: (@Sendable () -> APIKeyValidator)? = nil,
        eventLoop: EventLoop,
        chatEngine: ChatEngineProtocol = ChatEngine(),
        trustLoopback: Bool = true,
        responseEncryptor: SecureChannelResponseEncryptor? = nil,
        peerInferenceSharingProvider: @escaping @Sendable () -> Bool = { PeerInferenceSharing.isEnabled() },
        localKeyRequiredProvider: @escaping @Sendable () -> Bool = { LocalAPIKeyPolicy.isEnabled() },
        pairingRetiredProvider: @escaping @Sendable () -> Bool = { false },
        cliAccessStore: CLIAccessStore = .shared,
        cliAccessPrompter: CLIAccessPrompter = .live,
        agentAddressProvider: @escaping @Sendable (UUID) -> String? = {
            AgentIdentityRegistry.shared.address(forAgentId: $0)
        }
    ) {
        self.configuration = configuration
        self.cliAccessStore = cliAccessStore
        self.cliAccessPrompter = cliAccessPrompter
        self.apiKeyValidatorProvider = apiKeyValidatorProvider ?? { apiKeyValidator }
        self.chatEngine = chatEngine
        self.trustLoopback = trustLoopback
        self.responseEncryptor = responseEncryptor
        self.peerInferenceSharingProvider = peerInferenceSharingProvider
        self.localKeyRequiredProvider = localKeyRequiredProvider
        self.pairingRetiredProvider = pairingRetiredProvider
        self.agentAddressProvider = agentAddressProvider
        self.stateRef = NIOLoopBound(RequestState(), eventLoop: eventLoop)
    }

    func channelActive(context: ChannelHandlerContext) {
        _isChannelActive.value = true
        channelCloseFuture.set(context.channel.closeFuture)
        context.fireChannelActive()
    }

    func channelInactive(context: ChannelHandlerContext) {
        _isChannelActive.value = false
        requestTasks.cancelAll()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            _isChannelActive.value = false
            requestTasks.cancelAll()
        }
        // Slow-loris / idle-hold defense: an upstream `IdleStateHandler` fires
        // this when the connection has stalled past its read/write/all budget
        // (a client dribbling bytes, holding a half-open socket, or parked
        // mid-stream after disconnecting). Cancel in-flight work and close so
        // the socket can't be pinned indefinitely.
        if let idle = event as? IdleStateHandler.IdleStateEvent {
            NSLog("[Osaurus] Closing idle connection (state=%@)", String(describing: idle))
            _isChannelActive.value = false
            requestTasks.cancelAll()
            context.close(promise: nil)
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    /// `outlivesConnection`: a phone run (§6.4) that the channel closing
    /// must not cancel. It is not tracked with the connection's tasks and is
    /// stopped through its `DetachedPhoneRun` instead.
    @discardableResult
    /// Paths whose handler logs its own Insights row (see
    /// `ActivityCategory.mediaCategory(forPath:)`); in-process emitters on
    /// the same code path skip when `ChatExecutionContext.currentRequestSource`
    /// is `.httpAPI`.
    static func handlerWritesOwnActivityRow(path: String) -> Bool {
        RequestLog.mediaCategory(forPath: path) != nil
    }

    /// Row facts for `/v1/embeddings` and `/api/embed`. Never the texts.
    static func embeddingActivityDetails(texts: [String], dimensions: Int?) -> [String: String] {
        var details: [String: String] = [
            "texts": String(texts.count),
            "chars": String(texts.reduce(0) { $0 + $1.count }),
        ]
        if let dimensions { details["dims"] = String(dimensions) }
        return details
    }

    /// Row facts for the `/v1/images/*` and `/v1/videos/*` handlers; mirrors
    /// the keys `MediaActivityLogger` writes for in-app media jobs so the
    /// Insights detail pane renders both the same way.
    static func mediaActivityDetails(
        kind: String,
        operation: String,
        backend: MediaGenerationBackend,
        count: Int?,
        width: Int?,
        height: Int?,
        aspect: String?,
        resolution: String?,
        extra: [String: String] = [:]
    ) -> [String: String] {
        var details: [String: String] = [
            "media_kind": kind,
            "operation": operation,
            "backend": String(describing: backend),
        ]
        if let count { details["count"] = String(count) }
        if let width, let height {
            details["size"] = "\(width)x\(height)"
        } else if let resolution, !resolution.isEmpty {
            details["size"] = aspect.map { "\(resolution) \($0)" } ?? resolution
        } else if let aspect, !aspect.isEmpty {
            details["size"] = aspect
        }
        details.merge(extra) { current, _ in current }
        return details
    }

    private func runRequestTask(
        priority: TaskPriority? = nil,
        outlivesConnection: Bool = false,
        operation: @escaping () async -> Void
    ) -> Task<Void, Never> {
        let id = UUID()
        let requestTasks = requestTasks
        let operationBox = RequestTaskOperation(operation)
        // Snapshot the caller's auth proof (event-loop-only state) into a
        // task-local so downstream gates — ChatEngine's Osaurus Router
        // credit-spend gate in particular — can tell keyed HTTP callers from
        // key-less loopback-trusted ones without threading a flag through
        // every request struct.
        let callerContext = HTTPCallerContext(
            hasVerifiedAccessKey: stateRef.value.callerHasVerifiedAccessKey,
            isSecureChannel: stateRef.value.isSecureChannel
        )
        // Activity-log double-write guard: these handlers write their own
        // Insights row with the HTTP request/response, so the in-process
        // emitters they call (embedder, SpeechService, media coordinators)
        // must stay quiet for the duration of this task.
        let activityGuard: RequestSource? =
            Self.handlerWritesOwnActivityRow(path: stateRef.value.normalizedPath) ? .httpAPI : nil
        let task = Task(priority: priority) {
            defer { requestTasks.remove(id: id) }
            await HTTPCallerContext.$current.withValue(callerContext) {
                await ChatExecutionContext.$currentRequestSource.withValue(activityGuard) {
                    await operationBox.run()
                }
            }
        }
        guard !outlivesConnection else { return task }
        channelCloseFuture.snapshot()?.whenComplete { _ in
            task.cancel()
        }
        requestTasks.insert(id: id, task: task)
        return task
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = self.unwrapInboundIn(data)

        switch part {
        case .head(let head):
            stateRef.value.requestHead = head
            stateRef.value.requestStartTime = Date()
            stateRef.value.bodyBytesSeen = 0
            stateRef.value.rejectedTooLarge = false
            stateRef.value.isSecureChannel = false
            _isSecureChannel.value = false
            stateRef.value.secureChannelAgentAddress = nil
            stateRef.value.authedAudience = nil
            stateRef.value.authedScopeIsMaster = false
            stateRef.value.callerHasVerifiedAccessKey = false
            stateRef.value.callerAccessKeyIsMaster = false
            stateRef.value.harnessGrant = nil
            stateRef.value.loopbackTrustWithdrawn = false
            stateRef.value.cliAccessGranted = false
            // Clear last request's attribution so a keep-alive connection's
            // next (possibly loopback / public) request can't inherit it.
            _inboundConnection.value = nil
            // Detect relay-proxied traffic before computing CORS / loopback
            // trust so the relay marker can strip loopback privileges.
            stateRef.value.isRelayOrigin =
                head.headers.first(name: HTTPHandler.relayOriginHeaderName) != nil
            _clientIP.value = remoteIP(context)
            stateRef.value.corsHeaders = computeCORSHeaders(
                for: head,
                isPreflight: false,
                isLoopback: isLoopbackConnection(context),
                explicitOriginsOnly: localKeyRequired(for: normalize(extractPath(from: head.uri)))
            )
            stateRef.value.bodyByteLimit = bodyByteLimit(for: head)

            // Header DoS guard: reject pathological header sets (a client
            // sending tens of thousands of headers, or megabytes of header
            // bytes) before we do any further per-header work. NIO/llhttp
            // imposes no default ceiling, so an unauthenticated peer could
            // otherwise pin memory/CPU purely with headers.
            var headerCount = 0
            var headerBytes = 0
            for (name, value) in head.headers {
                headerCount += 1
                headerBytes += name.utf8.count + value.utf8.count
                if headerCount > Self.maxRequestHeaderCount
                    || headerBytes > Self.maxRequestHeaderBytes
                {
                    rejectHeadersTooLarge(context: context, head: head)
                    return
                }
            }

            // Reject before allocating the body buffer so a client lying
            // about Content-Length can't force a huge allocation up front.
            if let lengthStr = head.headers.first(name: "Content-Length") {
                // A present-but-malformed or negative Content-Length is a
                // protocol violation (and a negative value would crash the
                // `buffer(capacity:)` allocation below). Reject with 400
                // instead of silently treating it as "no length".
                guard let length = Int(lengthStr), length >= 0 else {
                    sendBadRequest(context: context)
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }
                if length > stateRef.value.bodyByteLimit {
                    rejectPayloadTooLarge(
                        context: context,
                        head: head,
                        declaredLength: length,
                        limit: stateRef.value.bodyByteLimit
                    )
                    return
                }
                stateRef.value.requestBodyBuffer = context.channel.allocator.buffer(capacity: length)
            } else {
                stateRef.value.requestBodyBuffer = context.channel.allocator.buffer(capacity: 0)
            }

        case .body(var buffer):
            if stateRef.value.rejectedTooLarge { return }

            if stateRef.value.requestBodyBuffer == nil {
                stateRef.value.requestBodyBuffer = context.channel.allocator.buffer(
                    capacity: buffer.readableBytes
                )
            }
            // Streaming guard catches chunked clients and any client whose
            // body grows past the cap mid-stream. Counter is bumped before
            // append so an oversize chunk never lands in our buffer.
            stateRef.value.bodyBytesSeen += buffer.readableBytes
            if stateRef.value.bodyBytesSeen > stateRef.value.bodyByteLimit,
                let head = stateRef.value.requestHead
            {
                rejectPayloadTooLarge(
                    context: context,
                    head: head,
                    declaredLength: stateRef.value.bodyBytesSeen,
                    limit: stateRef.value.bodyByteLimit
                )
                return
            }
            if var existing = stateRef.value.requestBodyBuffer {
                existing.writeBuffer(&buffer)
                stateRef.value.requestBodyBuffer = existing
            }

        case .end:
            if stateRef.value.rejectedTooLarge {
                stateRef.value.requestHead = nil
                stateRef.value.requestBodyBuffer = nil
                return
            }
            guard var head = stateRef.value.requestHead else {
                sendBadRequest(context: context)
                return
            }

            // Extract and normalize path (support /, /v1, /api, /v1/api)
            let pathOnly = extractPath(from: head.uri)
            var path = normalize(pathOnly)
            stateRef.value.normalizedPath = path

            // Extract metadata for logging
            let startTime = stateRef.value.requestStartTime
            let method = head.method.rawValue
            let userAgent = head.headers.first(name: "User-Agent")

            // Handle CORS preflight (OPTIONS)
            if head.method == .OPTIONS {
                let cors = computeCORSHeaders(
                    for: head,
                    isPreflight: true,
                    isLoopback: isLoopbackConnection(context),
                    explicitOriginsOnly: localKeyRequired(for: path)
                )
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .noContent,
                    headers: cors,
                    body: ""
                )
                // Skip logging for preflight requests
                stateRef.value.requestHead = nil
                stateRef.value.requestBodyBuffer = nil
                return
            }

            // Secure Channel: decrypt an encrypted `/secure/call` envelope and
            // swap in the inner request BEFORE the auth gate, so the inner
            // Authorization header flows through the existing validator,
            // scope check, and routing untouched. The response encryptor is
            // armed here so everything the route writes goes out sealed.
            let outerHead = head
            if head.method == .POST, path == "/secure/call" {
                guard let rewritten = decryptSecureCall(head: head, context: context) else {
                    // decryptSecureCall already sent the error response.
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }
                head = rewritten.head
                path = rewritten.path
                stateRef.value.requestHead = head
                stateRef.value.normalizedPath = path
                stateRef.value.isSecureChannel = true
                _isSecureChannel.value = true
            }

            // An approved `osaurus` CLI token: this Mac only, never a browser
            // page (which could otherwise ride a token it never saw), never
            // the relay.
            if !stateRef.value.isSecureChannel,
                isPhysicalLoopbackConnection(context),
                outerHead.headers.first(name: "Origin") == nil,
                head.headers.first(name: "Origin") == nil,
                let cliToken = head.headers.first(name: CLIAccessStore.headerName),
                cliAccessStore.isValid(cliToken)
            {
                stateRef.value.cliAccessGranted = true
            }

            // `LocalAPIKeyPolicy`: on a protected route, a browser origin not
            // listed by name is refused outright (key or not), and the
            // in-process app token stands in for a key over physical loopback.
            let localKeyRequired = localKeyRequired(for: path)
            var presentedAppToken = false
            if localKeyRequired {
                stateRef.value.corsHeaders = computeCORSHeaders(
                    for: outerHead,
                    isPreflight: false,
                    isLoopback: false,
                    explicitOriginsOnly: true
                )
                let origin = outerHead.headers.first(name: "Origin") ?? head.headers.first(name: "Origin")
                if let origin,
                    !LocalAPIKeyPolicy.isExplicitlyAllowedOrigin(origin, allowedOrigins: configuration.allowedOrigins)
                {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: stateRef.value.corsHeaders)
                    let message =
                        "Browser requests to this route are refused. Add the origin to Allowed Origins (CORS) to permit it."
                    let errorBody =
                        #"{"error":{"code":"browser_origin_refused","message":"\#(message)","type":"permission_error"}}"#
                    sendResponse(
                        context: context,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: errorBody
                    )
                    logRequest(
                        method: method,
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: errorBody,
                        responseStatus: 403,
                        startTime: startTime,
                        errorMessage: message
                    )
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }
                presentedAppToken =
                    isPhysicalLoopbackConnection(context)
                    && LocalAPIKeyPolicy.isAppSessionToken(head.headers.first(name: LocalAPIKeyPolicy.appTokenHeaderName))
            }

            // Access key authentication gate (all data snapshotted at server start, zero locks)
            // Plugin routes handle their own auth per-route, so skip the global gate.
            // Loopback connections (CLI / local tools) are trusted without a token.
            // The 6-digit pairing routes stay public while an iPhone is still paired
            // that way; otherwise they answer 410 (`pairingRetiredProvider`).
            // `/cli/access` is how a CLI without a token asks for one; the
            // handler admits only physical loopback with no `Origin`.
            let publicPaths =
                pairingRetiredProvider()
                ? Set(["/", "/health", "/pair-invite", "/secure/session", "/cli/access"]).union(
                    Self.retiredPhonePairingPaths)
                : [
                    "/", "/health", "/pair/hello", "/pair/code", "/pair/confirm", "/pair-invite", "/secure/session",
                    "/cli/access",
                ]
            let isPluginRoute = path.hasPrefix("/plugins/")
            // Agent Channel webhook routes are authenticated by the connection's
            // provider secret (shared header or HMAC) inside the ingress, not by
            // an access key; `AgentChannelWebhookIngress` fails closed on its own.
            let isChannelRoute = path.hasPrefix("/channels/")
            // Webhook events: the URL token selects the event and the event's
            // secret/signature check runs inside `EventWebhookIngress`.
            let isEventRoute = path.hasPrefix("/events/")
            let isLoopback = isLoopbackConnection(context)

            // A local harness presenting its agent token is authenticated by
            // the token, even when loopback trust is off (network exposure),
            // and confined to the inference + MCP routes.
            if isPhysicalLoopbackConnection(context),
                let token = HarnessGrantStore.shared.presentedToken(
                    bridgeHeader: head.headers.first(name: HarnessGrantStore.headerName),
                    authorization: head.headers.first(name: "Authorization")
                ),
                let grant = HarnessGrantStore.shared.resolve(token)
            {
                guard HarnessGrantStore.allowedRoutes.contains(path) else {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: stateRef.value.corsHeaders)
                    let message = "This agent token can only call the inference and MCP routes."
                    let errorBody =
                        #"{"error":{"code":"harness_token_scope","message":"\#(message)","type":"permission_error"}}"#
                    sendResponse(
                        context: context,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: errorBody
                    )
                    logRequest(
                        method: method,
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: errorBody,
                        responseStatus: 403,
                        startTime: startTime,
                        errorMessage: message
                    )
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }
                stateRef.value.harnessGrant = grant
            }

            if !publicPaths.contains(path) && !isPluginRoute && !isChannelRoute && !isEventRoute
                && (!isLoopback || (localKeyRequired && !presentedAppToken && !stateRef.value.cliAccessGranted))
                && stateRef.value.harnessGrant == nil
            {
                let authHeader = head.headers.first(name: "Authorization") ?? ""
                let token =
                    authHeader.hasPrefix("Bearer ")
                    ? String(authHeader.dropFirst(7))
                    : ""

                let message: String
                if !apiKeyValidator.hasKeys {
                    message = "No access keys configured. Create one in Osaurus settings."
                } else {
                    let result = apiKeyValidator.validate(rawKey: token)
                    switch result {
                    case .valid(_, let audience, let keyNonce):
                        message = ""
                        stateRef.value.callerHasVerifiedAccessKey = true
                        // Record the key's scope so agent-addressing routes can
                        // confine an agent-scoped key to its own agent.
                        stateRef.value.authedAudience = audience.lowercased()
                        stateRef.value.authedScopeIsMaster =
                            apiKeyValidator.isMasterScoped(audience: audience)
                        stateRef.value.callerAccessKeyIsMaster = stateRef.value.authedScopeIsMaster
                        stateRef.value.authedKeyIsWorkspaceMinted =
                            !stateRef.value.authedScopeIsMaster
                            && WorkspaceAgentAccessHost.isWorkspaceMintedKey(nonce: keyNonce)
                        // A local owner key keeps loopback behavior; a local
                        // agent-scoped key gets exactly what it gets remotely.
                        stateRef.value.loopbackTrustWithdrawn =
                            isLoopback && !stateRef.value.authedScopeIsMaster
                        // Snapshot the attribution into the off-loop-readable box
                        // (read by the possibly-off-loop request log) so inbound
                        // `.httpAPI` traffic is tied to this paired key. Built
                        // here where audience + nonce + transport are all known.
                        _inboundConnection.value = RequestConnectionInfo(
                            transport: stateRef.value.isSecureChannel ? .secureChannel : .direct,
                            accessKeyId: keyNonce,
                            audience: audience.lowercased()
                        )
                    case .expired:
                        message = "Access key has expired"
                    case .revoked:
                        message = "Access key has been revoked"
                    case .invalid(let reason):
                        message = "Invalid access key: \(reason)"
                    }
                }

                if !message.isEmpty {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: stateRef.value.corsHeaders)
                    let errorBody = #"{"error":{"message":"\#(message)","type":"authentication_error"}}"#
                    sendResponse(
                        context: context,
                        version: head.version,
                        status: .unauthorized,
                        headers: headers,
                        body: errorBody
                    )
                    logRequest(
                        method: method,
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: errorBody,
                        responseStatus: 401,
                        startTime: startTime
                    )
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }

                // Confinement for agent-scoped keys (see
                // `agentScopedRouteRejection`): route policy by key origin,
                // plus a cross-agent `X-Osaurus-Agent-Id` check so a key for
                // agent A can never persist into / act as agent B. Runs after
                // the key validated so the 403 is distinguishable from a bad key.
                let rejection =
                    Self.agentScopedRouteRejection(
                        method: head.method,
                        path: path,
                        authedAudience: stateRef.value.authedAudience,
                        authedScopeIsMaster: stateRef.value.authedScopeIsMaster,
                        isWorkspaceMintedKey: stateRef.value.authedKeyIsWorkspaceMinted,
                        peerInferenceEnabled: peerInferenceEnabled
                    )
                    ?? Self.agentHeaderScopeRejection(
                        headerValue: head.headers.first(name: "X-Osaurus-Agent-Id"),
                        authedAudience: stateRef.value.authedAudience,
                        authedScopeIsMaster: stateRef.value.authedScopeIsMaster,
                        resolveAddress: agentAddressProvider
                    )
                if let rejection {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: stateRef.value.corsHeaders)
                    let errorBody =
                        #"{"error":{"code":"\#(rejection.code)","message":"\#(rejection.message)","type":"permission_error"}}"#
                    sendResponse(
                        context: context,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: errorBody
                    )
                    logRequest(
                        method: method,
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: errorBody,
                        responseStatus: 403,
                        startTime: startTime,
                        errorMessage: rejection.message
                    )
                    let deniedAudience = stateRef.value.authedAudience ?? ""
                    let deniedKeyNonce = _inboundConnection.value?.accessKeyId
                    Task.detached(priority: .utility) {
                        await WorkspaceAuditLog.shared.recordScopeDenied(
                            keyNonce: deniedKeyNonce,
                            audience: deniedAudience,
                            method: method,
                            path: path
                        )
                    }
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }

                // An owner key from a remote caller only ever travels inside
                // the Secure Channel, reads included: chat history, live run
                // streams, review queues and secret prompts are as private as
                // the writes `requiresOwnerChannel` already guards. Except, for one
                // release, the plain agent list (`legacyPlaintextRead`).
                if stateRef.value.authedScopeIsMaster, Self.isOwnerChannelRoute(path),
                    !Self.legacyPlaintextRead(method: head.method, path: path),
                    sendSecureChannelUpgradeRequiredIfNeeded(
                        head: head,
                        context: context,
                        path: path,
                        startTime: startTime,
                        userAgent: userAgent
                    )
                {
                    stateRef.value.requestHead = nil
                    stateRef.value.requestBodyBuffer = nil
                    return
                }
            }

            // Loopback callers skip the auth gate entirely, but some
            // downstream gates (Osaurus Router credit spend) require proof of
            // a valid access key. Validate a volunteered Bearer token
            // opportunistically — never rejecting the request, and never
            // setting `authedAudience` (loopback trust must not suddenly gain
            // agent-scope confinement just because a key was offered).
            if isLoopback, !stateRef.value.callerHasVerifiedAccessKey {
                let authHeader = head.headers.first(name: "Authorization") ?? ""
                if authHeader.hasPrefix("Bearer ") {
                    let token = String(authHeader.dropFirst(7))
                    if case .valid(_, let audience, _) = apiKeyValidator.validate(rawKey: token) {
                        stateRef.value.callerHasVerifiedAccessKey = true
                        stateRef.value.callerAccessKeyIsMaster =
                            apiKeyValidator.isMasterScoped(audience: audience)
                    }
                }
            }

            // Handle simple HEAD for non-plugin paths only. Plugin routes
            // need the same matching/auth pipeline as GET so they can return
            // accurate Content-Type/Content-Length headers; falling through
            // to `handlePluginRoute` for HEAD lets the plugin handler decide,
            // and the response writer suppresses the body for HEAD.
            if head.method == .HEAD && !path.hasPrefix("/plugins/") {
                var headers = [("Content-Type", "text/plain; charset=utf-8")]
                headers.append(contentsOf: stateRef.value.corsHeaders)
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .noContent,
                    headers: headers,
                    body: ""
                )
                logRequest(
                    method: method,
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "",
                    responseStatus: 204,
                    startTime: startTime
                )
            }
            // Core endpoints — dispatched here directly. (`Router.swift` is a
            // legacy non-streaming dispatcher kept around as a reference; the
            // production HTTP path is fully owned by this handler.)
            else if head.method == .GET, path == "/" {
                var headers = [("Content-Type", "text/plain; charset=utf-8")]
                headers.append(contentsOf: stateRef.value.corsHeaders)
                let rootBody = "Osaurus Server is running! 🦕"
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: rootBody
                )
                logRequest(
                    method: method,
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: rootBody,
                    responseStatus: 200,
                    startTime: startTime
                )
            } else if head.method == .GET, path == "/health" {
                handleHealthEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path
                )
            } else if head.method == .GET, path == "/admin/cache-stats" {
                handleCacheStatsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path
                )
            } else if head.method == .GET, path == "/admin/generation-settings" {
                handleGenerationSettingsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path
                )
            } else if (head.method == .GET || head.method == .PUT), path == "/admin/runtime-settings" {
                handleRuntimeSettingsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path
                )
            } else if head.method == .GET, path == "/admin/config/export" {
                handleConfigAdminEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path,
                    isLoopback: isPhysicalLoopbackConnection(context),
                    operation: .export
                )
            } else if head.method == .GET, path == "/admin/config/schema" {
                handleConfigAdminEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path,
                    isLoopback: isPhysicalLoopbackConnection(context),
                    operation: .schema
                )
            } else if head.method == .POST, path == "/admin/config/plan" {
                handleConfigAdminEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path,
                    isLoopback: isPhysicalLoopbackConnection(context),
                    operation: .plan
                )
            } else if head.method == .POST, path == "/admin/config/apply" {
                handleConfigAdminEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path,
                    isLoopback: isPhysicalLoopbackConnection(context),
                    operation: .apply
                )
            } else if head.method == .POST, path == "/admin/import/plan" || path == "/admin/import/apply" {
                handleImportAdminEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path,
                    isLoopback: isPhysicalLoopbackConnection(context)
                )
            } else if head.method == .GET, path == "/models/picker" {
                handleModelPickerEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST || head.method == .PUT, path == "/models/options" {
                handleModelOptionsEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .PUT, path == "/models/favorites" {
                handleModelFavoriteEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path == "/credits/balance" {
                handleCreditsBalanceEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    method: method,
                    path: path
                )
            } else if head.method == .GET, path == "/models" {
                handleModelsEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path == "/tags" {
                handleTagsEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/show" {
                handleShowEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/chat/completions" || path == "/v1/chat/completions" {
                handleChatCompletions(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/completions" || path == "/v1/completions" {
                handleCompletions(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/generate" {
                handleOllamaGenerate(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/chat" {
                handleChatNDJSON(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path == "/mcp/health" {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: stateRef.value.corsHeaders)
                let mcpHealthBody = #"{"status":"ok"}"#
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: mcpHealthBody
                )
                logRequest(
                    method: method,
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: mcpHealthBody,
                    responseStatus: 200,
                    startTime: startTime
                )
            } else if head.method == .GET, path == "/mcp/tools" {
                handleMCPListTools(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/mcp/call" {
                handleMCPCallTool(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/messages" {
                handleAnthropicMessages(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/audio/transcriptions" {
                handleAudioTranscriptions(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/responses" || path == "/v1/responses" {
                handleOpenResponses(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/memory/ingest" {
                handleMemoryIngest(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/memory/context" {
                handleMemoryContext(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if Self.retiredPhonePairingPaths.contains(path), pairingRetiredProvider() {
                sendJSONBody(
                    .gone,
                    Self.retiredPhonePairingBody,
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/pair/hello" {
                handlePairHelloEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/pair/code" || path == "/pair/confirm" {
                handlePairCodeEndpoint(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/pair/unpair" {
                handlePairUnpairEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/pair-invite" {
                handlePairInviteEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/secure/session" {
                handleSecureSessionEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .PUT, path.hasPrefix("/agents/"), path.hasSuffix("/model") {
                handleSetAgentModelEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/workspace-agents/"), path.hasSuffix("/run") {
                handleWorkspaceAgentRunEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/privacy/reviews" {
                handleListPrivacyReviewsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/privacy/reviews/") {
                handleAnswerPrivacyReviewEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/config/approvals" {
                handleListConfigApprovalsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/config/approvals/") {
                handleAnswerConfigApprovalEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path == "/cli/access" {
                handleCLIAccessEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/workflows" || path == "/workflows/runs" {
                handleOwnerWorkflowReadEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, Self.workflowRunCancelID(path) != nil {
                handleWorkflowRunCancelEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/workflows/pending-dialogs" {
                handleListWorkflowDialogsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/workflows/runs/"), path.contains("/dialogs/") {
                handleAnswerWorkflowDialogEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, Self.localWorkflowRunID(path) != nil {
                handleLocalWorkflowRunEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/workflows/runs/"), !path.contains("/dialogs/") {
                handleWorkflowRunStatusEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/computer-use/prompts" || path == "/secrets/prompts" {
                handleListPhonePromptsEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST,
                path.hasPrefix("/computer-use/prompts/") || path.hasPrefix("/secrets/prompts/")
            {
                handleAnswerPhonePromptEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/approvals" {
                handleListApprovalsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/approvals/") {
                handleAnswerApprovalEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/workspaces/agents" {
                handleWorkspaceAgentsEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/projects" {
                handleListProjectsEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path == "/sessions" {
                handleListSessionsEndpoint(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path.hasPrefix("/sessions/"), path.contains("/images/") {
                // Before the `/sessions/{id}` catch-all below.
                handleSessionImageEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/artifacts/") {
                handleArtifactFileEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/sessions/"), path.hasSuffix("/context") {
                // Before the `/sessions/{id}` catch-all below.
                handleSessionContextEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/sessions/"), path.hasSuffix("/truncate") {
                handleSessionTruncateEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/images/jobs/"), path.hasSuffix("/events") {
                handleImageJobEventsEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/runs/"), path.hasSuffix("/events") {
                handleRunEventsEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/conversations/"), path.hasSuffix("/events") {
                handleConversationEventsEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/runs/"), path.hasSuffix("/stop") {
                handleRunStopEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if [.GET, .PATCH, .DELETE].contains(head.method), path.hasPrefix("/sessions/") {
                handleSessionEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path == "/agents" {
                handleCreateAgentEndpoint(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/agents" {
                handleListAgents(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path.hasPrefix("/agents/"), path.hasSuffix("/warm") {
                handleAgentWarmEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/agents/"), path.hasSuffix("/tools/preset") {
                handleAgentToolPresetEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .PATCH || head.method == .DELETE, path.hasPrefix("/agents/"),
                path.split(separator: "/").count == 2
            {
                handleEditAgentEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .PATCH, path.hasPrefix("/agents/"), path.contains("/tools/") {
                handleUpdateAgentToolEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/agents/"), path.hasSuffix("/tools") {
                handleAgentToolsEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/agents/"), path.hasSuffix("/avatar") {
                handleAgentAvatarEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if path.hasPrefix("/agents/"), Self.isHostedWorkflowPath(path),
                head.method == .GET || head.method == .POST
            {
                handleHostedWorkflowEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/agents/") {
                handleGetAgentEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/agents/"), path.hasSuffix("/run") {
                handleAgentRunEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/agents/"), path.hasSuffix("/dispatch") {
                handleDispatchEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if path.hasPrefix("/events/"), let route = EventWebhookIngress.route(for: path) {
                handleEventWebhookEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    route: route,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if path.hasPrefix("/channels/"), let route = AgentChannelWebhookIngress.route(for: path) {
                handleChannelWebhookEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    route: route,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/tasks/"), !path.hasSuffix("/clarify") {
                handleTaskStatusEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .DELETE, path.hasPrefix("/tasks/") {
                handleTaskCancelEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .POST, path.hasPrefix("/tasks/"), path.hasSuffix("/clarify") {
                handleTaskClarifyEndpoint(
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path == "/systemone/models" {
                handleDecisionModels(head: head, context: context)
            } else if head.method == .POST, path == "/systemone" {
                handleSystemOne(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/embeddings" || path == "/embed" {
                handleEmbeddings(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    ollamaFormat: path == "/embed"
                )
            } else if head.method == .GET, path == "/images/models" {
                handleImageModels(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/images/generations" {
                handleImageGenerations(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/images/edits" {
                handleImageEdits(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/images/upscale" {
                handleImageUpscale(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/images/cancel" {
                handleImageCancel(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .GET, path == "/videos/models" {
                handleVideoModels(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/videos/cancel" {
                handleVideoCancel(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/videos/quote" {
                handleVideoQuote(head: head, context: context, startTime: startTime, userAgent: userAgent)
            } else if head.method == .POST, path == "/videos/generations" {
                handleVideoGeneration(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET,
                path.hasPrefix("/videos/jobs/"),
                path.hasSuffix("/content")
            {
                handleVideoContent(
                    path: path,
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if head.method == .GET, path.hasPrefix("/videos/jobs/") {
                handleVideoJob(
                    path: path,
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent
                )
            } else if path.hasPrefix("/plugins/") {
                handlePluginRoute(
                    head: head,
                    context: context,
                    startTime: startTime,
                    userAgent: userAgent,
                    isLoopback: isLoopback
                )
            } else {
                var headers = [("Content-Type", "text/plain; charset=utf-8")]
                headers.append(contentsOf: stateRef.value.corsHeaders)
                let notFoundBody = "Not Found"
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .notFound,
                    headers: headers,
                    body: notFoundBody
                )
                logRequest(
                    method: method,
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: notFoundBody,
                    responseStatus: 404,
                    startTime: startTime
                )
            }

            stateRef.value.requestHead = nil
            stateRef.value.requestBodyBuffer = nil
        }
    }

    /// `/admin/cache-stats` exposes the current vmlx `CacheCoordinator`
    /// counters for loaded models. It is intentionally read-only and does not
    /// load a model by itself; an empty `models` array is the correct cold
    /// startup state.
    private func handleCacheStatsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path

        runRequestTask(priority: .userInitiated) {
            let cached = await ModelRuntime.shared.cachedModelSummaries(refreshTopology: true)
            let lastMemorySafetyLoadDecision =
                await ModelRuntime.shared.lastMemorySafetyLoadDecisionSnapshot()
            let batchDiagnostics = await MLXBatchAdapter.snapshotDiagnostics()
            let inferenceActivities = await InferenceActivityRegistry.shared.snapshot()
            let turboQuantTransitions =
                await MLXBatchAdapter.turboQuantCacheTransitionsSnapshot()
            let lastEffectiveGenerationSettings =
                await MLXBatchAdapter.lastEffectiveGenerationSettingsSnapshot()
            var aggregate: [String: Int] = [
                "prefix_hits": 0,
                "prefix_misses": 0,
                "paged_hits": 0,
                "paged_misses": 0,
                "disk_l2_hits": 0,
                "disk_l2_misses": 0,
                "disk_l2_stores": 0,
                "companion_hits": 0,
                "companion_misses": 0,
                "companion_rederives": 0,
                "ssm_companion_hits": 0,
                "ssm_companion_misses": 0,
                "ssm_companion_rederives": 0,
                "zaya_cca_disk_payload_hits": 0,
                "zaya_cca_disk_payload_misses": 0,
                "zaya_cca_disk_payload_stores": 0,
            ]

            let models: [[String: Any]] = cached.map { summary in
                var row: [String: Any] = [
                    "name": summary.name,
                    "is_current": summary.isCurrent,
                    "weights_bytes": summary.bytes,
                ]
                if let draftStrategy = summary.draftStrategyDescription {
                    row["draft_strategy"] = draftStrategy
                } else {
                    row["draft_strategy"] = NSNull()
                }
                if let nativeMTPDepth = summary.nativeMTPDepth {
                    row["native_mtp_depth"] = nativeMTPDepth
                } else {
                    row["native_mtp_depth"] = NSNull()
                }
                row["native_mtp_status"] = summary.nativeMTPStatus ?? NSNull()
                row["native_mtp_reason"] = summary.nativeMTPReason ?? NSNull()
                row["generation_defaults"] = Self.generationDefaultsJSONObject(
                    summary.generationDefaults
                )
                if let effective = lastEffectiveGenerationSettings[summary.name] {
                    row["last_effective_generation"] = Self.effectiveGenerationSettingsJSONObject(effective)
                } else {
                    row["last_effective_generation"] = NSNull()
                }
                if let active = summary.activeCachePolicy {
                    row["active_cache_policy"] =
                        [
                            "max_kv_size": active.maxKVSize as Any? ?? NSNull(),
                            "long_prompt_multiplier": active.longPromptMultiplier,
                            "paged_ram_enabled": active.pagedRAMEnabled,
                            "disk_l2_enabled": active.diskL2Enabled,
                            "disk_l2_max_gb": active.diskL2MaxGB,
                        ] as [String: Any]
                } else {
                    row["active_cache_policy"] = NSNull()
                }
                guard let stats = summary.cacheStats else {
                    row["cache_enabled"] = false
                    return row
                }

                row["cache_enabled"] = true
                row["is_hybrid"] = stats.isHybrid
                row["is_paged_incompatible"] = stats.isPagedIncompatible
                row["requires_paged_boundary_companion"] =
                    stats.requiresPagedBoundaryCompanion
                let turboQuantTransition = turboQuantTransitions[summary.name]
                let effectiveCacheTopology = Self.effectiveCacheTopology(
                    baseline: summary.cacheTopology,
                    turboQuantTransition: turboQuantTransition
                )
                row["effective_kv_mode"] = ModelRuntime.cacheKVModeTag(
                    for: ServerRuntimeSettingsStore.snapshot().cache,
                    modelName: summary.name,
                    cacheTopology: effectiveCacheTopology
                )
                if let topology = effectiveCacheTopology {
                    row["cache_topology"] = Self.cacheTopologyJSONObject(topology)
                }
                if let transition = turboQuantTransition {
                    row["last_turboquant_cache_transition"] =
                        Self.turboQuantCacheTransitionJSONObject(transition)
                } else {
                    row["last_turboquant_cache_transition"] = NSNull()
                }

                var paged: [String: Any] = ["enabled": stats.pagedEnabled]
                if let pagedStats = stats.pagedStats {
                    paged["total_blocks"] = pagedStats.totalBlocks
                    paged["allocated_blocks"] = pagedStats.allocatedBlocks
                    paged["free_blocks"] = pagedStats.freeBlocks
                    paged["hits"] = pagedStats.cacheHits
                    paged["misses"] = pagedStats.cacheMisses
                    paged["evictions"] = pagedStats.evictions
                    aggregate["paged_hits", default: 0] += pagedStats.cacheHits
                    aggregate["paged_misses", default: 0] += pagedStats.cacheMisses
                    aggregate["prefix_hits", default: 0] += pagedStats.cacheHits
                    aggregate["prefix_misses", default: 0] += pagedStats.cacheMisses
                }
                row["paged_cache"] = paged

                var disk: [String: Any] = ["enabled": stats.diskEnabled]
                if let diskStats = stats.diskStats {
                    disk["hits"] = diskStats.hits
                    disk["misses"] = diskStats.misses
                    disk["stores"] = diskStats.stores
                    disk["store_skips"] = diskStats.storeSkips
                    disk["current_payload_bytes"] = diskStats.currentPayloadBytes
                    disk["current_entry_count"] = diskStats.currentEntryCount
                    disk["evictions"] = diskStats.evictions
                    disk["max_size_bytes"] = diskStats.maxSizeBytes
                    if let resident = summary.residentRAMStats {
                        disk["resident_ram_entries"] = resident.entries
                        disk["resident_ram_bytes"] = resident.bytes
                        disk["resident_ram_hits"] = resident.hits
                        disk["resident_ram_budget_bytes"] = resident.budgetBytes
                    }
                    aggregate["disk_l2_hits", default: 0] += diskStats.hits
                    aggregate["disk_l2_misses", default: 0] += diskStats.misses
                    aggregate["disk_l2_stores", default: 0] += diskStats.stores
                }
                row["block_disk_store"] = disk

                let ssm = stats.ssmStats
                let companionKinds =
                    effectiveCacheTopology?.topologyTags.filter {
                        $0.hasPrefix("companion=")
                    } ?? []
                let hasSSMCompanion = companionKinds.contains("companion=ssm")
                let hasZayaCCACompanion =
                    (effectiveCacheTopology?.zayaCCALayerCount ?? 0) > 0
                if hasZayaCCACompanion, let diskStats = stats.diskStats {
                    row["zaya_cca_disk_payload_restore"] =
                        [
                            "hits": diskStats.hits,
                            "misses": diskStats.misses,
                            "stores": diskStats.stores,
                            "embedded_state": true,
                        ] as [String: Any]
                    aggregate["zaya_cca_disk_payload_hits", default: 0] += diskStats.hits
                    aggregate["zaya_cca_disk_payload_misses", default: 0] += diskStats.misses
                    aggregate["zaya_cca_disk_payload_stores", default: 0] += diskStats.stores
                }
                row["companion_cache"] = [
                    "hits": ssm.hits,
                    "misses": ssm.misses,
                    "rederives": ssm.reDerives,
                    "kinds": companionKinds,
                ]
                if hasSSMCompanion {
                    row["ssm_companion_cache"] = [
                        "hits": ssm.hits,
                        "misses": ssm.misses,
                        "rederives": ssm.reDerives,
                    ]
                }
                aggregate["companion_hits", default: 0] += ssm.hits
                aggregate["companion_misses", default: 0] += ssm.misses
                aggregate["companion_rederives", default: 0] += ssm.reDerives
                if hasSSMCompanion {
                    aggregate["ssm_companion_hits", default: 0] += ssm.hits
                    aggregate["ssm_companion_misses", default: 0] += ssm.misses
                    aggregate["ssm_companion_rederives", default: 0] += ssm.reDerives
                }
                return row
            }

            let runtimeSettings = ServerRuntimeSettingsStore.snapshot()
            let memoryStatus = MemoryStatus.snapshot()
            let memorySafetyPlan = ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
                for: runtimeSettings,
                baseLoadConfiguration: .osaurusProduction,
                host: memoryStatus
            )
            let metadataFallbackTokens = await MainActor.run {
                ChatConfigurationStore.load().contextLength
            }

            var obj: [String: Any] = [
                "status": "ok",
                "timestamp": Date().ISO8601Format(),
                "models": models,
                "aggregate": aggregate,
                "memory_safety": Self.memorySafetyJSONObject(
                    settings: runtimeSettings,
                    plan: memorySafetyPlan,
                    memoryStatus: memoryStatus,
                    lastLoadDecision: lastMemorySafetyLoadDecision
                ),
                "context_policy": [
                    "metadata_fallback_tokens":
                        metadataFallbackTokens as Any? ?? NSNull(),
                    "conversation_safety_margin":
                        ContextBudgetManager.safetyMargin,
                    "saved_kv_retention_override_tokens":
                        runtimeSettings.cache.defaultMaxKVSize as Any? ?? NSNull(),
                    "resolved_kv_retention_tokens":
                        memorySafetyPlan.cache.defaultMaxKVSize as Any? ?? NSNull(),
                ] as [String: Any],
                "storage_locations": Self.storageLocationsJSONObject(),
                "inference_activity": inferenceActivities.map { activity in
                    [
                        "id": activity.id.uuidString.lowercased(),
                        "model": activity.modelName,
                        "source": activity.source.rawValue,
                        "phase": activity.phase.rawValue,
                        "started_at": activity.startedAt.ISO8601Format(),
                        "cancellation_requested": activity.cancellationRequested,
                        "can_cancel": activity.canCancel,
                    ] as [String: Any]
                },
            ]
            if let batchDiagnostics {
                obj["batch_diagnostics"] =
                    [
                        "pending_count": batchDiagnostics.pendingCount,
                        "active_count": batchDiagnostics.activeCount,
                        "active_high_watermark": batchDiagnostics.activeHighWatermark,
                        "decode_split_count": batchDiagnostics.decodeSplitCount,
                        "turbo_quant_compressions": batchDiagnostics.turboQuantCompressions,
                        "is_accepting_requests": batchDiagnostics.isAcceptingRequests,
                        "loaded_model_count": batchDiagnostics.loadedModelCount,
                        "native_mtp_model_count": batchDiagnostics.nativeMTPModelCount,
                        "native_mtp_depth_summary": batchDiagnostics.nativeMTPDepthSummary ?? NSNull(),
                        "cache_enabled_model_count": batchDiagnostics.cacheEnabledModelCount,
                        "hybrid_model_count": batchDiagnostics.hybridModelCount,
                        "paged_incompatible_model_count": batchDiagnostics.pagedIncompatibleModelCount,
                        "prefix_hits": batchDiagnostics.prefixHits,
                        "prefix_misses": batchDiagnostics.prefixMisses,
                        "disk_l2_hits": batchDiagnostics.diskL2Hits,
                        "disk_l2_misses": batchDiagnostics.diskL2Misses,
                        "disk_l2_stores": batchDiagnostics.diskL2Stores,
                        "ssm_companion_hits": batchDiagnostics.ssmCompanionHits,
                        "ssm_companion_misses": batchDiagnostics.ssmCompanionMisses,
                        "ssm_companion_rederives": batchDiagnostics.ssmCompanionReDerives,
                    ] as [String: Any]
            } else {
                obj["batch_diagnostics"] = NSNull()
            }
            let data = try? JSONSerialization.data(withJSONObject: obj, options: .osaurusCanonical)
            let body = data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")]
                + cors

            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: .ok,
                    headers: headers,
                    body: body
                )
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    /// `/admin/generation-settings` exposes the bundle-derived defaults and
    /// the last effective generation settings that were actually submitted to
    /// vmlx. It intentionally avoids `ModelRuntime` so it remains responsive
    /// when an in-flight MLX prepare/decode path is blocked.
    private func handleGenerationSettingsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path

        runRequestTask(priority: .userInitiated) {
            let lastEffectiveGenerationSettings =
                await MLXBatchAdapter.lastEffectiveGenerationSettingsSnapshot()
            var defaultsByModel: [String: Any] = [:]
            var effectiveByModel: [String: Any] = [:]
            for modelName in lastEffectiveGenerationSettings.keys.sorted() {
                if let effective = lastEffectiveGenerationSettings[modelName] {
                    defaultsByModel[modelName] = Self.generationDefaultsJSONObject(effective.modelDefaults)
                    effectiveByModel[modelName] = Self.effectiveGenerationSettingsJSONObject(effective)
                }
            }

            let obj: [String: Any] = [
                "status": "ok",
                "timestamp": Date().ISO8601Format(),
                "source":
                    "last effective settings resolved by Osaurus; stage indicates whether they are pending preload or submitted to vmlx BatchEngine",
                "models": lastEffectiveGenerationSettings.keys.sorted(),
                "generation_defaults_by_model": defaultsByModel,
                "last_effective_generation_by_model": effectiveByModel,
            ]
            let data = try? JSONSerialization.data(withJSONObject: obj, options: .osaurusCanonical)
            let body = data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")]
                + cors

            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: .ok,
                    headers: headers,
                    body: body
                )
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    /// `GET /credits/balance` — read-only Osaurus Router credit balance for
    /// local tools (usage dashboards, menu bar apps). Osaurus signs the router
    /// request itself, so the caller never touches the wallet key. Loopback
    /// skips the global auth gate, so `LocalCreditsBalance.isAuthorized` is
    /// applied here: a verified master key, or the key-less loopback opt-in
    /// for non-browser callers.
    private func handleCreditsBalanceEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path
        let hasVerifiedMasterKey =
            stateRef.value.callerHasVerifiedAccessKey && stateRef.value.callerAccessKeyIsMaster
        let requestHasOrigin = head.headers.contains(name: "Origin")

        runRequestTask(priority: .userInitiated) {
            let response: (status: Int, json: [String: Any])
            if LocalCreditsBalance.isAuthorized(
                callerHasVerifiedMasterKey: hasVerifiedMasterKey,
                allowsUnkeyedLoopbackSpend: OsaurusRouter.allowsUnkeyedLoopbackSpend,
                requestHasOrigin: requestHasOrigin
            ) {
                let result = await OsaurusRouterAccountService.shared.balanceForLocalAPI()
                response = LocalCreditsBalance.response(for: result)
            } else {
                response = (
                    403,
                    LocalCreditsBalance.error(
                        code: "credits_access_not_authorized",
                        message: LocalCreditsBalance.unauthorizedMessage
                    )
                )
            }
            let data = try? JSONSerialization.data(withJSONObject: response.json, options: .osaurusCanonical)
            let body = data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")]
                + cors
            let status = HTTPResponseStatus(statusCode: response.status)

            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: status,
                    headers: headers,
                    body: body
                )
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: response.status,
                startTime: logStartTime
            )
        }
    }

    /// `/admin/runtime-settings` is the automation companion for the Server
    /// Settings panel. GET returns the exact persisted vMLX runtime settings.
    /// PUT accepts a full `VMLXServerRuntimeSettings` JSON document and applies
    /// only runtime-scoped changes; network rebinding still belongs to the
    /// SwiftUI panel / `ServerController` path so an HTTP request cannot
    /// restart the server out from under itself.
    private func handleRuntimeSettingsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path
        let parsedBody = head.method == .PUT ? readRequestBody() : nil

        // Who may get here: loopback callers and master-scoped keys from any
        // origin (unchanged contract — remote automation with the owner's key
        // keeps working). Agent-scoped keys of either origin never reach this
        // handler: the auth gate denies `/admin/*` to them (see
        // `agentScopedRouteRejection`), so a paired peer or a workspace
        // teammate cannot change how this host runs.
        runRequestTask(priority: .userInitiated) {
            let previous = ServerRuntimeSettingsStore.snapshot()

            if head.method == .GET {
                let body = Self.runtimeSettingsResponseBody(
                    settings: previous,
                    previous: nil,
                    effects: [:]
                )
                let headers: [(String, String)] =
                    [("Content-Type", "application/json; charset=utf-8")]
                    + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: version,
                        status: .ok,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: logMethod,
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: nil,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: logStartTime
                )
                return
            }

            guard let parsedBody, !parsedBody.data.isEmpty else {
                let body = Self.errorBody(
                    .openai(type: "invalid_request_error"),
                    message: "Runtime settings PUT requires a JSON VMLXServerRuntimeSettings body."
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: version,
                        status: .badRequest,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: logMethod,
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: parsedBody?.text,
                    responseBody: body,
                    responseStatus: 400,
                    startTime: logStartTime
                )
                return
            }

            let requested: VMLXServerRuntimeSettings
            do {
                requested = try JSONDecoder().decode(
                    VMLXServerRuntimeSettings.self,
                    from: parsedBody.data
                )
            } catch {
                let body = Self.errorBody(
                    .openai(type: "invalid_request_error"),
                    message: "Invalid runtime settings JSON: \(error.localizedDescription)"
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: version,
                        status: .badRequest,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: logMethod,
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: parsedBody.text,
                    responseBody: body,
                    responseStatus: 400,
                    startTime: logStartTime
                )
                return
            }
            var next =
                ServerRuntimeSettingsStore.canonicalizedContextAndKVPolicy(
                    requested
                )
            // Match persistence before computing effects or returning settings.
            // Legacy depth requests select Adaptive without a native depth cap.
            next.mtp = NativeMTPSelectionDefault.adaptiveSelection(next.mtp)

            if previous.network != next.network {
                let body = Self.errorBody(
                    .openai(type: "invalid_request_error"),
                    message:
                        "Network runtime settings require the Server Settings panel because they can restart/rebind the HTTP server. Keep network unchanged for /admin/runtime-settings."
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: version,
                        status: .badRequest,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: logMethod,
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: parsedBody.text,
                    responseBody: body,
                    responseStatus: 400,
                    startTime: logStartTime
                )
                return
            }

            let validationIssues = next.validationIssues()
            let blockingIssues = validationIssues.filter { $0.severity == .error }
            guard blockingIssues.isEmpty else {
                let obj: [String: Any] = [
                    "error": [
                        "message": "Runtime settings contain validation errors.",
                        "type": "invalid_request_error",
                        "issues": blockingIssues.map(Self.settingsIssueJSONObject),
                    ] as [String: Any]
                ]
                let data = try? JSONSerialization.data(withJSONObject: obj, options: .osaurusCanonical)
                let body = data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: version,
                        status: .badRequest,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: logMethod,
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: parsedBody.text,
                    responseBody: body,
                    responseStatus: 400,
                    startTime: logStartTime
                )
                return
            }

            // Use the Settings lifecycle decisions: an MTP depth/policy edit
            // invalidates the request snapshot, not the resident weights.
            // Preserve this endpoint's existing compiled-decode refresh
            // receipt; a reload still does not replace its required restart.
            let loadedModelRefreshNeeded =
                ServerController.loadedModelRuntimeInputsRequireRefresh(previous: previous, next: next)
                || previous.effectivePerformance.compiledDecode != next.effectivePerformance.compiledDecode
            let runtimeConfigInvalidated =
                ServerController.runtimeConfigInputsRequireInvalidate(previous: previous, next: next)
            // Compiled decode is a process-startup lever (see above): a change
            // to it only takes effect after restarting Osaurus, so report that
            // explicitly rather than letting the toggle look live.
            let compiledDecodeRestartRequired =
                previous.effectivePerformance.compiledDecode
                != next.effectivePerformance.compiledDecode

            ServerRuntimeSettingsStore.save(next)
            // Same per-model decision as the Settings path: a speculative-only change unloads only the resident
            // models whose loaded graph does not serve the new selection (`applySpeculativeLoadChange`).
            if previous.effectivePerformance.compiledDecode == next.effectivePerformance.compiledDecode,
                ServerController.onlySpeculativeLoadInputsChanged(previous: previous, next: next)
            {
                _ = await ModelRuntime.shared.applySpeculativeLoadChange(settings: next)
                await ModelRuntime.shared.refreshDiskCacheCaps()
            } else if loadedModelRefreshNeeded {
                await ModelRuntime.shared.clearAll()
            } else {
                await ModelRuntime.shared.refreshDiskCacheCaps()
            }
            if runtimeConfigInvalidated {
                await ModelRuntime.shared.invalidateConfig()
            }

            let effects: [String: Any] = [
                "loaded_model_refresh_needed": loadedModelRefreshNeeded,
                "runtime_config_invalidated": runtimeConfigInvalidated,
                "compiled_decode_restart_required": compiledDecodeRestartRequired,
                "network_restart_rejected": false,
                "validation_warnings":
                    validationIssues
                    .filter { $0.severity == .warning }
                    .map(Self.settingsIssueJSONObject),
            ]
            let body = Self.runtimeSettingsResponseBody(
                settings: next,
                previous: previous,
                effects: effects
            )
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")]
                + cors
            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: .ok,
                    headers: headers,
                    body: body
                )
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: parsedBody.text,
                responseBody: body,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    /// `/admin/config/*` — the automation companion for `osaurus_config`:
    /// export the declarative YAML document, plan a diff, or apply one.
    /// STRICTLY loopback-only: unlike other admin routes (where a valid
    /// access key admits remote callers), configuration control never
    /// leaves the machine — a leaked key must not be able to rewrite
    /// agents, tools, or MCP endpoints. Gated on the PHYSICAL loopback
    /// address (`isPhysicalLoopbackConnection`) rather than the
    /// `trustLoopback` policy flag, so the local CLI keeps working when
    /// the server binds 0.0.0.0; relay-tunnel traffic is still
    /// excluded. Same engine as the chat tool
    /// (`ConfigYAML` → `ConfigPlanner` → `ConfigApplier`) so validation,
    /// merge semantics, secret handling, and high-risk classification are
    /// identical; the interactive approval card is replaced by an explicit
    /// `confirm_high_risk` flag that the caller must set after seeing the
    /// plan (409 otherwise).
    enum ConfigAdminOperation {
        case export
        case schema
        case plan
        case apply
    }

    /// Query parameter lookup for admin GET routes (`?format=json`).
    private static func queryParameter(_ name: String, in uri: String) -> String? {
        guard let q = uri.split(separator: "?").dropFirst().first else { return nil }
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2, kv[0] == name {
                return kv[1].removingPercentEncoding ?? kv[1]
            }
        }
        return nil
    }

    private func handleConfigAdminEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String,
        isLoopback: Bool,
        operation: ConfigAdminOperation
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path
        let parsedBody = head.method == .POST ? readRequestBody() : nil

        func respond(status: HTTPResponseStatus, body: String) {
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")] + cors
            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: status,
                    headers: headers,
                    body: body
                )
            }
            // A config document describes the user's whole setup (agent
            // prompts, folder paths, MCP endpoints). Never persist it to the
            // request log — record only its size.
            let redactedRequestBody = parsedBody.map {
                "[/admin/config body redacted — \($0.data.count) bytes]"
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: redactedRequestBody,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: logStartTime
            )
        }

        func respondError(status: HTTPResponseStatus, message: String) {
            respond(
                status: status,
                body: Self.errorBody(.openai(type: "invalid_request_error"), message: message)
            )
        }

        guard isLoopback else {
            respondError(
                status: .forbidden,
                message:
                    "/admin/config/* is restricted to local (loopback) callers. "
                    + "Run the osaurus CLI on this machine or use the Osaurus app."
            )
            return
        }

        if head.method == .POST {
            // The YAML payload is capped at `maxDocumentBytes`; refuse JSON
            // envelopes meaningfully beyond that instead of buffering up to
            // the generic request limit (default 32 MB) before rejecting.
            let envelopeLimit = OsaurusConfigTool.maxDocumentBytes + 64 * 1024
            if let parsedBody, parsedBody.data.count > envelopeLimit {
                respondError(
                    status: .payloadTooLarge,
                    message:
                        "Request body too large (max \(envelopeLimit / 1024) KB; the YAML "
                        + "document itself is capped at \(OsaurusConfigTool.maxDocumentBytes / 1024) KB)."
                )
                return
            }
            if let contentType = head.headers.first(name: "Content-Type"),
                !contentType.lowercased().contains("application/json")
            {
                respondError(
                    status: .unsupportedMediaType,
                    message: "POST /admin/config/* expects Content-Type: application/json."
                )
                return
            }
        }

        let requestURI = head.uri
        runRequestTask(priority: .userInitiated) {
            switch operation {
            case .export:
                guard
                    let format = ConfigDocumentFormat.parse(
                        Self.queryParameter("format", in: requestURI))
                else {
                    respondError(status: .badRequest, message: "`format` must be yaml or json.")
                    return
                }
                let document = await ConfigExporter.exportOffMain(sections: nil)
                do {
                    switch format {
                    case .yaml:
                        let yaml = try ConfigYAML.encode(document)
                        respond(status: .ok, body: Self.configAdminBody(["yaml": yaml]))
                    case .json:
                        let json = try ConfigJSON.encode(document)
                        respond(status: .ok, body: Self.configAdminBody(["json": json]))
                    }
                } catch {
                    respondError(
                        status: .internalServerError,
                        message: "Failed to render the document: \(error.localizedDescription)"
                    )
                }

            case .schema:
                guard
                    let format = ConfigDocumentFormat.parse(
                        Self.queryParameter("format", in: requestURI))
                else {
                    respondError(status: .badRequest, message: "`format` must be yaml or json.")
                    return
                }
                switch format {
                case .yaml:
                    respond(
                        status: .ok,
                        body: Self.configAdminBody([
                            "schema": ConfigSchemaReference.text,
                            "sections": ConfigSectionID.allNames,
                        ]))
                case .json:
                    respond(
                        status: .ok,
                        body: Self.configAdminBody([
                            "json_schema": ConfigManifest.jsonSchema(),
                            "sections": ConfigSectionID.allNames,
                        ]))
                }

            case .plan, .apply:
                guard let parsedBody, !parsedBody.data.isEmpty,
                    let request = try? JSONSerialization.jsonObject(with: parsedBody.data)
                        as? [String: Any]
                else {
                    respondError(
                        status: .badRequest,
                        message:
                            "POST a JSON body: {\"yaml\": \"<document>\"} (the document may be "
                            + "YAML or JSON text) or {\"template\": \"<saved name>\"}, plus "
                            + "optional \"prune\" and (for apply) \"confirm_high_risk\" booleans."
                    )
                    return
                }
                // Same coercion as the tool: accepts true/"true"/1 so raw
                // HTTP clients sending string booleans aren't silently false.
                let prune = ArgumentCoercion.bool(request["prune"]) ?? false

                let yaml: String
                let inline = (request["yaml"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let templateName = (request["template"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let inline, !inline.isEmpty {
                    guard templateName == nil || templateName?.isEmpty == true else {
                        respondError(
                            status: .badRequest,
                            message: "Pass `yaml` OR `template`, not both."
                        )
                        return
                    }
                    yaml = inline
                } else if let templateName, !templateName.isEmpty {
                    switch ConfigTemplateStore.load(name: templateName) {
                    case .success(let contents): yaml = contents
                    case .failure(let message):
                        respondError(status: .badRequest, message: message)
                        return
                    }
                } else {
                    respondError(
                        status: .badRequest,
                        message: "Provide the document as `yaml` (inline) or `template` (saved name)."
                    )
                    return
                }
                guard yaml.utf8.count <= OsaurusConfigTool.maxDocumentBytes else {
                    respondError(
                        status: .badRequest,
                        message:
                            "Document too large (max \(OsaurusConfigTool.maxDocumentBytes / 1024) KB)."
                    )
                    return
                }

                let document: OsaurusConfigDocument
                do {
                    document = try ConfigYAML.decode(yaml)
                } catch let error as ConfigYAMLError {
                    respond(
                        status: .badRequest,
                        body: Self.configAdminBody([
                            "error": [
                                "message": "Document is invalid — nothing was changed.",
                                "type": "invalid_request_error",
                                "issues": error.messages,
                            ] as [String: Any]
                        ])
                    )
                    return
                } catch {
                    respondError(
                        status: .badRequest,
                        message: "Could not parse YAML: \(error.localizedDescription)"
                    )
                    return
                }

                let plan: ConfigPlan
                do {
                    plan = try await MainActor.run { [document] in
                        try ConfigPlanner.plan(document: document, prune: prune)
                    }
                } catch let issues as ConfigPlanIssues {
                    respond(
                        status: .badRequest,
                        body: Self.configAdminBody([
                            "error": [
                                "message": "Document is invalid — nothing was changed.",
                                "type": "invalid_request_error",
                                "issues": issues.issues,
                            ] as [String: Any]
                        ])
                    )
                    return
                } catch {
                    respondError(status: .internalServerError, message: error.localizedDescription)
                    return
                }

                if case .plan = operation {
                    var payload = plan.payload()
                    payload["summary"] = plan.summaryText()
                    payload["prune"] = prune
                    respond(status: .ok, body: Self.configAdminBody(payload))
                    return
                }

                if plan.isEmpty {
                    respond(
                        status: .ok,
                        body: Self.configAdminBody([
                            "status": "no_changes",
                            "summary": plan.summaryText(),
                        ])
                    )
                    return
                }

                // The CLI/HTTP replacement for the in-app high-risk approval
                // card: the caller must have SEEN the risks (via plan or this
                // 409) and resend with the explicit flag.
                let confirmed = ArgumentCoercion.bool(request["confirm_high_risk"]) ?? false
                if plan.hasHighRiskChanges && !confirmed {
                    respond(
                        status: .conflict,
                        body: Self.configAdminBody([
                            "status": "high_risk_confirmation_required",
                            "message":
                                "This document contains high-risk changes. Review the risks and "
                                + "resend with \"confirm_high_risk\": true to apply.",
                            "risks": plan.risks,
                            "summary": plan.summaryText(),
                        ])
                    )
                    return
                }

                let results = await ConfigApplier.apply(document: document, prune: prune, caller: .adminAPI)
                let failed = results.filter { $0.status == .failed }
                let cancelled = results.filter { $0.status == .cancelled }
                let started = results.filter { $0.status == .started }
                // Mirror the tool: "applied" means everything landed;
                // fire-and-forget downloads report as still running and
                // user-cancelled steps make the apply partial, not clean.
                let applyStatus: String
                if !failed.isEmpty || !cancelled.isEmpty {
                    applyStatus = "partial"
                } else if !started.isEmpty {
                    applyStatus = "applied_downloads_running"
                } else {
                    applyStatus = "applied"
                }
                var payload: [String: Any] = [
                    "status": applyStatus,
                    "results": results.map { $0.payload },
                ]
                var notes: [String] = []
                if !cancelled.isEmpty {
                    notes.append(
                        "\(cancelled.count) change(s) were cancelled by the user and did not land.")
                }
                let needsAction = results.filter { $0.status == .needsUserAction }
                if !needsAction.isEmpty {
                    notes.append(
                        "\(needsAction.count) change(s) need a step finished in the Osaurus app "
                            + "(credentials never travel through this endpoint).")
                }
                if !started.isEmpty {
                    notes.append(
                        "\(started.count) download(s) started — poll `osaurus status` "
                            + "or the app for completion.")
                }
                if !notes.isEmpty { payload["note"] = notes.joined(separator: " ") }
                respond(status: .ok, body: Self.configAdminBody(payload))
            }
        }
    }

    private static func configAdminBody(_ object: [String: Any]) -> String {
        jsonObjectString(object)
    }

    /// `/admin/import/*` — the running-app side of `osaurus import`.
    /// `plan` checks a bundle against this Mac without changing anything
    /// (`{"bundle_path", "operations": [{"action", "kind", "name"}]}` ->
    /// `{"issues", "warnings"}`); `apply` applies a request the CLI already
    /// queued (`{"id"}` -> the request's `ImportResult`). Loopback-only on
    /// the physical address for the same reason as `/admin/config/*`: it
    /// installs agents and MCP servers.
    private func handleImportAdminEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String,
        isLoopback: Bool
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let parsedBody = readRequestBody()

        func respond(status: HTTPResponseStatus, body: String) {
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")] + cors
            hop {
                logSelf.sendResponse(
                    context: ctx.value, version: version, status: status, headers: headers, body: body)
            }
            logSelf.logRequest(
                method: method,
                path: path,
                userAgent: userAgent,
                requestBody: "[/admin/import body — \(parsedBody.data.count) bytes]",
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        func respondError(status: HTTPResponseStatus, message: String) {
            respond(status: status, body: Self.errorBody(.openai(type: "invalid_request_error"), message: message))
        }

        guard isLoopback else {
            respondError(
                status: .forbidden,
                message: "/admin/import/* is restricted to local (loopback) callers. Run `osaurus import` on this Mac.")
            return
        }
        guard !parsedBody.data.isEmpty, parsedBody.data.count <= 256 * 1024,
            let request = try? JSONSerialization.jsonObject(with: parsedBody.data) as? [String: Any]
        else {
            respondError(status: .badRequest, message: "POST a JSON object body (at most 256 KB).")
            return
        }

        runRequestTask(priority: .userInitiated) {
            if path == "/admin/import/plan" {
                guard let bundlePath = request["bundle_path"] as? String, !bundlePath.isEmpty else {
                    respondError(status: .badRequest, message: "`bundle_path` is required.")
                    return
                }
                let operations = ((request["operations"] as? [[String: Any]]) ?? []).compactMap {
                    raw -> ImportOperation? in
                    guard let kind = (raw["kind"] as? String).flatMap(BundleItemKind.init(rawValue:)),
                        let name = raw["name"] as? String
                    else { return nil }
                    let action = (raw["action"] as? String).flatMap(ImportAction.init(rawValue:)) ?? .install
                    return ImportOperation(action: action, kind: kind, name: name, explicit: true)
                }
                let checked = await PendingImportProcessor.shared.plan(
                    bundleAt: URL(fileURLWithPath: bundlePath, isDirectory: true), operations: operations)
                respond(
                    status: .ok,
                    body: Self.jsonObjectString(["issues": checked.issues, "warnings": checked.warnings]))
                return
            }

            guard let id = request["id"] as? String, !id.isEmpty else {
                respondError(status: .badRequest, message: "`id` (the queued request id) is required.")
                return
            }
            guard let result = await PendingImportProcessor.shared.process(requestId: id) else {
                respondError(
                    status: .unprocessableEntity,
                    message: "No queued import request \(id). It may have been cancelled with `osaurus import remove`.")
                return
            }
            guard let data = try? ImportQueue.encoder().encode(result) else {
                respondError(status: .internalServerError, message: "Could not encode the import result.")
                await PendingImportProcessor.shared.applyDeferredSettings()
                return
            }
            respond(status: .ok, body: String(decoding: data, as: UTF8.self))
            await PendingImportProcessor.shared.applyDeferredSettings()
        }
    }

    /// A response body from a dictionary, properly escaped whatever the
    /// strings in it hold.
    private static func jsonObjectString(_ object: [String: Any]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical)
        return data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func runtimeSettingsResponseBody(
        settings: VMLXServerRuntimeSettings,
        previous: VMLXServerRuntimeSettings?,
        effects: [String: Any]
    ) -> String {
        var obj: [String: Any] = [
            "status": "ok",
            "timestamp": Date().ISO8601Format(),
            "settings": runtimeSettingsJSONObject(settings),
            "effects": effects,
        ]
        if let previous {
            obj["previous_settings"] = runtimeSettingsJSONObject(previous)
        }
        let data = try? JSONSerialization.data(withJSONObject: obj, options: .osaurusCanonical)
        return data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func runtimeSettingsJSONObject(
        _ settings: VMLXServerRuntimeSettings
    ) -> Any {
        guard let data = try? JSONEncoder().encode(settings),
            let object = try? JSONSerialization.jsonObject(with: data)
        else {
            return [:]
        }
        return object
    }

    /// Storage-location standards audit block for `/admin/cache-stats`.
    /// Read-only probe + pure classification; see issue #1422 and
    /// `docs/STORAGE.md` (Storage Location Standards).
    private static func storageLocationsJSONObject() -> [String: Any] {
        StorageLocationStandards.jsonObject(for: StorageLocationStandards.currentReport())
    }

    private static func memorySafetyJSONObject(
        settings: VMLXServerRuntimeSettings,
        plan: VMLXResolvedMemorySafetyPlan,
        memoryStatus: MemoryStatus,
        lastLoadDecision: ModelRuntime.MemorySafetyLoadDecision?
    ) -> [String: Any] {
        let memorySafety = settings.memorySafety
        let validationIssues = memorySafety.validationIssues()
        let issues = validationIssues + plan.blockingIssues
        var object: [String: Any] = [
            "mode": memorySafety.mode.rawValue,
            "slider": memorySafety.slider,
            "automatic_memory_limits_disabled":
                ServerRuntimeSettingsStore.automaticMemoryLimitsDisabled(for: settings),
            "allowed": plan.blockingIssues.isEmpty,
            "display_summary": plan.displaySummary,
            "resolved_physical_memory_bytes": plan.resolvedPhysicalMemoryBytes,
            "resolved_load_budget_bytes": plan.resolvedLoadBudgetBytes as Any? ?? NSNull(),
            "load_configuration": loadConfigurationJSONObject(plan.loadConfiguration),
            "cache": cacheSettingsJSONObject(plan.cache),
            "concurrency": concurrencySettingsJSONObject(plan.concurrency),
            "memory_status": memoryStatusJSONObject(memoryStatus),
            "warnings": plan.warnings,
            "blocking_issues": plan.blockingIssues.map(settingsIssueJSONObject),
            "validation_issues": validationIssues.map(settingsIssueJSONObject),
            "issues": issues.map(settingsIssueJSONObject),
        ]
        if let decision = lastLoadDecision {
            object["last_load_decision"] =
                [
                    "model": decision.modelName,
                    "estimated_working_set_bytes":
                        decision.estimatedWorkingSetBytes as Any? ?? NSNull(),
                    "resolved_load_budget_bytes":
                        decision.resolvedLoadBudgetBytes as Any? ?? NSNull(),
                    "allowed": decision.allowed,
                    "display_summary": decision.displaySummary,
                    "use_mmap_safetensors": decision.useMmapSafetensors,
                    "blocking_issues": decision.blockingIssues,
                    "timestamp": decision.timestamp.ISO8601Format(),
                ] as [String: Any]
        } else {
            object["last_load_decision"] = NSNull()
        }
        return object
    }

    private static func loadConfigurationJSONObject(
        _ configuration: LoadConfiguration
    ) -> [String: Any] {
        [
            "memory_limit": residentCapJSONObject(configuration.memoryLimit),
            "max_resident_bytes": residentCapJSONObject(configuration.maxResidentBytes),
            "use_mmap_safetensors": configuration.useMmapSafetensors,
            "native_mtp": configuration.nativeMTP,
            "deepseek_v4_activation_qat":
                configuration.deepseekV4ActivationQAT as Any? ?? NSNull(),
        ]
    }

    private static func cacheSettingsJSONObject(
        _ cache: VMLXServerCacheSettings
    ) -> [String: Any] {
        [
            "prefix_enabled": cache.prefix.enabled,
            "prefix_memory_limit_mb": cache.prefix.memoryLimitMB as Any? ?? NSNull(),
            "prefix_memory_percent": cache.prefix.memoryPercent as Any? ?? NSNull(),
            "prefix_ttl_minutes": cache.prefix.ttlMinutes as Any? ?? NSNull(),
            "paged_kv_enabled": cache.pagedKV.enabled,
            "paged_kv_block_size": cache.pagedKV.blockSize as Any? ?? NSNull(),
            "paged_kv_max_blocks": cache.pagedKV.maxBlocks as Any? ?? NSNull(),
            "block_disk_enabled": cache.blockDisk.enabled,
            "block_disk_max_size_percent": cache.blockDisk.maxSizePercent as Any? ?? NSNull(),
            "block_disk_requested_size_gb": cache.blockDisk.maxSizeGB as Any? ?? NSNull(),
            "block_disk_max_size_gb": ModelRuntime.diskCacheCap(
                for: cache, directory: ModelRuntime.cacheDiskDirectoryOverride(for: cache)
                    ?? OsaurusPaths.diskKVCache()).capGB,
            "block_disk_directory": cache.blockDisk.directory as Any? ?? NSNull(),
            "legacy_disk_enabled": cache.legacyDisk.enabled,
            "live_kv_codec": cache.liveKVCodec.rawValue,
            "stored_kv_codec": cache.storedKVCodec.rawValue,
            "turbo_quant_key_bits": cache.turboQuantKeyBits as Any? ?? NSNull(),
            "turbo_quant_value_bits": cache.turboQuantValueBits as Any? ?? NSNull(),
            "default_max_kv_size": cache.defaultMaxKVSize as Any? ?? NSNull(),
            "long_prompt_multiplier": cache.longPromptMultiplier,
            "enable_ssm_rederive": cache.enableSSMReDerive,
        ]
    }

    private static func generationDefaultsJSONObject(
        _ defaults: LocalGenerationDefaults.Defaults
    ) -> [String: Any] {
        [
            "max_tokens": defaults.maxTokens as Any? ?? NSNull(),
            "temperature": defaults.temperature as Any? ?? NSNull(),
            "top_p": defaults.topP as Any? ?? NSNull(),
            "top_k": defaults.topK as Any? ?? NSNull(),
            "min_p": defaults.minP as Any? ?? NSNull(),
            "repetition_penalty": defaults.repetitionPenalty as Any? ?? NSNull(),
            "do_sample": defaults.doSample as Any? ?? NSNull(),
        ]
    }

    private static func effectiveGenerationSettingsJSONObject(
        _ settings: MLXBatchAdapter.EffectiveGenerationSettings
    ) -> [String: Any] {
        [
            "stage": settings.stage,
            "temperature": settings.temperature,
            "max_tokens": settings.maxTokens,
            "top_p": settings.topP,
            "top_k": settings.topK,
            "min_p": settings.minP,
            "repetition_penalty": settings.repetitionPenalty as Any? ?? NSNull(),
            "presence_penalty": settings.presencePenalty as Any? ?? NSNull(),
            "frequency_penalty": settings.frequencyPenalty as Any? ?? NSNull(),
            "draft_strategy": settings.draftStrategy as Any? ?? NSNull(),
            "mtp_fallback_reason": settings.mtpFallbackReason as Any? ?? NSNull(),
            "compiled_batch_decode": settings.compiledBatchDecode,
            "mtp_greedy_enforced": settings.mtpGreedyEnforced,
            "sampler_was_changed": settings.samplerWasChanged,
        ]
    }

    private static func concurrencySettingsJSONObject(
        _ concurrency: VMLXServerConcurrencySettings
    ) -> [String: Any] {
        [
            "max_concurrent_sequences": concurrency.maxConcurrentSequences as Any? ?? NSNull(),
            "prefill_batch_size": concurrency.prefillBatchSize as Any? ?? NSNull(),
            "prefill_step_size": concurrency.prefillStepSize as Any? ?? NSNull(),
            "completion_batch_size": concurrency.completionBatchSize as Any? ?? NSNull(),
            "continuous_batching": concurrency.continuousBatching,
            "smelt_mode": concurrency.smeltMode.rawValue,
        ]
    }

    private static func memoryStatusJSONObject(_ status: MemoryStatus) -> [String: Any] {
        let allocator = MLX.Memory.snapshot()
        return [
            "gpu_architecture": MLX.GPU.deviceInfo().architecture,
            "memory_limit": status.memoryLimit,
            "cache_limit": status.cacheLimit,
            "recommended_working_set_bytes": status.recommendedWorkingSetBytes as Any? ?? NSNull(),
            "physical_memory": status.physicalMemory,
            "current_rss": status.currentRSS,
            // Limits are not occupancy. Keep live allocator counters and
            // kernel headroom visible for delegation/retention diagnosis.
            "mlx_active_bytes": allocator.activeMemory,
            "mlx_cached_bytes": allocator.cacheMemory,
            "mlx_peak_bytes": allocator.peakMemory,
            "host_reclaimable_bytes": ChatResidencyHandoff.sampledAvailableMemoryBytes() as Any? ?? NSNull(),
            "host_memory_pressure": SubagentMemoryPressure.sampled().rawValue,
        ]
    }

    private static func residentCapJSONObject(_ cap: ResidentCap) -> [String: Any] {
        switch cap {
        case .unlimited:
            return ["kind": "unlimited", "value": NSNull()]
        case .fraction(let fraction):
            return ["kind": "fraction", "value": fraction]
        case .absolute(let bytes):
            return ["kind": "absolute", "value": bytes]
        }
    }

    private static func settingsIssueJSONObject(
        _ issue: VMLXServerSettingsIssue
    ) -> [String: Any] {
        [
            "severity": issue.severity.rawValue,
            "field": issue.field,
            "message": issue.message,
        ]
    }

    // MARK: - Plugin Route Handler

    private func handlePluginRoute(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        isLoopback: Bool
    ) {
        let path = stateRef.value.normalizedPath
        let method = head.method.rawValue
        let corsHeaders = stateRef.value.corsHeaders

        // Parse: /plugins/<pluginId>/<subpath>
        let segments = path.dropFirst("/plugins/".count)
        guard let slashIdx = segments.firstIndex(of: "/") else {
            sendPluginError(
                context: context,
                head: head,
                status: .notFound,
                message: "Invalid plugin route",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
            return
        }
        let pluginId = String(segments[..<slashIdx])
        let subpath = String(segments[slashIdx...])

        // Reject path traversal
        if pluginId.contains("..") || subpath.contains("..") {
            sendPluginError(
                context: context,
                head: head,
                status: .badRequest,
                message: "Invalid path",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
            return
        }

        let loop = context.eventLoop
        let ctxBound = NIOLoopBound(context, eventLoop: loop)
        let bodyBuffer = stateRef.value.requestBodyBuffer
        let uri = head.uri
        let headersDict = Dictionary(
            head.headers.map { ($0.name.lowercased(), $0.value) },
            uniquingKeysWith: { $1 }
        )
        let version = head.version

        // All plugin route access requires an agent context.
        // Accept either the `X-Osaurus-Agent-Id` header (preferred for SDK
        // and tunnel callers) or the `osr_agent` query parameter (for
        // browser-launched web UIs that cannot set custom headers on the
        // top-level navigation). The injected `window.__osaurus` script
        // then carries the same id forward to the page's fetch calls.
        let queryAgent: String? = {
            guard let q = head.uri.split(separator: "?").dropFirst().first else { return nil }
            for pair in q.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2, kv[0] == "osr_agent" {
                    return kv[1].removingPercentEncoding ?? kv[1]
                }
            }
            return nil
        }()
        let agentIdStr = headersDict["x-osaurus-agent-id"] ?? queryAgent
        guard let agentIdStr, let agentUUID = UUID(uuidString: agentIdStr) else {
            sendPluginError(
                context: context,
                head: head,
                status: .unauthorized,
                message:
                    "Plugin routes require an agent context (X-Osaurus-Agent-Id header or osr_agent query parameter)",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
            return
        }

        // Narrow MainActor scope: only the few lookups that need it run on
        // MainActor. Route matching, auth, JSON encoding, plugin invocation,
        // and response handling all run off MainActor to avoid serializing
        // concurrent requests through the main thread.
        // Tie the plugin handler task to the channel lifecycle so a client
        // disconnect / idle-timeout cancels in-flight plugin work instead of
        // leaving it running (and the registry entry pinned) for a dead
        // connection. Mirrors `runRequestTask`.
        let pluginTaskId = UUID()
        let pluginRegistry = requestTasks
        let task = Task {
            defer { pluginRegistry.remove(id: pluginTaskId) }
            let loaded = await MainActor.run {
                PluginManager.shared.loadedPlugin(for: pluginId)
            }
            guard let loaded else {
                return self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .notFound,
                    message: "Plugin not found: \(pluginId)",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }

            let manifest = loaded.plugin.manifest

            // Check for static web serving first. Segment-boundary matching
            // via the shared helper: mount `/ui` must NOT capture `/ui-other`
            // (a bare `hasPrefix` did, disagreeing with the load-time
            // web/route overlap validation in PluginManager).
            if let webSpec = loaded.webConfig {
                if PluginManifest.WebSpec.mountCaptures(subpath: subpath, mount: webSpec.mount) {
                    // Tunnel exposure gate: web UIs are loopback-only by
                    // default. Plugins must opt in via `capabilities.web.tunnel_exposed`
                    // for the static UI to be reachable over the tunnel.
                    // We return 404 (not 403) so the existence of the
                    // route is not advertised to outside callers.
                    if !isLoopback && !webSpec.isTunnelExposed {
                        return self.sendPluginErrorFromTask(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            status: .notFound,
                            message: "No matching route",
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }
                    if webSpec.auth == .owner && !self.isValidOwnerAuth(headers: headersDict) {
                        return self.sendPluginErrorFromTask(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            status: .unauthorized,
                            message: "Authentication required",
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }

                    // Check for dev proxy configuration
                    if let proxyURL = Self.loadDevProxyURL(for: pluginId) {
                        let relPath = PluginManifest.WebSpec.relativeSubpath(
                            subpath: subpath,
                            mount: webSpec.mount
                        )
                        let targetPath = relPath.isEmpty ? "/" : relPath
                        // Forward the original method/headers/body so HMR,
                        // POST APIs, and any non-GET dev-server traffic
                        // works during plugin development.
                        let proxyBody: Data? = {
                            guard let buf = bodyBuffer, buf.readableBytes > 0 else { return nil }
                            return Data(buffer: buf)
                        }()
                        return await self.proxyToDevServer(
                            proxyBaseURL: proxyURL,
                            targetPath: targetPath,
                            pluginId: pluginId,
                            apiMount: webSpec.api_mount ?? "/api",
                            agentId: agentIdStr,
                            requestMethod: method,
                            requestHeaders: headersDict,
                            requestBody: proxyBody,
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }

                    let relPath = PluginManifest.WebSpec.relativeSubpath(
                        subpath: subpath,
                        mount: webSpec.mount
                    )
                    let filePath: String
                    if relPath.isEmpty || relPath == "/" {
                        filePath = webSpec.entry
                    } else {
                        filePath = relPath.hasPrefix("/") ? String(relPath.dropFirst()) : relPath
                    }

                    let versionDir = URL(fileURLWithPath: loaded.plugin.bundlePath).deletingLastPathComponent()
                    let webDir = versionDir.appendingPathComponent(webSpec.static_dir, isDirectory: true)
                    let fileURL = webDir.appendingPathComponent(filePath)

                    guard
                        let resolvedFileURL = Self.containedPluginStaticFileURL(
                            for: fileURL,
                            webDirectory: webDir
                        )
                    else {
                        return self.sendPluginErrorFromTask(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            status: .forbidden,
                            message: "Access denied",
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }

                    let apiMount = webSpec.api_mount ?? "/api"
                    if FileManager.default.fileExists(atPath: resolvedFileURL.path) {
                        return self.serveStaticFile(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            filePath: resolvedFileURL.path,
                            pluginId: pluginId,
                            apiMount: apiMount,
                            agentId: agentIdStr,
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }

                    // SPA fallback: serve entry point for non-file paths
                    let entryURL = webDir.appendingPathComponent(webSpec.entry)
                    guard
                        let resolvedEntryURL = Self.containedPluginStaticFileURL(
                            for: entryURL,
                            webDirectory: webDir
                        )
                    else {
                        return self.sendPluginErrorFromTask(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            status: .forbidden,
                            message: "Access denied",
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }
                    if FileManager.default.fileExists(atPath: resolvedEntryURL.path) {
                        return self.serveStaticFile(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            filePath: resolvedEntryURL.path,
                            pluginId: pluginId,
                            apiMount: apiMount,
                            agentId: agentIdStr,
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }

                    return self.sendPluginErrorFromTask(
                        loop: loop,
                        ctxBound: ctxBound,
                        version: version,
                        status: .notFound,
                        message: "File not found",
                        corsHeaders: corsHeaders,
                        startTime: startTime,
                        method: method,
                        path: path,
                        userAgent: userAgent
                    )
                }
            }

            // Dynamic route matching with path-parameter extraction.
            guard let routeMatch = manifest.matchRouteWithParams(method: method, subpath: subpath) else {
                return self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .notFound,
                    message: "No matching route",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }
            let route = routeMatch.route

            // Tunnel exposure gate: dynamic routes are loopback-only by
            // default. Plugins must opt in via `tunnel_exposed: true` on
            // the route spec for it to be reachable over the tunnel.
            // We return 404 (not 403) so route existence isn't leaked.
            if !isLoopback && !route.isTunnelExposed {
                return self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .notFound,
                    message: "No matching route",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }

            switch route.auth {
            case .owner:
                if !self.isValidOwnerAuth(headers: headersDict) {
                    return self.sendPluginErrorFromTask(
                        loop: loop,
                        ctxBound: ctxBound,
                        version: version,
                        status: .unauthorized,
                        message: "Authentication required",
                        corsHeaders: corsHeaders,
                        startTime: startTime,
                        method: method,
                        path: path,
                        userAgent: userAgent
                    )
                }
            case .none, .verify:
                if !PluginRateLimiter.shared.allow(pluginId: pluginId) {
                    return self.sendPluginErrorFromTask(
                        loop: loop,
                        ctxBound: ctxBound,
                        version: version,
                        status: .tooManyRequests,
                        message: "Rate limit exceeded",
                        corsHeaders: corsHeaders,
                        startTime: startTime,
                        method: method,
                        path: path,
                        userAgent: userAgent
                    )
                }
            }

            guard loaded.plugin.hasRouteHandler else {
                return self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .notImplemented,
                    message: "Plugin does not support route handling",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }

            let queryParams = OsaurusHTTPRequest.parseQueryParams(from: uri)

            var bodyString = ""
            var bodyEncoding = "utf8"
            if let buf = bodyBuffer, buf.readableBytes > 0 {
                var readBuf = buf
                if let str = readBuf.readString(length: readBuf.readableBytes) {
                    bodyString = str
                } else {
                    let data = Data(buffer: buf)
                    bodyString = data.base64EncodedString()
                    bodyEncoding = "base64"
                }
            }

            let serverPort = self.configuration.port
            let localBaseURL = "http://127.0.0.1:\(serverPort)"

            // Second (and last) MainActor hop: resolve tunnel URL and agent address
            let (agentAddress, tunnelURL) = await MainActor.run {
                let address = AgentManager.shared.agent(for: agentUUID)?.agentAddress ?? ""
                let tunnel = Self.resolveTunnelBaseURL(for: agentUUID)
                return (address, tunnel)
            }

            let baseURL = tunnelURL ?? localBaseURL
            let pluginURL = "\(baseURL)/plugins/\(pluginId)"

            let request = OsaurusHTTPRequest(
                route_id: route.id,
                method: method,
                path: subpath,
                query: queryParams,
                path_params: routeMatch.pathParams,
                headers: headersDict,
                body: bodyString,
                body_encoding: bodyEncoding,
                remote_addr: "",
                plugin_id: pluginId,
                osaurus: .init(
                    base_url: baseURL,
                    plugin_url: pluginURL,
                    agent_address: agentAddress
                )
            )

            let encoder = JSONEncoder.osaurusCanonical()
            guard let requestData = try? encoder.encode(request),
                let requestJSON = String(data: requestData, encoding: .utf8)
            else {
                return self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .internalServerError,
                    message: "Failed to encode request",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }

            do {
                let responseJSON = try await loaded.plugin.handleRoute(requestJSON: requestJSON, agentId: agentUUID)

                guard let responseData = responseJSON.data(using: .utf8),
                    let response = try? JSONDecoder().decode(OsaurusHTTPResponse.self, from: responseData)
                else {
                    return self.sendPluginErrorFromTask(
                        loop: loop,
                        ctxBound: ctxBound,
                        version: version,
                        status: .internalServerError,
                        message: "Invalid plugin response",
                        corsHeaders: corsHeaders,
                        startTime: startTime,
                        method: method,
                        path: path,
                        userAgent: userAgent
                    )
                }

                let httpStatus = HTTPResponseStatus(statusCode: response.status)
                var responseHeaders: [(String, String)] = corsHeaders
                if let hdrs = response.headers {
                    for (k, v) in hdrs {
                        responseHeaders.append((k, v))
                    }
                }

                var responseBody = ""
                if let body = response.body {
                    if response.body_encoding == "base64" {
                        if let decoded = Data(base64Encoded: body) {
                            self.sendBinaryPluginResponse(
                                loop: loop,
                                ctxBound: ctxBound,
                                version: version,
                                status: httpStatus,
                                headers: responseHeaders,
                                body: decoded,
                                startTime: startTime,
                                method: method,
                                path: path,
                                userAgent: userAgent
                            )
                            return
                        }
                        // Plugin claimed base64 but the body did not decode.
                        // Surface the corruption rather than silently sending
                        // the raw string; binary clients would otherwise get
                        // garbage they cannot detect.
                        return self.sendPluginErrorFromTask(
                            loop: loop,
                            ctxBound: ctxBound,
                            version: version,
                            status: .badGateway,
                            message:
                                "Plugin response declared body_encoding=base64 but the body is not valid base64.",
                            corsHeaders: corsHeaders,
                            startTime: startTime,
                            method: method,
                            path: path,
                            userAgent: userAgent
                        )
                    }
                    responseBody = body
                }

                self.sendPluginResponse(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: httpStatus,
                    headers: responseHeaders,
                    body: responseBody,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            } catch {
                self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .internalServerError,
                    message: "Plugin error: \(error.localizedDescription)",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }
        }
        channelCloseFuture.snapshot()?.whenComplete { _ in task.cancel() }
        requestTasks.insert(id: pluginTaskId, task: task)
    }

    private func sendPluginError(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        status: HTTPResponseStatus,
        message: String,
        corsHeaders: [(String, String)],
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: corsHeaders)
        let body = #"{"error":{"message":"\#(message)"}}"#
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    /// Core NIO response writer for plugin routes. All plugin response helpers funnel through this.
    private func writePluginResponse(
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        headers: [(String, String)],
        bodyWriter: @Sendable @escaping (ChannelHandlerContext) -> ByteBuffer
    ) {
        executeOnLoop(loop) {
            let context = ctxBound.value
            var responseHead = HTTPResponseHead(version: version, status: status)
            var nioHeaders = HTTPHeaders()
            for (name, value) in headers { nioHeaders.add(name: name, value: value) }
            let buffer = bodyWriter(context)
            nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
            nioHeaders.add(name: "Connection", value: "close")
            responseHead.headers = nioHeaders
            context.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                ctxBound.value.close(promise: nil)
            }
        }
    }

    private func sendPluginErrorFromTask(
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        message: String,
        corsHeaders: [(String, String)],
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) {
        let headers: [(String, String)] = [("Content-Type", "application/json; charset=utf-8")] + corsHeaders
        let body = #"{"error":{"message":"\#(message)"}}"#
        writePluginResponse(loop: loop, ctxBound: ctxBound, version: version, status: status, headers: headers) { ctx in
            var buffer = ctx.channel.allocator.buffer(capacity: body.utf8.count)
            buffer.writeString(body)
            return buffer
        }
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    private func sendPluginResponse(
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        headers: [(String, String)],
        body: String,
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) {
        writePluginResponse(loop: loop, ctxBound: ctxBound, version: version, status: status, headers: headers) { ctx in
            var buffer = ctx.channel.allocator.buffer(capacity: body.utf8.count)
            buffer.writeString(body)
            return buffer
        }
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    private func sendBinaryPluginResponse(
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        headers: [(String, String)],
        body: Data,
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) {
        writePluginResponse(loop: loop, ctxBound: ctxBound, version: version, status: status, headers: headers) { ctx in
            var buffer = ctx.channel.allocator.buffer(capacity: body.count)
            buffer.writeBytes(body)
            return buffer
        }
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: nil,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    private func serveStaticFile(
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        filePath: String,
        pluginId: String,
        apiMount: String = "/api",
        agentId: String? = nil,
        corsHeaders: [(String, String)],
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) {
        guard let fileData = FileManager.default.contents(atPath: filePath) else {
            sendPluginErrorFromTask(
                loop: loop,
                ctxBound: ctxBound,
                version: version,
                status: .notFound,
                message: "File not found",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
            return
        }

        let ext = (filePath as NSString).pathExtension
        let mimeType = MIMEType.forExtension(ext)
        var headers: [(String, String)] = corsHeaders
        headers.append(("Content-Type", mimeType))
        headers.append(("Cache-Control", "public, max-age=3600"))

        if ext == "html" || ext == "htm", var html = String(data: fileData, encoding: .utf8) {
            Self.injectOsaurusContext(into: &html, pluginId: pluginId, apiMount: apiMount, agentId: agentId)
            sendPluginResponse(
                loop: loop,
                ctxBound: ctxBound,
                version: version,
                status: .ok,
                headers: headers,
                body: html,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
        } else {
            sendBinaryPluginResponse(
                loop: loop,
                ctxBound: ctxBound,
                version: version,
                status: .ok,
                headers: headers,
                body: fileData,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
        }
    }

    /// Resolves symlinks before plugin static serving so path checks use the real filesystem boundary.
    static func containedPluginStaticFileURL(for candidateURL: URL, webDirectory: URL) -> URL? {
        let baseURL = webDirectory.resolvingSymlinksInPath().standardizedFileURL
        let resolvedURL = candidateURL.resolvingSymlinksInPath().standardizedFileURL
        let basePath = baseURL.path
        let resolvedPath = resolvedURL.path

        guard resolvedPath == basePath || resolvedPath.hasPrefix(basePath + "/") else {
            return nil
        }
        return resolvedURL
    }

    /// Validates a Bearer token from the Authorization header.
    /// Returns true if the token is a valid `osk-v1` access key.
    private func isValidOwnerAuth(headers: [String: String]) -> Bool {
        let authHeader = headers["authorization"] ?? ""
        let token = authHeader.hasPrefix("Bearer ") ? String(authHeader.dropFirst(7)) : ""
        if case .valid = apiKeyValidator.validate(rawKey: token) { return true }
        return false
    }

    /// Injects the `window.__osaurus` context object into an HTML string before `</head>`.
    /// Injects a small context object into the plugin's web HTML. Plugins
    /// can opt in to a custom API mount via `capabilities.web.api_mount`
    /// (e.g. `"/v2"`); the default `/api` is preserved when unset.
    /// `agentId` is propagated to the page so the plugin's `fetch()` calls
    /// can attach it as the `X-Osaurus-Agent-Id` header without re-entering
    /// the URL bar.
    private static func injectOsaurusContext(
        into html: inout String,
        pluginId: String,
        apiMount: String = "/api",
        agentId: String? = nil
    ) {
        let normalizedApiMount: String = {
            let trimmed = apiMount.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return "/api" }
            return trimmed.hasPrefix("/") ? trimmed : "/\(trimmed)"
        }()
        let agentField = agentId.map { #"agentId: "\#($0)","# } ?? ""
        let script = """
            <script>
            window.__osaurus = {
              pluginId: "\(pluginId)",
              baseUrl: "/plugins/\(pluginId)",
              apiUrl: "/plugins/\(pluginId)\(normalizedApiMount)",
              \(agentField)
              // Helper that wraps fetch with the X-Osaurus-Agent-Id header
              // so the page never accidentally drops the agent context.
              fetch: function(input, init) {
                init = init || {};
                init.headers = new Headers(init.headers || {});
                if (window.__osaurus.agentId && !init.headers.has("X-Osaurus-Agent-Id")) {
                  init.headers.set("X-Osaurus-Agent-Id", window.__osaurus.agentId);
                }
                return fetch(input, init);
              }
            };
            </script>
            """
        if let headEnd = html.range(of: "</head>", options: .caseInsensitive) {
            html.insert(contentsOf: "\n\(script)\n", at: headEnd.lowerBound)
        }
    }

    /// Loads the dev proxy URL for a plugin from the dev-proxy.json config file.
    private static func loadDevProxyURL(for pluginId: String) -> String? {
        let configFile = OsaurusPaths.config().appendingPathComponent("dev-proxy.json")
        guard let data = try? Data(contentsOf: configFile),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let configPluginId = obj["plugin_id"] as? String,
            configPluginId == pluginId,
            let proxyURL = obj["web_proxy"] as? String
        else { return nil }
        return proxyURL
    }

    /// Proxies a web request to a local dev server for HMR support.
    private func proxyToDevServer(
        proxyBaseURL: String,
        targetPath: String,
        pluginId: String,
        apiMount: String = "/api",
        agentId: String? = nil,
        requestMethod: String,
        requestHeaders: [String: String],
        requestBody: Data?,
        loop: EventLoop,
        ctxBound: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        corsHeaders: [(String, String)],
        startTime: Date,
        method: String,
        path: String,
        userAgent: String?
    ) async {
        let targetURL = proxyBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + targetPath
        guard let url = URL(string: targetURL) else {
            sendPluginErrorFromTask(
                loop: loop,
                ctxBound: ctxBound,
                version: version,
                status: .badGateway,
                message: "Invalid proxy URL",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = requestMethod
        request.timeoutInterval = 10
        // Forward the request body for non-GET methods so things like Vite
        // HMR pings, plugin POST APIs, and form submissions work.
        if let body = requestBody, !body.isEmpty {
            request.httpBody = body
        }
        // Forward most headers verbatim. Drop hop-by-hop and host-management
        // headers that URLSession should set for us, and the agent header
        // (which is host-internal context, not relevant to the dev server).
        let stripped: Set<String> = [
            "host", "content-length", "connection", "transfer-encoding",
            "x-osaurus-agent-id", "authorization",
        ]
        for (k, v) in requestHeaders where !stripped.contains(k.lowercased()) {
            request.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: .badGateway,
                    message: "Invalid response from dev server",
                    corsHeaders: corsHeaders,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
                return
            }

            let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
            var headers: [(String, String)] = corsHeaders
            headers.append(("Content-Type", contentType))
            headers.append(("Access-Control-Allow-Origin", "*"))

            if contentType.contains("text/html"), var html = String(data: data, encoding: .utf8) {
                Self.injectOsaurusContext(into: &html, pluginId: pluginId, apiMount: apiMount, agentId: agentId)
                sendPluginResponse(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: HTTPResponseStatus(statusCode: httpResponse.statusCode),
                    headers: headers,
                    body: html,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            } else {
                sendBinaryPluginResponse(
                    loop: loop,
                    ctxBound: ctxBound,
                    version: version,
                    status: HTTPResponseStatus(statusCode: httpResponse.statusCode),
                    headers: headers,
                    body: data,
                    startTime: startTime,
                    method: method,
                    path: path,
                    userAgent: userAgent
                )
            }
        } catch {
            sendPluginErrorFromTask(
                loop: loop,
                ctxBound: ctxBound,
                version: version,
                status: .badGateway,
                message: "Dev server unreachable: \(error.localizedDescription)",
                corsHeaders: corsHeaders,
                startTime: startTime,
                method: method,
                path: path,
                userAgent: userAgent
            )
        }
    }

    /// Resolves the tunnel base URL for a specific agent from RelayTunnelManager.
    @MainActor
    private static func resolveTunnelBaseURL(for agentId: UUID) -> String? {
        if case .connected(let url) = RelayTunnelManager.shared.agentStatuses[agentId] {
            return url
        }
        return nil
    }

    // MARK: - Private Helpers

    private func extractPath(from uri: String) -> String {
        if let queryIndex = uri.firstIndex(of: "?") {
            return String(uri[..<queryIndex])
        }
        return uri
    }

    // Normalize common provider prefixes so we cover /, /v1, /api, /v1/api
    private func normalize(_ path: String) -> String {
        func stripPrefix(_ prefix: String, from s: String) -> String? {
            if s == prefix { return "/" }
            if s.hasPrefix(prefix + "/") {
                let idx = s.index(s.startIndex, offsetBy: prefix.count)
                let rest = String(s[idx...])
                return rest.isEmpty ? "/" : rest
            }
            return nil
        }
        if let r = stripPrefix("/v1/api", from: path) { return r }
        if let r = stripPrefix("/api", from: path) { return r }
        if let r = stripPrefix("/v1", from: path) { return r }
        return path
    }

    private func sendBadRequest(context: ChannelHandlerContext) {
        sendResponse(
            context: context,
            version: HTTPVersion(major: 1, minor: 1),
            status: .badRequest,
            headers: [("Content-Type", "text/plain; charset=utf-8")],
            body: "Bad Request"
        )
    }

    /// Decide the body-byte cap for the request based on its route. Most
    /// endpoints get the generic configuration limit; the pairing routes and
    /// `/pair-invite` are tighter because they are unauthenticated and only
    /// ever carry a small JSON envelope.
    private func bodyByteLimit(for head: HTTPRequestHead) -> Int {
        let path = normalize(extractPath(from: head.uri))
        if path == "/pair/code" || path == "/pair/confirm" || path == "/pair-invite"
            || path == "/secure/session"
        {
            return configuration.maxPairingBodyBytes
        }
        return configuration.maxRequestBodyBytes
    }

    /// Upper bound on the number of request headers we accept. Anything past
    /// this is a malformed/abusive client; a normal request has well under
    /// a few dozen headers.
    static let maxRequestHeaderCount = 200
    /// Upper bound on the total bytes across all header names+values. Bounds
    /// the header-only memory/CPU an unauthenticated peer can force.
    static let maxRequestHeaderBytes = 1 * 1024 * 1024
    /// Maximum structural nesting depth (`{`/`[`) we hand to a JSON decoder.
    /// A body within the size cap can still be a depth bomb that overflows
    /// the decoder's recursion; this is far beyond any real chat/tool payload.
    static let maxJSONNestingDepth = 256

    /// Reply 431 Request Header Fields Too Large and close. Done at `.head`
    /// before any body allocation or routing so a header-flood can't pin
    /// resources.
    private func rejectHeadersTooLarge(context: ChannelHandlerContext, head: HTTPRequestHead) {
        stateRef.value.rejectedTooLarge = true
        stateRef.value.requestBodyBuffer = nil
        let path = normalize(extractPath(from: head.uri))
        let body =
            #"{"error":{"message":"Request header fields too large","type":"request_header_fields_too_large"}}"#
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        let status = HTTPResponseStatus(statusCode: 431, reasonPhrase: "Request Header Fields Too Large")
        sendResponse(
            context: context,
            version: head.version,
            status: status,
            headers: headers,
            body: body
        )
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: head.headers.first(name: "User-Agent"),
            requestBody: nil,
            responseBody: body,
            responseStatus: 431,
            startTime: stateRef.value.requestStartTime
        )
        stateRef.value.requestHead = nil
    }

    /// Reply 413 Payload Too Large, log the rejection so it shows up in the
    /// request log, mark the request as rejected so subsequent body parts
    /// are dropped, and close the connection. We do this *before* the auth
    /// gate so an unauthenticated client cannot OOM the server.
    private func rejectPayloadTooLarge(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        declaredLength: Int,
        limit: Int
    ) {
        stateRef.value.rejectedTooLarge = true
        stateRef.value.requestBodyBuffer = nil

        let path = normalize(extractPath(from: head.uri))
        let body =
            #"{"error":{"message":"Request body too large (\#(declaredLength) > \#(limit) bytes)","type":"payload_too_large"}}"#
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        sendResponse(
            context: context,
            version: head.version,
            status: .payloadTooLarge,
            headers: headers,
            body: body
        )
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: head.headers.first(name: "User-Agent"),
            requestBody: nil,
            responseBody: body,
            responseStatus: 413,
            startTime: stateRef.value.requestStartTime
        )
    }

    private func sendResponse(
        context: ChannelHandlerContext,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        headers: [(String, String)],
        body: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let bodyCopy = body
        let headersCopy = headers
        executeOnLoop(loop) {
            let context = ctx.value
            // Create response head
            var responseHead = HTTPResponseHead(version: version, status: status)

            // Create body buffer
            var buffer = context.channel.allocator.buffer(capacity: bodyCopy.utf8.count)
            buffer.writeString(bodyCopy)

            // Build headers
            var nioHeaders = HTTPHeaders()
            for (name, value) in headersCopy {
                nioHeaders.add(name: name, value: value)
            }
            nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
            nioHeaders.add(name: "Connection", value: "close")
            responseHead.headers = nioHeaders

            // Send response
            context.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
            context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
            context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
                _ in
                ctx.value.close(promise: nil)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // Log and close the connection to avoid NIO debug preconditions crashing the app
        print("[Osaurus][NIO] errorCaught: \(error)")
        requestTasks.cancelAll()
        context.close(promise: nil)
    }

    // MARK: - CORS

    /// Best-effort source key for rate-limiting the unauthenticated pairing /
    /// handshake endpoints.
    ///
    /// Direct connections key on the socket address. Relay-tunnelled requests
    /// all arrive from `127.0.0.1` (the relay proxies onto loopback), so keying
    /// on the socket would put every remote caller in ONE bucket — a single
    /// abusive peer could lock every teammate out of `/secure/session` and
    /// `/pair-invite`. For relay traffic the key is derived from the first hop
    /// of the relay-supplied `X-Forwarded-For` (falling back to a shared
    /// `relay` bucket), prefixed so it can never collide with a LAN address.
    /// This is a best-effort fairness measure, not an identity claim: the
    /// header is only trusted as a bucketing hint, and authentication never
    /// depends on it.
    private func remoteIP(_ context: ChannelHandlerContext) -> String {
        let socketIP = context.channel.remoteAddress?.ipAddress ?? "unknown"
        guard stateRef.value.isRelayOrigin else { return socketIP }
        return Self.relayRateLimitKey(
            forwardedFor: stateRef.value.requestHead?.headers.first(name: "X-Forwarded-For"),
            socketIP: socketIP
        )
    }

    /// Pure helper behind `remoteIP` for relay-origin requests.
    static func relayRateLimitKey(forwardedFor: String?, socketIP: String) -> String {
        let firstHop =
            forwardedFor?
            .split(separator: ",")
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) }
            ?? ""
        // Bound the key so a hostile header cannot bloat the limiter's table.
        let bounded = String(firstHop.prefix(64))
        return bounded.isEmpty ? "relay:\(socketIP)" : "relay:\(bounded)"
    }

    /// Whether the inbound connection is a "trusted local caller" — i.e., a
    /// process on the user's own machine reaching us via 127.0.0.1 / ::1.
    /// Both the auth gate and CORS auto-trust use this predicate so the two
    /// stay in lockstep; flipping `trustLoopback` off (e.g. behind a reverse
    /// proxy) disables both.
    private func isLoopbackConnection(_ context: ChannelHandlerContext) -> Bool {
        // Relay-tunnel traffic reaches us over loopback but is remote in origin
        // (see `relayOriginHeaderName`). Such requests never count as a trusted
        // local caller, so they remain subject to the auth gate, CORS origin
        // rules, and the built-in-agent remote block.
        guard !stateRef.value.isRelayOrigin, !stateRef.value.loopbackTrustWithdrawn else { return false }
        return (trustLoopback || stateRef.value.cliAccessGranted)
            && (context.channel.remoteAddress?.isLoopback ?? false)
    }

    /// Whether the inbound connection physically arrived over 127.0.0.1 / ::1,
    /// independent of the `trustLoopback` policy flag. `/admin/config/*` uses
    /// this instead of `isLoopbackConnection`: the server flips `trustLoopback`
    /// off when it binds 0.0.0.0 (expose-to-network), which must auth-gate the
    /// API surface — but it must NOT lock the local CLI out of configuration
    /// control, which never admits remote callers regardless of any key.
    /// Relay-tunnel traffic is still excluded (loopback socket, remote origin).
    private func isPhysicalLoopbackConnection(_ context: ChannelHandlerContext) -> Bool {
        guard !stateRef.value.isRelayOrigin else { return false }
        return context.channel.remoteAddress?.isLoopback ?? false
    }

    /// Enforce that an agent-scoped access key only addresses its own agent.
    /// Returns a rejection when the validated key's audience is an agent
    /// address that does not match the target agent. Loopback callers,
    /// master-scoped keys, and public routes (no recorded audience) pass
    /// through unrestricted. An unknown agent→address mapping is denied so a
    /// scoped key cannot reach an agent we can't prove it owns.
    private func agentScopeRejection(forAgentId agentId: UUID) -> (code: String, message: String)? {
        Self.agentScopeRejection(
            forAgentId: agentId,
            authedAudience: stateRef.value.authedAudience,
            authedScopeIsMaster: stateRef.value.authedScopeIsMaster
        )
    }

    /// Pure core of the agent-scope check so it can run inside detached request
    /// tasks (which must not touch the event-loop-bound `stateRef`). Callers
    /// capture `authedAudience` / `authedScopeIsMaster` on the event loop and
    /// pass them in.
    static func agentScopeRejection(
        forAgentId agentId: UUID,
        authedAudience: String?,
        authedScopeIsMaster: Bool
    ) -> (code: String, message: String)? {
        guard let aud = authedAudience, !authedScopeIsMaster else { return nil }
        guard let target = AgentIdentityRegistry.shared.address(forAgentId: agentId), aud == target
        else {
            return (
                "agent_scope_denied",
                "This access key is not scoped to the requested agent."
            )
        }
        return nil
    }

    /// Route-level confinement for agent-scoped access keys, by key origin.
    ///
    /// An agent-scoped key grants access to ONE agent, but historically only
    /// `/agents/{id}*` consulted the key's audience. Two classes of key exist
    /// and they get different policies so shipped integrations are not
    /// disrupted:
    ///
    /// **Workspace-minted keys** (Workspaces attestation handshake; strict
    /// default-deny allowlist — nothing shipped depends on more):
    /// - `GET /models` — the teammate client probes it for model discovery.
    /// - `GET /agents/{id}`, `POST /agents/{id}/run`
    ///   — the per-agent check (`agentScopeRejection`) still applies inside.
    /// - `POST /chat/completions` only while the owner shares inference
    ///   (`PeerInferenceSharing`), so a teammate can use this host as a plain
    ///   OpenAI-compatible backend (Mode 1) on the owner's say-so.
    /// Detached dispatch and task routes are unavailable to workspace keys.
    ///
    /// **Legacy pairing / `AgentInvite` keys** keep their pre-existing surface
    /// minus server administration (`/admin/*`) — a paired peer must never be
    /// able to change how this host runs — and minus the inference routes
    /// (`peerInferenceRouteRejection`) unless the owner shares inference.
    /// Cross-agent reach is closed separately by `agentHeaderScopeRejection`
    /// and `DispatchTaskOwnership`, neither of which a same-agent client ever
    /// trips.
    ///
    /// Scope rejections use the same `agent_scope_denied` shape the per-agent
    /// check uses; an inference route refused because the owner has not opted
    /// in reports `peer_inference_disabled` so the peer's UI can explain it.
    /// Master-scoped keys and callers with no recorded audience (loopback
    /// trust, public routes) are unrestricted. `HEAD` is treated like `GET`.
    static func agentScopedRouteRejection(
        method: HTTPMethod,
        path: String,
        authedAudience: String?,
        authedScopeIsMaster: Bool,
        isWorkspaceMintedKey: Bool,
        peerInferenceEnabled: Bool
    ) -> (code: String, message: String)? {
        guard authedAudience != nil, !authedScopeIsMaster else { return nil }
        if let inferenceRejection = Self.peerInferenceRouteRejection(
            method: method, path: path, peerInferenceEnabled: peerInferenceEnabled
        ) {
            return inferenceRejection
        }
        let allowed =
            isWorkspaceMintedKey
            ? Self.workspaceKeyMayReach(method: method, path: path, peerInferenceEnabled: peerInferenceEnabled)
            : Self.legacyAgentScopedKeyMayReach(method: method, path: path)
        if allowed { return nil }
        return (
            "agent_scope_denied",
            "This access key is scoped to a single agent and cannot access \(path)."
        )
    }

    /// The routes that run this host's models on a caller's behalf — text
    /// generation, embeddings, and media generation. `path` is normalized (no
    /// `/v1` / `/api` prefix, no query string). Model *listing* (`/models`,
    /// `/tags`) is deliberately not here: peers may still call it, and the
    /// handlers answer with an empty catalog while sharing is off
    /// (`peerModelCatalogIsHidden`) so the peer client keeps connecting for
    /// Mode 2 instead of tripping its "peer rejected the connection" path.
    static func isPeerInferenceRoute(method: HTTPMethod, path: String) -> Bool {
        guard method == .POST else { return false }
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let root = components.first else { return false }
        switch (root, components.count) {
        case ("chat", 1), ("completions", 1), ("generate", 1), ("messages", 1), ("responses", 1),
            ("embeddings", 1), ("embed", 1), ("systemone", 1):
            return true
        case ("chat", 2):
            return components[1] == "completions"
        case ("audio", 2):
            return components[1] == "transcriptions"
        case ("images", 2):
            return ["generations", "edits", "upscale"].contains(components[1])
        case ("videos", 2):
            return ["quote", "generations"].contains(components[1])
        default:
            return false
        }
    }

    /// Owner opt-in gate for every agent-scoped key (workspace-minted or
    /// legacy): while the owner has not shared inference, the inference
    /// routes are refused regardless of key origin. Callers pass the live
    /// setting so the pure policy stays unit-testable.
    static func peerInferenceRouteRejection(
        method: HTTPMethod,
        path: String,
        peerInferenceEnabled: Bool
    ) -> (code: String, message: String)? {
        guard !peerInferenceEnabled, Self.isPeerInferenceRoute(method: method, path: path) else { return nil }
        return (
            "peer_inference_disabled",
            "This Osaurus does not share its models for inference with paired agents. "
                + "Ask the owner to enable it in Settings → Sharing → Access → Model Sharing."
        )
    }

    /// Whether the model catalog (`/models`, `/tags`) should be answered with
    /// an empty list: the caller holds an agent-scoped key (a paired peer) and
    /// the owner has not shared inference. Loopback-trusted callers and
    /// master-scoped keys always see the real catalog.
    static func peerModelCatalogIsHidden(
        authedAudience: String?,
        authedScopeIsMaster: Bool,
        peerInferenceEnabled: Bool
    ) -> Bool {
        guard authedAudience != nil, !authedScopeIsMaster else { return false }
        return !peerInferenceEnabled
    }

    /// Cross-agent header check for agent-scoped keys: when a request names an
    /// agent via `X-Osaurus-Agent-Id` (chat-completions history/memory
    /// attribution, `/memory/*`, `/mcp/call`), that agent must be the one the
    /// key is scoped to. A same-agent client (the relay tunnel stamps the
    /// tunnel's own agent) is unaffected. The built-in Default agent id is
    /// ignored here because the handlers already drop it for external callers.
    /// Malformed values are left to the handlers' existing 4xx paths.
    static func agentHeaderScopeRejection(
        headerValue: String?,
        authedAudience: String?,
        authedScopeIsMaster: Bool,
        resolveAddress: (UUID) -> String?
    ) -> (code: String, message: String)? {
        guard let aud = authedAudience, !authedScopeIsMaster else { return nil }
        guard let raw = headerValue?.trimmingCharacters(in: .whitespaces), !raw.isEmpty,
            let agentId = UUID(uuidString: raw), agentId != Agent.defaultId
        else { return nil }
        if let target = resolveAddress(agentId), target.lowercased() == aud.lowercased() {
            return nil
        }
        return (
            "agent_scope_denied",
            "X-Osaurus-Agent-Id names an agent this access key is not scoped to."
        )
    }

    /// Legacy pairing / invite keys: everything they could reach before, minus
    /// server administration and the owner's account data (`/credits/*`).
    /// `path` is normalized (no `/v1` / `/api` prefix, no query string).
    static func legacyAgentScopedKeyMayReach(method: HTTPMethod, path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: true)
        // `/attention` and `/devices` are the owner's own feed and phones;
        // their handlers check ownership too.
        let ownerOnly: Set<Substring> = ["admin", "credits", "attention", "devices"]
        return components.first.map { !ownerOnly.contains($0) } ?? true
    }

    /// Strict allowlist for workspace-minted keys. `path` is already
    /// normalized (no `/v1` / `/api` prefix, no query string).
    /// `peerInferenceEnabled` adds `POST /chat/completions` (the teammate
    /// client's Mode 1 route) when the owner shares inference.
    static func workspaceKeyMayReach(
        method: HTTPMethod,
        path: String,
        peerInferenceEnabled: Bool = false
    ) -> Bool {
        let effectiveMethod: HTTPMethod = method == .HEAD ? .GET : method
        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let root = components.first else { return false }
        switch root {
        case "models":
            return effectiveMethod == .GET && components.count == 1
        case "chat":
            return peerInferenceEnabled && effectiveMethod == .POST
                && components.count == 2 && components[1] == "completions"
        case "agents":
            guard components.count >= 2, !components[1].isEmpty else { return false }
            if components.count == 2 { return effectiveMethod == .GET }
            if components.count == 3, effectiveMethod == .POST {
                return components[2] == "run"
            }
            if let route = HostedWorkflowRoute(components) {
                return route.method == effectiveMethod
            }
            return false
        case "runs":
            // A named run this key started (`/runs/{id}/events`, `/stop`);
            // the handlers scope the id to the key.
            guard components.count == 3 else { return false }
            return (effectiveMethod == .GET && components[2] == "events")
                || (effectiveMethod == .POST && components[2] == "stop")
        case "conversations":
            // This key's conversation mailbox.
            return effectiveMethod == .GET && components.count == 3 && components[2] == "events"
        default:
            return false }
    }

    static func dispatchSessionKey(_ supplied: String?, audience: String?, keyNonce: String?) -> String? {
        guard let supplied else {
                return nil }
        guard let audience else { return supplied }
        guard let keyNonce, !keyNonce.isEmpty else { return nil }
        // Encode a tuple: separators in user input cannot collide with scope.
        let data = try? JSONEncoder().encode([audience.lowercased(), keyNonce, supplied])
        return data.map { "credential:" + $0.base64EncodedString() }
    }

    /// Which access-key audience created each HTTP-dispatched background task,
    /// so `/tasks/{id}` (status / cancel / clarify) can be confined to the
    /// key that created the task. Only tasks created by an *agent-scoped* key
    /// are recorded; master-scoped and loopback callers are unrestricted and
    /// never recorded. Bounded FIFO so a chatty peer cannot grow it unbounded.
    final class DispatchTaskOwnership: @unchecked Sendable {
        static let shared = DispatchTaskOwnership(
            fileURL: OsaurusPaths.workspaces().appendingPathComponent("dispatch-owners.json")
        )

        private let lock = NSLock()
        private struct Owner: Codable {
            let audience: String
            let keyNonce: String
        }
        private var owners: [UUID: Owner] = [:]
        private var order: [UUID] = []
        private let capacity: Int
        private let fileURL: URL?

        init(capacity: Int = 4096, fileURL: URL? = nil) {
            self.capacity = max(1, capacity)
            self.fileURL = fileURL
            if let fileURL, let data = try? Data(contentsOf: fileURL),
                let saved = try? JSONDecoder().decode([UUID: Owner].self, from: data)
            {
                for id in saved.keys.sorted(by: { $0.uuidString < $1.uuidString }).suffix(self.capacity) {
                    owners[id] = saved[id]
                    order.append(id)
                }
            }
        }

        func record(taskId: UUID, audience: String, keyNonce: String) {
            lock.lock()
            defer { lock.unlock() }
            guard !keyNonce.isEmpty else { return }
            if owners.updateValue(Owner(audience: audience.lowercased(), keyNonce: keyNonce), forKey: taskId) == nil {
                order.append(taskId)
                while order.count > capacity {
                    let evicted = order.removeFirst()
                    owners.removeValue(forKey: evicted)
                }
            }
            persistLocked()
        }

        func owner(of taskId: UUID) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return owners[taskId]?.audience
        }

        /// `nil` when the caller may act on the task. A caller with no
        /// recorded audience or a master-scoped key is unrestricted; an
        /// agent-scoped key must have created the task itself.
        func rejection(
            taskId: UUID,
            authedAudience: String?,
            authedScopeIsMaster: Bool,
            keyNonce: String? = nil
        ) -> (code: String, message: String)? {
            guard let aud = authedAudience?.lowercased(), !authedScopeIsMaster else { return nil }
            lock.lock()
            defer { lock.unlock() }
            guard let keyNonce, !keyNonce.isEmpty,
                let owner = owners[taskId], owner.audience == aud, owner.keyNonce == keyNonce
            else {
                return (
                    "agent_scope_denied",
                    "This access key did not create the requested task."
                )
            }
            return nil
        }

        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            owners.removeAll()
            order.removeAll()
            persistLocked()
        }

        private func persistLocked() {
            guard let fileURL else { return }
            do {
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try JSONEncoder().encode(owners).write(to: fileURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            } catch {
                // A missing persisted owner fails closed after relaunch.
                NSLog("[Osaurus] Could not persist remote task ownership: %@", String(describing: error))
            }
        }
    }

    /// Loopback callers always get `Access-Control-Allow-Origin: *` (issue
    /// #952): a request reaching us via 127.0.0.1 / ::1 is by definition on
    /// the user's machine, so it gets the same trust the auth gate already
    /// grants. Non-loopback callers respect `configuration.allowedOrigins`:
    /// a literal `"*"` matches everything; otherwise the request `Origin`
    /// header must appear in the list verbatim, in which case it's echoed
    /// back with `Vary: Origin`.
    ///
    /// `explicitOriginsOnly` (routes protected by `LocalAPIKeyPolicy`) drops
    /// both the loopback grant and the `"*"` wildcard: only an origin listed
    /// by name is echoed.
    private func computeCORSHeaders(
        for head: HTTPRequestHead,
        isPreflight: Bool,
        isLoopback: Bool,
        explicitOriginsOnly: Bool = false
    ) -> [(String, String)] {
        let origin = head.headers.first(name: "Origin")
        var headers: [(String, String)] = []

        let allowsAny =
            !explicitOriginsOnly && (isLoopback || configuration.allowedOrigins.contains("*"))
        if allowsAny {
            headers.append(("Access-Control-Allow-Origin", "*"))
        } else if let origin,
            !origin.contains("\r"), !origin.contains("\n"),
            LocalAPIKeyPolicy.isExplicitlyAllowedOrigin(origin, allowedOrigins: configuration.allowedOrigins)
        {
            headers.append(("Access-Control-Allow-Origin", origin))
            headers.append(("Vary", "Origin"))
        } else {
            // Not allowed; for preflight return no CORS headers which will cause browser to block
            return []
        }

        if isPreflight {
            // Methods
            let reqMethod = head.headers.first(name: "Access-Control-Request-Method")
            let allowMethods = sanitizeTokenList(reqMethod ?? "GET, POST, OPTIONS, HEAD")
            headers.append(("Access-Control-Allow-Methods", allowMethods))
            // Headers
            let reqHeaders = head.headers.first(name: "Access-Control-Request-Headers")
            let allowHeaders = sanitizeTokenList(reqHeaders ?? "Content-Type, Authorization")
            headers.append(("Access-Control-Allow-Headers", allowHeaders))
            headers.append(("Access-Control-Max-Age", "600"))
        }
        return headers
    }

    /// Allow only RFC7230 token characters plus comma and space for reflected header lists
    private func sanitizeTokenList(_ value: String) -> String {
        let allowedPunctuation = Set("!#$%&'*+-.^_`|~ ,")
        var result = String()
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x30 ... 0x39,  // 0-9
                0x41 ... 0x5A,  // A-Z
                0x61 ... 0x7A:  // a-z
                result.unicodeScalars.append(scalar)
            default:
                let ch = Character(scalar)
                if allowedPunctuation.contains(ch) {
                    result.append(ch)
                }
            }
        }
        // Trim leading/trailing spaces and collapse runs of spaces around commas
        let collapsed = result.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: ", ")
        return collapsed
    }

    // MARK: - Chat handlers

    /// Enrich an agent-loop request with the agent's system prompt and memory context.
    ///
    /// Goes through `composeChatContext` and injects the rendered prompt +
    /// memory snippet into the outgoing message array. Do not call this from
    /// the strict OpenAI-compatible `/chat/completions` path; that endpoint
    /// passes client messages/tools through unchanged.
    private static func enrichWithAgentContext(
        _ request: ChatCompletionRequest,
        agentId: String?,
        executionMode: ExecutionMode,
        modelOverride: String? = nil
    ) async -> ChatCompletionRequest {
        guard let agentId, !agentId.isEmpty,
            let agentUUID = UUID(uuidString: agentId)
        else { return request }

        var enriched = request
        let query = request.messages.last(where: { $0.role == "user" })?.content ?? ""
        await PluginManager.shared.ensurePromptCatalogReady()
        let composed = await SystemPromptComposer.composeChatContext(
            agentId: agentUUID,
            executionMode: executionMode,
            model: modelOverride,
            query: query,
            messages: enriched.messages,
            // Agent-backed requests use the target agent's dedicated setting.
            toolsDisabled: false
        )
        if !composed.prompt.isEmpty {
            SystemPromptComposer.injectSystemContent(composed.prompt, into: &enriched.messages)
            enriched.cacheStableSystemPrefix = composed.staticPrefix
        }
        // Session-stable memory injection: when the caller supplies a
        // session_id, previously injected prefixes are replayed onto the
        // matching history user messages (the client resends CLEAN history,
        // so without this the prior turn's injected bytes vanish and the
        // paged-KV prefix diverges at that message — re-prefilling the whole
        // last exchange). Without a session_id there is no cross-request
        // identity, so it falls back to plain latest-message injection.
        if let sid = request.session_id, !sid.isEmpty {
            let frozen = await SessionToolStateStore.shared.frozenUserPrefixes(sid)
            if let recorded = SystemPromptComposer.applyFrozenMemoryPrefixes(
                memorySection: composed.memorySection,
                frozen: frozen,
                timeContext: SystemPromptTemplates.timeContext(now: Date(), timeZone: .current),
                into: &enriched.messages
            ) {
                await SessionToolStateStore.shared.recordUserPrefix(
                    sid,
                    key: recorded.key,
                    prefix: recorded.prefix
                )
            }
        } else {
            SystemPromptComposer.injectMemoryPrefix(composed.memorySection, into: &enriched.messages)
        }
        // `composeChatContext` is the same resolver used by native chat. Its
        // final toolset already includes only effective built-ins and runnable
        // spawn targets, with constrained spawn enums and the generation-only
        // image schema when required. Do not re-inject delegation tools from a
        // second, configuration-only pass here: doing so re-advertises targets
        // that the authoritative request resolver classified unavailable.
        let mergedTools = await mergeAgentContextTools(
            composed.tools,
            clientTools: request.tools
        )
        let resolvedToolChoice: ToolChoiceOption? = {
            guard let mergedTools, !mergedTools.isEmpty else { return request.tool_choice }
            return request.tool_choice ?? .auto
        }()
        return enriched.withContext(
            messages: enriched.messages,
            tools: mergedTools,
            toolChoice: resolvedToolChoice
        )
    }

    /// Resolve the sampling values the `/agents/{id}/run` loop should use.
    /// The request body wins when present; the agent's configured value
    /// (`effectiveTemperature` / `effectiveMaxTokens`) is the fallback before
    /// the model-bundle default, matching the in-app Chat and plugin-host
    /// surfaces. A `nil` result means "no explicit value" — the engine then
    /// applies the bundle default.
    @MainActor
    static func resolveAgentSampling(
        request: ChatCompletionRequest,
        agentId: UUID
    ) -> (temperature: Float?, maxTokens: Int?) {
        let manager = AgentManager.shared
        return (
            request.temperature ?? manager.effectiveTemperature(for: agentId),
            request.resolvedMaxTokens ?? manager.effectiveMaxTokens(for: agentId)
        )
    }

    /// Apply an agent's saved `AgentGenerationSettings` (sampling, reasoning,
    /// speculative decoding, and `keepCacheInRAM`) to an `/agents/{id}/run`
    /// inference request while preserving explicit request-body overrides.
    static func applyAgentGenerationDefaults(
        _ agentSettings: AgentGenerationSettings?,
        request: ChatCompletionRequest,
        to iterationReq: inout ResponsesInferenceRequest
    ) {
        guard let agentSettings else { return }
        agentSettings.applyDefaults(to: &iterationReq.generation)
        let overrides = ChatTurnOverrides(
            reasoningEffort: request.reasoning_effort,
            enableThinking: request.enable_thinking,
            templateKwargs: request.chat_template_kwargs
        )
        iterationReq.context.agentReasoningDefaults = AgentReasoningDefaults(
            settings: agentSettings, overrides: overrides
        )
        iterationReq.context.speculativeDecoding = agentSettings.speculativeDecoding
        iterationReq.context.keepCacheInRAM = agentSettings.keepCacheInRAM
    }

    static func mergeAgentContextTools(
        _ agentTools: [Tool],
        clientTools: [Tool]?
    ) async -> [Tool]? {
        let clientTools = clientTools ?? []
        guard !agentTools.isEmpty || !clientTools.isEmpty else { return nil }
        let registeredNames = await MainActor.run {
            Set(ToolRegistry.shared.listTools().map(\.name))
        }
        // `/agents/{id}/run` may accept caller-defined function schemas, but a
        // client schema must never revive or impersonate a registered Osaurus
        // tool that the authoritative agent composer withheld. Registered
        // tools come only from `agentTools`; unregistered caller functions
        // remain available for the API's external function-calling contract.
        let externalClientTools = clientTools.filter {
            !registeredNames.contains($0.function.name)
        }
        // Sort the union into canonical order so appended client tools don't
        // sit at the tail in a different slot than the next recompose would
        // place them — keeps the `<tools>` block byte-stable for KV reuse.
        return await SystemPromptComposer.canonicalToolOrder(agentTools + externalClientTools)
    }

    // MARK: - Memory Ingestion

    /// Request body for the `/memory/ingest` endpoint.
    private struct MemoryIngestRequest: Codable {
        let agent_id: String
        let conversation_id: String
        let turns: [MemoryIngestTurn]
        let session_date: String?
        let skip_extraction: Bool?
    }

    private struct MemoryIngestTurn: Codable {
        let user: String
        let assistant: String
        let date: String?
    }

    /// Bulk-ingest conversation turns into the memory system.
    private func handleMemoryIngest(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        guard let req = try? JSONDecoder().decode(MemoryIngestRequest.self, from: data) else {
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "text/plain; charset=utf-8")],
                body: "Invalid request format. Expected {agent_id, conversation_id, turns: [{user, assistant}]}"
            )
            logRequest(
                method: "POST",
                path: "/memory/ingest",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request format"
            )
            return
        }

        // Memory writes against the Default agent must not be reachable from HTTP.
        // The in-app Chat is the only sanctioned writer for the Default agent.
        if let agentUUID = UUID(uuidString: req.agent_id),
            let rejection = Agent.rejectBuiltInForExternalSurface(
                agentUUID,
                source: "http/memory/ingest"
            )
        {
            let bodyJSON = #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
            sendResponse(
                context: context,
                version: head.version,
                status: .forbidden,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: bodyJSON
            )
            logRequest(
                method: "POST",
                path: "/memory/ingest",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 403,
                startTime: startTime,
                errorMessage: rejection.message
            )
            return
        }

        let cors = stateRef.value.corsHeaders
        guard MemoryConfigurationStore.load().enabled else {
            let responseBody = #"{"error":"memory_disabled","message":"Memory is disabled"}"#
            sendResponse(
                context: context,
                version: head.version,
                status: .serviceUnavailable,
                headers: [("Content-Type", "application/json; charset=utf-8")] + cors,
                body: responseBody
            )
            logRequest(
                method: "POST",
                path: "/memory/ingest",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseBody: responseBody,
                responseStatus: 503,
                startTime: startTime,
                errorMessage: "memory disabled"
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString

        runRequestTask(priority: .userInitiated) {
            let db = MemoryDatabase.shared
            guard await MemoryDatabase.waitForSharedOpen(timeoutSeconds: 8) else {
                let responseBody = #"{"error":"memory_database_unavailable","message":"Memory database is not ready"}"#
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                hop {
                    var responseHead = HTTPResponseHead(version: head.version, status: .serviceUnavailable)
                    var buffer = ctx.value.channel.allocator.buffer(capacity: responseBody.utf8.count)
                    buffer.writeString(responseBody)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/memory/ingest",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: responseBody,
                    responseStatus: 503,
                    startTime: logStartTime,
                    errorMessage: "memory database not ready"
                )
                return
            }

            let skipExtraction = req.skip_extraction ?? false

            // I3 — agent-id canonicalization. Recall and the per-agent
            // vector index key off Swift's (uppercase) `UUID.uuidString`, so
            // a lowercase UUID ingested verbatim would write where recall
            // never reads. Canonicalize a valid UUID to its uppercase form;
            // pass non-UUID ids through unchanged.
            let canonicalAgentId = UUID(uuidString: req.agent_id)?.uuidString ?? req.agent_id

            do {
                try db.deleteTranscriptForConversation(req.conversation_id)

                // I1 — idempotency. `episodes` has no `UNIQUE(conversation_id)`,
                // so re-ingesting the same conversation (e.g. re-running a
                // LoCoMo session) would otherwise stack duplicate episodes and
                // pending signals. Clearing both first makes a re-ingest fully
                // replace the conversation's prior memory state. Only when we
                // actually run the extraction pipeline — `skip_extraction`
                // callers explicitly want transcript-only storage untouched.
                if !skipExtraction {
                    try db.deletePendingSignalsForConversation(req.conversation_id)
                    try db.deleteEpisodesForConversation(req.conversation_id)
                }

                for (i, turn) in req.turns.enumerated() {
                    let turnDate = turn.date ?? req.session_date
                    try await MemoryCoordinator.shared.recordTurn(
                        MemoryTurnRecord(
                            agentId: canonicalAgentId,
                            conversationId: req.conversation_id,
                            transcriptConversationId: req.conversation_id,
                            userMessage: turn.user,
                            assistantMessage: turn.assistant,
                            userChunkIndex: i * 2,
                            sessionDate: turnDate,
                            transcriptDate: turnDate,
                            writesAgentTranscript: true,
                            distill: skipExtraction ? .none : .session(.user)
                        )
                    )
                }
            } catch {
                let responseBody = #"{"error":"memory_ingest_failed","message":"Memory transcript write failed"}"#
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                hop {
                    var responseHead = HTTPResponseHead(version: head.version, status: .internalServerError)
                    var buffer = ctx.value.channel.allocator.buffer(capacity: responseBody.utf8.count)
                    buffer.writeString(responseBody)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/memory/ingest",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: responseBody,
                    responseStatus: 500,
                    startTime: logStartTime,
                    errorMessage: "\(error)"
                )
                return
            }

            // Ingestion always implies "I'm done with this conversation
            // batch": flush distillation immediately so callers (benchmarks,
            // bulk imports) don't have to wait for the debounce. We now
            // *await* the outcome (forcing an on-demand cold load if the core
            // model isn't resident) and report it, instead of the old
            // fire-and-forget `flushSession` that returned `{"status":"ok"}`
            // even when the residency gate silently skipped distillation
            // entirely (issue #1632). The response is only written after the
            // distill resolves; cold loads can take tens of seconds, so the
            // benchmark client allows a long (300s) timeout.
            var distillation: DistillOutcome? = nil
            if !skipExtraction {
                distillation = await MemoryService.shared.flushSessionAndWait(
                    agentId: canonicalAgentId,
                    conversationId: req.conversation_id,
                    sessionDate: req.session_date
                )
            }

            // Build via JSONSerialization so the distillation detail string
            // (which can carry an arbitrary error message) is always escaped.
            var payload: [String: Any] = [
                "status": "ok",
                "turns_ingested": req.turns.count,
            ]
            if let distillation {
                payload["distillation"] = distillation.apiStatus
                if let episodeId = distillation.episodeId {
                    payload["episode_id"] = episodeId
                }
            }
            let responseBody: String =
                (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? "{\"status\":\"ok\",\"turns_ingested\":\(req.turns.count)}"
            var headers: [(String, String)] = [("Content-Type", "application/json")]
            headers.append(contentsOf: cors)
            let headersCopy = headers
            hop {
                var responseHead = HTTPResponseHead(version: head.version, status: .ok)
                var buffer = ctx.value.channel.allocator.buffer(capacity: responseBody.utf8.count)
                buffer.writeString(responseBody)
                var nioHeaders = HTTPHeaders()
                for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                nioHeaders.add(name: "Connection", value: "close")
                responseHead.headers = nioHeaders
                let c = ctx.value
                c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                    ctx.value.close(promise: nil)
                }
            }
            logSelf.logRequest(
                method: "POST",
                path: "/memory/ingest",
                userAgent: logUserAgent,
                requestBody: logRequestBody,
                responseBody: responseBody,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    /// Request body for `/memory/context`.
    private struct MemoryContextRequest: Codable {
        let agent_id: String
        let query: String
        let project_id: String?
    }

    /// The memory block the next turn for `agent_id` would carry for
    /// `query`, through the same coordinator the chat composer uses.
    /// Read-only; owner-only because it reveals stored memory.
    private func handleMemoryContext(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/memory/context"
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST", path: path, userAgent: userAgent, requestBody: nil,
                responseBody: body, responseStatus: Int(status.code), startTime: startTime)
        }

        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(MemoryContextRequest.self, from: data) else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {agent_id, query, project_id?}"}"#)
            return
        }
        guard MemoryConfigurationStore.load().enabled else {
            reply(.serviceUnavailable, #"{"error":"memory_disabled","message":"Memory is disabled"}"#)
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let agentId = UUID(uuidString: request.agent_id)?.uuidString ?? request.agent_id
        let projectId = request.project_id.flatMap(UUID.init(uuidString:))
        runRequestTask(priority: .userInitiated) {
            let agentMemoryOn = await MainActor.run { () -> Bool in
                guard let uuid = UUID(uuidString: agentId) else { return true }
                return !AgentManager.shared.effectiveMemoryDisabled(for: uuid)
            }
            let started = Date()
            let recall = await MemoryCoordinator.shared.recall(
                MemoryRecallRequest(
                    agentId: agentId,
                    query: request.query,
                    projectId: projectId,
                    includeAgentLane: agentMemoryOn
                )
            )
            let text = recall.text ?? ""
            var payload: [String: Any] = [
                "agent_id": agentId,
                "context": text,
                "tokens": TokenEstimator.estimate(text),
                "sections": recall.sectionTitles,
                "latency_ms": Int(Date().timeIntervalSince(started) * 1000),
            ]
            if let provider = recall.externalProvider {
                var external: [String: Any] = ["provider": provider, "injected": recall.externalText != nil]
                if let latency = recall.externalLatencyMs { external["latency_ms"] = latency }
                if let error = recall.externalError { external["error"] = error }
                payload["external"] = external
            }
            if agentMemoryOn {
                payload["candidates"] = await MemoryContextAssembler.shared.lastRecallCandidates(agentId: agentId)
                    .map { candidate -> [String: Any] in
                        var row: [String: Any] = [
                            "lane": candidate.lane.rawValue, "rank": candidate.rank,
                            "lexical": candidate.lexicalScore, "fused": candidate.fusedScore,
                            "outcome": candidate.outcome.rawValue, "line": String(candidate.line.prefix(160)),
                        ]
                        if let vector = candidate.vectorScore { row["vector"] = vector }
                        return row
                    }
            }
            let json =
                (try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? #"{"context":""}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "POST", path: path, userAgent: userAgent, requestBody: nil,
                    responseBody: json, responseStatus: 200, startTime: startTime)
            }
        }
    }

    // MARK: - Agents

    private struct AgentListItem: Codable {
        let id: String
        let name: String
        let description: String
        /// Background-generated routing summary, present only when the
        /// user left `description` blank and a summary has been produced.
        let generated_description: String?
        /// Mascot avatar identifier (e.g. "green") so paired peers can render
        /// the agent's own avatar instead of a generic monogram. nil = no
        /// mascot (client falls back to the name's initial). User-uploaded
        /// custom images are intentionally not serialized.
        let avatar: String?
        /// The agent's custom Action Bar (chat quick actions) so a connected
        /// peer can surface the agent's own prompt shortcuts in the empty
        /// state. Omitted (nil) when the agent uses the built-in chat
        /// defaults, so the client falls back to its own copy of them. The
        /// Orchestrator's configure-oriented defaults are sent in full
        /// (`clientQuickActions(for:)`).
        let chat_quick_actions: [AgentQuickAction]?
        let default_model: String?
        /// Server-resolved model id, known before the first streamed chunk.
        let effective_model: String?
        /// True when the resolved model has a `disableThinking` ModelProfile
        /// option — i.e. clients should render a thinking on/off toggle.
        let supports_thinking: Bool
        let supports_vision: Bool
        let is_built_in: Bool
        let memory_entry_count: Int
        let created_at: String
        let updated_at: String
        /// Crypto address the Secure Channel handshake is signed with. Remote
        /// clients pin it; nil when the agent has no derived identity yet.
        let address: String?
        /// Relay base URL (docs/MOBILE_PROTOCOL.md §6.1) when the agent's
        /// relay tunnel is enabled; nil = reachable on the LAN only.
        let relay_url: String?
        /// True when the agent has a user-supplied avatar image. The bytes are
        /// never inlined; owner callers fetch `GET /agents/{id}/avatar`.
        let custom_avatar: Bool?
        /// The agent's system prompt, on `GET /agents/{id}` and for owner
        /// callers only — a workspace peer has no business reading it.
        var system_prompt: String?
        /// What the phone can change (§13.2): `GET /agents/{id}` for owner
        /// callers and custom agents only.
        var settings: PhoneAgentEditing.Settings? = nil
        /// `connectFeatures`, on `GET /agents/{id}` only, so a paired peer
        /// that reads just its agent learns them too.
        var features: [String]? = nil
        /// The workflows this agent runs for the people it's shared with,
        /// on `GET /agents/{id}` for callers other than the owner.
        var hosted_workflows: [HostedWorkflowWire]? = nil
    }

    private struct AgentListResponse: Codable {
        let agents: [AgentListItem]
        /// What this Mac does that an older one doesn't, for a client to
        /// check before relying on it (docs/MOBILE_PROTOCOL.md §14.5).
        var features: [String] = HTTPHandler.connectFeatures
    }

    /// `session_create`: a run may start a chat with `osaurus_create_session`.
    /// `host_history`: a run with `session_id` may send only its new message
    /// with `"osaurus_history": "host"`. `conversation_events`: the caller
    /// can collect what the owner said with `GET /conversations/{id}/events`.
    /// `caller_v2`: `osaurus_caller` signatures may cover name and owner.
    /// `context_usage`: `GET /sessions/{id}/context` prices a chat's next send.
    /// `voice_call_context`: `osaurus_voice_call` adds nothing to the messages (the phone sends
    /// its own call instructions), keeps call turns lean and the model warm between them.
    /// `hosted_workflows`: `GET /agents/{id}` lists the workflows the agent runs for the people it's shared
    /// with, and `/agents/{id}/workflows/…` runs them (`HostedWorkflowHost`).
    static let connectFeatures = [
        "session_create", "host_history", "conversation_events", "caller_v2", "context_usage", "voice_call_context",
        HostedWorkflowHost.feature,
    ]

    /// The Action Bar a client shows for `agent`: its own, else for the
    /// Orchestrator the configure-oriented defaults its Mac chat shows (a
    /// client only knows the chat defaults). nil = the chat defaults, `[]` =
    /// hidden.
    static func clientQuickActions(for agent: Agent) -> [AgentQuickAction]? {
        if agent.isActionBarHidden { return [] }
        if let own = agent.chatQuickActions { return own }
        return agent.id == Agent.defaultId ? AgentQuickAction.defaultConfigurationQuickActions : nil
    }

    // MARK: - /pair/code (Osaurus Connect 6-digit pairing)

    /// GET /pair/hello — "is there an Osaurus here?" for a phone whose Bonjour
    /// is blocked: it probes the addresses on its own subnet and pairs with
    /// whichever answers. Public and LAN-only, and it says nothing a Bonjour
    /// TXT record does not already say: the Mac's name, the wire version,
    /// and whether a pairing code is currently showing.
    private func handlePairHelloEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/pair/hello"
        let cors = stateRef.value.corsHeaders
        MobileConnectLog.write("pair/hello: probed from \(remoteIP(context))")
        guard !stateRef.value.isRelayOrigin else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(
                context: context, version: head.version, status: .forbidden, headers: headers,
                body: #"{"error":"lan_only"}"#
            )
            return
        }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let (name, pairing, version) = await MainActor.run {
                (
                    Host.current().localizedName ?? "Osaurus",
                    MobilePairingService.shared.activeCode != nil,
                    MobilePairingService.wireVersion
                )
            }
            let body =
                (try? JSONSerialization.data(withJSONObject: [
                    "v": version, "name": name, "pairing": pairing,
                ])).map { String(decoding: $0, as: UTF8.self) } ?? #"{"v":1}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: body)
                self.logRequest(
                    method: "GET", path: path, userAgent: userAgent, requestBody: nil,
                    responseBody: body, responseStatus: 200, startTime: startTime
                )
            }
        }
    }

    /// POST /pair/code — redeem the 6-digit code shown in Settings → Osaurus
    /// Connect for a master-scoped access key and the agent roster, HPKE-sealed
    /// to the phone's ephemeral key (docs/MOBILE_PROTOCOL.md §11). LAN only:
    /// relay-origin requests are refused so the code can't be guessed from
    /// the internet. Wrong codes get one uniform `invalid_code` answer; the
    /// code itself dies after `PairingCode.maxFailedAttempts` wrong guesses.
    private func handlePairCodeEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let cors = stateRef.value.corsHeaders

        func reply(status: HTTPResponseStatus, body: String, logBody: String? = nil) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            // Never log the code, the device id, or the sealed key.
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: "<redacted>",
                responseBody: logBody ?? body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        guard !stateRef.value.isRelayOrigin else {
            MobileConnectLog.write("pair/code: refused a relay-origin request (LAN only)")
            reply(
                status: .forbidden,
                body: #"{"error":"lan_only","message":"Pair on the same network as this Mac."}"#
            )
            return
        }
        let pairingIP = remoteIP(context)
        MobileConnectLog.write("pair/code: request from \(pairingIP)")
        guard PairingRateLimiter.shared.allow(ip: pairingIP) else {
            sendPairingRateLimited(
                head: head,
                context: context,
                path: path,
                method: "POST",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }

        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        // v1 sends the code and a key to seal to; v2 (SPAKE2) never sends
        // the code, and confirms in a second step on `/pair/confirm`.
        struct Version: Decodable { let v: Int }
        let decoder = JSONDecoder()
        let redeem: @MainActor @Sendable () -> MobilePairingService.RedeemOutcome
        if path == "/pair/confirm", let request = try? decoder.decode(MobilePairConfirmRequest.self, from: data) {
            redeem = { MobilePairingService.shared.confirmExchange(request) }
        } else if path == "/pair/code", (try? decoder.decode(Version.self, from: data))?.v == PairingSPAKE2.version,
            let request = try? decoder.decode(MobilePairStartRequest.self, from: data)
        {
            redeem = { MobilePairingService.shared.startExchange(request) }
        } else if path == "/pair/code", let request = try? decoder.decode(MobilePairRequest.self, from: data) {
            redeem = { MobilePairingService.shared.redeem(request) }
        } else {
            reply(status: .badRequest, body: #"{"error":"bad_request","message":"Invalid pairing request"}"#)
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome = await MainActor.run { redeem() }
            hop {
                let context = ctx.value
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                let status: HTTPResponseStatus
                let body: String
                var logBody: String?
                switch outcome {
                case .paired(let response, _):
                    MobileConnectLog.write("pair/code: paired a phone from \(pairingIP)")
                    status = .ok
                    body =
                        (try? JSONEncoder().encode(response)).map { String(decoding: $0, as: UTF8.self) }
                        ?? #"{"error":"encoding_failed"}"#
                    logBody = #"{"v":1,"sealed":"<redacted>"}"#
                case .answered(let answer, let redacted):
                    MobileConnectLog.write("\(path): answered a v2 pairing step from \(pairingIP)")
                    status = .ok
                    body = answer
                    logBody = redacted
                case .invalidCode:
                    MobileConnectLog.write("pair/code: wrong or expired code from \(pairingIP)")
                    PairingRateLimiter.shared.penalize(ip: pairingIP)
                    status = .unauthorized
                    body = #"{"error":"invalid_code","message":"That code is wrong or has expired."}"#
                case .badRequest(let message):
                    MobileConnectLog.write("pair/code: bad request from \(pairingIP): \(message)")
                    status = .badRequest
                    let encoded =
                        (try? JSONEncoder().encode(["error": "bad_request", "message": message]))
                        .map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"bad_request"}"#
                    body = encoded
                }
                self.sendResponse(
                    context: context,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: body
                )
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: "<redacted>",
                    responseBody: logBody ?? body,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// POST /pair/unpair — the paired phone unpairs itself (revokes its own
    /// key and clears the Mobile page). Authenticated by the auth
    /// gate; only the key minted for the current paired device is accepted.
    private func handlePairUnpairEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/pair/unpair"
        let cors = stateRef.value.corsHeaders
        let keyNonce = inboundConnectionInfo()?.accessKeyId
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let unpaired: Bool
            if let keyNonce {
                unpaired = await MainActor.run { MobilePairingService.shared.unpairIfCaller(keyNonce: keyNonce) }
            } else {
                unpaired = false
            }
            let status: HTTPResponseStatus = unpaired ? .ok : .forbidden
            let body =
                unpaired
                ? #"{"ok":true}"#
                : #"{"error":"not_paired_device","message":"Only the iPhone that paired can unpair itself."}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: body
                )
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: body,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    // MARK: - Owner model picker (Osaurus Connect)

    /// One chat model as the Mac's composer picker shows it.
    struct PickerModelDTO: Encodable {
        let id: String
        let name: String
        /// Tab / section title: "Local", "Apple Foundation", or the provider name.
        let provider: String
        /// `foundation | local | remote`
        let source: String
        let vision: Bool
        let thinking: Bool
        let params: String?
        let quantization: String?
        /// False for local bundles the picker greys out (non-MLX format).
        let available: Bool
        let description: String?
        /// The picker tab holding this model (`local`, `remote-<uuid>`) and its
        /// title (`Local`, the provider name).
        let tab: String
        let tabTitle: String
        /// Key in the Mac's favourites list (source key + id).
        let favoriteKey: String
        /// Context window in tokens, for the context-limit filter.
        let contextLength: Int?
        /// Router price in micro-USD per million tokens, for the price sort.
        let inputPrice: Int64?
        let outputPrice: Int64?
        /// Where an externally discovered local bundle came from ("LM
        /// Studio"), for the Local tab's source filter.
        let externalSource: String?
        /// `chat` or `image`. Image models answer through `/images/generations`,
        /// never a chat run; `edits` says `/images/edits` takes a source image.
        let kind: String
        let edits: Bool
        /// For `kind: image` only: what the Mac's composer offers for this
        /// model (size, steps, CFG, seed, strength, negative prompt), so the
        /// phone can show the same controls (MOBILE_PROTOCOL.md §12.5).
        let image: PickerImageDTO?
        /// For a cloud image model only: its target, the choices its catalog
        /// offers and its starting price, for the phone's controls and its
        /// spend confirmation (MOBILE_PROTOCOL.md §12.5).
        let cloud: PickerCloudImageDTO?
        /// For a cloud chat model: how the Privacy Filter treats a run on it,
        /// `review` (asks before sending) or `auto` (redacts unasked); absent
        /// when it doesn't run, so a voice call can ask the user first
        /// (MOBILE_PROTOCOL.md §6.5).
        let privacy: String?
        /// A run on this model goes end-to-end encrypted to an attested
        /// enclave (MOBILE_PROTOCOL.md §12).
        let encrypted: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, provider, source, vision, thinking, params, quantization, available, description, tab
            case kind, edits
            case image
            case cloud
            case privacy
            case encrypted
            case tabTitle = "tab_title"
            case favoriteKey = "favorite_key"
            case contextLength = "context_length"
            case inputPrice = "input_price"
            case outputPrice = "output_price"
            case externalSource = "external_source"
        }
    }

    /// A cloud image model: where `/images/generations` sends it (`target`),
    /// the catalog's choices, and the cheapest price, in USD and as the
    /// Mac's own "From … credits" label. Billable: the phone confirms before
    /// it sends `allow_remote_media_spend`.
    struct PickerCloudImageDTO: Encodable {
        struct Target: Encodable {
            let backend: String
            let providerId: String?
            let model: String

            enum CodingKeys: String, CodingKey {
                case backend, model
                case providerId = "provider_id"
            }
        }

        let target: Target
        let aspectRatios: [String]
        let defaultAspectRatio: String?
        let resolutions: [String]
        let defaultResolution: String?
        let qualities: [String]
        let defaultQuality: String?
        let defaultSteps: Int?
        let maxSteps: Int?
        let promptCharacterLimit: Int?
        let formats: [String]
        let maxCount: Int
        let minPriceUSD: Double?
        let priceLabel: String?
        let privacy: String?

        enum CodingKeys: String, CodingKey {
            case target, resolutions, qualities, formats, privacy
            case aspectRatios = "aspect_ratios"
            case defaultAspectRatio = "default_aspect_ratio"
            case defaultResolution = "default_resolution"
            case defaultQuality = "default_quality"
            case defaultSteps = "default_steps"
            case maxSteps = "max_steps"
            case promptCharacterLimit = "prompt_character_limit"
            case maxCount = "max_count"
            case minPriceUSD = "min_price_usd"
            case priceLabel = "price_label"
        }

        init?(_ item: ModelPickerItem) {
            guard let media = item.mediaModel, media.kind == .image, media.isAvailable else { return nil }
            switch media.target.backend {
            case .local: return nil
            case .remoteProvider(let id):
                target = Target(backend: "remote_provider", providerId: id.uuidString, model: media.target.modelID)
            case .osaurusCloud:
                target = Target(backend: "osaurus_cloud", providerId: nil, model: media.target.modelID)
            }
            let c = media.constraints
            aspectRatios = c.aspectRatios
            defaultAspectRatio = c.defaultAspectRatio
            resolutions = c.resolutions
            defaultResolution = c.defaultResolution
            qualities = c.qualities
            defaultQuality = c.defaultQuality
            defaultSteps = c.defaultSteps
            maxSteps = c.maxSteps
            promptCharacterLimit = c.promptCharacterLimit
            formats = ImageOutputFormat.allCases.map(\.rawValue)
            maxCount = 4
            minPriceUSD = media.pricing?.minimumUSD
            priceLabel = minPriceUSD.map { "From \(OsaurusRouter.formatUSDAsCredits($0))" }
            privacy = media.privacy
        }
    }

    /// Image controls for one model: the `/images/models` capabilities,
    /// defaults and limits, plus the ranges the composer clamps to on send.
    struct PickerImageDTO: Encodable {
        let capabilities: ImageCapabilitiesDTO
        let defaults: ImageDefaultsDTO
        let limits: ImageLimitsDTO
        let maxGuidance: Double

        enum CodingKeys: String, CodingKey {
            case capabilities, defaults, limits
            case maxGuidance = "max_guidance"
        }

        init?(_ item: ModelPickerItem) {
            guard item.isPhoneImageModel, let caps = item.imageCapabilities else { return nil }
            capabilities = ImageCapabilitiesDTO(
                text_to_image: caps.textToImage,
                image_edit: caps.imageEdit,
                upscale: caps.upscale,
                negative_prompt: caps.negativePrompt,
                edit_negative_prompt: caps.editNegativePrompt,
                edit_strength: caps.editStrength,
                mask: caps.mask,
                multiple_source_images: caps.multipleSourceImages,
                lora: caps.lora
            )
            defaults = ImageDefaultsDTO(
                steps: item.imageDefaultSteps,
                guidance: item.imageDefaultGuidance.map { Double($0) }
            )
            limits = ImageHTTPParameterBuilder.limits(canonicalName: item.imageCanonicalName,
                capabilities: caps, runtime: item.imageRequestLimits)
            maxGuidance = 20
        }
    }

    /// Whether the caller owns this Mac: loopback, or a master-scoped key
    /// (e.g. the Osaurus Connect phone). Agent-scoped / workspace keys don't.
    private func callerOwnsThisMac(_ context: ChannelHandlerContext) -> Bool {
        isLoopbackConnection(context) || stateRef.value.authedScopeIsMaster
    }

    /// Whose named runs a caller may follow or stop: the owner's (nil
    /// nonce), or — for a teammate / invite-link peer on the Secure Channel —
    /// only those named under their own access key. Nil: neither.
    private func detachedRunScope(_ context: ChannelHandlerContext) -> DetachedRunScope? {
        if callerOwnsThisMac(context) { return DetachedRunScope(keyNonce: nil) }
        guard stateRef.value.isSecureChannel, let nonce = inboundConnectionInfo()?.accessKeyId else { return nil }
        return DetachedRunScope(keyNonce: nonce)
    }

    private struct DetachedRunScope {
        let keyNonce: String?
    }

    private func sendOwnerOnlyForbidden(head: HTTPRequestHead, context: ChannelHandlerContext, path: String, startTime: Date, userAgent: String?) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        let body = #"{"error":"owner_only","message":"Only this Mac's owner can do that."}"#
        sendResponse(context: context, version: head.version, status: .forbidden, headers: headers, body: body)
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: 403,
            startTime: startTime
        )
    }

    /// The picker rows `/models/picker` and the iPhone's Sync model list
    /// share, in the Mac picker's tab order.
    static func pickerModels(
        _ items: [ModelPickerItem],
        allItems: [ModelPickerItem],
        privacyConfig: PrivacyFilterConfiguration = PrivacyFilterStore.snapshot(),
        encryptedChatEnabled: Bool = OsaurusRouter.isEncryptedChatEnabled
    ) -> [PickerModelDTO] {
        // Grouped as the Mac picker groups them, so the phone shows the
        // same tabs in the same order, encrypted models first.
        let tabbed = items.groupedByTab().flatMap { tab in
            ChatModelPickerProvider.encryptedFirst(tab.models, enabled: encryptedChatEnabled).map { (tab: tab, item: $0) }
        }
        return tabbed.map { entry -> PickerModelDTO in
            let (tab, item) = entry
            let encrypted = item.goesEncrypted(enabled: encryptedChatEnabled)
            let source: String
            switch item.source {
            case .foundation: source = "foundation"
            case .local: source = "local"
            case .remote: source = "remote"
            case .imageGeneration: source = "image"
            }
            let cloud = PickerCloudImageDTO(item)
            var privacy: String?
            if case .remote(_, let providerId) = item.source, privacyConfig.isEnabled(forProviderId: providerId),
                !(encrypted && privacyConfig.passesEncryptedTurnsUnfiltered)
            {
                privacy = privacyConfig.defaultReviewPolicy == .autoRedact ? "auto" : "review"
            }
            return PickerModelDTO(
                id: item.id,
                name: item.displayName,
                provider: item.source.displayName,
                source: source,
                // Same image gate as the desktop composer, so remote chat
                // models (isVLM false, no capability metadata) are not
                // reported as text-only. Image models keep their own flag.
                vision: cloud == nil && !item.isPhoneImageModel
                    ? ChatSession.modelSupportsImages(modelId: item.id, pickerItems: allItems)
                    : item.isVLM,
                // An image model never thinks, whatever chat profile its name matches.
                thinking: cloud == nil && !item.isPhoneImageModel
                    && ModelProfileRegistry.profile(for: item.id)?.thinkingOption != nil,
                params: item.parameterCount,
                quantization: item.quantization,
                available: source != "local" || item.isMLXFormat,
                description: item.description,
                tab: tab.key,
                tabTitle: tab.title,
                favoriteKey: item.favoriteKey,
                contextLength: item.contextLength,
                inputPrice: item.inputPriceMicroPerMTok,
                outputPrice: item.outputPriceMicroPerMTok,
                externalSource: item.externalSource,
                kind: item.isPhoneImageModel || cloud != nil ? "image" : "chat",
                // Cloud models can't edit over HTTP yet.
                edits: cloud == nil && item.isImageEditDelegateCandidate,
                image: PickerImageDTO(item),
                cloud: cloud,
                privacy: privacy,
                encrypted: encrypted
            )
        }
    }

    /// GET /models/picker — the chat models the Mac's composer picker lists,
    /// with display names and capability flags (docs/MOBILE_PROTOCOL.md §12).
    private func handleModelPickerEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: "/models/picker", startTime: startTime, userAgent: userAgent)
            return
        }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            // Chat models, ready on-device image models and available cloud
            // image models, which the Mac picker also lists (picking one puts
            // the composer in image mode).
            // The items as they stand: kept current by every change already,
            // where a rebuild per request cost the phone seconds a time.
            let clock = ContinuousClock()
            let began = clock.now
            let allItems = await ModelPickerItemCache.shared.currentItems()
            let gathered = clock.now
            let items = allItems
                .filter { $0.isLikelyChatCapable || $0.isPhoneImageModel || PickerCloudImageDTO($0) != nil }
            let favorites = await MainActor.run { FavoriteModelsStore.shared.favoriteKeys }
            let models = Self.pickerModels(items, allItems: allItems)
            // One model at a time: one that can't be encoded (a NaN in its
            // numbers, say) is left out, and said, rather than the whole list
            // going out empty, which emptied the phone's picker.
            let encoder = JSONEncoder.osaurusCanonical()
            var encoded: [String] = []
            for model in models {
                do {
                    encoded.append(String(decoding: try encoder.encode(model), as: UTF8.self))
                } catch {
                    MobileConnectLog.write("models/picker: left out \(model.id): \(error)")
                }
            }
            let favoritesJSON = (try? encoder.encode(favorites)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            let json = #"{"favorites":"# + favoritesJSON + #","models":["# + encoded.joined(separator: ",") + "]}"
            let sentCount = encoded.count
            let ms = { (from: ContinuousClock.Instant, to: ContinuousClock.Instant) in
                Int(from.duration(to: to) / .milliseconds(1))
            }
            MobileConnectLog.write(
                "models/picker: sent \(sentCount) of \(models.count) models, \(json.utf8.count) bytes; "
                    + "items \(ms(began, gathered)) ms, rest \(ms(gathered, clock.now)) ms"
            )
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/models/picker",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"models\":[\(sentCount) of \(models.count) items]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct SetAgentModelRequest: Decodable {
        /// Model id from `/models/picker`; null/empty resets to the default.
        let model: String?
    }

    /// PUT /agents/{id}/model — set an agent's default model, exactly what
    /// picking a model in the Mac composer does (`updateDefaultModel`).
    private func handleSetAgentModelEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "PUT",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 3, components[0] == "agents",
            let agentId = UUID(uuidString: String(components[1]))
                ?? AgentIdentityRegistry.shared.agentId(forAddress: String(components[1]))
        else {
            reply(.badRequest, #"{"error":"invalid_agent_id"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(SetAgentModelRequest.self, from: data) else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {\"model\": \"…\"}"}"#)
            return
        }
        let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (model?.isEmpty ?? true) ? nil : model

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome: (HTTPResponseStatus, String) = await MainActor.run {
                // The Orchestrator is a built-in the owner may retune: its
                // model lives in the Orchestrator settings, and
                // `updateDefaultModel` writes there for `defaultId`. Any
                // other built-in stays read-only.
                guard let agent = AgentManager.shared.agent(for: agentId),
                    !agent.isBuiltIn || agent.id == Agent.defaultId
                else {
                    return (.notFound, #"{"error":"agent_not_found"}"#)
                }
                AgentManager.shared.updateDefaultModel(for: agentId, model: normalized)
                let effective = AgentManager.shared.effectiveModel(for: agentId) ?? ""
                return (.ok, Self.jsonObjectString(["ok": true, "effective_model": effective]))
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: outcome.0,
                    headers: headers,
                    body: outcome.1
                )
                self.logRequest(
                    method: "PUT",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: outcome.1,
                    responseStatus: Int(outcome.0.code),
                    startTime: startTime
                )
            }
        }
    }

    private struct ModelFavoriteRequest: Decodable {
        /// `favorite_key` from `/models/picker`.
        let key: String
        let favorite: Bool
    }

    /// PUT /models/favorites — heart or unheart a model in the Mac's
    /// favourites, as the picker rows' heart does; answers with the list
    /// (docs/MOBILE_PROTOCOL.md §12.4).
    private func handleModelFavoriteEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/models/favorites"
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(ModelFavoriteRequest.self, from: data),
            !request.key.isEmpty
        else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            let body = #"{"error":"bad_request","message":"Expected {\"key\": \"…\", \"favorite\": true}"}"#
            sendResponse(context: context, version: head.version, status: .badRequest, headers: headers, body: body)
            logRequest(
                method: "PUT",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: 400,
                startTime: startTime
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let favorites: [String] = await MainActor.run {
                let store = FavoriteModelsStore.shared
                if request.favorite { store.add(request.key) } else { store.remove(request.key) }
                return store.favoriteKeys
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(["favorites": favorites]))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"favorites":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "PUT",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"favorites\":[\(favorites.count) keys]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct ModelOptionsRequest: Decodable {
        let model: String
        /// PUT only: an option id from the snapshot, or `thinking`.
        let option: String?
        /// PUT only: a segment id or a bool; null resets to the default.
        let value: ModelOptionValue?

        private enum CodingKeys: String, CodingKey { case model, option, value }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            model = try container.decode(String.self, forKey: .model)
            option = try container.decodeIfPresent(String.self, forKey: .option)
            if let flag = try? container.decodeIfPresent(Bool.self, forKey: .value) {
                value = .bool(flag)
            } else if let text = try? container.decodeIfPresent(String.self, forKey: .value) {
                value = .string(text)
            } else {
                value = nil
            }
        }
    }

    /// POST /models/options — a model's picker options (Thinking, effort,
    /// other profile options); PUT /models/options — store one of them, as
    /// the Mac composer's Model Options rows do. Both answer with the
    /// model's current options (docs/MOBILE_PROTOCOL.md §12.3).
    private func handleModelOptionsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/models/options"
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let method = head.method == .PUT ? "PUT" : "POST"
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: method,
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(ModelOptionsRequest.self, from: data),
            !request.model.isEmpty,
            head.method != .PUT || request.option != nil
        else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {\"model\": \"…\"}"}"#)
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let isWrite = head.method == .PUT
        runRequestTask(priority: .userInitiated) {
            // An image model has no chat options: a name that matches a chat
            // profile (Thinking and all) mustn't lend it any. Its controls are
            // the picker's `image` block.
            let write = isWrite ? request.option.map { (option: $0, value: request.value) } : nil
            let outcome: (HTTPResponseStatus, String)
            do {
                let snapshot = try await ModelOptionsSnapshot.answer(model: request.model, write: write)
                if let json = try? JSONEncoder.osaurusCanonical().encode(snapshot) {
                    outcome = (.ok, String(decoding: json, as: UTF8.self))
                } else {
                    outcome = (.internalServerError, #"{"error":"encoding_failed"}"#)
                }
            } catch ModelOptionsSnapshot.ApplyError.unknownOption {
                outcome = (.notFound, #"{"error":"unknown_option"}"#)
            } catch {
                outcome = (.badRequest, #"{"error":"invalid_value"}"#)
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: outcome.0,
                    headers: headers,
                    body: outcome.1
                )
                self.logRequest(
                    method: method,
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: outcome.1,
                    responseStatus: Int(outcome.0.code),
                    startTime: startTime
                )
            }
        }
    }

    /// GET /agents/{id}/avatar — the agent's user-supplied avatar image
    /// bytes. Owner-only (the image is host content), and only for agents
    /// whose metadata says `custom_avatar` (docs/MOBILE_PROTOCOL.md §13).
    private func handleAgentAvatarEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        guard components.count == 3, components[0] == "agents",
            let agentId = UUID(uuidString: String(components[1]))
                ?? AgentIdentityRegistry.shared.agentId(forAddress: String(components[1]))
        else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: #"{"error":"invalid_agent_id"}"#
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let url = await MainActor.run { AgentManager.shared.agent(for: agentId)?.customAvatarURL }
            guard let url, let data = try? Data(contentsOf: url) else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: #"{"error":"no_custom_avatar"}"#
                    )
                    self.logRequest(
                        method: "GET",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: #"{"error":"no_custom_avatar"}"#,
                        responseStatus: 404,
                        startTime: startTime
                    )
                }
                return
            }
            let contentType = Self.imageContentType(forPathExtension: url.pathExtension)
            hop {
                let context = ctx.value
                var head2 = HTTPResponseHead(version: head.version, status: .ok)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: contentType)
                headers.add(name: "Content-Length", value: String(data.count))
                headers.add(name: "Cache-Control", value: "no-store")
                for (name, value) in cors { headers.add(name: name, value: value) }
                head2.headers = headers
                var buffer = context.channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                context.write(NIOAny(HTTPServerResponsePart.head(head2)), promise: nil)
                context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?)), promise: nil)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "<\(data.count) bytes \(contentType)>",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    static func imageContentType(forPathExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "webp": return "image/webp"
        case "tiff", "tif": return "image/tiff"
        default: return "image/jpeg"
        }
    }

    /// One tool of `GET /agents/{id}/tools`.
    struct AgentToolDTO: Encodable {
        let name: String
        let description: String
        let enabled: Bool
        /// `auto | ask | deny`
        let policy: String
        /// False when running it would raise an approval card on the Mac, or
        /// the surface blocks it outright — a remote client can't answer that
        /// card yet, so those tools are not safe to rely on from the phone.
        let remote_safe: Bool
        /// Ungranted requirements / missing system permissions, when any.
        let blocked_by: [String]?
        /// Always loaded, not picked per agent: it follows the agent's own
        /// switches (§14.12).
        let built_in: Bool
        /// The agent has it on: in its own tool list, or built in.
        let agent_enabled: Bool
    }

    private struct AgentToolsResponse: Encodable {
        let tools: [AgentToolDTO]
    }

    /// GET /agents/{id}/tools — the tools this Mac exposes, with the
    /// permission state a remote client needs (docs/MOBILE_PROTOCOL.md §14.4).
    private func handleAgentToolsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        // The agent the catalog is for: which of its tools it has on.
        let agentId = path.split(separator: "/").dropFirst().first.flatMap { UUID(uuidString: String($0)) }
        runRequestTask(priority: .userInitiated) {
            let tools: [AgentToolDTO] = await MainActor.run {
                let agent = agentId.flatMap { AgentManager.shared.agent(for: $0) }
                return ToolRegistry.shared.listTools().map { Self.agentToolDTO(for: $0, agent: agent) }
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(AgentToolsResponse(tools: tools)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"tools":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"tools\":[\(tools.count)]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct AgentToolPatchRequest: Decodable {
        let enabled: Bool?
        let policy: String?
        let agent_enabled: Bool?
    }

    /// A §14.7 body: `enabled` and `policy` are Mac-wide, `agentEnabled` is
    /// the agent's own choice (§14.12).
    struct ToolPatch: Equatable {
        let enabled: Bool?
        let policy: ToolPermissionPolicy?
        let agentEnabled: Bool?
    }

    /// Parses a §14.7 body. Nil when it carries no field, or when any field
    /// it does carry is invalid (a policy that is not `auto` / `ask` /
    /// `deny`, a switch that is not a boolean), so nothing is half-applied.
    static func toolPatch(from data: Data) -> ToolPatch? {
        guard let request = try? JSONDecoder().decode(AgentToolPatchRequest.self, from: data),
            request.enabled != nil || request.policy != nil || request.agent_enabled != nil
        else { return nil }
        var policy: ToolPermissionPolicy?
        if let raw = request.policy {
            guard let parsed = ToolPermissionPolicy(rawValue: raw) else { return nil }
            policy = parsed
        }
        return ToolPatch(enabled: request.enabled, policy: policy, agentEnabled: request.agent_enabled)
    }

    /// One row of the tool catalog, shared by the GET and the PATCH reply.
    @MainActor
    static func agentToolDTO(for entry: ToolRegistry.ToolEntry, agent: Agent?) -> AgentToolDTO {
        let registry = ToolRegistry.shared
        let info = registry.policyInfo(for: entry.name)
        let policy = info?.effectivePolicy ?? .auto
        let missingGrants = (info?.grantsByRequirement ?? [:])
            .filter { !$0.value }
            .map(\.key)
        let missingSystem = (info?.systemPermissionStates ?? [:])
            .filter { !$0.value }
            .map(\.key.rawValue)
        let blocked = (missingGrants + missingSystem).sorted()
        let deniedHere = ToolRegistry.isDeniedForCurrentSurface(entry.name)
        return AgentToolDTO(
            name: entry.name,
            description: entry.description,
            enabled: entry.enabled,
            policy: policy.rawValue,
            remote_safe: policy == .auto && blocked.isEmpty && !deniedHere && entry.enabled,
            blocked_by: blocked.isEmpty ? nil : blocked,
            built_in: PhoneAgentEditing.isBuiltInTool(entry.name),
            agent_enabled: agent.map { PhoneAgentEditing.agentHasTool(entry.name, agent: $0) } ?? true
        )
    }

    /// PATCH /agents/{id} changes a custom agent's settings, DELETE /agents/{id}
    /// deletes it (docs/MOBILE_PROTOCOL.md §13.3–§13.4). Owner-only.
    private func handleEditAgentEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let method = head.method.rawValue
        let components = path.split(separator: "/")
        guard components.count == 2, let agentId = UUID(uuidString: String(components[1])) else {
            sendAgentEditResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"invalid_agent_id"}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }
        var body = Data()
        if var buffer = stateRef.value.requestBodyBuffer {
            body = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
        }
        let isDelete = head.method == .DELETE
        // The agent this request came in through, which it must not delete.
        let connectedThrough = stateRef.value.secureChannelAgentAddress

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome: (status: HTTPResponseStatus, json: String)
            do {
                if isDelete {
                    let deleted = try await PhoneAgentEditing.delete(agentId, connectedThrough: connectedThrough)
                    outcome =
                        deleted
                        ? (.ok, #"{"ok":true}"#)
                        : (
                            .internalServerError,
                            Self.jsonObjectString(["error": "delete_failed", "message": "Couldn't delete the agent."])
                        )
                } else {
                    let patch = try PhoneAgentEditing.patch(from: body)
                    try await PhoneAgentEditing.apply(patch, to: agentId)
                    outcome = (.ok, #"{"ok":true}"#)
                }
            } catch let error as PhoneAgentEditing.EditError {
                outcome = Self.agentEditFailure(error)
            } catch {
                // The sandbox boots after the reply (`waitForSandbox: false`),
                // so anything here really failed.
                outcome = (
                    .internalServerError,
                    Self.jsonObjectString(["error": "edit_failed", "message": error.localizedDescription])
                )
            }
            hop {
                self.sendAgentEditResponse(
                    context: ctx.value,
                    head: head,
                    cors: cors,
                    status: outcome.status,
                    json: outcome.json,
                    path: path,
                    userAgent: userAgent,
                    startTime: startTime,
                    method: method
                )
            }
        }
    }

    /// POST /agents/{id}/tools/preset: `{"preset":"all" | "essential" | "none"}`,
    /// the Tools window's presets (docs/MOBILE_PROTOCOL.md §14.12). Answers
    /// with the agent's tool catalog, as §14.4.
    private func handleAgentToolPresetEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        var body = Data()
        if var buffer = stateRef.value.requestBodyBuffer {
            body = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
        }
        struct PresetRequest: Decodable { let preset: String }
        guard components.count == 4, let agentId = UUID(uuidString: String(components[1])),
            let raw = try? JSONDecoder().decode(PresetRequest.self, from: body),
            let preset = PhoneAgentEditing.ToolPreset(rawValue: raw.preset)
        else {
            sendAgentEditResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"bad_request","message":"Expected {preset: all, essential or none}"}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome: (status: HTTPResponseStatus, json: String) = await MainActor.run {
                do {
                    try PhoneAgentEditing.apply(preset, to: agentId)
                } catch let error as PhoneAgentEditing.EditError {
                    return Self.agentEditFailure(error)
                } catch {
                    return Self.agentEditFailure(.notEditable)
                }
                let agent = AgentManager.shared.agent(for: agentId)
                let tools = ToolRegistry.shared.listTools().map { Self.agentToolDTO(for: $0, agent: agent) }
                let json =
                    (try? JSONEncoder.osaurusCanonical().encode(AgentToolsResponse(tools: tools)))
                    .map { String(decoding: $0, as: UTF8.self) } ?? #"{"tools":[]}"#
                return (.ok, json)
            }
            hop {
                self.sendAgentEditResponse(
                    context: ctx.value,
                    head: head,
                    cors: cors,
                    status: outcome.status,
                    json: outcome.json,
                    path: path,
                    userAgent: userAgent,
                    startTime: startTime
                )
            }
        }
    }

    /// POST /agents/{id}/warm with `{"model": "…"}` (optional; the agent's
    /// own model without it): loads that local model as the owner's phone
    /// call connects, so its first turn doesn't wait on the load, and keeps
    /// it loaded as a call's turn does (MOBILE_PROTOCOL §6.5). Answers once
    /// loaded: `{"loaded":true,"already":false}`; a cloud model has nothing
    /// to load, `{"loaded":false}`. Owner-only and over the Secure Channel
    /// only, as it changes what the Mac holds in memory.
    private func handleAgentWarmEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        var body = Data()
        if var buffer = stateRef.value.requestBodyBuffer {
            body = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
        }
        struct WarmRequest: Decodable { let model: String? }
        let requested = body.isEmpty ? nil : (try? JSONDecoder().decode(WarmRequest.self, from: body))?.model
        guard components.count == 3, let agentId = UUID(uuidString: String(components[1])) else {
            sendAgentWarmResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"bad_request","message":"Expected /agents/{id}/warm"}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            // An agent with no model set has nothing to warm: that is no
            // missing agent, so it answers as for a cloud model.
            let (exists, model): (Bool, String?) = await MainActor.run {
                guard AgentManager.shared.agent(for: agentId) != nil else { return (false, nil) }
                let model =
                    requested.flatMap { $0.isEmpty ? nil : $0 } ?? AgentManager.shared.effectiveModel(for: agentId)
                return (true, model)
            }
            let outcome: (status: HTTPResponseStatus, json: String)
            if !exists {
                outcome = (.notFound, #"{"error":"agent_not_found"}"#)
            } else if let model {
                do {
                    switch try await ModelRuntime.shared.warmForVoiceCall(name: model) {
                    case nil: outcome = (.ok, #"{"loaded":false}"#)
                    case let already?: outcome = (.ok, #"{"loaded":true,"already":\#(already)}"#)
                    }
                } catch {
                    outcome = (.internalServerError, #"{"error":"load_failed"}"#)
                }
            } else {
                outcome = (.ok, #"{"loaded":false}"#)
            }
            hop {
                self.sendAgentWarmResponse(
                    context: ctx.value,
                    head: head,
                    cors: cors,
                    status: outcome.status,
                    json: outcome.json,
                    path: path,
                    userAgent: userAgent,
                    startTime: startTime
                )
            }
        }
    }

    private func sendAgentWarmResponse(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        cors: [(String, String)],
        status: HTTPResponseStatus,
        json: String,
        path: String,
        userAgent: String?,
        startTime: Date
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: cors)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: json)
        logRequest(
            method: "POST",
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: json,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    private static func agentEditFailure(
        _ error: PhoneAgentEditing.EditError
    ) -> (status: HTTPResponseStatus, json: String) {
        let reply = error.reply
        return (
            HTTPResponseStatus(statusCode: reply.status),
            jsonObjectString(["error": reply.code, "message": reply.message])
        )
    }

    private func sendAgentEditResponse(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        cors: [(String, String)],
        status: HTTPResponseStatus,
        json: String,
        path: String,
        userAgent: String?,
        startTime: Date,
        method: String? = nil
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: cors)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: json)
        logRequest(
            method: method ?? head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: json,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    /// PATCH /agents/{id}/tools/{name} — turn a tool on or off, or change its
    /// permission behaviour, the way the Mac's Tools catalog does
    /// (docs/MOBILE_PROTOCOL.md §14.4). Tool settings are global on the Mac,
    /// so the agent id only scopes the route.
    private func handleUpdateAgentToolEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "PATCH",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 4, components[0] == "agents", components[2] == "tools",
            let toolName = String(components[3]).removingPercentEncoding, !toolName.isEmpty
        else {
            reply(.badRequest, #"{"error":"invalid_tool"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let patch = Self.toolPatch(from: data) else {
            reply(
                .badRequest,
                #"{"error":"bad_request","message":"Expected {enabled?, agent_enabled?, policy?}"}"#
            )
            return
        }
        let policy = patch.policy
        let enabled = patch.enabled
        let agentEnabled = patch.agentEnabled
        let agentId = UUID(uuidString: String(components[1]))

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome: (HTTPResponseStatus, String) = await MainActor.run {
                let registry = ToolRegistry.shared
                guard registry.isRegistered(toolName) else {
                    return (.notFound, #"{"error":"tool_not_found"}"#)
                }
                if let agentEnabled {
                    guard let agentId else { return (.badRequest, #"{"error":"invalid_agent_id"}"#) }
                    do {
                        try PhoneAgentEditing.setTool(toolName, enabled: agentEnabled, for: agentId)
                    } catch {
                        let failure = Self.agentEditFailure(
                            error as? PhoneAgentEditing.EditError ?? .notEditable
                        )
                        return (failure.status, failure.json)
                    }
                }
                // Only after the agent's own change, which can still be refused
                // and changes nothing when it is: a refusal must leave the
                // Mac-wide settings untouched too.
                if let enabled { registry.setEnabled(enabled, for: toolName) }
                if let policy { registry.setPolicy(policy, for: toolName) }
                guard let entry = registry.listTools().first(where: { $0.name == toolName }) else {
                    return (.notFound, #"{"error":"tool_not_found"}"#)
                }
                let agent = agentId.flatMap { AgentManager.shared.agent(for: $0) }
                let dto = Self.agentToolDTO(for: entry, agent: agent)
                let json =
                    (try? JSONEncoder.osaurusCanonical().encode(dto))
                    .map { String(decoding: $0, as: UTF8.self) } ?? #"{"ok":true}"#
                return (.ok, json)
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: outcome.0,
                    headers: headers,
                    body: outcome.1
                )
                self.logRequest(
                    method: "PATCH",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: outcome.1,
                    responseStatus: Int(outcome.0.code),
                    startTime: startTime
                )
            }
        }
    }

    /// POST /workspace-agents/{workspaceId}/{address}/run — run a teammate's
    /// shared agent (docs/MOBILE_PROTOCOL.md §15.2). The run happens on THEIR
    /// Mac: this one only holds the workspace membership, prepares the relay
    /// pairing, and pipes the answer back to the phone as the same SSE chunks
    /// `/agents/{id}/run` emits. Owner-only — workspace membership is the
    /// user's, not an agent's.
    private func handleWorkspaceAgentRunEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reject(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 4, components[3] == "run",
            let workspaceId = String(components[1]).removingPercentEncoding, !workspaceId.isEmpty,
            let address = String(components[2]).removingPercentEncoding, !address.isEmpty
        else {
            reject(.badRequest, #"{"error":"invalid_workspace_agent"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(ChatCompletionRequest.self, from: data),
            !request.messages.isEmpty
        else {
            reject(.badRequest, #"{"error":"bad_request","message":"Expected {messages:[…]}"}"#)
            return
        }

        let ref = WorkspaceAgentRef(workspaceId: workspaceId, agentAddress: address)
        let messages = request.messages
        let parameters = GenerationParameters(
            temperature: request.temperature,
            maxTokens: request.resolvedMaxTokens ?? 4096,
            maxTokensExplicit: request.resolvedMaxTokens != nil,
            topPOverride: request.top_p,
            topKOverride: request.top_k,
            templateKwargs: request.chat_template_kwargs
        )
        let stopSequences = request.stop ?? []

        let loop = context.eventLoop
        let writer = SSEResponseWriter()
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let responseId = Self.shortId(prefix: "chatcmpl-", length: 12)
        let created = Int(Date().timeIntervalSince1970)

        runRequestTask(priority: .userInitiated) {
            let displayName = await MainActor.run { AgentTargetResolver.displayName(for: ref) }
            // The SSE writer emits a response head every time it is asked to,
            // so the failure path must know whether one already went out.
            var headersSent = false
            do {
                // Refuses up front on an offline host, a lapsed key or an
                // agent that is no longer shared, rather than failing midway.
                let prepared = try await WorkspaceAgentRunClient.shared.prepare(ref)
                let providerId = prepared.providerId
                let resolved: RemoteProviderService? = await MainActor.run {
                    RemoteProviderManager.shared.service(for: providerId)
                }
                guard let service = resolved else {
                    throw WorkspaceAgentRunError.connectFailed("no provider service")
                }
                let model = prepared.effectiveModel ?? request.model
                let stream = try await service.streamDeltas(
                    messages: messages,
                    parameters: parameters,
                    requestedModel: prepared.effectiveModel,
                    stopSequences: stopSequences
                )
                hop {
                    writerBound.value.writeHeaders(ctx.value, extraHeaders: cors)
                    writerBound.value.writeRole(
                        "assistant",
                        model: model,
                        responseId: responseId,
                        created: created,
                        context: ctx.value
                    )
                }
                headersSent = true
                for try await delta in stream {
                    hop {
                        writerBound.value.writeContent(
                            delta,
                            model: model,
                            responseId: responseId,
                            created: created,
                            context: ctx.value
                        )
                    }
                }
                hop {
                    writerBound.value.writeFinish(
                        model,
                        responseId: responseId,
                        created: created,
                        context: ctx.value
                    )
                    writerBound.value.writeEnd(ctx.value)
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: nil,
                        responseBody: "[stream]",
                        responseStatus: 200,
                        startTime: logStartTime
                    )
                }
            } catch {
                let message = await MainActor.run {
                    WorkspaceAgentRunClient.message(for: error, agentName: displayName)
                }
                let needsHeaders = !headersSent
                hop {
                    // A refusal before the first chunk still owes the client a
                    // response head; after it, the error chunk is all that is
                    // left to say.
                    if needsHeaders { writerBound.value.writeHeaders(ctx.value, extraHeaders: cors) }
                    writerBound.value.writeError(message, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: nil,
                        responseBody: message,
                        responseStatus: 200,
                        startTime: logStartTime
                    )
                }
            }
        }
    }

    private struct CreateAgentRequest: Decodable {
        let name: String
        let description: String?
        let system_prompt: String?
        let model: String?
    }

    /// POST /agents — create an agent from the phone
    /// (docs/MOBILE_PROTOCOL.md §17). Owner-only: a new agent is a new
    /// identity on this Mac. The reply is the agent in the `GET /agents/{id}`
    /// shape so the client can open a chat with it straight away.
    private func handleCreateAgentEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(
                head: head,
                context: context,
                path: "/agents",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: "/agents", startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: "/agents",
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(CreateAgentRequest.self, from: data) else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {name, description?, system_prompt?, model?}"}"#)
            return
        }
        let name = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            reply(.badRequest, #"{"error":"bad_request","message":"name must not be empty"}"#)
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let description = request.description?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let systemPrompt = request.system_prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let model = request.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        runRequestTask(priority: .userInitiated) {
            // Encoded, not interpolated: a name can hold any character, and a
            // control one left raw made a 201 the phone could not decode.
            let outcome: (status: HTTPResponseStatus, json: String) = await MainActor.run {
                do {
                    let agent = try AgentManager.shared.createFromPhone(
                        name: String(name.prefix(80)),
                        description: description,
                        systemPrompt: systemPrompt,
                        defaultModel: (model?.isEmpty ?? true) ? nil : model
                    )
                    return (.created, Self.jsonObjectString(["id": agent.id.uuidString, "name": agent.name]))
                } catch {
                    // Every agent needs a description the Orchestrator can route
                    // by (`AgentDescriptionPolicy`: one line, 160 characters at
                    // most); the policy's own message says which rule failed.
                    return (
                        .badRequest,
                        Self.jsonObjectString([
                            "error": "invalid_description", "message": error.localizedDescription,
                        ])
                    )
                }
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: outcome.status,
                    headers: headers,
                    body: outcome.json
                )
                self.logRequest(
                    method: "POST",
                    path: "/agents",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: outcome.json,
                    responseStatus: Int(outcome.status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// One pending redaction review of `GET /privacy/reviews`.
    private struct PrivacyReviewDTO: Encodable {
        let id: String
        let session_id: String
        let items: [Item]

        struct Item: Encodable {
            let id: String
            /// `person | email | phone | address | url | date | accountNumber | secret`
            let category: String
            /// The detected text, so the user can see exactly what would
            /// otherwise reach the provider.
            let original: String
            /// What replaces it when redacted, e.g. `[PERSON_1]`.
            let placeholder: String
        }
    }

    private struct PrivacyReviewsResponse: Encodable {
        let reviews: [PrivacyReviewDTO]
    }

    private struct PrivacyReviewDecisionRequest: Decodable {
        /// `redact` sends the request with the listed items replaced by their
        /// placeholders; `cancel` abandons the send.
        let decision: String
        /// Item ids to redact. Omitted means all of them.
        let redact: [String]?
    }

    /// GET /privacy/reviews — redaction reviews this Mac is holding a send on
    /// (docs/MOBILE_PROTOCOL.md §19.1). Owner-only: the payload is the PII
    /// itself, and it travels only inside the Secure Channel to the user's own
    /// phone.
    private func handleListPrivacyReviewsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(
                head: head,
                context: context,
                path: "/privacy/reviews",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let reviews: [PrivacyReviewDTO] = await MainActor.run {
                PrivacyReviewService.shared.remoteReviews.map { review in
                    PrivacyReviewDTO(
                        id: review.id.uuidString,
                        session_id: review.sessionId,
                        items: review.items.map {
                            PrivacyReviewDTO.Item(
                                id: $0.id.uuidString,
                                category: $0.category,
                                original: $0.original,
                                placeholder: $0.placeholder
                            )
                        }
                    )
                }
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(PrivacyReviewsResponse(reviews: reviews)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"reviews":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/privacy/reviews",
                    userAgent: userAgent,
                    // Never log the detections themselves.
                    requestBody: nil,
                    responseBody: "{\"reviews\":[\(reviews.count)]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// POST /privacy/reviews/{id} — answer one review (§19.2). Owner-only.
    private func handleAnswerPrivacyReviewEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 3, let reviewId = UUID(uuidString: String(components[2])) else {
            reply(.badRequest, #"{"error":"invalid_review_id"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(PrivacyReviewDecisionRequest.self, from: data),
            request.decision == "redact" || request.decision == "cancel"
        else {
            reply(
                .badRequest,
                #"{"error":"bad_request","message":"Expected {decision: redact | cancel, redact?: [id]}"}"#
            )
            return
        }
        let cancels = request.decision == "cancel"
        let redactIds = request.redact?.compactMap { UUID(uuidString: $0) }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let answered = await MainActor.run { () -> Bool in
                let service = PrivacyReviewService.shared
                if cancels { return service.cancelRemotely(id: reviewId) }
                // No list means "redact everything", the safe default and
                // what the Mac's sheet starts with.
                guard let redactIds else {
                    let all =
                        service.remoteReviews.first { $0.id == reviewId }?.items.map(\.id) ?? []
                    return service.resolveRemotely(id: reviewId, redactedIds: Set(all))
                }
                return service.resolveRemotely(id: reviewId, redactedIds: Set(redactIds))
            }
            let status: HTTPResponseStatus = answered ? .ok : .notFound
            let json = answered ? #"{"ok":true}"# : #"{"error":"review_not_pending"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: json
                )
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// GET /config/approvals — configuration plans a run from the paired
    /// phone is waiting on (docs/MOBILE_PROTOCOL.md §16.3). Owner-only:
    /// approving one reconfigures this Mac.
    private func handleListConfigApprovalsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(
                head: head,
                context: context,
                path: "/config/approvals",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let data = await MainActor.run { ConfigApprovalQueue.shared.pairedPhoneListJSON() }
            let json = String(decoding: data, as: UTF8.self)
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/config/approvals",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct ConfigApprovalDecisionRequest: Decodable {
        let decision: String
    }

    /// POST /config/approvals/{id} — `{"decision":"apply" | "cancel"}` (§16.3).
    /// Owner-only.
    private func handleAnswerConfigApprovalEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 3, let approvalId = UUID(uuidString: String(components[2])) else {
            reply(.badRequest, #"{"error":"invalid_approval_id"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(ConfigApprovalDecisionRequest.self, from: data),
            request.decision == "apply" || request.decision == "cancel"
        else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {decision: apply | cancel}"}"#)
            return
        }
        let apply = request.decision == "apply"

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let answered = await MainActor.run {
                ConfigApprovalQueue.shared.resolveFromPairedPhone(id: approvalId, apply: apply)
            }
            let status: HTTPResponseStatus = answered ? .ok : .notFound
            let json = answered ? #"{"ok":true}"# : #"{"error":"approval_not_pending"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// GET /workflows/pending-dialogs — workflow dialog nodes waiting on the
    /// user, so a relay client can answer them. Owner-only: answers feed
    /// workflows that act on this Mac. Unlike other reads this carries
    /// form content (titles, messages, prefilled values), so the secure
    /// channel is required for remote callers even though it is a GET.
    private func handleListWorkflowDialogsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let path = "/workflows/pending-dialogs"
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let data = await MainActor.run { DialogCoordinator.shared.remoteListJSON() }
            let json = String(decoding: data, as: UTF8.self)
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// GET /workflows — the owner's installed workflows (id, name, tool
    /// name, summary, input schema, whether setup blocks a run).
    /// GET /workflows/runs?workflow=&limit= — recent runs, newest first.
    /// Owner-only, and the secure channel for remote callers: both carry
    /// what the owner's workflows do and returned.
    private func handleOwnerWorkflowReadEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let workflowFilter = Self.queryParameter("workflow", in: head.uri)
        let limit = Self.queryParameter("limit", in: head.uri).flatMap(Int.init)
        runRequestTask(priority: .userInitiated) {
            let status: HTTPResponseStatus
            let json: String
            if path == "/workflows" {
                status = .ok
                json = await MainActor.run { WorkflowLocalAPI.listJSON() }
            } else {
                switch await WorkflowLocalAPI.runsJSON(workflow: workflowFilter, limit: limit) {
                case .success(let body):
                    status = .ok
                    json = body
                case .failure(.workflowNotFound):
                    status = .notFound
                    json = #"{"error":"workflow_not_found","message":"No installed workflow has that name or id."}"#
                }
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "GET", path: path, userAgent: userAgent, requestBody: nil, responseBody: json,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
    }

    /// The run id in `/workflows/runs/{id}/cancel`, or nil for any other path.
    static func workflowRunCancelID(_ path: String) -> UUID? {
        let components = path.split(separator: "/").map(String.init)
        guard components.count == 4, components[0] == "workflows", components[1] == "runs",
            components[3] == "cancel"
        else { return nil }
        return UUID(uuidString: components[2])
    }

    /// POST /workflows/runs/{id}/cancel — stops one of the owner's runs.
    /// 404 when there is no such run, 409 when it already finished.
    private func handleWorkflowRunCancelEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        guard let runID = Self.workflowRunCancelID(path) else { return }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome = await MainActor.run { WorkflowLocalAPI.cancel(runID: runID) }
            let status: HTTPResponseStatus
            let json: String
            switch outcome {
            case .cancelled:
                status = .ok
                json = #"{"ok":true}"#
            case .notFound:
                status = .notFound
                json = #"{"error":"run_not_found","message":"No workflow run has that id."}"#
            case .alreadyFinished(let runStatus):
                status = .conflict
                json = Self.jsonObjectString([
                    "error": .string("run_finished"),
                    "message": .string("The run already ended."),
                    "status": .string(runStatus.rawValue),
                ])
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "POST", path: path, userAgent: userAgent, requestBody: nil, responseBody: json,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
    }

    /// `/agents/{id}/workflows/{workflowId}/run` (POST),
    /// `/agents/{id}/workflows/runs/{ticket}` (GET) and
    /// `/agents/{id}/workflows/runs/{ticket}/cancel` (POST).
    struct HostedWorkflowRoute: Equatable {
        enum Action: Equatable {
            case run(workflowID: UUID)
            case status(ticket: UUID)
            case cancel(ticket: UUID)
        }

        let agent: String
        let action: Action

        var method: HTTPMethod {
            if case .status = action { return .GET }
            return .POST
        }

        init?(_ components: [String]) {
            guard components.count >= 5, components[0] == "agents", components[2] == "workflows" else { return nil }
            agent = components[1]
            if components.count == 5, components[4] == "run", let id = UUID(uuidString: components[3]) {
                action = .run(workflowID: id)
            } else if components.count == 5, components[3] == "runs", let ticket = UUID(uuidString: components[4]) {
                action = .status(ticket: ticket)
            } else if components.count == 6, components[3] == "runs", components[5] == "cancel",
                let ticket = UUID(uuidString: components[4])
            {
                action = .cancel(ticket: ticket)
            } else {
                return nil
            }
        }
    }

    static func isHostedWorkflowPath(_ path: String) -> Bool {
        HostedWorkflowRoute(path.split(separator: "/").map(String.init)) != nil
    }

    private struct HostedWorkflowRunRequest: Decodable {
        let input: JSONValue?
    }

    /// A teammate (or invite-link guest) runs one of the workflows a
    /// shared agent offers them (`HostedWorkflowHost`). Authenticated
    /// remote callers only, over the Secure Channel; the owner runs their
    /// workflows locally.
    private func handleHostedWorkflowEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let cors = stateRef.value.corsHeaders
        let requestBody: String? = stateRef.value.requestBodyBuffer.map { buffer in
            var copy = buffer
            return copy.readString(length: copy.readableBytes) ?? ""
        }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let method = head.method.rawValue
        let reply: (HTTPResponseStatus, String) -> Void = { status, body in
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: body)
                self.logRequest(
                    method: method, path: path, userAgent: userAgent, requestBody: requestBody, responseBody: body,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
        guard let route = HostedWorkflowRoute(path.split(separator: "/").map(String.init)),
            route.method == head.method
        else {
            reply(.badRequest, #"{"error":"invalid_path","message":"Expected /agents/{id}/workflows/{workflowId}/run"}"#)
            return
        }
        guard !callerOwnsThisMac(context) else {
            reply(
                .forbidden,
                #"{"error":"owner_runs_locally","message":"Run your own workflows from Workflows on this Mac."}"#)
            return
        }
        let agentId = UUID(uuidString: route.agent) ?? AgentIdentityRegistry.shared.agentId(forAddress: route.agent)
        guard let agentId else {
            reply(.badRequest, #"{"error":"invalid_agent_id","message":"Invalid agent UUID in path"}"#)
            return
        }
        if let rejection = agentScopeRejection(forAgentId: agentId) {
            reply(.forbidden, #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#)
            return
        }
        guard let nonce = inboundConnectionInfo()?.accessKeyId else {
            reply(.unauthorized, #"{"error":"unauthorized","message":"An access key is required."}"#)
            return
        }
        let audience = inboundConnectionInfo()?.audience
        runRequestTask(priority: .userInitiated) {
            guard let caller = await HostedWorkflowHost.caller(keyNonce: nonce, audience: audience) else {
                reply(
                    .forbidden,
                    #"{"error":"workspace_access","message":"Workspace access could not be verified."}"#)
                return
            }
            switch route.action {
            case .run(let workflowID):
                let body = requestBody.flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
                guard let decoded = try? JSONDecoder().decode(HostedWorkflowRunRequest.self, from: Data(body.utf8))
                else {
                    reply(.badRequest, #"{"error":"invalid_input","message":"Expected {\"input\": {...}}"}"#)
                    return
                }
                let input = decoded.input ?? .object([:])
                let began = await MainActor.run {
                    HostedWorkflowHost.begin(agentId: agentId, workflowID: workflowID, input: input, caller: caller)
                }
                switch began {
                case .failure(let refusal):
                    reply(HTTPResponseStatus(statusCode: refusal.status), refusal.json)
                case .success(let ticket):
                    let status = HostedWorkflowStatus(ticket: ticket, phase: .awaitingOwner)
                    reply(.accepted, Self.encodeHostedStatus(status))
                }
            case .status(let ticket):
                let status = await MainActor.run {
                    HostedWorkflowRuns.shared.status(ticket, agentId: agentId, callerKey: caller.key)
                }
                if let status {
                    reply(.ok, Self.encodeHostedStatus(status))
                } else {
                    reply(.notFound, #"{"error":"run_not_found","message":"No such run for you."}"#)
                }
            case .cancel(let ticket):
                let cancelled = await MainActor.run {
                    HostedWorkflowRuns.shared.cancel(ticket, agentId: agentId, callerKey: caller.key)
                }
                if cancelled {
                    reply(.ok, #"{"ok":true}"#)
                } else {
                    reply(.notFound, #"{"error":"run_not_found","message":"No such run for you."}"#)
                }
            }
        }
    }

    static func encodeHostedStatus(_ status: HostedWorkflowStatus) -> String {
        (try? JSONEncoder.osaurusCanonical().encode(status)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    /// The workflow id in `/workflows/{id}/run`, or nil for any other path.
    static func localWorkflowRunID(_ path: String) -> UUID? {
        let components = path.split(separator: "/").map(String.init)
        guard components.count == 3, components[0] == "workflows", components[2] == "run" else { return nil }
        return UUID(uuidString: components[1])
    }

    private struct LocalWorkflowRunRequest: Decodable {
        let input: JSONValue?
        let text: String?
    }

    /// POST /workflows/{id}/run — `{"input": {...}}` or `{"text": "..."}`
    /// starts one of the owner's workflows in the background and answers
    /// 202 `{"run_id": ...}`; 409 `needs_setup` while its setup is not
    /// done. Only the app's own intents and the approved `osaurus` CLI call
    /// it: physical loopback with the per-launch app session token or a CLI
    /// token, never a key, a relay or plain loopback.
    private func handleLocalWorkflowRunEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let cors = stateRef.value.corsHeaders
        let requestBody: String? = stateRef.value.requestBodyBuffer.map { buffer in
            var copy = buffer
            return copy.readString(length: copy.readableBytes) ?? ""
        }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let reply: (HTTPResponseStatus, String) -> Void = { status, body in
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: body)
                self.logRequest(
                    method: "POST", path: path, userAgent: userAgent, requestBody: requestBody, responseBody: body,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
        guard isPhysicalLoopbackConnection(context),
            LocalAPIKeyPolicy.isAppSessionToken(head.headers.first(name: LocalAPIKeyPolicy.appTokenHeaderName))
                || stateRef.value.cliAccessGranted
        else {
            reply(
                .forbidden,
                #"{"error":"app_only","message":"Only Osaurus's own Shortcuts actions and the approved osaurus command can start this."}"#
            )
            return
        }
        guard let workflowID = Self.localWorkflowRunID(path) else {
            reply(.badRequest, #"{"error":"invalid_path","message":"Expected /workflows/{id}/run"}"#)
            return
        }
        let body = requestBody.flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
        guard let request = try? JSONDecoder().decode(LocalWorkflowRunRequest.self, from: Data(body.utf8)) else {
            reply(.badRequest, #"{"error":"invalid_input","message":"Expected {\"input\": {...}} or {\"text\": \"...\"}"}"#)
            return
        }
        runRequestTask(priority: .userInitiated) {
            let started = await MainActor.run {
                WorkflowLocalStart.start(workflowID: workflowID, text: request.text, values: request.input)
            }
            switch started {
            case .success(let runID):
                reply(.accepted, Self.jsonObjectString(["ok": .bool(true), "run_id": .string(runID.uuidString)]))
            case .failure(let failure):
                reply(
                    HTTPResponseStatus(statusCode: failure.status),
                    Self.jsonObjectString(["error": .string(failure.code), "message": .string(failure.message)]))
            }
        }
    }

    private struct CLIAccessRequestBody: Decodable {
        let command: String?
    }

    /// How long the Allow / Don't Allow prompt stays up.
    static let cliAccessPromptTimeout: TimeInterval = 120

    /// POST /cli/access — the `osaurus` CLI asks the owner for a token
    /// (`{"command": "list"}`, shown on the prompt as a hint). The request is
    /// held open while the prompt is up: 200 `{"token"}` on Allow, 403
    /// `cli_access_denied` on Don't Allow, 408 when nobody answered, 409
    /// while another prompt is open, 429 during the cooldown after a denial.
    /// Physical loopback only and never from a browser page.
    private func handleCLIAccessEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let reply: (HTTPResponseStatus, String) -> Void = { status, body in
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: body)
                self.logRequest(
                    method: "POST", path: path, userAgent: userAgent, requestBody: nil, responseBody: body,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
        func refuse(_ status: HTTPResponseStatus, _ code: String, _ message: String) {
            reply(status, Self.jsonObjectString(["error": .string(code), "message": .string(message)]))
        }
        guard !stateRef.value.isSecureChannel, isPhysicalLoopbackConnection(context),
            head.headers.first(name: "Origin") == nil
        else {
            refuse(.forbidden, "cli_access_local_only", "Only the osaurus command-line tool on this Mac can ask for access.")
            return
        }
        if stateRef.value.cliAccessGranted {
            reply(.ok, Self.jsonObjectString(["ok": .bool(true), "already_approved": .bool(true)]))
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        let label = CLIAccessStore.sanitizedLabel(
            (try? JSONDecoder().decode(CLIAccessRequestBody.self, from: data))?.command ?? ""
        )
        let store = cliAccessStore
        switch store.beginPrompt() {
        case .promptAlreadyOpen:
            refuse(.conflict, "cli_access_prompt_open", "An approval prompt is already open in Osaurus.")
            return
        case .coolingDown(let retryAfter):
            refuse(
                .tooManyRequests, "cli_access_cooldown",
                "Access was just denied. Try again in \(Int(retryAfter)) seconds.")
            return
        case .open:
            break
        }
        let prompter = cliAccessPrompter
        let disconnected = SendableBool(false)
        runRequestTask(priority: .userInitiated) {
            let outcome = await withTaskCancellationHandler {
                await prompter.ask(label, Self.cliAccessPromptTimeout) { disconnected.value }
            } onCancel: {
                disconnected.value = true
            }
            store.endPrompt(denied: outcome == .denied)
            switch outcome {
            case .allowed:
                let token = store.mint(label: label)
                reply(.ok, Self.jsonObjectString(["ok": .bool(true), "token": .string(token)]))
            case .denied:
                refuse(.forbidden, "cli_access_denied", "Access was denied in Osaurus.")
            case .closed:
                refuse(.requestTimeout, "cli_access_timeout", "Nobody answered the approval prompt in Osaurus.")
            }
        }
    }

    static func jsonObjectString(_ object: [String: JSONValue]) -> String {
        (try? JSONEncoder.osaurusCanonical().encode(JSONValue.object(object))).map { String(decoding: $0, as: UTF8.self) }
            ?? "{}"
    }

    /// GET /workflows/runs/{runId} — the state of one workflow run in the
    /// shape a `run_workflow` tool call returns (status, output, error),
    /// plus the form it is waiting on. This is how a headless caller whose
    /// call returned `awaiting_user` collects the result once the form is
    /// answered. Owner-only and secure channel: it carries run output.
    private func handleWorkflowRunStatusEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "GET", path: path, userAgent: userAgent, requestBody: nil, responseBody: body,
                responseStatus: Int(status.code), startTime: startTime)
        }
        let components = path.split(separator: "/").map(String.init)
        guard components.count == 3, components[0] == "workflows", components[1] == "runs",
            let runID = UUID(uuidString: components[2])
        else {
            reply(.badRequest, #"{"error":"invalid_path","message":"Expected /workflows/runs/{runId}"}"#)
            return
        }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let data = await MainActor.run { DialogCoordinator.shared.remoteRunJSON(runID: runID) }
            let status: HTTPResponseStatus = data == nil ? .notFound : .ok
            let json = data.map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"run_not_found"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "GET", path: path, userAgent: userAgent, requestBody: nil, responseBody: json,
                    responseStatus: Int(status.code), startTime: startTime)
            }
        }
    }

    private struct WorkflowDialogAnswerRequest: Decodable {
        let values: [String: JSONValue]?
        let dismiss: Bool?
    }

    /// POST /workflows/runs/{runId}/dialogs/{nodeId} — `{"values": {...}}` to
    /// answer, `{"dismiss": true}` to dismiss. Owner-only.
    private func handleAnswerWorkflowDialogEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/").map(String.init)
        guard components.count == 5, components[0] == "workflows", components[1] == "runs",
            components[3] == "dialogs", let runID = UUID(uuidString: components[2]), !components[4].isEmpty
        else {
            reply(.badRequest, #"{"error":"invalid_path","message":"Expected /workflows/runs/{runId}/dialogs/{nodeId}"}"#)
            return
        }
        let nodeID = components[4].removingPercentEncoding ?? components[4]
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(WorkflowDialogAnswerRequest.self, from: data),
            request.values != nil || request.dismiss == true
        else {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {values: {...}} or {dismiss: true}"}"#)
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let result = await MainActor.run {
                DialogCoordinator.shared.answerFromRemote(
                    runID: runID, nodeID: nodeID, values: request.values, dismiss: request.dismiss == true)
            }
            let status: HTTPResponseStatus
            let json: String
            switch result {
            case .success:
                status = .ok
                json = #"{"ok":true}"#
            case .failure(.notFound):
                status = .notFound
                json = #"{"error":"dialog_not_pending"}"#
            case .failure(.notCurrent):
                status = .conflict
                json = #"{"error":"dialog_queued","message":"Another dialog from this workflow is waiting first."}"#
            case .failure(.invalid(let issues)):
                status = .unprocessableEntity
                json = JSONValue.object([
                    "error": .string("invalid_answer"),
                    "issues": .array(issues.map(JSONValue.string)),
                ]).compactJSONString
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// The 6-digit phone pairing routes. Closed (`pairingRetiredProvider`) once no
    /// iPhone is paired that way: an older iPhone app that still calls them is told
    /// to update and pair with Sync instead of getting a bare 404.
    static let retiredPhonePairingPaths: Set<String> = ["/pair/hello", "/pair/code", "/pair/confirm", "/pair/unpair"]
    static let retiredPhonePairingBody =
        #"{"error":"update_required","message":"Update Osaurus for iPhone, then scan the code on the Devices page of Osaurus on your Mac."}"#

    private func sendJSONBody(
        _ status: HTTPResponseStatus,
        _ body: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?,
        loggedBody: String? = nil
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: loggedBody ?? body,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    /// GET /conversations/{session_id}/events?after=N — messages the agent's
    /// owner posted into a caller's hosted conversation after sequence N
    /// (docs/MOBILE_PROTOCOL.md §21.4). Scoped to the caller's own access
    /// key; the owner has no mailbox and gets an empty list.
    private func handleConversationEventsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard let scope = detachedRunScope(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let components = path.split(separator: "/")
        guard components.count == 3, components[2] == "events", !components[1].isEmpty else {
            sendJSONBody(
                .notFound, #"{"error":"conversation_not_found"}"#, head: head, context: context, path: path,
                startTime: startTime, userAgent: userAgent)
            return
        }
        let sessionId = String(components[1]).removingPercentEncoding ?? String(components[1])
        let after = Self.queryItems(from: head.uri)["after"].flatMap { Int($0) } ?? 0
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            var callerKey: String?
            if let nonce = scope.keyNonce {
                let record = await WorkspaceAgentAccessHost.shared.workspaceKeyRecord(forKeyNonce: nonce)
                callerKey = record?.wallet ?? nonce
            }
            let (json, count): (String, Int) = await MainActor.run { [callerKey] in
                let collection =
                    callerKey.map {
                        ConversationMailbox.shared.collect(callerKey: $0, sessionId: sessionId, after: after)
                    } ?? ConversationMailbox.Collection(messages: [], reset: false, lastSeq: 0)
                let messages = collection.messages
                struct Payload: Encodable {
                    let messages: [ParticipantMessage.Wire]
                    let next: Int
                    /// The cursor was ahead of this Mac's log: start again
                    /// from `next`.
                    let reset: Bool?
                }
                let next = collection.reset ? collection.lastSeq : (messages.last?.seq ?? max(0, after))
                let payload = Payload(
                    messages: messages.map(\.wire), next: next, reset: collection.reset ? true : nil)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let json =
                    (try? encoder.encode(payload)).map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"messages":[],"next":0}"#
                return (json, messages.count)
            }
            hop {
                self.sendJSONBody(
                    .ok, json, head: head, context: ctx.value, path: path, startTime: startTime,
                    userAgent: userAgent, loggedBody: "{\"messages\":[\(count)]}")
            }
        }
    }

    /// GET /computer-use/prompts and GET /secrets/prompts — the confirm,
    /// cloud-vision consent and secret cards a run from the paired phone is
    /// waiting on (docs/MOBILE_PROTOCOL.md §16.4, §16.5). Owner-only.
    private func handleListPhonePromptsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let isSecrets = path == "/secrets/prompts"
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let data = await MainActor.run {
                isSecrets
                    ? RemoteSecretPromptQueue.shared.listJSON()
                    : ComputerUsePromptQueue.shared.pairedPhoneListJSON()
            }
            let json = String(decoding: data, as: UTF8.self)
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct PhonePromptAnswerRequest: Decodable {
        /// Computer use: `approve | deny | approve_rest`; cloud-vision consent:
        /// `allow_once | allow_always | deny`; secrets: `cancel` or absent.
        let decision: String?
        /// Secrets only: the value to store.
        let value: String?
    }

    /// POST /computer-use/prompts/{id} and POST /secrets/prompts/{id} (§16.4,
    /// §16.5). Owner-only. The request body is never logged: for a secret it
    /// is the secret.
    private func handleAnswerPhonePromptEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 3, let promptId = UUID(uuidString: String(components[2])) else {
            reply(.badRequest, #"{"error":"invalid_prompt_id"}"#)
            return
        }
        let isSecrets = components[0] == "secrets"
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(PhonePromptAnswerRequest.self, from: data) else {
            reply(.badRequest, #"{"error":"bad_request"}"#)
            return
        }
        // A secret is stored only when one is sent and the phone did not
        // cancel; anything else cancels the prompt.
        let secretValue: String? =
            request.decision == "cancel" ? nil : request.value.flatMap { $0.isEmpty ? nil : $0 }
        if !isSecrets && request.decision == nil {
            reply(.badRequest, #"{"error":"bad_request","message":"Expected {decision}"}"#)
            return
        }
        let decision = request.decision ?? ""

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome: ComputerUsePromptQueue.PairedPhoneAnswer = await MainActor.run {
                if isSecrets {
                    return RemoteSecretPromptQueue.shared.resolve(id: promptId, value: secretValue)
                        ? .answered : .notPending
                }
                return ComputerUsePromptQueue.shared.resolveFromPairedPhone(id: promptId, decision: decision)
            }
            // A decision that doesn't fit the card is the phone's mistake, not
            // a gone card: 400 keeps it from dropping a card still waiting.
            let status: HTTPResponseStatus
            let json: String
            switch outcome {
            case .answered:
                status = .ok
                json = #"{"ok":true}"#
            case .notPending:
                status = .notFound
                json = #"{"error":"prompt_not_pending"}"#
            case .invalidDecision:
                status = .badRequest
                json = #"{"error":"invalid_decision"}"#
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: status, headers: headers, body: json)
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// One pending approval card of `GET /approvals`.
    private struct ApprovalDTO: Encodable {
        let id: String
        let tool: String
        let description: String
        /// The call's arguments, as the Mac's own card shows them.
        let arguments: String
        /// `sandboxVM | nativeHost | remoteServer`, or null when the card is
        /// not about running a tool somewhere.
        let surface: String?
        /// Whether `allow_for_run` is one of the answers.
        let offers_run_lease: Bool
        /// True for the card on screen; the rest are queued behind it.
        let presented: Bool
        /// The terminal approval session whose run raised the card, on
        /// `GET /approvals?session=`; absent for the phone's cards.
        var session_id: String? = nil
    }

    private struct ApprovalsResponse: Encodable {
        let approvals: [ApprovalDTO]
    }

    private struct ApprovalDecisionRequest: Decodable {
        let decision: String
        /// Set by `osaurus agent run` to answer its own run's card.
        var session: String? = nil
    }

    /// Header `osaurus agent run` sends with its run when a terminal can
    /// answer tool approvals. Honored only with a valid CLI token.
    static let terminalApprovalSessionHeader = "X-Osaurus-CLI-Approval-Session"

    /// A well-formed terminal approval session id, or nil.
    static func terminalApprovalSession(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces), (8...64).contains(value.count),
            value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { return nil }
        return value
    }

    private func sendTerminalApprovalForbidden(head: HTTPRequestHead, context: ChannelHandlerContext, path: String, startTime: Date, userAgent: String?) {
        let body =
            #"{"error":"cli_only","message":"Only the approved osaurus command can answer its own run's approvals."}"#
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        sendResponse(context: context, version: head.version, status: .forbidden, headers: headers, body: body)
        logRequest(
            method: head.method.rawValue, path: path, userAgent: userAgent, requestBody: nil, responseBody: body,
            responseStatus: 403, startTime: startTime)
    }

    /// GET /approvals — the cards this Mac is waiting on
    /// (docs/MOBILE_PROTOCOL.md §16.1). Owner-only: answering a card is
    /// consent to run something on this Mac.
    private func handleListApprovalsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(
                head: head,
                context: context,
                path: "/approvals",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        // `?session=` is a terminal asking for its own run's cards.
        let rawSession = Self.queryParameter("session", in: head.uri)
        let session = Self.terminalApprovalSession(rawSession)
        if rawSession != nil {
            guard stateRef.value.cliAccessGranted, session != nil else {
                sendTerminalApprovalForbidden(
                    head: head, context: context, path: "/approvals", startTime: startTime, userAgent: userAgent)
                return
            }
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let approvals: [ApprovalDTO] = await MainActor.run {
                let prompts =
                    session.map { ToolPermissionPromptService.terminalPrompts(session: $0) }
                    ?? ToolPermissionPromptService.remotePrompts
                return prompts.map { prompt in
                    ApprovalDTO(
                        id: prompt.id.uuidString,
                        tool: prompt.toolName,
                        description: prompt.description,
                        arguments: prompt.argumentsJSON,
                        surface: prompt.surface,
                        offers_run_lease: prompt.offersRunLease,
                        presented: prompt.isPresented,
                        session_id: session
                    )
                }
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(ApprovalsResponse(approvals: approvals)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"approvals":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/approvals",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"approvals\":[\(approvals.count)]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// POST /approvals/{id} — answer one card (§16.2). Owner-only.
    private func handleAnswerApprovalEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        func reply(_ status: HTTPResponseStatus, _ body: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        let components = path.split(separator: "/")
        guard components.count == 2, let promptId = UUID(uuidString: String(components[1])) else {
            reply(.badRequest, #"{"error":"invalid_approval_id"}"#)
            return
        }
        var data = Data()
        if var body = stateRef.value.requestBodyBuffer {
            data = Data(body.readBytes(length: body.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(ApprovalDecisionRequest.self, from: data),
            let outcome = Self.promptResolution(for: request.decision)
        else {
            reply(
                .badRequest,
                #"{"error":"bad_request","message":"Expected {decision: deny | allow_once | allow_for_run | always_allow}"}"#
            )
            return
        }

        var terminalSession: String?
        if let raw = request.session {
            guard stateRef.value.cliAccessGranted, let session = Self.terminalApprovalSession(raw) else {
                sendTerminalApprovalForbidden(
                    head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
                return
            }
            terminalSession = session
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) { [terminalSession] in
            let answered = await MainActor.run {
                if let terminalSession {
                    return ToolPermissionPromptService.resolveFromTerminal(
                        id: promptId, session: terminalSession, outcome: outcome)
                }
                return ToolPermissionPromptService.resolveRemotely(id: promptId, outcome: outcome)
            }
            // A card that is gone was already answered on the Mac, or its run
            // ended — say so rather than pretending the decision landed.
            let status: HTTPResponseStatus = answered ? .ok : .notFound
            let json = answered ? #"{"ok":true}"# : #"{"error":"approval_not_pending"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: json
                )
                self.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: Int(status.code),
                    startTime: startTime
                )
            }
        }
    }

    /// The §16.2 decision vocabulary. Nil for anything else.
    static func promptResolution(
        for decision: String
    ) -> ToolPermissionPromptService.PromptResolution? {
        switch decision {
        case "deny": return .denied
        case "allow_once": return .allowOnce
        case "allow_for_run": return .allowForRun
        case "always_allow": return .alwaysAllow
        default: return nil
        }
    }

    /// One shared agent of `GET /workspaces/agents`.
    struct WorkspaceAgentDTO: Encodable {
        /// Lowercased agent address — the id everything workspace-side uses.
        let address: String
        let name: String
        let description: String?
        /// The teammate sharing it, in the Mac's friendly form.
        let owner: String?
        /// `online | offline | unknown` — never render `unknown` as offline,
        /// it means the relay could not be reached.
        let presence: String
        let last_seen: String?
        /// True when this Mac hosts the agent: run it locally instead.
        let hosted_here: Bool
    }

    private struct WorkspaceRosterDTO: Encodable {
        let id: String
        let name: String
        let agents: [WorkspaceAgentDTO]
    }

    private struct WorkspaceRostersResponse: Encodable {
        let workspaces: [WorkspaceRosterDTO]
    }

    /// GET /workspaces/agents — the teammates' agents shared into the
    /// workspaces this Mac has joined (docs/MOBILE_PROTOCOL.md §15).
    /// Owner-only: workspace membership is the user's, not an agent's.
    private func handleWorkspaceAgentsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(
                head: head,
                context: context,
                path: "/workspaces/agents",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let workspaces: [WorkspaceRosterDTO] = await MainActor.run {
                let store = WorkspaceRosterStore.shared
                return store.rosters.map { roster in
                    WorkspaceRosterDTO(
                        id: roster.workspace.id,
                        name: roster.workspace.name,
                        agents: roster.agents.map { agent in
                            let presence: String
                            switch WorkspaceRosterStore.presence(for: agent) {
                            case .online: presence = "online"
                            case .offline: presence = "offline"
                            case .unknown: presence = "unknown"
                            }
                            return WorkspaceAgentDTO(
                                address: agent.agentAddress.lowercased(),
                                name: agent.displayName ?? String(agent.agentAddress.prefix(10)),
                                description: agent.description,
                                owner: agent.owner?.friendlyName,
                                presence: presence,
                                last_seen: agent.lastSeen,
                                hosted_here: store.isHostedHere(address: agent.agentAddress)
                            )
                        }
                    )
                }
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(WorkspaceRostersResponse(workspaces: workspaces)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"workspaces":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/workspaces/agents",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"workspaces\":[\(workspaces.count)]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    private struct ProjectDTO: Encodable {
        let id: String
        let name: String
    }

    private struct ProjectsResponse: Encodable {
        let projects: [ProjectDTO]
        /// Installed plugins, for the history's plugin filter.
        let plugins: [ProjectDTO]
        /// Joined router workspaces, for the history's workspace filter.
        let workspaces: [ProjectDTO]
    }

    /// GET /projects — the user's chat projects, for the history filter
    /// (docs/MOBILE_PROTOCOL.md §14.6). Owner-only.
    private func handleListProjectsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: "/projects", startTime: startTime, userAgent: userAgent)
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let filters = await MainActor.run { SyncManageFeed.historyFilters() }
            func dto(_ filter: SyncDeviceFeedContract.HistoryFilter) -> ProjectDTO {
                ProjectDTO(id: filter.id, name: filter.name)
            }
            let projects = filters.projects.map(dto)
            let plugins = filters.plugins.map(dto)
            let workspaces = filters.workspaces.map(dto)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(ProjectsResponse(projects: projects, plugins: plugins, workspaces: workspaces)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"projects":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/projects",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    // MARK: - Chat sessions (Osaurus Connect)

    /// One row of `GET /sessions`: everything the phone's history list needs
    /// without loading turns.
    struct SessionSummaryDTO: Encodable {
        let id: String
        let title: String
        let created_at: String
        let updated_at: String
        let agent_id: String?
        let selected_model: String?
        let source: String
        let archived: Bool
        let pinned: Bool
        /// `mac` for the user's own chats, `ios` for ones this phone started,
        /// otherwise the source (api, channel, …) — drives the row icon.
        let origin: String
        /// `vision | voice | code | search` badges the Mac shows.
        let capabilities: [String]
        /// Project this chat belongs to, when any.
        let project_id: String?
        /// Plugin that started this chat (`source == "plugin"`).
        let plugin_id: String?
        /// Router workspace this chat was served for, when any.
        let workspace_id: String?
    }

    private struct SessionsResponse: Encodable {
        let sessions: [SessionSummaryDTO]
    }

    /// One turn of `GET /sessions/{id}`, shaped like the Mac's own chat
    /// blocks so a client renders it identically.
    struct SessionTurnDTO: Encodable {
        struct ToolCallDTO: Encodable {
            let call_id: String
            let name: String
            let arguments: String?
            let result: String?
            let duration_ms: Int?
        }
        let id: String
        let role: String
        let content: String
        let thinking: String?
        let thinking_duration_ms: Int?
        /// A document attached to a user turn: what the model was given,
        /// so a client can show and open it.
        struct AttachmentDTO: Encodable {
            let filename: String
            let file_size: Int
            let content: String
        }
        /// An image attached to a turn. Listed, not inlined: a few camera
        /// photos would make the whole chat megabytes to open. The bytes are
        /// at `GET /sessions/{id}/turns/{turn id}/images/{index}`.
        struct ImageDTO: Encodable {
            let index: Int
            let byte_count: Int
        }
        let tool_calls: [ToolCallDTO]?
        let attachment_count: Int
        let attachments: [AttachmentDTO]?
        let images: [ImageDTO]?
        let created_at: String?
        let completed_at: String?
        /// The footer's "Worked for" span, to the millisecond: the keypress
        /// that opened the run (a run's first assistant turn only) and the
        /// moment the run ended (`completedAt ?? lastOutputAt`).
        let requested_at: String?
        let ended_at: String?
        let token_count: Int?
    }

    struct SessionDetailDTO: Encodable {
        let id: String
        let title: String
        let created_at: String
        let updated_at: String
        let agent_id: String?
        let selected_model: String?
        let source: String
        let archived: Bool
        let pinned: Bool
        let turns: [SessionTurnDTO]
    }

    private struct SessionPatchRequest: Decodable {
        let title: String?
        let archived: Bool?
        let pinned: Bool?
    }

    private struct SessionTruncateRequest: Decodable {
        let from_turn_id: String
    }

    /// Formatting-only use of a shared formatter: `ISO8601DateFormatter` is
    /// documented as thread-safe for formatting, and this one is never
    /// reconfigured after creation.
    nonisolated(unsafe) private static let sessionDateFormatter = ISO8601DateFormatter()
    nonisolated(unsafe) private static let sessionPreciseDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// GET /sessions[?agent_id=&limit=&archived=] — the Mac's chat history
    /// (docs/MOBILE_PROTOCOL.md §14). Owner-only: these are the user's chats.
    private func handleListSessionsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: "/sessions", startTime: startTime, userAgent: userAgent)
            return
        }
        let query = Self.queryItems(from: head.uri)
        let agentFilter = query["agent_id"].flatMap { UUID(uuidString: $0) }
        // Archived only, a lens as on the Mac (§14.1); without it, none.
        let archivedOnly = query["archived"] == "true"
        let pinnedOnly = query["pinned"] == "true"
        // `mac`, `ios`, or a SessionSource raw value (http, channel, …).
        let originFilter = query["origin"].flatMap { $0.isEmpty ? nil : $0 }
        let projectFilter = query["project_id"].flatMap { UUID(uuidString: $0) }
        let pluginFilter = query["plugin_id"].flatMap { $0.isEmpty ? nil : $0 }
        let workspaceFilter = query["workspace_id"].flatMap { $0.isEmpty ? nil : $0 }
        let search = (query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Multi-select AND, as on the Mac: a chat must have every capability asked for.
        let requiredCapabilities: Set<SessionCapability> = Set(
            (query["capabilities"] ?? "")
                .split(separator: ",")
                .compactMap { SessionCapability(rawValue: String($0)) }
        )
        let limit = query["limit"].flatMap(Int.init).map { max(1, min($0, 500)) } ?? 200

        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let sessions = await ChatSessionStore.loadAllAsync()
            // Like the Mac's history search: title match, or the message
            // bodies contain the query (a DB scan off the main actor).
            let contentMatches: Set<UUID> =
                search.isEmpty ? [] : await ChatSessionStore.sessionIds(withContentContaining: search)
            let phoneSessions: Set<UUID> = await MainActor.run {
                Set(sessions.filter { RemoteSessionContinuation.isFromPairedPhone($0) }.map(\.id))
            }
            // One predicate rather than a chain of `.filter`s: the chain grew
            // long enough that the type checker gave up on it.
            func matches(_ session: ChatSessionData) -> Bool {
                if session.archived != archivedOnly { return false }
                if pinnedOnly && !session.pinned { return false }
                if let agentFilter, session.agentId != agentFilter { return false }
                if let originFilter {
                    let origin: String =
                        phoneSessions.contains(session.id)
                        ? "ios" : (session.source == .chat ? "mac" : session.runtimeSource.rawValue)
                    if origin != originFilter { return false }
                }
                if !requiredCapabilities.isSubset(of: session.capabilities) { return false }
                if let projectFilter, session.projectId != projectFilter { return false }
                if let pluginFilter {
                    if session.source != .plugin || session.sourcePluginId != pluginFilter { return false }
                }
                if let workspaceFilter, session.workspace?.workspaceId != workspaceFilter { return false }
                if !search.isEmpty {
                    if !session.title.lowercased().contains(search)
                        && !contentMatches.contains(session.id)
                    {
                        return false
                    }
                }
                return true
            }
            let rows: [SessionSummaryDTO] =
                sessions
                .lazy
                .filter(matches)
                .prefix(limit)
                .map { Self.summary(for: $0, fromPhone: phoneSessions.contains($0.id)) }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(SessionsResponse(sessions: rows)))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"sessions":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: "/sessions",
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"sessions\":[\(rows.count) rows]}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// POST /sessions/{id}/truncate: drops a turn and everything after it,
    /// so a paired phone can retry a reply in a Mac chat
    /// (docs/MOBILE_PROTOCOL.md §14.8).
    private func handleSessionTruncateEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        guard components.count == 3, let sessionId = UUID(uuidString: String(components[1])) else {
            sendTruncateResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"invalid_session_id"}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }
        var body = Data()
        if var buffer = stateRef.value.requestBodyBuffer {
            body = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
        }
        guard let request = try? JSONDecoder().decode(SessionTruncateRequest.self, from: body),
            let turnId = UUID(uuidString: request.from_turn_id)
        else {
            sendTruncateResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"bad_request","message":"Expected {from_turn_id}"}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let outcome = await MainActor.run {
                RemoteSessionContinuation.truncate(sessionId, fromTurnId: turnId)
            }
            let status: HTTPResponseStatus
            let json: String
            switch outcome {
            case .removed(let count):
                status = .ok
                json = #"{"ok":true,"removed":\#(count)}"#
            case .sessionNotFound:
                status = .notFound
                json = #"{"error":"session_not_found"}"#
            case .turnNotFound:
                status = .notFound
                json = #"{"error":"turn_not_found"}"#
            case .busy:
                status = .conflict
                json = #"{"error":"session_busy"}"#
            }
            hop {
                self.sendTruncateResponse(
                    context: ctx.value,
                    head: head,
                    cors: cors,
                    status: status,
                    json: json,
                    path: path,
                    userAgent: userAgent,
                    startTime: startTime
                )
            }
        }
    }

    /// GET /sessions/{id}/context?agent_id=…&model=… — the composer's context
    /// ring for a phone chat (MOBILE_PROTOCOL §14.13). A session the Mac has
    /// no history for yet is priced as empty: the prompt, tools and memory.
    private func handleSessionContextEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        let query = Self.queryItems(from: head.uri)
        guard components.count == 3, let sessionId = UUID(uuidString: String(components[1])),
            let agentId = query["agent_id"].flatMap({ UUID(uuidString: $0) })
        else {
            sendSessionContextResponse(
                context: context,
                head: head,
                cors: cors,
                status: .badRequest,
                json: #"{"error":"bad_request","message":"Expected /sessions/{id}/context?agent_id="}"#,
                path: path,
                userAgent: userAgent,
                startTime: startTime
            )
            return
        }
        let model = query["model"].flatMap { $0.isEmpty ? nil : $0 }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let usage = await PhoneContextUsage.compute(sessionId: sessionId, agentId: agentId, model: model)
            let json =
                (try? JSONEncoder().encode(usage)).map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"error":"encoding_failed"}"#
            hop {
                self.sendSessionContextResponse(
                    context: ctx.value,
                    head: head,
                    cors: cors,
                    status: .ok,
                    json: json,
                    path: path,
                    userAgent: userAgent,
                    startTime: startTime
                )
            }
        }
    }

    private func sendSessionContextResponse(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        cors: [(String, String)],
        status: HTTPResponseStatus,
        json: String,
        path: String,
        userAgent: String?,
        startTime: Date
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: cors)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: json)
        logRequest(
            method: "GET",
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: json,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    private func sendTruncateResponse(
        context: ChannelHandlerContext,
        head: HTTPRequestHead,
        cors: [(String, String)],
        status: HTTPResponseStatus,
        json: String,
        path: String,
        userAgent: String?,
        startTime: Date
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: cors)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: json)
        logRequest(
            method: "POST",
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: json,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    /// GET, PATCH and DELETE /sessions/{id}.
    private func handleSessionEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        guard components.count == 2, let sessionId = UUID(uuidString: String(components[1])) else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: #"{"error":"invalid_session_id"}"#
            )
            return
        }

        if head.method == .DELETE {
            let loop = context.eventLoop
            let ctx = NIOLoopBound(context, eventLoop: loop)
            let hop = Self.makeHop(channel: context.channel, loop: loop)
            runRequestTask(priority: .userInitiated) {
                let deleted = await MainActor.run { RemoteSessionContinuation.delete(sessionId) }
                let status: HTTPResponseStatus = deleted ? .ok : .notFound
                let json = deleted ? #"{"ok":true}"# : #"{"error":"session_not_found"}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: json
                    )
                    self.logRequest(
                        method: "DELETE",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: json,
                        responseStatus: Int(status.code),
                        startTime: startTime
                    )
                }
            }
            return
        }

        var body = Data()
        if var buffer = stateRef.value.requestBodyBuffer {
            body = Data(buffer.readBytes(length: buffer.readableBytes) ?? [])
        }
        let isPatch = head.method == .PATCH
        let patch = isPatch ? try? JSONDecoder().decode(SessionPatchRequest.self, from: body) : nil
        if isPatch, patch == nil {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: #"{"error":"bad_request","message":"Expected {title?, archived?, pinned?}"}"#
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            if let patch {
                // Any chat `GET /sessions` lists, including one not in the
                // sidebar's in-memory list yet.
                let inMemory = await MainActor.run { ChatSessionsManager.shared.session(for: sessionId) != nil }
                let exists: Bool
                if inMemory {
                    exists = true
                } else {
                    exists = await ChatSessionStore.loadAsync(id: sessionId) != nil
                }
                // Through the manager, as the sidebar does: targeted column
                // updates (a full save of the metadata-only copy would wipe the
                // transcript), plus the in-memory list and any live instance.
                // Then every window's open copy, which the sidebar callbacks
                // would otherwise sync — else its next save puts the old values back.
                let applied: Bool = await MainActor.run {
                    guard exists else { return false }
                    let manager = ChatSessionsManager.shared
                    // Parenthesised so `map` runs on the optional, not on the
                    // string's characters.
                    let title = (patch.title?.trimmingCharacters(in: .whitespacesAndNewlines))
                        .map { String($0.prefix(200)) }
                    if let title, !title.isEmpty {
                        manager.rename(id: sessionId, title: title)
                    }
                    if let archived = patch.archived {
                        manager.setArchived(id: sessionId, archived: archived)
                    }
                    if let pinned = patch.pinned {
                        manager.setPinned(id: sessionId, pinned: pinned)
                    }
                    ChatWindowManager.shared.syncOpenSessions(id: sessionId) { session in
                        if let title, !title.isEmpty { session.title = title }
                        if let archived = patch.archived { session.archived = archived }
                        if let pinned = patch.pinned { session.pinned = pinned }
                    }
                    return true
                }
                let status: HTTPResponseStatus = applied ? .ok : .notFound
                let json = applied ? #"{"ok":true}"# : #"{"error":"session_not_found"}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: json
                    )
                    self.logRequest(
                        method: "PATCH",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: json,
                        responseStatus: Int(status.code),
                        startTime: startTime
                    )
                }
                return
            }

            guard let session = await ChatSessionStore.loadAsync(id: sessionId) else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: #"{"error":"session_not_found"}"#
                    )
                }
                return
            }
            let detail = Self.detail(for: session)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(detail))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"encoding_failed"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "{\"turns\":\(detail.turns.count)}",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    // MARK: Session DTO mapping

    static func summary(for session: ChatSessionData, fromPhone: Bool = false) -> SessionSummaryDTO {
        SessionSummaryDTO(
            id: session.id.uuidString,
            title: session.title,
            created_at: sessionDateFormatter.string(from: session.createdAt),
            updated_at: sessionDateFormatter.string(from: session.updatedAt),
            agent_id: session.agentId?.uuidString,
            selected_model: session.selectedModel,
            source: session.source.rawValue,
            archived: session.archived,
            pinned: session.pinned,
            origin: fromPhone ? "ios" : (session.source == .chat ? "mac" : session.runtimeSource.rawValue),
            capabilities: session.capabilities.map(\.rawValue).sorted(),
            project_id: session.projectId?.uuidString,
            plugin_id: session.source == .plugin ? session.sourcePluginId : nil,
            workspace_id: session.workspace.map(\.workspaceId).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    static func detail(for session: ChatSessionData) -> SessionDetailDTO {
        SessionDetailDTO(
            id: session.id.uuidString,
            title: session.title,
            created_at: sessionDateFormatter.string(from: session.createdAt),
            updated_at: sessionDateFormatter.string(from: session.updatedAt),
            agent_id: session.agentId?.uuidString,
            selected_model: session.selectedModel,
            source: session.source.rawValue,
            archived: session.archived,
            pinned: session.pinned,
            turns: session.turns.compactMap(Self.turn(for:))
        )
    }

    /// Maps one stored turn. Tool-result turns are folded into the assistant
    /// turn that called them, so a client sees the Mac's block layout.
    static func turn(for turn: ChatTurnData) -> SessionTurnDTO? {
        guard turn.role != .tool else { return nil }
        let calls: [SessionTurnDTO.ToolCallDTO]? = turn.toolCalls?.map { call in
            SessionTurnDTO.ToolCallDTO(
                call_id: call.id,
                name: call.function.name,
                arguments: call.function.arguments,
                result: turn.toolResults[call.id],
                duration_ms: turn.toolCallDurations[call.id].map { Int(($0 * 1000).rounded()) }
            )
        }
        // Documents travel with their text (spilled ones are read back from
        // the blob store); a phone away from the Mac can then open them.
        let documents: [SessionTurnDTO.AttachmentDTO] = turn.attachments.compactMap { attachment in
            guard attachment.isDocument, let filename = attachment.filename,
                let content = attachment.loadDocumentContent()
            else { return nil }
            let size: Int
            switch attachment.kind {
            case .document(_, _, let fileSize), .documentRef(_, _, let fileSize): size = fileSize
            default: size = content.utf8.count
            }
            return SessionTurnDTO.AttachmentDTO(filename: filename, file_size: size, content: content)
        }
        // Images by position among the turn's images (attachments, then
        // generated ones), the index the image endpoint takes.
        let images = SessionTurnImages.entries(for: turn).enumerated().map { index, image in
            SessionTurnDTO.ImageDTO(index: index, byte_count: image.byteCount)
        }
        return SessionTurnDTO(
            id: turn.id.uuidString,
            role: turn.role.rawValue,
            content: turn.content,
            thinking: turn.thinking.isEmpty ? nil : turn.thinking,
            thinking_duration_ms: turn.thinkingDuration.map { Int(($0 * 1000).rounded()) },
            tool_calls: (calls?.isEmpty ?? true) ? nil : calls,
            attachment_count: turn.attachments.count,
            attachments: documents.isEmpty ? nil : documents,
            images: images.isEmpty ? nil : images,
            created_at: turn.createdAt.map(sessionDateFormatter.string(from:)),
            completed_at: turn.completedAt.map(sessionDateFormatter.string(from:)),
            requested_at: turn.requestedAt.map(sessionPreciseDateFormatter.string(from:)),
            ended_at: (turn.completedAt ?? turn.lastOutputAt).map(sessionPreciseDateFormatter.string(from:)),
            token_count: turn.generationTokenCount
        )
    }

    /// GET /sessions/{id}/turns/{turn id}/images/{index} — one image a turn
    /// carries, as listed in `GET /sessions/{id}` (`images[].index`).
    /// Owner-only, like the chat it belongs to. Spilled images are read back
    /// from the blob store.
    private func handleSessionImageEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/")
        guard components.count == 6, components[0] == "sessions", components[2] == "turns",
            components[4] == "images",
            let sessionId = UUID(uuidString: String(components[1])),
            let turnId = UUID(uuidString: String(components[3])),
            let index = Int(components[5]), index >= 0
        else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: cors)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: #"{"error":"invalid_image_path"}"#
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let images = await ChatSessionStore.loadAsync(id: sessionId)?
                .turns.first { $0.id == turnId }
                .map(SessionTurnImages.entries(for:))
            guard let images, images.indices.contains(index), let data = images[index].load() else {
                hop {
                    let body = #"{"error":"image_not_found"}"#
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: body
                    )
                    self.logRequest(
                        method: "GET",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: body,
                        responseStatus: 404,
                        startTime: startTime
                    )
                }
                return
            }
            let contentType = Self.imageContentType(forData: data)
            hop {
                let context = ctx.value
                var head2 = HTTPResponseHead(version: head.version, status: .ok)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: contentType)
                headers.add(name: "Content-Length", value: String(data.count))
                headers.add(name: "Cache-Control", value: "no-store")
                for (name, value) in cors { headers.add(name: name, value: value) }
                head2.headers = headers
                var buffer = context.channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                context.write(NIOAny(HTTPServerResponsePart.head(head2)), promise: nil)
                context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?)), promise: nil)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "<\(data.count) bytes \(contentType)>",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// GET /artifacts/{context id}/{filename} — a file an agent shared
    /// (`share_artifact`, the `image` tool), as its tool result names it
    /// (`context_id`, `filename`). Owner-only, and over the Secure Channel
    /// only even though it is a read: a shared file can be anything the
    /// agent saw. Nothing outside `~/.osaurus/artifacts/` is ever served
    /// (docs/MOBILE_PROTOCOL.md §14.12).
    /// The largest file `GET /artifacts/…` sends (§14.12).
    static let maxArtifactFileBytes = 100 * 1024 * 1024

    private func handleArtifactFileEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }
        let cors = stateRef.value.corsHeaders
        let components = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let file =
                components.count == 3 && components[0] == "artifacts"
                ? SessionTurnImages.artifactFile(contextId: components[1], filename: components[2]) : nil
            // Any file can be shared now, and the body goes out whole (the
            // phone reads it whole too): past the cap it is refused rather
            // than held in memory twice over.
            let size = file.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize } ?? 0
            if size > Self.maxArtifactFileBytes {
                hop {
                    let body = #"{"error":"artifact_too_large"}"#
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .payloadTooLarge,
                        headers: headers,
                        body: body
                    )
                    self.logRequest(
                        method: "GET",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: body,
                        responseStatus: 413,
                        startTime: startTime
                    )
                }
                return
            }
            guard let file, let data = try? Data(contentsOf: file, options: .mappedIfSafe) else {
                hop {
                    let body = #"{"error":"artifact_not_found"}"#
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: body
                    )
                    self.logRequest(
                        method: "GET",
                        path: path,
                        userAgent: userAgent,
                        requestBody: nil,
                        responseBody: body,
                        responseStatus: 404,
                        startTime: startTime
                    )
                }
                return
            }
            let contentType = SharedArtifact.mimeType(from: file.lastPathComponent)
            hop {
                let context = ctx.value
                var head2 = HTTPResponseHead(version: head.version, status: .ok)
                var headers = HTTPHeaders()
                headers.add(name: "Content-Type", value: contentType)
                headers.add(name: "Content-Length", value: String(data.count))
                headers.add(name: "Cache-Control", value: "no-store")
                for (name, value) in cors { headers.add(name: name, value: value) }
                head2.headers = headers
                var buffer = context.channel.allocator.buffer(capacity: data.count)
                buffer.writeBytes(data)
                context.write(NIOAny(HTTPServerResponsePart.head(head2)), promise: nil)
                context.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                context.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?)), promise: nil)
                self.logRequest(
                    method: "GET",
                    path: path,
                    userAgent: userAgent,
                    requestBody: nil,
                    responseBody: "<\(data.count) bytes \(contentType)>",
                    responseStatus: 200,
                    startTime: startTime
                )
            }
        }
    }

    /// The image type from its first bytes: attachments carry no filename.
    static func imageContentType(forData data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if bytes.count >= 12, bytes[0 ..< 4] == [0x52, 0x49, 0x46, 0x46], bytes[8 ..< 12] == [0x57, 0x45, 0x42, 0x50] {
            return "image/webp"
        }
        if bytes.count >= 12, bytes[4 ..< 8] == [0x66, 0x74, 0x79, 0x70] { return "image/heic" }
        return "application/octet-stream"
    }

    /// Parses `?a=b&c=d` from a request URI.
    static func queryItems(from uri: String) -> [String: String] {
        guard let range = uri.firstIndex(of: "?") else { return [:] }
        var result: [String: String] = [:]
        for pair in uri[uri.index(after: range)...].split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard let name = parts.first else { continue }
            let value = parts.count > 1 ? String(parts[1]) : ""
            result[String(name)] = value.removingPercentEncoding ?? value
        }
        return result
    }

    // MARK: - Secure Channel (E2E encryption)

    /// POST /secure/session — Secure Channel handshake. Unauthenticated by
    /// design (it grants nothing: requests still need a valid Bearer inside
    /// the encrypted envelope) but rate-limited like the pairing endpoints.
    /// Signs the transcript with the target agent's key so the client can
    /// verify it is talking to the agent address it pinned at pairing.
    /// Handshakes get their own budget: a phone opens one per agent and route
    /// and again every hour, which must neither lock out its own pairing nor
    /// be locked out by someone spamming pairing codes.
    static let secureSessionRateLimiter = PairingRateLimiter(window: 60, maxPerWindow: 30, denialCooldown: 10)

    private func handleSecureSessionEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        guard Self.secureSessionRateLimiter.allow(ip: remoteIP(context)) else {
            sendPairingRateLimited(
                head: head,
                context: context,
                path: "/secure/session",
                method: "POST",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }

        let data: Data
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            data = Data(bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? [])
        } else {
            data = Data()
        }

        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        func reply(status: HTTPResponseStatus, body: String, code: Int) {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: body
                )
                logSelf.logRequest(
                    method: "POST",
                    path: "/secure/session",
                    userAgent: logUserAgent,
                    requestBody: nil,
                    responseBody: code == 200 ? "<server-hello>" : body,
                    responseStatus: code,
                    startTime: logStartTime
                )
            }
        }

        guard let hello = try? JSONDecoder().decode(SecureChannel.ClientHello.self, from: data) else {
            reply(status: .badRequest, body: #"{"error":"Invalid handshake request"}"#, code: 400)
            return
        }
        guard hello.v == SecureChannel.version else {
            reply(
                status: .badRequest,
                body: #"{"error":"Unsupported secure channel version"}"#,
                code: 400
            )
            return
        }

        runRequestTask(priority: .userInitiated) {
            // Resolve the agent the client expects to talk to. Any agent with
            // a derived identity can hold sessions; access control happens on
            // the inner request's Bearer, not here. The Mac's own connect
            // identity also answers, so a phone paired to a Mac with only the
            // built-in agent still has a channel (`MobileConnectIdentity`).
            let wanted = hello.agentAddress.lowercased()
            let agents = await MainActor.run { AgentManager.shared.agents }
            let agentKeyPath = agents.first(where: { $0.agentAddress?.lowercased() == wanted })?.agentKeyPath
            if agentKeyPath == nil {
                switch MobileConnectIdentity.matches(wanted) {
                case true?:
                    break
                case false?:
                    reply(status: .notFound, body: #"{"error":"Unknown agent address"}"#, code: 404)
                    return
                case nil:
                    // The Keychain can't be read now: worth a retry, and not
                    // the 404 that makes a phone drop its pin.
                    reply(
                        status: .serviceUnavailable,
                        body: #"{"error":"Secure channel identity unavailable, try again"}"#,
                        code: 503
                    )
                    return
                }
            }

            let result: (session: SecureChannelSession, serverHello: SecureChannel.ServerHello)
            do {
                result = try SecureChannel.establishServerSession(hello: hello) { transcript in
                    guard let agentKeyPath else {
                        let signature = try MobileConnectIdentity.withPrivateKey {
                            try signSecureChannelPayload(transcript, privateKey: $0)
                        }
                        guard let signature else { throw OsaurusIdentityError.keychainReadFailed }
                        return signature
                    }
                    let signContext = LAContext()
                    signContext.touchIDAuthenticationAllowableReuseDuration = 300
                    signContext.interactionNotAllowed = true
                    var masterKeyData = try MasterKey.getPrivateKey(context: signContext)
                    defer { masterKeyData.zeroOut() }
                    var childKey = AgentKey.derive(masterKey: masterKeyData, path: agentKeyPath)
                    defer { childKey.zeroOut() }
                    return try signSecureChannelPayload(transcript, privateKey: childKey)
                }
            } catch SecureChannelError.malformedHandshake {
                reply(status: .badRequest, body: #"{"error":"Malformed handshake"}"#, code: 400)
                return
            } catch {
                reply(
                    status: .internalServerError,
                    body: #"{"error":"Failed to establish secure session"}"#,
                    code: 500
                )
                return
            }

            SecureSessionStore.shared.register(result.session)

            let json =
                (try? JSONEncoder.osaurusCanonical().encode(result.serverHello)).map {
                    String(decoding: $0, as: UTF8.self)
                } ?? #"{"error":"Encoding failed"}"#
            reply(status: .ok, body: json, code: 200)
        }
    }

    /// Decrypt a `POST /secure/call` envelope and rewrite it into its inner
    /// request. Returns the rewritten head + normalized path, or `nil` after
    /// sending an error response. Runs synchronously on the event loop —
    /// session lookup and AEAD open are lock-guarded and cheap.
    private func decryptSecureCall(
        head: HTTPRequestHead,
        context: ChannelHandlerContext
    ) -> (head: HTTPRequestHead, path: String)? {
        let startTime = stateRef.value.requestStartTime
        let userAgent = head.headers.first(name: "User-Agent")

        func reject(status: HTTPResponseStatus, code: String, message: String) {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            let body = #"{"error":{"code":"\#(code)","message":"\#(message)","type":"secure_channel_error"}}"#
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            logRequest(
                method: "POST",
                path: "/secure/call",
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: Int(status.code),
                startTime: startTime
            )
        }

        guard let encryptor = responseEncryptor else {
            reject(
                status: .internalServerError,
                code: "secure_channel_unavailable",
                message: "Secure channel is not available on this server"
            )
            return nil
        }

        let data: Data
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            data = Data(bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? [])
        } else {
            data = Data()
        }

        guard let call = try? JSONDecoder().decode(SecureChannel.CallRequest.self, from: data) else {
            reject(status: .badRequest, code: "secure_malformed", message: "Malformed secure call")
            return nil
        }
        guard let session = SecureSessionStore.shared.session(for: call.sid) else {
            // Distinct code so clients know to re-handshake rather than retry.
            reject(
                status: .unauthorized,
                code: "secure_session_unknown",
                message: "Unknown or expired secure session"
            )
            return nil
        }
        stateRef.value.secureChannelAgentAddress = session.agentAddress

        let plaintext: Data
        let requestSeq: UInt64
        do {
            (plaintext, requestSeq) = try session.openCall(call)
        } catch SecureChannelError.replayedFrame {
            reject(status: .conflict, code: "secure_replay", message: "Replayed secure call rejected")
            return nil
        } catch SecureChannelError.sessionExpired {
            reject(
                status: .unauthorized,
                code: "secure_session_unknown",
                message: "Unknown or expired secure session"
            )
            return nil
        } catch {
            reject(status: .badRequest, code: "secure_decrypt_failed", message: "Decryption failed")
            return nil
        }

        guard let inner = try? JSONDecoder().decode(SecureChannel.InnerRequest.self, from: plaintext),
            inner.path.hasPrefix("/"),
            // On the path as routed: `/v1/secure/call` normalises to
            // `/secure/call`, so checking the raw path alone lets one nest.
            !Self.isSecureChannelPath(normalize(extractPath(from: inner.path)))
        else {
            reject(status: .badRequest, code: "secure_malformed", message: "Malformed inner request")
            return nil
        }

        let innerBody = inner.body.flatMap { Data(base64urlEncoded: $0) } ?? Data()

        var newHead = HTTPRequestHead(
            version: head.version,
            method: HTTPMethod(rawValue: inner.method),
            uri: inner.path
        )
        var headers = HTTPHeaders()
        // Extra inner headers first, so the controlled transport/security
        // headers below always win. The relay-origin marker, Host, and
        // Content-Length are never inner-controllable: an encrypted caller
        // must not be able to suppress the relay marker (loopback-trust
        // escalation) or desync body framing.
        let reservedNames: Set<String> = [
            "host", "content-length", "connection", "authorization", "accept", "content-type",
            HTTPHandler.relayOriginHeaderName.lowercased(),
        ]
        for (name, value) in inner.headers ?? [:] where !reservedNames.contains(name.lowercased()) {
            headers.add(name: name, value: value)
        }
        if let host = head.headers.first(name: "Host") {
            headers.add(name: "Host", value: host)
        }
        // Preserve the relay-origin marker so downstream header re-reads stay
        // consistent with `state.isRelayOrigin` (set at `.head`).
        if head.headers.first(name: HTTPHandler.relayOriginHeaderName) != nil {
            headers.add(name: HTTPHandler.relayOriginHeaderName, value: "1")
        }
        if let userAgent, headers.first(name: "User-Agent") == nil {
            headers.add(name: "User-Agent", value: userAgent)
        }
        if let authorization = inner.authorization {
            headers.add(name: "Authorization", value: authorization)
        }
        if let accept = inner.accept { headers.add(name: "Accept", value: accept) }
        if let contentType = inner.contentType {
            headers.add(name: "Content-Type", value: contentType)
        }
        headers.add(name: "Content-Length", value: String(innerBody.count))
        newHead.headers = headers

        var bodyBuffer = context.channel.allocator.buffer(capacity: innerBody.count)
        bodyBuffer.writeBytes(innerBody)
        stateRef.value.requestBodyBuffer = bodyBuffer

        // From here on, everything the route writes is sealed for this call.
        encryptor.arm(sealer: session.makeResponseSealer(requestSeq: requestSeq))

        return (newHead, normalize(extractPath(from: inner.path)))
    }

    /// The same gate for an owner route that changes something (anything but
    /// GET): an agent's prompt, tools or sandbox, an approval, a chat. With
    /// a master-scoped key these reach as far as a run does, so a sniffed or
    /// leaked pairing key must not work them over plaintext. Reads stay
    /// open, so GET-only routes don't call it. Called per route rather than
    /// once in the dispatcher: a master key also drives the OpenAI-style
    /// API (`/chat/completions` and the like) from other machines, which
    /// must keep working over plain HTTP. Sends the 426 and returns `true`
    /// when the request is refused.
    private func requiresOwnerChannel(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) -> Bool {
        guard head.method != .GET, head.method != .HEAD else { return false }
        return sendSecureChannelUpgradeRequiredIfNeeded(
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        )
    }

    /// Routes a remote owner key may only reach through the Secure Channel,
    /// whatever the method: what runs things (dispatched tasks) or reads what
    /// is private (chats, prompts, memory, credit). The OpenAI-style media and
    /// model routes (`/chat/completions`, `/models`, `/images/*`, `/videos/*`)
    /// stay plaintext for third-party SDKs, and so does `/mcp/*`: MCP hosts
    /// (Claude Desktop and the like) can't speak the Secure Channel, and their
    /// tools are confined by the external deny list and key scope instead.
    static let ownerChannelRoutes = [
        "/agents", "/models/picker", "/models/favorites", "/models/options", "/privacy", "/config/approvals",
        "/computer-use", "/secrets", "/approvals", "/pair/unpair",
        "/workspaces", "/workspace-agents", "/projects", "/sessions",
        "/runs", "/artifacts", "/images/jobs", "/tasks", "/memory/ingest", "/memory/context",
        "/credits/balance",
    ]

    static func isSecureChannelPath(_ path: String) -> Bool {
        path == "/secure" || path.hasPrefix("/secure/")
    }

    /// `GET /agents` stays readable in plaintext for one release: phones up
    /// to 1.0(5) with nothing pinned fetch it that way to learn the address
    /// they then open the channel with, and would otherwise be stuck until
    /// they pair again. It carries no prompts or secrets; current phones
    /// fetch it inside the channel and never pin from a plaintext copy.
    /// Goes with v1 pairing (MOBILE_PROTOCOL.md §11.3).
    static func legacyPlaintextRead(method: HTTPMethod, path: String) -> Bool {
        method == .GET && path == "/agents"
    }

    static func isOwnerChannelRoute(_ path: String) -> Bool {
        ownerChannelRoutes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Hard-require gate for `/agents/{id}/run` and `/agents/{id}/dispatch`:
    /// any non-loopback caller (including relay-origin traffic) must arrive
    /// through the Secure Channel. Sends `426 Upgrade Required` and returns
    /// `true` when the request must be rejected. Loopback callers (CLI, App
    /// Intents) stay plaintext; there is deliberately no downgrade path for
    /// remote peers.
    private func sendSecureChannelUpgradeRequiredIfNeeded(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) -> Bool {
        if stateRef.value.isSecureChannel { return false }
        if isLoopbackConnection(context) { return false }
        // Plaintext over physical loopback never leaves this Mac.
        if stateRef.value.loopbackTrustWithdrawn, isPhysicalLoopbackConnection(context) { return false }

        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        let body =
            #"{"error":{"code":"secure_channel_required","message":"This peer requires end-to-end encryption for agent requests. Upgrade Osaurus to a version that supports the secure channel.","type":"upgrade_required"}}"#
        sendResponse(
            context: context,
            version: head.version,
            status: .upgradeRequired,
            headers: headers,
            body: body
        )
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: 426,
            startTime: startTime
        )
        return true
    }

    /// Emit a 429 for a rate-limited pairing request.
    private func sendPairingRateLimited(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        method: String,
        startTime: Date,
        userAgent: String?
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        let body = #"{"error":"Too many pairing attempts. Try again shortly."}"#
        sendResponse(
            context: context,
            version: head.version,
            status: .tooManyRequests,
            headers: headers,
            body: body
        )
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: 429,
            startTime: startTime
        )
    }

    // MARK: - /pair-invite (signed deeplink redemption)

    private struct PairInviteResponse: Codable {
        let agentAddress: String
        let agentName: String
        let agentDescription: String?
        /// Workspaces handshake only: the model the shared agent runs, for
        /// the teammate's roster badge. Omitted (nil) for invite redemption.
        let agentModel: String?
        let relayBaseURL: String
        let apiKey: String
        /// HPKE-sealed access key (set when the redeeming client supplied an
        /// `encPub`; `apiKey` is empty in that case so the relay operator —
        /// who terminates TLS — never sees the credential in plaintext).
        let sealedApiKey: PairingKeyEnvelope.Sealed?
        /// Secure Channel capability marker: this server requires E2E
        /// encryption for agent run/dispatch and accepts `/secure/session`
        /// handshakes. Diagnostic only.
        let secureChannel: Bool
    }

    /// Optional extras the redeeming client may add alongside the exact
    /// invite JSON. Decoded separately so the invite signature check keeps
    /// operating on the canonical `AgentInvite` fields.
    private struct PairInviteRequestExtras: Decodable {
        let encPub: String?
        /// Optional proof of the redeemer's wallet (`InvitePeerIdentity`).
        let redeemerAddress: String?
        let redeemerSignature: String?

        enum CodingKeys: String, CodingKey {
            case encPub
            case redeemerAddress = "redeemer_address"
            case redeemerSignature = "redeemer_signature"
        }
    }

    /// Keys in a `/pair-invite` request body whose values are credentials or
    /// credential-adjacent material and must never land in the request log:
    /// the router membership attestation (bearer-like for its ~10 min TTL),
    /// the wallet/invite signatures, the invite's single-use nonce, and the
    /// redeemer's HPKE public key.
    static let pairInviteRedactedKeys: Set<String> = [
        "attestation", "wallet_signature", "sig", "signature", "nonce", "encPub", "enc_pub", "redeemer_signature",
        // owner_redeem: the device id is a stable per-device identifier.
        "device_id",
    ]

    /// Redacted twin of a `/pair-invite` request body for the Insights request
    /// log. Walks the JSON (recursing into the `team_redeem` envelope) and
    /// replaces the values of `pairInviteRedactedKeys`. Non-JSON bodies are
    /// replaced wholesale rather than logged verbatim.
    static func redactedPairInviteRequestBody(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return data.isEmpty ? "" : "<redacted: non-JSON body>"
        }
        func redact(_ value: Any) -> Any {
            if let dict = value as? [String: Any] {
                var out: [String: Any] = [:]
                for (key, inner) in dict {
                    out[key] = pairInviteRedactedKeys.contains(key) ? "<redacted>" : redact(inner)
                }
                return out
            }
            if let array = value as? [Any] { return array.map(redact) }
            return value
        }
        let redacted = redact(object)
        guard
            let out = try? JSONSerialization.data(withJSONObject: redacted, options: [.sortedKeys])
        else { return "<redacted>" }
        return String(decoding: out, as: UTF8.self)
    }

    /// POST /pair-invite — unauthenticated endpoint that swaps a signed
    /// `AgentInvite` for an `osk-v1` access key. The invite IS the auth: it's
    /// signed by the agent's per-agent child key, it carries a single-use
    /// nonce that's recorded server-side, and it has a hard expiry.
    ///
    /// The receiving client is expected to POST the EXACT JSON body that was
    /// embedded in the deeplink's `pair` query parameter so the server can
    /// re-verify the signature it has on hand.
    private func handlePairInviteEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        // Same per-source budget as `/secure/session`: this route
        // is public, does signature verification + router round-trips per
        // call, and mints keys. Unthrottled it is a free CPU / prompt / nonce
        // sink for anyone who can reach the host or its relay address.
        let pairingIP = remoteIP(context)
        guard PairingRateLimiter.shared.allow(ip: pairingIP) else {
            sendPairingRateLimited(
                head: head,
                context: context,
                path: "/pair-invite",
                method: "POST",
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }

        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            // The request carries bearer-like material (membership attestation,
            // wallet signature, invite signature, HPKE public key). Only the
            // redacted twin ever reaches the Insights request log.
            requestBodyString = Self.redactedPairInviteRequestBody(data)
        } else {
            data = Data()
            requestBodyString = nil
        }

        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        // Origin label for the issued-invite ledger (purely informational).
        let origin =
            (head.headers.first(name: "X-Forwarded-For")
            ?? head.headers.first(name: "Host"))?.components(separatedBy: ",").first?
            .trimmingCharacters(in: .whitespaces)

        func reply(status: HTTPResponseStatus, body: String, code: Int) {
            // A failed proof (bad signature, unknown challenge, not shared,
            // revoked invite) backs the source off.
            if code == 401 || code == 403 {
                PairingRateLimiter.shared.penalize(ip: pairingIP)
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: body
                )
                logSelf.logRequest(
                    method: "POST",
                    path: "/pair-invite",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: body,
                    responseStatus: code,
                    startTime: logStartTime
                )
            }
        }

        /// Shared "key granted" emission for the workspace and owner
        /// handshakes: same `PairInviteResponse` shape, same redacted twin
        /// for the request log — never echo the key.
        func replyGranted(
            agentAddress: String,
            agentName: String,
            agentDescription: String?,
            agentModel: String?,
            apiKeyForWire: String,
            sealedApiKey: PairingKeyEnvelope.Sealed?
        ) {
            func responseBody(apiKey: String, sealed: PairingKeyEnvelope.Sealed?) -> String {
                let body = PairInviteResponse(
                    agentAddress: agentAddress,
                    agentName: agentName,
                    agentDescription: agentDescription,
                    agentModel: agentModel,
                    relayBaseURL: "https://\(agentAddress).agent.osaurus.ai",
                    apiKey: apiKey,
                    sealedApiKey: sealed,
                    secureChannel: true
                )
                return (try? JSONEncoder.osaurusCanonical().encode(body))
                    .map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"error":"Encoding failed"}"#
            }
            let json = responseBody(apiKey: apiKeyForWire, sealed: sealedApiKey)
            let redactedJson = responseBody(apiKey: "<redacted>", sealed: nil)
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
                logSelf.logRequest(
                    method: "POST",
                    path: "/pair-invite",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: redactedJson,
                    responseStatus: 200,
                    startTime: logStartTime
                )
            }
        }

        func replyRejected(status: Int, message rawMessage: String) {
            let message = rawMessage
                .replacingOccurrences(of: "\\", with: "")
                .replacingOccurrences(of: "\"", with: "'")
            reply(
                status: HTTPResponseStatus(statusCode: status),
                body: #"{"error":"\#(message)"}"#,
                code: status
            )
        }

        // Owner mode: a `{"owner_redeem": …}` envelope is a device holding
        // the SAME master identity as this host asking for a key to one of
        // the agents hosted here. Proof is a master-key signature over the
        // host's nonce; no router, roster, or invite involved.
        if let envelope = try? JSONDecoder().decode(OwnerPairRedeemEnvelope.self, from: data) {
            let payload = envelope.ownerRedeem
            runRequestTask(priority: .userInitiated) {
                let outcome = await OwnerDeviceAccessHost.shared.handle(payload)
                switch outcome {
                case .challenge(let nonce, let expiresIn):
                    let challenge = OwnerPairChallengeResponse(
                        ownerChallenge: .init(nonce: nonce, expiresIn: expiresIn)
                    )
                    let body =
                        (try? JSONEncoder.osaurusCanonical().encode(challenge))
                        .map { String(decoding: $0, as: UTF8.self) }
                        ?? #"{"error":"Encoding failed"}"#
                    reply(status: .ok, body: body, code: 200)
                case .rejected(let rejection):
                    replyRejected(status: rejection.httpStatus, message: rejection.wireMessage)
                case .granted(let grant):
                    replyGranted(
                        agentAddress: grant.agentAddress,
                        agentName: grant.agentName,
                        agentDescription: grant.agentDescription,
                        agentModel: grant.agentModel,
                        apiKeyForWire: "",
                        sealedApiKey: grant.sealedApiKey
                    )
                }
            }
            return
        }

        // Workspace mode: a `{"team_redeem": …}` envelope is the membership-
        // attestation handshake (teammate connecting to a shared agent), not
        // an invite redemption. Same endpoint so relays need no new route.
        if let envelope = try? JSONDecoder().decode(WorkspacePairRedeemEnvelope.self, from: data) {
            let payload = envelope.workspaceRedeem
            runRequestTask(priority: .userInitiated) {
                let outcome = await WorkspaceAgentAccessHost.shared.handle(payload)
                switch outcome {
                case .challenge(let nonce, let expiresIn):
                    let challenge = WorkspacePairChallengeResponse(
                        workspaceChallenge: .init(nonce: nonce, expiresIn: expiresIn)
                    )
                    let body =
                        (try? JSONEncoder.osaurusCanonical().encode(challenge))
                        .map { String(decoding: $0, as: UTF8.self) }
                        ?? #"{"error":"Encoding failed"}"#
                    reply(status: .ok, body: body, code: 200)
                case .rejected(let rejection):
                    replyRejected(status: rejection.httpStatus, message: rejection.wireMessage)
                case .granted(let grant):
                    replyGranted(
                        agentAddress: grant.agentAddress,
                        agentName: grant.agentName,
                        agentDescription: grant.agentDescription,
                        agentModel: grant.agentModel,
                        apiKeyForWire: grant.apiKeyForWire,
                        sealedApiKey: grant.sealedApiKey
                    )
                }
            }
            return
        }

        guard let invite = try? JSONDecoder().decode(AgentInvite.self, from: data) else {
            reply(status: .badRequest, body: #"{"error":"Invalid invite payload"}"#, code: 400)
            return
        }
        let extras = try? JSONDecoder().decode(PairInviteRequestExtras.self, from: data)
        let encPub = extras?.encPub
        // A redeemer that proves its wallet is named by it on every run; a
        // proof that doesn't check out is refused rather than ignored.
        var redeemerWallet: String?
        if let address = extras?.redeemerAddress, let signature = extras?.redeemerSignature {
            guard
                let verified = InvitePeerIdentity.verifiedWallet(
                    claimedAddress: address,
                    signatureHex: signature,
                    agentAddress: invite.addr,
                    inviteNonce: invite.nonce
                )
            else {
                reply(status: .unauthorized, body: #"{"error":"Redeemer signature verification failed"}"#, code: 401)
                return
            }
            redeemerWallet = verified
        }
        guard invite.v == AgentInvite.currentVersion else {
            reply(status: .badRequest, body: #"{"error":"Unsupported invite version"}"#, code: 400)
            return
        }
        do {
            try invite.verifySignature()
        } catch {
            reply(status: .unauthorized, body: #"{"error":"Signature verification failed"}"#, code: 401)
            return
        }
        if invite.isExpired {
            reply(status: .gone, body: #"{"error":"Invite has expired"}"#, code: 410)
            return
        }

        runRequestTask(priority: .userInitiated) {
            // 1. Resolve a local agent that matches the invite address. The
            //    receiver only ever connects via the relay tunnel, so the
            //    address has to belong to an agent on THIS device.
            let agents = await MainActor.run { AgentManager.shared.agents }
            guard
                let agent = agents.first(where: { ($0.agentAddress?.lowercased() ?? "") == invite.addr.lowercased() }),
                let agentKeyPath = agent.agentKeyPath,
                let agentAddress = agent.agentAddress
            else {
                reply(status: .notFound, body: #"{"error":"Agent address not found on this server"}"#, code: 404)
                return
            }

            // 2. Verify + consume the nonce atomically so concurrent redemptions
            //    of the same invite cannot both succeed.
            let consume = await MainActor.run {
                AgentInviteStore.verifyAndConsume(nonce: invite.nonce, for: agent.id, from: origin)
            }
            switch consume {
            case .unknownNonce:
                // The signature checks out but we have no record of this nonce.
                // Could be a replay against a different agent, an invite issued
                // before a wipe, or simply a mismatched device. Reject so a
                // stolen URL can't mint forever-keys against a fresh ledger.
                reply(status: .unauthorized, body: #"{"error":"Invite is not registered on this server"}"#, code: 401)
                return
            case .alreadyUsed:
                reply(status: .conflict, body: #"{"error":"Invite has already been redeemed"}"#, code: 409)
                return
            case .revoked:
                reply(status: .forbidden, body: #"{"error":"Invite was revoked"}"#, code: 403)
                return
            case .expired:
                reply(status: .gone, body: #"{"error":"Invite has expired"}"#, code: 410)
                return
            case .consumed:
                break
            }

            // 3. Mint an agent-scoped osk-v1 access key. Triggers biometric.
            //    1-year expiry matches the share-link UX: long enough that
            //    users don't get random disconnects, short enough that a
            //    forgotten leak self-resolves. Sender can revoke any time
            //    via the issued-invites list.
            let label = "Invite – \(invite.name) (\(invite.nonce.prefix(8)))"
            do {
                let (fullKey, keyInfo) = try APIKeyManager.shared.generate(
                    label: label,
                    expiration: .year1,
                    agentKeyPath: agentKeyPath
                )
                await MainActor.run {
                    AgentInviteStore.attachAccessKey(
                        nonce: invite.nonce,
                        for: agent.id,
                        accessKeyId: keyInfo.id
                    )
                }
                if let redeemerWallet {
                    InvitePeerIdentityStore.record(wallet: redeemerWallet, forKeyNonce: keyInfo.nonce)
                }

                // HPKE-seal the credential when the redeemer supplied an
                // ephemeral key so the relay operator (TLS terminates at the
                // relay) never sees it in plaintext. Fail closed: a present
                // but unusable encPub aborts rather than downgrading.
                var sealedApiKey: PairingKeyEnvelope.Sealed?
                var apiKeyForWire = fullKey
                if let encPub, !encPub.isEmpty {
                    guard
                        let sealed = try? PairingKeyEnvelope.seal(
                            secret: fullKey,
                            recipientPublicKeyBase64url: encPub,
                            info: PairingKeyEnvelope.info(
                                agentAddress: agentAddress,
                                nonce: invite.nonce
                            )
                        )
                    else {
                        APIKeyManager.shared.revoke(id: keyInfo.id)
                        await MainActor.run {
                            AgentInviteStore.rollbackConsume(nonce: invite.nonce, for: agent.id)
                        }
                        reply(status: .badRequest, body: #"{"error":"Invalid encryption key"}"#, code: 400)
                        return
                    }
                    sealedApiKey = sealed
                    apiKeyForWire = ""
                }

                func responseBody(apiKey: String, sealed: PairingKeyEnvelope.Sealed?) -> String {
                    let body = PairInviteResponse(
                        agentAddress: agentAddress,
                        agentName: agent.name,
                        agentDescription: agent.description.isEmpty ? nil : agent.description,
                        agentModel: nil,
                        relayBaseURL: invite.url,
                        apiKey: apiKey,
                        sealedApiKey: sealed,
                        secureChannel: true
                    )
                    return (try? JSONEncoder.osaurusCanonical().encode(body))
                        .map { String(decoding: $0, as: UTF8.self) }
                        ?? #"{"error":"Encoding failed"}"#
                }

                let json = responseBody(apiKey: apiKeyForWire, sealed: sealedApiKey)
                // Redacted twin for the request log — the ring buffer powers
                // the in-app diagnostics panel and must never echo the key.
                let redactedJson = responseBody(apiKey: "<redacted>", sealed: nil)
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: json
                    )
                    logSelf.logRequest(
                        method: "POST",
                        path: "/pair-invite",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseBody: redactedJson,
                        responseStatus: 200,
                        startTime: logStartTime
                    )
                }
            } catch {
                // Roll the nonce back to active so a transient APIKeyManager
                // failure doesn't permanently brick the invite.
                await MainActor.run {
                    AgentInviteStore.rollbackConsume(nonce: invite.nonce, for: agent.id)
                }
                reply(status: .internalServerError, body: #"{"error":"Failed to mint access key"}"#, code: 500)
            }
        }
    }

    /// `POST /events/{token}` and `GET /events/{token}/runs/{run_id}` —
    /// webhook events. Bearer-exempt; `EventWebhookIngress` checks the
    /// event's secret or HMAC over the raw body before reading it. Only the
    /// redacted headers and the body size reach the request log.
    private func handleEventWebhookEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        route: EventWebhookIngress.Route,
        startTime: Date,
        userAgent: String?
    ) {
        let method = head.method
        let expectedMethod: HTTPMethod
        switch route {
        case .fire: expectedMethod = .POST
        case .runStatus: expectedMethod = .GET
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logPath: String = {
            switch route {
            case .fire: return "/events/{token}"
            case .runStatus(_, let runId): return "/events/{token}/runs/\(runId.uuidString.lowercased())"
            }
        }()

        let notAllowedBody = #"{"error":{"code":"method_not_allowed","message":"Use \#(expectedMethod.rawValue) for this event route.","type":"event_error"}}"#
        var notAllowedHeaders = [
            ("Content-Type", "application/json; charset=utf-8"), ("Allow", expectedMethod.rawValue),
        ]
        notAllowedHeaders.append(contentsOf: cors)
        // A provider's setup handshake (Meta `hub.challenge`) is a GET on
        // the fire URL; every other GET there is refused as before.
        if case .fire(let token) = route, method == .GET {
            let request = EventWebhookIngressRequest(
                method: method.rawValue, headers: [:], query: EventWebhookIngress.query(fromURI: head.uri),
                body: Data(), sourceAddress: remoteIP(context), uri: head.uri)
            let refusedHeaders = notAllowedHeaders
            runRequestTask(priority: .userInitiated) {
                let response = await EventWebhookIngress.shared.handleFireGet(token: token, request: request)
                hop {
                    var headers = refusedHeaders
                    var status = 405
                    var body = notAllowedBody
                    if let response {
                        headers = [("Content-Type", response.contentType)] + cors
                        status = response.status
                        body = response.body
                    }
                    self.sendResponse(
                        context: ctx.value, version: head.version, status: HTTPResponseStatus(statusCode: status),
                        headers: headers, body: body)
                    logSelf.logRequest(
                        method: method.rawValue, path: logPath, userAgent: userAgent, requestBody: nil,
                        responseBody: response == nil ? body : nil, responseStatus: status, startTime: startTime)
                }
            }
            return
        }
        guard method == expectedMethod else {
            sendResponse(
                context: context, version: head.version, status: .methodNotAllowed, headers: notAllowedHeaders,
                body: notAllowedBody)
            logRequest(
                method: method.rawValue, path: logPath, userAgent: userAgent, requestBody: nil,
                responseBody: notAllowedBody, responseStatus: 405, startTime: startTime)
            return
        }

        var data = Data()
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            data = Data(bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? [])
        }
        var headerMap: [String: String] = [:]
        for (name, value) in head.headers {
            headerMap[name] = value
        }
        let logRequestBody: String? = {
            let redacted = AgentChannelWebhookIngress.redactedHeaders(headerMap)
            let summary: [String: Any] = [
                "headers": redacted.filter { key, _ in
                    let lowered = key.lowercased()
                    return lowered == "content-type" || lowered.hasPrefix("x-osaurus-conversation")
                        || EventWebhookIngress.dedupeHeaders.contains { $0.lowercased() == lowered }
                },
                "body_bytes": data.count,
            ]
            return (try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) }
        }()
        let request = EventWebhookIngressRequest(
            method: method.rawValue,
            headers: headerMap,
            query: EventWebhookIngress.query(fromURI: head.uri),
            body: data,
            sourceAddress: remoteIP(context),
            uri: head.uri
        )

        runRequestTask(priority: .userInitiated) {
            let response: EventWebhookIngressResponse
            switch route {
            case .fire(let token):
                response = await EventWebhookIngress.shared.handleFire(token: token, request: request)
            case .runStatus(let token, let runId):
                response = await EventWebhookIngress.shared.handleRunStatus(token: token, runId: runId)
            }
            hop {
                var headers = [("Content-Type", response.contentType)]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: HTTPResponseStatus(statusCode: response.status),
                    headers: headers,
                    body: response.body
                )
                logSelf.logRequest(
                    method: method.rawValue,
                    path: logPath,
                    userAgent: userAgent,
                    requestBody: logRequestBody,
                    responseBody: response.body,
                    responseStatus: response.status,
                    startTime: startTime
                )
            }
        }
    }

    /// `POST /channels/{kind}/{connection_id}/inbound`,
    /// `GET /channels/{kind}/{connection_id}/ping`, and
    /// `GET /channels/{kind}/{connection_id}/tasks/{task_id}` — the Agent
    /// Channel webhook ingress. Bearer-exempt: the connection's provider secret
    /// (shared header or HMAC over the raw body) is the authentication, and the
    /// ingress verifies it before interpreting a single body byte. The shim only
    /// copies the raw body, captures the transport facts (source IP, loopback,
    /// Secure Channel) and hops off the event loop; every decision lives in
    /// `AgentChannelWebhookIngress` so it is unit-testable without NIO.
    private func handleChannelWebhookEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        route: AgentChannelWebhookIngress.Route,
        startTime: Date,
        userAgent: String?
    ) {
        let method = head.method
        let expectedMethod: HTTPMethod
        switch route {
        case .inbound: expectedMethod = .POST
        case .ping, .taskPoll: expectedMethod = .GET
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        guard method == expectedMethod else {
            let body = #"{"error":{"code":"method_not_allowed","message":"Use \#(expectedMethod.rawValue) for this channel route.","type":"invalid_request_error"}}"#
            var headers = [("Content-Type", "application/json; charset=utf-8"), ("Allow", expectedMethod.rawValue)]
            headers.append(contentsOf: cors)
            sendResponse(context: context, version: head.version, status: .methodNotAllowed, headers: headers, body: body)
            logRequest(
                method: method.rawValue,
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: 405,
                startTime: startTime
            )
            return
        }

        var data = Data()
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            data = Data(bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? [])
        }
        var headerMap: [String: String] = [:]
        for (name, value) in head.headers {
            headerMap[name] = value
        }
        // Only the redacted twin ever reaches the Insights request log: the
        // verification header IS the credential.
        let redactedHeaders = AgentChannelWebhookIngress.redactedHeaders(headerMap)
        let logRequestBody: String? = {
            var summary: [String: Any] = ["headers": redactedHeaders.filter { key, _ in
                let lowered = key.lowercased()
                return lowered.hasPrefix("x-osaurus") || lowered == "content-type" || lowered == "idempotency-key"
            }]
            summary["body_bytes"] = data.count
            return (try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]))
                .map { String(decoding: $0, as: UTF8.self) }
        }()

        let ingressRequest = AgentChannelWebhookIngressRequest(
            kind: {
                switch route {
                case .inbound(let kind, _), .ping(let kind, _), .taskPoll(let kind, _, _): return kind
                }
            }(),
            connectionId: {
                switch route {
                case .inbound(_, let id), .ping(_, let id), .taskPoll(_, let id, _): return id
                }
            }(),
            headers: headerMap,
            body: data,
            sourceAddress: remoteIP(context),
            // The remote-transport policy is about the physical transport, not
            // the `trustLoopback` auth policy: the server flips `trustLoopback`
            // off when it binds 0.0.0.0 (expose-to-network), which must NOT
            // turn a same-Mac 127.0.0.1 caller into a "remote plaintext" peer.
            // Relay-origin traffic is still excluded by this predicate.
            isLoopback: isPhysicalLoopbackConnection(context),
            isSecureChannel: stateRef.value.isSecureChannel
        )

        runRequestTask(priority: .userInitiated) {
            let response: AgentChannelWebhookIngressResponse
            switch route {
            case .inbound:
                response = await AgentChannelWebhookIngress.shared.handleInbound(ingressRequest)
            case .ping:
                response = await AgentChannelWebhookIngress.shared.handlePing(ingressRequest)
            case .taskPoll(_, _, let taskId):
                response = await AgentChannelWebhookIngress.shared.handleTaskPoll(ingressRequest, taskId: taskId)
            }
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: HTTPResponseStatus(statusCode: response.status),
                    headers: headers,
                    body: response.body
                )
                logSelf.logRequest(
                    method: method.rawValue,
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: response.body,
                    responseStatus: response.status,
                    startTime: logStartTime
                )
            }
        }
    }

    private func handleListAgents(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        // Read on the event loop, before the detached task.
        let ownerCaller = callerOwnsThisMac(context)
        runRequestTask(priority: .userInitiated) {
            // Built-in agents (the Orchestrator) live in-app and on the user's
            // own paired phone; the listing must not advertise them to anyone
            // else, so an external client cannot even attempt to address one.
            let agents = await MainActor.run {
                AgentManager.shared.agents.filter { ownerCaller || !$0.isBuiltIn }
            }

            let db = MemoryDatabase.shared
            // `memory_entry_count` reflects *stored memory* — distilled
            // episodes plus active pinned facts — not just pinned facts.
            // Counting only pinned facts read 0 for an agent whose sessions
            // distilled into episodes but produced no pinned candidates
            // (issue #1632 U3: "memory_entry_count stays 0").
            var memoryCounts: [String: Int] = [:]
            if db.isOpen {
                if let pinned = try? db.agentIdsWithPinnedFacts() {
                    for (agentId, count) in pinned { memoryCounts[agentId, default: 0] += count }
                }
                if let episodes = try? db.agentIdsWithEpisodes() {
                    for (agentId, count) in episodes { memoryCounts[agentId, default: 0] += count }
                }
            }

            let formatter = ISO8601DateFormatter()
            let effectiveModels = await MainActor.run {
                // Duplicate-tolerant: two agent files can share an id (a
                // manually copied definition), and uniqueKeysWithValues traps.
                Dictionary(
                    agents.map {
                        ($0.id, AgentManager.shared.effectiveModel(for: $0.id))
                    },
                    uniquingKeysWith: { first, _ in first }
                )
            }
            let relayEnabled = await MainActor.run {
                Set(agents.map(\.id).filter { RelayTunnelManager.shared.isTunnelEnabled(for: $0) })
            }
            // The owner's phone pins the Mac's connect identity under the
            // built-in agent, which has no address of its own. Without it, a
            // Mac with no custom agents leaves the phone no Secure Channel.
            // With one, the phone rides that agent's channel instead, which
            // the relay can carry too (`MobilePairingService.connectEntry`).
            let needsConnectIdentity = ownerCaller && !agents.contains { !$0.isBuiltIn && $0.agentAddress != nil }
            let connectAddress = needsConnectIdentity ? MobileConnectIdentity.address() : nil
            // Same image gate as the desktop composer, so remote provider
            // models are not reported as text-only just because they have
            // no local bundle for `VLMDetection` to read.
            let pickerItems = await ModelPickerItemCache.shared.currentItems()
            let items = agents.map { agent in
                let modelId = effectiveModels[agent.id] ?? agent.defaultModel
                let supportsVision = modelId.map { ChatSession.modelSupportsImages(modelId: $0, pickerItems: pickerItems) } ?? false
                let supportsThinking =
                    modelId.flatMap { ModelProfileRegistry.profile(for: $0)?.thinkingOption } != nil
                return AgentListItem(
                    id: agent.id.uuidString,
                    name: agent.name,
                    description: agent.description,
                    generated_description: agent.generatedDescription,
                    avatar: agent.avatar,
                    chat_quick_actions: Self.clientQuickActions(for: agent),
                    default_model: agent.defaultModel,
                    effective_model: modelId,
                    supports_thinking: supportsThinking,
                    supports_vision: supportsVision,
                    is_built_in: agent.isBuiltIn,
                    memory_entry_count: memoryCounts[agent.id.uuidString] ?? 0,
                    created_at: formatter.string(from: agent.createdAt),
                    updated_at: formatter.string(from: agent.updatedAt),
                    address: agent.id == Agent.defaultId ? connectAddress : agent.agentAddress?.lowercased(),
                    relay_url: relayEnabled.contains(agent.id)
                        ? agent.agentAddress.map(RelayTunnelManager.publicURL(forAddress:)) : nil
                    ,
                    custom_avatar: agent.customAvatarURL != nil ? true : nil,
                    system_prompt: nil
                )
            }

            let response = AgentListResponse(agents: items)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response)).map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"agents":[]}"#

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: "/agents",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    // MARK: - Agent Info & Run Endpoints

    /// GET /agents/{id} — return info for a single agent
    private func handleGetAgentEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        // Extract agent ID: /agents/{id}. Resolve the path id as a UUID or a
        // crypto address (the stable identity a paired remote peer knows),
        // mirroring /agents/{id}/run so remote model discovery resolves the
        // agent instead of falling back to ["default"].
        let components = path.split(separator: "/")
        let resolvedAgentId: UUID? =
            components.count == 2
            ? (UUID(uuidString: String(components[1]))
                ?? AgentIdentityRegistry.shared.agentId(forAddress: String(components[1])))
            : nil
        guard components.count == 2, components[0] == "agents", let agentId = resolvedAgentId
        else {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: #"{"error":"invalid_agent_id","message":"Invalid agent UUID in path"}"#
                )
            }
            return
        }

        // The system prompt is owner-only; read the flag on the event loop.
        let ownerCaller = callerOwnsThisMac(context)

        // Confine agent-scoped keys to their own agent: a key minted by
        // `/pair-invite` for agent A must not read another agent's
        // metadata (name, description, effective_model). Mirrors the
        // `/agents/{id}/run` scope gate. Loopback callers (authedAudience ==
        // nil) and master-scoped keys are unaffected. Read `stateRef` here on
        // the event loop, before the detached `runRequestTask`.
        if let rejection = agentScopeRejection(forAgentId: agentId) {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .forbidden,
                    headers: headers,
                    body: #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
                )
            }
            return
        }

        runRequestTask(priority: .userInitiated) {
            // Built-in agents are reachable only by owner callers — return 404
            // (not 403) to everyone else, so an external client learns the id
            // is unreachable but cannot distinguish "no such agent" from "you
            // are not allowed to see this one". Matches the listing filter.
            guard let agent = await MainActor.run(body: { AgentManager.shared.agent(for: agentId) }),
                ownerCaller || !agent.isBuiltIn
            else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: #"{"error":"agent_not_found","message":"No agent found for the given ID"}"#
                    )
                }
                return
            }

            let relayOn = await MainActor.run { RelayTunnelManager.shared.isTunnelEnabled(for: agent.id) }
            let formatter = ISO8601DateFormatter()
            let effectiveModelId =
                await MainActor.run {
                    AgentManager.shared.effectiveModel(for: agent.id)
                } ?? agent.defaultModel
            let pickerItems = await ModelPickerItemCache.shared.currentItems()
            let supportsVision = effectiveModelId.map { ChatSession.modelSupportsImages(modelId: $0, pickerItems: pickerItems) } ?? false
            let supportsThinking =
                effectiveModelId.flatMap { ModelProfileRegistry.profile(for: $0)?.thinkingOption } != nil
            // Same stored-memory count as the `/agents` listing (episodes +
            // pinned facts) instead of the pre-fix hardcoded 0 (issue #1632 U3).
            let memoryEntryCount: Int = {
                let db = MemoryDatabase.shared
                guard db.isOpen else { return 0 }
                let episodes = (try? db.episodeCount(agentId: agent.id.uuidString)) ?? 0
                let pinned = (try? db.pinnedFactCount(agentId: agent.id.uuidString)) ?? 0
                return episodes + pinned
            }()
            var item = AgentListItem(
                id: agent.id.uuidString,
                name: agent.name,
                description: agent.description,
                generated_description: agent.generatedDescription,
                avatar: agent.avatar,
                chat_quick_actions: Self.clientQuickActions(for: agent),
                default_model: agent.defaultModel,
                effective_model: effectiveModelId,
                supports_thinking: supportsThinking,
                supports_vision: supportsVision,
                is_built_in: agent.isBuiltIn,
                memory_entry_count: memoryEntryCount,
                created_at: formatter.string(from: agent.createdAt),
                updated_at: formatter.string(from: agent.updatedAt),
                address: agent.agentAddress?.lowercased(),
                relay_url: relayOn ? agent.agentAddress.map(RelayTunnelManager.publicURL(forAddress:)) : nil
                ,
                custom_avatar: agent.customAvatarURL != nil ? true : nil,
                system_prompt: nil
            )
            item.features = Self.connectFeatures
            if !ownerCaller {
                item.hosted_workflows = await MainActor.run { HostedWorkflowHost.offers(for: agent) }
            }
            if ownerCaller {
                // As the Mac resolves it: the built-in Orchestrator keeps its
                // prompt in its own store (`default-agent.json`), not on the
                // agent record, which reads empty for it.
                let agentId = agent.id
                item.system_prompt = await MainActor.run { AgentManager.shared.effectiveSystemPrompt(for: agentId) }
                item.settings = await MainActor.run { PhoneAgentEditing.settings(for: agent) }
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(item)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: path,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    /// Resolve the agent's working folder (`Agent.workingFolderBookmark`)
    /// into a live `FolderContext` and begin security-scoped access. Returns
    /// nil when the agent has no folder configured, the bookmark is
    /// stale/unresolvable (folder moved or deleted), or access can't be
    /// started. A non-nil result means the caller now HOLDS security-scoped
    /// access and MUST balance it with `stopAccessingSecurityScopedResource()`
    /// on the returned URL once the run finishes.
    private static func resolveAgentHostFolder(
        agentId: UUID
    ) async -> (url: URL, context: FolderContext)? {
        let bookmark = await MainActor.run {
            AgentManager.shared.agent(for: agentId)?.workingFolderBookmark
        }
        guard let bookmark,
            let url = FolderContextService.resolveSecurityScopedURL(from: bookmark),
            url.startAccessingSecurityScopedResource()
        else { return nil }
        let context = await FolderContextService.shared.buildContext(from: url)
        return (url, context)
    }

    /// Make a `/agents/{id}/run` body decodable when the caller omitted the
    /// `model` key. Mode 2 callers intentionally do not send a model (the agent
    /// runs its own effective model server-side), but the shared
    /// `ChatCompletionRequest` decoder requires `model`. Inject an empty string
    /// so decode succeeds; the run handler resolves empty/"default" → the
    /// agent's effective model. Returns the original bytes unchanged when the
    /// body isn't a JSON object or already carries a non-null `model`.
    static func injectingEmptyModelIfMissing(_ data: Data) -> Data {
        guard var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        guard obj["model"] == nil || obj["model"] is NSNull else { return data }
        obj["model"] = ""
        guard let patched = try? JSONSerialization.data(withJSONObject: obj) else { return data }
        return patched
    }

    /// POST /agents/{id}/run — run the full agent chat loop server-side.
    ///
    /// Accepts a `ChatCompletionRequest` body. Runs inference with the agent's
    /// system prompt and executes any tool calls locally on the server, looping
    /// until the model produces a final text response. Streams SSE text deltas
    /// back to the caller — tool invocations are never forwarded to the client.
    /// When the agent has a host workspace folder configured and the caller is
    /// an authenticated remote (Secure Channel, agent-scoped), the run also
    /// gets host file tools (`file_read`/`file_write`/`file_edit`) confined to
    /// that folder.
    private func handleAgentRunEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        // Hard-require end-to-end encryption for remote agent runs: a
        // non-loopback plaintext request (including relay-origin traffic)
        // must come back through the Secure Channel. No downgrade path.
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }

        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        // `/agents/{id}/run` does NOT require a `model`: a Mode 2 caller omits
        // it on purpose because the agent runs its own effective model
        // server-side. The shared `ChatCompletionRequest` decoder requires
        // `model`, so inject an empty value when the caller omitted it; the
        // resolver below maps empty/"default" → the agent's effective model.
        let runDecodeData = Self.injectingEmptyModelIfMissing(data)
        guard var decodedReq = try? JSONDecoder().decode(ChatCompletionRequest.self, from: runDecodeData) else {
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "text/plain; charset=utf-8")],
                body: "Invalid request format"
            )
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request format"
            )
            return
        }
        // Host-history mode: this Mac's transcript is the conversation, so
        // the caller contributes its system messages and one new user
        // message only (docs/MOBILE_PROTOCOL.md §21.3).
        if decodedReq.osaurus_history == "host", decodedReq.session_id?.isEmpty == false {
            guard let trimmed = MultiPartyTranscript.hostModeMessages(decodedReq.messages) else {
                let message = "In host-history mode the last message must be the caller's user message."
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .badRequest,
                    headers: [("Content-Type", "application/json; charset=utf-8")],
                    body: #"{"error":"invalid_host_history","message":"\#(message)"}"#
                )
                logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseStatus: 400,
                    startTime: startTime,
                    errorMessage: message
                )
                return
            }
            decodedReq.messages = trimmed
        }
        let req = decodedReq

        // Extract agent identifier: /agents/{id}/run. Accept the local-friendly
        // "default" alias for clients that don't know the built-in UUID yet, a
        // real agent UUID (loopback / local callers), or a crypto address
        // (0x...) — the stable identity a paired remote peer knows and the
        // Secure Channel pins. Mirrors /agents/{id}/dispatch so remote peers can
        // address an agent without learning its host-local UUID. Remote
        // built-in access is still rejected by the guard below.
        let pathComponents = path.split(separator: "/")
        let agentPathIdentifier = pathComponents.count >= 2 ? String(pathComponents[1]) : ""
        let agentId: UUID?
        if agentPathIdentifier.lowercased() == "default" {
            agentId = Agent.defaultId
        } else if let uuid = UUID(uuidString: agentPathIdentifier) {
            agentId = uuid
        } else {
            agentId = AgentIdentityRegistry.shared.agentId(forAddress: agentPathIdentifier)
        }
        guard pathComponents.count >= 2, let agentId else {
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: #"{"error":"invalid_agent_id","message":"Invalid agent UUID in path"}"#
            )
            return
        }

        // Built-in agents (the Default agent) are not reachable from any
        // remote surface — they exist only inside the in-app Chat. Reject
        // before any enrichment so secrets / system prompts / memory writes
        // for built-ins are unreachable from remote HTTP.
        //
        // Owner callers are trusted with the built-in agent (the Orchestrator):
        // loopback, so the App Intents "Ask Osaurus" surface can drive the
        // in-app default agent, and the user's own paired phone, which holds a
        // master-scoped key (docs/MOBILE_PROTOCOL.md §18). Every other HTTP
        // caller — workspace peers, agent-scoped keys, plaintext — is refused,
        // so the built-in's persona, memory and tools stay off the open surface.
        // Read on the event loop: it gates the built-in agent below and, deeper
        // in the run, whether the Privacy Filter may ask the phone to review.
        let ownerRun = callerOwnsThisMac(context)
        // The owner's paired phone: owner scope AND the Secure Channel it
        // always speaks. Only this caller gets cards relayed (privacy reviews,
        // tool approvals); a bare loopback script is still owner but has no
        // one polling for cards, so it keeps failing closed instead of
        // waiting on an answer that never comes. The phone is identified by
        // the master key it validates inside the channel, never by loopback:
        // the Secure Channel handshake does not authenticate the client, so a
        // local process can open its own session and must not gain the
        // phone's powers (`osaurus_privacy`, run ids, model options).
        let remoteReviewer = stateRef.value.authedScopeIsMaster && stateRef.value.isSecureChannel
        // An approved `osaurus agent run` with a terminal attached: its Ask
        // cards show on this Mac and that terminal may answer them too.
        let terminalReviewerSession: String? =
            remoteReviewer || !stateRef.value.cliAccessGranted
            ? nil : Self.terminalApprovalSession(head.headers.first(name: Self.terminalApprovalSessionHeader))
        if !ownerRun,
            let rejection = Agent.rejectBuiltInForExternalSurface(agentId, source: "http/agents/run")
        {
            sendResponse(
                context: context,
                version: head.version,
                status: .forbidden,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body:
                    #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
            )
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 403,
                startTime: startTime,
                errorMessage: rejection.message
            )
            return
        }

        // Confine agent-scoped keys (e.g. minted by `/pair-invite`)
        // to their own agent so one paired peer cannot drive every agent.
        if let rejection = agentScopeRejection(forAgentId: agentId) {
            sendResponse(
                context: context,
                version: head.version,
                status: .forbidden,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
            )
            logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 403,
                startTime: startTime,
                errorMessage: rejection.message
            )
            return
        }

        // The owner's phone names its run so the reply outlives the connection
        // (docs/MOBILE_PROTOCOL.md §6.4). The same id while that run is live is
        // the phone sending the request again on its other route, having heard
        // nothing back: it follows the running one rather than start a second.
        // A teammate or invite-link peer may name its run too, so a run
        // parked on the owner's approval survives their connection dropping;
        // its id is scoped to their access key.
        let detachedRun: DetachedPhoneRun?
        let runScopeNonce: String? =
            remoteReviewer || isLoopbackConnection(context) ? nil : inboundConnectionInfo()?.accessKeyId
        if let runId = req.osaurus_run_id, DetachedPhoneRuns.isValidId(runId),
            remoteReviewer || runScopeNonce != nil
        {
            let (run, isNew) = DetachedPhoneRuns.shared.begin(
                id: DetachedPhoneRuns.scopedId(runId, keyNonce: runScopeNonce)
            )
            guard isNew else {
                MobileConnectLog.hostedRun("run \(runId) sent again while live; following it")
                streamDetachedRun(
                    run,
                    after: 0,
                    head: head,
                    context: context,
                    path: path,
                    startTime: startTime,
                    userAgent: userAgent
                )
                return
            }
            detachedRun = run
        } else {
            detachedRun = nil
        }

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .openai(type: "server_overloaded"),
                path: path,
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: req.model
            )
        else {
            detachedRun?.finish()
            return
        }

        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let writer = SSEResponseWriter()
        writer.recorder = detachedRun
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        // A detached run keeps writing once the phone is gone: its frames go
        // to the recorder, and the writes themselves no-op on the dead channel.
        let hop: (@escaping @Sendable () -> Void) -> Void =
            detachedRun == nil
            ? Self.makeHop(channel: context.channel, loop: loop)
            : { block in loop.inEventLoop ? block() : loop.execute { block() } }
        let runChannel = context.channel
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let chatEngine = self.chatEngine

        let responseId = Self.shortId(prefix: "chatcmpl-", length: 12)
        let created = Int(Date().timeIntervalSince1970)
        // Agent runs need visible tool progress during prefill/tool waits. The
        // emitted chunk is sanitized: phase, tool name, call id, error state,
        // and end-run status only; raw tool arguments/results stay hidden. Every
        // caller that reaches here is either loopback (trusted same machine) or
        // a Secure-Channel-authenticated remote (the non-loopback plaintext path
        // was rejected above), so streaming the sanitized trace is safe in both
        // cases — and it lets a remote observer watch a file being written, not
        // just the final prose.
        let emitAgentToolTrace = true
        // Full tool detail (arguments, results, the Mac's own labels and icons)
        // goes only to callers that own this Mac: loopback, or a master-scoped
        // key such as the paired phone. Agent-scoped and workspace-minted
        // callers keep the sanitized trace above.
        let includeToolDetail = isLoopbackConnection(context) || stateRef.value.authedScopeIsMaster
        // Read now: the connection's attribution is reset for its next request.
        let callerKeyNonce = inboundConnectionInfo()?.accessKeyId
        let toolTimer = AgentToolTraceTimer()
        @Sendable func startedDetail(_ invocation: ServiceToolInvocation, callId: String) -> AgentToolTraceDetail? {
            guard includeToolDetail else { return nil }
            toolTimer.start(callId)
            return .started(
                toolName: invocation.toolName,
                arguments: SecretArgumentScrubber.recordedArguments(
                    toolName: invocation.toolName,
                    argumentsJSON: invocation.jsonArguments
                )
            )
        }
        @Sendable func completedDetail(
            _ invocation: ServiceToolInvocation,
            callId: String,
            result: String,
            isError: Bool
        ) -> AgentToolTraceDetail? {
            guard includeToolDetail else { return nil }
            return .completed(
                toolName: invocation.toolName,
                arguments: SecretArgumentScrubber.recordedArguments(
                    toolName: invocation.toolName,
                    argumentsJSON: invocation.jsonArguments
                ),
                result: result,
                isError: isError,
                duration: toolTimer.finish(callId)
            )
        }
        // Host file tools are mounted only for an AUTHENTICATED REMOTE caller
        // (Secure Channel, agent-scoped — enforced by the gates above). A
        // loopback caller is unauthenticated under the no-auth-loopback model,
        // so it never receives the host-folder relaxation.
        let isAuthenticatedRemote = !isLoopbackConnection(context)
        // Stable identity of an authenticated remote caller (for the debounced
        // host toast in the run task); nil for loopback callers.
        let peerCallKey: String? = {
            guard isAuthenticatedRemote else { return nil }
            let info = inboundConnectionInfo()
            return info?.accessKeyId ?? info?.audience ?? "peer"
        }()
        // Nonce of the validated access key (event-loop snapshot). Inside the
        // run task it resolves to a workspace-minted key record — if this run is a
        // teammate driving a shared agent — so workspace billing + caller
        // attribution can be bound for the whole loop.
        let authedKeyNonce: String? = isAuthenticatedRemote ? inboundConnectionInfo()?.accessKeyId : nil
        // Agent-address audience the key is scoped to (event-loop snapshot):
        // stamps the hosted transcript of an invite-link peer's run.
        let authedKeyAudience: String? = isAuthenticatedRemote ? inboundConnectionInfo()?.audience : nil
        let workspaceKeyRequired = stateRef.value.authedKeyIsWorkspaceMinted

        hop { writerBound.value.writeHeaders(ctx.value, extraHeaders: cors) }

        // Closing this channel cancels the exact `runRequestTask` below. The
        // stream termination handler then cancels its exact ModelRuntime
        // wrapper. Never cancel by model name here: concurrent chat/API work
        // may legitimately share the same resident model.
        // A detached run is only stopped on request (`onStop` below).
        let disconnected = SendableBool(false)
        if detachedRun == nil {
            context.channel.closeFuture.whenComplete { _ in
                disconnected.value = true
            }
        }
        // Billing dedupe base for Router-bound loop steps: header-supplied or
        // synthesized. Each loop iteration derives a per-step key from it.
        let idempotencyBase = Self.httpIdempotencyKey(head: head)

        // SSE keepalive, as on the chat-completions stream. A run can sit
        // silent for minutes before its first byte — a cold privacy model
        // loading, or a redaction review waiting on the paired phone — and
        // the phone's request idles out at 120s. It then replays the run on
        // its other route, which cancels this one and its pending review.
        let keepaliveTask = Self.startSSEKeepalive(
            writer: writerBound,
            channel: context.channel,
            loop: loop,
            ctx: ctx,
            disconnected: detachedRun == nil ? disconnected : nil
        )
        let runTask = runRequestTask(priority: .userInitiated, outlivesConnection: detachedRun != nil) {
            // However the run ends, a phone following it hears the end.
            defer { detachedRun?.finish() }
            defer { keepaliveTask.cancel() }
            defer { admissionToken.release() }
            // HTTP inference bypasses the in-app "generating" dot; drive it for
            // the whole run (incl. remote-peer runs). `defer` balances all exits.
            ServerController.signalGenerationStart()
            defer { ServerController.signalGenerationEnd() }

            // Workspaces shared-agent session: when the caller authenticated with a
            // workspace-minted key (attestation handshake), every router-billed step
            // of this run carries the workspace pool + the teammate's current
            // attestation for `caller` usage attribution. An expired record
            // resolves to nil — the key validator already rejected expired keys,
            // and a stale attestation must be omitted, never sent best-effort.
            // Resolved before the model so a teammate cannot pick the model.
            let workspaceKeyRecord: WorkspaceAgentAccessHost.WorkspaceKeyRecord? = await {
                guard let nonce = authedKeyNonce else { return nil }
                return await WorkspaceAgentAccessHost.shared.workspaceKeyRecord(forKeyNonce: nonce)
            }()

            do {
                if workspaceKeyRequired && workspaceKeyRecord == nil { throw WorkspaceRedeemRejection.notShared }
                if let record = workspaceKeyRecord {
                    try await WorkspaceAgentAccessHost.shared.validateCurrentAccess(record)
                }
            } catch {
                let message =
                    error as? WorkspaceRedeemRejection == .workspaceSuspended
                    ? "This workspace is suspended, so its shared agents are paused until the owner renews it."
                    : "Workspace access could not be verified. Sending is paused."
                hop {
                    writerBound.value.writeError(message, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                return
            }

            if let harnessError = await MainActor.run(body: {
                AgentManager.shared.harnessUnsupportedError(for: agentId)
            }) {
                let msg = harnessError.localizedDescription
                hop {
                    writerBound.value.writeError(msg, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    errorMessage: msg
                )
                return
            }

            // Resolve model: a Mode 2 caller omits `model` (decoded as empty),
            // and older clients send the "default" sentinel. Both resolve to
            // the agent's effective model server-side.
            let model: String
            if let workspaceKeyRecord {
                // A teammate runs the shared agent exactly as its owner
                // configured it: the model is the owner's choice (and the
                // owner's / pool's bill), never the caller's. An explicit
                // different model is refused rather than silently swapped so
                // the client can surface why.
                let agentModel = await MainActor.run { AgentManager.shared.effectiveModel(for: agentId) }
                let requested = req.model
                if !requested.isEmpty, requested != "default", requested != agentModel {
                    let msg =
                        "Shared workspace agents always run the model configured by their owner; remove the `model` override and retry."
                    RemoteAgentRunLog.serverError(
                        "run agent=\(agentId.uuidString) REJECTED reqModel=\(requested) error=workspace_model_locked"
                    )
                    await WorkspaceAuditLog.shared.recordRunRejected(
                        record: workspaceKeyRecord,
                        agentId: agentId,
                        reason: "model_override",
                        detail: requested
                    )
                    hop {
                        writerBound.value.writeError(msg, context: ctx.value)
                        writerBound.value.writeEnd(ctx.value)
                    }
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseStatus: 200,
                        startTime: logStartTime,
                        errorMessage: msg
                    )
                    return
                }
                model = agentModel ?? ""
            } else if let lockedModel = await MainActor.run(body: {
                AgentManager.shared.lockedModel(for: agentId)
            }) {
                let requested = req.model
                if !requested.isEmpty, requested != "default", requested != lockedModel {
                    let msg =
                        "This agent is locked to model '\(lockedModel)'; remove the `model` override and retry."
                    RemoteAgentRunLog.serverError(
                        "run agent=\(agentId.uuidString) REJECTED reqModel=\(requested) error=agent_model_locked"
                    )
                    hop {
                        writerBound.value.writeError(msg, context: ctx.value)
                        writerBound.value.writeEnd(ctx.value)
                    }
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseStatus: 200,
                        startTime: logStartTime,
                        errorMessage: msg
                    )
                    return
                }
                model = lockedModel
            } else if req.model.isEmpty || req.model == "default" {
                let agentModel = await MainActor.run { AgentManager.shared.effectiveModel(for: agentId) }
                if let agentModel {
                    model = agentModel
                } else {
                    // No configured default model for this agent (e.g. a fresh
                    // install where the user hasn't pinned one). Fall back to the
                    // currently-loaded model rather than the literal "default":
                    // "default" has no ModelInfo, so `resolveContextWindow` would
                    // collapse the window to the tiny chat-config fallback and the
                    // agent's own system prompt + tools would spuriously trip
                    // `.overBudget` (Context window cannot fit … even after
                    // compaction) on even a one-word message. Mirrors how /health
                    // reports the active model.
                    let currentLoaded = await ModelRuntime.shared.cachedModelSummaries()
                        .first(where: { $0.isCurrent })?.name
                    model = currentLoaded ?? req.model
                }
            } else {
                model = req.model
            }

            // No model on the request and none resolvable for the agent: fail
            // fast with an in-band SSE error (the 200 head is already on the
            // wire) instead of running the loop with an empty model and hitting
            // an opaque downstream routing failure. An empty resolution is the
            // canonical "agent has no model configured" signal. ("default" is
            // left intact — it resolves to the host's local Foundation model.)
            if model.isEmpty {
                let msg =
                    "This agent has no model configured. Set the agent's default model on the host and try again."
                RemoteAgentRunLog.serverError(
                    "run agent=\(agentId.uuidString) FAILED reqModel=\(req.model.isEmpty ? "<omitted>" : req.model) error=no_model_resolved"
                )
                hop {
                    writerBound.value.writeError(msg, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    errorMessage: msg
                )
                return
            }
            // Admission reserved against `req.model`, which an agent run
            // usually omits; re-reserve for the model it will actually load.
            if model != req.model { admissionToken.reserveForeground(model: model) }
            RemoteAgentRunLog.server(
                "run start agent=\(agentId.uuidString) model=\(model) reqModel=\(req.model.isEmpty ? "<omitted>" : req.model)"
            )

            // KPI: one agent run initiated via the HTTP endpoint. The
            // per-turn `message_sent` is emitted separately by ChatEngine on
            // the first (user) turn only.
            Task { @MainActor in FeatureTelemetry.agentRun(source: "http_api") }

            // Debounced host toast: a connected peer is driving one of its
            // agents. Loopback callers (`peerCallKey == nil`) never toast.
            if let peerCallKey {
                await MainActor.run {
                    if let agentName = AgentManager.shared.agent(for: agentId)?.name {
                        PeerCallNotifier.shared.notifyAgentRun(peerKey: peerCallKey, agentName: agentName)
                    }
                }
            }

            // Mount the agent's host workspace folder when an authenticated
            // remote caller drives an agent whose owner granted one. Reachable
            // only past the secure-transport + built-in + agent-scope gates, so
            // the caller is paired and confined to THIS agent. When mounted, the
            // run gets host file tools confined to the folder (see the deny-list
            // relaxation gated on `authenticatedHostFolderRoot`); otherwise it
            // falls back to sandbox/none. Loopback callers never mount it.
            let hostFolder: (url: URL, context: FolderContext)? =
                isAuthenticatedRemote
                ? await Self.resolveAgentHostFolder(agentId: agentId)
                : nil
            // Folder tools register process-wide once (idempotent) and resolve
            // the run's folder from the TaskLocal root bound around the loop
            // below, so concurrent host-folder runs — and concurrent in-app
            // folder chats — each work against their own root with no
            // register/restore swap and no serializing gate.
            if hostFolder != nil {
                await MainActor.run {
                    FolderToolManager.shared.ensureFolderToolsRegistered()
                }
            }
            let releaseHostFolder: @Sendable () async -> Void = {
                guard let hostFolder else { return }
                hostFolder.url.stopAccessingSecurityScopedResource()
            }

            let executionMode: ExecutionMode = await MainActor.run {
                if let hostFolder {
                    // Host-files feature: full host read+write confined to the
                    // granted folder. Prefer plain `.hostFolder` over the
                    // sandbox-combined mode (which makes the host read-only) so
                    // the agent can actually create/edit files as intended.
                    return .hostFolder(hostFolder.context)
                }
                let autonomousEnabled =
                    AgentManager.shared.effectiveAutonomousExec(for: agentId)?.enabled == true
                return ToolRegistry.shared.resolveExecutionMode(
                    folderContext: nil,
                    autonomousEnabled: autonomousEnabled
                )
            }

            // Enrich with agent context (system prompt + memory) and use the
            // same composer-resolved tool surface for the model request. The
            // endpoint is still stateless — no SessionToolStateStore,
            // preflight LLM, or frozen per-session schema — but `/agents/{id}/run`
            // is an agent surface, so per-agent gates (Default-agent configure
            // tools, DB, scheduling, speak, render_chart, search_memory) must
            // match the rendered prompt. Bare `alwaysLoadedSpecs` remains the
            // contract for strict OpenAI-compatible `/chat/completions`.
            let enrichedReq = await Self.enrichWithAgentContext(
                req,
                agentId: agentId.uuidString,
                executionMode: executionMode,
                modelOverride: model
            )
            var messages = enrichedReq.messages
            // Osaurus Connect: continuing one of the Mac's own chats. Its
            // stored turns become the context, and the turns this run adds
            // are appended back to it below (docs/MOBILE_PROTOCOL.md §14.5).
            let continuedSessionId: UUID? = await {
                guard includeToolDetail,  // owner caller (loopback / master key)
                    let raw = req.osaurus_session_id,
                    let id = UUID(uuidString: raw)
                else { return nil }
                if await MainActor.run(body: { RemoteSessionContinuation.isContinuable(id) }) {
                    await RemoteSessionContinuation.adoptHostedPhoneChat(id)
                    return id
                }
                // A chat the phone starts with this run: the Mac keeps it from
                // the first message, so it stays one chat however the phone's
                // copy and the Mac's differ (tool steps, an interrupted reply).
                guard req.osaurus_create_session == true,
                    await MainActor.run(body: { RemoteSessionContinuation.isPairedPhoneKey(callerKeyNonce) })
                else { return nil }
                let started = await RemoteSessionContinuation.startPhoneChat(
                    id,
                    agentId: agentId,
                    messages: req.messages
                )
                return started ? id : nil
            }()
            // Index of the first message this run adds to that chat (its own
            // request messages and everything the loop appends).
            let persistFrom = SendableInt(0)
            if let continuedSessionId {
                let history = await RemoteSessionContinuation.history(for: continuedSessionId)
                // Keep the composed system prompt first, then the stored
                // conversation, then this request's new messages.
                let systemCount = messages.prefix(while: { $0.role == "system" }).count
                messages.insert(contentsOf: history, at: systemCount)
                persistFrom.value = systemCount + history.count
                // The chat to bring forward when the user is back at the Mac.
                // Its composer waits for this run (see `isPhoneReplying`).
                await MainActor.run {
                    PhoneChatHandoff.shared.notePhoneRun(sessionId: continuedSessionId, keyNonce: callerKeyNonce)
                    RemoteSessionContinuation.beginPhoneRun(continuedSessionId)
                }
            }
            // A turn of the owner's phone call (docs/MOBILE_PROTOCOL.md §6.5).
            // The phone sends its own call instructions as a fixed system
            // message, so nothing is added to the messages here: a note on the
            // latest user message was gone when that message was replayed on
            // the next turn, and a local model read the last exchange again.
            // The flag keeps call turns lean (`isVoiceCall`) and the model
            // warm between them.
            let voiceCall = includeToolDetail && req.osaurus_voice_call == true
            // Append this run's turns to the continued chat when the request
            // ends, however it ends (finished, errored, client gone).
            defer {
                if let continuedSessionId {
                    let start = min(persistFrom.value, messages.count)
                    let turns = Array(messages[start...])
                    let appended = turns.filter { $0.role != "system" }
                    let runModel = model
                    Task { @MainActor in
                        if !appended.isEmpty {
                            await RemoteSessionContinuation.append(
                                appended,
                                to: continuedSessionId,
                                model: runModel,
                                voiceCall: voiceCall
                            )
                            PhoneChatHandoff.shared.notePhoneRun(
                                sessionId: continuedSessionId,
                                keyNonce: callerKeyNonce
                            )
                        }
                        // After its turns are in, so a send the Mac held goes after them.
                        RemoteSessionContinuation.endPhoneRun(continuedSessionId)
                    }
                }
            }

            // The owner's paired phone sets Thinking and Reasoning Effort
            // through the same per-model store as the Mac composer's picker
            // (§12.3), so its runs carry those choices as the Mac's own chat
            // does. Other callers keep ChatEngine's no-GUI-preferences rule.
            var loadedModelOptions: [String: ModelOptionValue]?
            if remoteReviewer, workspaceKeyRecord == nil, !model.isEmpty {
                _ = await LocalReasoningCapability.resolveForDispatch(modelId: model)
                loadedModelOptions = await MainActor.run { ModelOptionsStore.shared.loadOptions(for: model) }
            }
            let storedModelOptions = loadedModelOptions

            let baseTools = enrichedReq.tools ?? []
            let resolvedToolChoice = enrichedReq.tool_choice

            // Honor the agent's configured sampling when the request omits it,
            // matching the in-app Chat and plugin-host surfaces (which apply
            // `effectiveTemperature` / `effectiveMaxTokens`). The request body
            // still wins when present; the agent config is the fallback before
            // the model-bundle default. Resolved once here because the loop's
            // `modelStep` samples from `req`, not the enriched request.
            let (effectiveTemperature, effectiveMaxTokens, agentGenerationSettings) = await MainActor.run {
                let sampling = Self.resolveAgentSampling(request: req, agentId: agentId)
                let settings = AgentManager.shared.effectiveGenerationSettings(for: agentId)
                return (sampling.temperature, sampling.maxTokens, settings)
            }

            let configuredMaxToolAttempts = await MainActor.run {
                ChatConfigurationStore.load().maxToolAttempts ?? 30
            }
            let maxIterations = max(1, min(configuredMaxToolAttempts, 120))
            let requestId = UUID().uuidString
            // Spawned workers deposit `share_artifact` results keyed by this
            // request's session id (the batch executor binds it as the
            // parent session). This surface has no chat turn to attach them
            // to, so discard the bucket — files included — however the run
            // ends; otherwise every HTTP spawn leaks an undrained bucket
            // plus orphaned files in the artifact store.
            defer { SpawnArtifactCollector.discard(sessionId: requestId) }

            // Workspace billing context for the whole loop (record resolved
            // above, before model selection).
            let workspaceBilling: OsaurusRouterWorkspaceContext? = workspaceKeyRecord.map { record in
                OsaurusRouterWorkspaceContext(
                    workspaceId: record.workspaceId,
                    agentAddress: record.agentAddressLower,
                    callerAttestation: record.attestationToken
                )
            }
            // Host-side shared-agent run: every authenticated remote caller —
            // a workspace teammate (workspace-minted key) or an invite-link
            // peer (agent-scoped key) — is hosted as a session-backed
            // background task: a live read-only tab of the shared agent
            // ("Alice → Research Agent" with step + Stop), a History row from
            // the first turn, retained across relaunch until dismissed.
            // Not a run continuing one of the Mac's chats (§14.5): that chat
            // takes its turns, and a hosted row beside it, keyed by this
            // request alone, split every phone turn into a chat of its own.
            let inboundRun: InboundSharedRun? = await {
                guard isAuthenticatedRemote, continuedSessionId == nil, let nonce = authedKeyNonce else { return nil }
                var context: WorkspaceSessionContext
                if let record = workspaceKeyRecord {
                    let person = await WorkspaceCallerNameResolver.shared.person(
                        workspaceId: record.workspaceId,
                        accountId: record.accountId,
                        wallet: record.wallet
                    )
                    context = WorkspaceSessionContext(
                        workspaceId: record.workspaceId,
                        agentAddress: record.agentAddressLower,
                        callerWallet: record.wallet,
                        callerName: person?.legacyName,
                        callerHandle: person?.handle
                    )
                } else {
                    // Invite-link peer: no workspace (empty id), identified by
                    // the paired key's nonce and labelled with the key's label
                    // the owner chose when sharing. A redeemer that proved
                    // its wallet is named by it.
                    let label = APIKeyManager.shared.listKeys().first { $0.nonce == nonce }?.label
                    let provenWallet = InvitePeerIdentityStore.wallet(forKeyNonce: nonce)
                    var handle: String?
                    if let provenWallet { handle = await WalletHandles.resolver.handle(forWallet: provenWallet) }
                    context = WorkspaceSessionContext(
                        workspaceId: "",
                        agentAddress: authedKeyAudience ?? "",
                        callerWallet: nonce,
                        callerName: (label?.isEmpty == false) ? label : nil,
                        callerHandle: handle,
                        callerAddress: provenWallet
                    )
                }
                if let declaration = req.osaurus_caller, !context.agentAddress.isEmpty,
                    let sessionId = req.session_id, !sessionId.isEmpty,
                    let verification = declaration.verification(
                        targetAgentAddress: context.agentAddress, sessionId: sessionId)
                {
                    let roster = await MainActor.run {
                        WorkspaceRosterStore.shared.agent(forAddress: declaration.agent_address)
                    }
                    context = declaration.applying(
                        to: context,
                        rosterOwnerHandle: roster?.owner?.osaurusId,
                        rosterAgentName: roster?.displayName,
                        verification: verification
                    )
                }
                let callerKey = (context.callerWallet ?? nonce).lowercased()
                let externalKey = "\(callerKey):\(req.session_id ?? requestId)"
                // Host-side Stop: flag the run cancelled, then end the SSE
                // response on the channel's loop. `writeEnd` closes the channel,
                // whose close future cancels the exact request task.
                let stopRecord = workspaceKeyRecord
                let stop: @Sendable () -> Void = {
                    disconnected.value = true
                    if let record = stopRecord {
                        Task.detached(priority: .utility) {
                            await WorkspaceAuditLog.shared.recordRunStopped(
                                record: record,
                                agentId: agentId,
                                runKey: requestId
                            )
                        }
                    }
                    let block: @Sendable () -> Void = {
                        guard runChannel.isActive else { return }
                        writerBound.value.writeError(
                            "The host stopped this conversation. Check the agent’s availability and workspace access before retrying.",
                            context: ctx.value
                        )
                        writerBound.value.writeEnd(ctx.value)
                    }
                    if loop.inEventLoop { block() } else { loop.execute(block) }
                }
                let requestMessages = req.messages
                MobileConnectLog.hostedRun(
                    "run \(requestId) agent=\(agentId) messages=\(requestMessages.count) "
                        + "osaurus_session_id=\(req.osaurus_session_id ?? "none") "
                        + "session_id=\(req.session_id ?? "none")"
                )
                let hostHistory = req.osaurus_history == "host" && req.session_id?.isEmpty == false
                let callerSessionId = req.session_id ?? requestId
                let start = await MainActor.run {
                    let start = InboundSharedRunBridge.shared.beginRun(
                        runKey: requestId,
                        agentId: agentId,
                        context: context,
                        externalKey: externalKey,
                        requestMessages: requestMessages,
                        hostHistory: hostHistory,
                        stop: stop
                    )
                    ConversationMailbox.shared.bind(
                        taskId: start.handle.taskId, callerKey: callerKey, sessionId: callerSessionId)
                    InboundSharedRunBridge.shared.attachParticipantSink(start.handle) { message in
                        let write: @Sendable () -> Void = {
                            guard runChannel.isActive else { return }
                            writerBound.value.writeParticipantMessage(
                                message, model: model, responseId: responseId, created: created, context: ctx.value)
                        }
                        if loop.inEventLoop { write() } else { loop.execute(write) }
                    }
                    return start
                }
                let handle = start.handle
                if let record = workspaceKeyRecord {
                    await WorkspaceAuditLog.shared.recordRunStarted(
                        record: record,
                        agentId: agentId,
                        runKey: requestId,
                        model: model,
                        callerName: context.callerName
                    )
                }
                return InboundSharedRun(
                    context: context, handle: handle, externalKey: externalKey, priorTurns: start.priorTurns)
            }()
            // Multi-party context: in host-history mode the hosted transcript
            // is the conversation; otherwise the owner's turns (which the
            // caller never replays) go back in where they were said.
            if let inboundRun {
                let multiParty = MultiPartyTranscript.isMultiParty(inboundRun.priorTurns)
                // The caller's own words are wrapped as a participant's once
                // someone else has spoken, so text shaped like an owner line
                // stays the caller's.
                messages = MultiPartyTranscript.wrappingCallerMessages(
                    messages, originals: req.messages, author: inboundRun.context.caller, multiParty: multiParty)
                if req.osaurus_history == "host", req.session_id?.isEmpty == false {
                    let systemCount = messages.prefix(while: { $0.role == "system" }).count
                    messages.insert(
                        contentsOf: MultiPartyTranscript.history(inboundRun.priorTurns), at: systemCount)
                } else {
                    messages = MultiPartyTranscript.splice(
                        MultiPartyTranscript.hostInserts(inboundRun.priorTurns),
                        into: messages,
                        callerTurnCount: ChatHistoryWriter.turns(from: req.messages).count
                    )
                }
            }
            let accessMonitor: Task<Void, Never>? = workspaceKeyRecord.map { record in
                Task {
                    while !Task.isCancelled && !disconnected.value {
                        do {
                            try await Task.sleep(for: .seconds(1))
                            try Task.checkCancellation()
                            try await WorkspaceAgentAccessHost.shared.validateCurrentAccess(record)
                        } catch {
                            guard !Task.isCancelled else { return }
                            disconnected.value = true
                            if let inboundRun {
                                await MainActor.run {
                                    InboundSharedRunBridge.shared.stopRequested(runKey: inboundRun.handle.runKey)
                                }
                            }
                            return
                        }
                    }
                }
            }
            defer { accessMonitor?.cancel() }
            let inboundOutcome = InboundSharedRun.Outcome()
            // Hosted run: `share_artifact` results are processed into the
            // hosted session's store and travel back to the requester on the
            // final `osaurus_artifacts` chunk (small files only). Plain API
            // callers keep the raw marker contract.
            let artifactRelay: RemoteRunArtifactRelay? = inboundRun.map { run in
                RemoteRunArtifactRelay(
                    contextId: run.handle.taskId.uuidString,
                    executionMode: executionMode
                )
            }
            // Messages the host has already mirrored into the hosted
            // transcript; the loop hooks flush anything appended past this.
            let mirroredCount = SendableInt(messages.count)
            let mirrorNewMessages: @Sendable ([ChatMessage]) async -> Void = { current in
                guard let inboundRun else { return }
                let start = mirroredCount.value
                guard current.count > start else { return }
                let fresh = Array(current[start...])
                mirroredCount.value = current.count
                await MainActor.run {
                    InboundSharedRunBridge.shared.appendMessages(inboundRun.handle, fresh)
                }
            }
            defer {
                if let inboundRun {
                    let success = inboundOutcome.success
                    let summary = inboundOutcome.summary
                    let toolNames = inboundOutcome.toolNames
                    let toolErrors = inboundOutcome.toolErrorCount
                    let handle = inboundRun.handle
                    let finalMessages = messages
                    Task { @MainActor in
                        // Flush any tail the hooks didn't (fallback text
                        // appended after the last step), then close the run.
                        let start = mirroredCount.value
                        if finalMessages.count > start {
                            InboundSharedRunBridge.shared.appendMessages(
                                handle,
                                Array(finalMessages[start...])
                            )
                        }
                        InboundSharedRunBridge.shared.finish(
                            handle,
                            success: success,
                            summary: summary
                        )
                    }
                    if let record = workspaceKeyRecord {
                        Task.detached(priority: .utility) {
                            await WorkspaceAuditLog.shared.recordRunFinished(
                                record: record,
                                agentId: agentId,
                                runKey: requestId,
                                model: model,
                                success: success,
                                summary: summary,
                                toolNames: toolNames,
                                toolErrorCount: toolErrors
                            )
                        }
                    }
                }
            }
            // Per-request harness state. The agent-run endpoint is stateless
            // across requests by design (see the divergence note above), so a
            // per-request instance is correct — there is no prior listing to
            // survive. Provides within-request dedupe + post-listing nudge.
            // A teammate or another person's agent driving an agent set to
            // ask its owner may also put a question to the owner.
            let tools: [Tool] = await MainActor.run {
                guard inboundRun != nil, !remoteReviewer,
                    AgentManager.shared.agent(for: agentId)?.sharedToolApproval?.mode == .askOwner,
                    !baseTools.contains(where: { $0.function.name == AskOwnerTool.toolName })
                else { return baseTools }
                return baseTools + ToolRegistry.shared.specs(forTools: [AskOwnerTool.toolName])
            }
            let taskState = AgentTaskState()
            // Dynamic-tool classification for the same-name run advisory: a
            // value snapshot because the registry is MainActor-bound and this
            // handler drives the loop nonisolated.
            let dynamicToolNames = await MainActor.run {
                ToolRegistry.shared.dynamicToolNameSnapshot()
            }
            taskState.dynamicToolClassifier = { dynamicToolNames.contains($0) }

            // KV-cache-aware history compaction: shared window resolution +
            // reservations via `AgentLoopBudget` (parity with the plugin
            // host's budget manager). The leading system message stays
            // byte-stable; only the conversation tail is trimmed.
            let budgetManager: ContextBudgetManager? = await {
                guard maxIterations > 1 else { return nil }
                let agentCap = await MainActor.run {
                    AgentLoopBudget.storedAgentContextLengthCap(for: agentId)
                }
                let contextWindow = await AgentLoopBudget.resolveContextWindow(
                    modelId: model, agentContextLengthCap: agentCap)
                let toolTokens = await MainActor.run {
                    ToolRegistry.shared.totalEstimatedTokens(for: tools)
                }
                let sysChars =
                    messages.first(where: { $0.role == "system" })?.content?.count ?? 0
                return AgentLoopBudget.makeBudgetManager(
                    contextWindow: contextWindow,
                    systemPromptChars: sysChars,
                    toolTokens: toolTokens,
                    maxResponseTokens: effectiveMaxTokens
                )
            }()
            // Request-scoped sticky compaction: trims stay monotonic across
            // the run's iterations so the token prefix is byte-stable for
            // paged-KV reuse.
            let compactionWatermark = CompactionWatermark()

            hop {
                writerBound.value.writeRole(
                    "assistant",
                    model: model,
                    responseId: responseId,
                    created: created,
                    prefixHash: nil,
                    context: ctx.value
                )
            }

            // Per-iteration assistant prose captured by the modelStep hook so
            // the post-batch framing can attach it to the assistant
            // tool_calls message (mirrors the historical loop local).
            var responseContent = ""

            // Host-side Insights enrichment: accumulate the full visible answer
            // and every executed tool so the `/agents/{id}/run` row isn't empty.
            // The loop invokes its hooks serially, so these plain vars are
            // race-free — same capture pattern as `responseContent` above.
            var loggedResponseText = ""
            // Whether the step generating now (its text is `responseContent`)
            // is still unrecorded: it isn't once it records the final answer
            // or its tool calls, or is classified as a step to discard. A run
            // that ends any other way (stopped, failed, out of length) keeps
            // it as the reply, as the Mac's own Stop does: the phone already
            // shows it, and a chat it continues must hold the same turns for
            // its retry and edit to find the prompt. Its reasoning too, which
            // the phone shows as the reply's thinking.
            var stepUnsaved = false
            var unsavedStepReasoning = ""
            func keepUnsavedStepText() {
                guard stepUnsaved else { return }
                stepUnsaved = false
                let text = StringCleaning.stoppedReplyText(responseContent)
                let reasoning = unsavedStepReasoning
                unsavedStepReasoning = ""
                let blank = { (s: String) in s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                guard !blank(text) || !blank(reasoning) else { return }
                messages.append(
                    ChatMessage(
                        role: "assistant",
                        content: text,
                        tool_calls: nil,
                        tool_call_id: nil,
                        reasoning_content: blank(reasoning) ? nil : reasoning
                    )
                )
            }
            var loggedToolCalls: [ToolCallLog] = []
            var runUsage = AgentRunUsage()
            var batchHistory = ResponsesToolBatchHistory()

            // Set when a successful `complete`/`clarify` intercept ends the
            // run — the post-loop tail streams this text (the parsed summary
            // or clarifying question) so the client sees a final answer
            // instead of a silent stop. Parity with chat's intercepts.
            var interceptText: String?

            // Intercept post-check shared by the single-call fallback and
            // the serial intercept batch path: a successful `complete` /
            // `clarify` flags `endRun` so the driver exits `.endedBySurface`.
            func interceptAware(
                _ inv: ServiceToolInvocation,
                _ execution: AgentLoopToolExecution,
                callID: String
            ) -> AgentLoopToolExecution {
                batchHistory.record(callID: callID, result: execution.result)
                guard
                    AgentToolLoop.isSuccessfulIntercept(
                        toolName: inv.toolName,
                        result: execution.result
                    )
                else { return execution }
                var ended = execution
                ended.endRun = true
                switch inv.toolName {
                case "complete":
                    interceptText =
                        CompleteTool.parseSummary(from: inv.jsonArguments)
                        ?? "Task completed."
                case "clarify":
                    interceptText = ClarifyTool.parse(argumentsJSON: inv.jsonArguments)?.question
                default:
                    break
                }
                return ended
            }

            // Canonical loop skeleton lives in `AgentToolLoop` (slotting mode:
            // dedupe pass + parallel batch execution). These hooks carry the
            // HTTP surface's specifics — SSE forwarding via the writer, the
            // message-array history, and client-disconnect cancellation.
            let hooks = AgentLoopHooks(
                isCancelled: {
                    // Client hung up between iterations — stop the agent loop.
                    // The close hook already cancelled the model's generation.
                    // A host-side Stop on an inbound shared-agent run trips the
                    // same flag via the bridge's stop closure.
                    disconnected.value || (inboundRun?.handle.token.isInterrupted ?? false)
                },
                buildMessages: { notices in
                    // The owner spoke in the hosted conversation since the
                    // last step: already in the transcript, now in context.
                    if let inboundRun {
                        await mirrorNewMessages(messages)
                        let injected = await MainActor.run {
                            InboundSharedRunBridge.shared.drainInjections(inboundRun.handle)
                        }
                        if !injected.isEmpty {
                            messages.append(contentsOf: injected)
                            mirroredCount.value = messages.count
                        }
                    }
                    // Canonical notice contract (shared with chat/plugin):
                    // trim with the system prefix kept byte-stable, then
                    // append driver-staged notices TRANSIENTLY — they ride
                    // exactly one iteration and never persist into
                    // `messages`.
                    return AgentLoopBudget.composeIterationMessages(
                        messages,
                        notices: notices,
                        manager: budgetManager,
                        watermark: compactionWatermark
                    )
                },
                modelStep: { msgs, _ in
                    // Keep the requested tool_choice (and therefore the rendered
                    // `<tools>` block) byte-stable across every iteration so the
                    // post-tool finalization step extends the calling step's KV
                    // prefix instead of re-prefilling from scratch.
                    var iterationReq = ResponsesInferenceRequest(chatCompletion: enrichedReq)
                    iterationReq.model = model
                    iterationReq.input = msgs
                    iterationReq.generation.temperature = effectiveTemperature
                    iterationReq.generation.maxOutputTokens = effectiveMaxTokens
                    iterationReq.tools = tools.isEmpty ? nil : tools
                    iterationReq.toolChoice = resolvedToolChoice
                    // A continued chat is keyed as the Mac's own window
                    // keys it, so the Privacy Filter remembers its
                    // redactions across steps and turns (and shares them
                    // with the Mac). Without a key it started afresh on
                    // every model call: the phone, which sends none for
                    // a Mac chat, was asked again each step, and earlier
                    // turns went out unredacted. With no key at all, the
                    // run's own: its steps at least share one memory.
                    iterationReq.sessionID = continuedSessionId?.uuidString ?? req.session_id ?? requestId
                    if let storedModelOptions, req.enable_thinking == nil, req.reasoning_effort == nil,
                        agentGenerationSettings?.hasReasoningOverride != true
                    {
                        iterationReq.context.modelOptions = storedModelOptions
                    }
                    if let enable = req.enable_thinking {
                        var opts = iterationReq.context.modelOptions ?? [:]
                        opts["disableThinking"] = .bool(!enable)
                        iterationReq.context.modelOptions = opts
                        iterationReq.generation.enableThinking = enable
                    }
                    iterationReq.generation.reasoningEffort = req.reasoning_effort
                    Self.applyAgentGenerationDefaults(agentGenerationSettings, request: req, to: &iterationReq)
                    iterationReq.context.isAgentRequest = true
                    iterationReq.context.idempotencyKey = "\(idempotencyBase)-s\(msgs.count)-"
                        + AgentToolLoop.stepIdempotencyFingerprint(messages: msgs)
                    responseContent = ""
                    stepUnsaved = true
                    unsavedStepReasoning = ""
                    var contentCoalescer = Self.StreamDeltaCoalescer(
                        interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval)
                    if let inboundRun {
                        Task { @MainActor in InboundSharedRunBridge.shared.step(inboundRun.handle, "Thinking…") }
                    }
                    var inboundStepMarkedWriting = false
                    var accumulator = ResponsesGenerationAccumulator()
                    // A local model not in memory loads before the stream
                    // starts: say so, so the phone shows why it waits.
                    let loadsModel = await ModelRuntime.shared.needsLoad(model)
                    if loadsModel {
                        hop {
                            writerBound.value.writeModelLoad(
                                "loading",
                                model: model,
                                responseId: responseId,
                                created: created,
                                context: ctx.value
                            )
                        }
                    }
                    let stream = try await chatEngine.streamResponses(request: iterationReq)
                    if loadsModel {
                        hop {
                            writerBound.value.writeModelLoad(
                                "ready",
                                model: model,
                                responseId: responseId,
                                created: created,
                                context: ctx.value
                            )
                        }
                    }
                    generation: for try await event in stream {
                        try Task.checkCancellation()
                        if disconnected.value { throw CancellationError() }
                        try accumulator.consume(event)
                        switch event {
                        case .billing(let billing):
                            if workspaceBilling != nil {
                                hop { writerBound.value.writeRouterSummary(billing, context: ctx.value) }
                            }
                        case .reasoningDelta(let reasoning):
                            unsavedStepReasoning += reasoning
                            if let inboundRun {
                                await MainActor.run { InboundSharedRunBridge.shared.streamDelta(inboundRun.handle, reasoning: reasoning) }
                            }
                            if let pending = contentCoalescer.flush() {
                                hop { writerBound.value.writeContent(pending, model: model, responseId: responseId, created: created, context: ctx.value) }
                            }
                            hop { writerBound.value.writeReasoning(reasoning, model: model, responseId: responseId, created: created, context: ctx.value) }
                        case .outputTextDelta(let text):
                            responseContent += text
                            loggedResponseText += text
                            if let inboundRun {
                                await MainActor.run { InboundSharedRunBridge.shared.streamDelta(inboundRun.handle, content: text) }
                            }
                            if let inboundRun, !inboundStepMarkedWriting {
                                inboundStepMarkedWriting = true
                                Task { @MainActor in InboundSharedRunBridge.shared.step(inboundRun.handle, "Writing…") }
                            }
                            if let chunk = contentCoalescer.append(text) {
                                hop { writerBound.value.writeContent(chunk, model: model, responseId: responseId, created: created, context: ctx.value) }
                            }
                        case .prefillProgress(let progress):
                            hop { writerBound.value.writePrefillProgress(progress, model: model, responseId: responseId,
                                created: created, context: ctx.value) }
                        case .responseCompleted: break generation
                        default: break
                        }
                    }
                    if let pending = contentCoalescer.flush() {
                        hop { writerBound.value.writeContent(pending, model: model, responseId: responseId, created: created, context: ctx.value) }
                    }
                    let response = try accumulator.result()
                    runUsage.append(promptTokens: response.inputTokenCount, completionTokens: response.completion.tokenCount,
                        tokensPerSecond: response.completion.tokensPerSecond,
                        cachedPromptTokens: response.completion.cachedInputTokenCount)
                    switch response.completion.status {
                    case .cancelled:
                        throw NSError(domain: "OsaurusUpstreamCancellation", code: 499,
                            userInfo: [NSLocalizedDescriptionKey: "The upstream model or provider cancelled generation."])
                    case .incomplete:
                        if response.completion.stopReason == "length" { return .lengthExhausted }
                        throw ResponsesGenerationResult.CollectionError.incomplete(response.completion.stopReason)
                    case .completed: break
                    }
                    let calls = response.completion.dispatchableFunctionCalls
                    let assistant = SecretArgumentScrubber.recordedAssistantMessage(try response.completedAssistantInput())
                    if !calls.isEmpty {
                        try batchHistory.begin(assistant)
                        stepUnsaved = false
                        return .toolCalls(calls.map { ServiceToolInvocation(toolName: $0.name,
                            jsonArguments: $0.arguments, toolCallId: $0.callID, geminiThoughtSignature: $0.geminiThoughtSignature) })
                    }
                    let step = AgentLoopModelStep.classifyTerminal(
                        contentIsBlank: response.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        thinkingIsBlank: response.reasoning.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        stopReason: response.completion.stopReason, unclosedReasoning: response.completion.unclosedReasoning,
                        requiresVisibleFinalResponse: true, toolsWereOffered: !tools.isEmpty, content: response.text)
                    // Recorded as the answer, or a step the loop discards
                    // (blank, thinking only, retried): either way not a reply
                    // to keep if the run ends before the next step.
                    stepUnsaved = false
                    if case .finalResponse = step {
                        messages.append(assistant)
                        await mirrorNewMessages(messages)
                    }
                    return step
                },
                executeTool: { inv, callId in
                    // Single-call fallback; the batch executor below is the
                    // normal path for this surface. `isExternalSurface`
                    // marks the execution so the registry's external deny
                    // list (folder write/shell tools) applies.
                    let executions = await ChatExecutionContext.$isExternalSurface.withValue(true) {
                        await AgentToolLoop.runBatchInParallel(
                            [(invocation: inv, callId: callId)],
                            sessionId: requestId,
                            agentId: agentId
                        )
                    }
                    let execution =
                        executions.first
                        ?? AgentLoopToolExecution(
                            result: ToolEnvelope.failure(
                                kind: .executionError,
                                message: "Tool batch returned no result.",
                                tool: inv.toolName
                            ),
                            isError: true
                        )
                    return interceptAware(inv, execution, callID: callId)
                },
                executeBatch: { calls in
                    await ChatExecutionContext.$isExternalSurface.withValue(true) {
                        // Serial fallback when the batch carries a loop-ending
                        // intercept (`complete`/`clarify`): execute in model
                        // order and stop at the first `endRun` — running
                        // siblings in parallel would let calls AFTER the
                        // intercept execute and land in history, where the
                        // serial path (chat/eval parity) stops immediately.
                        if AgentToolLoop.containsIntercept(calls) {
                            var executions: [AgentLoopToolExecution] = []
                            for call in calls {
                                if let inboundRun {
                                    let name = call.invocation.toolName
                                    Task { @MainActor in
                                        InboundSharedRunBridge.shared.toolStarted(
                                            inboundRun.handle,
                                            toolName: name
                                        )
                                    }
                                }
                                if emitAgentToolTrace {
                                    hop {
                                        writerBound.value.writeAgentToolTrace(
                                            phase: "started",
                                            toolName: call.invocation.toolName,
                                            callId: call.callId,
                                            detail: startedDetail(call.invocation, callId: call.callId),
                                            model: model,
                                            responseId: responseId,
                                            created: created,
                                            context: ctx.value
                                        )
                                    }
                                }
                                let single =
                                    await AgentToolLoop.runBatchInParallel(
                                        [(invocation: call.invocation, callId: call.callId)],
                                        sessionId: requestId,
                                        agentId: agentId
                                    ).first ?? AgentLoopToolExecution(result: "")
                                let execution = interceptAware(call.invocation, single, callID: call.callId)
                                if emitAgentToolTrace {
                                    RemoteAgentRunLog.server(
                                        "tool completed agent=\(agentId.uuidString) name=\(call.invocation.toolName) "
                                            + "callId=\(call.callId) isError=\(execution.isError) endRun=\(execution.endRun)"
                                    )
                                    hop {
                                        writerBound.value.writeAgentToolTrace(
                                            phase: "completed",
                                            toolName: call.invocation.toolName,
                                            callId: call.callId,
                                            isError: execution.isError,
                                            endRun: execution.endRun,
                                            detail: completedDetail(
                                                call.invocation,
                                                callId: call.callId,
                                                result: execution.result,
                                                isError: execution.isError
                                            ),
                                            model: model,
                                            responseId: responseId,
                                            created: created,
                                            context: ctx.value
                                        )
                                    }
                                }
                                executions.append(execution)
                                if execution.endRun { break }
                            }
                            return executions
                        }
                        if let inboundRun {
                            let names = calls.map { $0.invocation.toolName }
                            Task { @MainActor in
                                for name in names {
                                    InboundSharedRunBridge.shared.toolStarted(
                                        inboundRun.handle,
                                        toolName: name
                                    )
                                }
                            }
                        }
                        if emitAgentToolTrace {
                            for call in calls {
                                RemoteAgentRunLog.server(
                                    "tool started agent=\(agentId.uuidString) name=\(call.invocation.toolName) callId=\(call.callId)"
                                )
                                hop {
                                    writerBound.value.writeAgentToolTrace(
                                        phase: "started",
                                        toolName: call.invocation.toolName,
                                        callId: call.callId,
                                        detail: startedDetail(call.invocation, callId: call.callId),
                                        model: model,
                                        responseId: responseId,
                                        created: created,
                                        context: ctx.value
                                    )
                                }
                            }
                        }
                        // Two-phase canonical batch: approvals resolve serially
                        // in model order FIRST (no stacked/racing permission
                        // prompts), then the approved set runs in parallel via
                        // a TaskGroup so wall-clock time stays proportional to
                        // the slowest call; results come back in model order.
                        return await AgentToolLoop.runBatchInParallel(
                            calls,
                            sessionId: requestId,
                            agentId: agentId
                        )
                    }
                },
                onBatchComplete: { outcomes in
                    if let inboundRun {
                        let finished = outcomes.map { ($0.invocation.toolName, $0.wasError) }
                        inboundOutcome.recordTools(finished.map { (name: $0.0, isError: $0.1) })
                        Task { @MainActor in
                            for (name, isError) in finished {
                                InboundSharedRunBridge.shared.toolFinished(
                                    inboundRun.handle,
                                    toolName: name,
                                    isError: isError
                                )
                            }
                        }
                    }
                    for outcome in outcomes {
                        if emitAgentToolTrace {
                            RemoteAgentRunLog.server(
                                "tool completed agent=\(agentId.uuidString) name=\(outcome.invocation.toolName) "
                                    + "callId=\(outcome.callId) isError=\(outcome.wasError)"
                            )
                            hop {
                                writerBound.value.writeAgentToolTrace(
                                    phase: "completed",
                                    toolName: outcome.invocation.toolName,
                                    callId: outcome.callId,
                                    isError: outcome.wasError,
                                    endRun: false,
                                    detail: completedDetail(
                                        outcome.invocation,
                                        callId: outcome.callId,
                                        result: outcome.result,
                                        isError: outcome.wasError
                                    ),
                                    model: model,
                                    responseId: responseId,
                                    created: created,
                                    context: ctx.value
                                )
                            }
                        }
                        // History + host logs use the recorded (secret-safe)
                        // argument view; ToolRegistry.execute still saw the
                        // original via the batch executor above.
                        let recordedResult: String
                        if let artifactRelay, outcome.invocation.toolName == "share_artifact",
                            !outcome.wasError
                        {
                            recordedResult = artifactRelay.intercept(rawResult: outcome.result)
                        } else {
                            recordedResult = outcome.result
                        }
                        batchHistory.record(callID: outcome.callId, result: recordedResult)
                        // Host-only tool detail (args + result). Args are the
                        // recorded view so sandbox_secret_set values never
                        // re-enter Insights / agent-run logs. The peer still
                        // sees only the sanitized SSE trace emitted above.
                        loggedToolCalls.append(
                            ToolCallLog(
                                name: outcome.invocation.toolName,
                                arguments: SecretArgumentScrubber.recordedArguments(
                                    toolName: outcome.invocation.toolName,
                                    argumentsJSON: outcome.invocation.jsonArguments
                                ),
                                result: outcome.result,
                                isError: outcome.wasError
                            )
                        )
                    }

                    if let commit = batchHistory.complete([]) { messages.append(contentsOf: commit.messages) }
                    await mirrorNewMessages(messages)
                },
                emitFallbackText: { text in
                    // Empty-turn recovery exhausted: stream a visible fallback
                    // so the client never receives an empty assistant message.
                    if text == AgentToolLoop.emptyToolTaskFallback {
                        messages.append(ChatMessage(role: "assistant", content: text))
                        loggedResponseText += text
                        await mirrorNewMessages(messages)
                        return
                    }
                    hop {
                        writerBound.value.writeContent(
                            text,
                            model: model,
                            responseId: responseId,
                            created: created,
                            context: ctx.value
                        )
                    }
                    messages.append(ChatMessage(role: "assistant", content: text))
                    loggedResponseText += text
                    await mirrorNewMessages(messages)
                }
            )

            let exitState: AgentToolLoop.Exit
            do {
                // Bind the host-folder root for the whole loop so the deny-list
                // relaxation (`isDeniedForCurrentSurface`) and the host file
                // tools see it; `nil` when no folder is mounted, leaving the
                // external-surface denial fully intact. Child tasks spawned by
                // the parallel batch executor inherit the task-locals.
                // `currentFolderRoot` scopes the folder tools + undo +
                // change checkpoints to THIS run's granted folder.
                // The owner's phone call may turn the Privacy Filter off, or
                // its review to auto-accept, for its own turns (§6.5).
                let callPrivacy = remoteReviewer ? req.osaurus_privacy.flatMap(VoiceCallPrivacy.init(rawValue:)) : nil
                // Who is driving the run when it isn't the owner, and — for a
                // shared agent set to Ask Me — how its `.ask` tools reach the
                // owner (docs/AGENT_ATTENTION.md).
                let participant: Participant? =
                    remoteReviewer ? nil : inboundRun.map { Participant.caller(from: $0.context) }
                let ownerRoute: OwnerApprovalRoute? = await MainActor.run {
                    guard let inboundRun, let participant,
                        let agent = AgentManager.shared.agent(for: agentId),
                        let policy = agent.sharedToolApproval, policy.mode == .askOwner
                    else { return nil }
                    let handle = inboundRun.handle
                    let modelName = model
                    return OwnerApprovalRoute(
                        agentId: agentId,
                        agentName: agent.name,
                        agentAddress: agent.agentAddress,
                        caller: participant,
                        workspaceId: inboundRun.context.workspaceId.isEmpty ? nil : inboundRun.context.workspaceId,
                        hostedSessionId: handle.taskId,
                        conversationKey: "\(inboundRun.externalKey)|\(agentId.uuidString)",
                        timeout: policy.effectiveTimeout,
                        onStatus: { status in
                            let write: @Sendable () -> Void = {
                                writerBound.value.writeOwnerApproval(
                                    status,
                                    model: modelName,
                                    responseId: responseId,
                                    created: created,
                                    context: ctx.value
                                )
                            }
                            if loop.inEventLoop { write() } else { loop.execute(write) }
                            Task { @MainActor in
                                InboundSharedRunBridge.shared.step(
                                    handle,
                                    status.phase != "waiting"
                                        ? L("Running…")
                                        : status.name == AskOwnerTool.toolName
                                            ? L("Waiting for your answer")
                                            : L("Waiting for you to approve \(status.name)")
                                )
                            }
                        }
                    )
                }
                let runResult = try await ChatExecutionContext.$currentParticipant
                    .withValue(participant) {
                    try await ChatExecutionContext.$ownerApprovalRoute
                    .withValue(ownerRoute) {
                    try await ChatExecutionContext.$isVoiceCall
                    .withValue(voiceCall) {
                    try await ChatExecutionContext.$voiceCallPrivacy
                    .withValue(callPrivacy) {
                    try await ChatExecutionContext.$hasRemoteReviewer
                    .withValue(remoteReviewer) {
                    try await ChatExecutionContext.$terminalReviewerSession
                    .withValue(terminalReviewerSession) {
                    try await ChatExecutionContext.$workspaceBillingContext
                    .withValue(workspaceBilling) {
                        try await ChatExecutionContext.$currentFolderRoot
                            .withValue(hostFolder?.url) {
                                try await ChatExecutionContext.$authenticatedHostFolderRoot
                                    .withValue(hostFolder?.url) {
                                        try await AgentToolLoop.run(
                                            policy: AgentLoopPolicy(
                                                maxIterations: maxIterations,
                                                stopOnToolRejection: false,
                                                dedupeNoticeEnabled: false,
                                                maxDataMovementSteps: min(16, maxIterations)
                                            ),
                                            state: taskState,
                                            hooks: hooks
                                        )
                                    }
                            }
                    }
                    }
                    }
                    }
                    }
                    }
                    }
                exitState = runResult.exit
                RemoteAgentRunLog.server(
                    "run loop done agent=\(agentId.uuidString) model=\(model) exit=\(String(describing: exitState))"
                )
                inboundOutcome.record(exit: exitState, cancelled: disconnected.value)
            } catch {
                if let commit = batchHistory.finish(runExit: "error") {
                    messages.append(contentsOf: commit.messages)
                    await mirrorNewMessages(messages)
                }
                keepUnsavedStepText()
                inboundOutcome.record(error: error, cancelled: disconnected.value)
                await releaseHostFolder()
                // Stopped, or a send the user declined in a privacy review,
                // is how a run is meant to end then: no error to log.
                if error is CancellationError {
                    RemoteAgentRunLog.server("run loop cancelled agent=\(agentId.uuidString) model=\(model)")
                } else {
                    RemoteAgentRunLog.serverError(
                        "run loop FAILED agent=\(agentId.uuidString) model=\(model) error=\(error.localizedDescription)"
                    )
                }
                // SSE response head was already written as 200 — the
                // failure surfaces as an in-band SSE error chunk. Log
                // the actual on-wire status (200) so dashboards don't
                // mis-attribute a delivered stream as a 500.
                hop {
                    writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: loggedResponseText.isEmpty ? nil : loggedResponseText,
                    responseStatus: 200,
                    startTime: logStartTime,
                    toolCalls: loggedToolCalls.isEmpty ? nil : loggedToolCalls,
                    errorMessage: error.localizedDescription
                )
                return
            }
            if let commit = batchHistory.finish(runExit: String(describing: exitState)) {
                messages.append(contentsOf: commit.messages)
                await mirrorNewMessages(messages)
            }
            // Stop can end the stream quietly, the loop then exiting cancelled;
            // a reply cut off by its length limit ends here too.
            keepUnsavedStepText()
            // Tools have finished executing (the loop is done); release the
            // host folder before streaming the tail so the gate isn't held
            // across the final prose write. Runs exactly once per request —
            // the catch path above returns after its own release.
            await releaseHostFolder()

            // Even fully-compacted history can't fit the window: the
            // driver ended the run before sending a doomed request.
            // Surface the distinct in-band SSE error (the 200 head is
            // already on the wire) instead of a silent stop.
            if exitState == .overBudget {
                hop {
                    writerBound.value.writeError(AgentToolLoop.overBudgetMessage, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: loggedResponseText.isEmpty ? nil : loggedResponseText,
                    responseStatus: 200,
                    startTime: logStartTime,
                    toolCalls: loggedToolCalls.isEmpty ? nil : loggedToolCalls,
                    errorMessage: AgentToolLoop.overBudgetMessage
                )
                return
            }

            if exitState == .emptyResponseExhausted {
                hop {
                    writerBound.value.writeError(AgentToolLoop.emptyToolTaskFallback, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: loggedResponseText.isEmpty ? nil : loggedResponseText,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: model,
                    toolCalls: loggedToolCalls.isEmpty ? nil : loggedToolCalls,
                    errorMessage: AgentToolLoop.emptyToolTaskFallback
                )
                return
            }
            if exitState == .lengthExhausted {
                hop {
                    writerBound.value.writeError(AgentToolLoop.lengthExhaustedFallback, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: loggedResponseText.isEmpty ? nil : loggedResponseText,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: model,
                    toolCalls: loggedToolCalls.isEmpty ? nil : loggedToolCalls,
                    errorMessage: AgentToolLoop.lengthExhaustedFallback
                )
                return
            }
            // If we exited via the iteration cap without producing a
            // final text turn (i.e. the last loop body still required
            // tools), stream a synthetic notice so the client sees a
            // reason instead of a silent stop.
            if exitState == .iterationCapReached {
                let notice =
                    "Tool-loop budget of \(maxIterations) iterations exhausted without a final answer."
                hop {
                    writerBound.value.writeContent(
                        notice,
                        model: model,
                        responseId: responseId,
                        created: created,
                        context: ctx.value
                    )
                }
                loggedResponseText += notice
            }
            // A successful `complete`/`clarify` intercept ended the run:
            // stream the parsed summary/question as the final content so
            // the stateless client gets the same terminal text a chat user
            // would see in the banner/prompt UI.
            if exitState == .endedBySurface, let text = interceptText, !text.isEmpty {
                hop {
                    writerBound.value.writeContent(
                        text,
                        model: model,
                        responseId: responseId,
                        created: created,
                        context: ctx.value
                    )
                }
                loggedResponseText += text
            }
            let finalUsage = runUsage
            let includeUsage = req.stream_options?.include_usage == true
            let returnedArtifacts = artifactRelay?.payload() ?? []
            hop {
                if !returnedArtifacts.isEmpty {
                    writerBound.value.writeArtifactsChunk(
                        returnedArtifacts,
                        model: model, responseId: responseId, created: created, context: ctx.value
                    )
                }
                writerBound.value.writeFinish(model, responseId: responseId, created: created, context: ctx.value)
                if includeUsage && finalUsage.hasCompleteTokenCounts {
                    writerBound.value.writeUsageChunk(
                        promptTokens: finalUsage.promptTokens,
                        completionTokens: finalUsage.completionTokens,
                        tokensPerSecond: finalUsage.tokensPerSecond,
                        cachedPromptTokens: finalUsage.cachedPromptTokens,
                        model: model, responseId: responseId, created: created, context: ctx.value
                    )
                }
                writerBound.value.writeEnd(ctx.value)
            }
            logSelf.logRequest(
                method: "POST",
                path: path,
                userAgent: logUserAgent,
                requestBody: logRequestBody,
                responseBody: loggedResponseText.isEmpty ? nil : loggedResponseText,
                responseStatus: 200,
                startTime: logStartTime,
                model: model,
                toolCalls: loggedToolCalls.isEmpty ? nil : loggedToolCalls
            )
        }
        // Stopped from the phone (§6.4): as if the client had hung up.
        detachedRun?.onStop {
            disconnected.value = true
            runTask.cancel()
        }
    }

    // MARK: - Phone runs that outlive their connection (§6.4)

    /// GET /runs/{id}/events?after=N — rejoin a phone run: the frames after
    /// the first N, then the rest live. Owner-only.
    /// GET /images/jobs/{id}/events?after=N — rejoin a phone's image job
    /// (docs/MOBILE_PROTOCOL.md §12.5): the events after the first N, the
    /// newest preview, then the rest live. Owner-only; gated to the Secure
    /// Channel with the other owner routes.
    private func handleImageJobEventsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard callerOwnsThisMac(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let components = path.split(separator: "/")
        guard components.count == 4, components[3] == "events",
            let job = DetachedPhoneRuns.images.run(id: String(components[2]))
        else {
            sendRunJSON(
                .notFound,
                #"{"error":"job_not_found"}"#,
                head: head,
                context: context,
                path: path,
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let after = Self.queryItems(from: head.uri)["after"].flatMap { Int($0) } ?? 0
        streamDetachedRun(
            job,
            after: after,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        )
    }

    private func handleRunEventsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard let scope = detachedRunScope(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        let components = path.split(separator: "/")
        guard components.count == 3, components[2] == "events",
            let run = DetachedPhoneRuns.shared.run(
                id: DetachedPhoneRuns.scopedId(String(components[1]), keyNonce: scope.keyNonce))
        else {
            sendRunJSON(
                .notFound,
                #"{"error":"run_not_found"}"#,
                head: head,
                context: context,
                path: path,
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let after = Self.queryItems(from: head.uri)["after"].flatMap { Int($0) } ?? 0
        streamDetachedRun(
            run,
            after: after,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        )
    }

    /// POST /runs/{id}/stop — the phone's Stop, now that its connection
    /// closing no longer stops the run. Owner-only.
    private func handleRunStopEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        guard let scope = detachedRunScope(context) else {
            sendOwnerOnlyForbidden(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
            return
        }
        if scope.keyNonce == nil,
            requiresOwnerChannel(head: head, context: context, path: path, startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let components = path.split(separator: "/")
        guard components.count == 3, components[2] == "stop",
            let run = DetachedPhoneRuns.shared.run(
                id: DetachedPhoneRuns.scopedId(String(components[1]), keyNonce: scope.keyNonce))
        else {
            sendRunJSON(
                .notFound,
                #"{"error":"run_not_found"}"#,
                head: head,
                context: context,
                path: path,
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        let wasRunning = run.stop()
        MobileConnectLog.hostedRun("run \(run.id) stop from the phone (was running=\(wasRunning))")
        sendRunJSON(
            .ok,
            wasRunning ? #"{"ok":true}"# : #"{"ok":true,"finished":true}"#,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        )
    }

    /// Streams a phone run's frames after the first `after`, then follows it
    /// live to its end. The run carries on if this connection drops too.
    private func streamDetachedRun(
        _ run: DetachedPhoneRun,
        after: Int,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let channel = context.channel
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let writer = SSEResponseWriter()
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        // Deliveries can arrive on the run's own loop; each hops here, in order.
        let follower = DetachedPhoneRun.Follower(
            frames: { frames in
                loop.execute {
                    guard channel.isActive else { return }
                    var buffer = channel.allocator.buffer(capacity: frames.reduce(0) { $0 + $1.utf8.count })
                    for frame in frames { buffer.writeString(frame) }
                    SSEResponseWriter.writeBackpressureAware(.body(.byteBuffer(buffer)), context: ctx.value)
                }
            },
            end: {
                loop.execute {
                    guard channel.isActive else { return }
                    writerBound.value.writeEnd(ctx.value)
                }
            }
        )
        // Nothing is delivered for `.gone`, and anything delivered now is
        // queued behind this call, so the head below still goes out first.
        guard case .following(let token) = run.follow(after: after, follower) else {
            sendRunJSON(
                .gone,
                #"{"error":"run_gone","message":"This run can no longer be replayed."}"#,
                head: head,
                context: context,
                path: path,
                startTime: startTime,
                userAgent: userAgent
            )
            return
        }
        MobileConnectLog.hostedRun("run \(run.id) followed from frame \(after) of \(run.frameCount)")
        writer.writeHeaders(context, extraHeaders: stateRef.value.corsHeaders)
        let keepalive = Self.startSSEKeepalive(writer: writerBound, channel: channel, loop: loop, ctx: ctx)
        channel.closeFuture.whenComplete { _ in
            keepalive.cancel()
            run.unfollow(token)
        }
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseStatus: 200,
            startTime: startTime
        )
    }

    private func sendRunJSON(
        _ status: HTTPResponseStatus,
        _ body: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: Int(status.code),
            startTime: startTime
        )
    }

    // MARK: - Dispatch & Task Endpoints

    nonisolated static func shouldBindExternalSurfaceForDispatch(isLoopback: Bool) -> Bool {
        !isLoopback
    }

    /// POST /agents/{identifier}/dispatch — dispatch work/chat task
    /// The identifier can be an agent UUID or a crypto address (0x...).
    private func handleDispatchEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        // Same hard-require as `/agents/{id}/run`: remote dispatch must be
        // end-to-end encrypted.
        if sendSecureChannelUpgradeRequiredIfNeeded(
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        // Extract identifier from path: /agents/{identifier}/dispatch
        let components = path.split(separator: "/")
        guard components.count >= 3 else {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: #"{"error":"invalid_agent","message":"Missing agent identifier in path"}"#
                )
            }
            return
        }
        let agentIdentifier = String(components[1])

        // Loopback callers (same machine, no auth) are allowed to dispatch to
        // the built-in agent so App Intents "Run Osaurus Agent" / "Ask Osaurus"
        // can drive it as a detached background task. Remote callers remain
        // blocked from the built-in agent.
        let isLoopback = isLoopbackConnection(context)
        // Capture the validated key's scope on the event loop; the resolution
        // below runs in a detached task that must not touch `stateRef`.
        let authedAudience = stateRef.value.authedAudience
        let authedScopeIsMaster = stateRef.value.authedScopeIsMaster
        let authedKeyNonce: String? = isLoopback ? nil : inboundConnectionInfo()?.accessKeyId

        runRequestTask(priority: .userInitiated) {
            // Workspace-minted keys are refused here: a detached dispatch has
            // no way to carry the workspace pool / caller attestation into
            // every router-billed step, nor to mirror the run for the owner's
            // Stop button — so it would run unbilled-to-pool and unattributed.
            // Teammate clients drive shared agents over `/agents/{id}/run`.
            if let nonce = authedKeyNonce,
                let record = await WorkspaceAgentAccessHost.shared.workspaceKeyRecord(forKeyNonce: nonce)
            {
                let message =
                    "Shared workspace agents cannot be dispatched as background tasks; use /agents/{id}/run."
                let bodyJSON = #"{"error":"workspace_dispatch_unsupported","message":"\#(message)"}"#
                await WorkspaceAuditLog.shared.recordScopeDenied(
                    keyNonce: nonce,
                    audience: record.agentAddressLower,
                    method: "POST",
                    path: path
                )
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: bodyJSON
                    )
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: requestBodyString,
                        responseStatus: 403,
                        startTime: logStartTime,
                        errorMessage: message
                    )
                }
                return
            }

            // Resolve identifier: try UUID first, then crypto address
            guard let agentId = await MainActor.run(body: { AgentManager.shared.resolveAgentId(agentIdentifier) })
            else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: #"{"error":"agent_not_found","message":"No agent found for the given identifier"}"#
                    )
                }
                return
            }

            // Confine agent-scoped keys to their own agent (relay/LAN paired
            // peers). Runs off the event loop, so use the captured scope.
            if let rejection = Self.agentScopeRejection(
                forAgentId: agentId,
                authedAudience: authedAudience,
                authedScopeIsMaster: authedScopeIsMaster
            ) {
                let bodyJSON = #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: bodyJSON
                    )
                    logSelf.logRequest(
                        method: "POST",
                        path: path,
                        userAgent: logUserAgent,
                        requestBody: requestBodyString,
                        responseStatus: 403,
                        startTime: logStartTime,
                        errorMessage: rejection.message
                    )
                }
                return
            }

            if !isLoopback,
                let rejection = Agent.rejectBuiltInForExternalSurface(
                    agentId,
                    source: "http/agents/dispatch"
                )
            {
                let bodyJSON =
                    #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .forbidden,
                        headers: headers,
                        body: bodyJSON
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: logUserAgent,
                    requestBody: requestBodyString,
                    responseStatus: 403,
                    startTime: logStartTime,
                    errorMessage: rejection.message
                )
                return
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let prompt = json["prompt"] as? String
            else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .badRequest,
                        headers: headers,
                        body: #"{"error":"invalid_request","message":"Missing required field: prompt"}"#
                    )
                }
                return
            }

            // Empty/whitespace prompts make `ChatSession.send` no-op, leaving
            // the dispatched task hanging in `.running` until the watchdog.
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .badRequest,
                        headers: headers,
                        body: #"{"error":"invalid_request","message":"Prompt is empty"}"#
                    )
                }
                return
            }

            let title = json["title"] as? String
            let requestId = UUID()
            let suppliedSessionKey =
                json["external_session_key"] as? String
                ?? json["session_id"] as? String
            // A caller-controlled reattachment key must never resolve another
            // credential's task before ownership is recorded below.
            let externalSessionKey = Self.dispatchSessionKey(
                suppliedSessionKey,
                audience: authedScopeIsMaster ? nil : authedAudience,
                keyNonce: authedKeyNonce
            )

            let request = DispatchRequest(
                id: requestId,
                prompt: prompt,
                agentId: agentId,
                title: title,
                showToast: true,
                source: .http,
                externalSessionKey: externalSessionKey,
                externalSurface: Self.shouldBindExternalSurfaceForDispatch(isLoopback: isLoopback)
            )

            let handle: DispatchHandle?
            if Self.shouldBindExternalSurfaceForDispatch(isLoopback: isLoopback) {
                handle = await ChatExecutionContext.$isExternalSurface.withValue(true) {
                    await BackgroundTaskManager.shared.dispatchChat(request)
                }
            } else {
                handle = await BackgroundTaskManager.shared.dispatchChat(request)
            }
            let responseBody: String
            let status: HTTPResponseStatus

            if let handle {
                // Use the resolved task id — when an `external_session_key`
                // matches an existing session the dispatcher reattaches and
                // reports the existing session's id rather than `requestId`.
                let resolvedId = handle.id.uuidString
                // Agent-scoped keys may only poll / cancel the tasks they
                // created (see `DispatchTaskOwnership`).
                if let authedAudience, !authedScopeIsMaster, let authedKeyNonce {
                    DispatchTaskOwnership.shared.record(taskId: handle.id, audience: authedAudience,
                        keyNonce: authedKeyNonce
                    )
                }
                let pollUrl = "/v1/tasks/\(resolvedId)"
                let resp: [String: Any] = ["id": resolvedId, "status": "running", "poll_url": pollUrl]
                responseBody =
                    (try? JSONSerialization.data(withJSONObject: resp, options: .osaurusCanonical))
                    .flatMap { String(decoding: $0, as: UTF8.self) }
                    ?? "{}"
                status = .accepted
            } else {
                responseBody =
                    #"{"error":"task_limit_reached","message":"Maximum concurrent background tasks reached"}"#
                status = .tooManyRequests
            }

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: responseBody
                )
            }
            logSelf.logRequest(
                method: "POST",
                path: path,
                userAgent: logUserAgent,
                requestBody: requestBodyString,
                responseBody: responseBody,
                responseStatus: Int(status.code),
                startTime: logStartTime
            )
        }
    }

    /// Confine agent-scoped keys to the background tasks they created. Sends a
    /// 403 and returns `true` when the caller may not act on `taskId`. Must run
    /// on the event loop (reads `stateRef`).
    private func sendTaskOwnershipRejectionIfNeeded(
        taskId: UUID,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) -> Bool {
        guard
            let rejection = DispatchTaskOwnership.shared.rejection(
                taskId: taskId,
                authedAudience: stateRef.value.authedAudience,
                authedScopeIsMaster: stateRef.value.authedScopeIsMaster,
                keyNonce: inboundConnectionInfo()?.accessKeyId
            )
        else { return false }
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        let body = #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
        sendResponse(
            context: context,
            version: head.version,
            status: .forbidden,
            headers: headers,
            body: body
        )
        logRequest(
            method: head.method.rawValue,
            path: path,
            userAgent: userAgent,
            requestBody: nil,
            responseBody: body,
            responseStatus: 403,
            startTime: startTime,
            errorMessage: rejection.message
        )
        let deniedAudience = stateRef.value.authedAudience ?? ""
        let deniedKeyNonce = inboundConnectionInfo()?.accessKeyId
        let method = head.method.rawValue
        Task.detached(priority: .utility) {
            await WorkspaceAuditLog.shared.recordScopeDenied(
                keyNonce: deniedKeyNonce,
                audience: deniedAudience,
                method: method,
                path: path
            )
        }
        return true
    }

    /// GET /tasks/{task_id} — poll task status
    private func handleTaskStatusEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        // Extract task_id from path: /tasks/{task_id}
        let components = path.split(separator: "/")
        guard components.count >= 2,
            let taskId = UUID(uuidString: String(components[1]))
        else {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: #"{"error":"invalid_task_id","message":"Invalid task UUID in path"}"#
                )
            }
            return
        }

        if sendTaskOwnershipRejectionIfNeeded(
            taskId: taskId,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }

        runRequestTask(priority: .userInitiated) {
            let (responseBody, found) = await MainActor.run {
                guard let state = BackgroundTaskManager.shared.taskState(for: taskId) else {
                    return (#"{"error":"not_found","message":"Task not found"}"#, false)
                }
                return (PluginHostContext.serializeTaskState(id: taskId, state: state), true)
            }

            let status: HTTPResponseStatus = found ? .ok : .notFound
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: status,
                    headers: headers,
                    body: responseBody
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: path,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: responseBody,
                responseStatus: Int(status.code),
                startTime: logStartTime
            )
        }
    }

    /// DELETE /tasks/{task_id} — cancel task
    private func handleTaskCancelEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        let components = path.split(separator: "/")
        guard components.count >= 2,
            let taskId = UUID(uuidString: String(components[1]))
        else {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: #"{"error":"invalid_task_id","message":"Invalid task UUID in path"}"#
                )
            }
            return
        }

        if sendTaskOwnershipRejectionIfNeeded(
            taskId: taskId,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }
        let cancelKeyNonce = inboundConnectionInfo()?.accessKeyId
        let cancelAudience = stateRef.value.authedAudience

        runRequestTask(priority: .userInitiated) {
            await MainActor.run {
                BackgroundTaskManager.shared.cancelTask(taskId)
            }
            await WorkspaceAuditLog.shared.recordTaskCancelled(
                taskId: taskId,
                keyNonce: cancelKeyNonce,
                audience: cancelAudience
            )

            hop {
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .noContent,
                    headers: cors,
                    body: ""
                )
            }
            logSelf.logRequest(
                method: "DELETE",
                path: path,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: nil,
                responseStatus: 204,
                startTime: logStartTime
            )
        }
    }

    /// POST /tasks/{task_id}/clarify — answer clarification
    private func handleTaskClarifyEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        path: String,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent

        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        // Extract task_id from path: /tasks/{task_id}/clarify
        let components = path.split(separator: "/")
        guard components.count >= 3,
            let taskId = UUID(uuidString: String(components[1]))
        else {
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: #"{"error":"invalid_task_id","message":"Invalid task UUID in path"}"#
                )
            }
            return
        }

        if sendTaskOwnershipRejectionIfNeeded(
            taskId: taskId,
            head: head,
            context: context,
            path: path,
            startTime: startTime,
            userAgent: userAgent
        ) {
            return
        }

        runRequestTask(priority: .userInitiated) {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let response = json["response"] as? String
            else {
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .badRequest,
                        headers: headers,
                        body: #"{"error":"invalid_request","message":"Missing required field: response"}"#
                    )
                }
                return
            }

            // Clarifications now happen inline in the chat window via the
            // `clarify` agent intercept — there is no out-of-band submit
            // channel for HTTP callers. Keep the URL routable (so old
            // callers don't 404) but return 410 Gone with a clear error.
            _ = taskId
            _ = response
            let responseBody =
                #"{"error":"not_supported","message":"clarify is no longer accepted over HTTP; the agent surfaces clarifications inline in the chat window"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .gone,
                    headers: headers,
                    body: responseBody
                )
            }
            logSelf.logRequest(
                method: "POST",
                path: path,
                userAgent: logUserAgent,
                requestBody: requestBodyString,
                responseBody: responseBody,
                responseStatus: 410,
                startTime: logStartTime
            )
        }
    }

    // MARK: - Embeddings

    private func handleDecisionModels(head: HTTPRequestHead, context: ChannelHandlerContext) {
        let hidden = Self.peerModelCatalogIsHidden(authedAudience: stateRef.value.authedAudience,
            authedScopeIsMaster: stateRef.value.authedScopeIsMaster, peerInferenceEnabled: peerInferenceEnabled)
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask {
            let models: [JSONValue] = hidden ? [] : ModelManager.discoverLocalModels().filter {
                $0.isDecision && ModelExposureStore.shared.isExposed(
                    id: DecisionService.exposureID(for: $0.id), kind: .local)
            }.map { model in
                .object(["id": .string(model.id), "object": .string("model"),
                    "capabilities": .array([.string("decision")]), "generates_text": .bool(false)])
            }
            let payload = JSONValue.object(["object": .string("list"), "data": .array(models)])
            let body = String(decoding: (try? JSONEncoder().encode(payload)) ?? Data(), as: UTF8.self)
            hop { self.sendResponse(context: ctx.value, version: head.version, status: .ok,
                headers: [("Content-Type", "application/json; charset=utf-8")] + cors, body: body) }
        }
    }

    private func handleSystemOne(head: HTTPRequestHead, context: ChannelHandlerContext,
        startTime: Date, userAgent: String?) {
        var buffer = stateRef.value.requestBodyBuffer
        let count = buffer?.readableBytes ?? 0
        let data = Data(buffer?.readBytes(length: count) ?? [])
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            do {
                let result = try await DecisionService.shared.respond(data: data)
                let body = String(decoding: result, as: UTF8.self)
                hop {
                    self.sendResponse(context: ctx.value, version: head.version, status: .ok,
                        headers: [("Content-Type", "application/json; charset=utf-8")] + cors, body: body)
                }
                self.logRequest(method: "POST", path: "/systemone", userAgent: userAgent,
                    requestBody: nil, responseBody: body,
                    responseStatus: 200, startTime: startTime)
            } catch {
                let payload = JSONValue.object(["error": .object(["type": .string("decision_error"),
                    "message": .string(error.localizedDescription)])])
                let body = String(decoding: (try? JSONEncoder().encode(payload)) ?? Data(), as: UTF8.self)
                hop {
                    self.sendResponse(context: ctx.value, version: head.version, status: .badRequest,
                        headers: [("Content-Type", "application/json; charset=utf-8")] + cors, body: body)
                }
                self.logRequest(method: "POST", path: "/systemone", userAgent: userAgent,
                    requestBody: nil, responseBody: body, responseStatus: 400, startTime: startTime,
                    errorMessage: error.localizedDescription)
            }
        }
    }

    private func handleEmbeddings(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        ollamaFormat: Bool
    ) {
        let logPath = ollamaFormat ? "/embed" : "/embeddings"

        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        guard let request = try? JSONDecoder().decode(EmbeddingRequest.self, from: data) else {
            let errorBody =
                ollamaFormat
                ? #"{"error":"invalid request body"}"#
                : #"{"error":{"message":"Invalid request body","type":"invalid_request_error","code":"invalid_body"}}"#
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: errorBody
            )
            logRequest(
                method: "POST",
                path: logPath,
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request body"
            )
            return
        }

        do {
            try EmbeddingService.validateAPIModel(request.model)
        } catch {
            let message = error.localizedDescription
            let unavailable: Bool
            if case EmbeddingService.APIModelError.unavailable = error { unavailable = true } else { unavailable = false }
            let payload: [String: Any] = ollamaFormat
                ? ["error": message]
                : ["error": [
                    "message": message,
                    "type": unavailable ? "server_error" : "invalid_request_error",
                    "param": "model",
                    "code": unavailable ? "embedding_model_unavailable" : "unsupported_embedding_model",
                ]]
            // Model IDs are caller-controlled; encode rather than interpolate
            // so quotes, newlines and backslashes remain valid JSON.
            let json = (try? JSONSerialization.data(withJSONObject: payload))
                .map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"error":"Unsupported embedding model"}"#
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            let status: HTTPResponseStatus = unavailable ? .serviceUnavailable : .badRequest
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: json)
            logRequest(
                method: "POST", path: logPath, userAgent: userAgent,
                requestBody: requestBodyString, responseBody: json, responseStatus: Int(status.code),
                startTime: startTime, errorMessage: message
            )
            return
        }

        let texts = request.input.texts
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString

        runRequestTask(priority: .userInitiated) {
            do {
                let embeddings = try await EmbeddingService.shared.embed(texts: texts)

                let json: String
                if ollamaFormat {
                    let response = OllamaEmbedResponse(model: EmbeddingService.modelName, embeddings: embeddings)
                    json =
                        (try? JSONEncoder.osaurusCanonical().encode(response)).map {
                            String(decoding: $0, as: UTF8.self)
                        } ?? "{}"
                } else {
                    let objects = embeddings.enumerated().map { OpenAIEmbeddingObject(embedding: $1, index: $0) }
                    let tokenCount = texts.reduce(0) { $0 + $1.split(separator: " ").count }
                    let response = OpenAIEmbeddingResponse(
                        data: objects,
                        model: EmbeddingService.modelName,
                        usage: OpenAIEmbeddingUsage(prompt_tokens: tokenCount, total_tokens: tokenCount)
                    )
                    json =
                        (try? JSONEncoder.osaurusCanonical().encode(response)).map {
                            String(decoding: $0, as: UTF8.self)
                        } ?? "{}"
                }

                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: json
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: EmbeddingService.modelName,
                    details: Self.embeddingActivityDetails(texts: texts, dimensions: embeddings.first?.count)
                )
            } catch {
                // Memory Safety refusals and load failures are the selected
                // model being unavailable, not a malformed request.
                let isProfileError = error is EmbeddingProfileError
                let status: HTTPResponseStatus = isProfileError ? .serviceUnavailable : .internalServerError
                let payload: [String: Any] =
                    ollamaFormat
                    ? ["error": error.localizedDescription]
                    : ["error": [
                        "message": error.localizedDescription,
                        "type": "server_error",
                        "code": isProfileError ? "embedding_model_unavailable" : "embedding_failed",
                    ]]
                let errorJson = (try? JSONSerialization.data(withJSONObject: payload))
                    .map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"error":"Embedding failed"}"#

                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: errorJson
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: logPath,
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: errorJson,
                    responseStatus: Int(status.code),
                    startTime: logStartTime,
                    model: EmbeddingService.modelName,
                    errorMessage: error.localizedDescription,
                    details: Self.embeddingActivityDetails(texts: texts, dimensions: nil)
                )
            }
        }
    }

    // MARK: - Image generation (/v1/images/*)

    private func requestBodyData() -> (data: Data, string: String?) {
        if let body = stateRef.value.requestBodyBuffer {
            var copy = body
            let bytes = copy.readBytes(length: copy.readableBytes) ?? []
            let data = Data(bytes)
            return (data, String(decoding: data, as: UTF8.self))
        }
        return (Data(), nil)
    }

    private func sendImageError(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        status: HTTPResponseStatus,
        message: String,
        path: String,
        startTime: Date,
        userAgent: String?,
        requestBody: String?
    ) {
        let body = #"{"error":{"message":"\#(Self.jsonEscape(message))","type":"invalid_request_error"}}"#
        var headers = [("Content-Type", "application/json; charset=utf-8")]
        headers.append(contentsOf: stateRef.value.corsHeaders)
        sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
        logRequest(
            method: "POST",
            path: path,
            userAgent: userAgent,
            requestBody: requestBody,
            responseStatus: Int(status.code),
            startTime: startTime,
            errorMessage: message
        )
    }

    private static func jsonEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Decode an image input field — a `data:` URI or raw base64 — into bytes
    /// the service can stage for the engine.
    static func decodeImageInput(_ value: String) -> Data? {
        if value.hasPrefix("data:") {
            guard let comma = value.firstIndex(of: ",") else { return nil }
            return Data(base64Encoded: String(value[value.index(after: comma)...]))
        }
        if value.hasPrefix("file://")
            || value.hasPrefix("http://")
            || value.hasPrefix("https://") {
            // API callers, including paired peers, must not make Osaurus read
            // local files or fetch URLs on their behalf.
            return nil
        }
        return Data(base64Encoded: value)
    }

    /// Decode an image that will leave the machine for a remote media
    /// provider. Unlike the local-engine helper, this intentionally rejects
    /// `file://` references so an API caller cannot turn Osaurus into a local
    /// file exfiltration proxy.
    static func decodeImageInputWithMIME(_ value: String) -> (data: Data, mimeType: String)? {
        if value.hasPrefix("data:") {
            guard
                let comma = value.firstIndex(of: ","),
                let semicolon = value[..<comma].firstIndex(of: ";"),
                value[value.index(after: semicolon) ..< comma].lowercased() == "base64"
            else { return nil }
            let mime = String(value[value.index(value.startIndex, offsetBy: 5) ..< semicolon]).lowercased()
            guard ["image/png", "image/jpeg", "image/webp"].contains(mime),
                let data = Data(base64Encoded: String(value[value.index(after: comma)...])),
                sniffedImageMIME(data) == mime
            else { return nil }
            return (data, mime)
        }
        guard !value.hasPrefix("file://"),
            !value.hasPrefix("http://"),
            !value.hasPrefix("https://"),
            let data = Data(base64Encoded: value),
            let mime = sniffedImageMIME(data)
        else { return nil }
        return (data, mime)
    }

    private static func sniffedImageMIME(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            return "image/png"
        }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
            return "image/jpeg"
        }
        if bytes.count >= 12,
            Array(bytes[0 ..< 4]) == Array("RIFF".utf8),
            Array(bytes[8 ..< 12]) == Array("WEBP".utf8)
        {
            return "image/webp"
        }
        return nil
    }

    private static func redactedMediaRequestBody(_ body: String?) -> String? {
        guard let body else { return nil }
        guard
            let data = body.data(using: .utf8),
            var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return body }
        if object["source_image"] != nil {
            object["source_image"] = "[REDACTED IMAGE]"
        }
        guard
            let redacted = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return body }
        return String(decoding: redacted, as: UTF8.self)
    }

    /// Resolve width/height from explicit fields or an OpenAI-style `WxH` size.
    static func resolveImageSize(size: String?, width: Int?, height: Int?) -> (Int?, Int?) {
        if let width, let height { return (width, height) }
        if let size {
            let parts = size.lowercased().split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) {
                return (w, h)
            }
        }
        return (width, height)
    }

    /// Clamp a caller-supplied image dimension to the same 256–1024 / multiple-of-16
    /// envelope the agent `image` tool enforces
    /// (`NativeImageTools.clampedDimension`). The public REST endpoints previously
    /// passed `width`/`height` through unclamped, so an oversized request could OOM
    /// or trip the GPU watchdog on the exclusive Metal lane.
    static func clampImageDimension(_ value: Int) -> Int {
        let bounded = min(1024, max(256, value))
        let rounded = (bounded / 16) * 16
        return max(256, rounded)
    }

    /// Clamp denoising steps to the advertised 1–50 range (mirrors the agent path).
    static func clampImageSteps(_ value: Int) -> Int { min(50, max(1, value)) }

    private static func imageOutputFormat(_ raw: String?) -> ImageOutputFormat {
        switch raw?.lowercased() {
        case "jpeg", "jpg": return .jpeg
        case "webp": return .webp
        default: return .png
        }
    }

    /// Build the per-image result object honoring `response_format`.
    private static func imageResult(for image: GeneratedImage, responseFormat: String) -> ImageResultDTO {
        if responseFormat == "b64_json", let data = try? Data(contentsOf: image.url) {
            return ImageResultDTO(url: nil, b64_json: data.base64EncodedString(), seed: image.seed, effective_parameters: image.effectiveParameters)
        }
        return ImageResultDTO(url: image.url.absoluteString, b64_json: nil, seed: image.seed, effective_parameters: image.effectiveParameters)
    }

    static func imageErrorStatus(message: String, hfAuth: Bool) -> HTTPResponseStatus {
        if hfAuth { return HTTPResponseStatus(statusCode: 402) }
        let m = message.lowercased()
        // The bridge's explicit request classification outranks explanatory
        // text such as "strength ... is not implemented" in its detail.
        if m.hasPrefix("invalid request:") { return .badRequest }
        if m == "image generation cancelled" { return .conflict }
        if m.contains("not found") { return .notFound }
        if m.contains("incomplete") { return .conflict }
        if m.contains("not implemented") { return .notImplemented }
        if m.contains("invalid request") || m.contains("wrong model kind") { return .badRequest }
        return .internalServerError
    }

    func handleImageModels(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        runRequestTask(priority: .userInitiated) {
            let models: [ImageModelInfo]
            do {
                models = try await ImageGenerationService.shared.availableModels()
            } catch {
                models = []
            }
            let dtos = models.map { m in
                ImageModelDTO(
                    id: m.id,
                    object: "model",
                    display_name: m.displayName,
                    kind: m.kind,
                    ready: m.ready,
                    quantization_bits: m.quantizationBits,
                    capabilities: ImageCapabilitiesDTO(
                        text_to_image: m.capabilities.textToImage,
                        image_edit: m.capabilities.imageEdit,
                        upscale: m.capabilities.upscale,
                        negative_prompt: m.capabilities.negativePrompt,
                        edit_negative_prompt: m.capabilities.editNegativePrompt,
                        edit_strength: m.capabilities.editStrength,
                        mask: m.capabilities.mask,
                        multiple_source_images: m.capabilities.multipleSourceImages,
                        lora: m.capabilities.lora
                    ),
                    defaults: ImageDefaultsDTO(
                        steps: m.defaultSteps,
                        guidance: m.defaultGuidance.map { Double($0) }
                    ),
                    limits: ImageHTTPParameterBuilder.limits(for: m),
                    blocked_reasons: m.blockedReasons
                )
            }
            let response = ImageModelsResponseDTO(object: "list", data: dtos)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"object":"list","data":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
            }
            logSelf.logRequest(
                method: "GET",
                path: "/images/models",
                userAgent: userAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime
            )
        }
    }

    func handleImageGenerations(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        let loggedBody = Self.redactedMediaRequestBody(bodyString)
        guard let req = try? JSONDecoder().decode(ImageGenerationRequestDTO.self, from: data) else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid request body",
                path: "/images/generations",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: loggedBody
            )
            return
        }
        let trimmedModel = req.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let configuredTarget = SubagentConfigurationStore.snapshot().defaultImageGenerationTarget
        let selectedTarget =
            req.target?.target()
            ?? (trimmedModel?.isEmpty == false
                ? MediaModelTarget(backend: .local, modelID: trimmedModel!)
                : configuredTarget)
        guard
            let selectedTarget,
            selectedTarget.isValid
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message:
                    "No image model specified and no default image generation model is configured (Settings → Model Defaults → Images & Video).",
                path: "/images/generations",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        if selectedTarget.backend != .local {
            do { try ImageHTTPParameterBuilder.validateRemoteBatch(req) }
            catch {
                sendImageError(head: head, context: context, status: .badRequest,
                    message: String(describing: error), path: "/images/generations",
                    startTime: startTime, userAgent: userAgent, requestBody: loggedBody)
                return
            }
            guard req.allow_remote_media_spend == true else {
                sendImageError(
                    head: head,
                    context: context,
                    status: .forbidden,
                    message:
                        "Remote image generation requires allow_remote_media_spend=true.",
                    path: "/images/generations",
                    startTime: startTime,
                    userAgent: userAgent,
                    requestBody: bodyString
                )
                return
            }
            // Into the Mac chat the phone named, as local images are; the same
            // owner-and-Secure-Channel rule applies.
            let remoteSession = phoneImageSession(
            req.osaurus_session_id,
            startsUnder: req.osaurus_create_session == true ? req.osaurus_agent_id : nil,
            context: context
        )
            if remoteSession != nil,
                requiresOwnerChannel(
                    head: head,
                    context: context,
                    path: "/images/generations",
                    startTime: startTime,
                    userAgent: userAgent
                )
            {
                return
            }
            // A billed job above all must not run twice for one dropped phone.
            let phoneJob = phoneImageJob(req.osaurus_job_id, streaming: req.stream ?? false, context: context)
            if case .follow(let job) = phoneJob {
                streamDetachedRun(
                    job, after: 0, head: head, context: context, path: "/images/generations",
                    startTime: startTime, userAgent: userAgent)
                return
            }
            handleRemoteImageGeneration(
                request: req,
                target: selectedTarget,
                sessionId: remoteSession,
                detached: phoneJob.started,
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        let modelId = selectedTarget.modelID
        let continuedSession = phoneImageSession(
            req.osaurus_session_id,
            startsUnder: req.osaurus_create_session == true ? req.osaurus_agent_id : nil,
            context: context
        )
        if continuedSession != nil,
            requiresOwnerChannel(
                head: head, context: context, path: "/images/generations", startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let phoneJob = phoneImageJob(req.osaurus_job_id, streaming: req.stream ?? false, context: context)
        if case .follow(let job) = phoneJob {
            streamDetachedRun(
                job, after: 0, head: head, context: context, path: "/images/generations",
                startTime: startTime, userAgent: userAgent)
            return
        }
        let jobID = phoneJob.started?.id ?? Self.shortId(prefix: "img")
        runImageJob(
            head: head,
            context: context,
            startTime: startTime,
            userAgent: userAgent,
            path: "/images/generations",
            requestBody: bodyString,
            streaming: req.stream ?? false,
            responseFormat: req.response_format ?? "url",
            jobID: jobID,
            onCompleted: Self.imageSessionAppender(
                continuedSession, prompt: req.prompt, sourceImages: [], model: modelId),
            detached: phoneJob.started
        ) { await ImageGenerationService.shared.generateHTTP(req, modelID: modelId, jobID: jobID) }
    }

    /// A job the owner's phone named with `osaurus_job_id` over the Secure
    /// Channel (docs/MOBILE_PROTOCOL.md §12.5): it outlives the connection, and
    /// the phone rejoins it at `GET /images/jobs/{id}/events`. `follow` is the
    /// same id while that job is live: the phone sent the request again (its
    /// other route, having heard nothing), so it follows rather than start a
    /// second, possibly billed, job.
    private enum PhoneImageJob {
        case none
        case new(DetachedPhoneRun)
        case follow(DetachedPhoneRun)

        var started: DetachedPhoneRun? {
            if case .new(let job) = self { return job }
            return nil
        }
    }

    private func phoneImageJob(_ id: String?, streaming: Bool, context: ChannelHandlerContext) -> PhoneImageJob {
        guard streaming, let id, DetachedPhoneRuns.isValidId(id), callerOwnsThisMac(context),
            stateRef.value.isSecureChannel
        else { return .none }
        let (job, isNew) = DetachedPhoneRuns.images.begin(id: id, followFinished: true)
        return isNew ? .new(job) : .follow(job)
    }

    /// The Mac chat an owner's phone named with `osaurus_session_id` on an
    /// image request (docs/MOBILE_PROTOCOL.md §12.5); nil for anyone else.
    /// `startsUnder` is the agent of a chat the phone starts with this image
    /// (§14.5): the exchange then creates it.
    private func phoneImageSession(
        _ raw: String?,
        startsUnder agentRaw: String? = nil,
        context: ChannelHandlerContext
    ) -> UUID? {
        guard let raw, let id = UUID(uuidString: raw), callerOwnsThisMac(context) else { return nil }
        if let agentRaw, let agentId = UUID(uuidString: agentRaw) {
            let keyNonce = inboundConnectionInfo()?.accessKeyId
            Task { @MainActor in
                RemoteSessionContinuation.notePhoneImageChat(id, agentId: agentId, keyNonce: keyNonce)
            }
        }
        return id
    }

    /// Appends the finished exchange to `sessionId`, when there is one. In
    /// the background, as a chat run's turns are: the append waits out a
    /// reply the Mac is streaming in that chat, which must not hold the
    /// image back from the phone.
    private static func imageSessionAppender(
        _ sessionId: UUID?,
        prompt: String,
        sourceImages: [Data],
        model: String
    ) -> (@Sendable ([GeneratedImage]) async -> Void)? {
        guard let sessionId else { return nil }
        return { images in
            let urls = images.map(\.url)
            Task { @MainActor in
                await RemoteSessionContinuation.appendImageExchange(
                    prompt: prompt,
                    sourceImages: sourceImages,
                    generated: urls,
                    to: sessionId,
                    model: model
                )
            }
        }
    }

    private func handleRemoteImageGeneration(
        request req: ImageGenerationRequestDTO,
        target: MediaModelTarget,
        sessionId: UUID? = nil,
        detached: DetachedPhoneRun? = nil,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBody: String?
    ) {
        let (width, height) = Self.resolveImageSize(
            size: req.size,
            width: req.width,
            height: req.height
        )
        let request = MediaImageGenerationRequest(
            target: target,
            prompt: req.prompt,
            negativePrompt: req.negative_prompt,
            width: width,
            height: height,
            aspectRatio: req.aspect_ratio,
            resolution: req.resolution,
            quality: req.quality,
            background: req.background,
            task: req.task,
            thinkingLevel: req.thinking_level,
            steps: req.steps,
            guidance: req.guidance,
            seed: req.seed.flatMap(Int.init(exactly:)),
            count: min(4, max(1, req.n ?? 1)),
            format: Self.imageOutputFormat(req.output_format),
            turbo: req.turbo,
            promptOptimizer: req.prompt_optimizer,
            aigcWatermark: req.aigc_watermark,
            creativity: req.creativity,
            intensity: req.intensity,
            complexity: req.complexity,
            movement: req.movement,
            styleReferences: req.style_references ?? []
        )
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        // Into the Mac chat the phone named, once the images are in.
        let appendToChat: @Sendable ([URL]) -> Void = { urls in
            guard let sessionId else { return }
            let prompt = req.prompt
            let model = target.modelID
            Task { @MainActor in
                await RemoteSessionContinuation.appendImageExchange(
                    prompt: prompt,
                    sourceImages: [],
                    generated: urls,
                    to: sessionId,
                    model: model
                )
            }
        }
        // A provider call doesn't stream, but a client that asked for SSE
        // (the phone) still gets its answer as SSE: a `completed` or `error`
        // event once the provider is done.
        if req.stream == true {
            let writer = NIOLoopBound(SSEResponseWriter(), eventLoop: loop)
            writer.value.recorder = detached
            // Detached: keeps going, and recording, once the phone is gone.
            let write: (@escaping @Sendable () -> Void) -> Void =
                detached == nil ? hop : { block in loop.inEventLoop ? block() : loop.execute { block() } }
            write { writer.value.writeHeaders(ctx.value, extraHeaders: cors) }
            func emit(_ event: ImageStreamEventDTO) {
                let json =
                    (try? JSONEncoder.osaurusCanonical().encode(event))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                write { writer.value.writeRawJSONData(json, context: ctx.value) }
            }
            let jobID = detached?.id ?? Self.shortId(prefix: "img")
            let task = runRequestTask(priority: .userInitiated, outlivesConnection: detached != nil) {
                // However the task leaves, the stream ends and a detached job
                // finishes; queued behind the events, as the same hop.
                defer { write { writer.value.writeEnd(ctx.value) } }
                var status = 200
                do {
                    let generated = try await MediaGenerationCoordinator.shared.generateImage(request)
                    guard !generated.isEmpty else { throw MediaGenerationError.invalidResponse }
                    appendToChat(generated.map(\.url))
                    let results = try generated.map { media in
                        ImageResultDTO(
                            url: nil,
                            b64_json: try Data(contentsOf: media.url).base64EncodedString(),
                            seed: req.seed ?? 0
                        )
                    }
                    emit(ImageStreamEventDTO(type: "completed", job_id: jobID, images: results))
                } catch where Task.isCancelled {
                    // Stopped (`/images/cancel`): said as the local path says it.
                    status = 499
                    emit(ImageStreamEventDTO(type: "cancelled", job_id: jobID))
                } catch {
                    status = Int(Self.mediaErrorStatus(error).code)
                    emit(ImageStreamEventDTO(type: "error", job_id: jobID, message: error.localizedDescription))
                }
                self.logRequest(
                    method: "POST",
                    path: "/images/generations",
                    userAgent: userAgent,
                    requestBody: requestBody,
                    responseBody: "[stream]",
                    responseStatus: status,
                    startTime: startTime,
                    model: target.modelID
                )
            }
            // Stop (`/images/cancel` with the phone's job id) ends the wait.
            detached?.onStop { task.cancel() }
            return
        }
        runRequestTask(priority: .userInitiated) {
            do {
                let generated = try await MediaGenerationCoordinator.shared.generateImage(request)
                guard !generated.isEmpty else {
                    throw MediaGenerationError.invalidResponse
                }
                appendToChat(generated.map(\.url))
                let results = try generated.map { media -> ImageResultDTO in
                    if req.response_format == "b64_json" {
                        let bytes = try Data(contentsOf: media.url)
                        return ImageResultDTO(
                            url: nil,
                            b64_json: bytes.base64EncodedString(),
                            seed: req.seed ?? 0
                        )
                    }
                    return ImageResultDTO(
                        url: media.url.absoluteString,
                        b64_json: nil,
                        seed: req.seed ?? 0
                    )
                }
                let response = ImagesResponseDTO(
                    created: Int(Date().timeIntervalSince1970),
                    data: results
                )
                let json = String(
                    decoding: try JSONEncoder.osaurusCanonical().encode(response),
                    as: UTF8.self
                )
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: json
                    )
                }
                self.logRequest(
                    method: "POST",
                    path: "/images/generations",
                    userAgent: userAgent,
                    requestBody: requestBody,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime,
                    model: target.modelID,
                    details: Self.mediaActivityDetails(
                        kind: "image", operation: "generate", backend: target.backend,
                        count: generated.count, width: width, height: height,
                        aspect: req.aspect_ratio, resolution: req.resolution)
                )
            } catch {
                let status = Self.mediaErrorStatus(error)
                hop {
                    self.sendImageError(
                        head: head,
                        context: ctx.value,
                        status: status,
                        message: error.localizedDescription,
                        path: "/images/generations",
                        startTime: startTime,
                        userAgent: userAgent,
                        requestBody: requestBody
                    )
                }
            }
        }
    }

    func handleVideoModels(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let models = await MediaGenerationCoordinator.shared.allVideoModels()
            let response = VideoModelsResponseDTO(
                object: "list",
                data: models.map(VideoModelDTO.init)
            )
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"object":"list","data":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            self.logRequest(
                method: "GET",
                path: "/videos/models",
                userAgent: userAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime
            )
        }
    }

    func handleVideoCancel(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        guard let dto = try? JSONDecoder().decode(VideoCancelRequestDTO.self, from: data),
            let jobID = UUID(uuidString: dto.job_id.trimmingCharacters(in: .whitespacesAndNewlines))
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "A valid video job_id UUID is required",
                path: "/videos/cancel",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            let cancelled = await MediaGenerationCoordinator.shared.cancelVideoJob(id: jobID)
            guard cancelled else {
                hop {
                    self.sendImageError(
                        head: head,
                        context: ctx.value,
                        status: .notFound,
                        message: "Video job not found",
                        path: "/videos/cancel",
                        startTime: startTime,
                        userAgent: userAgent,
                        requestBody: bodyString
                    )
                }
                return
            }
            let response = VideoCancelResponseDTO(job_id: jobID.uuidString.lowercased(), cancelled: true)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"cancelled":true}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            self.logRequest(
                method: "POST",
                path: "/videos/cancel",
                userAgent: userAgent,
                requestBody: bodyString,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime
            )
        }
    }

    func handleVideoQuote(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        let loggedBody = Self.redactedMediaRequestBody(bodyString)
        guard
            let dto = try? JSONDecoder().decode(VideoGenerationRequestDTO.self, from: data),
            let request = dto.request()
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid video request or target",
                path: "/videos/quote",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            do {
                let quote = try await MediaGenerationCoordinator.shared.quoteVideo(request)
                let receipt = await MediaQuoteStore.shared.issue(for: request, quote: quote)
                let response = VideoQuoteResponseDTO(
                    quote_usd: quote.usd,
                    quote_token: receipt.token,
                    expires_at: ISO8601DateFormatter().string(from: receipt.expiresAt)
                )
                let json = String(
                    decoding: try JSONEncoder.osaurusCanonical().encode(response),
                    as: UTF8.self
                )
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: json
                    )
                }
                self.logRequest(
                    method: "POST",
                    path: "/videos/quote",
                    userAgent: userAgent,
                    requestBody: loggedBody,
                    responseBody: json,
                    responseStatus: 200,
                    startTime: startTime,
                    model: request.target.modelID,
                    details: Self.mediaActivityDetails(
                        kind: "video", operation: "quote", backend: request.target.backend,
                        count: nil, width: nil, height: nil,
                        aspect: request.aspectRatio, resolution: request.resolution,
                        extra: ["duration": request.duration, "quote_usd": String(format: "%.4f", quote.usd)])
                )
            } catch {
                let status = Self.mediaErrorStatus(error)
                hop {
                    self.sendImageError(
                        head: head,
                        context: ctx.value,
                        status: status,
                        message: error.localizedDescription,
                        path: "/videos/quote",
                        startTime: startTime,
                        userAgent: userAgent,
                        requestBody: loggedBody
                    )
                }
            }
        }
    }

    func handleVideoGeneration(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        let loggedBody = Self.redactedMediaRequestBody(bodyString)
        guard
            let dto = try? JSONDecoder().decode(VideoGenerationRequestDTO.self, from: data),
            let request = dto.request(),
            let quoteToken = dto.quote_token?.trimmingCharacters(in: .whitespacesAndNewlines),
            !quoteToken.isEmpty
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "A valid target and prior quote_token are required",
                path: "/videos/generations",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: loggedBody
            )
            return
        }
        guard request.target.backend == .local || dto.allow_remote_media_spend == true else {
            sendImageError(
                head: head,
                context: context,
                status: .forbidden,
                message: "Remote video generation requires allow_remote_media_spend=true.",
                path: "/videos/generations",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: loggedBody
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            do {
                let approvedQuote = try await MediaQuoteStore.shared.consume(
                    token: quoteToken,
                    for: request
                )
                let job = try await MediaGenerationCoordinator.shared.queueVideo(
                    request,
                    approvedQuote: approvedQuote
                )
                let response = VideoJobResponseDTO(job)
                let json = String(
                    decoding: try JSONEncoder.osaurusCanonical().encode(response),
                    as: UTF8.self
                )
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .accepted,
                        headers: headers,
                        body: json
                    )
                }
                self.logRequest(
                    method: "POST",
                    path: "/videos/generations",
                    userAgent: userAgent,
                    requestBody: loggedBody,
                    responseBody: json,
                    responseStatus: 202,
                    startTime: startTime,
                    model: request.target.modelID,
                    details: Self.mediaActivityDetails(
                        kind: "video", operation: "generate", backend: request.target.backend,
                        count: 1, width: nil, height: nil,
                        aspect: request.aspectRatio, resolution: request.resolution,
                        extra: ["duration": request.duration, "job_id": job.id.uuidString])
                )
            } catch {
                let status = Self.mediaErrorStatus(error)
                hop {
                    self.sendImageError(
                        head: head,
                        context: ctx.value,
                        status: status,
                        message: error.localizedDescription,
                        path: "/videos/generations",
                        startTime: startTime,
                        userAgent: userAgent,
                        requestBody: loggedBody
                    )
                }
            }
        }
    }

    func handleVideoJob(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let rawID = String(path.dropFirst("/videos/jobs/".count))
        guard !rawID.contains("/"), let id = UUID(uuidString: rawID) else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid video job id",
                path: path,
                startTime: startTime,
                userAgent: userAgent,
                requestBody: nil
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        runRequestTask(priority: .userInitiated) {
            guard let job = await MediaGenerationCoordinator.shared.videoJob(id: id) else {
                hop {
                    self.sendImageError(
                        head: head,
                        context: ctx.value,
                        status: .notFound,
                        message: "Video job not found",
                        path: path,
                        startTime: startTime,
                        userAgent: userAgent,
                        requestBody: nil
                    )
                }
                return
            }
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(VideoJobResponseDTO(job)))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            self.logRequest(
                method: "GET",
                path: path,
                userAgent: userAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime
            )
        }
    }

    func handleVideoContent(
        path: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let prefix = "/videos/jobs/"
        let suffix = "/content"
        let rawID = String(path.dropFirst(prefix.count).dropLast(suffix.count))
        guard !rawID.contains("/"), let id = UUID(uuidString: rawID) else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid video job id",
                path: path,
                startTime: startTime,
                userAgent: userAgent,
                requestBody: nil
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        runRequestTask(priority: .userInitiated) {
            guard let job = await MediaGenerationCoordinator.shared.videoJob(id: id) else {
                self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctx,
                    version: head.version,
                    status: .notFound,
                    message: "Video job not found",
                    corsHeaders: cors,
                    startTime: startTime,
                    method: "GET",
                    path: path,
                    userAgent: userAgent
                )
                return
            }
            guard job.state == .completed, let output = job.outputURL else {
                self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctx,
                    version: head.version,
                    status: .conflict,
                    message: "Video content is not available yet",
                    corsHeaders: cors,
                    startTime: startTime,
                    method: "GET",
                    path: path,
                    userAgent: userAgent
                )
                return
            }
            do {
                let data = try Data(contentsOf: output, options: .mappedIfSafe)
                self.sendBinaryPluginResponse(
                    loop: loop,
                    ctxBound: ctx,
                    version: head.version,
                    status: .ok,
                    headers: [("Content-Type", "video/mp4")] + cors,
                    body: data,
                    startTime: startTime,
                    method: "GET",
                    path: path,
                    userAgent: userAgent
                )
            } catch {
                self.sendPluginErrorFromTask(
                    loop: loop,
                    ctxBound: ctx,
                    version: head.version,
                    status: .internalServerError,
                    message: "Stored video content is unavailable",
                    corsHeaders: cors,
                    startTime: startTime,
                    method: "GET",
                    path: path,
                    userAgent: userAgent
                )
            }
        }
    }

    private static func mediaErrorStatus(_ error: Error) -> HTTPResponseStatus {
        guard let media = error as? MediaGenerationError else {
            return .internalServerError
        }
        switch media {
        case .authenticationRequired: return .unauthorized
        case .insufficientFunds: return HTTPResponseStatus(statusCode: 402)
        case .contentPolicy, .invalidRequest, .invalidTarget: return .badRequest
        case .regionRestricted: return .forbidden
        case .providerUnavailable, .modelUnavailable: return .notFound
        case .queuedJobContinues: return .accepted
        case .unsupported: return .notImplemented
        case .server(let status, _): return HTTPResponseStatus(statusCode: status)
        case .invalidResponse, .transport: return .badGateway
        }
    }

    func handleImageEdits(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        guard let req = try? JSONDecoder().decode(ImageEditRequestDTO.self, from: data) else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid request body",
                path: "/images/edits",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        // Prefer the ordered `images` list; fall back to the single `image`.
        let rawSources = req.images ?? [req.image].compactMap { $0 }
        // Keep every position until actual bundle metadata chooses its policy.
        // Older families preserve legacy compactMap; Q21 rejects any bad entry.
        let decodedSources = rawSources.map { Self.decodeImageInput($0) }
        let sources = decodedSources.compactMap { $0 }
        guard !sources.isEmpty else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "edit requires a source image",
                path: "/images/edits",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        // No model exposes a real mask path today — reject masks up front.
        if req.mask != nil {
            sendImageError(
                head: head,
                context: context,
                status: .notImplemented,
                message: "mask editing is not supported by this model",
                path: "/images/edits",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        // If the caller explicitly targeted a remote provider (MiniMax H3, Krea,
        // Gemini, Venice, Osaurus Cloud), route through MediaGenerationCoordinator
        // with the decoded source reference images instead of the local-only edit path.
        if let remoteTarget = req.target?.target(), remoteTarget.backend != .local {
            guard req.allow_remote_media_spend == true else {
                sendImageError(
                    head: head,
                    context: context,
                    status: .forbidden,
                    message: "Remote image editing requires allow_remote_media_spend=true.",
                    path: "/images/edits",
                    startTime: startTime,
                    userAgent: userAgent,
                    requestBody: bodyString
                )
                return
            }
            let (width, height) = Self.resolveImageSize(size: req.size, width: req.width, height: req.height)
            let mediaSources: [MediaSourceImage] = sources.map { bytes in
                let format = (try? MediaFileValidation.detectImageFormat(bytes)) ?? .png
                return MediaSourceImage(data: bytes, mimeType: "image/\(format.rawValue)")
            }
            let editRequest = MediaImageGenerationRequest(
                target: remoteTarget,
                prompt: req.prompt,
                negativePrompt: req.negative_prompt,
                width: width,
                height: height,
                aspectRatio: req.aspect_ratio,
                resolution: req.resolution,
                quality: req.quality,
                background: req.background,
                task: req.task,
                thinkingLevel: req.thinking_level,
                sourceImages: mediaSources,
                steps: req.steps,
                guidance: req.guidance,
                seed: req.seed.flatMap(Int.init(exactly:)),
                count: 1,
                format: Self.imageOutputFormat(req.output_format),
                turbo: req.turbo,
                strength: req.strength,
                promptOptimizer: req.prompt_optimizer,
                aigcWatermark: req.aigc_watermark,
                creativity: req.creativity,
                intensity: req.intensity,
                complexity: req.complexity,
                movement: req.movement,
                styleReferences: req.style_references ?? []
            )
            let cors = stateRef.value.corsHeaders
            let loop = context.eventLoop
            let ctx = NIOLoopBound(context, eventLoop: loop)
            let hop = Self.makeHop(channel: context.channel, loop: loop)
            runRequestTask(priority: .userInitiated) {
                do {
                    let generated = try await MediaGenerationCoordinator.shared.generateImage(editRequest)
                    guard !generated.isEmpty else { throw MediaGenerationError.invalidResponse }
                    let results = try generated.map { media -> ImageResultDTO in
                        if req.response_format == "b64_json" {
                            let bytes = try Data(contentsOf: media.url)
                            return ImageResultDTO(
                                url: nil,
                                b64_json: bytes.base64EncodedString(),
                                seed: req.seed ?? 0
                            )
                        }
                        return ImageResultDTO(
                            url: media.url.absoluteString,
                            b64_json: nil,
                            seed: req.seed ?? 0
                        )
                    }
                    let response = ImagesResponseDTO(
                        created: Int(Date().timeIntervalSince1970),
                        data: results
                    )
                    let json = String(
                        decoding: try JSONEncoder.osaurusCanonical().encode(response),
                        as: UTF8.self
                    )
                    hop {
                        var headers = [("Content-Type", "application/json; charset=utf-8")]
                        headers.append(contentsOf: cors)
                        self.sendResponse(
                            context: ctx.value,
                            version: head.version,
                            status: .ok,
                            headers: headers,
                            body: json
                        )
                    }
                    self.logRequest(
                        method: "POST",
                        path: "/images/edits",
                        userAgent: userAgent,
                        requestBody: bodyString,
                        responseBody: json,
                        responseStatus: 200,
                        startTime: startTime,
                        model: remoteTarget.modelID,
                        details: Self.mediaActivityDetails(
                            kind: "image", operation: "edit", backend: remoteTarget.backend,
                            count: generated.count, width: width, height: height,
                            aspect: req.aspect_ratio, resolution: req.resolution,
                            extra: ["source_images": String(mediaSources.count)])
                    )
                } catch {
                    let status = Self.mediaErrorStatus(error)
                    hop {
                        self.sendImageError(
                            head: head,
                            context: ctx.value,
                            status: status,
                            message: error.localizedDescription,
                            path: "/images/edits",
                            startTime: startTime,
                            userAgent: userAgent,
                            requestBody: bodyString
                        )
                    }
                }
            }
            return
        }
        // Resolve the model: explicit request value wins; otherwise fall back to
        // the configured default edit model (Settings → Agent Delegation),
        // matching the agent `image` tool (edit mode).
        let trimmedEditModel = req.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            let editModelId =
                (trimmedEditModel?.isEmpty == false ? trimmedEditModel : nil)
                    ?? SubagentConfigurationStore.snapshot().defaultImageEditModelId,
            !editModelId.isEmpty
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message:
                    "No image model specified and no default image edit model is configured (Settings → Model Defaults → Images & Video).",
                path: "/images/edits",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        let continuedSession = phoneImageSession(
            req.osaurus_session_id,
            startsUnder: req.osaurus_create_session == true ? req.osaurus_agent_id : nil,
            context: context
        )
        if continuedSession != nil,
            requiresOwnerChannel(
                head: head, context: context, path: "/images/edits", startTime: startTime, userAgent: userAgent)
        {
            return
        }
        let phoneJob = phoneImageJob(req.osaurus_job_id, streaming: req.stream ?? false, context: context)
        if case .follow(let job) = phoneJob {
            streamDetachedRun(
                job, after: 0, head: head, context: context, path: "/images/edits",
                startTime: startTime, userAgent: userAgent)
            return
        }
        let jobID = phoneJob.started?.id ?? Self.shortId(prefix: "img")
        runImageJob(
            head: head,
            context: context,
            startTime: startTime,
            userAgent: userAgent,
            path: "/images/edits",
            requestBody: bodyString,
            streaming: req.stream ?? false,
            responseFormat: req.response_format ?? "url",
            jobID: jobID,
            model: editModelId,
            activityDetails: Self.mediaActivityDetails(
                kind: "image", operation: "edit", backend: .local,
                count: nil, width: nil, height: nil,
                aspect: nil, resolution: nil,
                extra: ["source_images": String(rawSources.count), "job_id": jobID]),
            onCompleted: Self.imageSessionAppender(
                continuedSession, prompt: req.prompt, sourceImages: sources, model: editModelId),
            detached: phoneJob.started
        ) {
            await ImageGenerationService.shared.editHTTP(req, modelID: editModelId,
                decodedSources: decodedSources, jobID: jobID)
        }
    }

    func handleImageUpscale(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        guard let req = try? JSONDecoder().decode(ImageUpscaleRequestDTO.self, from: data),
            let source = Self.decodeImageInput(req.image)
        else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid request body",
                path: "/images/upscale",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        if let format = req.output_format,
           !["png", "jpeg", "jpg", "webp"].contains(format.lowercased()) {
            sendImageError(head: head, context: context, status: .badRequest,
                message: "Invalid output_format: use png, jpeg, jpg or webp as supported by the model",
                path: "/images/upscale", startTime: startTime, userAgent: userAgent, requestBody: bodyString)
            return
        }
        let params = ImageUpscaleParameters(
            model: req.model,
            sourceImage: source,
            scale: req.scale ?? 4,
            steps: req.steps,
            seed: req.seed,
            outputFormat: Self.imageOutputFormat(req.output_format)
        )
        let jobID = Self.shortId(prefix: "img")
        runImageJob(
            head: head,
            context: context,
            startTime: startTime,
            userAgent: userAgent,
            path: "/images/upscale",
            requestBody: bodyString,
            streaming: req.stream ?? false,
            responseFormat: req.response_format ?? "url",
            jobID: jobID,
            model: req.model,
            activityDetails: Self.mediaActivityDetails(
                kind: "image", operation: "upscale", backend: .local,
                count: nil, width: nil, height: nil, aspect: nil, resolution: nil,
                extra: ["scale": String(params.scale), "job_id": jobID])
        ) { ImageHTTPPreparedJob(stream: await ImageGenerationService.shared.upscale(params, jobID: jobID)) }
    }

    func handleImageCancel(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let (data, bodyString) = requestBodyData()
        guard let req = try? JSONDecoder().decode(ImageCancelRequestDTO.self, from: data) else {
            sendImageError(
                head: head,
                context: context,
                status: .badRequest,
                message: "Invalid request body",
                path: "/images/cancel",
                startTime: startTime,
                userAgent: userAgent,
                requestBody: bodyString
            )
            return
        }
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        // A phone's job is the owner's: only the owner, through the Secure
        // Channel as when it started it, may stop it.
        let phoneJob = DetachedPhoneRuns.images.run(id: req.job_id)
        let mayStop = phoneJob == nil || (callerOwnsThisMac(context) && stateRef.value.isSecureChannel)
        let logSelf = self
        runRequestTask(priority: .userInitiated) {
            if mayStop {
                await ImageGenerationService.shared.cancel(jobID: req.job_id)
                // A cloud job stops through its own handler.
                phoneJob?.stop()
            }
            let json = #"{"type":"cancelled","job_id":"\#(Self.jsonEscape(req.job_id))"}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
            }
            logSelf.logRequest(
                method: "POST",
                path: "/images/cancel",
                userAgent: userAgent,
                requestBody: bodyString,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime
            )
        }
    }

    /// Shared driver for the three image endpoints: streams SSE progress when
    /// `streaming`, otherwise buffers to a single OpenAI-shaped JSON response.
    private func runImageJob(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        path: String,
        requestBody: String?,
        streaming: Bool,
        responseFormat: String,
        jobID: String,
        model: String? = nil,
        activityDetails: [String: String] = [:],
        onCompleted: (@Sendable ([GeneratedImage]) async -> Void)? = nil,
        detached: DetachedPhoneRun? = nil,
        build: @escaping @Sendable () async -> ImageHTTPPreparedJob
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self

        if streaming {
            // The writer is confined to the event loop; wrap it in a
            // NIOLoopBound so it can cross into the `@Sendable` hop closures
            // (same pattern as the chat SSE path).
            let writer = NIOLoopBound(SSEResponseWriter(), eventLoop: loop)
            writer.value.recorder = detached
            // A detached job keeps writing once the phone is gone: its frames
            // go to the recorder, and the writes no-op on the dead channel.
            let write: (@escaping @Sendable () -> Void) -> Void =
                detached == nil ? hop : { block in loop.inEventLoop ? block() : loop.execute { block() } }
            write { writer.value.writeHeaders(ctx.value, extraHeaders: cors) }
            func emit(_ event: ImageStreamEventDTO) {
                let json =
                    (try? JSONEncoder.osaurusCanonical().encode(event))
                    .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
                // Previews are whole PNGs: replay keeps only the newest.
                let transient = event.type == "preview"
                write { writer.value.writeRawJSONData(json, context: ctx.value, transient: transient) }
            }
            runRequestTask(priority: .userInitiated, outlivesConnection: detached != nil) {
                emit(ImageStreamEventDTO(type: "queued", job_id: jobID))
                let prepared = await build()
                let stream = prepared.stream
                var produced: [GeneratedImage] = []
                do {
                    for try await event in stream {
                        switch event {
                        case .loadingModel(let model):
                            emit(ImageStreamEventDTO(type: "loading_model", job_id: jobID, model: model))
                        case .step(let step, let total, let eta):
                            emit(
                                ImageStreamEventDTO(
                                    type: "step",
                                    job_id: jobID,
                                    step: step,
                                    total: total,
                                    progress: total > 0 ? Double(step) / Double(total) : nil,
                                    eta_seconds: eta
                                )
                            )
                        case .preview(let pngData, let step):
                            let uri = "data:image/png;base64," + pngData.base64EncodedString()
                            emit(ImageStreamEventDTO(type: "preview", job_id: jobID, step: step, image: uri))
                        case .imageCompleted(let image, let index):
                            produced.append(image)
                            emit(ImageStreamEventDTO(type: "image_completed", job_id: jobID,
                                images: [Self.imageResult(for: image, responseFormat: responseFormat)], index: index))
                        case .completed(let images):
                            produced = images
                            await onCompleted?(images)
                            let results = images.map { Self.imageResult(for: $0, responseFormat: responseFormat) }
                            emit(ImageStreamEventDTO(type: "completed", job_id: jobID, images: results))
                        case .failed(let message, let hfAuth):
                            emit(ImageStreamEventDTO(type: "error", job_id: jobID, message: message, hf_auth: hfAuth))
                        case .cancelled:
                            emit(ImageStreamEventDTO(type: "cancelled", job_id: jobID))
                        }
                    }
                } catch {
                    emit(
                        ImageStreamEventDTO(
                            type: "error",
                            job_id: jobID,
                            message: String(describing: error),
                            hf_auth: false
                        )
                    )
                }
                write { writer.value.writeEnd(ctx.value) }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: requestBody,
                    responseBody: "[stream]",
                    responseStatus: 200,
                    startTime: startTime,
                    model: model,
                    details: ImageEffectiveParameters.activityDetails(
                        activityDetails.merging(prepared.activityDetails) { _, actual in actual }, images: produced)
                )
            }
            return
        }

        // Non-streaming: collect to a single response.
        runImageNonStreaming(
            head: head,
            ctx: ctx,
            hop: hop,
            cors: cors,
            logSelf: logSelf,
            startTime: startTime,
            userAgent: userAgent,
            path: path,
            requestBody: requestBody,
            responseFormat: responseFormat,
            model: model,
            activityDetails: activityDetails,
            onCompleted: onCompleted,
            build: build
        )
    }

    private func runImageNonStreaming(
        head: HTTPRequestHead,
        ctx: NIOLoopBound<ChannelHandlerContext>,
        hop: @escaping (@escaping @Sendable () -> Void) -> Void,
        cors: [(String, String)],
        logSelf: HTTPHandler,
        startTime: Date,
        userAgent: String?,
        path: String,
        requestBody: String?,
        responseFormat: String,
        model: String? = nil,
        activityDetails: [String: String] = [:],
        onCompleted: (@Sendable ([GeneratedImage]) async -> Void)? = nil,
        build: @escaping @Sendable () async -> ImageHTTPPreparedJob
    ) {
        runRequestTask(priority: .userInitiated) {
            var produced: [GeneratedImage] = []
            var failure: (message: String, hfAuth: Bool)?
            let prepared = await build()
            let stream = prepared.stream
            do {
                for try await event in stream {
                    switch event {
                    case .imageCompleted(let image, _): produced.append(image)
                    case .completed(let images): produced = images
                    case .failed(let message, let hfAuth): failure = (message, hfAuth)
                    case .cancelled: failure = failure ?? ("Image generation cancelled", false)
                    default: break
                    }
                }
            } catch {
                failure = (String(describing: error), false)
            }

            if let failure {
                let status = Self.imageErrorStatus(message: failure.message, hfAuth: failure.hfAuth)
                let response = ImagePartialFailureDTO(
                    error: .init(message: failure.message, type: "image_generation_error"),
                    data: produced.map { Self.imageResult(for: $0, responseFormat: responseFormat) })
                let body = (try? JSONEncoder.osaurusCanonical().encode(response))
                    .map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"error":{"message":"Image generation failed","type":"image_generation_error"}}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: path,
                    userAgent: userAgent,
                    requestBody: requestBody,
                    responseStatus: Int(status.code),
                    startTime: startTime,
                    model: model,
                    errorMessage: failure.message,
                    details: activityDetails.merging(prepared.activityDetails) { _, actual in actual }
                )
                return
            }

            await onCompleted?(produced)
            let results = produced.map { Self.imageResult(for: $0, responseFormat: responseFormat) }
            let response = ImagesResponseDTO(created: Int(Date().timeIntervalSince1970), data: results)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response))
                .map { String(decoding: $0, as: UTF8.self) } ?? #"{"created":0,"data":[]}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(context: ctx.value, version: head.version, status: .ok, headers: headers, body: json)
            }
            var details = ImageEffectiveParameters.activityDetails(
                activityDetails.merging(prepared.activityDetails) { _, actual in actual }, images: produced)
            details["count"] = String(produced.count)
            logSelf.logRequest(
                method: "POST",
                path: path,
                userAgent: userAgent,
                requestBody: requestBody,
                responseBody: json,
                responseStatus: 200,
                startTime: startTime,
                model: model,
                details: details
            )
        }
    }

    // MARK: - Legacy Completions (/v1/completions)
    // `CompletionRequest` lives in OpenAIAPI.swift alongside
    // `ChatCompletionRequest`. The response DTOs below are encode-only.

    private struct CompletionChoiceDTO: Encodable {
        let text: String
        let index: Int
        let finish_reason: String?
    }
    private struct CompletionUsageDTO: Encodable {
        let prompt_tokens: Int
        let completion_tokens: Int
        let total_tokens: Int
    }
    private struct CompletionResponseDTO: Encodable {
        let id: String
        let object: String
        let created: Int
        let model: String
        let choices: [CompletionChoiceDTO]
        let usage: CompletionUsageDTO?
    }

    private static func encodeCompletionJSON(_ dto: CompletionResponseDTO) -> String? {
        guard let data = try? JSONEncoder().encode(dto) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// OpenAI-legacy `/v1/completions`: raw-prompt completion with a
    /// `text_completion` response shape. Routes through the chat-template-
    /// bypassing raw generation path so FIM prompts reach the model verbatim.
    private func handleCompletions(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        guard let req = try? JSONDecoder().decode(CompletionRequest.self, from: data) else {
            let body = Self.errorBody(
                .openai(type: "invalid_request_error"),
                message: "Invalid request format: 'prompt' is required"
            )
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: body
            )
            logRequest(
                method: "POST",
                path: "/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid completions request"
            )
            return
        }

        if let unsupported = req.unsupportedFIMReason {
            let body = Self.errorBody(
                .openai(type: "invalid_request_error"),
                message: unsupported
            )
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: body
            )
            logRequest(
                method: "POST",
                path: "/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: unsupported
            )
            return
        }

        guard !req.prompt.isEmpty else {
            let body = Self.errorBody(
                .openai(type: "invalid_request_error"),
                message: "Invalid request format: 'prompt' is required"
            )
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: body
            )
            logRequest(
                method: "POST",
                path: "/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid completions request"
            )
            return
        }

        let accept = head.headers.first(name: "Accept") ?? ""
        let wantsSSE = (req.stream ?? false) || accept.contains("text/event-stream")
        let created = Int(Date().timeIntervalSince1970)
        let responseId = Self.shortId(prefix: "cmpl-", length: 12)
        let model = req.model
        let prompt = req.prompt
        let stop = req.stop
        let params = GenerationParameters(
            temperature: req.temperature,
            maxTokens: req.resolvedMaxTokens,
            maxTokensExplicit: req.maxTokens != nil,
            topPOverride: req.topP,
            topKOverride: req.topK
        )
        let promptTokens = TokenEstimator.estimate(prompt)
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        let version = head.version
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .openai(type: "server_overloaded"),
                path: "/completions",
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: req.model
            )
        else { return }

        if wantsSSE {
            let writer = SSEResponseWriter()
            let writerBound = NIOLoopBound(writer, eventLoop: loop)
            hop { writerBound.value.writeHeaders(ctx.value, extraHeaders: cors) }
            let disconnected = installStreamingDisconnectHook(context: context)
            let keepaliveTask = Self.startSSEKeepalive(
                writer: writerBound,
                channel: context.channel,
                loop: loop,
                ctx: ctx,
                disconnected: disconnected
            )
            runRequestTask(priority: .userInitiated) {
                defer { keepaliveTask.cancel() }
                defer { admissionToken.release() }
                var accumulated = ""
                var finishReason = "stop"
                var actualPromptTokens: Int?
                var actualCompletionTokens: Int?
                do {
                    let stream = try await MLXService.shared.streamRawCompletion(
                        prompt: prompt,
                        parameters: params,
                        requestedModel: model,
                        stopSequences: stop
                    )
                    if disconnected.value { throw CancellationError() }
                    for try await delta in stream {
                        if disconnected.value { throw CancellationError() }
                        if let count = StreamingInputTokenHint.decode(delta) {
                            actualPromptTokens = count
                            continue
                        }
                        if let stats = StreamingStatsHint.decode(delta) {
                            actualPromptTokens = stats.inputTokenCount ?? actualPromptTokens
                            actualCompletionTokens = stats.tokenCount
                            finishReason = stats.stopReason ?? finishReason
                            continue
                        }
                        if delta.isEmpty || StreamingToolHint.isSentinel(delta) { continue }
                        accumulated += delta
                        let chunk = CompletionResponseDTO(
                            id: responseId,
                            object: "text_completion",
                            created: created,
                            model: model,
                            choices: [CompletionChoiceDTO(text: delta, index: 0, finish_reason: nil)],
                            usage: nil
                        )
                        if let json = Self.encodeCompletionJSON(chunk) {
                            hop { writerBound.value.writeRawJSONData(json, context: ctx.value) }
                        }
                    }
                } catch {
                    hop {
                        writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                        writerBound.value.writeEnd(ctx.value)
                    }
                    logSelf.logRequest(
                        method: "POST", path: "/completions", userAgent: logUserAgent,
                        requestBody: logRequestBody, responseStatus: 200, startTime: startTime,
                        model: model, finishReason: .error, errorMessage: error.localizedDescription
                    )
                    return
                }
                let resolvedPromptTokens = actualPromptTokens ?? promptTokens
                let resolvedCompletionTokens = actualCompletionTokens ?? TokenEstimator.estimate(accumulated)
                let final = CompletionResponseDTO(
                    id: responseId,
                    object: "text_completion",
                    created: created,
                    model: model,
                    choices: [CompletionChoiceDTO(text: "", index: 0, finish_reason: finishReason)],
                    usage: req.streamOptions?.include_usage == true
                        ? CompletionUsageDTO(
                            prompt_tokens: resolvedPromptTokens,
                            completion_tokens: resolvedCompletionTokens,
                            total_tokens: resolvedPromptTokens + resolvedCompletionTokens
                        ) : nil
                )
                hop {
                    if let json = Self.encodeCompletionJSON(final) {
                        writerBound.value.writeRawJSONData(json, context: ctx.value)
                    }
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/completions",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: startTime,
                    model: model,
                    tokensInput: resolvedPromptTokens,
                    tokensOutput: resolvedCompletionTokens,
                    inputTokenSource: actualPromptTokens == nil ? .estimated : .reported,
                    outputTokenSource: actualCompletionTokens == nil ? .estimated : .reported,
                    temperature: req.temperature,
                    maxTokens: req.resolvedMaxTokens
                )
            }
            return
        }

        // Non-streaming
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                let stream = try await MLXService.shared.streamRawCompletion(
                    prompt: prompt,
                    parameters: params,
                    requestedModel: model,
                    stopSequences: stop
                )
                var text = ""
                var actualPromptTokens: Int?
                var actualCompletionTokens: Int?
                var finishReason = "stop"
                for try await delta in stream {
                    if let count = StreamingInputTokenHint.decode(delta) {
                        actualPromptTokens = count
                        continue
                    }
                    if let stats = StreamingStatsHint.decode(delta) {
                        actualPromptTokens = stats.inputTokenCount ?? actualPromptTokens
                        actualCompletionTokens = stats.tokenCount
                        finishReason = stats.stopReason ?? finishReason
                        continue
                    }
                    if !StreamingToolHint.isSentinel(delta) { text += delta }
                }
                let resolvedPromptTokens = actualPromptTokens ?? promptTokens
                let completionTokens = actualCompletionTokens ?? TokenEstimator.estimate(text)
                let response = CompletionResponseDTO(
                    id: responseId,
                    object: "text_completion",
                    created: created,
                    model: model,
                    choices: [CompletionChoiceDTO(text: text, index: 0, finish_reason: finishReason)],
                    usage: CompletionUsageDTO(
                        prompt_tokens: resolvedPromptTokens,
                        completion_tokens: completionTokens,
                        total_tokens: resolvedPromptTokens + completionTokens
                    )
                )
                let body = Self.encodeCompletionJSON(response) ?? "{}"
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                hop {
                    Self.writeFullResponse(
                        ctx: ctx,
                        version: version,
                        status: .ok,
                        headers: headersCopy,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/completions",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: startTime,
                    model: model,
                    tokensInput: resolvedPromptTokens,
                    tokensOutput: completionTokens,
                    inputTokenSource: actualPromptTokens == nil ? .estimated : .reported,
                    outputTokenSource: actualCompletionTokens == nil ? .estimated : .reported,
                    temperature: req.temperature,
                    maxTokens: req.resolvedMaxTokens,
                    finishReason: RequestLog.FinishReason(rawValue: finishReason) ?? .stop
                )
            } catch {
                let message = error.localizedDescription
                let status = Self.localRuntimeHTTPStatus(for: error)
                let body = Self.errorBody(.openai(type: Self.openAIErrorType(for: error)), message: message)
                hop {
                    Self.writeFullResponse(
                        ctx: ctx,
                        version: version,
                        status: status,
                        headers: [("Content-Type", "application/json; charset=utf-8")],
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/completions",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: Int(status.code),
                    startTime: startTime,
                    model: model,
                    errorMessage: message
                )
            }
        }
    }

    /// Write a complete HTTP response (head + body + end, then close) on the
    /// event loop. Must be called from within a `hop { }` so `ctx.value` is
    /// touched on its loop. Mirrors the inline write the chat path uses.
    private static func writeFullResponse(
        ctx: NIOLoopBound<ChannelHandlerContext>,
        version: HTTPVersion,
        status: HTTPResponseStatus,
        headers: [(String, String)],
        body: String
    ) {
        var responseHead = HTTPResponseHead(version: version, status: status)
        var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
        buffer.writeString(body)
        var nioHeaders = HTTPHeaders()
        for (name, value) in headers { nioHeaders.add(name: name, value: value) }
        nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
        nioHeaders.add(name: "Connection", value: "close")
        responseHead.headers = nioHeaders
        let c = ctx.value
        c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
        c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
        c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
            ctx.value.close(promise: nil)
        }
    }

    /// Concurrency ceiling for simultaneous HTTP inference requests, keyed to
    /// the batch engine's effective `maxConcurrentSequences`. Sized with
    /// headroom so normal concurrent use is never throttled, but a pathological
    /// fan-out (hundreds of streams) is refused with `503` before it
    /// oversubscribes MLX / unified memory.
    static func httpInferenceAdmissionLimit() -> Int {
        let snapshot = ServerRuntimeSettingsStore.snapshot()
        let batch = InferenceFeatureFlags.mlxBatchEngineMaxBatchSize(
            in: .standard,
            runtime: snapshot
        )
        return max(batch, 1) * 8 + 4
    }

    /// Acquire one inference-admission slot for an MLX-bearing route, or reject
    /// the request with a protocol-correct 503 + `Retry-After` and return `nil`.
    ///
    /// All MLX-bearing routes (`/chat/completions`, `/completions`, `/messages`,
    /// `/responses`, Ollama `/chat` + `/generate`, agent-run) share this single
    /// ceiling so a burst across mixed protocols can't collectively fan out
    /// unbounded into the batch engine and oversubscribe unified memory.
    ///
    /// The returned `Token` releases exactly once and self-releases on `deinit`;
    /// capture it in the generation task (`defer { token.release() }`) so the
    /// slot frees on every exit path, including cancellation.
    func acquireInferenceAdmissionOrReject(
        context: ChannelHandlerContext,
        version: HTTPVersion,
        flavor: HTTPErrorFlavor,
        path: String,
        method: String,
        userAgent: String?,
        requestBody: String?,
        startTime: Date,
        model: String?
    ) -> HTTPInferenceAdmission.Token? {
        let limit = Self.httpInferenceAdmissionLimit()
        if let token = HTTPInferenceAdmission.shared.tryAcquireToken(limit: limit) {
            token.reserveForeground(model: model)
            return token
        }
        let body = Self.errorBody(
            flavor,
            message:
                "Server is at inference capacity (\(limit) concurrent requests). Retry shortly."
        )
        sendResponse(
            context: context,
            version: version,
            status: .serviceUnavailable,
            headers: [
                ("Content-Type", "application/json; charset=utf-8"),
                ("Retry-After", "1"),
            ] + stateRef.value.corsHeaders,
            body: body
        )
        logRequest(
            method: method,
            path: path,
            userAgent: userAgent,
            requestBody: requestBody,
            responseStatus: 503,
            startTime: startTime,
            errorMessage: "inference admission saturated (limit \(limit))"
        )
        return nil
    }

    /// Resolve the billing idempotency key for an HTTP-origin inference
    /// request. Honors a client-supplied `Idempotency-Key` header so
    /// CLI/script retries of the same logical request dedupe Osaurus Router
    /// billing on a re-POST; otherwise synthesizes a per-request key so the
    /// provider service's idempotent connect-phase retries still dedupe.
    /// The key rides only the Router wire (in the signed body — see
    /// `RemoteProviderService.buildChatRequest`); no other upstream sees it.
    nonisolated static func httpIdempotencyKey(head: HTTPRequestHead) -> String {
        if let header = head.headers.first(name: "Idempotency-Key")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !header.isEmpty, header.count <= 128
        {
            return header
        }
        return "http-\(UUID().uuidString)"
    }

    /// Choice admission uses the same side-effect-free canonical gate as the
    /// engine, before any streaming headers or inference slot are committed.
    private func rejectInvalidHTTPToolChoice(
        _ request: ResponsesInferenceRequest, head: HTTPRequestHead,
        context: ChannelHandlerContext, flavor: HTTPErrorFlavor,
        path: String, startTime: Date, userAgent: String?, requestBody: String?
    ) -> Bool {
        do { try ResponsesToolChoiceContract.preflight(request); return false }
        catch {
            let status = Self.localRuntimeHTTPStatus(for: error)
            sendResponse(context: context, version: head.version, status: status,
                headers: [("Content-Type", "application/json; charset=utf-8")] + stateRef.value.corsHeaders,
                body: Self.errorBody(flavor, message: error.localizedDescription))
            logRequest(method: "POST", path: path, userAgent: userAgent, requestBody: requestBody,
                responseStatus: Int(status.code), startTime: startTime, model: request.model,
                finishReason: .error, errorMessage: error.localizedDescription)
            return true
        }
    }

    private func handleChatCompletions(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        if let reason = RequestValidator.rawResponseSchemaReason(data, responses: false) {
            sendResponse(context: context, version: head.version, status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: Self.errorBody(.openai(type: "invalid_request_error"), message: reason))
            return
        }

        var req: ChatCompletionRequest
        do {
            req = try JSONDecoder().decode(ChatCompletionRequest.self, from: data)
        } catch {
            let message = RequestValidator.chatRequestDecodingMessage(for: error)
            let body = Self.errorBody(.openai(type: "invalid_request_error"), message: message)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: body
            )
            logRequest(
                method: "POST",
                path: "/chat/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: message
            )
            return
        }

        // Reject unsupported sampler params explicitly with HTTP 400
        // rather than silently ignoring — silent ignoring is the worst
        // behavior for an OpenAI-compatible harness.
        if let unsupported = Self.unsupportedSamplerReason(req) {
            let body = Self.errorBody(
                .openai(type: "invalid_request_error"),
                message: unsupported
            )
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: body
            )
            logRequest(
                method: "POST",
                path: "/chat/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: unsupported
            )
            return
        }

        if rejectInvalidHTTPToolChoice(ResponsesInferenceRequest(chatCompletion: req), head: head,
            context: context, flavor: .openai(type: "invalid_request_error"), path: "/chat/completions",
            startTime: startTime, userAgent: userAgent, requestBody: requestBodyString) { return }

        let accept = head.headers.first(name: "Accept") ?? ""
        let wantsSSE = (req.stream ?? false) || accept.contains("text/event-stream")

        let created = Int(Date().timeIntervalSince1970)
        let responseId = Self.shortId(prefix: "chatcmpl-", length: 12)
        let model = req.model
        let ttftTrace: TTFTTrace? = TTFTTrace.makeIfEnabled()
        let httpTrace = HTTPTraceRecorder(ttftTrace)
        req.ttftTrace = ttftTrace
        // Billing dedupe for Router-bound requests: header-supplied or
        // synthesized (see `httpIdempotencyKey`). Chat-UI requests set their
        // own per-step key; HTTP-origin requests previously had none, so a
        // client retry could double-bill.
        req.idempotencyKey = Self.httpIdempotencyKey(head: head)
        httpTrace.mark("http_request_decoded")
        httpTrace.set("endpoint", "/chat/completions")
        httpTrace.set("model", model)
        httpTrace.set("stream", wantsSSE ? 1 : 0)
        httpTrace.set("request_body_bytes", data.count)
        httpTrace.set("http_message_count", req.messages.count)
        httpTrace.set("http_input_image_count", req.messages.reduce(0) { $0 + $1.imageUrls.count })
        httpTrace.set("http_input_audio_count", req.messages.reduce(0) { $0 + $1.audioInputs.count })
        httpTrace.set("http_input_video_count", req.messages.reduce(0) { $0 + $1.videoUrls.count })

        // HTTP inference admission control. A real concurrency ceiling keyed to
        // the batch engine's capacity so a burst of concurrent streams can't
        // fan out unbounded into MLX and oversubscribe unified memory. When
        // saturated we return 503 + Retry-After instead of admitting the work.
        // Acquired here (synchronously, on the channel) and released in the
        // generation task's `defer` on every exit path below.
        let admissionLimit = Self.httpInferenceAdmissionLimit()
        guard HTTPInferenceAdmission.shared.tryAcquire(limit: admissionLimit) else {
            let body = Self.errorBody(
                .openai(type: "server_overloaded"),
                message:
                    "Server is at inference capacity (\(admissionLimit) concurrent requests). Retry shortly."
            )
            sendResponse(
                context: context,
                version: head.version,
                status: .serviceUnavailable,
                headers: [
                    ("Content-Type", "application/json; charset=utf-8"),
                    ("Retry-After", "1"),
                ] + stateRef.value.corsHeaders,
                body: body
            )
            logRequest(
                method: "POST",
                path: "/chat/completions",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 503,
                startTime: startTime,
                errorMessage: "inference admission saturated (limit \(admissionLimit))"
            )
            return
        }
        let foregroundReservation = ForegroundReservationCenter.shared.reserve(
            owner: "http:\(UUID().uuidString)", kind: .api, model: model)

        if wantsSSE {
            let writer = SSEResponseWriter()
            let cors = stateRef.value.corsHeaders
            let loop = context.eventLoop
            let writerBound = NIOLoopBound(writer, eventLoop: loop)
            let ctx = NIOLoopBound(context, eventLoop: loop)
            let hop = Self.makeHop(channel: context.channel, loop: loop)
            hop {
                writerBound.value.writeHeaders(ctx.value, extraHeaders: cors)
            }
            // Capture for logging
            let logStartTime = startTime
            let logUserAgent = userAgent
            let logRequestBody = requestBodyString
            let logModel = model
            let logTemperature = req.temperature
            let logMaxTokens = req.resolvedMaxTokens
            let logSelf = self
            let disconnected = SendableBool(false)
            let channelClosed = SendableBool(false)
            context.channel.closeFuture.whenComplete { _ in
                channelClosed.value = true
                disconnected.value = true
            }
            // SSE keepalive: emit a `: ping` comment line every 15s so
            // intermediate proxies / load balancers do not idle out long
            // tool-execution / reasoning pauses. Channel close futures and
            // write failures handle disconnect cancellation; the keepalive
            // cadence must not be shortened into a 250ms busy heartbeat.
            let keepaliveTask = Self.startSSEKeepalive(
                writer: writerBound,
                channel: context.channel,
                loop: loop,
                ctx: ctx,
                disconnected: disconnected
            )
            runRequestTask(priority: .userInitiated) {
                defer { keepaliveTask.cancel() }
                defer { HTTPInferenceAdmission.shared.release() }
                defer { ForegroundReservationCenter.shared.release(foregroundReservation) }
                // Same menu-bar "generating" dot for host-side server inference
                // (incl. remote Mode-1 chat completions over the Secure Channel).
                ServerController.signalGenerationStart()
                defer { ServerController.signalGenerationEnd() }
                let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)
                var emittedSemanticDelta = false
                func markSemanticDeltaIfConnected() {
                    if self._isChannelActive.value && !disconnected.value && !channelClosed.value {
                        emittedSemanticDelta = true
                    }
                }
                defer {
                    if !wasResidentBeforeStream && !emittedSemanticDelta
                        && (disconnected.value || channelClosed.value)
                    {
                        Task {
                            await ModelRuntime.shared.unload(name: model)
                        }
                    }
                }
                var contentCoalescer = Self.StreamDeltaCoalescer(
                    interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval
                )
                var accumulatedContent = ""
                var accumulatedReasoning = ""
                do {
                    httpTrace.mark("http_task_start")
                    let enrichedReq = req
                    httpTrace.mark("http_context_passthrough_done")
                    httpTrace.set("http_enriched_message_count", enrichedReq.messages.count)
                    let prefixHash = ModelRuntime.computePrefixHash(
                        systemContent: enrichedReq.messages.first(where: { $0.role == "system" })?.content ?? "",
                        tools: enrichedReq.tools ?? [])
                    hop { writerBound.value.writeRole("assistant", model: model, responseId: responseId,
                        created: created, prefixHash: prefixHash, context: ctx.value) }
                    httpTrace.mark("http_sse_role_written")
                    httpTrace.mark("http_stream_responses_start")
                    try Task.checkCancellation()
                    let stream = try await self.chatEngine.streamResponses(request: ResponsesInferenceRequest(chatCompletion: enrichedReq))
                    httpTrace.mark("http_stream_responses_ready")
                    var accumulator = ResponsesGenerationAccumulator()
                    generation: for try await event in stream {
                        try Task.checkCancellation()
                        if disconnected.value { throw CancellationError() }
                        try accumulator.consume(event)
                        switch event {
                        case .reasoningDelta(let reasoning):
                            httpTrace.markFirstSemanticDelta("reasoning")
                            markSemanticDeltaIfConnected()
                            accumulatedReasoning += reasoning
                            if let pending = contentCoalescer.flush() {
                                hop { writerBound.value.writeContent(pending, model: model, responseId: responseId, created: created, context: ctx.value) }
                            }
                            hop { writerBound.value.writeReasoning(reasoning, model: model, responseId: responseId, created: created, context: ctx.value) }
                        case .prefillProgress(let progress):
                            hop { writerBound.value.writePrefillProgress(progress, model: model, responseId: responseId, created: created, context: ctx.value) }
                        case .outputTextDelta(let text):
                            httpTrace.markFirstSemanticDelta("content")
                            markSemanticDeltaIfConnected()
                            accumulatedContent += text
                            if let chunk = contentCoalescer.append(text) {
                                hop { writerBound.value.writeContent(chunk, model: model, responseId: responseId, created: created, context: ctx.value) }
                            }
                        case .responseCompleted: break generation
                        default: break
                        }
                    }
                    if disconnected.value { throw CancellationError() }
                    if let pending = contentCoalescer.flush() {
                        hop { writerBound.value.writeContent(pending, model: model, responseId: responseId, created: created, context: ctx.value) }
                    }
                    let response = try accumulator.result()
                    let completion = response.completion
                    switch completion.status {
                    case .cancelled:
                        throw NSError(domain: "OsaurusUpstreamCancellation", code: 499,
                            userInfo: [NSLocalizedDescriptionKey: "The upstream model or provider cancelled generation."])
                    case .incomplete:
                        guard completion.stopReason == "length" else {
                            throw ResponsesGenerationResult.CollectionError.incomplete(completion.stopReason)
                        }
                    case .completed: break
                    }
                    let calls = completion.dispatchableFunctionCalls
                    if case .completed = completion.status {
                        let assistant = try response.completedAssistantInput()
                        if let error = Self.emptyToolTaskCompletionError(requestMessages: enrichedReq.messages, responseMessage: assistant) { throw error }
                    }
                    let finish = Self.openResponsesFinishReason(completion).rawValue
                    let includeUsage = req.stream_options?.include_usage == true
                    let usage = response.reportedChatUsage
                    let generationMetrics = response.generationMetrics(
                        requestedReasoningBudget: req.thinking_token_budget)
                    // A caller that sent a budget gets the report without
                    // having to opt into usage chunks.
                    let includeMetrics = includeUsage || req.thinking_token_budget != nil
                    if let count = response.inputTokenCount { httpTrace.set("http_prompt_tokens", count) }
                    if let count = completion.tokenCount { httpTrace.set("http_completion_tokens", count) }
                    if !calls.isEmpty { markSemanticDeltaIfConnected(); httpTrace.markFirstSemanticDelta("tool_calls") }
                    hop {
                        for (index, call) in calls.enumerated() {
                            self.writeOpenAIToolCallSSE(ServiceToolInvocation(toolName: call.name, jsonArguments: call.arguments,
                                toolCallId: call.callID, geminiThoughtSignature: call.geminiThoughtSignature), index: index,
                                writer: writerBound.value, model: model, responseId: responseId, created: created, context: ctx.value)
                        }
                        writerBound.value.writeFinishWithReason(finish, model: model, responseId: responseId, created: created, context: ctx.value)
                        if includeMetrics {
                            writerBound.value.writeGenerationMetrics(generationMetrics, model: model,
                                responseId: responseId, created: created, context: ctx.value)
                        }
                        if includeUsage, let usage {
                            writerBound.value.writeUsageChunk(promptTokens: usage.prompt_tokens, completionTokens: usage.completion_tokens,
                                tokensPerSecond: usage.tokens_per_second, cachedPromptTokens: usage.cachedPromptTokens,
                                model: model, responseId: responseId, created: created, context: ctx.value)
                        }
                        writerBound.value.writeEnd(ctx.value)
                    }
                    httpTrace.mark("http_sse_finish_written")
                    httpTrace.emit(finishReason: finish, responseStatus: 200)
                    logSelf.logRequest(method: "POST", path: "/chat/completions", userAgent: logUserAgent,
                        requestBody: logRequestBody, responseStatus: 200, startTime: logStartTime, model: logModel,
                        tokensInput: response.inputTokenCount, tokensOutput: completion.tokenCount,
                        inputTokenSource: .reported, outputTokenSource: .reported,
                        toolCalls: calls.map { ToolCallLog(name: $0.name, arguments: $0.arguments) },
                        temperature: logTemperature, maxTokens: logMaxTokens,
                        finishReason: Self.openResponsesFinishReason(completion))
                } catch {
                    // SSE response head was already written as 200 — the
                    // failure surfaces as an in-band SSE error chunk. Log
                    // the actual on-wire status (200) so dashboards don't
                    // mis-attribute a delivered stream as a 500.
                    hop {
                        writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                        writerBound.value.writeEnd(ctx.value)
                    }
                    httpTrace.mark("http_sse_error_written")
                    httpTrace.emit(
                        finishReason: "error",
                        responseStatus: 200,
                        errorMessage: error.localizedDescription
                    )
                    logSelf.logRequest(
                        method: "POST",
                        path: "/chat/completions",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseStatus: 200,
                        startTime: logStartTime,
                        model: logModel,
                        temperature: logTemperature,
                        maxTokens: logMaxTokens,
                        finishReason: .error,
                        errorMessage: error.localizedDescription
                    )
                }
            }
        } else {
            let cors = stateRef.value.corsHeaders
            let loop = context.eventLoop
            let ctx = NIOLoopBound(context, eventLoop: loop)
            let hop = Self.makeHop(channel: context.channel, loop: loop)
            // Capture for logging
            let logStartTime = startTime
            let logUserAgent = userAgent
            let logRequestBody = requestBodyString
            let logModel = model
            let logTemperature = req.temperature
            let logMaxTokens = req.resolvedMaxTokens
            let logSelf = self
            let responseFinished = SendableBool(false)
            runRequestTask(priority: .userInitiated) {
                defer { HTTPInferenceAdmission.shared.release() }
                defer { ForegroundReservationCenter.shared.release(foregroundReservation) }
                // Same menu-bar "generating" dot (non-streaming path).
                ServerController.signalGenerationStart()
                defer { ServerController.signalGenerationEnd() }
                do {
                    httpTrace.mark("http_task_start")
                    let chatEngine = self.chatEngine
                    let enrichedReq = req
                    httpTrace.mark("http_context_passthrough_done")
                    httpTrace.set("http_enriched_message_count", enrichedReq.messages.count)
                    httpTrace.mark("http_complete_chat_start")
                    try Task.checkCancellation()
                    let response = try await chatEngine.completeResponse(request: ResponsesInferenceRequest(chatCompletion: enrichedReq))
                    try Task.checkCancellation()
                    httpTrace.mark("http_complete_responses_done")
                    let sysContent = enrichedReq.messages.first(where: { $0.role == "system" })?.content ?? ""
                    let prefixHash = ModelRuntime.computePrefixHash(systemContent: sysContent, tools: enrichedReq.tools ?? [])
                    if case .completed = response.completion.status {
                        let assistant = try response.completedAssistantInput()
                        if let error = Self.emptyToolTaskCompletionError(requestMessages: enrichedReq.messages, responseMessage: assistant) {
                            throw error
                        }
                    }
                    let body = try response.chatCompletionsHTTPBody(model: model, prefixHash: prefixHash,
                        requestedReasoningBudget: enrichedReq.thinking_token_budget)
                    var headers: [(String, String)] = [("Content-Type", "application/json")]
                    headers.append(contentsOf: cors)
                    let headersCopy = headers
                    hop {
                        responseFinished.value = true
                        var responseHead = HTTPResponseHead(version: head.version, status: .ok)
                        var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                        buffer.writeString(body)
                        var nioHeaders = HTTPHeaders()
                        for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                        nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                        nioHeaders.add(name: "Connection", value: "close")
                        responseHead.headers = nioHeaders
                        let c = ctx.value
                        c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                        c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                        c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
                            _ in
                            ctx.value.close(promise: nil)
                        }
                    }
                    let tokensIn = response.inputTokenCount
                    let tokensOut = response.completion.tokenCount
                    let finishReason = Self.openResponsesFinishReason(response.completion)
                    let finishReasonString = finishReason.rawValue
                    httpTrace.markFirstSemanticDelta("completion")
                    if let tokensIn { httpTrace.set("http_prompt_tokens", tokensIn) }
                    if let tokensOut { httpTrace.set("http_completion_tokens", tokensOut) }
                    httpTrace.mark("http_json_response_written")
                    httpTrace.emit(finishReason: finishReasonString, responseStatus: 200)
                    logSelf.logRequest(
                        method: "POST",
                        path: "/chat/completions",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseBody: body,
                        responseStatus: 200,
                        startTime: logStartTime,
                        model: logModel,
                        tokensInput: tokensIn,
                        tokensOutput: tokensOut,
                        inputTokenSource: .reported, outputTokenSource: .reported,
                        temperature: logTemperature,
                        maxTokens: logMaxTokens,
                        finishReason: finishReason
                    )
                } catch {
                    // Map known errors to their intended HTTP status (e.g.
                    // 404 for unknown model) instead of blanket-500. The
                    // body is always OpenAI-shaped JSON so external clients
                    // can parse it uniformly. See PR #863 / issue #858.
                    let status: HTTPResponseStatus
                    let errorType: String
                    let message: String
                    if let engineError = error as? ChatEngine.EngineError {
                        status = HTTPResponseStatus(statusCode: engineError.httpStatus)
                        errorType =
                            engineError.httpStatus < 500
                            ? "invalid_request_error" : "service_unavailable"
                        message = engineError.errorDescription ?? error.localizedDescription
                    } else {
                        status = Self.localRuntimeHTTPStatus(for: error)
                        errorType = Self.openAIErrorType(for: error)
                        message = error.localizedDescription
                    }
                    let body = Self.errorBody(.openai(type: errorType), message: message)
                    let actualStatus = Int(status.code)
                    let headers: [(String, String)] = [("Content-Type", "application/json; charset=utf-8")]
                    let headersCopy = headers
                    hop {
                        responseFinished.value = true
                        var responseHead = HTTPResponseHead(version: head.version, status: status)
                        var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                        buffer.writeString(body)
                        var nioHeaders = HTTPHeaders()
                        for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                        nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                        nioHeaders.add(name: "Connection", value: "close")
                        responseHead.headers = nioHeaders
                        let c = ctx.value
                        c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                        c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                        c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete {
                            _ in
                            ctx.value.close(promise: nil)
                        }
                    }
                    httpTrace.mark("http_json_error_written")
                    httpTrace.emit(
                        finishReason: "error",
                        responseStatus: actualStatus,
                        errorMessage: error.localizedDescription
                    )
                    logSelf.logRequest(
                        method: "POST",
                        path: "/chat/completions",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseStatus: actualStatus,
                        startTime: logStartTime,
                        model: logModel,
                        errorMessage: error.localizedDescription
                    )
                }
            }
        }
    }

    /// Explicit Ollama wire aliases. Preserve earlier thinking for template
    /// prefix fidelity and carry real images through the ordinary media path.
    static func decodeOllamaChatRequest(_ data: Data) throws -> ChatCompletionRequest {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Invalid request format"])
        }
        return try decodeOllamaChatObject(&object)
    }

    /// Decode an Ollama `/api/generate` request into the canonical `ChatCompletionRequest`,
    /// preserving `think`, `format`, `images`, and full `options` sampler controls.
    static func decodeOllamaGenerateRequest(_ data: Data) throws -> ChatCompletionRequest {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let prompt = object["prompt"] as? String
        else {
            throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Invalid request format"])
        }
        var messages: [[String: Any]] = []
        if let system = (object["system"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !system.isEmpty
        {
            messages.append(["role": "system", "content": system])
        }
        var userMessage: [String: Any] = ["role": "user", "content": prompt]
        if let images = object["images"] {
            userMessage["images"] = images
        }
        messages.append(userMessage)
        object["messages"] = messages
        object.removeValue(forKey: "prompt")
        object.removeValue(forKey: "system")
        object.removeValue(forKey: "images")
        return try decodeOllamaChatObject(&object)
    }

    private static func ollamaBadRequestMessage(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == "OsaurusOllamaRequest", !nsError.localizedDescription.isEmpty {
            return nsError.localizedDescription
        }
        return RequestValidator.chatRequestDecodingMessage(for: error)
    }

    private static func ollamaErrorJSONBody(_ message: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: ["error": message]),
            let text = String(data: data, encoding: .utf8)
        else {
            return #"{"error":"Invalid request format"}"#
        }
        return text
    }

    private static func decodeOllamaChatObject(_ object: inout [String: Any]) throws -> ChatCompletionRequest {
        if let options = object["options"] as? [String: Any] {
            if let numPredict = options["num_predict"] as? Int, numPredict <= 0 {
                // Ollama `num_predict <= 0` means default/unlimited rather than zero tokens.
            } else if object["max_tokens"] == nil {
                object["max_tokens"] = options["num_predict"]
            }
            for (source, target) in [
                "temperature": "temperature",
                "top_p": "top_p",
                "top_k": "top_k",
                "min_p": "min_p",
                "repeat_penalty": "repetition_penalty",
                "presence_penalty": "presence_penalty",
                "frequency_penalty": "frequency_penalty",
                "seed": "seed",
                "stop": "stop",
            ] where object[target] == nil {
                object[target] = options[source]
            }
        }
        if object["response_format"] == nil, let format = object["format"], !(format is NSNull) {
            if let formatStr = format as? String {
                if formatStr.lowercased() == "json" {
                    object["response_format"] = ["type": "json_object"]
                } else if !formatStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                        userInfo: [NSLocalizedDescriptionKey: "Ollama format string must be \"json\" or a JSON Schema object."])
                }
            } else if let schemaObj = format as? [String: Any] {
                object["response_format"] = [
                    "type": "json_schema",
                    "json_schema": [
                        "name": "ollama_format",
                        "schema": schemaObj,
                        "strict": true,
                    ] as [String: Any],
                ]
            } else {
                throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Ollama format must be \"json\", a JSON Schema object, or null."])
            }
        }
        if object["enable_thinking"] == nil {
            if let flag = object["think"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() {
                object["enable_thinking"] = flag.boolValue
            } else if let effort = object["think"] as? String { object["reasoning_effort"] = effort }
            else if let value = object["think"], !(value is NSNull) {
                throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: "Ollama think must be a boolean, model-defined effort string, or null."])
            }
        }
        if var messages = object["messages"] as? [[String: Any]] {
            for index in messages.indices {
                if messages[index]["reasoning_content"] == nil, let thinking = messages[index]["thinking"] as? String {
                    messages[index]["reasoning_content"] = thinking
                }
                if let images = messages[index]["images"] as? [String], !images.isEmpty {
                    var parts = messages[index]["content"] as? [[String: Any]] ?? []
                    if let text = messages[index]["content"] as? String { parts.insert(["type": "text", "text": text], at: 0) }
                    for encoded in images {
                        guard let bytes = Data(base64Encoded: encoded),
                            let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                            let identifier = CGImageSourceGetType(source),
                            let mime = UTType(identifier as String)?.preferredMIMEType
                        else {
                            throw NSError(domain: "OsaurusOllamaRequest", code: 400,
                                userInfo: [NSLocalizedDescriptionKey: "An Ollama images entry is not a supported base64 image."])
                        }
                        parts.append(["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(encoded)"]])
                    }
                    messages[index]["content"] = parts
                }
            }
            object["messages"] = messages
        }
        return try JSONDecoder().decode(ChatCompletionRequest.self,
            from: JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical))
    }

    private func handleChatNDJSON(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        var decodedReq: ChatCompletionRequest
        do {
            decodedReq = try Self.decodeOllamaChatRequest(data)
        } catch {
            let message = Self.ollamaBadRequestMessage(for: error)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: Self.ollamaErrorJSONBody(message)
            )
            logRequest(
                method: "POST",
                path: "/chat",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: message
            )
            return
        }
        decodedReq.idempotencyKey = Self.httpIdempotencyKey(head: head)
        let req = decodedReq

        if rejectInvalidHTTPToolChoice(ResponsesInferenceRequest(chatCompletion: req), head: head,
            context: context, flavor: .ollama(type: "invalid_request_error"), path: "/chat",
            startTime: startTime, userAgent: userAgent, requestBody: requestBodyString) { return }

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .openai(type: "server_overloaded"),
                path: "/chat",
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: req.model
            )
        else { return }

        let shouldStream = req.stream ?? true
        if !shouldStream {
            handleOllamaChatNonStreaming(
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                request: req,
                admissionToken: admissionToken
            )
            return
        }

        let writer = NDJSONResponseWriter()
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        hop {
            writerBound.value.writeHeaders(ctx.value, extraHeaders: cors)
        }
        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logModel = req.model
        let logTemperature = req.temperature
        let logMaxTokens = req.resolvedMaxTokens
        let logSelf = self
        let disconnected = installStreamingDisconnectHook(context: context)
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: req.model)
            var emittedSemanticDelta = false
            func markSemanticDeltaIfChannelActive() {
                if self._isChannelActive.value {
                    emittedSemanticDelta = true
                }
            }
            defer {
                if !wasResidentBeforeStream && !emittedSemanticDelta
                    && (!self._isChannelActive.value || Task.isCancelled)
                {
                    Task {
                        await ModelRuntime.shared.unload(name: req.model)
                    }
                }
            }
            var contentCoalescer = Self.StreamDeltaCoalescer(
                interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval
            )
            do {
                let chatEngine = self.chatEngine
                try Task.checkCancellation()
                let stream = try await chatEngine.streamResponses(request: ResponsesInferenceRequest(chatCompletion: req))
                var accumulator = ResponsesGenerationAccumulator()
                generation: for try await event in stream {
                    try Task.checkCancellation()
                    if disconnected.value { throw CancellationError() }
                    try accumulator.consume(event)
                    switch event {
                    case .reasoningDelta(let text):
                        markSemanticDeltaIfChannelActive()
                        hop { writerBound.value.writeThinking(text, model: req.model, context: ctx.value) }
                    case .outputTextDelta(let text):
                        if let chunk = contentCoalescer.append(text) {
                            markSemanticDeltaIfChannelActive()
                            hop { writerBound.value.writeContent(chunk, model: req.model, responseId: "", created: Int(Date().timeIntervalSince1970), context: ctx.value) }
                        }
                    case .responseCompleted: break generation
                    default: break
                    }
                }
                if let pending = contentCoalescer.flush() {
                    hop { writerBound.value.writeContent(pending, model: req.model, responseId: "", created: Int(Date().timeIntervalSince1970), context: ctx.value) }
                }
                let response = try accumulator.result()
                let finish = Self.openResponsesFinishReason(response.completion)
                guard finish != .cancelled, finish != .error else {
                    throw ResponsesGenerationResult.CollectionError.incomplete(response.completion.stopReason)
                }
                let calls = response.completion.dispatchableFunctionCalls.map {
                    ServiceToolInvocation(toolName: $0.name, jsonArguments: $0.arguments, toolCallId: $0.callID,
                        geminiThoughtSignature: $0.geminiThoughtSignature)
                }
                let input = response.inputTokenCount, output = response.completion.tokenCount
                hop {
                    if let input { writerBound.value.setInputTokens(input) }
                    if let output { writerBound.value.setOutputTokens(output) }
                    writerBound.value.setDoneReason(finish == .length ? "length" : "stop")
                    if !calls.isEmpty { writerBound.value.writeToolCalls(calls, model: req.model, context: ctx.value) }
                    else { writerBound.value.writeFinish(req.model, responseId: "", created: Int(Date().timeIntervalSince1970), context: ctx.value) }
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(method: "POST", path: "/chat", userAgent: logUserAgent,
                    requestBody: logRequestBody, responseStatus: 200, startTime: logStartTime, model: logModel,
                    tokensInput: input, tokensOutput: output,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    toolCalls: calls.map { ToolCallLog(name: $0.toolName, arguments: $0.jsonArguments) },
                    temperature: logTemperature, maxTokens: logMaxTokens, finishReason: finish)
            } catch {
                // NDJSON response head was already 200 — surface as in-band
                // NDJSON error chunk and log actual on-wire status.
                hop {
                    writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/chat",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: logModel,
                    temperature: logTemperature,
                    maxTokens: logMaxTokens,
                    finishReason: .error,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    private func handleOllamaChatNonStreaming(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        request: ChatCompletionRequest,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                try Task.checkCancellation()
                let response = try await self.chatEngine.completeResponse(request: ResponsesInferenceRequest(chatCompletion: request))
                let message = try response.compatibilityAssistantMessage()
                let body = Self.ollamaChatJSON(
                    model: request.model,
                    content: message.content ?? "",
                    toolCalls: message.tool_calls,
                    done: true,
                    usage: response.reportedChatUsage,
                    thinking: response.reasoning,
                    doneReason: Self.openResponsesFinishReason(response.completion) == .length ? "length" : "stop"
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/chat",
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: startTime,
                    model: request.model,
                    tokensInput: response.inputTokenCount,
                    tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    temperature: request.temperature,
                    maxTokens: request.max_tokens,
                    finishReason: message.tool_calls?.isEmpty == false ? .toolCalls : .stop
                )
            } catch {
                let body = Self.ollamaGenerateErrorJSON(
                    error.localizedDescription,
                    type: Self.ollamaErrorType(for: error)
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                let status = Self.localRuntimeHTTPStatus(for: error)
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/chat",
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseStatus: Int(status.code),
                    startTime: startTime,
                    model: request.model,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    private struct OllamaGenerateOptions: Decodable, Sendable {
        let num_predict: Int?
        let temperature: Float?
        let top_p: Float?
        let stop: FlexibleStringArray?
    }

    private struct OllamaGenerateRequest: Decodable, Sendable {
        let model: String
        let prompt: String
        let system: String?
        let stream: Bool?
        let options: OllamaGenerateOptions?
    }

    private struct FlexibleStringArray: Decodable, Sendable {
        let values: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(String.self) {
                values = [value]
            } else {
                values = (try? container.decode([String].self)) ?? []
            }
        }
    }

    private func handleOllamaGenerate(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        var chatRequestDraft: ChatCompletionRequest
        do {
            chatRequestDraft = try Self.decodeOllamaGenerateRequest(data)
        } catch {
            let message = Self.ollamaBadRequestMessage(for: error)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: Self.ollamaErrorJSONBody(message)
            )
            logRequest(
                method: "POST",
                path: "/generate",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: message
            )
            return
        }
        chatRequestDraft.idempotencyKey = Self.httpIdempotencyKey(head: head)
        let chatRequest = chatRequestDraft

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .openai(type: "server_overloaded"),
                path: "/generate",
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: chatRequest.model
            )
        else { return }

        let shouldStream = chatRequest.stream ?? true
        if !shouldStream {
            handleOllamaGenerateNonStreaming(
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                request: chatRequest,
                admissionToken: admissionToken
            )
            return
        }

        let writer = OllamaGenerateNDJSONResponseWriter()
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        hop {
            writerBound.value.writeHeaders(ctx.value, extraHeaders: cors)
        }

        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logModel = chatRequest.model
        let logTemperature = chatRequest.temperature
        let logMaxTokens = chatRequest.max_tokens
        let logSelf = self
        let disconnected = installStreamingDisconnectHook(context: context)
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                try Task.checkCancellation()
                let stream = try await self.chatEngine.streamResponses(request: ResponsesInferenceRequest(chatCompletion: chatRequest))
                var accumulator = ResponsesGenerationAccumulator()
                var contentCoalescer = Self.StreamDeltaCoalescer(interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval)
                generation: for try await event in stream {
                    try Task.checkCancellation()
                    if disconnected.value { throw CancellationError() }
                    try accumulator.consume(event)
                    switch event {
                    case .reasoningDelta(let text):
                        hop { writerBound.value.writeThinking(text, model: chatRequest.model, context: ctx.value) }
                    case .outputTextDelta(let text):
                        if let chunk = contentCoalescer.append(text) {
                            hop { writerBound.value.writeContent(chunk, model: chatRequest.model, created: Int(Date().timeIntervalSince1970), context: ctx.value) }
                        }
                    case .responseCompleted: break generation
                    default: break
                    }
                }
                if let pending = contentCoalescer.flush() {
                    hop { writerBound.value.writeContent(pending, model: chatRequest.model, created: Int(Date().timeIntervalSince1970), context: ctx.value) }
                }
                let response = try accumulator.result()
                let finish = Self.openResponsesFinishReason(response.completion)
                guard finish != .cancelled, finish != .error, response.completion.functionCalls.isEmpty else {
                    throw ResponsesGenerationResult.CollectionError.incomplete(response.completion.stopReason)
                }
                let input = response.inputTokenCount, output = response.completion.tokenCount
                hop {
                    if let input { writerBound.value.setInputTokens(input) }
                    if let output { writerBound.value.setOutputTokens(output) }
                    writerBound.value.setDoneReason(finish == .length ? "length" : "stop")
                    writerBound.value.writeFinish(chatRequest.model, created: Int(Date().timeIntervalSince1970), context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(method: "POST", path: "/generate", userAgent: logUserAgent,
                    requestBody: logRequestBody, responseStatus: 200, startTime: logStartTime, model: logModel,
                    tokensInput: input, tokensOutput: output,
                    inputTokenSource: .reported, outputTokenSource: .reported, temperature: logTemperature,
                    maxTokens: logMaxTokens, finishReason: finish)
            } catch {
                hop {
                    writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/generate",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: logModel,
                    temperature: logTemperature,
                    maxTokens: logMaxTokens,
                    finishReason: .error,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    private func handleOllamaGenerateNonStreaming(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        request: ChatCompletionRequest,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logSelf = self
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                try Task.checkCancellation()
                let response = try await self.chatEngine.completeResponse(request: ResponsesInferenceRequest(chatCompletion: request))
                let content = try response.compatibilityAssistantMessage().content ?? ""
                let body = Self.ollamaGenerateJSON(
                    model: request.model,
                    response: content,
                    done: true,
                    usage: response.reportedChatUsage,
                    thinking: response.reasoning,
                    doneReason: Self.openResponsesFinishReason(response.completion) == .length ? "length" : "stop"
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/generate",
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: startTime,
                    model: request.model,
                    tokensInput: response.inputTokenCount,
                    tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    temperature: request.temperature,
                    maxTokens: request.max_tokens,
                    finishReason: .stop
                )
            } catch {
                let body = Self.ollamaGenerateErrorJSON(
                    error.localizedDescription,
                    type: Self.ollamaErrorType(for: error)
                )
                let headers = [("Content-Type", "application/json; charset=utf-8")] + cors
                let status = Self.localRuntimeHTTPStatus(for: error)
                hop {
                    logSelf.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: status,
                        headers: headers,
                        body: body
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/generate",
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseStatus: Int(status.code),
                    startTime: startTime,
                    model: request.model,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    private static func ollamaGenerateJSON(model: String, response: String, done: Bool, usage: Usage? = nil,
        thinking: String? = nil, doneReason: String = "stop") -> String {
        var object: [String: Any] = [
            "model": model,
            "created_at": Date().ISO8601Format(),
            "response": response,
            "done": done,
        ]
        if let thinking, !thinking.isEmpty { object["thinking"] = thinking }
        if done { object["done_reason"] = doneReason }
        if done, let usage {
            object["prompt_eval_count"] = usage.prompt_tokens
            object["eval_count"] = usage.completion_tokens
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical) else {
            return #"{"done":true}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func ollamaChatJSON(
        model: String,
        content: String,
        toolCalls: [ToolCall]? = nil,
        done: Bool,
        usage: Usage? = nil,
        thinking: String? = nil,
        doneReason: String = "stop"
    ) -> String {
        var message: [String: Any] = [
            "role": "assistant",
            "content": content,
        ]
        if let thinking, !thinking.isEmpty { message["thinking"] = thinking }
        if let toolCalls, !toolCalls.isEmpty {
            message["tool_calls"] = toolCalls.map { call in
                [
                    "function": [
                        "name": call.function.name,
                        "arguments": ollamaArguments(from: call.function.arguments),
                    ]
                ]
            }
        }
        var object: [String: Any] = [
            "model": model,
            "created_at": Date().ISO8601Format(),
            "message": message,
            "done": done,
        ]
        if done { object["done_reason"] = doneReason }
        if done, let usage {
            object["prompt_eval_count"] = usage.prompt_tokens
            object["eval_count"] = usage.completion_tokens
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return #"{"message":{"role":"assistant","content":""},"done":true}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func ollamaArguments(from json: String) -> Any {
        guard let data = json.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        else { return json }
        return object
    }

    private static func ollamaGenerateErrorJSON(_ message: String, type: String = "internal_error") -> String {
        let object: [String: Any] = [
            "error": [
                "message": message,
                "type": type,
            ],
            "done": true,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: .osaurusCanonical) else {
            return #"{"error":{"message":"internal error","type":"internal_error"},"done":true}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - SSE keepalive

    /// Spawn a background task that emits a `: ping\n\n` SSE comment
    /// every 15s, hopping back to the channel's event loop for each
    /// write. Comment lines are ignored by SSE clients per the spec
    /// but keep intermediate proxies from idling out long
    /// tool-execution or reasoning pauses. Callers must `cancel()` the
    /// returned task when their producer finishes.
    /// Install a channel-close hook for a streaming route: flips the returned
    /// flag and cancels the model's in-flight generation the moment the client
    /// disconnects, so a hangup stops GPU work on every streaming path. The
    /// `/chat/completions` streamer wires this inline; this is the shared
    /// version for the Anthropic / Responses / Ollama streamers. The streaming
    /// loop must poll the flag and `throw CancellationError()` when it's set.
    private func installStreamingDisconnectHook(
        context: ChannelHandlerContext
    ) -> SendableBool {
        let disconnected = SendableBool(false)
        context.channel.closeFuture.whenComplete { _ in
            disconnected.value = true
            // `runRequestTask` is registered on this same close future and
            // cancels the route task. AsyncStream termination propagates that
            // cancellation to the exact ModelRuntime generation wrapper.
        }
        return disconnected
    }

    private static func startSSEKeepalive(
        writer: NIOLoopBound<SSEResponseWriter>,
        channel: Channel,
        loop: EventLoop,
        ctx: NIOLoopBound<ChannelHandlerContext>,
        disconnected: SendableBool? = nil,
        intervalNanoseconds: UInt64 = 15_000_000_000
    ) -> Task<Void, Never> {
        Task<Void, Never>(priority: .background) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNanoseconds)
                if Task.isCancelled { return }
                guard channel.isActive else {
                    disconnected?.value = true
                    return
                }
                loop.execute {
                    guard channel.isActive else {
                        disconnected?.value = true
                        return
                    }
                    var buf = channel.allocator.buffer(capacity: 16)
                    buf.writeString(": ping\n\n")
                    let promise = loop.makePromise(of: Void.self)
                    promise.futureResult.whenFailure { _ in
                        disconnected?.value = true
                        ctx.value.close(promise: nil)
                    }
                    ctx.value.writeAndFlush(
                        NIOAny(HTTPServerResponsePart.body(.byteBuffer(buf))),
                        promise: promise
                    )
                    ctx.value.read()
                }
            }
        }
    }

    // MARK: - Request validation

    /// Convenience adapter over `RequestValidator.unsupportedSamplerReason`
    /// that pulls the relevant fields off a `ChatCompletionRequest`. The
    /// underlying logic lives at module scope so the eval kit can exercise
    /// it without depending on `HTTPHandler` / `ChatCompletionRequest`.
    nonisolated static func unsupportedSamplerReason(_ req: ChatCompletionRequest) -> String? {
        RequestValidator.responseFormatReason(req.response_format)
            ?? RequestValidator.unsupportedSamplerReason(
            n: req.n,
            responseFormatType: req.response_format?.type,
            logprobs: req.logprobs,
            topLogprobs: req.top_logprobs
        )
    }

    // MARK: - Token estimation

    /// Cheap char-based prompt-token estimate, mirrored on
    /// `ChatEngine.estimateInputTokens` so SSE `usage` chunks and
    /// non-stream `usage` totals are consistent. Includes assistant
    /// `tool_calls` payloads and `tool` role bodies.
    nonisolated static func estimatePromptTokens(_ messages: [ChatMessage]) -> Int {
        let totalChars = messages.reduce(0) { sum, msg in
            var chars = msg.content?.count ?? 0
            if let calls = msg.tool_calls {
                for call in calls {
                    chars += call.function.name.count
                    chars += call.function.arguments.count
                    chars += TokenEstimator.toolCallEnvelopeChars
                }
            }
            return sum + chars
        }
        return max(1, totalChars / TokenEstimator.charsPerToken)
    }

    // MARK: - Health Endpoint

    /// Await `operation`, but give up after `nanoseconds` and return `nil`.
    ///
    /// `/health` must answer even when the inference stack is wedged: the
    /// batch-diagnostics fetch chains awaits through the Registry actor and
    /// every per-engine actor, so a hung engine would otherwise hang the
    /// health endpoint (and suppress `LaunchGuard.noteHealthyHealthCheck()`)
    /// exactly when the process is sick. A structured task group cannot
    /// express this race — the group scope still waits for the wedged child
    /// after `cancelAll()` — so the fetch runs as an unstructured task that
    /// simply loses the race and is abandoned on timeout.
    static func awaitWithDeadline<T: Sendable>(
        nanoseconds: UInt64,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let (stream, continuation) = AsyncStream<T?>.makeStream()
        let work = Task { continuation.yield(await operation()) }
        let deadline = Task {
            try? await Task.sleep(nanoseconds: nanoseconds)
            continuation.yield(nil)
        }
        var first: T?
        for await value in stream {
            first = value
            break
        }
        continuation.finish()
        deadline.cancel()
        // Best-effort: a fetch wedged inside an actor await won't observe
        // cancellation, but a merely-slow one stops doing work sooner.
        if first == nil { work.cancel() }
        return first
    }

    static func cacheTopologyJSONObject(
        _ topology: ModelCacheTopologySnapshot
    ) -> [String: Any] {
        [
            "layer_count": topology.layerCount,
            "kv_layer_count": topology.kvLayerCount,
            "chunked_kv_layer_count": topology.chunkedKVLayerCount,
            "quantized_kv_layer_count": topology.quantizedKVLayerCount,
            "turbo_quant_kv_layer_count": topology.turboQuantKVLayerCount,
            "compilable_kv_layer_count": topology.compilableKVLayerCount,
            "compilable_turbo_quant_kv_layer_count": topology.compilableTurboQuantKVLayerCount,
            "rotating_kv_layer_count": topology.rotatingKVLayerCount,
            "compilable_rotating_kv_layer_count": topology.compilableRotatingKVLayerCount,
            "rotating_wrapper_layer_count": topology.rotatingWrapperLayerCount,
            "hybrid_pool_layer_count": topology.hybridPoolLayerCount,
            "mamba_layer_count": topology.mambaLayerCount,
            "compilable_mamba_layer_count": topology.compilableMambaLayerCount,
            "arrays_layer_count": topology.arraysLayerCount,
            "zaya_cca_layer_count": topology.zayaCCALayerCount,
            "cache_list_layer_count": topology.cacheListLayerCount,
            "requires_ssm_companion_state": topology.requiresSSMCompanionState,
            "requires_disk_backed_restore": topology.requiresDiskBackedCoordinatorRestore,
            "tags": topology.topologyTags,
        ] as [String: Any]
    }

    /// The container snapshot describes the model's baseline cache shape.
    /// Request-local TurboQuant conversion happens inside BatchEngine, so the
    /// admin surface must prefer the transition's post-conversion snapshot or
    /// it reports FP16 KV layers while the live cache is actually quantized.
    static func effectiveCacheTopology(
        baseline: ModelCacheTopologySnapshot?,
        turboQuantTransition: TurboQuantCacheTransitionSnapshot?
    ) -> ModelCacheTopologySnapshot? {
        turboQuantTransition?.after ?? baseline
    }

    static func turboQuantCacheTransitionJSONObject(
        _ transition: TurboQuantCacheTransitionSnapshot
    ) -> [String: Any] {
        [
            "converted_turbo_quant_kv_layer_count":
                transition.convertedTurboQuantKVLayerCount,
            "before": cacheTopologyJSONObject(transition.before),
            "after": cacheTopologyJSONObject(transition.after),
        ] as [String: Any]
    }

    /// Shape the `/health` `batch_diagnostics` block from a snapshot.
    /// Pure — extracted from the NIO-embedded endpoint body so the
    /// nil-snapshot and empty-depth-summary shapes are unit-testable.
    static func healthBatchDiagnosticsObject(_ snapshot: BatchDiagnosticsSnapshot?) -> Any {
        guard let d = snapshot else { return NSNull() }
        // A nil or empty depth summary both mean "no native-MTP models
        // resolved"; emit JSON null rather than an empty string so consumers
        // can key off null uniformly.
        let depths: Any
        if let summary = d.nativeMTPDepthSummary, !summary.isEmpty {
            depths = summary
        } else {
            depths = NSNull()
        }
        return [
            "pending": d.pendingCount,
            "active": d.activeCount,
            "active_high_watermark": d.activeHighWatermark,
            "configured_engine_capacity": d.configuredEngineCapacity,
            "nominal_available_capacity": d.nominalAvailableCapacity,
            "engine_capacity_summary": d.engineCapacitySummary as Any? ?? NSNull(),
            "accepting_requests": d.isAcceptingRequests,
            "native_mtp_models": d.nativeMTPModelCount,
            "native_mtp_depths": depths,
            "prefix_hits": d.prefixHits,
            "prefix_misses": d.prefixMisses,
            "disk_l2_hits": d.diskL2Hits,
            "disk_l2_misses": d.diskL2Misses,
            "disk_l2_stores": d.diskL2Stores,
            "ssm_companion_hits": d.ssmCompanionHits,
            "ssm_companion_misses": d.ssmCompanionMisses,
            "ssm_companion_rederives": d.ssmCompanionReDerives,
            "turboquant_compressions": d.turboQuantCompressions,
        ] as [String: Any]
    }

    /// `/health` returns liveness plus per-model in-flight counts and the
    /// list of currently-loaded models. External observers can use this to
    /// detect contention without scraping logs (one model starving the
    /// others, eviction churn under sustained load, etc.).
    private func handleHealthEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        method: String,
        path: String
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let version = head.version
        let logSelf = self
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logMethod = method
        let logPath = path

        runRequestTask(priority: .userInitiated) {
            let inflight = await ModelLease.shared.snapshot()
            let cached = await ModelRuntime.shared.cachedModelSummaries()
            let residency = await ModelResidencyManager.shared.snapshots()
            let residencyByName = Dictionary(uniqueKeysWithValues: residency.map { ($0.modelName, $0) })
            let now = Date()
            let loaded = cached.map { $0.name }
            let current = cached.first(where: { $0.isCurrent })?.name as Any? ?? NSNull()

            var inflightObj: [String: Any] = [:]
            for (name, count) in inflight { inflightObj[name] = count }

            let residentModels: [[String: Any]] = cached.map { summary in
                var row: [String: Any] = [
                    "name": summary.name,
                    "is_current": summary.isCurrent,
                    "inflight": inflight[summary.name] ?? 0,
                ]
                if let draftStrategy = summary.draftStrategyDescription {
                    row["draft_strategy"] = draftStrategy
                } else {
                    row["draft_strategy"] = NSNull()
                }
                if let nativeMTPDepth = summary.nativeMTPDepth {
                    row["native_mtp_depth"] = nativeMTPDepth
                } else {
                    row["native_mtp_depth"] = NSNull()
                }
                if let unloadAt = residencyByName[summary.name]?.unloadAt {
                    row["idle_unload_at"] = unloadAt.ISO8601Format()
                    row["idle_seconds_remaining"] =
                        max(0, Int(ceil(unloadAt.timeIntervalSince(now))))
                } else {
                    row["idle_unload_at"] = NSNull()
                    row["idle_seconds_remaining"] = NSNull()
                }
                return row
            }

            // Diagnostics surface (hang/overload triage without scraping logs):
            // HTTP admission depth, distillation queue, sandbox state, the last
            // recovered MLX error, live chat count, vector-index failures, and
            // the last RAM feasibility verdict.
            let httpInflight = HTTPInferenceAdmission.shared.inflightCount
            let httpLimit = Self.httpInferenceAdmissionLimit()
            let chatActive = await InferenceLoadCoordinator.shared.activeCount
            let distill = await DistillationCoordinator.shared.snapshot()
            let indexFailures = await MemorySearchService.shared.indexFailures()
            let sandboxStatus = await MainActor.run {
                String(describing: SandboxManager.State.shared.status)
            }
            let mlxLastError: Any = MLXErrorRecovery.lastError as Any? ?? NSNull()
            let ramSnapshot = await ModelRuntime.shared.lastRAMFeasibilitySnapshot()
            let ramFeasibility: Any
            if let f = ramSnapshot {
                ramFeasibility =
                    [
                        "model": f.modelName,
                        "verdict": f.verdict.rawValue,
                        "incoming_weights_bytes": f.incomingWeightsBytes,
                        "incoming_load_footprint_bytes": f.incomingLoadFootprintBytes,
                        "resident_weights_bytes": f.residentWeightsBytes,
                        "kv_headroom_bytes": f.kvHeadroomBytes,
                        "projected_bytes": f.projectedBytes,
                        "physical_memory_bytes": f.physicalMemoryBytes,
                        "available_memory_bytes": f.availableMemoryBytes,
                        "required_available_bytes": f.requiredAvailableBytes,
                        "soft_limit_bytes": f.softLimitBytes,
                        "hard_limit_bytes": f.hardLimitBytes,
                        "automatic_memory_limits_disabled":
                            f.automaticMemoryLimitsDisabled,
                        // What Metal actually keeps resident. A load past this
                        // is paged by macOS rather than refused, so support
                        // needs to see it to explain a "fits but crawls" model.
                        "gpu_budget_bytes": f.gpuBudgetBytes,
                        "exceeds_gpu_budget": f.exceedsGPUBudget,
                    ] as [String: Any]
            } else {
                ramFeasibility = NSNull()
            }

            // Cache-effectiveness and speculation counters, aggregated across
            // every resolved BatchEngine. The Settings panel already renders
            // these; exposing them here lets benchmark/regression tooling
            // attribute a TTFT change to its cause (prefix hit vs miss, MTP
            // engaged vs fallen back) instead of guessing from timings.
            //
            // The fetch is raced against a 1-second deadline: it chains
            // awaits through the Registry actor and every per-engine actor,
            // and a wedged engine must not wedge /health (or block
            // LaunchGuard.noteHealthyHealthCheck) exactly when the process
            // is sick. On timeout the block is JSON null and
            // `batch_diagnostics_timeout: true` is added at the top level.
            let batchDiagFetch: BatchDiagnosticsSnapshot?? = await Self.awaitWithDeadline(
                nanoseconds: 1_000_000_000
            ) {
                await MLXBatchAdapter.snapshotDiagnostics()
            }
            let batchDiagTimedOut = (batchDiagFetch == nil)
            let batchDiagnostics = Self.healthBatchDiagnosticsObject(
                batchDiagFetch.flatMap { $0 }
            )

            let memoryConfig = MemoryConfigurationStore.load()
            let localModelScan: Any = ModelManager.localModelsScanDiagnosticJSONObject() as Any? ?? NSNull()
            var obj: [String: Any] = [
                "status": "healthy",
                "timestamp": Date().ISO8601Format(),
                "hardware": ChipProfile.current.healthJSONObject(),
                "loaded": loaded,
                "current_model": current,
                "inflight": inflightObj,
                "resident_models": residentModels,
                "memory_enabled": memoryConfig.enabled,
                "memory_database_open": MemoryDatabase.shared.isOpen,
                "http_inflight": httpInflight,
                "http_inference_limit": httpLimit,
                "chat_active": chatActive,
                "distillation": ["queued": distill.queued, "active": distill.active],
                "sandbox_status": sandboxStatus,
                "mlx_last_error": mlxLastError,
                "index_failures": indexFailures,
                "local_model_scan": localModelScan,
                "ram_feasibility": ramFeasibility,
                "batch_diagnostics": batchDiagnostics,
                "persistence": PersistenceHealth.shared.snapshot(),
                // Descriptor-exhaustion early warning (APPLE-MACOS-19T died
                // fatally at EMFILE with zero prior signal). A steadily
                // climbing count across restarts is a leak.
                "open_file_descriptors": SharedEventLoopGroups.openFileDescriptorCount() as Any? ?? NSNull(),
                "open_connections": ConnectionLimitHandler.currentCount,
            ]
            if batchDiagTimedOut {
                obj["batch_diagnostics_timeout"] = true
            }

            // A served /health means the process is alive and responsive —
            // clear any crash-loop safe mode and bring skipped subsystems back.
            await MainActor.run { LaunchGuard.noteHealthyHealthCheck() }
            let data = try? JSONSerialization.data(withJSONObject: obj, options: .osaurusCanonical)
            let body = data.flatMap { String(decoding: $0, as: UTF8.self) } ?? "{}"
            let headers: [(String, String)] =
                [("Content-Type", "application/json; charset=utf-8")]
                + cors

            hop {
                logSelf.sendResponse(
                    context: ctx.value,
                    version: version,
                    status: .ok,
                    headers: headers,
                    body: body
                )
            }
            logSelf.logRequest(
                method: logMethod,
                path: logPath,
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: body,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    // MARK: - Models Endpoints

    private func handleModelsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logSelf = self
        // Snapshot on the event loop: a paired peer (agent-scoped key) gets
        // an empty catalog until the owner shares inference. See
        // `PeerInferenceSharing`.
        let hideCatalogFromPeer = Self.peerModelCatalogIsHidden(
            authedAudience: stateRef.value.authedAudience,
            authedScopeIsMaster: stateRef.value.authedScopeIsMaster,
            peerInferenceEnabled: peerInferenceEnabled
        )

        runRequestTask(priority: .userInitiated) {
            var models: [OpenAIModel] = []
            if !hideCatalogFromPeer {
                // Get local models (filtered by the per-model exposure settings)
                let exposure = ModelExposureStore.shared
                models = MLXService.getAvailableModels()
                    .filter { exposure.isExposed(id: $0, kind: .local) }
                    .map { OpenAIModel(modelName: $0) }
                if FoundationModelService.isDefaultModelAvailable(),
                    exposure.isExposed(id: "foundation", kind: .local)
                {
                    models.insert(OpenAIModel(modelName: "foundation"), at: 0)
                }

                // Remote provider startup may be blocked on Keychain auth. Keep
                // local model listing responsive and append remote models only
                // when the MainActor snapshot is immediately available.
                let remoteModels = await Self.remoteOpenAIModelsSnapshot()
                models.append(contentsOf: remoteModels)
            }

            let response = ModelsResponse(data: models)
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(response)).map { String(decoding: $0, as: UTF8.self) }
                ?? "{}"

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: "/models",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    private func handleTagsEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logSelf = self
        // Same peer gate as `/models`: paired peers see an empty catalog
        // until the owner shares inference.
        let hideCatalogFromPeer = Self.peerModelCatalogIsHidden(
            authedAudience: stateRef.value.authedAudience,
            authedScopeIsMaster: stateRef.value.authedScopeIsMaster,
            peerInferenceEnabled: peerInferenceEnabled
        )

        runRequestTask(priority: .userInitiated) {
            let now = Date().ISO8601Format()

            // Get local models (filtered by the per-model exposure settings)
            let exposure = ModelExposureStore.shared
            var models = MLXService.getAvailableModels()
                .filter { !hideCatalogFromPeer && exposure.isExposed(id: $0, kind: .local) }
                .map { name -> OpenAIModel in
                    var m = OpenAIModel(from: name)
                    m.name = name
                    m.model = name
                    m.modified_at = now
                    m.size = 0
                    m.digest = ""
                    m.details = ModelDetails.localMLXModelDetails(for: name)
                    return m
                }

            if !hideCatalogFromPeer,
                FoundationModelService.isDefaultModelAvailable(),
                exposure.isExposed(id: "foundation", kind: .local)
            {
                var fm = OpenAIModel(modelName: "foundation")
                fm.name = "foundation"
                fm.model = "foundation"
                fm.modified_at = now
                fm.size = 0
                fm.digest = ""
                fm.details = ModelDetails(
                    parent_model: "",
                    format: "native",
                    family: "foundation",
                    families: ["foundation"],
                    parameter_size: "",
                    quantization_level: ""
                )
                models.insert(fm, at: 0)
            }

            // Keep Ollama tags usable for local models even if remote
            // provider auth is blocked during app startup.
            let remoteModels = hideCatalogFromPeer ? [] : await Self.remoteOpenAIModelsSnapshot()
            for var remoteModel in remoteModels {
                remoteModel.modified_at = now
                remoteModel.size = 0
                remoteModel.digest = ""
                remoteModel.name = remoteModel.id
                remoteModel.model = remoteModel.id
                remoteModel.details = ModelDetails(
                    parent_model: "",
                    format: "remote",
                    family: remoteModel.owned_by,
                    families: [remoteModel.owned_by],
                    parameter_size: "",
                    quantization_level: ""
                )
                models.append(remoteModel)
            }

            let payload = ["models": models]
            let json =
                (try? JSONEncoder.osaurusCanonical().encode(payload)).map { String(decoding: $0, as: UTF8.self) }
                ?? "{}"

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: "/tags",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: json,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    private static func remoteOpenAIModelsSnapshot(timeoutNanoseconds: UInt64 = 250_000_000) async
        -> [OpenAIModel]
    {
        await withCheckedContinuation { continuation in
            let once = OneShotContinuation<[OpenAIModel]>()
            let modelsTask = Task {
                let models = await MainActor.run {
                    RemoteProviderManager.shared.getOpenAIModels()
                }
                _ = once.resume(continuation, returning: models)
            }
            Task {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                if once.resume(continuation, returning: []) {
                    modelsTask.cancel()
                }
            }
        }
    }

    private func handleShowEndpoint(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        struct ShowRequest: Decodable {
            let model: String

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let model = try container.decodeIfPresent(String.self, forKey: .model) {
                    self.model = model
                } else {
                    self.model = try container.decode(String.self, forKey: .name)
                }
            }

            private enum CodingKeys: String, CodingKey {
                case model, name
            }
        }

        guard let req = try? JSONDecoder().decode(ShowRequest.self, from: data) else {
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            let errorBody =
                #"{"error":{"message":"Invalid request: expected {\"model\": \"<model_id>\"}","type":"invalid_request_error"}}"#
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: errorBody
            )
            logRequest(
                method: "POST",
                path: "/show",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseBody: errorBody,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request format"
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logSelf = self
        let modelName = req.model

        runRequestTask(priority: .userInitiated) {
            // Handle "foundation" model specially
            if modelName.lowercased() == "foundation" || modelName.lowercased() == "default" {
                if FoundationModelService.isDefaultModelAvailable() {
                    let response: [String: Any] = [
                        "modelfile": "",
                        "parameters": "",
                        "template": "",
                        "details": [
                            "parent_model": "",
                            "format": "native",
                            "family": "foundation",
                            "families": ["foundation"],
                            "parameter_size": "",
                            "quantization_level": "",
                        ],
                        "model_info": [
                            "general.architecture": "foundation",
                            "general.name": "Apple Foundation Model",
                        ],
                        "capabilities": ["completion"],
                    ]
                    let jsonData =
                        (try? JSONSerialization.data(withJSONObject: response, options: .osaurusCanonical))
                        ?? Data("{}".utf8)
                    let json = String(decoding: jsonData, as: UTF8.self)
                    hop {
                        var headers = [("Content-Type", "application/json; charset=utf-8")]
                        headers.append(contentsOf: cors)
                        self.sendResponse(
                            context: ctx.value,
                            version: head.version,
                            status: .ok,
                            headers: headers,
                            body: json
                        )
                    }
                    logSelf.logRequest(
                        method: "POST",
                        path: "/show",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseBody: json,
                        responseStatus: 200,
                        startTime: logStartTime,
                        model: "foundation"
                    )
                    return
                } else {
                    let errorBody =
                        #"{"error":{"message":"Foundation model not available","type":"invalid_request_error"}}"#
                    hop {
                        var headers = [("Content-Type", "application/json; charset=utf-8")]
                        headers.append(contentsOf: cors)
                        self.sendResponse(
                            context: ctx.value,
                            version: head.version,
                            status: .notFound,
                            headers: headers,
                            body: errorBody
                        )
                    }
                    logSelf.logRequest(
                        method: "POST",
                        path: "/show",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseBody: errorBody,
                        responseStatus: 404,
                        startTime: logStartTime,
                        errorMessage: "Foundation model not available"
                    )
                    return
                }
            }

            // Try to load model info for MLX models
            guard let modelInfo = ModelInfo.load(modelId: modelName) else {
                let errorBody =
                    #"{"error":{"message":"Model not found: \#(modelName)","type":"invalid_request_error"}}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .notFound,
                        headers: headers,
                        body: errorBody
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/show",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: errorBody,
                    responseStatus: 404,
                    startTime: logStartTime,
                    errorMessage: "Model not found: \(modelName)"
                )
                return
            }

            let response = modelInfo.toShowResponse()
            let jsonData = (try? JSONEncoder.osaurusCanonical().encode(response)) ?? Data("{}".utf8)
            let json = String(decoding: jsonData, as: UTF8.self)

            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: json
                )
            }
            logSelf.logRequest(
                method: "POST",
                path: "/show",
                userAgent: logUserAgent,
                requestBody: logRequestBody,
                responseBody: json,
                responseStatus: 200,
                startTime: logStartTime,
                model: modelName
            )
        }
    }

    // MARK: - Minimal MCP-style endpoints (same port)

    /// The harness token this request carries: the one the auth gate already
    /// bound, or one presented on the bridge header from a loopback caller
    /// that loopback trust let past the gate.
    private func resolvedHarnessGrant(head: HTTPRequestHead) -> HarnessGrant? {
        if let bound = stateRef.value.harnessGrant { return bound }
        guard
            let token = HarnessGrantStore.shared.presentedToken(
                bridgeHeader: head.headers.first(name: HarnessGrantStore.headerName),
                authorization: head.headers.first(name: "Authorization")
            )
        else { return nil }
        return HarnessGrantStore.shared.resolve(token)
    }

    private func handleMCPListTools(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logSelf = self
        let harnessGrant = resolvedHarnessGrant(head: head)
        // Same contract as `/mcp/call`: a revoked token must not fall back to
        // the unscoped loopback catalog.
        if harnessGrant == nil, !(head.headers.first(name: HarnessGrantStore.headerName) ?? "").isEmpty {
            let message = "This agent token is invalid or has been revoked."
            sendResponse(
                context: context,
                version: head.version,
                status: .unauthorized,
                headers: [("Content-Type", "application/json; charset=utf-8")] + cors,
                body: #"{"error":"harness_token_invalid","message":"\#(message)"}"#
            )
            logRequest(
                method: "GET",
                path: "/mcp/tools",
                userAgent: userAgent,
                requestBody: nil,
                responseStatus: 401,
                startTime: startTime,
                errorMessage: message
            )
            return
        }
        runRequestTask(priority: .userInitiated) {
            // External callers never see app-only tool classes; `/mcp/call`
            // refuses the same deny list too. A harness token narrows the
            // list further to what its agent may call. Workflow tools need a
            // chat agent bound, which only a live harness token provides.
            let entries = await MainActor.run {
                ToolRegistry.shared.listTools().filter { entry in
                    guard entry.enabled, !ToolRegistry.externallyDeniedToolNames.contains(entry.name) else {
                        return false
                    }
                    guard let harnessGrant else {
                        return !ToolRegistry.shared.requiresAgentContext(entry.name)
                    }
                    return HarnessGrantStore.agentPolicyAllows(harnessGrant, toolName: entry.name)
                }
            }
            // The Architect reads only what a workflow step can reference,
            // with the same narrowed schema its built-in loop gets.
            let architectInspect = harnessGrant?.agentId == Agent.architectId
            let tools = entries.map { e in
                let narrowed = architectInspect && e.name == "osaurus_inspect"
                let bridgedClarify = harnessGrant != nil && e.name == HarnessClarifyBridge.toolName
                var obj: [String: Any] = [
                    "name": e.name,
                    "description": narrowed
                        ? OsaurusInspectTool.architectDescription
                        : bridgedClarify ? HarnessClarifyBridge.description : e.description,
                ]
                if let params = narrowed ? OsaurusInspectTool.architectParameters : e.parameters {
                    obj["inputSchema"] = params.anyValue
                }
                return obj
            }
            let payload: [String: Any] = ["tools": tools]
            // Sorted keys: external MCP clients may byte-compare or hash
            // schema bytes. See `JSONDeterminism.swift`.
            let data =
                (try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical))
                ?? Data("{}".utf8)
            let mcpToolsBody = String(decoding: data, as: UTF8.self)
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .ok,
                    headers: headers,
                    body: mcpToolsBody
                )
            }
            logSelf.logRequest(
                method: "GET",
                path: "/mcp/tools",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: mcpToolsBody,
                responseStatus: 200,
                startTime: logStartTime
            )
        }
    }

    private func handleMCPCallTool(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        // Tool calls attributed to the Default agent are not exposable
        // externally. A PRESENT header must parse to a valid custom-agent
        // UUID — a malformed value used to skip the guard entirely, which
        // was a trivial bypass. Unattributed (no header) calls keep
        // working for the documented MCP bridge flow: they execute with NO
        // agent context bound, so they can never act as the built-in
        // agent, and the external deny list below blocks workspace-
        // mutating tool classes regardless.
        if let header = head.headers.first(name: "X-Osaurus-Agent-Id") {
            let agentUUID = UUID(uuidString: header)
            let rejection: (code: String, message: String)? = {
                if agentUUID == nil {
                    return (
                        "invalid_agent",
                        "X-Osaurus-Agent-Id must be a valid agent UUID."
                    )
                }
                if let guardError = Agent.rejectBuiltInForExternalSurface(
                    agentUUID,
                    source: "http/mcp/call"
                ) {
                    return (guardError.code, guardError.message)
                }
                return nil
            }()
            if let rejection {
                let bodyJSON = #"{"error":"\#(rejection.code)","message":"\#(rejection.message)"}"#
                sendResponse(
                    context: context,
                    version: head.version,
                    status: .forbidden,
                    headers: [("Content-Type", "application/json; charset=utf-8")],
                    body: bodyJSON
                )
                logRequest(
                    method: "POST",
                    path: "/mcp/call",
                    userAgent: userAgent,
                    requestBody: requestBodyString,
                    responseStatus: 403,
                    startTime: startTime,
                    errorMessage: rejection.message
                )
                return
            }
        }

        struct CallBody: Decodable {
            let name: String
            let arguments: [String: JSONValue]?
        }

        guard let req = try? JSONDecoder().decode(CallBody.self, from: data) else {
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: [("Content-Type", "text/plain; charset=utf-8")],
                body: "Invalid request format"
            )
            logRequest(
                method: "POST",
                path: "/mcp/call",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request format"
            )
            return
        }

        let argsData = try? JSONEncoder.osaurusCanonical().encode(req.arguments ?? [:])
        let argsJSON = argsData.map { String(decoding: $0, as: UTF8.self) } ?? "{}"

        // External deny list: app-only tool classes are never invocable
        // through the MCP bridge (they're also hidden from `/mcp/tools`).
        // Refuse before any schema validation or gating.
        if ToolRegistry.externallyDeniedToolNames.contains(req.name) {
            let message =
                "'\(req.name)' is not available to external callers. App-only tools can only run from the Osaurus app."
            let bodyJSON = #"{"error":"tool_not_exposable","message":"\#(message)"}"#
            sendResponse(
                context: context,
                version: head.version,
                status: .forbidden,
                headers: [("Content-Type", "application/json; charset=utf-8")],
                body: bodyJSON
            )
            logRequest(
                method: "POST",
                path: "/mcp/call",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 403,
                startTime: startTime,
                errorMessage: message
            )
            return
        }

        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let cors = stateRef.value.corsHeaders
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        let toolName = req.name
        let harnessTokenPresented = !(head.headers.first(name: HarnessGrantStore.headerName) ?? "").isEmpty
        let harnessGrant = resolvedHarnessGrant(head: head)
        let harnessToolCallId = HarnessBridgeCall.toolCallId(
            fromHeader: head.headers.first(name: HarnessBridgeCall.toolCallIdHeader))
        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logSelf = self
        runRequestTask(priority: .userInitiated) {
            let toolCallStartTime = Date()
            // Recorded before the response goes out, so the harness's tool
            // card can find it when the harness reports the call finished.
            func recordBridgeCall(_ result: String, isError: Bool) async {
                guard let chatId = harnessGrant?.chatId else { return }
                await HarnessBridgeCalls.shared.record(
                    .init(
                        toolCallId: harnessToolCallId, name: toolName, arguments: argsJSON, result: result,
                        isError: isError, durationMs: Date().timeIntervalSince(toolCallStartTime) * 1000),
                    chatId: chatId)
            }
            do {
                // Validate against schema if available
                let (schema, validatedJSON) = await MainActor.run {
                    (
                        ToolRegistry.shared.parametersForTool(name: toolName),
                        ToolRegistry.shared.normalizedArgumentsForTool(name: toolName, argumentsJSON: argsJSON)
                    )
                }
                if let schema {
                    let argsObject: Any =
                        (try? JSONSerialization.jsonObject(with: Data(validatedJSON.utf8))) as? [String: Any] ?? [:]
                    let res = SchemaValidator.validate(arguments: argsObject, against: schema)
                    if res.isValid == false {
                        let message = res.errorMessage ?? "Invalid arguments"
                        let payload: [String: Any] = [
                            "content": [["type": "text", "text": message]],
                            "isError": true,
                        ]
                        let data =
                            (try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical))
                            ?? Data("{}".utf8)
                        let body = String(decoding: data, as: UTF8.self)
                        await recordBridgeCall(message, isError: true)
                        hop {
                            var headers = [("Content-Type", "application/json; charset=utf-8")]
                            headers.append(contentsOf: cors)
                            self.sendResponse(
                                context: ctx.value,
                                version: head.version,
                                status: .ok,
                                headers: headers,
                                body: body
                            )
                        }
                        let toolLog = ToolCallLog(
                            name: toolName,
                            arguments: argsJSON,
                            result: message,
                            durationMs: Date().timeIntervalSince(toolCallStartTime) * 1000,
                            isError: true
                        )
                        logSelf.logRequest(
                            method: "POST",
                            path: "/mcp/call",
                            userAgent: logUserAgent,
                            requestBody: logRequestBody,
                            responseStatus: 200,
                            startTime: logStartTime,
                            toolCalls: [toolLog]
                        )
                        return
                    }
                }

                // Belt-and-braces: the registry re-checks the external deny
                // list under this flag even if a new entry point forgets
                // the name-based preflight above.
                let isEnabled = await MainActor.run {
                    ToolRegistry.shared.isGlobalEnabled(toolName)
                }
                if !isEnabled {
                    let message = "Tool '\(toolName)' is disabled in Osaurus settings."
                    let payload: [String: Any] = [
                        "content": [["type": "text", "text": message]],
                        "isError": true,
                    ]
                    let data =
                        (try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical))
                        ?? Data("{}".utf8)
                    let body = String(decoding: data, as: UTF8.self)
                    await recordBridgeCall(message, isError: true)
                    hop {
                        var headers = [("Content-Type", "application/json; charset=utf-8")]
                        headers.append(contentsOf: cors)
                        self.sendResponse(
                            context: ctx.value,
                            version: head.version,
                            status: .ok,
                            headers: headers,
                            body: body
                        )
                    }
                    logSelf.logRequest(
                        method: "POST",
                        path: "/mcp/call",
                        userAgent: logUserAgent,
                        requestBody: logRequestBody,
                        responseStatus: 200,
                        startTime: logStartTime,
                        errorMessage: message
                    )
                    return
                }

                // Restore the chat identity the process boundary dropped.
                //
                // A harness's tool call reaches this handler as an ordinary
                // loopback request, so the `@TaskLocal` agent id its in-process
                // peers rely on is gone. A live token — minted per harness
                // process, handed only to that child, revoked when it exits —
                // is proof of which chat this call belongs to, so the agent it
                // names is bound for the duration of this execution.
                //
                // `isExternalSurface` stays true: the caller is still out of
                // process, so every other external restriction (the deny list
                // above, unattended-prompt refusal) continues to apply. This
                // grants attribution, not trust. The exception is a call the
                // person is watching (`HarnessBridgeCall.attendedScope`): it
                // runs as the open chat's own call, with its folder and prompts.
                let bridgeGrant = harnessGrant

                let result: String
                if harnessTokenPresented, bridgeGrant == nil {
                    // A caller that opts into attribution must present a live
                    // token. Falling back to ordinary loopback semantics would
                    // let a revoked token silently shed scope.
                    result = ToolEnvelope.failure(
                        kind: .rejected,
                        message: "This agent token is invalid or has been revoked.",
                        tool: toolName,
                        retryable: false
                    )
                } else if let bridgeGrant, HarnessGrantStore.builtInLoopToolNames.contains(toolName) {
                    let refusal = await MainActor.run {
                        AgentManager.shared.harnessUnsupportedError(for: bridgeGrant.agentId)
                    }
                    result = ToolEnvelope.failure(
                        kind: .unavailable,
                        message: refusal?.localizedDescription
                            ?? "Tool '\(toolName)' runs Osaurus's own agent loop and can't be called with an agent token.",
                        tool: toolName,
                        retryable: false
                    )
                } else if let bridgeGrant,
                    !(await MainActor.run { HarnessGrantStore.agentPolicyAllows(bridgeGrant, toolName: toolName) })
                {
                    // The stdio proxy also filters this surface, but it is not
                    // the trust boundary: a harness with a shell can make a
                    // direct loopback request. Enforce the token's scope at the
                    // receiving server before binding agent identity.
                    result = ToolEnvelope.failure(
                        kind: .rejected,
                        message: "Tool '\(toolName)' is outside this agent token's scope.",
                        tool: toolName,
                        retryable: false
                    )
                } else if bridgeGrant?.agentId == nil,
                    await MainActor.run(body: { ToolRegistry.shared.requiresAgentContext(toolName) })
                {
                    // Workflow tools run against the calling chat's agent;
                    // with none bound they would fail opaquely mid-run. The
                    // listing hides them for the same caller.
                    result = ToolEnvelope.failure(
                        kind: .rejected,
                        message:
                            "Tool '\(toolName)' needs a chat agent and is not available to external callers without a bridge grant.",
                        tool: toolName,
                        retryable: false
                    )
                } else {
                    let chatId = bridgeGrant?.chatId
                    let attended = await MainActor.run {
                        HarnessBridgeCall.attendedScope(grant: bridgeGrant, toolName: toolName)
                    }
                    result = try await HarnessBridgeCalls.shared.run(chatId: chatId) {
                        try await Self.executeBridgeCall(
                            toolName: toolName,
                            argumentsJSON: argsJSON,
                            grant: bridgeGrant,
                            attended: attended,
                            toolCallId: harnessToolCallId
                        )
                    }
                }
                // MCP transport stays HTTP 200; tool-level failure is signaled
                // via isError when the body is a non-throwing ToolEnvelope.failure
                // (or legacy error shape). Compute once for response + log.
                let isError = ToolEnvelope.isError(result)
                let payload: [String: Any] = [
                    "content": [["type": "text", "text": result]],
                    "isError": isError,
                ]
                let d =
                    (try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical))
                    ?? Data("{}".utf8)
                let body = String(decoding: d, as: UTF8.self)
                await recordBridgeCall(result, isError: isError)
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: body
                    )
                }
                let toolLog = ToolCallLog(
                    name: toolName,
                    arguments: argsJSON,
                    result: result,
                    durationMs: Date().timeIntervalSince(toolCallStartTime) * 1000,
                    isError: isError
                )
                logSelf.logRequest(
                    method: "POST",
                    path: "/mcp/call",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    toolCalls: [toolLog]
                )
            } catch {
                let payload: [String: Any] = [
                    "content": [["type": "text", "text": error.localizedDescription]],
                    "isError": true,
                ]
                let d =
                    (try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical))
                    ?? Data("{}".utf8)
                let body = String(decoding: d, as: UTF8.self)
                await recordBridgeCall(error.localizedDescription, isError: true)
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: body
                    )
                }
                let toolLog = ToolCallLog(
                    name: toolName,
                    arguments: argsJSON,
                    result: error.localizedDescription,
                    durationMs: Date().timeIntervalSince(toolCallStartTime) * 1000,
                    isError: true
                )
                logSelf.logRequest(
                    method: "POST",
                    path: "/mcp/call",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    toolCalls: [toolLog],
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    /// Runs a `/mcp/call` tool under the identity its harness token proves.
    /// The chat id is bound in the form chats key their state by
    /// (`UUID.uuidString`), so the Architect's draft tools find the draft of
    /// the chat this harness serves.
    static func executeBridgeCall(
        toolName: String,
        argumentsJSON: String,
        grant: HarnessGrant?,
        attended: HarnessBridgeCall.AttendedScope?,
        toolCallId: String?
    ) async throws -> String {
        let chatId = grant?.chatId
        if toolName == HarnessClarifyBridge.toolName, let chatId, grant?.agentId == Agent.architectId {
            return await HarnessClarifyBridge.execute(chatId: chatId, argumentsJSON: argumentsJSON)
        }
        let sessionId = chatId?.uuidString ?? ChatExecutionContext.currentSessionId
        let execute: @Sendable () async throws -> String = {
            try await ChatExecutionContext.$currentAgentId.withValue(grant?.agentId) {
                try await ChatExecutionContext.$harnessTokenAgentId.withValue(grant?.agentId) {
                    try await ChatExecutionContext.$harnessChatId.withValue(chatId) {
                        try await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                            try await ChatExecutionContext.$currentToolCallId.withValue(
                                toolCallId ?? ChatExecutionContext.currentToolCallId
                            ) {
                                try await ToolRegistry.shared.execute(name: toolName, argumentsJSON: argumentsJSON)
                            }
                        }
                    }
                }
            }
        }
        guard let attended else {
            return try await ChatExecutionContext.$isExternalSurface.withValue(true) {
                try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(true) {
                    try await execute()
                }
            }
        }
        return try await ChatExecutionContext.$isExternalSurface.withValue(false) {
            try await ChatExecutionContext.$denyUnapprovedToolPrompts.withValue(false) {
                try await ChatExecutionContext.$currentSessionSource.withValue(.chat) {
                    try await ChatExecutionContext.$currentFolderRoot.withValue(attended.folderRoot) {
                        try await execute()
                    }
                }
            }
        }
    }

    // MARK: - Anthropic Messages API

    private func handleAnthropicMessages(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        // Parse Anthropic request
        guard let anthropicReq = try? JSONDecoder().decode(AnthropicMessagesRequest.self, from: data) else {
            let error = AnthropicError(message: "Invalid request format", errorType: "invalid_request_error")
            let errorJson =
                (try? JSONEncoder.osaurusCanonical().encode(error)).map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"type":"error","error":{"type":"invalid_request_error","message":"Invalid request format"}}"#
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: errorJson
            )
            logRequest(
                method: "POST",
                path: "/messages",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: "Invalid request format"
            )
            return
        }

        // Convert to internal format
        var internalReq: ResponsesInferenceRequest
        do {
            internalReq = try anthropicReq.toResponsesInferenceRequest()
            internalReq.context.idempotencyKey = Self.httpIdempotencyKey(head: head)
        } catch {
            let response = AnthropicError(message: error.localizedDescription, errorType: "invalid_request_error")
            let body = (try? JSONEncoder.osaurusCanonical().encode(response)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            sendResponse(context: context, version: head.version, status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")] + stateRef.value.corsHeaders, body: body)
            return
        }

        if rejectInvalidHTTPToolChoice(internalReq, head: head, context: context,
            flavor: .anthropic(errorType: "invalid_request_error"), path: "/messages",
            startTime: startTime, userAgent: userAgent, requestBody: requestBodyString) { return }

        // Generate response ID
        let messageId = Self.shortId(prefix: "msg_")
        let model = anthropicReq.model

        // Determine if streaming
        let wantsStream = anthropicReq.stream ?? false

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .anthropic(errorType: "overloaded_error"),
                path: "/messages",
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: model
            )
        else { return }

        if wantsStream {
            handleAnthropicMessagesStreaming(
                anthropicReq: anthropicReq,
                internalReq: internalReq,
                messageId: messageId,
                model: model,
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                admissionToken: admissionToken
            )
        } else {
            handleAnthropicMessagesNonStreaming(
                anthropicReq: anthropicReq,
                internalReq: internalReq,
                messageId: messageId,
                model: model,
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                admissionToken: admissionToken
            )
        }
    }

    private func handleAnthropicMessagesStreaming(
        anthropicReq: AnthropicMessagesRequest,
        internalReq: ResponsesInferenceRequest,
        messageId: String,
        model: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let writer = AnthropicSSEResponseWriter()
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)

        hop {
            writerBound.value.writeHeaders(ctx.value, extraHeaders: cors)
            writerBound.value.writeMessageStart(messageId: messageId, model: model, inputTokens: nil,
                context: ctx.value, deferUntilInput: true)
        }

        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logModel = model
        let logSelf = self
        let disconnected = installStreamingDisconnectHook(context: context)

        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)
            var emittedSemanticDelta = false
            func markSemanticDeltaIfChannelActive() {
                if self._isChannelActive.value {
                    emittedSemanticDelta = true
                }
            }
            defer {
                if !wasResidentBeforeStream && !emittedSemanticDelta
                    && (!self._isChannelActive.value || Task.isCancelled)
                {
                    Task {
                        await ModelRuntime.shared.unload(name: model)
                    }
                }
            }
            var contentCoalescer = Self.StreamDeltaCoalescer(
                interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval
            )
            do {
                let chatEngine = self.chatEngine
                try Task.checkCancellation()
                let stream = try await chatEngine.streamResponses(request: internalReq)
                var accumulator = ResponsesGenerationAccumulator()
                var pending: [ResponsesGenerationEvent] = []
                var hasInputCount = false
                func emit(_ event: ResponsesGenerationEvent) async throws {
                    switch event {
                    case .reasoningDelta(let text):
                        markSemanticDeltaIfChannelActive()
                        if let chunk = contentCoalescer.flush() { hop { writerBound.value.writeTextDelta(chunk, context: ctx.value) } }
                        hop { writerBound.value.writeThinkingDelta(text, context: ctx.value) }
                    case .anthropicThinkingBlock(let block):
                        try await loop.submit {
                            try writerBound.value.writeCompletedThinkingBlock(block, context: ctx.value)
                        }.get()
                    case .outputTextDelta(let text):
                        if let chunk = contentCoalescer.append(text) {
                            markSemanticDeltaIfChannelActive()
                            hop { writerBound.value.writeTextDelta(chunk, context: ctx.value) }
                        }
                    default: break
                    }
                }
                generation: for try await event in stream {
                    try Task.checkCancellation()
                    if disconnected.value { throw CancellationError() }
                    try accumulator.consume(event)
                    switch event {
                    case .inputTokenCount(let count):
                        hasInputCount = true
                        hop { writerBound.value.setInputTokens(count, context: ctx.value) }
                        for buffered in pending { try await emit(buffered) }
                        pending.removeAll(keepingCapacity: true)
                    case .outputTextDelta, .reasoningDelta, .anthropicThinkingBlock:
                        if hasInputCount { try await emit(event) } else { pending.append(event) }
                    case .responseCompleted: break generation
                    default: break
                    }
                }
                let response = try accumulator.result()
                guard let usage = response.reportedChatUsage else {
                    throw NSError(domain: "OsaurusProtocolUsage", code: 502,
                        userInfo: [NSLocalizedDescriptionKey: "Anthropic compatibility requires reported input and output token counts; this model or provider did not report them."])
                }
                let finish = Self.openResponsesFinishReason(response.completion)
                guard finish != .cancelled, finish != .error else {
                    throw ResponsesGenerationResult.CollectionError.incomplete(response.completion.stopReason)
                }
                if !hasInputCount {
                    let count = usage.prompt_tokens
                    hop { writerBound.value.setInputTokens(count, context: ctx.value) }
                    for buffered in pending { try await emit(buffered) }
                }
                if let chunk = contentCoalescer.flush() {
                    markSemanticDeltaIfChannelActive()
                    hop { writerBound.value.writeTextDelta(chunk, context: ctx.value) }
                }
                let calls = response.completion.dispatchableFunctionCalls.map {
                    ServiceToolInvocation(toolName: $0.name, jsonArguments: $0.arguments, toolCallId: $0.callID,
                        geminiThoughtSignature: $0.geminiThoughtSignature)
                }
                let reasoningBudget = response.reasoningBudgetReport(
                    requestedTokens: internalReq.generation.reasoningBudgetTokens)
                hop {
                    writerBound.value.setInputTokens(usage.prompt_tokens, context: ctx.value)
                    writerBound.value.setOutputTokens(usage.completion_tokens)
                    writerBound.value.setCachedInputTokens(usage.cachedPromptTokens)
                    writerBound.value.setReasoningBudget(reasoningBudget)
                    for call in calls { self.writeAnthropicToolUse(call, writer: writerBound.value, context: ctx.value) }
                    writerBound.value.writeFinish(stopReason: finish == .length ? "max_tokens" : (calls.isEmpty ? "end_turn" : "tool_use"), context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(method: "POST", path: "/messages", userAgent: logUserAgent,
                    requestBody: logRequestBody, responseStatus: 200, startTime: logStartTime, model: logModel,
                    tokensInput: response.inputTokenCount, tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    toolCalls: calls.map { ToolCallLog(name: $0.toolName, arguments: $0.jsonArguments) }, finishReason: finish)
            } catch {
                // SSE response head was already 200 — surface as in-band
                // SSE error chunk and log actual on-wire status.
                hop {
                    writerBound.value.writeErrorFromThrown(error, context: ctx.value)
                    writerBound.value.writeEnd(ctx.value)
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/messages",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: logModel,
                    finishReason: .error,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    private func handleAnthropicMessagesNonStreaming(
        anthropicReq: AnthropicMessagesRequest,
        internalReq: ResponsesInferenceRequest,
        messageId: String,
        model: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)

        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logModel = model
        let logSelf = self

        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                let chatEngine = self.chatEngine
                try Task.checkCancellation()
                let response = try await chatEngine.completeResponse(request: internalReq)
                guard let usage = response.reportedChatUsage else {
                    throw NSError(domain: "OsaurusProtocolUsage", code: 502,
                        userInfo: [NSLocalizedDescriptionKey: "Anthropic compatibility requires reported input and output token counts; this model or provider did not report them."])
                }
                let finish = Self.openResponsesFinishReason(response.completion)
                guard finish != .cancelled, finish != .error else {
                    throw ResponsesGenerationResult.CollectionError.incomplete(response.completion.stopReason)
                }
                var blocks: [AnthropicResponseContentBlock] = []
                if !response.anthropicThinkingBlocks.isEmpty {
                    for block in response.anthropicThinkingBlocks {
                        blocks.append(try JSONDecoder().decode(AnthropicResponseContentBlock.self,
                            from: JSONEncoder.osaurusCanonical().encode(block)))
                    }
                } else if !response.reasoning.isEmpty {
                    blocks.append(.thinking(.init(thinking: response.reasoning)))
                }
                if !response.text.isEmpty { blocks.append(.textBlock(response.text)) }
                for call in response.completion.dispatchableFunctionCalls {
                    guard let data = call.arguments.data(using: .utf8),
                        let arguments = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    else {
                        throw NSError(domain: "OsaurusToolArguments", code: 422,
                            userInfo: [NSLocalizedDescriptionKey: "The model returned non-object arguments for '\(call.name)'."])
                    }
                    blocks.append(.toolUseBlock(id: call.callID, name: call.name,
                        input: arguments.mapValues { AnyCodableValue($0) }))
                }
                if blocks.isEmpty { blocks.append(.textBlock("")) }
                var anthropicUsage = AnthropicUsage(promptTokens: usage.prompt_tokens, outputTokens: usage.completion_tokens,
                    cachedPromptTokens: usage.cachedPromptTokens)
                anthropicUsage.reasoning_budget = response.reasoningBudgetReport(
                    requestedTokens: internalReq.generation.reasoningBudgetTokens)
                let anthropicResp = AnthropicMessagesResponse(id: messageId, model: model, content: blocks,
                    stopReason: finish == .length ? "max_tokens" : (response.completion.functionCalls.isEmpty ? "end_turn" : "tool_use"),
                    usage: anthropicUsage)
                let json = try JSONEncoder.osaurusCanonical().encode(anthropicResp)
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                let body = String(decoding: json, as: UTF8.self)

                hop {
                    var responseHead = HTTPResponseHead(version: head.version, status: .ok)
                    var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                    buffer.writeString(body)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }

                logSelf.logRequest(
                    method: "POST",
                    path: "/messages",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: logModel,
                    tokensInput: response.inputTokenCount,
                    tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    toolCalls: response.completion.dispatchableFunctionCalls.map { ToolCallLog(name: $0.name, arguments: $0.arguments) },
                    finishReason: finish
                )
            } catch {
                let errorResp = AnthropicError(
                    message: error.localizedDescription,
                    errorType: Self.anthropicErrorType(for: error)
                )
                let errorJson =
                    (try? JSONEncoder.osaurusCanonical().encode(errorResp))
                    .map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"type":"error","error":{"type":"api_error","message":"Internal error"}}"#
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                let body = errorJson
                let status = Self.localRuntimeHTTPStatus(for: error)

                hop {
                    var responseHead = HTTPResponseHead(
                        version: head.version,
                        status: status
                    )
                    var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                    buffer.writeString(body)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }

                logSelf.logRequest(
                    method: "POST",
                    path: "/messages",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: Int(status.code),
                    startTime: logStartTime,
                    model: logModel,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    @inline(__always)
    private func executeOnLoop(_ loop: EventLoop, _ block: @escaping @Sendable () -> Void) {
        guard _isChannelActive.value else { return }
        if loop.inEventLoop { block() } else { loop.execute { block() } }
    }

    // MARK: - Audio Transcriptions (OpenAI Whisper API Compatible)

    private func handleAudioTranscriptions(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
        } else {
            data = Data()
        }

        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)

        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logSelf = self

        // Parse Content-Type to get boundary
        guard let contentType = head.headers.first(name: "Content-Type"),
            contentType.contains("multipart/form-data"),
            let boundary = extractBoundary(from: contentType)
        else {
            let errorBody =
                #"{"error":{"message":"Invalid content type. Expected multipart/form-data","type":"invalid_request_error"}}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: errorBody
                )
            }
            logSelf.logRequest(
                method: "POST",
                path: "/audio/transcriptions",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: errorBody,
                responseStatus: 400,
                startTime: logStartTime,
                errorMessage: "Invalid content type"
            )
            return
        }

        // Parse multipart form data
        let parsed = parseMultipartFormData(data: data, boundary: boundary)

        guard let audioData = parsed.file else {
            let errorBody = #"{"error":{"message":"Missing audio file in request","type":"invalid_request_error"}}"#
            hop {
                var headers = [("Content-Type", "application/json; charset=utf-8")]
                headers.append(contentsOf: cors)
                self.sendResponse(
                    context: ctx.value,
                    version: head.version,
                    status: .badRequest,
                    headers: headers,
                    body: errorBody
                )
            }
            logSelf.logRequest(
                method: "POST",
                path: "/audio/transcriptions",
                userAgent: logUserAgent,
                requestBody: nil,
                responseBody: errorBody,
                responseStatus: 400,
                startTime: logStartTime,
                errorMessage: "Missing audio file"
            )
            return
        }

        let modelParam = parsed.fields["model"]
        let responseFormat = parsed.fields["response_format"] ?? "json"

        runRequestTask(priority: .userInitiated) {
            do {
                // Write audio data to temp file
                let tempDir = FileManager.default.temporaryDirectory
                let audioURL = tempDir.appendingPathComponent("osaurus_transcription_\(UUID().uuidString).wav")
                try audioData.write(to: audioURL)

                defer {
                    try? FileManager.default.removeItem(at: audioURL)
                }

                // Get SpeechService and transcribe
                let service = await MainActor.run { SpeechService.shared }
                let result = try await service.transcribe(audioURL: audioURL)
                let loadedModel = await MainActor.run { service.loadedModelId }
                var activityDetails: [String: String] = [
                    "mode": "file",
                    "audio_bytes": String(audioData.count),
                    "transcript_chars": String(result.text.count),
                ]
                if let seconds = result.durationSeconds, seconds > 0 {
                    activityDetails["audio_seconds"] = String(format: "%.1f", seconds)
                }

                // Format response based on response_format
                let responseBody: String
                if responseFormat == "text" {
                    responseBody = result.text
                } else if responseFormat == "verbose_json" {
                    var response: [String: Any] = [
                        "text": result.text,
                        "task": "transcribe",
                    ]
                    if let duration = result.durationSeconds {
                        response["duration"] = duration
                    }
                    let jsonData = try JSONSerialization.data(withJSONObject: response, options: .osaurusCanonical)
                    responseBody = String(decoding: jsonData, as: UTF8.self)
                } else {
                    // Default JSON format
                    let response = ["text": result.text]
                    let jsonData = try JSONEncoder.osaurusCanonical().encode(response)
                    responseBody = String(decoding: jsonData, as: UTF8.self)
                }

                hop {
                    var headers: [(String, String)]
                    if responseFormat == "text" {
                        headers = [("Content-Type", "text/plain; charset=utf-8")]
                    } else {
                        headers = [("Content-Type", "application/json; charset=utf-8")]
                    }
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .ok,
                        headers: headers,
                        body: responseBody
                    )
                }

                logSelf.logRequest(
                    method: "POST",
                    path: "/audio/transcriptions",
                    userAgent: logUserAgent,
                    requestBody: nil,
                    responseBody: responseBody,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: loadedModel ?? modelParam,
                    details: activityDetails
                )
            } catch {
                let errorBody = #"{"error":{"message":"\#(error.localizedDescription)","type":"api_error"}}"#
                hop {
                    var headers = [("Content-Type", "application/json; charset=utf-8")]
                    headers.append(contentsOf: cors)
                    self.sendResponse(
                        context: ctx.value,
                        version: head.version,
                        status: .internalServerError,
                        headers: headers,
                        body: errorBody
                    )
                }
                logSelf.logRequest(
                    method: "POST",
                    path: "/audio/transcriptions",
                    userAgent: logUserAgent,
                    requestBody: nil,
                    responseBody: errorBody,
                    responseStatus: 500,
                    startTime: logStartTime,
                    model: modelParam,
                    errorMessage: error.localizedDescription,
                    details: ["mode": "file", "audio_bytes": String(audioData.count)]
                )
            }
        }
    }

    // MARK: - Open Responses API

    static func applyOpenResponsesContext(
        to request: ResponsesInferenceRequest,
        previousResponseId: String?
    ) throws -> ResponsesInferenceRequest {
        let (previous, chainId) = try openResponsesContextStore.transcript(for: previousResponseId, model: request.model)
        guard !previous.isEmpty else { return request }
        var copy = request
        // Per-request instructions do not carry over via previous_response_id.
        let currentSystem = request.input.filter { $0.role.lowercased() == "system" }
        let currentNonSystem = request.input.filter { $0.role.lowercased() != "system" }
        copy.input = currentSystem + previous + currentNonSystem
        if copy.sessionID == nil, let chainId {
            copy.sessionID = chainId
        }
        return copy
    }

    static func storeOpenResponsesContext(
        responseId: String,
        model: String,
        request: ResponsesInferenceRequest,
        assistantMessages: [ChatMessage],
        perRequestInstructions: String? = nil
    ) {
        guard !assistantMessages.isEmpty else { return }
        var input = request.input
        // Exclude only top-level per-request instructions. Explicit system
        // input Items remain conversation history.
        if let perRequestInstructions, input.first?.role == "system", input.first?.content == perRequestInstructions {
            input.removeFirst()
        }
        openResponsesContextStore.store(responseId: responseId, model: model,
            messages: input + assistantMessages, chainId: request.sessionID)
    }

    private func handleOpenResponses(
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?
    ) {
        let data: Data
        let requestBodyString: String?
        if let body = stateRef.value.requestBodyBuffer {
            var bodyCopy = body
            let bytes = bodyCopy.readBytes(length: bodyCopy.readableBytes) ?? []
            data = Data(bytes)
            requestBodyString = String(decoding: data, as: UTF8.self)
        } else {
            data = Data()
            requestBodyString = nil
        }

        if let reason = RequestValidator.rawResponseSchemaReason(data, responses: true) {
            let errorResponse = OpenResponsesErrorResponse(code: "invalid_request_error", message: reason)
            let body = (try? JSONEncoder.osaurusCanonical().encode(errorResponse))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            sendResponse(context: context, version: head.version, status: .badRequest,
                headers: [("Content-Type", "application/json; charset=utf-8")], body: body)
            return
        }

        // Parse Open Responses request
        let openResponsesReq: OpenResponsesRequest
        do {
            openResponsesReq = try JSONDecoder().decode(OpenResponsesRequest.self, from: data)
        } catch {
            // Surface the decoding failure so clients can see which field was
            // rejected instead of a bare "Invalid request format".
            let message = "Invalid request format: \(SandboxPluginRegisterTool.decodeFailureDetail(error))"
            let errorResponse = OpenResponsesErrorResponse(code: "invalid_request_error", message: message)
            let errorJson =
                (try? JSONEncoder.osaurusCanonical().encode(errorResponse)).map { String(decoding: $0, as: UTF8.self) }
                ?? #"{"error":{"type":"error","code":"invalid_request_error","message":"Invalid request format"}}"#
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            sendResponse(
                context: context,
                version: head.version,
                status: .badRequest,
                headers: headers,
                body: errorJson
            )
            logRequest(
                method: "POST",
                path: "/responses",
                userAgent: userAgent,
                requestBody: requestBodyString,
                responseStatus: 400,
                startTime: startTime,
                errorMessage: message
            )
            return
        }

        // Generate response ID
        let responseId = Self.shortId(prefix: "resp_")
        let model = openResponsesReq.model

        // Project directly into canonical input. Full native assistant Items
        // and reasoning stay with the template/transport message snapshot.
        var internalReq: ResponsesInferenceRequest
        do {
            internalReq = try Self.applyOpenResponsesContext(
                to: try openResponsesReq.toResponsesInferenceRequest(),
                previousResponseId: openResponsesReq.previous_response_id
            )
            internalReq.context.idempotencyKey = Self.httpIdempotencyKey(head: head)
            if let reason = RequestValidator.responseFormatReason(internalReq.generation.outputFormat)
                ?? RequestValidator.unsupportedSamplerReason(n: nil,
                    responseFormatType: internalReq.generation.outputFormat?.type)
            {
                throw NSError(domain: "OsaurusResponsesRequest", code: 400,
                    userInfo: [NSLocalizedDescriptionKey: reason])
            }
        } catch {
            let errorResponse = OpenResponsesErrorResponse(code: "invalid_request_error", message: error.localizedDescription)
            let body = (try? JSONEncoder.osaurusCanonical().encode(errorResponse))
                .map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            var headers = [("Content-Type", "application/json; charset=utf-8")]
            headers.append(contentsOf: stateRef.value.corsHeaders)
            let status: HTTPResponseStatus = (error as NSError).domain == "OsaurusResponsesContext" ? .notFound : .badRequest
            sendResponse(context: context, version: head.version, status: status, headers: headers, body: body)
            return
        }

        if rejectInvalidHTTPToolChoice(internalReq, head: head, context: context,
            flavor: .openResponses(code: "invalid_request_error"), path: "/responses",
            startTime: startTime, userAgent: userAgent, requestBody: requestBodyString) { return }

        // Determine if streaming
        let wantsStream = openResponsesReq.stream ?? false

        guard
            let admissionToken = acquireInferenceAdmissionOrReject(
                context: context,
                version: head.version,
                flavor: .openResponses(code: "server_overloaded"),
                path: "/responses",
                method: "POST",
                userAgent: userAgent,
                requestBody: requestBodyString,
                startTime: startTime,
                model: model
            )
        else { return }

        if wantsStream {
            handleOpenResponsesStreaming(
                request: openResponsesReq,
                internalReq: internalReq,
                responseId: responseId,
                model: model,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                admissionToken: admissionToken
            )
        } else {
            handleOpenResponsesNonStreaming(
                internalReq: internalReq,
                perRequestInstructions: openResponsesReq.instructions,
                model: model,
                head: head,
                context: context,
                startTime: startTime,
                userAgent: userAgent,
                requestBodyString: requestBodyString,
                admissionToken: admissionToken
            )
        }
    }

    private func handleOpenResponsesStreaming(
        request: OpenResponsesRequest,
        internalReq: ResponsesInferenceRequest,
        responseId: String,
        model: String,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let writer = OpenResponsesSSEWriter()
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let writerBound = NIOLoopBound(writer, eventLoop: loop)
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)
        // Headers are independent of provider identity. The first semantic
        // event selects either native proxy lifecycle or portable local output.
        hop { writerBound.value.writeHeaders(ctx.value, extraHeaders: cors) }
        let disconnected = installStreamingDisconnectHook(context: context)
        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            let wasResidentBeforeStream = await ModelRuntime.shared.isResident(name: model)
            var emittedSemanticDelta = false
            defer {
                if !wasResidentBeforeStream && !emittedSemanticDelta
                    && (!self._isChannelActive.value || Task.isCancelled)
                { Task { await ModelRuntime.shared.unload(name: model) } }
            }
            var nativeProxy = false
            var nativeTerminal = false
            var nativeResponseID: String?
            var portableStarted = false
            let itemId = "msg_" + responseId
            let reasoningItemId = "rs_" + responseId
            let messageItemOpen = AtomicBoolBox()
            var accumulator = ResponsesGenerationAccumulator()
            var contentCoalescer = Self.StreamDeltaCoalescer(
                interval: ServerRuntimeSettingsStore.snapshot().generation.streamInterval)
            func beginPortable() {
                guard !portableStarted else { return }
                portableStarted = true
                hop {
                    writerBound.value.writeResponseCreated(responseId: responseId, model: model, context: ctx.value)
                    writerBound.value.writeResponseInProgress(context: ctx.value)
                }
            }
            func emitText(_ chunk: String) {
                guard !chunk.isEmpty else { return }
                beginPortable()
                emittedSemanticDelta = self._isChannelActive.value
                hop {
                    writerBound.value.writeReasoningItemDone(context: ctx.value)
                    if !messageItemOpen.value {
                        messageItemOpen.value = true
                        writerBound.value.writeMessageItemAdded(itemId: itemId, context: ctx.value)
                        writerBound.value.writeContentPartAdded(context: ctx.value)
                    }
                    writerBound.value.writeTextDelta(chunk, context: ctx.value)
                }
            }
            do {
                try Task.checkCancellation()
                let stream = try await self.chatEngine.streamResponses(request: internalReq)
                generation: for try await event in stream {
                    try Task.checkCancellation()
                    if disconnected.value { throw CancellationError() }
                    try accumulator.consume(event)
                    switch event {
                    case .providerEvent(let raw):
                        guard !portableStarted else {
                            throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                                userInfo: [NSLocalizedDescriptionKey: "Native Responses lifecycle arrived after portable output."])
                        }
                        guard case .object(let fields) = raw, case .string(let type) = fields["type"], !type.isEmpty else {
                            throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                                userInfo: [NSLocalizedDescriptionKey: "Native Responses event is missing its type."])
                        }
                        nativeProxy = true
                        if case .object(let response) = fields["response"], case .string(let id) = response["id"] {
                            if let nativeResponseID, nativeResponseID != id {
                                throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                                    userInfo: [NSLocalizedDescriptionKey: "Native Responses identity changed during the stream."])
                            }
                            nativeResponseID = id
                        }
                        nativeTerminal = nativeTerminal || ["response.completed", "response.incomplete",
                            "response.cancelled", "response.failed", "error"].contains(type)
                        if type.contains(".delta") { emittedSemanticDelta = self._isChannelActive.value }
                        hop {
                            do { try writerBound.value.writeProviderEvent(raw, context: ctx.value) }
                            catch { ctx.value.close(promise: nil) }
                        }
                    case .outputTextDelta(let text):
                        if !nativeProxy, let chunk = contentCoalescer.append(text) { emitText(chunk) }
                    case .reasoningDelta(let reasoning):
                        guard !nativeProxy else { break }
                        if let pending = contentCoalescer.flush() { emitText(pending) }
                        beginPortable()
                        emittedSemanticDelta = self._isChannelActive.value
                        hop { writerBound.value.writeReasoningDelta(reasoning, itemId: reasoningItemId, context: ctx.value) }
                    case .prefillProgress(let progress):
                        guard !nativeProxy else { break }
                        beginPortable()
                        hop { writerBound.value.writePrefillProgress(progress, context: ctx.value) }
                    case .responseCompleted:
                        break generation
                    default: break
                    }
                }
                let response = try accumulator.result()
                let storedID = nativeResponseID ?? (nativeProxy ? response.completion.responseID : responseId)
                if case .completed = response.completion.status {
                    Self.storeOpenResponsesContext(responseId: storedID, model: model, request: internalReq,
                        assistantMessages: [try response.completedAssistantInput()], perRequestInstructions: request.instructions)
                }
                if nativeProxy {
                    guard nativeTerminal else {
                        throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                            userInfo: [NSLocalizedDescriptionKey: "Native Responses stream completed without a native terminal event."])
                    }
                    hop { writerBound.value.writeEnd(ctx.value) }
                } else {
                    // A late provider Item cannot retroactively replace the
                    // identity of already streamed local output.
                    guard response.providerOutputItems.isEmpty, response.reasoningItem == nil else {
                        throw NSError(domain: "OsaurusResponsesProtocol", code: 502,
                            userInfo: [NSLocalizedDescriptionKey: "Provider-native Responses Items require an ordered native event lifecycle."])
                    }
                    if let pending = contentCoalescer.flush() { emitText(pending) }
                    beginPortable()
                    let terminal = response.completion
                    let inputCount = response.inputTokenCount
                    let reasoningBudget = response.reasoningBudgetReport(
                        requestedTokens: internalReq.generation.reasoningBudgetTokens)
                    let status: OpenResponsesStatus
                    let itemStatus: OpenResponsesItemStatus
                    switch terminal.status {
                    case .completed: status = .completed; itemStatus = .completed
                    case .incomplete: status = .incomplete; itemStatus = .incomplete
                    case .cancelled: status = .cancelled; itemStatus = .incomplete
                    }
                    emittedSemanticDelta = emittedSemanticDelta || !terminal.functionCalls.isEmpty
                    hop {
                        writerBound.value.writeReasoningItemDone(status: itemStatus, context: ctx.value)
                        if messageItemOpen.value {
                            writerBound.value.writeTextDone(context: ctx.value)
                            writerBound.value.writeMessageItemDone(status: itemStatus, context: ctx.value)
                        }
                        for call in terminal.functionCalls {
                            writerBound.value.writeFunctionCallItemAdded(itemId: call.id, callId: call.callID,
                                name: call.name, context: ctx.value)
                            Self.forEachStringChunk(call.arguments, size: 512) {
                                writerBound.value.writeFunctionCallArgumentsDelta(callId: call.callID, delta: $0, context: ctx.value)
                            }
                            writerBound.value.writeFunctionCallArgumentsDone(callId: call.callID, context: ctx.value)
                            writerBound.value.writeFunctionCallItemDone(callId: call.callID, name: call.name,
                                status: itemStatus, context: ctx.value)
                        }
                        if let inputCount { writerBound.value.setInputTokens(inputCount) }
                        if let count = terminal.tokenCount { writerBound.value.setOutputTokens(count) }
                        if let count = terminal.cachedInputTokenCount { writerBound.value.setCachedInputTokens(count) }
                        if let rate = terminal.tokensPerSecond { writerBound.value.setTokensPerSecond(rate) }
                        writerBound.value.setReasoningBudget(reasoningBudget)
                        writerBound.value.writeResponseTerminal(status: status,
                            incompleteReason: status == .incomplete
                                ? (terminal.stopReason == "length" ? "max_output_tokens" : terminal.stopReason) : nil,
                            metadata: internalReq.providerOptions?.metadata, context: ctx.value)
                        writerBound.value.writeEnd(ctx.value)
                    }
                }
                self.logRequest(method: "POST", path: "/responses", userAgent: userAgent,
                    requestBody: requestBodyString, responseStatus: 200, startTime: startTime, model: model,
                    tokensInput: response.inputTokenCount, tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    toolCalls: response.completion.functionCalls.map { ToolCallLog(name: $0.name, arguments: $0.arguments) },
                    finishReason: Self.openResponsesFinishReason(response.completion))
            } catch {
                if !nativeProxy { beginPortable() }
                let needsError = !nativeTerminal
                hop {
                    if needsError { writerBound.value.writeErrorFromThrown(error, context: ctx.value) }
                    writerBound.value.writeEnd(ctx.value)
                }
                self.logRequest(method: "POST", path: "/responses", userAgent: userAgent,
                    requestBody: requestBodyString, responseStatus: 200, startTime: startTime,
                    model: model, finishReason: error is CancellationError ? .cancelled : .error,
                    errorMessage: error.localizedDescription)
            }
        }
    }

    /// Emit a complete Anthropic `tool_use` content block for a single
    /// invocation: `content_block_start` → chunked `input_json_delta` →
    /// `content_block_stop`. Caller is responsible for the shared
    /// `tool_use` finish event after the last invocation.
    @inline(__always)
    private func writeAnthropicToolUse(
        _ inv: ServiceToolInvocation,
        writer: AnthropicSSEResponseWriter,
        context: ChannelHandlerContext
    ) {
        let toolId = inv.toolCallId ?? Self.shortId(prefix: "toolu_")
        writer.writeToolUseBlockStart(
            toolId: toolId,
            toolName: inv.toolName,
            context: context
        )
        Self.forEachStringChunk(inv.jsonArguments, size: 512) { chunk in
            writer.writeToolInputDelta(chunk, context: context)
        }
        writer.writeBlockStop(context: context)
    }

    /// Emit a complete OpenAI-style streaming `tool_calls` delta for a
    /// single invocation: `tool_calls[index]` start frame followed by
    /// chunked `arguments` delta frames. Caller is responsible for the
    /// shared `finish_reason: "tool_calls"` after the last invocation.
    @inline(__always)
    private func writeOpenAIToolCallSSE(
        _ inv: ServiceToolInvocation,
        index: Int,
        writer: SSEResponseWriter,
        model: String,
        responseId: String,
        created: Int,
        context: ChannelHandlerContext
    ) {
        let callId: String = {
            if let preservedId = inv.toolCallId, !preservedId.isEmpty { return preservedId }
            return Self.shortId(prefix: "call_")
        }()
        let argumentsJSON = inv.jsonArguments
        writer.writeToolCallStart(
            callId: callId,
            functionName: inv.toolName,
            index: index,
            model: model,
            responseId: responseId,
            created: created,
            context: context
        )
        Self.forEachStringChunk(argumentsJSON, size: 1024) { chunk in
            writer.writeToolCallArgumentsDelta(
                callId: callId,
                index: index,
                argumentsChunk: chunk,
                model: model,
                responseId: responseId,
                created: created,
                context: context
            )
        }
    }

    static func openResponsesFinishReason(_ completion: ResponsesGenerationCompletion) -> RequestLog.FinishReason {
        switch completion.status {
        case .cancelled: return .cancelled
        case .incomplete: return completion.stopReason == "length" ? .length : .error
        case .completed: return completion.functionCalls.isEmpty ? .stop : .toolCalls
        }
    }

    private func handleOpenResponsesNonStreaming(
        internalReq: ResponsesInferenceRequest,
        perRequestInstructions: String?,
        model: String,
        head: HTTPRequestHead,
        context: ChannelHandlerContext,
        startTime: Date,
        userAgent: String?,
        requestBodyString: String?,
        admissionToken: HTTPInferenceAdmission.Token
    ) {
        let cors = stateRef.value.corsHeaders
        let loop = context.eventLoop
        let ctx = NIOLoopBound(context, eventLoop: loop)
        let hop = Self.makeHop(channel: context.channel, loop: loop)

        // Capture for logging
        let logStartTime = startTime
        let logUserAgent = userAgent
        let logRequestBody = requestBodyString
        let logModel = model
        let logSelf = self

        runRequestTask(priority: .userInitiated) {
            defer { admissionToken.release() }
            do {
                let chatEngine = self.chatEngine
                try Task.checkCancellation()
                let response = try await chatEngine.completeResponse(request: internalReq)
                let actualResponseID = response.completion.responseID
                let openResponsesResp = response.openResponsesResponse(responseID: actualResponseID, model: model,
                    metadata: internalReq.providerOptions?.metadata,
                    requestedReasoningBudget: internalReq.generation.reasoningBudgetTokens)
                if case .completed = response.completion.status {
                    Self.storeOpenResponsesContext(responseId: actualResponseID, model: model, request: internalReq,
                        assistantMessages: [try response.completedAssistantInput()], perRequestInstructions: perRequestInstructions)
                }

                let json = try JSONEncoder.osaurusCanonical().encode(openResponsesResp)
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                let body = String(decoding: json, as: UTF8.self)

                hop {
                    var responseHead = HTTPResponseHead(version: head.version, status: .ok)
                    var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                    buffer.writeString(body)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }

                logSelf.logRequest(
                    method: "POST",
                    path: "/responses",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseBody: body,
                    responseStatus: 200,
                    startTime: logStartTime,
                    model: logModel,
                    tokensInput: response.inputTokenCount,
                    tokensOutput: response.completion.tokenCount,
                    inputTokenSource: .reported, outputTokenSource: .reported,
                    toolCalls: response.completion.functionCalls.map { ToolCallLog(name: $0.name, arguments: $0.arguments) },
                    finishReason: Self.openResponsesFinishReason(response.completion)
                )
            } catch {
                let errorResp = OpenResponsesErrorResponse(
                    code: Self.openResponsesErrorCode(for: error),
                    message: error.localizedDescription
                )
                let errorJson =
                    (try? JSONEncoder.osaurusCanonical().encode(errorResp))
                    .map { String(decoding: $0, as: UTF8.self) }
                    ?? #"{"error":{"type":"error","code":"api_error","message":"Internal error"}}"#
                var headers: [(String, String)] = [("Content-Type", "application/json")]
                headers.append(contentsOf: cors)
                let headersCopy = headers
                let body = errorJson
                let status = Self.localRuntimeHTTPStatus(for: error)

                hop {
                    var responseHead = HTTPResponseHead(
                        version: head.version,
                        status: status
                    )
                    var buffer = ctx.value.channel.allocator.buffer(capacity: body.utf8.count)
                    buffer.writeString(body)
                    var nioHeaders = HTTPHeaders()
                    for (name, value) in headersCopy { nioHeaders.add(name: name, value: value) }
                    nioHeaders.add(name: "Content-Length", value: String(buffer.readableBytes))
                    nioHeaders.add(name: "Connection", value: "close")
                    responseHead.headers = nioHeaders
                    let c = ctx.value
                    c.write(NIOAny(HTTPServerResponsePart.head(responseHead)), promise: nil)
                    c.write(NIOAny(HTTPServerResponsePart.body(.byteBuffer(buffer))), promise: nil)
                    c.writeAndFlush(NIOAny(HTTPServerResponsePart.end(nil as HTTPHeaders?))).whenComplete { _ in
                        ctx.value.close(promise: nil)
                    }
                }

                logSelf.logRequest(
                    method: "POST",
                    path: "/responses",
                    userAgent: logUserAgent,
                    requestBody: logRequestBody,
                    responseStatus: Int(status.code),
                    startTime: logStartTime,
                    model: logModel,
                    errorMessage: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Multipart Form Data Parsing

    private func extractBoundary(from contentType: String) -> String? {
        // Parse: multipart/form-data; boundary=----WebKitFormBoundary...
        let parts = contentType.components(separatedBy: ";")
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("boundary=") {
                var boundary = String(trimmed.dropFirst("boundary=".count))
                // Remove quotes if present
                if boundary.hasPrefix("\"") && boundary.hasSuffix("\"") {
                    boundary = String(boundary.dropFirst().dropLast())
                }
                return boundary
            }
        }
        return nil
    }

    private struct MultipartParseResult {
        var file: Data?
        var filename: String?
        var fields: [String: String] = [:]
    }

    private func parseMultipartFormData(data: Data, boundary: String) -> MultipartParseResult {
        var result = MultipartParseResult()

        let boundaryData = ("--" + boundary).data(using: .utf8)!
        let crlfData = "\r\n".data(using: .utf8)!
        let doubleCrlfData = "\r\n\r\n".data(using: .utf8)!

        // Split by boundary
        var ranges: [Range<Data.Index>] = []
        var searchStart = data.startIndex
        while let range = data.range(of: boundaryData, in: searchStart ..< data.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }

        // Process each part
        for i in 0 ..< (ranges.count - 1) {
            let partStart = ranges[i].upperBound
            let partEnd = ranges[i + 1].lowerBound

            // Skip leading CRLF
            var contentStart = partStart
            if data[contentStart ..< min(contentStart + 2, partEnd)] == crlfData {
                contentStart += 2
            }

            // Find headers end (double CRLF)
            guard let headerEnd = data.range(of: doubleCrlfData, in: contentStart ..< partEnd) else {
                continue
            }

            let headerData = data[contentStart ..< headerEnd.lowerBound]
            let bodyStart = headerEnd.upperBound
            var bodyEnd = partEnd

            // Trim trailing CRLF from body
            if bodyEnd >= 2 && data[bodyEnd - 2 ..< bodyEnd] == crlfData {
                bodyEnd -= 2
            }

            let bodyData = data[bodyStart ..< bodyEnd]

            // Parse headers
            guard let headerString = String(data: headerData, encoding: .utf8) else {
                continue
            }

            var fieldName: String?
            var fileName: String?

            for line in headerString.split(separator: "\r\n") {
                let lineStr = String(line)
                if lineStr.lowercased().hasPrefix("content-disposition:") {
                    // Extract name
                    if let nameRange = lineStr.range(of: "name=\"") {
                        let nameStart = nameRange.upperBound
                        if let nameEndRange = lineStr.range(of: "\"", range: nameStart ..< lineStr.endIndex) {
                            fieldName = String(lineStr[nameStart ..< nameEndRange.lowerBound])
                        }
                    }
                    // Extract filename
                    if let fnRange = lineStr.range(of: "filename=\"") {
                        let fnStart = fnRange.upperBound
                        if let fnEndRange = lineStr.range(of: "\"", range: fnStart ..< lineStr.endIndex) {
                            fileName = String(lineStr[fnStart ..< fnEndRange.lowerBound])
                        }
                    }
                }
            }

            guard let name = fieldName else { continue }

            if fileName != nil {
                // This is a file field
                result.file = Data(bodyData)
                result.filename = fileName
            } else {
                // This is a regular field
                if let value = String(data: bodyData, encoding: .utf8) {
                    result.fields[name] = value
                }
            }
        }

        return result
    }

    // MARK: - Request Logging

    /// Log a completed request to InsightsService
    private func logRequest(
        method: String,
        path: String,
        userAgent: String?,
        requestBody: String?,
        responseBody: String? = nil,
        responseStatus: Int,
        startTime: Date,
        model: String? = nil,
        tokensInput: Int? = nil,
        tokensOutput: Int? = nil,
        inputTokenSource: RequestLog.TokenCountSource? = nil,
        outputTokenSource: RequestLog.TokenCountSource? = nil,
        toolCalls: [ToolCallLog]? = nil,
        temperature: Float? = nil,
        maxTokens: Int? = nil,
        finishReason: RequestLog.FinishReason? = nil,
        errorMessage: String? = nil,
        details: [String: String]? = nil
    ) {
        // What travelled sealed end to end stays out of the log: a Secure
        // Channel call keeps only the size of its bodies.
        // Off the event loop (a request's task), its own snapshot: the
        // connection's flag may belong to a later request by now.
        let sealed = HTTPCallerContext.current?.isSecureChannel ?? _isSecureChannel.value
        func redacted(_ body: String?) -> String? {
            guard sealed, let body else { return body }
            return "[sealed, \(body.utf8.count) bytes]"
        }
        let durationMs = Date().timeIntervalSince(startTime) * 1000
        InsightsService.logAsync(
            method: method,
            path: path,
            clientIP: _clientIP.value,
            userAgent: userAgent,
            requestBody: redacted(requestBody),
            responseBody: redacted(responseBody),
            responseStatus: responseStatus,
            durationMs: durationMs,
            model: model,
            tokensInput: tokensInput,
            tokensOutput: tokensOutput,
            inputTokenSource: inputTokenSource,
            outputTokenSource: outputTokenSource,
            temperature: temperature,
            maxTokens: maxTokens,
            toolCalls: toolCalls,
            finishReason: finishReason,
            errorMessage: errorMessage,
            connection: inboundConnectionInfo(),
            details: details
        )
    }

    /// Attribution metadata for an inbound request, built by the auth gate and
    /// read through the off-loop-safe box. Lets the host's Guests list
    /// view tie `.httpAPI` traffic to a specific paired access key (by nonce)
    /// and shows the transport (Secure Channel vs direct) in Insights. Returns
    /// nil for loopback / public routes that carried no token.
    private func inboundConnectionInfo() -> RequestConnectionInfo? {
        let info = _inboundConnection.value
        return (info?.isEmpty == true) ? nil : info
    }
}
