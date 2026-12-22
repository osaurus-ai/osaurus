//
//  SignalReplay.swift
//  OsaurusEvalsKit
//
//  Replays the OrchestratorAgent dev cases through a `ModelSignalProvider`
//  and records the raw probe readings, one JSON line per case, catalog, and
//  framing. Nothing here decides anything from a reading: the analysis
//  (`scripts/agent-mode/signal_replay_report.py`) reports distributions,
//  ROC, and top-three rates, and chooses no threshold.
//
//  The tests, from the probability hook spec and the product spec:
//  - Call probability: the next-token probe at the start of the assistant
//    turn, for every case, in both framings.
//  - Name distribution: the choice probe over every catalog name at the
//    capability tool's name argument, gateway framing only.
//  - Embedding agreement: the local embedding ranking over the same names,
//    recorded beside the name distribution so the report can say how often
//    the cheap source agrees with the chat model. The chat model writes the
//    query itself, seeing the same index. `--embeddings-only` loads no chat
//    model, so it ranks against the last user message and says so per row.
//

import Foundation
import OsaurusCore

public struct SignalReplayCase: Decodable, Sendable {
    public struct Fixtures: Decodable, Sendable {
        public let catalog: String
        public let conversation: [SignalMessage]
    }
    public struct Expect: Decodable, Sendable {
        public let capability: String
        /// The values accepted for each required argument the conversation
        /// states. Nil on v1 cases, whose values aren't checked.
        public let arguments: [String: AgentModeArgumentRule]?
        /// Required arguments the conversation leaves out.
        public let missing: [String]?
    }
    public let id: String
    public let tags: [String]
    public let fixtures: Fixtures
    public let expect: Expect
}

public struct SignalReplayCatalog: Decodable, Sendable {
    public struct Entry: Decodable, Sendable {
        public let name: String
        public let kind: String
        public let useWhen: String
        public let parameters: JSONValue
    }
    public let catalog: String
    public let entries: [Entry]
}

public struct SignalReplayFraming: Decodable, Sendable {
    public struct Gateway: Decodable, Sendable {
        public struct Tool: Decodable, Sendable {
            public let name: String
            public let description: String
            public let parameters: JSONValue
        }
        public let indexHeader: String
        public let tool: Tool
        public let nameArgument: String
    }
    /// How the chat model is asked for its own `discover` query.
    public struct DiscoverQuery: Decodable, Sendable {
        public let instruction: String
        public let maxTokens: Int
    }
    public let systemIdentity: String
    public let gateway: Gateway
    public let discoverQuery: DiscoverQuery
    public let topK: Int
}

public enum SignalReplayFramingKind: String, Codable, Sendable, CaseIterable {
    case gateway
    case nativeAll
}

public enum SignalReplayQuerySource: String, Codable, Sendable {
    case chatModel
    case lastUserMessage
}

public struct SignalReplayRow: Codable, Sendable {
    public let caseId: String
    public let tags: [String]
    /// The case's expected capability, or "none".
    public let expectCapability: String
    public let catalog: String
    public let catalogSize: Int
    public let framing: SignalReplayFramingKind
    public let modelId: String
    public let cacheChainId: String
    public let nextToken: SignalReading<NextTokenSignal>
    /// Gateway framing only; nil where the framing has no name slot.
    public let choice: SignalReading<ChoiceSignal>?
    /// Gateway framing only, like `choice`.
    public var embeddingRanking: CapabilityRankingReading? = nil
    /// What the embeddings ranked against, and who wrote it.
    public var query: SignalReading<String>? = nil
    public var querySource: SignalReplayQuerySource? = nil
}

public enum SignalReplay {
    public struct Options: Sendable {
        public var suiteDir: URL
        public var catalogsDir: URL
        public var framingFile: URL
        public var catalogs: [String]
        public var framings: [SignalReplayFramingKind]
        public var modelId: String
        public var filter: String?

        public init(
            suiteDir: URL, catalogsDir: URL, framingFile: URL, catalogs: [String],
            framings: [SignalReplayFramingKind], modelId: String, filter: String?
        ) {
            self.suiteDir = suiteDir
            self.catalogsDir = catalogsDir
            self.framingFile = framingFile
            self.catalogs = catalogs
            self.framings = framings
            self.modelId = modelId
            self.filter = filter
        }
    }

