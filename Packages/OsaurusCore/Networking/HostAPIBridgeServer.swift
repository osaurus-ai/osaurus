//
//  HostAPIBridgeServer.swift
//  osaurus
//
//  Lightweight HTTP server exposed to the container via a Unix domain socket
//  relayed through vsock. The osaurus-host CLI inside the container talks to
//  this server using `curl --unix-socket`.
//  Identity comes from the bearer token; each container's socket is bound
//  to its own agent, so a token only works from that agent's container.
//

import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix

public actor HostAPIBridgeServer {
    public static let shared = HostAPIBridgeServer()

    /// One host socket relayed into one sandbox container. `linuxName`
    /// binds the socket to that container's agent: a token belonging to
    /// any other agent is refused on it, so a token copied out of one
    /// container is useless from another.
    public struct SocketBinding: Sendable, Equatable {
        public let path: String
        public let linuxName: String?

        public init(path: String, linuxName: String?) {
            self.path = path
            self.linuxName = linuxName
        }
    }

    private var channels: [Channel] = []
    private var boundSocketPaths: [String] = []

    public var isRunning: Bool { !channels.isEmpty }

    /// Start the bridge server on a single Unix domain socket that accepts
    /// any registered agent's token.
    public func start(socketPath: String) async throws {
        try await start(bindings: [SocketBinding(path: socketPath, linuxName: nil)])
    }

    /// Start the bridge server on one Unix domain socket per binding.
    /// Each socket is relayed into its container via vsock by the
    /// Containerization framework. If already running, stops the existing
    /// listeners first to ensure clean sockets.
    ///
    /// Runs on the process-shared utility event-loop group — sandbox
    /// start/stop cycles previously allocated a fresh 2-thread group each
    /// time, contributing to descriptor build-up (APPLE-MACOS-19T).
    public func start(bindings: [SocketBinding]) async throws {
        if isRunning || !boundSocketPaths.isEmpty {
            await stop()
        }
        do {
            for binding in bindings {
                try? FileManager.default.removeItem(atPath: binding.path)
                try? FileManager.default.createDirectory(
                    atPath: (binding.path as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                let boundLinuxName = binding.linuxName
                let bootstrap = ServerBootstrap(group: SharedEventLoopGroups.utility)
                    .serverChannelOption(ChannelOptions.backlog, value: 64)
                    .childChannelInitializer { channel in
                        channel.pipeline.configureHTTPServerPipeline().flatMap {
                            channel.pipeline.addHandler(HostAPIBridgeHandler(boundLinuxName: boundLinuxName))
                        }
                    }
                let ch = try await bootstrap.bind(unixDomainSocketPath: binding.path).get()
                channels.append(ch)
                boundSocketPaths.append(binding.path)
            }
        } catch {
            await stop()
            throw error
        }
        NSLog("[HostAPIBridge] Started on \(bindings.count) socket(s)")
    }

    public func stop() async {
        let hadResources = !channels.isEmpty || !boundSocketPaths.isEmpty
        for ch in channels {
            _ = try? await ch.close()
        }
        channels = []
        for path in boundSocketPaths {
            try? FileManager.default.removeItem(atPath: path)
        }
        boundSocketPaths = []
        if hadResources {
            NSLog("[HostAPIBridge] Stopped")
        }
    }

    /// A socket bound to an agent serves only that agent's token; an
    /// unbound socket serves any registered token.
    nonisolated static func identityMatchesSocket(_ linuxName: String, boundLinuxName: String?) -> Bool {
        boundLinuxName.map { $0 == linuxName } ?? true
    }

    /// `GET /api/secrets/{name}`: the agent's shell environment, nothing more.
    static func bridgeSecret(_ name: String, agentId: UUID) -> String? {
        guard let value = CredentialResolver.sandboxEnvironment(agentId: agentId)[name], !value.isEmpty else {
            return nil
        }
        return value
    }
}

// MARK: - Per-agent plugin config store

/// File layout + precedence rules for `GET/POST /api/config/{key}`.
/// Configuration is namespaced by the TOKEN-BOUND agent plus the plugin
/// so two agents sharing a plugin can't read or overwrite each other's
/// values. Reads fall back to the legacy shared `config.json` (written
/// before per-agent scoping existed); writes only ever land in the
/// agent-scoped file. Split out of the connection handler so the
/// scoping contract is unit-testable without a socket.
enum HostAPIBridgeConfigStore {
    struct Files: Sendable {
        /// Per-(agent, plugin) store — the only file writes ever land in.
        let scoped: URL
        /// Pre-scoping shared store — read-only fallback.
        let legacy: URL
    }

    static func files(pluginName: String, agentId: UUID) -> Files {
        let configDir = OsaurusPaths.pluginDataDirectory(for: pluginName)
        return Files(
            scoped: configDir.appendingPathComponent("config-\(agentId.uuidString).json"),
            legacy: configDir.appendingPathComponent("config.json")
        )
    }

    private static func readDict(_ url: URL) -> [String: String]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
    }

    /// Agent-scoped value wins; the legacy shared file only fills gaps.
    static func value(key: String, files: Files) -> String? {
        readDict(files.scoped)?[key] ?? readDict(files.legacy)?[key]
    }

    /// Writes only ever touch the agent-scoped file.
    static func write(key: String, value: String, files: Files) {
        OsaurusPaths.ensureExistsSilent(files.scoped.deletingLastPathComponent())
        var dict = readDict(files.scoped) ?? [:]
        dict[key] = value
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: .osaurusCanonical) {
            try? data.write(to: files.scoped, options: .atomic)
        }
    }
}

