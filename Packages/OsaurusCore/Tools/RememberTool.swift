//
//  RememberTool.swift
//  osaurus
//
//  `remember(content, key?)`: the agent saves one durable fact about the
//  user to its own long-term memory, through `MemoryCoordinator.store` —
//  the same screen (dedupe, supersession by key) the distiller's facts pass.
//  Exposed with `search_memory` under the agent's Memory Recall ability.
//

import Foundation

final class RememberTool: OsaurusTool, @unchecked Sendable {
    let name = "remember"
    let description =
        "Save one lasting fact about the user to long-term memory, when the user asks you to remember "
        + "something or states a durable preference or detail. Write one self-contained sentence about "
        + "the user (\"The user's gym is Basalt Athletic Club.\"). Do not save passing remarks, secrets "
        + "or anything already in memory."

    static let maxContentChars = 500

    let parameters: JSONValue? = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "content": .object([
                "type": .string("string"),
                "description": .string("The fact, as one sentence about the user."),
            ]),
            "key": .object([
                "type": .string("string"),
                "description": .string(
                    "Optional attribute name such as `user.home_city` or `user.manager`. A later fact with "
                        + "the same key replaces this one."
                ),
            ]),
        ]),
        "required": .array([.string("content")]),
    ])

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let contentReq = requireString(args, "content", expected: "one sentence about the user", tool: name)
        guard case .value(let raw) = contentReq else { return contentReq.failureEnvelope ?? "" }
        let content = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, content.count <= Self.maxContentChars else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "`content` must be one non-empty sentence of at most \(Self.maxContentChars) characters.",
                field: "content",
                expected: "one sentence about the user",
                tool: name
            )
        }

        guard MemoryConfigurationStore.load().enabled else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "Memory is turned off in Settings → Memory.",
                tool: name
            )
        }
        let agentUUID = ChatExecutionContext.currentAgentId ?? Agent.defaultId
        let memoryOff = await MainActor.run { AgentManager.shared.effectiveMemoryDisabled(for: agentUUID) }
        guard !memoryOff else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "Memory is turned off for this agent.",
                tool: name
            )
        }
        guard MemoryDatabase.shared.isOpen else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "Memory system is not available.",
                tool: name,
                retryable: true
            )
        }

        let result = await MemoryCoordinator.shared.store(
            MemoryStoreRequest(
                agentId: agentUUID.uuidString,
                content: content,
                salience: 0.8,
                tags: ["source:agent"],
                key: (args["key"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                source: ChatExecutionContext.homeTurn
            )
        )
        switch result {
        case .stored:
            return ToolEnvelope.success(tool: name, text: "Saved to memory.")
        case .superseded(_, let replaced):
            return ToolEnvelope.success(
                tool: name,
                text: "Saved to memory; it replaces \(replaced.count) older fact(s) with the same key."
            )
        case .historical:
            return ToolEnvelope.success(
                tool: name,
                text: "Saved as an older fact; memory already holds a newer one with the same key."
            )
        case .duplicate:
            return ToolEnvelope.success(tool: name, text: "Already in memory; nothing new was saved.")
        case .rejected(let reason):
            return ToolEnvelope.failure(kind: .rejected, message: "Not saved: \(reason)", tool: name)
        }
    }
}
