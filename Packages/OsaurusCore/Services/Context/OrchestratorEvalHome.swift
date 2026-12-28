//
//  OrchestratorEvalHome.swift
//  osaurus
//
//  A home conversation driven without a window: the harness supplies the
//  turns, the idle gaps, and the holds, and reads back what each fold pass
//  did.
//

import Foundation

@MainActor
public final class OrchestratorEvalHome {
    /// One message of a scripted earlier exchange.
    public struct ScriptedMessage: Sendable, Codable {
        public let role: String
        public let content: String
        /// Set for a tool result; the call before it is written from this.
        public let tool: String?
        public let arguments: String?

        public init(role: String, content: String, tool: String? = nil, arguments: String? = nil) {
            self.role = role
            self.content = content
            self.tool = tool
            self.arguments = arguments
        }
    }

    public struct FoldView: Sendable, Codable {
        public let handle: String
        public let topic: UUID
        public let title: String
        /// What the prompt shows now; nil once out of context.
        public let stub: String?
        /// What `read_fold` returns at the summary level.
        public let details: String
        /// Everything `read_fold` can return for it.
        public let turns: String
        public let exchanges: [Int]
        public let decisions: [String]
        public let openItems: [String]
        public let pass: Int
    }

    public struct PassView: Sendable, Codable {
        public let number: Int
        public let trigger: String
        public let tokensBefore: Int
        public let tokensAfter: Int
        public let folds: Int
        public let resultFolds: Int
        public let droppedUnpacks: Int
        public let shortenedStubs: Int
        public let earliestChangedByte: Int?
        public let tokensReevaluated: Int
        public let seconds: Double
        public let problem: String?
    }

    public struct Unpack: Sendable, Codable {
        public let turn: Int
        public let attached: String?
        /// Similarity per fold number.
        public let scores: [Int: Double]
    }

    let conversation: HomeConversation
    private let pass: FoldPass
    private let recall: any FoldRecallProvider
    private let meter: FoldCallMeter?
    private let reminds: Bool
    public private(set) var unpacks: [Unpack] = []
    /// Bumped whenever earlier bytes may have changed, so a byte-extension
    /// check knows where a new stretch begins.
    public private(set) var generation = 0

    /// What the app does at launch and a first turn would otherwise do: the
    /// configure tools register, and the list of installed models is read.
    /// Both show in the configuration document, so a case that compares it
    /// before and after must not be the one that triggers them.
    public static func finishLaunch() async {
        ConfigurationDomainBootstrap.registerBuiltIns()
        await ModelManager.shared.awaitInstalledInventory()
    }

    /// Nil when the bundled runtime config is missing. `unfolded` gives the
    /// history the whole window, past the ceiling in the config, so a long
    /// conversation is asked about with every turn still in the prompt.
    /// Without `reminds`, an attached summary doesn't say to search further.
    public convenience init?(model: String, contextWindow: Int, unfolded: Bool = false, reminds: Bool = true) {
        guard var config = AgentModeRuntimeConfig.bundled?.folds else { return nil }
        if unfolded {
            config.historyMaxTokens = contextWindow
            config.historyWindowFraction = 1
        }
        let meter = FoldCallMeter(writer: ChatModelFoldWriter(model: model))
        self.init(
            conversation: HomeConversation(
                budget: FoldBudget(config: config, contextWindow: contextWindow), store: FoldStore()),
            pass: FoldPass(
                writer: meter,
                episodes: MemoryFoldEpisodes(agentId: Agent.defaultId.uuidString, model: model)),
            recall: EmbeddingFoldRecall(), meter: meter, reminds: reminds)
    }

    init(
        conversation: HomeConversation, pass: FoldPass, recall: any FoldRecallProvider, meter: FoldCallMeter? = nil,
        reminds: Bool = true
    ) {
        self.reminds = reminds
        self.meter = meter
        self.conversation = conversation
        self.pass = pass
        self.recall = recall
    }

    /// This conversation at this point, to continue separately, so several
    /// questions can be asked of the same history. Its fold calls count here.
    public func fork() -> OrchestratorEvalHome {
        let fork = OrchestratorEvalHome(
            conversation: conversation.copy(), pass: pass, recall: recall, meter: meter, reminds: reminds)
        fork.generation = generation
        return fork
    }

    // MARK: Scripted input

