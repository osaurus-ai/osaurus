//
//  EvalCodingSet.swift
//  OsaurusEvalsKit
//
//  The cases whose person is a developer, from `Config/coding-set.json`.
//  `make evals-coding` runs them as a regression gate; the agent-loop
//  runner holds their replies to the rules for a developer.
//

import Foundation

public enum EvalCodingSet {

    /// Case ids and id prefixes in the set. Empty when the file is missing.
    public static var entries: [String] {
        lock.withLock {
            if let cached { return cached }
            let loaded = load() ?? []
            cached = loaded
            return loaded
        }
    }

    public static func contains(caseID: String) -> Bool {
        contains(caseID: caseID, entries: entries)
    }

    static func contains(caseID: String, entries: [String]) -> Bool {
        entries.contains { $0.hasSuffix(".") ? caseID.hasPrefix($0) : caseID == $0 }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: [String]?

    /// `OSAURUS_EVALS_CODING_SET`, then the checkout-relative path, then
    /// the path beside this source file (covers `swift test`).
    static func load(environment: [String: String] = ProcessInfo.processInfo.environment) -> [String]? {
        var urls: [URL] = []
        if let override = environment["OSAURUS_EVALS_CODING_SET"]?.trimmingCharacters(in: .whitespaces),
            !override.isEmpty
        {
            urls.append(URL(fileURLWithPath: override))
        }
        urls.append(URL(fileURLWithPath: "Packages/OsaurusEvals/Config/coding-set.json"))
        urls.append(URL(fileURLWithPath: "Config/coding-set.json"))
        urls.append(
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Config/coding-set.json"))
        for url in urls {
            guard let data = try? Data(contentsOf: url),
                let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                let cases = root["cases"] as? [String], !cases.isEmpty
            else { continue }
            return cases
        }
        return nil
    }
}
