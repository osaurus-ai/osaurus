//
//  EvalStubTools.swift
//  osaurus
//
//  Catalog entries as stub dynamic tools for the agent-mode evals. A stub
//  returns a fixed success envelope, or the outcome a case scripts, and does nothing; the arm scores which
//  tool the model chose and the arguments it wrote, not what the tool did.
//

import Foundation

struct EvalStubTool: OsaurusTool {
    let name: String
    let description: String
    let parameters: JSONValue?
    /// What the catalog says this entry is; the capability index lists it so.
    let kind: CapabilityKind

    func execute(argumentsJSON: String) async throws -> String {
        EvaluatorToolStubs.outcome?(name, argumentsJSON)?.envelope(tool: name)
            ?? ToolEnvelope.success(tool: name, text: "done")
    }
}

@MainActor
public enum EvalStubTools {
    public struct Spec: Sendable {
        public let name: String
        public let description: String
        public let parameters: JSONValue
        public let kind: CapabilityKind

        public init(name: String, description: String, parameters: JSONValue, kind: CapabilityKind = .plugin) {
            self.name = name
            self.description = description
            self.parameters = parameters
            self.kind = kind
        }
    }

    /// Registers each spec as an enabled dynamic tool and returns the names
    /// registered; a name already taken by another tool is skipped.
    public static func install(_ specs: [Spec]) -> [String] {
        ToolRegistry.shared.registerEvalStubTools(
            specs.map {
                EvalStubTool(name: $0.name, description: $0.description, parameters: $0.parameters, kind: $0.kind)
            })
    }

    public static func uninstall(_ names: [String]) {
        ToolRegistry.shared.unregisterEvalStubTools(names)
    }
}
