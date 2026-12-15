//
//  EvalProcessLines.swift
//  OsaurusCore
//
//  The `INFO` and `WARN` lines eval lanes attach to a row: what the run
//  cost, how it went, and how its reply reads to the person. Shared by the
//  agent-loop, Architect and Configurator lanes so `architect-ledger.py`
//  reads every lane the same way.
//

import Foundation

public enum EvalProcessLines {

    /// Calls by name and in order, failed calls by error kind, the largest
    /// results, the context split, tokens, retries, and the first step.
    public static func agentLoop(_ transcript: AgentLoopTranscript) -> [String] {
        var lines: [String] = []
        var counts: [String: Int] = [:]
        for call in transcript.toolCalls { counts[call.name, default: 0] += 1 }
        lines.append(
            "INFO tool calls \(transcript.toolCalls.count): "
                + counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key)×\($0.value)" }.joined(separator: ", "))
        let errors = transcript.toolCalls.filter(\.wasError)
        if !errors.isEmpty {
            lines.append(
                "INFO failed calls \(errors.count): "
                    + errors.map { "\($0.name)[\(errorKind($0.resultPreview) ?? "?")]" }.joined(separator: ", "))
        }
        lines.append("INFO tools in order: \(transcript.toolCalls.map(\.name).joined(separator: " → "))")
        let largest = transcript.toolCalls.sorted { ($0.resultCharacters ?? 0) > ($1.resultCharacters ?? 0) }.prefix(3)
        if !largest.isEmpty {
            lines.append(
                "INFO largest results: "
                    + largest.map { "\($0.name) step \($0.step) ~\(($0.resultCharacters ?? 0) / 4) tok" }
                    .joined(separator: ", "))
        }
        if let attribution = transcript.contextAttribution {
            lines.append(
                "INFO context: system \(attribution.systemPromptTokens) tok, tools \(attribution.toolSchemaTokens) tok, "
                    + "top "
                    + attribution.topContributors(3).map { "\($0.name) \($0.tokens)" }.joined(separator: ", "))
            if let history = attribution.history {
                lines.append(
                    "INFO history: tool results \(history.toolResultTokens) tok over \(history.toolResultCount), "
                        + "assistant \(history.assistantTokens) tok, user \(history.userTokens) tok")
            }
        }
        if let prompt = transcript.promptTokensTotal {
            lines.append(
                "INFO prompt tokens \(prompt) over \(transcript.modelSteps ?? 0) steps, peak "
                    + "\(transcript.peakContextTokens ?? 0)")
        }
        if let input = transcript.providerInputTokens, let output = transcript.completionTokens {
            lines.append(
                "INFO billed tokens: input \(input), cached \(transcript.providerCachedInputTokens ?? 0), "
                    + "output \(output)")
        }
        if let retries = transcript.providerRetries {
            lines.append("INFO provider retries: \(retries) (requests the provider throttled or dropped, sent again)")
        }
        if let first = transcript.stepDiagnostics.first, let tokens = first.completionTokens {
            lines.append(
                "INFO first step: \(tokens) output tokens"
                    + (transcript.firstActionMs.map { ", first action after \(Int($0 / 1000)) s" } ?? ""))
        }
        return lines
    }

    /// The `kind` of a tool error envelope, or nil. Reads a whole envelope
    /// or one a transcript preview cut short.
    public static func errorKind(_ envelope: String) -> String? {
        if let data = envelope.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            return object["kind"] as? String
        }
        guard let range = envelope.range(of: #""kind"\s*:\s*"([A-Za-z_]+)""#, options: .regularExpression) else {
            return nil
        }
        return envelope[range].split(separator: "\"").dropFirst(2).first.map(String.init)
    }
}

/// What a reply to the person should not do. Each lane picks the rules its
/// persona states; a broken rule is reported, never scored.
public struct EvalReplyRules: Sendable {
    /// Words over this read as more than a short answer. nil: no limit.
    public var wordLimit: Int?
    /// Tool names that should not reach the person.
    public var toolNames: [String]
    /// No tool call, YAML or JSON typed into the reply.
    public var noTypedCalls: Bool
    /// Path prefixes of the machine the person never sees (the run's temp
    /// folder), which should not appear in the reply.
    public var machinePaths: [String]
    /// A few plain sentences: no headings, bold or tables.
    public var plainSentences: Bool

    public init(
        wordLimit: Int? = nil,
        toolNames: [String] = [],
        noTypedCalls: Bool = false,
        machinePaths: [String] = [],
        plainSentences: Bool = false
    ) {
        self.wordLimit = wordLimit
        self.toolNames = toolNames
        self.noTypedCalls = noTypedCalls
        self.machinePaths = machinePaths
        self.plainSentences = plainSentences
    }

    /// The temp-folder prefixes every eval workspace sits under.
    public static let tempFolders = ["/var/folders/", "/private/var/folders/", "/private/tmp/"]

    /// What in `reply` breaks these rules, or nil.
    public func issue(_ reply: String) -> String? {
        var issues: [String] = []
        let named = Set(toolNames).sorted().filter { reply.contains($0) }
        if !named.isEmpty { issues.append("names \(named.joined(separator: ", "))") }
        if noTypedCalls,
            reply.range(of: #"\"(action|arguments)\"\s*:"#, options: .regularExpression) != nil
                || reply.range(of: #"(?m)^```\s*(ya?ml|json)"#, options: .regularExpression) != nil
                || reply.contains("<tool_call>")
        {
            issues.append("types a tool call, YAML or JSON")
        }
        if machinePaths.contains(where: { !$0.isEmpty && reply.contains($0) }) {
            issues.append("shows a machine path")
        }
        let words = reply.split(whereSeparator: { $0.isWhitespace }).count
        if let wordLimit, words > wordLimit { issues.append("\(words) words") }
        if plainSentences {
            let lines = reply.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            if lines.contains(where: { $0.hasPrefix("#") }) { issues.append("headings") }
            if reply.range(of: #"\*\*[^*\n]+\*\*"#, options: .regularExpression) != nil { issues.append("bold") }
            if lines.contains(where: { $0.hasPrefix("|") && $0.hasSuffix("|") }) { issues.append("a table") }
        }
        return issues.isEmpty ? nil : issues.joined(separator: "; ")
    }
}
