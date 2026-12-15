//
//  MCPMemoryProvider.swift
//  osaurus
//
//  An external memory store reached through a configured MCP server's
//  tools: one tool answers recall queries, another (optional) stores text.
//  Local only: the server must be a stdio subprocess or a loopback HTTP
//  URL, so memory never leaves this Mac. Anything else is refused with
//  `MemoryProviderError.notLocal` before a call is made.
//

import Foundation

public struct MCPMemoryProvider: MemoryProvider {
    /// (server id, tool name, arguments JSON) → tool text. Injectable for tests.
    public typealias ToolCaller = @Sendable (UUID, String, String) async throws -> String

    public let config: ExternalMemoryProviderConfiguration
    public let displayName: String
    private let callTool: ToolCaller

    /// Longest turn text handed to the store tool.
    static let maxStoredChars = 4000

    public init(
        config: ExternalMemoryProviderConfiguration,
        displayName: String,
        callTool: ToolCaller? = nil
    ) {
        self.config = config
        self.displayName = displayName
        self.callTool = callTool ?? Self.liveCall
    }

    public var id: String { "mcp:\(config.mcpProviderId?.uuidString ?? "none")" }

    public var capabilities: MemoryProviderCapabilities {
        var caps: MemoryProviderCapabilities = [.recall, .search]
        if !config.storeTool.isEmpty {
            caps.insert(.store)
            if config.recordTurns { caps.insert(.recordTurn) }
        }
        return caps
    }

    private var serverId: UUID {
        get throws {
            guard let id = config.mcpProviderId else { throw MemoryProviderError.serverNotFound }
            return id
        }
    }

    // MARK: - MemoryProvider

    public func recall(_ request: MemoryRecallRequest) async throws -> String? {
        let query = request.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        guard !config.recallTool.isEmpty else { throw MemoryProviderError.toolNotConfigured(L("recall")) }
        let arguments = try Self.renderArguments(config.recallArguments, values: ["query": query])
        let text = try await callTool(try serverId, config.recallTool, arguments)
        return Self.meaningfulText(text)
    }

    public func recordTurn(_ turn: MemoryTurnRecord) async throws {
        guard config.recordTurns, !config.storeTool.isEmpty, turn.isExternallyRecordable else { return }
        var text = "User: \(turn.userMessage)"
        if let assistant = turn.assistantMessage, !assistant.isEmpty {
            text += "\nAssistant: \(assistant)"
        }
        if let date = turn.sessionDate, !date.isEmpty {
            text = "[\(date)] " + text
        }
        _ = try await storeText(String(text.prefix(Self.maxStoredChars)), date: turn.sessionDate)
    }

    public func sessionEnded(namespace: String, conversationId: String) async {}

    public func search(_ request: MemorySearchRequest) async throws -> [MemorySearchHit] {
        let recalled = try await recall(MemoryRecallRequest(agentId: request.agentId ?? "", query: request.query))
        guard let recalled else { return [] }
        return [MemorySearchHit(kind: .external, content: recalled, source: displayName)]
    }

    public func store(_ request: MemoryStoreRequest) async throws -> MemoryStoreResult {
        guard !config.storeTool.isEmpty else { throw MemoryProviderError.unsupported(L("storing memories")) }
        _ = try await storeText(String(request.content.prefix(Self.maxStoredChars)), date: request.statedAt)
        return .stored(id: id)
    }

    public func health() async -> MemoryProviderHealth {
        guard let serverId = config.mcpProviderId else {
            return .unavailable(MemoryProviderError.serverNotFound.localizedDescription)
        }
        let snapshot = await MainActor.run { () -> (MCPProvider, MCPProviderState?)? in
            let manager = MCPProviderManager.shared
            guard let server = manager.configuration.provider(id: serverId) else { return nil }
            return (server, manager.providerStates[serverId])
        }
        guard let (server, state) = snapshot else {
            return .unavailable(MemoryProviderError.serverNotFound.localizedDescription)
        }
        do { try Self.requireLocal(server) } catch {
            return .unavailable(error.localizedDescription)
        }
        guard server.enabled else {
            return .unavailable(MemoryProviderError.serverDisabled(server.name).localizedDescription)
        }
        guard let state, state.isConnected else {
            return .degraded(String(format: L("“%@” is not connected."), server.name))
        }
        let tools = Set(state.discoveredToolNames)
        let required = [config.recallTool] + (config.storeTool.isEmpty ? [] : [config.storeTool])
        let missing = required.filter { !tools.contains($0) }
        guard missing.isEmpty else {
            return .degraded(
                String(
                    format: L("“%@” has no tool named %@."),
                    server.name,
                    missing.map { "`\($0)`" }.joined(separator: ", ")
                )
            )
        }
        return .ready
    }