// MARK: - HTTP Handler

/// Wraps a non-Sendable NIO context so it can cross Task boundaries.
/// Safety: the wrapped value is only ever accessed on its owning EventLoop.
private final class UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
    init(value: T) { self.value = value }
}

/// Inference portion of the sandbox bridge's text-only public contract. The
/// host harness stays typed even though older sandbox clients send messages.
enum HostBridgeInference {
    static func completeContent(
        model: String,
        input: [ChatMessage],
        engine: any ResponsesEngineProtocol
    ) async throws -> String {
        let request = ResponsesInferenceRequest(model: model, input: input)
        let response = try await engine.completeResponse(request: request)
        // This endpoint has no field for partial/cancelled output. Do not
        // turn an unfinished generation into an apparently successful body.
        return try response.completedAssistantInput().content ?? ""
    }
}

private final class HostAPIBridgeHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    /// Cap the request body to keep a misbehaving guest plugin from
    /// exhausting host memory. 8 MiB is far above any legitimate bridge
    /// payload (the largest is `plugin/create` which is a small JSON blob).
    private static let maxBodyBytes = 8 * 1024 * 1024

    private var requestHead: HTTPRequestHead?
    private var bodyBuffer: ByteBuffer = ByteBuffer()
    private var bodyBytesSeen = 0
    private var rejectedTooLarge = false
    private let boundLinuxName: String?

    init(boundLinuxName: String?) {
        self.boundLinuxName = boundLinuxName
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let part = unwrapInboundIn(data)
        switch part {
        case .head(let head):
            requestHead = head
            bodyBuffer.clear()
            bodyBytesSeen = 0
            rejectedTooLarge = false

            // Pre-auth Content-Length guard. Same rationale as the public
            // HTTP server: refuse before allocating into the body buffer.
            if let lengthStr = head.headers.first(name: "Content-Length"),
                let length = Int(lengthStr),
                length > Self.maxBodyBytes
            {
                rejectTooLarge(context: context, head: head, declared: length)
                return
            }

        case .body(var buf):
            if rejectedTooLarge { return }
            bodyBytesSeen += buf.readableBytes
            if bodyBytesSeen > Self.maxBodyBytes, let head = requestHead {
                rejectTooLarge(context: context, head: head, declared: bodyBytesSeen)
                return
            }
            bodyBuffer.writeBuffer(&buf)

        case .end:
            if rejectedTooLarge {
                requestHead = nil
                bodyBuffer.clear()
                return
            }
            guard let head = requestHead else { return }
            let body =
                bodyBuffer.readableBytes > 0
                ? bodyBuffer.getString(at: bodyBuffer.readerIndex, length: bodyBuffer.readableBytes) ?? ""
                : ""
            handleRequest(context: context, head: head, body: body)
            requestHead = nil
        }
    }

    private func rejectTooLarge(context: ChannelHandlerContext, head: HTTPRequestHead, declared: Int) {
        rejectedTooLarge = true
        bodyBuffer.clear()
        let response = BridgeResponse.error(
            413,
            "Request body too large (\(declared) > \(Self.maxBodyBytes) bytes)"
        )
        let bytes = response.body.data(using: .utf8) ?? Data()
        var buf = context.channel.allocator.buffer(capacity: bytes.count)
        buf.writeBytes(bytes)
        let responseHead = HTTPResponseHead(
            version: head.version,
            status: .payloadTooLarge,
            headers: HTTPHeaders([
                ("Content-Type", "application/json"),
                ("Content-Length", String(bytes.count)),
                ("Connection", "close"),
            ])
        )
        let box = UnsafeSendableBox(value: context)
        context.write(wrapOutboundOut(.head(responseHead)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in
            box.value.close(promise: nil)
        }
    }

    private func handleRequest(context: ChannelHandlerContext, head: HTTPRequestHead, body: String) {
        // Identity comes exclusively from the bearer token. The shim reads it
        // from a per-user file inside the guest VM (mode 0600). We deliberately
        // ignore X-Osaurus-User even if present — trusting it would let any
        // sandboxed code claim any agent.
        let bearerToken = Self.extractBearerToken(headers: head.headers)
        let pluginName = head.headers["X-Osaurus-Plugin"].first
        let path = head.uri.split(separator: "?").first.map(String.init) ?? head.uri
        let version = head.version
        let method = head.method
        let box = UnsafeSendableBox(value: context)
        let handler = UnsafeSendableBox(value: self)
        let boundLinuxName = self.boundLinuxName

        let task = Task {
            let response: BridgeResponse
            if let token = bearerToken,
                let identity = await SandboxBridgeTokenStore.shared.resolve(token: token)
            {
                if !HostAPIBridgeServer.identityMatchesSocket(identity.linuxName, boundLinuxName: boundLinuxName) {
                    response = .error(403, "Bridge token does not belong to this sandbox container")
                } else {
                    response = await handler.value.routeRequest(
                        method: method,
                        path: path,
                        body: body,
                        identity: identity,
                        pluginName: pluginName
                    )
                }
            } else {
                // Fail closed: no token, or token does not resolve to any
                // known agent. We never fall back to a default identity.
                response = .error(401, "Bridge token missing or unrecognised")
            }

            box.value.eventLoop.execute {
                let ctx = box.value
                let responseData = response.body.data(using: .utf8) ?? Data()
                var buf = ctx.channel.allocator.buffer(capacity: responseData.count)
                buf.writeBytes(responseData)

                let responseHead = HTTPResponseHead(
                    version: version,
                    status: HTTPResponseStatus(statusCode: response.statusCode),
                    headers: HTTPHeaders([
                        ("Content-Type", "application/json"),
                        ("Content-Length", "\(responseData.count)"),
                    ])
                )

                ctx.write(handler.value.wrapOutboundOut(.head(responseHead)), promise: nil)
                ctx.write(handler.value.wrapOutboundOut(.body(.byteBuffer(buf))), promise: nil)
                ctx.writeAndFlush(handler.value.wrapOutboundOut(.end(nil)), promise: nil)
            }
        }
        // Tie the bridge request task to the channel lifecycle: if the guest
        // VM closes the socket mid-request, cancel the in-flight routing work
        // instead of letting it run to completion against a dead connection.
        context.channel.closeFuture.whenComplete { _ in task.cancel() }
    }

    /// Pull the bearer credential out of an `Authorization` header. Tolerant of
    /// case differences in the scheme (`Bearer`, `bearer`) and surrounding
    /// whitespace; returns `nil` when no usable token is present.
    fileprivate static func extractBearerToken(headers: HTTPHeaders) -> String? {
        guard let raw = headers.first(name: "Authorization") else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let prefix = "bearer "
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        let token = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return token.isEmpty ? nil : String(token)
    }

    // MARK: - Routing

    private struct BridgeResponse {
        let statusCode: Int
        let body: String

        static func ok(_ body: String = "{}") -> BridgeResponse {
            BridgeResponse(statusCode: 200, body: body)
        }
        static func error(_ code: Int, _ message: String) -> BridgeResponse {
            let escaped =
                message
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "\\n")
            return BridgeResponse(statusCode: code, body: "{\"error\":\"\(escaped)\"}")
        }
    }

    private func routeRequest(
        method: HTTPMethod,
        path: String,
        body: String,
        identity: SandboxBridgeTokenStore.Identity,
        pluginName: String?
    ) async -> BridgeResponse {
        let components = path.split(separator: "/").map(String.init)
        // Expected: ["api", <service>, ...]
        guard components.count >= 2, components[0] == "api" else {
            return .error(404, "Not found")
        }

        let service = components[1]
        let remaining = Array(components.dropFirst(2))

        switch service {
        case "secrets":
            return handleSecrets(method: method, remaining: remaining, identity: identity)
        case "config":
            return await handleConfig(
                method: method,
                remaining: remaining,
                body: body,
                identity: identity,
                pluginName: pluginName
            )
        case "inference":
            return await handleInference(method: method, remaining: remaining, body: body, identity: identity)
        case "agent":
            return await handleAgent(method: method, remaining: remaining, body: body, identity: identity)
        case "events":
            return await handleEvents(method: method, remaining: remaining, body: body, identity: identity)
        case "plugin":
            return await handlePlugin(method: method, remaining: remaining, body: body, identity: identity)
        case "log":
            return await handleLog(method: method, body: body, identity: identity)
        default:
            return .error(404, "Unknown service: \(service)")
        }
    }

    // MARK: - Service Handlers

    /// Serves only what the agent's shell already sees: keys marked "Agents
    /// Can Use This When Running Code". The `X-Osaurus-Plugin` header is
    /// set by whatever runs in the sandbox, so it can't unlock a plugin's
    /// declared keys; those reach a plugin only through its exec env.
    private func handleSecrets(
        method: HTTPMethod,
        remaining: [String],
        identity: SandboxBridgeTokenStore.Identity
    ) -> BridgeResponse {
        guard method == .GET, let name = remaining.first else {
            return .error(400, "GET /api/secrets/{name} expected")
        }
        if let value = HostAPIBridgeServer.bridgeSecret(name, agentId: identity.agentId) {
            return .ok("{\"value\":\(jsonEscape(value))}")
        }
        return .error(404, "Secret not found")
    }

    private func handleConfig(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity,
        pluginName: String?
    ) async -> BridgeResponse {
        guard let key = remaining.first, let pluginName = pluginName else {
            return .error(400, "Plugin and key required")
        }

        // Plugin config is non-sensitive -- use a file-based JSON store, not
        // Keychain. Namespaced by the TOKEN-BOUND agent plus the plugin so
        // two agents sharing a plugin can't read or overwrite each other's
        // configuration. Reads fall back to the legacy shared `config.json`
        // so values written before per-agent scoping keep resolving; writes
        // only ever land in the agent-scoped file.
        let files = HostAPIBridgeConfigStore.files(pluginName: pluginName, agentId: identity.agentId)

        if method == .GET {
            if let value = HostAPIBridgeConfigStore.value(key: key, files: files) {
                return .ok("{\"value\":\(jsonEscape(value))}")
            }
            return .error(404, "Config key not found")
        } else if method == .POST {
            if let parsed = parseJSON(body), let value = parsed["value"] as? String {
                HostAPIBridgeConfigStore.write(key: key, value: value, files: files)
                return .ok()
            }
            return .error(400, "Body must contain {\"value\": \"...\"}")
        }
        return .error(405, "Method not allowed")
    }

    private func handleInference(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard method == .POST, remaining.first == "chat" else {
            return .error(400, "POST /api/inference/chat expected")
        }
        if let refusal = await Self.hostServicesRefusal(agentId: identity.agentId) { return refusal }
        guard SandboxRateLimiter.shared.checkLimit(agent: identity.linuxName, service: "inference") else {
            return .error(429, "Rate limit exceeded for inference")
        }
        guard let parsed = parseJSON(body) else {
            return .error(400, "Invalid JSON body")
        }

        let model = parsed["model"] as? String ?? "default"
        let messagesRaw = parsed["messages"] as? [[String: Any]] ?? []

        var chatMessages: [ChatMessage] = []
        for msg in messagesRaw {
            if let role = msg["role"] as? String, let content = msg["content"] as? String {
                chatMessages.append(ChatMessage(role: role, content: content))
            }
        }

        guard !chatMessages.isEmpty else {
            return .error(400, "Messages array required")
        }

        do {
            let engine = ChatEngine(source: .plugin)
            let content = try await HostBridgeInference.completeContent(
                model: model, input: chatMessages, engine: engine
            )
            return .ok("{\"content\":\(jsonEscape(content))}")
        } catch {
            return .error(500, "Inference failed: \(error.localizedDescription)")
        }
    }

    private func handleAgent(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard let subcommand = remaining.first else {
            return .error(400, "Subcommand required: dispatch, memory")
        }

        switch subcommand {
        case "dispatch":
            return await handleAgentDispatch(body: body, identity: identity)
        case "memory":
            return await handleAgentMemory(
                method: method,
                remaining: Array(remaining.dropFirst()),
                body: body,
                identity: identity
            )
        default:
            return .error(404, "Unknown agent subcommand: \(subcommand)")
        }
    }

    private func handleAgentDispatch(
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        if let refusal = await Self.hostServicesRefusal(agentId: identity.agentId) { return refusal }
        guard SandboxRateLimiter.shared.checkLimit(agent: identity.linuxName, service: "dispatch") else {
            return .error(429, "Rate limit exceeded for dispatch")
        }
        guard let parsed = parseJSON(body),
            let task = parsed["task"] as? String
        else {
            return .error(400, "Body must contain task")
        }

        // The bridge ignores the caller's claimed `agent_id` — identity is
        // bound to the bridge token. If a body id is supplied, it must match
        // the resolved one; otherwise we reject so a confused client cannot
        // silently dispatch into the wrong agent.
        if let claimed = parsed["agent_id"] as? String,
            !claimed.isEmpty,
            claimed.lowercased() != identity.agentId.uuidString.lowercased()
        {
            return .error(403, "agent_id in body does not match token-bound identity")
        }

        // Empty/whitespace prompts make `ChatSession.send` no-op, leaving
        // the dispatched task hanging in `.running` until the watchdog.
        guard !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error(400, "task is empty")
        }

        let request = HostBridgeRequests.dispatchRequest(
            task: task, identity: identity, externalSessionKey: parsed["external_session_key"] as? String)

        let manager = await MainActor.run { BackgroundTaskManager.shared }
        let handle = await manager.dispatchChat(request)
        let taskIdStr = handle?.id.uuidString ?? ""
        return .ok("{\"task_id\":\(jsonEscape(taskIdStr))}")
    }

    private func handleAgentMemory(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard let action = remaining.first else {
            return .error(400, "Action required: query or store")
        }

        switch action {
        case "query":
            guard let parsed = parseJSON(body), let query = parsed["query"] as? String else {
                return .error(400, "Body must contain query")
            }
            // Confine results to the calling agent's pinned facts. Pre-fix
            // this route returned facts from every agent that matched the
            // query — direct cross-agent confidentiality leak.
            let results = await MemoryCoordinator.shared.search(
                MemorySearchRequest(scope: .pinned, query: query, agentId: identity.agentId.uuidString, topK: 10),
                includeExternal: false
            )
            let entries = results.map { fact -> [String: Any] in
                [
                    "content": fact.content,
                    "salience": fact.salience ?? 0,
                    "created_at": fact.date,
                ]
            }
            if let data = try? JSONSerialization.data(
                withJSONObject: ["results": entries],
                options: .osaurusCanonical
            ),
                let json = String(data: data, encoding: .utf8)
            {
                return .ok(json)
            }
            return .ok("{\"results\":[]}")

        case "store":
            guard let parsed = parseJSON(body), let content = parsed["content"] as? String else {
                return .error(400, "Body must contain content")
            }
            // Same screen as distillation and the `remember` tool: dedupe,
            // supersession by `key`, and the global memory switch.
            let result = await MemoryCoordinator.shared.store(
                MemoryStoreRequest(
                    agentId: identity.agentId.uuidString,
                    content: content,
                    salience: 0.7,
                    tags: ["source:sandbox:\(identity.linuxName)"],
                    key: parsed["key"] as? String,
                    source: identity.agentId == Agent.defaultId ? MemorySource.running : nil
                )
            )
            switch result {
            case .rejected(let reason):
                return .error(422, "Memory store rejected: \(reason)")
            case .stored, .superseded, .historical, .duplicate:
                return .ok("{\"status\":\(jsonEscape(result.statusName))}")
            }

        default:
            return .error(404, "Unknown memory action: \(action)")
        }
    }

    private func handleEvents(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard method == .POST, remaining.first == "emit" else {
            return .error(400, "POST /api/events/emit expected")
        }
        guard SandboxRateLimiter.shared.checkLimit(agent: identity.linuxName, service: "http") else {
            return .error(429, "Rate limit exceeded")
        }
        guard let parsed = parseJSON(body),
            let eventType = parsed["type"] as? String
        else {
            return .error(400, "Body must contain type")
        }

        let payload = parsed["payload"]
        let payloadStr: String
        if let payloadDict = payload {
            if let data = try? JSONSerialization.data(withJSONObject: payloadDict, options: .osaurusCanonical),
                let str = String(data: data, encoding: .utf8)
            {
                payloadStr = str
            } else {
                payloadStr = "{}"
            }
        } else {
            payloadStr = "{}"
        }

        await MainActor.run {
            NotificationCenter.default.post(
                name: Notification.Name("SandboxEvent.\(eventType)"),
                object: nil,
                userInfo: [
                    "source": "sandbox:\(identity.linuxName)",
                    "type": eventType,
                    "payload": payloadStr,
                ]
            )
        }
        return .ok()
    }

    private func handlePlugin(
        method: HTTPMethod,
        remaining: [String],
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard method == .POST, remaining.first == "create" else {
            return .error(400, "POST /api/plugin/create expected")
        }

        let agentUUID = identity.agentId
        let agentId = agentUUID.uuidString

        // Require BOTH autonomous execution enabled AND plugin-create on —
        // same gate the in-app tool uses (`AgentConfigSnapshot.canCreatePlugins`).
        // `pluginCreate` defaults true, so checking it alone would let an
        // autonomous-disabled agent create plugins through the bridge.
        let execConfig = await MainActor.run { AgentManager.shared.effectiveAutonomousExec(for: agentUUID) }
        guard execConfig?.enabled == true, execConfig?.pluginCreate == true else {
            return .error(403, "Plugin creation is disabled for this agent")
        }
        // The in-app tool asks before registering; from guest code there is
        // no one to ask, so it needs the agent's explicit opt-in.
        if let refusal = await Self.hostServicesRefusal(agentId: agentUUID) { return refusal }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = body.data(using: .utf8),
            let plugin = try? decoder.decode(SandboxPlugin.self, from: data)
        else {
            return .error(400, "Invalid plugin JSON")
        }

        // Reuse the shared registration pipeline so this endpoint matches
        // the in-process tool: validation, library save, restricted defaults,
        // install, hot-registration, toast, capability buffer, and rate
        // limiting all live in one place.
        do {
            let outcome = try await SandboxPluginRegistration.register(
                plugin: plugin,
                agentId: agentId,
                source: .hostBridge
            )
            return .ok(pluginCreateResponseBody(outcome: outcome))
        } catch let error as SandboxPluginRegistrationError {
            return .error(error.httpStatusCode, error.message)
        } catch {
            return .error(500, "Plugin registration failed: \(error.localizedDescription)")
        }
    }

    private func pluginCreateResponseBody(
        outcome: SandboxPluginRegistrationOutcome
    ) -> String {
        let payload: [String: Any] = [
            "status": "installed",
            "plugin_id": outcome.plugin.id,
            "plugin_name": outcome.plugin.name,
            "tools": outcome.registeredTools.map {
                ["name": $0.name, "description": $0.description]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: .osaurusCanonical),
            let str = String(data: data, encoding: .utf8)
        else {
            return "{\"status\":\"installed\",\"plugin_id\":\(jsonEscape(outcome.plugin.id))}"
        }
        return str
    }

    private func handleLog(
        method: HTTPMethod,
        body: String,
        identity: SandboxBridgeTokenStore.Identity
    ) async -> BridgeResponse {
        guard method == .POST else {
            return .error(405, "POST expected")
        }
        guard let parsed = parseJSON(body),
            let level = parsed["level"] as? String,
            let rawMessage = parsed["message"] as? String
        else {
            return .error(400, "Body must contain level and message")
        }

        // A plugin can log its own environment; the bridge token and the
        // agent's secrets never reach the app log or the Sandbox log view.
        let token = await SandboxBridgeTokenStore.shared.token(forLinuxName: identity.linuxName)
        let message = SecretScrubber.scrub(
            rawMessage, secrets: HostBridgeRequests.logScrubSecrets(agentId: identity.agentId, bridgeToken: token))
        NSLog("[Sandbox:\(identity.linuxName)] [\(level)] \(message)")
        let user = identity.linuxName
        Task { @MainActor in
            SandboxLogBuffer.shared.append(level: level, message: message, source: user)
        }
        return .ok()
    }

    // MARK: - Helpers

    /// Inference, dispatch, and plugin registration act as the agent on the
    /// host, so they follow the agent's own Code Can Use Osaurus setting,
    /// not anything the guest claims (the plugin header is self-reported).
    private static func hostServicesRefusal(agentId: UUID) async -> BridgeResponse? {
        let allowed = await MainActor.run {
            AgentManager.shared.effectiveAutonomousExec(for: agentId)?.hostServicesEnabled == true
        }
        guard !allowed else { return nil }
        return .error(
            403,
            "Code in this agent's sandbox may not call Osaurus inference, start agent tasks, or register plugins. Turn on Code Can Use Osaurus in the agent's Sandbox settings."
        )
    }

    private func parseJSON(_ string: String) -> [String: Any]? {
        guard let data = string.data(using: .utf8),
            let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return dict
    }

    private func jsonEscape(_ string: String) -> String {
        guard let data = try? JSONEncoder.osaurusCanonical().encode(string),
            let escaped = String(data: data, encoding: .utf8)
        else { return "\"\(string)\"" }
        return escaped
    }
}

/// What the bridge hands the host for one guest request.
enum HostBridgeRequests {
    /// A task guest code starts. Nobody at the Mac asked for it, so it runs
    /// as an external surface: tools that would ask first are refused
    /// rather than shown as a card the user might approve as their own,
    /// externally denied tools stay denied, and with no folder of its own
    /// it never takes a host folder over the agent's sandbox.
    static func dispatchRequest(
        task: String, identity: SandboxBridgeTokenStore.Identity, externalSessionKey: String?
    ) -> DispatchRequest {
        DispatchRequest(
            prompt: task,
            agentId: identity.agentId,
            sourcePluginId: "sandbox:\(identity.linuxName)",
            source: .plugin,
            externalSessionKey: externalSessionKey,
            externalSurface: true
        )
    }

    static func logScrubSecrets(agentId: UUID, bridgeToken: String?) -> [String: String] {
        let agent = CredentialResolver.credentialAgent(fallback: agentId)
        var secrets = CredentialResolver.scrubValues(
            from: CredentialResolver.sandboxEnvironment(agentId: agent), agentId: agent)
        if let bridgeToken { secrets["OSAURUS_BRIDGE_TOKEN"] = bridgeToken }
        return secrets
    }
}
