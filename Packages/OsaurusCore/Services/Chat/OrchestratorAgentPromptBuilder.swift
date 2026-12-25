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
        public var notes: Bool
        public var folds: Bool

        public init(
            configure: Bool, delegate: Bool, clarify: Bool, gateway: Bool = false, notes: Bool = false,
            folds: Bool = false
        ) {
            self.configure = configure
            self.delegate = delegate
            self.clarify = clarify
            self.gateway = gateway
            self.notes = notes
            self.folds = folds
        }

        public static func from(toolNames: Set<String>) -> Exposure {
            Exposure(
                configure: toolNames.isSuperset(of: configureToolNames),
                delegate: toolNames.contains(RunWorkflowTool.toolName),
                clarify: toolNames.contains("clarify"),
                gateway: toolNames.contains(CapabilityGatewayTool.toolName),
                notes: toolNames.contains(WorkingNotesTool.toolName),
                folds: toolNames.contains(ReadFoldTool.toolName)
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
    /// only with the gateway in the schema. `notes` is the notes file as of
    /// the last idle rebuild.
    public static func render(
        name: String,
        persona: String,
        toolsAvailable: Bool,
        exposure: Exposure,
        capabilityIndex: String? = nil,
        notes: String? = nil
    ) -> String {
        let index = toolsAvailable && exposure.gateway ? capabilityIndex : nil
        let key =
            "\(name)\u{1F}\(persona)\u{1F}\(toolsAvailable)|\(exposure.configure)|\(exposure.delegate)|\(exposure.clarify)"
            + "|\(exposure.gateway)|\(exposure.notes)|\(exposure.folds)\u{1F}\(index ?? "")\u{1F}\(notes ?? "")"
        if let cached = cache[key] { return cached }
        let rendered = build(
            name: name, persona: persona, toolsAvailable: toolsAvailable, exposure: exposure, capabilityIndex: index,
            notes: notes)
        cache[key] = rendered
        return rendered
    }

    public static func _resetForTests() {
        cache = [:]
    }

    private static func build(
        name: String, persona: String, toolsAvailable: Bool, exposure: Exposure, capabilityIndex: String?,
        notes: String?
    ) -> String {
        var sections = ["# \(name)\n\n" + identity(name: name)]
        let trimmedPersona = persona.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPersona.isEmpty { sections.append(persona) }
        sections.append(rules(toolsAvailable: toolsAvailable, exposure: exposure))
        if let capabilityIndex { sections.append("Installed capabilities:\n" + capabilityIndex) }
        if let notes { sections.append("Your notes:\n" + notes) }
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
                    + "Agreeing to a change in your reply changes nothing. Its `history` action lists past "
                    + "changes with who made each one and the request behind it."
            )
            lines.append(
                "- Leave a setup the user can read. Something that should happen again becomes a named object "
                    + "with a one-sentence description of what it does and why; a one-off task leaves nothing "
                    + "behind. When a request needs something that isn't set up, offer the setup once and wait "
                    + "for a yes. If part of the setup the request depends on is failing, say so."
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
        lines.append(
            "- When a tool needs a value the user hasn't given, ask for it. If you go ahead on an assumption, "
                + "say in your reply what you assumed."
        )
        if exposure.notes {
            lines.append(
                "- When the user settles a lasting preference or way of working, record it with "
                    + "`working_notes`. Your notes appear at the end of this prompt after a while, not at once."
            )
        }
        if exposure.folds {
            lines.append(
                "- Older parts of this conversation are folded into short topics marked `[Folded topic …]`, and the "
                    + "oldest are no longer shown at all. When you don't see a detail you need, search the original "
                    + "messages with `read_fold` and only a `query` before you answer or say you don't know."
            )
        }
        lines.append("- Never type a tool call or its JSON into your reply.")
        return lines.joined(separator: "\n")
    }
}
