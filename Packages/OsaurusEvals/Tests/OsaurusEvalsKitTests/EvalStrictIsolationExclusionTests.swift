import Foundation
import Testing

@testable import OsaurusEvalsKit

/// The strict-isolation exclusion list must cover every case that can reach
/// WebKit, computer use, or the user's Apple apps, and name nothing that
/// does not exist.
@Suite
struct EvalStrictIsolationExclusionTests {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // OsaurusEvalsKitTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // OsaurusEvals
    static let suitesRoot = packageRoot.appendingPathComponent("Suites", isDirectory: true)
    static let listURL = packageRoot.appendingPathComponent("Config/strict-isolation-exclusions.json")

    static let appleAppToolPrefixes = [
        "calendar_", "reminders_", "notes_", "contacts_", "maps_", "music_", "mail_", "messages_", "shortcuts_",
    ]
    /// Starter teammates whose templates enable Apple apps.
    static let appleAppTeammates: Set<String> = ["planner", "courier", "keeper"]

    struct RawCase {
        let suite: String
        let id: String
        let json: [String: Any]
    }

    static func allCases() throws -> [RawCase] {
        let fm = FileManager.default
        var out: [RawCase] = []
        for suite in try fm.contentsOfDirectory(atPath: suitesRoot.path).sorted() {
            let dir = suitesRoot.appendingPathComponent(suite, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            for file in try fm.contentsOfDirectory(atPath: dir.path) where file.hasSuffix(".json") {
                let data = try Data(contentsOf: dir.appendingPathComponent(file))
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                    let id = json["id"] as? String
                else { continue }
                out.append(RawCase(suite: suite, id: id, json: json))
            }
        }
        return out
    }

    /// The tag a case needs from its fixtures and expectations alone.
    static func requiredTag(_ c: RawCase) -> String? {
        let fixtures = c.json["fixtures"] as? [String: Any] ?? [:]
        let expect = c.json["expect"] as? [String: Any] ?? [:]
        let tools = fixtures["enableTools"] as? [String] ?? []
        let lane = (expect["subagent"] as? [String: Any])?["lane"] as? String
        let routes = ((expect["defaultAgent"] as? [String: Any])?["argsMustContain"] as? [[String: Any]] ?? [])
            .filter { $0["tool"] as? String == "run_workflow" }
            .compactMap { ($0["args"] as? [String: Any])?["workflow"] as? String }
        if ["computer_use", "computer_use_loop", "computer_use_grounding"].contains(c.json["domain"] as? String ?? "") {
            return "computer-use"
        }
        if lane == "browser_use_webkit" || tools.contains(where: { $0.hasPrefix("browser_") }) || routes.contains("Browser") {
            return "webkit"
        }
        if lane == "computer_use" || tools.contains(where: { $0.hasPrefix("computer_") }) || routes.contains("Computer") {
            return "computer-use"
        }
        let teammates = Set(fixtures["seedTeammates"] as? [String] ?? [])
        if tools.contains(where: { tool in appleAppToolPrefixes.contains { tool.hasPrefix($0) } })
            || !teammates.isDisjoint(with: appleAppTeammates)
        {
            return "apple-apps"
        }
        return nil
    }

    @Test func theListLoadsAndDescribesEveryTag() throws {
        let list = try EvalStrictIsolationExclusions.load(from: Self.listURL)
        #expect(list.undescribedTags.isEmpty)
        #expect(Set(list.tags.keys) == ["webkit", "computer-use", "apple-apps"])
    }

    @Test func everyListedSuiteAndCaseExists() throws {
        let list = try EvalStrictIsolationExclusions.load(from: Self.listURL)
        let cases = try Self.allCases()
        let suiteNames = Set(cases.map(\.suite))
        let ids = Set(cases.map(\.id))
        #expect(Set(list.suites.keys).subtracting(suiteNames).isEmpty)
        #expect(Set(list.cases.keys).subtracting(ids).isEmpty)
    }

    @Test func everyCaseThatReachesAnExcludedSurfaceIsTagged() throws {
        let list = try EvalStrictIsolationExclusions.load(from: Self.listURL)
        var untagged: [String] = []
        for c in try Self.allCases() {
            guard let needed = Self.requiredTag(c) else { continue }
            let suiteDir = Self.suitesRoot.appendingPathComponent(c.suite, isDirectory: true)
            if list.exclusion(caseID: c.id, suiteDirectory: suiteDir)?.tag != needed {
                untagged.append("\(c.suite)/\(c.id) needs [\(needed)]")
            }
        }
        #expect(untagged.isEmpty, "\(untagged.joined(separator: "\n"))")
    }

    @Test func caseEntriesWinOverSuiteEntriesAndOthersRun() {
        let list = EvalStrictIsolationExclusions(
            tags: ["webkit": "w", "apple-apps": "a"],
            suites: ["S": "webkit"],
            cases: ["s.one": "apple-apps"])
        let dir = URL(fileURLWithPath: "/x/S", isDirectory: true)
        #expect(list.exclusion(caseID: "s.one", suiteDirectory: dir) == .init(tag: "apple-apps", reason: "a"))
        #expect(list.exclusion(caseID: "s.two", suiteDirectory: dir) == .init(tag: "webkit", reason: "w"))
        #expect(list.exclusion(caseID: "t.one", suiteDirectory: URL(fileURLWithPath: "/x/T")) == nil)
    }

    @Test func aStrictRunWithoutTheListIsRefused() {
        #expect(EvalStrictIsolationExclusions.loadFailure(environment: [:]) != nil)
        #expect(
            EvalStrictIsolationExclusions.loadFailure(
                environment: [EvalStrictIsolationExclusions.environmentKey: "/nonexistent/list.json"]) != nil)
        #expect(
            EvalStrictIsolationExclusions.loadFailure(
                environment: [EvalStrictIsolationExclusions.environmentKey: Self.listURL.path]) == nil)
    }
}
