//
//  MemoryCoordinator.swift
//  osaurus
//
//  The single entry point for memory reads and writes. Holds the built-in
//  provider and at most one external provider (configured under Memory →
//  Settings → External Memory Provider). Writes fan out to both; recall
//  merges the external block after the built-in one under the same token
//  budget. The external provider runs under a deadline and fails open: an
//  error or timeout costs the turn its external block, nothing else.
//
//  With no external provider configured, every result is exactly the
//  built-in provider's.
//

import Foundation
import os

public struct MemoryRecallResult: Sendable, Equatable {
    /// The block to inject, or nil when there is nothing to say.
    public var text: String?
    public var builtInText: String?
    public var externalText: String?
    /// Display name of the external provider consulted, if any.
    public var externalProvider: String?
    public var externalLatencyMs: Int?
    public var externalError: String?

    public static let empty = MemoryRecallResult()

    public init(
        text: String? = nil,
        builtInText: String? = nil,
        externalText: String? = nil,
        externalProvider: String? = nil,
        externalLatencyMs: Int? = nil,
        externalError: String? = nil
    ) {
        self.text = text
        self.builtInText = builtInText
        self.externalText = externalText
        self.externalProvider = externalProvider
        self.externalLatencyMs = externalLatencyMs
        self.externalError = externalError
    }

    /// `## ` headers present in `text`, in order.
    public var sectionTitles: [String] {
        (text ?? "").split(separator: "\n").compactMap { line in
            line.hasPrefix("## ") ? String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces) : nil
        }
    }
}

/// Rolling status of the external provider, for the settings row.
public struct ExternalMemoryStatus: Sendable, Equatable {
    public var recalls = 0
    public var recallFailures = 0
    public var writes = 0
    public var writeFailures = 0
    public var lastLatencyMs: Int?
    public var lastError: String?
    public var lastErrorAt: Date?
}

