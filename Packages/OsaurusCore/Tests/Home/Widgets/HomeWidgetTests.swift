//
//  HomeWidgetTests.swift
//  osaurusTests
//
//  A widget on Home: its state from the workflow's runs, the frame's
//  words, what its actions may reach, inline Markdown, and chart points.
//

import Foundation
import Testing

@testable import OsaurusCore

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

@MainActor
struct HomeWidgetTests {
    private let utc = AutomationSentence.Style(
        locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)
    /// Wednesday, Dec 2 2026, 12:00 UTC.
    private let now: Date = {
        var components = DateComponents(year: 2026, month: 12, day: 2, hour: 12)
        components.timeZone = TimeZone(identifier: "UTC")
        return Calendar(identifier: .gregorian).date(from: components)!
    }()
    private let workflowID = UUID()

    private func run(
        _ status: WorkflowRunStatus, hoursAgo: Double, kind: WorkflowCaller.Kind = .user, output: JSONValue? = nil
    ) -> WorkflowRun {
        let started = now.addingTimeInterval(-hoursAgo * 3600)
        var run = WorkflowRun(
            workflowID: workflowID, workflowName: "Mail Triage", templateID: UUID(), templateVersion: 1,
            caller: WorkflowCaller(kind: kind), input: .object([:]), nodeIDs: ["a", "b", "c", "d"], startedAt: started)
        run.status = status
        run.output = output
        if status.isTerminal { run.finishedAt = started.addingTimeInterval(30) }
        return run
    }

    // MARK: State

    @Test func needsSetupComesFirst() {
        let state = HomeWidgetState.make(needsSetup: true, going: nil, runs: [run(.completed, hoursAgo: 1)])
        #expect(state == .needsSetup)
    }

    @Test func noRunIsNotRunYet() {
        #expect(HomeWidgetState.make(needsSetup: false, going: nil, runs: []) == .notRunYet)
        #expect(HomeWidgetState.make(needsSetup: false, going: nil, runs: [run(.cancelled, hoursAgo: 1)]) == .notRunYet)
    }

    @Test func testsAreLeftOut() {
        let state = HomeWidgetState.make(needsSetup: false, going: nil, runs: [run(.completed, hoursAgo: 1, kind: .test)])
        #expect(state == .notRunYet)
    }

    @Test func latestGoodIsUpToDate() {
        let good = run(.completed, hoursAgo: 1)
        let older = run(.failed, hoursAgo: 5)
        #expect(HomeWidgetState.make(needsSetup: false, going: nil, runs: [good, older]) == .upToDate(good))
    }

    @Test func failureNewerThanGoodShowsBoth() {
        let failed = run(.failed, hoursAgo: 1)
        let good = run(.completed, hoursAgo: 24)
        let state = HomeWidgetState.make(needsSetup: false, going: nil, runs: [failed, good])
        #expect(state == .failed(failed, lastGood: good))
        #expect(state.shown == good)
    }

    @Test func cancelledDoesNotHideTheResult() {
        let good = run(.completed, hoursAgo: 3)
        let state = HomeWidgetState.make(needsSetup: false, going: nil, runs: [run(.cancelled, hoursAgo: 1), good])
        #expect(state == .upToDate(good))
    }

    @Test func runningKeepsThePreviousResult() {
        var going = run(.running, hoursAgo: 0)
        going.nodes[0].status = .done
        let good = run(.completed, hoursAgo: 2)
        let summary = WorkflowLiveRuns.Summary(going)
        let state = HomeWidgetState.make(needsSetup: false, going: summary, runs: [good])
        #expect(state == .running(summary, shown: good))
        #expect(HomeWidgetWords.status(state, now: now, style: utc) == "Running, step 2 of 4")
    }

    // MARK: Words