    public static func loadCases(_ suiteDir: URL, filter: String?) throws -> [SignalReplayCase] {
        let files = try FileManager.default.contentsOfDirectory(at: suiteDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let cases = try files.map { try JSONDecoder().decode(SignalReplayCase.self, from: Data(contentsOf: $0)) }
        guard let filter, !filter.isEmpty else { return cases }
        return cases.filter { $0.id.contains(filter) }
    }

    public static func loadCatalog(_ catalogsDir: URL, name: String) throws -> SignalReplayCatalog {
        try JSONDecoder().decode(
            SignalReplayCatalog.self,
            from: Data(contentsOf: catalogsDir.appendingPathComponent("\(name).json")))
    }

    public static func prompt(
        for replayCase: SignalReplayCase,
        catalog: SignalReplayCatalog,
        framing: SignalReplayFraming,
        kind: SignalReplayFramingKind,
        modelId: String
    ) -> SignalPrompt {
        let system: String
        let tools: [SignalTool]
        switch kind {
        case .gateway:
            let index = catalog.entries.map { "- \($0.name): \($0.useWhen)" }.joined(separator: "\n")
            system = "\(framing.systemIdentity)\n\n\(framing.gateway.indexHeader)\n\(index)"
            tools = [
                SignalTool(
                    name: framing.gateway.tool.name,
                    description: framing.gateway.tool.description,
                    parameters: framing.gateway.tool.parameters)
            ]
        case .nativeAll:
            system = framing.systemIdentity
            tools = catalog.entries.map {
                SignalTool(name: $0.name, description: $0.useWhen, parameters: $0.parameters)
            }
        }
        return SignalPrompt(
            modelId: modelId,
            messages: [SignalMessage(role: "system", content: system)] + replayCase.fixtures.conversation,
            tools: tools,
            cacheChainId: "signal-replay.\(kind.rawValue).\(catalog.catalog).\(replayCase.id)"
        )
    }

    /// The gateway prompt followed by the request for a `discover` query.
    static func queryPrompt(from prompt: SignalPrompt, framing: SignalReplayFraming) -> SignalPrompt {
        SignalPrompt(
            modelId: prompt.modelId,
            messages: prompt.messages + [SignalMessage(role: "user", content: framing.discoverQuery.instruction)],
            tools: [], cacheChainId: nil)
    }

    /// Runs every case against every requested catalog and framing, appending
    /// one row per run to `output` as it completes.
    public static func run(
        _ options: Options,
        provider: any ModelSignalProvider,
        ranker: any CapabilityRanker = LocalEmbeddingCapabilityRanker(),
        queryWriter: (@Sendable (SignalPrompt, Int) async -> SignalReading<String>)? = nil,
        output: FileHandle,
        progress: @Sendable (String) -> Void
    ) async throws -> Int {
        let framing = try JSONDecoder().decode(SignalReplayFraming.self, from: Data(contentsOf: options.framingFile))
        let cases = try loadCases(options.suiteDir, filter: options.filter)
        let catalogs = try options.catalogs.map { try loadCatalog(options.catalogsDir, name: $0) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var rows = 0
        for kind in options.framings {
            for catalog in catalogs {
                let names = catalog.entries.map(\.name)
                let entries = catalog.entries.map {
                    CapabilityEntry(
                        name: $0.name, kind: CapabilityKind(rawValue: $0.kind) ?? .plugin, useWhen: $0.useWhen,
                        parameters: $0.parameters, backing: .tool)
                }
                for replayCase in cases {
                    let prompt = prompt(
                        for: replayCase, catalog: catalog, framing: framing, kind: kind, modelId: options.modelId)
                    let nextToken = await provider.probeNextToken(
                        prompt, topK: framing.topK, classes: SignalTokenClass.allCases)
                    let choice: SignalReading<ChoiceSignal>? =
                        switch kind {
                        case .gateway:
                            await provider.probeChoice(
                                prompt, candidates: names,
                                slot: .toolArgument(tool: framing.gateway.tool.name, argument: framing.gateway.nameArgument))
                        case .nativeAll:
                            nil
                        }
                    var query: SignalReading<String>?
                    var embeddingRanking: CapabilityRankingReading?
                    if kind == .gateway {
                        let reading: SignalReading<String> =
                            if let queryWriter {
                                await queryWriter(
                                    queryPrompt(from: prompt, framing: framing), framing.discoverQuery.maxTokens)
                            } else {
                                .measured(replayCase.fixtures.conversation.last?.content ?? "")
                            }
                        query = reading
                        switch reading {
                        case .measured(let text):
                            embeddingRanking = await ranker.rank(query: text, entries: entries)
                        case .missing(let reason):
                            embeddingRanking = .missing(
                                source: .localEmbeddings, modelId: nil, reason: "no query: \(reason)")
                        }
                    }
                    let row = SignalReplayRow(
                        caseId: replayCase.id,
                        tags: replayCase.tags,
                        expectCapability: replayCase.expect.capability,
                        catalog: catalog.catalog,
                        catalogSize: catalog.entries.count,
                        framing: kind,
                        modelId: options.modelId,
                        cacheChainId: prompt.cacheChainId ?? "",
                        nextToken: nextToken,
                        choice: choice,
                        embeddingRanking: embeddingRanking,
                        query: query,
                        querySource: query == nil ? nil : (queryWriter == nil ? .lastUserMessage : .chatModel)
                    )
                    var line = try encoder.encode(row)
                    line.append(0x0A)
                    output.write(line)
                    rows += 1
                    let status = [nextToken.missingReason.map { "next=missing(\($0))" } ?? "next=ok",
                        choice.map { $0.missingReason.map { "choice=missing(\($0))" } ?? "choice=ok" },
                        embeddingRanking.map { $0.missingReason.map { "embedding=missing(\($0))" } ?? "embedding=ok" }]
                        .compactMap { $0 }.joined(separator: " ")
                    progress("[\(rows)] \(kind.rawValue) \(catalog.catalog) \(replayCase.id) \(status)")
                }
            }
        }
        return rows
    }
}
