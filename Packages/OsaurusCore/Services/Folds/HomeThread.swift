//
//  HomeThread.swift
//  osaurus
//
//  Runs the Orchestrator's one conversation on topic folds: the chat's own
//  turns, read into a `HomeConversation` before each request, with folds
//  prepared between turns and while the user is away. The chat's transcript
//  is never changed. Exists only in agent mode.
//

import Combine
import Foundation

@MainActor
final class HomeThread: ObservableObject {
    let conversation: HomeConversation
    let model: String
    let contextWindow: Int
    /// The folds, for the sidebar's topics and the transcript's folded rows.
    @Published private(set) var folds: [TopicFold]

    private let background: BackgroundFold
    private let recall: any FoldRecallProvider
    private let attachments: FoldAttachmentStore
    private var attached: [UUID: String]
    private var isTurnRunning = false
    private var idleCheck: Task<Void, Never>?
    /// Off in tests, where nobody uses the Mac.
    var checksForIdle = true

    init(
        conversation: HomeConversation, model: String, contextWindow: Int, pass: FoldPass, recall: any FoldRecallProvider,
        attachments: FoldAttachmentStore = FoldAttachmentStore(), mayFold: @escaping () -> Bool = { true }
    ) {
        self.conversation = conversation
        self.model = model
        self.contextWindow = contextWindow
        self.recall = recall
        self.attachments = attachments
        background = BackgroundFold(conversation: conversation, pass: pass)
        background.mayFold = mayFold
        attached = attachments.load(conversation.id)
        folds = conversation.state.folds
        Self.known[conversation.id] = conversation.state.topics
        background.onSaved = { [weak self] in self?.publish() }
    }

    /// The topics of each conversation read so far, so a list can show them
    /// while no window has the conversation open.
    private static var known: [UUID: [TopicFold]] = [:]

    static func topics(of conversation: UUID) -> [TopicFold] {
        if let topics = known[conversation] { return topics }
        let topics = FoldStore().load(conversation).topics
        known[conversation] = topics
        return topics
    }

    /// The conversation was deleted, and its topics go with it.
    static func forget(_ conversation: UUID) {
        known[conversation] = nil
        FoldStore().remove(conversation)
        FoldAttachmentStore().remove(conversation)
    }

    /// Nil when the bundled runtime config is missing.
    convenience init?(id: UUID, model: String, contextWindow: Int, mayFold: @escaping () -> Bool) {
        guard let config = AgentModeRuntimeConfig.bundled?.folds else { return nil }
        self.init(
            conversation: HomeConversation(
                id: id, budget: FoldBudget(config: config, contextWindow: contextWindow), store: FoldStore()),
            model: model, contextWindow: contextWindow,
            pass: FoldPass(
                writer: ChatModelFoldWriter(model: model),
                episodes: HomeEpisodes(memory: MemoryFoldEpisodes(agentId: Agent.defaultId.uuidString, model: model))),
            recall: EmbeddingFoldRecall(), mayFold: mayFold)
    }

    deinit { idleCheck?.cancel() }

    // MARK: The transcript

    /// Takes the chat's turns as they are now. `message` renders one without
    /// its frozen prefix; nil leaves it out of the request. `existing` are
    /// all the chat's turns, when `turns` stops before the end.
    func sync(_ turns: [ChatTurn], existing: Set<UUID>, message: (ChatTurn) -> ChatMessage?) {
        var tools: [String: String] = [:]
        var read: [HomeTurn] = []
        for turn in turns {
            for call in turn.toolCalls ?? [] { tools[call.id] = call.function.name }
            guard let rendered = message(turn) else { continue }
            let kind: HomeTurn.Kind
            switch turn.role {
            case .user: kind = .user
            case .assistant: kind = .assistant
            case .tool: kind = .toolResult
            default: kind = .notice
            }
            read.append(
                HomeTurn(
                    id: turn.id, kind: kind, at: turn.createdAt, message: rendered,
                    prefix: kind == .user ? turn.injectedContextPrefix : nil,
                    unpacked: kind == .user ? attached[turn.id] : nil,
                    tool: kind == .toolResult ? turn.toolCallId.flatMap { tools[$0] } : nil))
        }
        conversation.replaceTurns(read, existing: existing)
        conversation.trackFiled()
        publish()
    }

    // MARK: Turns

    /// A message arrived and `sync` has taken it in: folds if that is due,
    /// then attaches what an earlier topic holds about it.
    func messageArrived(_ text: String, turnID: UUID) async {
        isTurnRunning = true
        await background.messageArrived()
        publish()
        guard attached[turnID] == nil else { return }
        let recalled = await FoldUnpacker.block(for: text, in: conversation, recall: recall).block
        let blocks = [conversation.announceSummaries(), recalled].compactMap(\.self)
        guard !blocks.isEmpty else { return }
        attached[turnID] = blocks.joined(separator: "\n")
        attachments.save(attached, for: conversation.id)
    }

    /// The reply is in, and `sync` has taken it in.
    func turnEnded() {
        isTurnRunning = false
        background.turnEnded()
        checkForIdle()
    }

