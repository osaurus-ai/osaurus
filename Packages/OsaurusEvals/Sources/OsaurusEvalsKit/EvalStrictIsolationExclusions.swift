//
//  EvalStrictIsolationExclusions.swift
//  OsaurusEvalsKit
//
//  Cases a strict-isolation run does not execute: those that need WebKit,
//  computer use, or the user's Apple apps. The list lives in
//  `Config/strict-isolation-exclusions.json`, keyed by suite directory and
//  case id. Excluded cases are reported as skipped with their tag, so they
//  stay in every denominator.
//

import Foundation

public struct EvalStrictIsolationExclusions: Decodable, Sendable {
    /// Path to the exclusion list. Set by the isolation wrapper; a strict
    /// run refuses to start without a readable list.
    public static let environmentKey = "OSAURUS_EVALS_STRICT_EXCLUSIONS"

    public let tags: [String: String]
    public let suites: [String: String]
    public let cases: [String: String]

    public struct Exclusion: Equatable, Sendable {
        public let tag: String
        public let reason: String
    }

    public func exclusion(caseID: String, suiteDirectory: URL) -> Exclusion? {
        let suiteName = suiteDirectory.standardizedFileURL.lastPathComponent
        guard let tag = cases[caseID] ?? suites[suiteName] else { return nil }
        return Exclusion(tag: tag, reason: tags[tag] ?? "excluded under strict isolation")
    }

    /// Every tag used by a suite or case must be described.
    public var undescribedTags: [String] {
        Set(suites.values).union(cases.values).subtracting(tags.keys).sorted()
    }

    public static func load(from url: URL) throws -> EvalStrictIsolationExclusions {
        try JSONDecoder().decode(EvalStrictIsolationExclusions.self, from: Data(contentsOf: url))
    }

    /// The list for this process: loaded once when strict isolation is on,
    /// nil otherwise (and nil when it failed to load, which the strict
    /// preflight refuses).
    public static let active: EvalStrictIsolationExclusions? = {
        let environment = ProcessInfo.processInfo.environment
        guard EvalStrictIsolation.isRequested(environment: environment),
            let path = environment[environmentKey], !path.isEmpty
        else { return nil }
        return try? load(from: URL(fileURLWithPath: path))
    }()

    /// Why the active list is unusable, or nil when it is fine.
    static func loadFailure(environment: [String: String]) -> String? {
        guard let path = environment[environmentKey], !path.isEmpty else {
            return "\(environmentKey) is not set; a strict run needs the exclusion list"
        }
        do {
            let list = try load(from: URL(fileURLWithPath: path))
            let missing = list.undescribedTags
            return missing.isEmpty ? nil : "exclusion list uses undescribed tags: \(missing.joined(separator: ", "))"
        } catch {
            return "exclusion list \(path) could not be read: \(error.localizedDescription)"
        }
    }
}