    @Test func statusWords() {
        let good = run(.completed, hoursAgo: 4)
        let ran = HomeWidgetWords.status(.upToDate(good), now: now, style: utc).replacingOccurrences(of: "\u{202F}", with: " ")
        #expect(ran == "Ran today, 8:00 AM")
        #expect(HomeWidgetWords.status(.failed(run(.failed, hoursAgo: 1), lastGood: nil), now: now, style: utc) == "Failed today")
        #expect(HomeWidgetWords.status(.notRunYet, now: now, style: utc) == "Not run yet")
        #expect(HomeWidgetWords.status(.needsSetup, now: now, style: utc) == "Needs setup")
        let yesterday = HomeWidgetWords.ran(now.addingTimeInterval(-86400), now: now, style: utc)
        #expect(yesterday.hasPrefix("Ran yesterday, "))
    }

    @Test func sourceLine() {
        #expect(HomeWidgetWords.source(title: "Mail Triage", workflowName: "Mail Triage", agentName: "Courier") == "From Courier")
        #expect(HomeWidgetWords.source(title: "Inbox", workflowName: "Mail Triage", agentName: nil) == "From Mail Triage")
        #expect(HomeWidgetWords.source(title: "Mail Triage", workflowName: "Mail Triage", agentName: nil) == "Workflow")
    }