public actor MemoryCoordinator {
    public static let shared = MemoryCoordinator()

    private let builtIn = BuiltInMemoryProvider()
    private var externalOverride: (any MemoryProvider)?
    private var hasExternalOverride = false
    private var status = ExternalMemoryStatus()

    /// Writes get a longer deadline than recall: nobody is waiting on them.
    static let externalWriteTimeoutMs = 15_000

    public init() {}

    // MARK: - External provider

    /// The external provider for the current configuration, if one is on.
    public func externalProvider() async -> (any MemoryProvider)? {
        if hasExternalOverride { return externalOverride }
        let config = MemoryConfigurationStore.load()
        guard config.enabled else { return nil }
        let external = config.externalProvider
        guard external.isActive, let serverId = external.mcpProviderId else { return nil }
        let name = await MainActor.run {
            MCPProviderManager.shared.configuration.provider(id: serverId)?.name
        }
        return MCPMemoryProvider(config: external, displayName: name ?? L("External memory"))
    }

    /// Test seam: pin the external provider (nil = none) regardless of config.
    func setExternalProviderForTests(_ provider: (any MemoryProvider)?) {
        externalOverride = provider
        hasExternalOverride = true
    }

    func clearExternalProviderOverrideForTests() {
        externalOverride = nil
        hasExternalOverride = false
    }

    public func externalStatus() -> ExternalMemoryStatus { status }

    public func externalHealth() async -> MemoryProviderHealth? {
        guard let external = await externalProvider() else { return nil }
        return await external.health()
    }

    // MARK: - Recall

    public func recall(_ request: MemoryRecallRequest) async -> MemoryRecallResult {
        let builtInText = try? await builtIn.recall(request)
        var result = MemoryRecallResult(text: builtInText, builtInText: builtInText)
        guard request.includeExternal, request.includeAgentLane,
            let external = await externalProvider()
        else { return result }

        let config = MemoryConfigurationStore.load()
        let budget = request.budgetTokens ?? config.memoryBudgetTokens
        let usedTokens = (builtInText?.count ?? 0) / MemoryConfiguration.charsPerToken
        let externalBudgetChars = max(budget / 4, budget - usedTokens) * MemoryConfiguration.charsPerToken
        let timeoutMs = config.externalProvider.recallTimeoutMs

        result.externalProvider = external.displayName
        let started = Date()
        do {
            let text = try await Self.withDeadline(milliseconds: timeoutMs) {
                try await external.recall(request)
            }
            let latency = Int(Date().timeIntervalSince(started) * 1000)
            result.externalLatencyMs = latency
            status.recalls += 1
            status.lastLatencyMs = latency
            if let block = Self.externalBlock(text, provider: external.displayName, budgetChars: externalBudgetChars) {
                result.externalText = block
                result.text = builtInText.map { $0 + "\n\n" + block } ?? block
            }
        } catch {
            result.externalLatencyMs = Int(Date().timeIntervalSince(started) * 1000)
            result.externalError = error.localizedDescription
            recordFailure(error, recall: true)
            MemoryLogger.service.warning(
                "external memory recall failed open: \(error.localizedDescription, privacy: .public)"
            )
        }
        return result
    }

    /// The assembler's raw agent-lane output (the Context Budget estimate and
    /// the Memory previews price this), plus the external block when a query
    /// is given and an external provider is on.
    public func previewContext(
        agentId: String,
        query: String = "",
        config: MemoryConfiguration = MemoryConfigurationStore.load()
    ) async -> String {
        let assembled = await builtIn.assembledContext(agentId: agentId, query: query, config: config)
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, config.enabled, let external = await externalProvider() else { return assembled }
        let usedTokens = assembled.count / MemoryConfiguration.charsPerToken
        let budget = config.memoryBudgetTokens
        let budgetChars = max(budget / 4, budget - usedTokens) * MemoryConfiguration.charsPerToken
        let text = try? await Self.withDeadline(milliseconds: config.externalProvider.recallTimeoutMs) {
            try await external.recall(MemoryRecallRequest(agentId: agentId, query: trimmedQuery))
        }
        guard let block = Self.externalBlock(text, provider: external.displayName, budgetChars: budgetChars)
        else { return assembled }
        return assembled.isEmpty ? block : assembled + "\n\n" + block
    }

    // MARK: - Write

    /// Record one finished exchange in every lane it belongs to. Built-in
    /// errors propagate (bulk ingest reports them); external errors are
    /// logged and counted only.
    public func recordTurn(_ turn: MemoryTurnRecord) async throws {
        var builtInError: Error?
        do { try await builtIn.recordTurn(turn) } catch { builtInError = error }

        if turn.isExternallyRecordable, let external = await externalProvider(),
            external.capabilities.contains(.recordTurn)
        {
            do {
                try await Self.withDeadline(milliseconds: Self.externalWriteTimeoutMs) {
                    try await external.recordTurn(turn)
                }
                status.writes += 1
            } catch {
                recordFailure(error, recall: false)
                MemoryLogger.service.warning(
                    "external memory write failed: \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        if let builtInError { throw builtInError }
    }

    public func sessionEnded(agentId: String, conversationId: String) async {
        await builtIn.sessionEnded(namespace: agentId, conversationId: conversationId)
        if let external = await externalProvider(), external.capabilities.contains(.sessionEnd) {
            await external.sessionEnded(namespace: agentId, conversationId: conversationId)
        }
    }

    // MARK: - Tools

    /// Built-in hits for the scope, then (when `includeExternal`) the
    /// external provider's answer to the same query as one extra hit.
    public func search(_ request: MemorySearchRequest, includeExternal: Bool = true) async -> [MemorySearchHit] {
        var hits = (try? await builtIn.search(request)) ?? []
        guard includeExternal, let external = await externalProvider(),
            external.capabilities.contains(.search)
        else { return hits }
        let timeoutMs = MemoryConfigurationStore.load().externalProvider.recallTimeoutMs
        do {
            let extra = try await Self.withDeadline(milliseconds: timeoutMs) {
                try await external.search(request)
            }
            status.recalls += 1
            hits.append(contentsOf: extra)
        } catch {
            recordFailure(error, recall: true)
        }
        return hits
    }

    /// An explicit "remember this". The built-in result is authoritative;
    /// a copy goes to the external store when it accepts writes.
    public func store(_ request: MemoryStoreRequest) async -> MemoryStoreResult {
        let result: MemoryStoreResult
        do { result = try await builtIn.store(request) } catch {
            return .rejected(reason: error.localizedDescription)
        }
        switch result {
        case .stored, .superseded:
            if let external = await externalProvider(), external.capabilities.contains(.store) {
                do {
                    _ = try await Self.withDeadline(milliseconds: Self.externalWriteTimeoutMs) {
                        try await external.store(request)
                    }
                    status.writes += 1
                } catch {
                    recordFailure(error, recall: false)
                }
            }
        case .historical, .duplicate, .rejected:
            break
        }
        return result
    }

    // MARK: - Helpers

    private func recordFailure(_ error: Error, recall: Bool) {
        if recall { status.recallFailures += 1 } else { status.writeFailures += 1 }
        status.lastError = error.localizedDescription
        status.lastErrorAt = Date()
    }

    /// The external provider's text under its own header, clipped to budget.
    static func externalBlock(_ text: String?, provider: String, budgetChars: Int) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let header = "## From \(provider)\n"
        let room = budgetChars - header.count
        guard room > 40 else { return nil }
        let body = text.count > room ? String(text.prefix(room - 1)) + "…" : text
        return header + body
    }

    /// Run `operation`, throwing `timedOut` if it hasn't finished in time.
    /// Unstructured on purpose: the caller resumes at the deadline even if
    /// the provider ignores cancellation (it is cancelled, and whatever it
    /// returns later is dropped).
    static func withDeadline<T: Sendable>(
        milliseconds: Int,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let resumed = OSAllocatedUnfairLock(initialState: false)
        let claim: @Sendable () -> Bool = {
            resumed.withLock { done in
                defer { done = true }
                return !done
            }
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let work = Task {
                do {
                    let value = try await operation()
                    if claim() { continuation.resume(returning: value) }
                } catch {
                    if claim() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                if claim() {
                    work.cancel()
                    continuation.resume(throwing: MemoryProviderError.timedOut(milliseconds: milliseconds))
                }
            }
        }
    }
}
