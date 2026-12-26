//
//  RouterUnchangedGoldenTests.swift
//
//  The router-unchanged check for Orchestrator agent mode. In router mode the
//  Orchestrator's composed system prompt, tool schema, context-policy cut, and
//  injected user prefix must stay byte-identical to the goldens captured on
//  `main` before agent mode existed. The goldens live in
//  docs/specs/orchestrator-agent-mode/goldens/router-unchanged/. Recording
//  them again (OSAURUS_RECORD_ROUTER_GOLDENS=1) is only legitimate on a
//  commit whose router code is unchanged from `main`.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct RouterUnchangedGoldenTests {

    static let goldenDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests/Chat
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // Packages/OsaurusCore
        .deletingLastPathComponent()  // Packages
        .deletingLastPathComponent()  // repository root
        .appendingPathComponent("docs/specs/orchestrator-agent-mode/goldens/router-unchanged", isDirectory: true)

    static var recording: Bool {
        ProcessInfo.processInfo.environment["OSAURUS_RECORD_ROUTER_GOLDENS"] == "1"
    }

    private func matchGolden(_ name: String, _ actual: String) throws {
        let url = Self.goldenDirectory.appendingPathComponent(name)
        if Self.recording {
            try FileManager.default.createDirectory(at: Self.goldenDirectory, withIntermediateDirectories: true)
            try actual.write(to: url, atomically: true, encoding: .utf8)
            return
        }
        let expected = try String(contentsOf: url, encoding: .utf8)
        #expect(actual == expected, "\(name) differs from the router golden")
    }

    // MARK: - Composed prompt and tool schema

    static func renderTools(_ tools: [Tool]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        return try tools.map { tool in
            String(decoding: try encoder.encode(tool.function), as: UTF8.self)
        }.joined(separator: "\n")
    }

    private func compose(model: String) async -> ComposedContext {
        ConfigurationDomainBootstrap.registerBuiltIns()
        return await DynamicCatalogTestLock.shared.run {
            await SystemPromptComposer.composeChatContext(
                agentId: Agent.defaultId, executionMode: .none, model: model)
        }
    }

    @Test(arguments: ["qwen3-8b", "anthropic/claude-x"])
    func composedPromptAndToolsMatchTheGolden(model: String) async throws {
        try await SandboxTestLock.runWithStoragePaths {
            await SubagentStoreTestLock.shared.acquire()
            defer { SubagentStoreTestLock.shared.release() }
            let ctx = await compose(model: model)
            let slug = model.replacingOccurrences(of: "/", with: "_")
            try matchGolden("prompt-\(slug).txt", ctx.prompt)
            try matchGolden("tools-\(slug).json", try Self.renderTools(ctx.tools))
        }
    }

    // MARK: - Context policy

    static func exchange(_ index: Int, withTool: Bool) -> [ChatMessage] {
        var messages = [ChatMessage(role: "user", content: "Question \(index): " + String(repeating: "detail ", count: 40))]
        if withTool {
            let call = ToolCall(
                id: "call_\(index)", type: "function",
                function: ToolCallFunction(name: "status", arguments: "{}"))
            messages.append(ChatMessage(role: "assistant", content: nil, tool_calls: [call], tool_call_id: nil))
            messages.append(
                ChatMessage(
                    role: "tool", content: "Result \(index): " + String(repeating: "row ", count: 60),
                    tool_calls: nil, tool_call_id: "call_\(index)"))
        }
        messages.append(ChatMessage(role: "assistant", content: "Answer \(index): " + String(repeating: "word ", count: 80)))
        return messages
    }

    static func history(exchanges: Int) -> [ChatMessage] {
        var messages = [ChatMessage(role: "system", content: "System prompt fixture.")]
        for index in 0 ..< exchanges {
            messages += exchange(index, withTool: index % 2 == 1)
        }
        messages.append(ChatMessage(role: "user", content: "Current question."))
        return messages
    }

    static func renderMessages(_ messages: [ChatMessage]) -> String {
        messages.map { message in
            var line = "[\(message.role)]"
            if let id = message.tool_call_id { line += " tool_call_id=\(id)" }
            if let calls = message.tool_calls {
                line += " tool_calls=" + calls.map { "\($0.function.name)(\($0.function.arguments))#\($0.id)" }
                    .joined(separator: ",")
            }
            return line + "\n" + (message.content ?? "<nil>")
        }.joined(separator: "\n---\n")
    }

    @Test(arguments: [(1, 32_768), (4, 32_768), (9, 32_768), (9, 8_192), (9, 2_048)])
    func contextPolicyCutMatchesTheGolden(exchanges: Int, window: Int) throws {
        let cut = OrchestratorContextPolicy.apply(Self.history(exchanges: exchanges), contextWindow: window)
        try matchGolden("context-policy-\(exchanges)x-\(window).txt", Self.renderMessages(cut))
    }

    // MARK: - Injected user prefix and session state

    @Test
    func injectedPrefixAndSessionStateMatchTheGolden() throws {
        let state = SessionState(
            goal: "Plan the trip",
            decisions: ["Fly on Friday"],
            facts: ["Budget is $2,000"],
            openItems: ["Book the hotel"],
            stale: true)
        let variants: [(String, String?, String?, String?)] = [
            ("all", "Memory line one.\nMemory line two.", "Screen: Calendar is open.", "[Current Time]\n2026-12-17 22:00"),
            ("memory-only", "Memory only.", nil, nil),
            ("time-only", nil, nil, "[Current Time]\n2026-12-17 22:00"),
            ("none", nil, nil, nil),
        ]
        var rendered: [String] = []
        for (label, memory, screen, time) in variants {
            let prefix = SystemPromptComposer.composeInjectedUserPrefix(
                memorySection: memory, screenContext: screen, timeContext: time)
            rendered.append("== \(label)\n\(prefix ?? "<nil>")")
        }
        rendered.append("== session-state\n\(state.rendered())")
        rendered.append("== empty-session-state\n\(SessionState.empty.rendered())")
        try matchGolden("injected-prefix.txt", rendered.joined(separator: "\n"))
    }
}