    // MARK: Topics

    /// The number of fresh starts so far, which memory keeps with each turn.
    var segment: Int { conversation.state.freshStarts ?? 0 }

    /// Files what isn't in a topic as one, and clears the context. The summary
    /// follows on its own. `all` are the chat's turns, in order.
    func saveAsTopic(_ all: [ChatTurn]) {
        guard !isTurnRunning else { return }
        let covered = Set(conversation.state.folds.flatMap(\.coveredTurnIDs))
        let first = all.first { $0.role == .user && !covered.contains($0.id) && !$0.contentIsBlank }
        guard conversation.save(all.map(\.id), title: Self.provisionalTitle(first?.content ?? "")) else { return }
        background.turnsMoved()
        publish()
        checkForIdle()
    }

    /// Takes what isn't in a saved topic out of the conversation, and returns
    /// the turns for the chat to remove. `all` are its turns, in order.
    func discard(_ all: [ChatTurn]) -> Set<UUID> {
        remove { $0.discard(all.map(\.id)) }
    }

    /// Takes a topic out, and returns the turns for the chat to remove.
    func delete(_ topic: TopicFold) -> Set<UUID> { remove { $0.delete(topic: topic.topicID) } }

    private func remove(_ take: (HomeConversation) -> Set<UUID>) -> Set<UUID> {
        guard !isTurnRunning else { return [] }
        let before = conversation.state.folds
        let gone = take(conversation)
        guard !gone.isEmpty else { return [] }
        background.turnsMoved()
        // What later messages were sent along from a topic that is gone.
        let left = Set(conversation.state.folds.map(\.id))
        let handles = before.filter { !left.contains($0.id) }.map(\.handle)
        attached = attached.filter { !gone.contains($0.key) }
            .compactMapValues { FoldUnpacker.removing(handles, from: $0) }
        attachments.save(attached, for: conversation.id)
        publish()
        checkForIdle()
        return gone
    }

    /// Goes on with what a relaunch interrupted.
    func resumeSaving() {
        guard conversation.savingFold != nil else { return }
        background.resumeSaving()
        checkForIdle()
    }

    /// Shows at once. The prompt follows at the next fold or idle rebuild.
    func rename(_ topic: TopicFold, to title: String) {
        conversation.rename(topic.id, to: title)
        publish()
    }

    /// Until the summary brings a name: how the topic began.
    static func provisionalTitle(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let words = line.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return L("Saved topic") }
        return words.count > 60 ? String(words.prefix(60)).trimmingCharacters(in: .whitespaces) + "…" : words
    }

    /// Folds while the user is away, once per absence. While the model may not
    /// write folds, it keeps checking.
    private func checkForIdle() {
        guard checksForIdle, idleCheck == nil, let idle = AgentModeRuntimeConfig.bundled?.idle else { return }
        idleCheck = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(idle.checkSeconds))
                guard let self, !Task.isCancelled else { return }
                guard !self.isTurnRunning, self.background.mayFold(),
                    CapabilityIndexIdleRebuilder.isIdle(for: idle.thresholdSeconds)
                else { continue }
                if await self.background.userAway() { self.publish() }
                self.idleCheck = nil
                return
            }
        }
    }

    /// Waits for the folds being written.
    func settled() async { await background.settled() }

    /// Stops all work: the user turned agent mode off or closed the chat.
    func stop() {
        idleCheck?.cancel()
        idleCheck = nil
        background.stop()
    }

    private func publish() {
        guard folds != conversation.state.folds else { return }
        Self.known[conversation.id] = conversation.state.topics
        folds = conversation.state.folds
    }
}

/// Writes fold episodes only while the Orchestrator builds memory.
private struct HomeEpisodes: FoldEpisodeSink {
    let memory: MemoryFoldEpisodes

    func record(_ fold: TopicFold, conversation: UUID, at: Date) async {
        guard MemoryConfigurationStore.load().enabled else { return }
        guard await !AgentManager.shared.effectiveMemoryDisabled(for: Agent.defaultId) else { return }
        await memory.record(fold, conversation: conversation, at: at)
    }
}

/// The fold text the host attached to user turns, kept so a relaunch sends
/// the same bytes. One file per conversation, beside its folds.
struct FoldAttachmentStore: Sendable {
    let directory: URL

    init(directory: URL = OsaurusPaths.orchestratorFoldsDirectory()) { self.directory = directory }

    private func file(_ conversation: UUID) -> URL {
        directory.appendingPathComponent("\(conversation.uuidString).attached.json")
    }

    func load(_ conversation: UUID) -> [UUID: String] {
        guard let data = try? Data(contentsOf: file(conversation)) else { return [:] }
        return (try? JSONDecoder().decode([UUID: String].self, from: data)) ?? [:]
    }

    func remove(_ conversation: UUID) { try? FileManager.default.removeItem(at: file(conversation)) }

    func save(_ attached: [UUID: String], for conversation: UUID) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(attached).write(to: file(conversation), options: .atomic)
        } catch {
            print("[Osaurus][Folds] saving attached folds failed: \(error.localizedDescription)")
        }
    }
}
