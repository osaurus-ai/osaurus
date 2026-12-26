//
//  EvalStubTools.swift
//  osaurus
//
//  Catalog entries as stub dynamic tools for the agent-mode evals. A stub
//  returns a fixed success envelope and does nothing; the arm scores which
//  tool the model chose and the arguments it wrote, not what the tool did.
//

import Foundation

struct EvalStubTool: OsaurusTool {
    let name: String
    let description: String
    let parameters: JSONValue?

    func execute(argumentsJSON _: String) async throws -> String {
        ToolEnvelope.success(tool: name, text: "done")
    }
}

@MainActor
public enum EvalStubTools {
    public struct Spec: Sendable {
        public let name: String
        public let description: String
        public let parameters: JSONValue

        public init(name: String, description: String, parameters: JSONValue) {
            self.name = name
            self.description = description
            self.parameters = parameters
        }
    }

    /// Registers each spec as an enabled dynamic tool and returns the names
    /// registered; a name already taken by another tool is skipped.
    public static func install(_ specs: [Spec]) -> [String] {
        ToolRegistry.shared.registerEvalStubTools(
            specs.map { EvalStubTool(name: $0.name, description: $0.description, parameters: $0.parameters) })
    }

    public static func uninstall(_ names: [String]) {
        ToolRegistry.shared.unregisterEvalStubTools(names)
    }
}
