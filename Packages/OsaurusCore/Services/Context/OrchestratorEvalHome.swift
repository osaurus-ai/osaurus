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
        /// Fold calls that wrote about it.
        public let pieces: Int?
    }

    public struct PassView: Sendable, Codable {
        public let number: Int
        public let trigger: String
        public let tokensBefore: Int
        public let tokensAfter: Int
        public let folds: Int
        public let pieces: Int?
        public let resultFolds: Int
        public let droppedUnpacks: Int
        public let shortenedStubs: Int
        public let earliestChangedByte: Int?
        public let tokensReevaluated: Int
        public let seconds: Double
        public let waitedSeconds: Double?
        public let isPrepared: Bool?
        public let cancelledCalls: Int?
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
    private let background: BackgroundFold?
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
    /// With `inBackground`, passes are prepared between turns.
    public convenience init?(model: String, contextWindow: Int, unfolded: Bool = false, inBackground: Bool = false) {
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
            recall: EmbeddingFoldRecall(), meter: meter, inBackground: inBackground)
    }

    init(
        conversation: HomeConversation, pass: FoldPass, recall: any FoldRecallProvider, meter: FoldCallMeter? = nil,
        inBackground: Bool = false
    ) {
        background = inBackground ? BackgroundFold(conversation: conversation, pass: pass) : nil
        self.meter = meter
        self.conversation = conversation
        self.pass = pass
        self.recall = recall
    }

    /// This conversation at this point, to continue separately, so several
    /// questions can be asked of the same history. Its fold calls count here.
    public func fork() -> OrchestratorEvalHome {
        let fork = OrchestratorEvalHome(conversation: conversation.copy(), pass: pass, recall: recall, meter: meter)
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
        if let background {
            if await background.userAway() { generation += 1 }
            CapabilityIndexStore.idleRebuild()
            return
        }
        let record = await pass.runWhileAway(conversation)
        let rebuilt = FoldPass.idleRebuild(conversation)
        CapabilityIndexStore.idleRebuild()
        if record != nil || rebuilt { generation += 1 }
    }

    /// The user stays: a due fold pass runs between turns. In the background
    /// mode this is a message arriving, and only a prepared pass is applied.
    public func settle() async {
        if let background {
            if await !background.messageArrived().isEmpty { generation += 1 }
            return
        }
        if await pass.runIfDue(conversation, trigger: .pressure) != nil { generation += 1 }
    }

    /// One scripted exchange as a live turn: its message arrives, its reply
    /// is in, and the user takes up to `pause` seconds before the next one.
    public func play(_ messages: [ScriptedMessage], pause: Double) async {
        await settle()
        script(messages)
        background?.turnEnded()
        await wait(pause)
    }

    /// The user reads and types. Time is only spent while a pass is being
    /// prepared, because nothing else happens in it.
    public func wait(_ seconds: Double) async {
        let end = ContinuousClock.now + .seconds(seconds)
        while background?.isPreparing == true, ContinuousClock.now < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Estimated tokens the fold model read and wrote.
    public var foldInputTokens: Int { meter?.input ?? 0 }
    public var foldOutputTokens: Int { meter?.output ?? 0 }
    /// Where the read tokens went.
    public var foldReading: FoldReading? { meter?.reading }

    // MARK: Turns

    /// Runs a pressure fold if one is due and returns the block to attach.
    func prepareTurn(_ query: String) async -> String? {
        await settle()
        let (block, scores) = await FoldUnpacker.block(for: query, in: conversation, recall: recall)
        if !scores.isEmpty { unpacks.append(Unpack(turn: conversation.exchanges.count, attached: block, scores: scores)) }
        return block
    }

    func finishTurn(_ query: String, prefix: String, unpacked: String?, rest: [ChatMessage], finalText: String) {
        conversation.appendUser(query, prefix: prefix, unpacked: unpacked)
        conversation.append(rest + (finalText.isEmpty ? [] : [ChatMessage(role: "assistant", content: finalText)]))
        background?.turnEnded()
    }

    // MARK: What folding did

    public var passes: [PassView] {
        conversation.state.passes.map {
            PassView(
                number: $0.number, trigger: $0.trigger.rawValue, tokensBefore: $0.tokensBefore, tokensAfter: $0.tokensAfter,
                folds: $0.folds.count, pieces: $0.pieces, resultFolds: $0.resultFolds.count, droppedUnpacks: $0.droppedUnpacks,
                shortenedStubs: $0.shortenedStubs,
                earliestChangedByte: $0.earliestChangedByte, tokensReevaluated: $0.tokensReevaluated, seconds: $0.seconds,
                waitedSeconds: $0.waitedSeconds, isPrepared: $0.isPrepared, cancelledCalls: $0.cancelledCalls,
                problem: $0.problem)
        }
    }

    public func folds() -> [FoldView] {
        let exchanges = conversation.exchanges
        return conversation.state.folds.map { fold in
            let covered = Set(fold.coveredTurnIDs)
            return FoldView(
                handle: fold.handle, topic: fold.topicID, title: fold.title, stub: fold.stub, details: fold.fullDetails,
                turns: FoldReader.parts(
                    conversation.turns.filter { covered.contains($0.id) }, limit: conversation.budget.config.readMaxCharacters
                ).joined(),
                exchanges: exchanges.indices.filter { exchanges[$0].ids.contains(where: covered.contains) },
                decisions: fold.pieces.flatMap(\.decisions), openItems: fold.pieces.flatMap(\.openItems),
                pass: fold.createdInPass, pieces: fold.pieces.count)
        }
    }
}

/// Estimated tokens fold calls read, each counted once: calls a message
/// stopped, calls that failed, and in the rest the repeated list of topics.
public struct FoldReading: Codable, Sendable {
    public var calls = 0
    public var stoppedCalls = 0
    public var stoppedTokens = 0
    public var failedTokens = 0
    public var topicListTokens = 0
    public var otherTokens = 0
}

/// Counts what fold calls cost; they don't pass the step observer.
final class FoldCallMeter: FoldWriter, @unchecked Sendable {
    private let writer: any FoldWriter
    private let lock = NSLock()
    private var counts = (input: 0, output: 0)
    private var split = FoldReading()

    init(writer: any FoldWriter) { self.writer = writer }

    var input: Int { lock.withLock { counts.input } }
    var output: Int { lock.withLock { counts.output } }
    var reading: FoldReading { lock.withLock { split } }

    func write(_ request: FoldRequest, config: FoldConfig) async throws -> String {
        let sent = ContextBudgetManager.estimateTokens(for: FoldRequest.systemPrompt + request.prompt)
        let list = ContextBudgetManager.estimateTokens(for: request.topicList)
        lock.withLock {
            counts.input += sent
            split.calls += 1
        }
        let reply: String
        do { reply = try await writer.write(request, config: config) } catch {
            lock.withLock {
                if Task.isCancelled {
                    split.stoppedCalls += 1
                    split.stoppedTokens += sent
                } else {
                    split.failedTokens += sent
                }
            }
            throw error
        }
        lock.withLock {
            split.topicListTokens += list
            split.otherTokens += sent - list
        }
        lock.withLock { counts.output += ContextBudgetManager.estimateTokens(for: reply) }
        return reply
    }
}