    // MARK: - Helpers

    private func storeText(_ content: String, date: String?) async throws -> String {
        let day = date.flatMap(PinnedFactKey.isoDay) ?? PinnedFactKey.validFrom(nil)
        let arguments = try Self.renderArguments(
            config.storeArguments,
            values: [
                "content": content,
                "date": day,
                "id": String(UUID().uuidString.prefix(8)).lowercased(),
            ]
        )
        return try await callTool(try serverId, config.storeTool, arguments)
    }

    /// Stdio servers run on this Mac (host or sandbox VM); HTTP servers must
    /// be on a loopback address.
    public static func requireLocal(_ server: MCPProvider) throws {
        switch server.transport {
        case .stdio:
            return
        case .http:
            guard isLoopbackURL(server.url) else { throw MemoryProviderError.notLocal(server.url) }
        }
    }

    public static func isLoopbackURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
            let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        else { return false }
        if host == "localhost" || host == "::1" { return true }
        let octets = host.split(separator: ".")
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy { UInt8($0) != nil }
    }

    /// Substitute `{{name}}` placeholders with JSON-escaped values (no
    /// surrounding quotes; the template supplies them) and require the
    /// result to be a JSON object.
    static func renderArguments(_ template: String, values: [String: String]) throws -> String {
        var rendered = template
        for (name, value) in values {
            rendered = rendered.replacingOccurrences(of: "{{\(name)}}", with: jsonEscaped(value))
        }
        guard let data = rendered.data(using: .utf8),
            (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
        else {
            throw MemoryProviderError.invalidArgumentsTemplate(String(template.prefix(120)))
        }
        return rendered
    }

    static func jsonEscaped(_ value: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let quoted = String(data: data, encoding: .utf8),
            quoted.count >= 2
        else { return "" }
        return String(quoted.dropFirst().dropLast())
    }

    /// Nil for blank text or a JSON payload with nothing in it (`[]`,
    /// `{"entities": [], "relations": []}`), so an empty hit costs no tokens.
    static func meaningfulText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) {
            if isEmptyJSON(json) { return nil }
        }
        return trimmed
    }

    private static func isEmptyJSON(_ value: Any) -> Bool {
        switch value {
        case let array as [Any]: return array.isEmpty
        case let dict as [String: Any]: return dict.values.allSatisfy(isEmptyJSON)
        case is NSNull: return true
        case let string as String: return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: return false
        }
    }

    private static let liveCall: ToolCaller = { serverId, toolName, argumentsJSON in
        try await MainActor.run {
            guard let server = MCPProviderManager.shared.configuration.provider(id: serverId) else {
                throw MemoryProviderError.serverNotFound
            }
            try requireLocal(server)
            guard server.enabled else { throw MemoryProviderError.serverDisabled(server.name) }
        }
        let envelope = try await MCPProviderManager.shared.executeTool(
            providerId: serverId,
            toolName: toolName,
            argumentsJSON: argumentsJSON
        )
        return serverText(fromEnvelope: envelope)
    }

    /// The server's own text inside the model-facing success envelope that
    /// `executeTool` returns. Anything else (an image envelope, an
    /// unrecognised shape) is passed through unchanged.
    static func serverText(fromEnvelope envelope: String) -> String {
        guard let payload = ToolEnvelope.successPayload(envelope) as? [String: Any],
            let text = payload["text"] as? String
        else { return envelope }
        return text
    }
}
