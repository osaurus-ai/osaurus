//
//  ConfiguratorEvaluator.swift
//  osaurus
//
//  Drives one real Configurator handoff for the OsaurusEvals `configurator`
//  domain: the same seed (the user's words, the matching catalog rows and
//  guide sections), persona, tool surface, and step budget a
//  `configurator_handoff` from the Orchestrator gets, on the same
//  `HiddenAgentHandoffKind`. Every tool call the Configurator makes is
//  recorded so a case can score selection and arguments.
//
//  Headless: there is no approval card, so tool prompts auto-approve, as in
//  the `default_agent` lane before the split. Cases score what the model
//  chose, not the human tap.
//

import Foundation

@MainActor
public enum ConfiguratorEvaluator {
    /// Same bound as the `default_agent` lane: a hung live-service call
    /// becomes a typed timeout instead of wedging the suite.
    public static let toolExecutionTimeout: TimeInterval = 25
    /// Tools that own their budget in the app (`osaurus_import` fetches and
    /// runs a local reader with its own wall clock) get the longer bound,
    /// so the lane measures the tool rather than the cap.
    public static let ownBudgetToolExecutionTimeout: TimeInterval = 300

    public static func run(query: String, model: String? = nil) async -> CapabilityClaimsTranscript {
        ConfigurationDomainBootstrap.registerBuiltIns()
        let resolvedModel = model ?? ChatConfigurationStore.load().coreModelIdentifier ?? "foundation"
        let sessionId = "eval-configurator-\(UUID().uuidString)"
        let log = HandoffToolLog()
        let dispatch: @Sendable (ServiceToolInvocation) async -> String = { invocation in
            let ownsBudget = await MainActor.run { ToolRegistry.shared.bypassesTimeout(invocation.toolName) }
            let result = await ChatExecutionContext.$autoApproveToolPrompts.withValue(true) {
                await CapabilityClaimsEvaluator.executeTool(
                    name: invocation.toolName,
                    argumentsJSON: invocation.jsonArguments,
                    timeout: ownsBudget ? ownBudgetToolExecutionTimeout : toolExecutionTimeout)
            }
            log.append(
                HandoffToolCall(name: invocation.toolName, argumentsJSON: invocation.jsonArguments, result: result))
            return result
        }

        let kind = await ChatExecutionContext.$currentAgentId.withValue(Agent.defaultId) {
            await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                await ChatExecutionContext.$currentUserRequest.withValue(query) {
                    await ConfiguratorHandoffTool(evalModel: resolvedModel, dispatchOverride: dispatch)
                        .makeKind(argumentsJSON: #"{"brief":""}"#)
                }
            }
        }
        guard let kind else {
            return Self.transcript(log: log, finalText: "", steps: 0, prompt: "", usage: nil, error: "empty query")
        }

        let scope = SubagentScope(sessionId: sessionId, toolCallId: "eval-handoff", agentId: Agent.defaultId)
        let feed = SubagentFeed(
            toolCallId: "eval-handoff", kindId: kind.capability.id, title: kind.feedTitle,
            agentId: Agent.defaultId, parentSessionId: sessionId)
        var context: ContextSplit?
        do {
            let resolved = try await kind.resolveModel(scope)
            context = Self.contextSplit(kind)
            let prompt = kind.seedMessages.compactMap(\.content).joined(separator: "\n\n")
            // The handoff runs inside the user's chat turn, so its tools see
            // the user's own words (`osaurus_import` grounds in them).
            let result = try await ChatExecutionContext.$currentSessionId.withValue(sessionId) {
                try await ChatExecutionContext.$currentUserRequest.withValue(query) {
                    try await kind.run(scope, resolved, feed: feed, interrupt: InterruptToken())
                }
            }
            return Self.transcript(
                log: log, finalText: result.summary ?? "", steps: result.payload["steps"] as? Int ?? 0,
                prompt: prompt, usage: result.payload["usage"] as? [String: Any], error: nil, context: context)
        } catch {
            let prompt = kind.seedMessages.compactMap(\.content).joined(separator: "\n\n")
            return Self.transcript(
                log: log, finalText: "", steps: 0, prompt: prompt, usage: nil, error: "\(error)", context: context)
        }
    }

    /// What one handoff starts from, in estimated tokens.
    struct ContextSplit {
        var persona: Int
        var tools: Int
        var seed: Int
    }

    private static func contextSplit(_ kind: HiddenAgentHandoffKind) -> ContextSplit {
        let persona = kind.seedMessages.first { $0.role == "system" }?.content ?? ""
        let specs = ToolRegistry.shared.specs(forTools: ToolRegistry.configuratorAllowedToolNames.sorted())
        return ContextSplit(
            persona: TokenEstimator.estimate(persona),
            tools: ToolRegistry.shared.totalEstimatedTokens(for: specs),
            seed: TokenEstimator.estimate(kind.seedUserContent))
    }