    @Test func agentNameIsTheMostUsed() throws {
        let def = try JSONDecoder().decode(
            WorkflowDefinition.self,
            from: Data(
                #"""
                {"input_schema":{"type":"object"},"output_schema":{"type":"object"},"edges":[],"output":{},
                 "nodes":[
                  {"id":"a","kind":"tool","tool":{"name":"x","agent":"A"}},
                  {"id":"b","kind":"tool","tool":{"name":"y","agent":"B"}},
                  {"id":"c","kind":"tool","tool":{"name":"z","agent":"B"}}]}
                """#.utf8))
        #expect(HomeWidgetWords.agentName(def, name: { $0 == "A" ? "Courier" : "Keeper" }) == "Keeper")
        #expect(HomeWidgetWords.agentName(def, name: { _ in nil }) == nil)
    }

    // MARK: History

    @Test func historySkipsTheShownRun() {
        let model = HomeWidgetModel()
        #expect(model.history(for: workflowID, count: 3, after: nil).isEmpty, "nothing tracked yet")
    }

    // MARK: Actions

    @Test func actionsResolveAgainstTheRow() {
        let resolver = WidgetResolver(
            data: json(#"{"output":{"link":"https://example.com/a"}}"#), item: json(#"{"from":"Ada","subject":"Hi"}"#),
            style: utc)
        let ask = WidgetAction.resolve(
            json(#"{"type":"ask_agent","agent":"Courier","message":{"@call":"text","args":{"value":"Reply to ${from} about ${subject}"}}}"#),
            resolver: resolver)
        #expect(ask == .askAgent(agent: "Courier", message: "Reply to Ada about Hi"))
        let open = WidgetAction.resolve(json(#"{"type":"open_url","url":{"@path":"/output/link"}}"#), resolver: resolver)
        #expect(open == .openURL(URL(string: "https://example.com/a")!))
        let run = WidgetAction.resolve(json(#"{"type":"run","inputs":{"who":{"@path":"from"},"none":{"@path":"missing"}}}"#), resolver: resolver)
        #expect(run == .run(inputs: ["who": .string("Ada")]))
    }

    @Test func onlyHttpsLinksOpen() {
        #expect(WidgetAction.httpsURL("http://example.com") == nil)
        #expect(WidgetAction.httpsURL("file:///etc/passwd") == nil)
        #expect(WidgetAction.httpsURL("javascript:alert(1)") == nil)
        #expect(WidgetAction.httpsURL("https://") == nil)
        #expect(WidgetAction.httpsURL(" https://osaurus.ai/x ")?.host == "osaurus.ai")
    }

    @Test func unknownActionIsNothing() {
        let resolver = WidgetResolver(data: .object([:]), style: utc)
        #expect(WidgetAction.resolve(json(#"{"type":"delete_everything"}"#), resolver: resolver) == nil)
        #expect(WidgetAction.resolve(json(#"{"type":"copy","text":{"@path":"/output/none"}}"#), resolver: resolver) == nil)
    }

    @Test func filesMustBeProducedOrInADeclaredFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("widget-access-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Declared", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = folder.appendingPathComponent("a.png")
        let produced = root.appendingPathComponent("made.png")
        let outside = root.appendingPathComponent("other.png")
        for url in [inside, produced, outside] { FileManager.default.createFile(atPath: url.path, contents: Data()) }
        let link = folder.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        var made = run(.completed, hoursAgo: 1)
        made.artifacts = [WorkflowArtifact(source: .output, filename: "made.png", path: produced.path)]
        #expect(WidgetFileAccess.isAllowed(inside, run: nil, folders: [folder.path]))
        #expect(WidgetFileAccess.isAllowed(produced, run: made, folders: []))
        #expect(!WidgetFileAccess.isAllowed(outside, run: made, folders: [folder.path]))
        #expect(!WidgetFileAccess.isAllowed(link, run: nil, folders: [folder.path]), "a link out of the folder")
        #expect(!WidgetFileAccess.isAllowed(folder.appendingPathComponent("../other.png"), run: nil, folders: [folder.path]))

        #expect(WidgetFileAccess.locate("a.png", run: nil, folders: [folder.path])?.lastPathComponent == "a.png")
        #expect(WidgetFileAccess.locate(inside.path, run: nil, folders: [folder.path]) != nil)
        #expect(WidgetFileAccess.locate("../other.png", run: nil, folders: [folder.path]) == nil)
        #expect(WidgetFileAccess.locate("missing.png", run: nil, folders: [folder.path]) == nil)
        #expect(WidgetFileAccess.locate(outside.path, run: nil, folders: [folder.path]) == nil)
    }

    @Test func openFileKeepsThePathAsGiven() {
        let resolver = WidgetResolver(data: .object(["output": .object(["path": .string("Lease.pdf")])]), style: utc)
        #expect(
            WidgetAction.resolve(json(#"{"type":"open_file","file":{"@path":"/output/path"}}"#), resolver: resolver)
                == .openFile("Lease.pdf"))
        #expect(WidgetAction.resolve(json(#"{"type":"open_file","file":"https://x.test/a"}"#), resolver: resolver) == nil)
    }

    @Test func aResultFromBeforeTheOutputChangedDoesNotFit() {
        let schema = json(#"{"type":"object","properties":{"unread":{"type":"integer"}},"required":["unread"]}"#)
        #expect(HomeWidgetModel.fits(json(#"{"unread": 3}"#), schema: schema))
        #expect(!HomeWidgetModel.fits(json(#"{"triage": "Needs a reply: ..."}"#), schema: schema))
        #expect(!HomeWidgetModel.fits(nil, schema: schema))
    }

    // MARK: Markdown

    @Test func markdownBlocks() {
        let blocks = WidgetMarkdown.blocks("Three models stand out.\n- Model A\n* Model B\n2. Model C\n\nAfter.")
        #expect(
            blocks == [
                .paragraph("Three models stand out."), .bullet("Model A"), .bullet("Model B"), .numbered("2.", "Model C"),
                .paragraph("After."),
            ])
    }

    @Test func markdownLinksAreText() {
        let text = WidgetMarkdown.inline("See [the doc](https://example.com) and **bold**")
        #expect(String(text.characters) == "See the doc and bold")
        #expect(text.runs.allSatisfy { $0.link == nil })
    }

    // MARK: Charts

    @Test func chartPointsSkipValuesThatAreNotNumbers() {
        let resolver = WidgetResolver(data: .object([:]), style: utc)
        let rows = json(#"[{"day":"Mon","n":3,"m":1},{"day":"Tue","n":"x","m":2},{"day":"Wed","n":5}]"#).arrayValue!
        let points = WidgetChartView.points(
            rows: rows, x: "day", series: [("n", "Commits"), ("m", "Reviews")], resolver: resolver)
        #expect(points.map(\.x) == ["Mon", "Mon", "Tue", "Wed"])
        #expect(points.map(\.y) == [3, 1, 2, 5])
        #expect(points.map(\.series) == ["Commits", "Reviews", "Reviews", "Commits"])
    }
}
