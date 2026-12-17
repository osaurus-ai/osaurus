//
//  FolderRunLeaseTests.swift
//  OsaurusCoreTests
//
//  A folder an active run is working in is never cleared, nor its access
//  released, by a view lifecycle event or a settings observer. The
//  "sandbox on ⇒ no host folder" rule is applied where the setting
//  changes, deferred until the run ends, and re-checked then.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct FolderRunLeaseTests {

    // MARK: - Helpers

    private func makeRoot(_ token: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-run-lease-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in LeaseProbeEngine.files {
            try token.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        return dir
    }

    private func makeAgent(sandboxEnabled: Bool) -> Agent {
        let agent = Agent(
            name: "Run lease \(UUID().uuidString.prefix(6))",
            autonomousExec: AutonomousExecConfig(enabled: sandboxEnabled)
        )
        AgentStore.save(agent)
        AgentManager.shared.refresh()
        return agent
    }

    /// Saves the setting through `AgentManager.update`, the path every
    /// editor, declarative apply, and reload share.
    private func setSandbox(_ enabled: Bool, for agentId: UUID) throws {
        var agent = try #require(AgentManager.shared.agent(for: agentId))
        agent.autonomousExec = AutonomousExecConfig(enabled: enabled)
        AgentManager.shared.update(agent)
    }

    private func makeSession(
        agent: Agent, state: ChatFolderState, engine: LeaseProbeEngine? = nil
    ) -> ChatSession {
        let session = ChatSession(folderState: state)
        session.agentId = agent.id
        session.toolsDisabledForTestingOverride = false
        session.forceChatEngineRouteForTests = true
        session.selectedModel = "run-lease-probe"
        if let engine { session.chatEngineFactory = { _ in engine } }
        return session
    }

    // MARK: - Active run

    @Test func sandboxTurnedOnMidRunKeepsTheFolderUntilTheRunEnds() async throws {
        try await ChatHistoryTestStorage.run {
            let token = "lease-\(UUID().uuidString.prefix(8))"
            let root = try makeRoot(token)
            defer { try? FileManager.default.removeItem(at: root) }
            let agent = makeAgent(sandboxEnabled: false)
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let engine = LeaseProbeEngine(midRun: {
                try setSandbox(true, for: agent.id)
                try await waitUntil { state.hasPendingSandboxClear }
                #expect(state.hasActiveFolder, "a run's folder must survive the setting change")
                #expect(state.isInUseByRun)
                #expect(state.access != nil, "the access grant must not be released mid-run")
            })
            let session = makeSession(agent: agent, state: state, engine: engine)
            session.send("Read proof.txt twice")
            try await waitUntil(timeout: .seconds(20)) { session.turns.last?.content == "Probe finished." }
            try await waitUntil { !session.isSendActiveForComposer }

            let requests = await engine.requests
            #expect(requests.count == 3)
            let last = try #require(requests.last)
            #expect(last.components(separatedBy: token).count - 1 >= 2, "both reads saw the bound folder")
            #expect(!last.contains(PromptWorkingFolderTool.attachFolderSteer))

            try await waitUntil { !state.hasSelection }
            #expect(!state.isInUseByRun)
            #expect(!state.hasPendingSandboxClear)
        }
    }

    @Test func settingFlippedBackOffBeforeTheRunEndsKeepsTheFolder() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("flip-back")
            defer { try? FileManager.default.removeItem(at: root) }
            let agent = makeAgent(sandboxEnabled: false)
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let engine = LeaseProbeEngine(midRun: {
                try setSandbox(true, for: agent.id)
                try await waitUntil { state.hasPendingSandboxClear }
                try setSandbox(false, for: agent.id)
            })
            let session = makeSession(agent: agent, state: state, engine: engine)
            session.send("Read proof.txt twice")
            try await waitUntil(timeout: .seconds(20)) { session.turns.last?.content == "Probe finished." }
            try await waitUntil { !session.isSendActiveForComposer && !state.isInUseByRun }
            try await waitUntil { !state.hasPendingSandboxClear }
            #expect(state.hasActiveFolder)
            #expect(sameFolder(state.rootPath, root))
        }
    }

    @Test func folderThatStopsOpeningMidRunIsReportedAsTemporarilyUnavailable() async throws {
        try await ChatHistoryTestStorage.run {
            let token = "reach-\(UUID().uuidString.prefix(8))"
            let root = try makeRoot(token)
            let manager = FileManager.default
            defer {
                try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
                try? manager.removeItem(at: root)
            }
            let agent = makeAgent(sandboxEnabled: false)
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let lines = TraceLines()
            let engine = LeaseProbeEngine(reads: 3) { step in
                if step == 2 { try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: root.path) }
                if step == 3 { try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
            }
            let session = makeSession(agent: agent, state: state, engine: engine)
            try await FolderTrace.$sinkForTests.withValue({ lines.append($0) }) {
                session.send("Read three files")
                try await waitUntil(timeout: .seconds(20)) { session.turns.last?.content == "Probe finished." }
                try await waitUntil { !session.isSendActiveForComposer }
            }

            let requests = await engine.requests
            try #require(requests.count == 4)
            let lost = FolderAccessIssue.unavailable("\(root.lastPathComponent) cannot be opened right now")
            #expect(requests[2].contains(lost.message), "the failed read and the next prompt name a temporary outage")
            #expect(requests[3].components(separatedBy: token).count - 1 >= 2, "the read after access returned ran")
            for request in requests {
                #expect(!request.contains(PromptWorkingFolderTool.attachFolderSteer))
                #expect(!request.contains("File not found"))
            }
            #expect(lines.snapshot.contains { $0.hasPrefix("access lost") })
            #expect(lines.snapshot.contains { $0.hasPrefix("access back") })
            #expect(state.hasActiveFolder && state.issue == nil, "the selection itself never changed")
        }
    }

    // MARK: - Idle chats

    @Test func sandboxTurnedOnForAnIdleChatClearsItsFolder() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("idle")
            defer { try? FileManager.default.removeItem(at: root) }
            let agent = makeAgent(sandboxEnabled: false)
            let state = ChatFolderState()
            let session = makeSession(agent: agent, state: state)
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            try setSandbox(true, for: agent.id)
            try await waitUntil { !state.hasSelection }
            withExtendedLifetime(session) {}
        }
    }

    @Test func dispatchFolderSurvivesTheSandboxTurningOn() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("dispatch")
            defer { try? FileManager.default.removeItem(at: root) }
            let agent = makeAgent(sandboxEnabled: false)
            let state = ChatFolderState()
            let session = makeSession(agent: agent, state: state)
            session.folderContextFromDispatchBookmark = true
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .dispatch)
            try setSandbox(true, for: agent.id)
            // Give the observer's main-actor hop time to run.
            try await Task.sleep(for: .milliseconds(200))
            #expect(state.hasActiveFolder)
            session.applySandboxExclusivity()
            #expect(state.hasActiveFolder)
        }
    }

    @Test func loadingAChatOfASandboxedAgentDropsItsFolder() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("load")
            defer { try? FileManager.default.removeItem(at: root) }
            let agent = makeAgent(sandboxEnabled: true)
            let session = makeSession(agent: agent, state: ChatFolderState())
            var data = session.toSessionData()
            data.folderPath = root.path
            session.load(from: data)
            #expect(!session.folderState.hasSelection)
        }
    }

    @Test func agentsWithSandboxTurnedOnReportsOnlyOffToOnTransitions() {
        let off = Agent(name: "Off", autonomousExec: AutonomousExecConfig(enabled: false))
        let on = Agent(name: "On", autonomousExec: AutonomousExecConfig(enabled: true))
        var turnedOn = off
        turnedOn.autonomousExec = AutonomousExecConfig(enabled: true)
        var turnedOff = on
        turnedOff.autonomousExec = AutonomousExecConfig(enabled: false)
        let added = Agent(name: "Added", autonomousExec: AutonomousExecConfig(enabled: true))
        let ids = AgentManager.agentsWithSandboxTurnedOn(
            from: [off, on], to: [turnedOn, turnedOff, added], availability: .available)
        #expect(ids == [off.id])
    }

    // MARK: - Lease and log

    @Test func clearForSandboxDefersWhileLeasedAndLogsTheReason() async throws {
        let root = try makeRoot("log")
        defer { try? FileManager.default.removeItem(at: root) }
        let lines = TraceLines()
        try await FolderTrace.$sinkForTests.withValue({ line in lines.append(line) }) {
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let binding = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            #expect(state.isInUseByRun)
            #expect(!state.clearForSandbox())
            #expect(state.hasActiveFolder && state.hasPendingSandboxClear)
            #expect(binding.root != nil)
            binding.release()
            binding.release()
            #expect(!state.isInUseByRun)
            #expect(state.clearForSandbox())
            #expect(!state.hasSelection)
            let all = lines.snapshot
            let deferred = try #require(all.first { $0.hasPrefix("defer clear") })
            #expect(deferred.contains("reason=sandboxEnabled") && deferred.contains("inRun=true"))
            #expect(deferred.contains("FolderRunLeaseTests.swift"))
            let cleared = try #require(all.first { $0.hasPrefix("clear ") })
            #expect(cleared.contains("reason=sandboxEnabled") && cleared.contains("inRun=false"))
        }
    }

    @Test func sandboxedBindingTakesNoLease() async throws {
        let root = try makeRoot("sandboxed")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = ChatFolderState()
        _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
        let sandboxed = ChatFolderBinding(state: state, sandboxEnabled: true, fromDispatch: false)
        #expect(!state.isInUseByRun)
        let dispatch = ChatFolderBinding(state: state, sandboxEnabled: true, fromDispatch: true)
        #expect(state.isInUseByRun)
        dispatch.release()
        withExtendedLifetime(sandboxed) {}
        state.clearFolder(reason: .sessionReset)
    }

    // MARK: - Composer lifecycle

    @Test func composerRemovedAndReAddedDuringARunLeavesTheFolderAlone() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("composer")
            defer { try? FileManager.default.removeItem(at: root) }
            // The agent reads as sandboxed while the folder is bound: what a
            // transient read, an agent mix-up across tabs, or a setting saved
            // mid-run looks like to the composer.
            let agent = makeAgent(sandboxEnabled: true)
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let binding = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            defer { binding.release() }
            let generation = state.generation

            let model = ComposerHostModel(agentId: agent.id)
            var appearances = 0
            let composer = HostedComposer(
                ComposerHost(model: model, folderState: state) { appearances += 1 })
            defer { composer.close() }
            try await composer.settle()
            model.showsComposer = false
            try await composer.settle()
            model.showsComposer = true
            try await composer.settle()

            #expect(appearances >= 2, "the composer must actually have re-appeared")
            #expect(state.hasActiveFolder)
            #expect(state.generation == generation)
            #expect(sameFolder(state.rootPath, root))
            #expect(binding.root != nil)
        }
    }

    /// The live Step 0 repro: switching the window to a sandboxed agent's tab
    /// while another tab's run was working cleared that run's folder, because
    /// the composer saw the new agent's setting before its old folder state
    /// was swapped out.
    @Test func composerSwitchingToASandboxedAgentLeavesTheRunningFolderAlone() async throws {
        try await ChatHistoryTestStorage.run {
            let root = try makeRoot("switch")
            defer { try? FileManager.default.removeItem(at: root) }
            let running = makeAgent(sandboxEnabled: false)
            let sandboxed = makeAgent(sandboxEnabled: true)
            let state = ChatFolderState()
            _ = await state.restoreAndWait(bookmark: nil, path: root.path, reason: .sessionLoad)
            let binding = ChatFolderBinding(state: state, sandboxEnabled: false, fromDispatch: false)
            defer { binding.release() }
            let generation = state.generation

            let model = ComposerHostModel(agentId: running.id)
            let composer = HostedComposer(ComposerHost(model: model, folderState: state) {})
            defer { composer.close() }
            try await composer.settle()
            model.agentId = sandboxed.id
            try await composer.settle()

            #expect(state.hasActiveFolder)
            #expect(state.generation == generation)
            #expect(sameFolder(state.rootPath, root))
            #expect(binding.root != nil)
        }
    }
}