    private static func transcript(
        log: HandoffToolLog,
        finalText: String,
        steps: Int,
        prompt: String,
        usage: [String: Any]?,
        error: String?,
        context: ContextSplit? = nil
    ) -> CapabilityClaimsTranscript {
        var transcript = CapabilityClaimsTranscript(
            toolCalls: log.all.map {
                .init(name: $0.name, arguments: $0.argumentsJSON, resultPreview: String($0.result.prefix(2000)))
            },
            finalText: finalText,
            iterations: steps,
            hitIterationCap: steps >= ConfiguratorHandoffTool.maxSteps,
            systemPrompt: prompt,
            loadedToolNames: [],
            error: error,
            decodeTokensPerSecond: usage?["tokens_per_second"] as? Double,
            completionTokens: usage?["completion_tokens"] as? Int,
            promptTokensTotal: usage?["prompt_tokens"] as? Int,
            modelSteps: steps
        )
        transcript.processNotes = processMetrics(
            calls: log.all, finalText: finalText, steps: steps, usage: usage, context: context)
        return transcript
    }

    // MARK: - Process metrics

    /// How the run went, as `INFO` and `WARN` lines: calls by name and in
    /// order, failed calls by error kind (read from the full result, before
    /// the transcript cuts it), lookups before the first change, steps
    /// against the handoff's budget, the context split, tokens, and the
    /// reply's length and wording against the persona's rules.
    static func processMetrics(
        calls: [HandoffToolCall],
        finalText: String,
        steps: Int,
        usage: [String: Any]?,
        context: ContextSplit?
    ) -> [String] {
        var lines: [String] = []
        var counts: [String: Int] = [:]
        for call in calls { counts[call.name, default: 0] += 1 }
        lines.append(
            "INFO tool calls \(calls.count): "
                + counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key)×\($0.value)" }.joined(separator: ", "))
        lines.append("INFO tools in order: " + calls.map(label).joined(separator: " → "))
        let failed = calls.filter { ToolEnvelope.isError($0.result) }
        if !failed.isEmpty {
            lines.append(
                "INFO failed calls \(failed.count): "
                    + failed.map { "\(label($0))[\(errorKind($0.result) ?? "?")]" }.joined(separator: ", "))
        }
        if let first = calls.firstIndex(where: isChange) {
            let applies = calls.filter(isChange)
            let accepted = applies.filter { !ToolEnvelope.isError($0.result) }.count
            lines.append(
                "INFO lookups before the first change: \(first); changes accepted \(accepted)/\(applies.count)")
        }
        lines.append("INFO steps \(steps)/\(ConfiguratorHandoffTool.maxSteps)")
        if let context {
            lines.append(
                "INFO context: persona \(context.persona) tok, tools \(context.tools) tok, seed \(context.seed) tok")
        }
        if let usage {
            let output = usage["completion_tokens"] as? Int ?? 0
            if let input = usage["billed_input_tokens"] as? Int {
                lines.append(
                    "INFO billed tokens: input \(input), cached \(usage["cached_input_tokens"] as? Int ?? 0), "
                        + "output \(output)")
            }
            if let perStep = usage["step_completion_tokens"] as? [Int], let firstStep = perStep.first {
                lines.append("INFO first step: \(firstStep) output tokens; per step \(perStep)")
            }
            if let rate = usage["tokens_per_second"] as? Double {
                lines.append(String(format: "INFO decode %.1f tok/s", rate))
            }
        }
        let trimmed = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let words = trimmed.split(whereSeparator: { $0.isWhitespace }).count
            if let issue = replyIssue(trimmed) {
                lines.append("WARN reply breaks the persona's rules: \(issue)")
            } else {
                lines.append("INFO reply: \(words) words")
            }
        }
        return lines
    }

    /// The tool and, for the action-taking tools, its action.
    private static func label(_ call: HandoffToolCall) -> String {
        guard let action = JSONValue.parse(call.argumentsJSON)?.objectValue?["action"]?.stringValue else {
            return call.name
        }
        return "\(call.name).\(action)"
    }

    /// A call that changes Osaurus: an apply, a revert, or an import.
    private static func isChange(_ call: HandoffToolCall) -> Bool {
        if call.name == OsaurusImportTool.toolName { return true }
        guard call.name == "osaurus_config" else { return false }
        let action = JSONValue.parse(call.argumentsJSON)?.objectValue?["action"]?.stringValue
        return action == "apply" || action == "revert"
    }

    static func errorKind(_ envelope: String) -> String? {
        guard let data = envelope.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object["kind"] as? String
    }

    /// Words over this read as more than "briefly".
    static let replyWordLimit = 150

    /// What in a reply breaks the persona's rules, or nil: a tool named to
    /// the user, a tool call, YAML or JSON typed into the reply, or a reply
    /// far longer than "briefly".
    static func replyIssue(_ reply: String) -> String? {
        var issues: [String] = []
        let named = ConfiguratorSystemPromptBuilder.requiredToolNames.sorted().filter { reply.contains($0) }
        if !named.isEmpty { issues.append("names \(named.joined(separator: ", "))") }
        if reply.range(of: #"\"action\"\s*:"#, options: .regularExpression) != nil
            || reply.range(of: #"(?m)^```\s*(ya?ml|json)"#, options: .regularExpression) != nil
        {
            issues.append("types a tool call, YAML or JSON")
        }
        let words = reply.split(whereSeparator: { $0.isWhitespace }).count
        if words > replyWordLimit { issues.append("\(words) words") }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }
}