    /// Appends one earlier exchange as if it had been sent.
    public func script(_ messages: [ScriptedMessage], at: Date = Date()) {
        var rest: [ChatMessage] = []
        for message in messages {
            if message.role == "user" {
                conversation.appendUser(message.content, at: at)
            } else if let tool = message.tool {
                let id = "call_\(conversation.turns.count)_\(rest.count)"
                rest.append(
                    ChatMessage(
                        role: "assistant", content: nil,
                        tool_calls: [
                            ToolCall(
                                id: id, type: "function",
                                function: ToolCallFunction(name: tool, arguments: message.arguments ?? "{}"))
                        ], tool_call_id: nil))
                rest.append(ChatMessage(role: "tool", content: message.content, tool_calls: nil, tool_call_id: id))
            } else {
                rest.append(ChatMessage(role: "assistant", content: message.content))
            }
        }
        conversation.append(rest, at: at)
    }

    /// Holds the newest exchange, as a pending approval would.
    public func holdNewestExchange() {
        if let id = conversation.exchanges.last?.ids.first { conversation.hold(id, for: .pendingApproval) }
    }

    public var foldIsDue: Bool { conversation.foldIsDue }
    public var historyTokens: Int { conversation.historyTokens }
    public var exchangeCount: Int { conversation.exchanges.count }

    /// The user goes away: a due fold pass runs, then the idle rebuild.
    public func idle() async {
        let record = await pass.runWhileAway(conversation)
        let rebuilt = FoldPass.idleRebuild(conversation)
        CapabilityIndexStore.idleRebuild()
        if record != nil || rebuilt { generation += 1 }
    }

    /// The user stays: a due fold pass runs between turns.
    public func settle() async {
        if await pass.runIfDue(conversation, trigger: .pressure) != nil { generation += 1 }
    }

    /// Estimated tokens the fold model read and wrote.
    public var foldInputTokens: Int { meter?.input ?? 0 }
    public var foldOutputTokens: Int { meter?.output ?? 0 }

    // MARK: Turns

    /// Runs a pressure fold if one is due and returns the block to attach.
    func prepareTurn(_ query: String) async -> String? {
        await settle()
        let (block, scores) = await FoldUnpacker.block(
            for: query, in: conversation, recall: recall, reminds: reminds)
        if !scores.isEmpty { unpacks.append(Unpack(turn: conversation.exchanges.count, attached: block, scores: scores)) }
        return block
    }

    func finishTurn(_ query: String, prefix: String, unpacked: String?, rest: [ChatMessage], finalText: String) {
        conversation.appendUser(query, prefix: prefix, unpacked: unpacked)
        conversation.append(rest + (finalText.isEmpty ? [] : [ChatMessage(role: "assistant", content: finalText)]))
    }

    // MARK: What folding did

    public var passes: [PassView] {
        conversation.state.passes.map {
            PassView(
                number: $0.number, trigger: $0.trigger.rawValue, tokensBefore: $0.tokensBefore, tokensAfter: $0.tokensAfter,
                folds: $0.folds.count, resultFolds: $0.resultFolds.count, droppedUnpacks: $0.droppedUnpacks,
                shortenedStubs: $0.shortenedStubs,
                earliestChangedByte: $0.earliestChangedByte, tokensReevaluated: $0.tokensReevaluated, seconds: $0.seconds,
                problem: $0.problem)
        }
    }

    public func folds() -> [FoldView] {
        let exchanges = conversation.exchanges
        return conversation.state.folds.map { fold in
            let covered = Set(fold.coveredTurnIDs)
            return FoldView(
                handle: fold.handle, topic: fold.topicID, title: fold.title, stub: fold.stub, details: fold.details,
                turns: FoldReader.parts(
                    conversation.turns.filter { covered.contains($0.id) }, limit: conversation.budget.config.readMaxCharacters
                ).joined(),
                exchanges: exchanges.indices.filter { exchanges[$0].ids.contains(where: covered.contains) },
                decisions: fold.decisions, openItems: fold.openItems, pass: fold.createdInPass)
        }
    }
}

/// Counts what fold calls cost; they don't pass the step observer.
final class FoldCallMeter: FoldWriter, @unchecked Sendable {
    private let writer: any FoldWriter
    private let lock = NSLock()
    private var counts = (input: 0, output: 0)

    init(writer: any FoldWriter) { self.writer = writer }

    var input: Int { lock.withLock { counts.input } }
    var output: Int { lock.withLock { counts.output } }

    func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
        let sent = ContextBudgetManager.estimateTokens(for: FoldRequest.systemPrompt + request.prompt)
        lock.withLock { counts.input += sent }
        let reply = try await writer.write(request, config: config)
        lock.withLock { counts.output += ContextBudgetManager.estimateTokens(for: reply) }
        return reply
    }
}