@MainActor
private final class HostedComposer {
    private let host: NSHostingView<ComposerHost>
    private let window: NSWindow

    init(_ view: ComposerHost) {
        host = NSHostingView(rootView: view)
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 320),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
    }

    func settle() async throws {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
    }

    func close() { window.close() }
}

// MARK: - Fixtures

private func sameFolder(_ lhs: URL?, _ rhs: URL) -> Bool {
    lhs?.standardizedFileURL.resolvingSymlinksInPath().path == rhs.standardizedFileURL.resolvingSymlinksInPath().path
}

private final class TraceLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    var snapshot: [String] { lock.withLock { lines } }
}

@MainActor
private final class ComposerHostModel: ObservableObject {
    @Published var showsComposer = true
    @Published var agentId: UUID

    init(agentId: UUID) { self.agentId = agentId }
}

private struct ComposerHost: View {
    @ObservedObject var model: ComposerHostModel
    let folderState: ChatFolderState
    let onAppearCount: () -> Void

    var body: some View {
        VStack {
            if model.showsComposer {
                FloatingInputCard(
                    text: .constant(""),
                    selectedModel: .constant(nil),
                    pendingAttachments: .constant([]),
                    isContinuousVoiceMode: .constant(false),
                    voiceInputState: .constant(.idle),
                    showVoiceOverlay: .constant(false),
                    pickerItems: [],
                    activeModelOptions: .constant([:]),
                    isStreaming: true,
                    supportsImages: false,
                    estimatedContextTokens: 0,
                    onSend: { _ in },
                    onStop: {},
                    agentId: model.agentId,
                    onWillRehydrate: onAppearCount,
                    folderState: folderState
                )
            }
        }
        .frame(width: 720, height: 320)
    }
}

