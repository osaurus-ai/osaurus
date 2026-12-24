//
//  OrchestratorAgentPromptBuilder.swift
//  osaurus
//
//  The Orchestrator's prompt in agent mode: identity and voice first, then
//  the user's persona text, then the operational rules. There is no Team
//  section; agents are reached through the tools. Router mode keeps
//  `DefaultAgentSystemPromptBuilder` and never renders this.
//
//  Each variant is memoized, so every turn with the same exposure sees
//  byte-identical text and the prompt prefix stays in the KV cache.
//

import Foundation

@MainActor
public enum OrchestratorAgentPromptBuilder {
    private static var cache: [String: String] = [:]

    /// The tools the rules name. A rule renders only when its tool is in
    /// the request schema, so the prompt never names a tool the request lacks.
    public struct Exposure: Hashable, Sendable {
        public var configure: Bool
        public var delegate: Bool
        public var clarify: Bool
        public var gateway: Bool

        public init(configure: Bool, delegate: Bool, clarify: Bool, gateway: Bool = false) {
            self.configure = configure
            self.delegate = delegate
            self.clarify = clarify
            self.gateway = gateway
        }

        public static func from(toolNames: Set<String>) -> Exposure {
            Exposure(
                configure: toolNames.isSuperset(of: configureToolNames),
                delegate: toolNames.contains(RunWorkflowTool.toolName),
                clarify: toolNames.contains("clarify"),
                gateway: toolNames.contains(CapabilityGatewayTool.toolName)
            )
        }
    }

    nonisolated static let configureToolNames: Set<String> = ["osaurus_inspect", "osaurus_help", "osaurus_config"]

    /// Identity and voice. Stays under 100 tokens.
    static func identity(name: String) -> String {
        "You are \(name), the user's assistant in Osaurus, in one continuous conversation. "
            + "You do the work yourself with your tools. Speak in the first person: direct, warm, "
            + "and brief. Say what you did and what you noticed. Report results in your own words "
            + "and name the sources they give. Never say work is done unless a result shows it."
    }

    /// `capabilityIndex` is the index's one-line-per-entry text; it renders
    /// only with the gateway in the schema.
    public static func render(
        name: String,
        persona: String,
        toolsAvailable: Bool,
        exposure: Exposure,
        capabilityIndex: String? = nil
    ) -> String {
        let index = toolsAvailable && exposure.gateway ? capabilityIndex : nil
        let key =
            "\(name)\u{1F}\(persona)\u{1F}\(toolsAvailable)|\(exposure.configure)|\(exposure.delegate)|\(exposure.clarify)"
            + "|\(exposure.gateway)\u{1F}\(index ?? "")"
        if let cached = cache[key] { return cached }
        let rendered = build(
            name: name, persona: persona, toolsAvailable: toolsAvailable, exposure: exposure, capabilityIndex: index)
        cache[key] = rendered
        return rendered
    }

    public static func _resetForTests() {
        cache = [:]
    }

    private static func build(
        name: String, persona: String, toolsAvailable: Bool, exposure: Exposure, capabilityIndex: String?
    ) -> String {
        var sections = ["# \(name)\n\n" + identity(name: name)]
        let trimmedPersona = persona.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPersona.isEmpty { sections.append(persona) }
        sections.append(rules(toolsAvailable: toolsAvailable, exposure: exposure))
        if let capabilityIndex { sections.append("Installed capabilities:\n" + capabilityIndex) }
        return sections.joined(separator: "\n\n")
    }

    private static func rules(toolsAvailable: Bool, exposure: Exposure) -> String {
        guard toolsAvailable else {
            return "Tools are unavailable in this request. Answer from the conversation and your knowledge, "
                + "and say when a request needs tool access."
        }
        var lines = ["Rules:"]
        lines.append(
            "- Do the work yourself when your tools cover it. A single tool call or a short lookup "
                + "is never delegated."
        )
        if exposure.configure {
            lines.append(
                "- `osaurus_inspect` and `osaurus_help` read the live Osaurus setup. `osaurus_config` "
                    + "plans a change, and the user approves it on the approval card before it applies. "
                    + "Agreeing to a change in your reply changes nothing."
            )
        }
        if exposure.delegate {
            lines.append(
                "- Delegate with `run_workflow` only for long self-contained work, parallel work, or work "
                    + "that needs another agent's tools or folder. Write a complete brief: goal, inputs, "
                    + "constraints, and expected output. Check the result against the brief, and dispatch "
                    + "again if something is missing."
            )
        }
        if exposure.gateway {
            lines.append(
                "- Installed capabilities are listed at the end. Reach one with `capability`: `describe` "
                    + "returns its arguments, and `invoke` runs it by name. Invoking one you haven't "
                    + "described returns its arguments without running it."
            )
        }
        if exposure.clarify {
            lines.append("- Ask at most one clarifying question per turn (`clarify`), and only when the request is ambiguous.")
        }
        lines.append("- Never type a tool call or its JSON into your reply.")
        return lines.joined(separator: "\n")
    }
}