/// Each of the first `reads` steps reads a different file (an identical
/// read would be replayed from the task state, not executed). `beforeStep`
/// runs before each step's call, while the run holds the folder. The step
/// after the last read finishes.
private actor LeaseProbeEngine: ChatEngineProtocol {
    static let files = ["proof.txt", "again.txt", "third.txt"]

    private(set) var requests: [String] = []
    private let reads: Int
    private let beforeStep: @MainActor @Sendable (Int) async throws -> Void

    init(reads: Int, beforeStep: @escaping @MainActor @Sendable (Int) async throws -> Void) {
        self.reads = min(reads, Self.files.count)
        self.beforeStep = beforeStep
    }

    /// Two reads; `midRun` runs before the second.
    init(midRun: @escaping @MainActor @Sendable () async throws -> Void) {
        self.init(reads: 2) { step in
            if step == 2 { try await midRun() }
        }
    }

    func streamChat(request: ChatCompletionRequest) async throws -> AsyncThrowingStream<String, Error> {
        requests.append(request.messages.compactMap(\.content).joined(separator: "\n"))
        let step = requests.count
        try await beforeStep(step)
        let path = step <= reads ? Self.files[step - 1] : nil
        return AsyncThrowingStream { stream in
            if let path {
                let call = ServiceToolInvocation(
                    toolName: "file_read", jsonArguments: #"{"path":"\#(path)"}"#, toolCallId: "lease-\(step)")
                stream.finish(throwing: call)
            } else {
                stream.yield("Probe finished.")
                stream.finish()
            }
        }
    }

    func completeChat(request: ChatCompletionRequest) async throws -> ChatCompletionResponse {
        throw CancellationError()
    }
}

private func waitUntil(
    timeout: Duration = .seconds(5),
    _ predicate: @MainActor @escaping () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await predicate() { return }
        try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "FolderRunLeaseTests", code: 1)
}
