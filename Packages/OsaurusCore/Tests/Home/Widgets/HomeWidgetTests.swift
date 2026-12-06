//
//  HomeWidgetTests.swift
//  osaurusTests
//
//  A widget on Home: its state from the workflow's runs, which runs it
//  may show, the frame's words, what its actions reach, the run fields
//  form, inline Markdown, chart points and axes, and whether a saved
//  result still fits.
//

import Foundation
import Testing

@testable import OsaurusCore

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
        _ status: WorkflowRunStatus, hoursAgo: Double, kind: WorkflowCaller.Kind = .user, input: JSONValue = .object([:]),
        output: JSONValue? = nil
    ) -> WorkflowRun {
        let started = now.addingTimeInterval(-hoursAgo * 3600)
        var run = WorkflowRun(
            workflowID: workflowID, workflowName: "Mail Triage", templateID: UUID(), templateVersion: 1,
            caller: WorkflowCaller(kind: kind), input: input, nodeIDs: ["a", "b", "c", "d"], startedAt: started)
        run.status = status
        run.output = output
        if status.isTerminal { run.finishedAt = started.addingTimeInterval(30) }
        return run
    }

    private func make(_ runs: [WorkflowRun], going: WorkflowLiveRuns.Summary? = nil, needsSetup: Bool = false)
        -> HomeWidgetState
    {
        HomeWidgetState.make(needsSetup: needsSetup, going: going, runs: runs)
    }

    // MARK: State

    @Test func needsSetupComesFirst() {
        #expect(make([run(.completed, hoursAgo: 1)], needsSetup: true) == .needsSetup)
    }

    @Test func noRunIsNotRunYet() {
        #expect(make([]) == .notRunYet)
        #expect(make([run(.cancelled, hoursAgo: 1)]) == .notRunYet)
    }

    @Test func latestGoodIsUpToDate() {
        let good = run(.completed, hoursAgo: 1)
        #expect(make([good, run(.failed, hoursAgo: 5)]) == .upToDate(good))
    }

    @Test func failureNewerThanGoodKeepsTheResult() {
        let failed = run(.failed, hoursAgo: 1)
        let good = run(.completed, hoursAgo: 24)
        let state = make([failed, good])
        #expect(state == .failed(failed, lastGood: good))
        #expect(state.shown == good)
    }

    @Test func cancelledDoesNotHideTheResult() {
        let good = run(.completed, hoursAgo: 3)
        #expect(make([run(.cancelled, hoursAgo: 1), good]) == .upToDate(good))
    }

    @Test func runningKeepsThePreviousResult() {
        var going = run(.running, hoursAgo: 0)
        going.nodes[0].status = .done
        let good = run(.completed, hoursAgo: 2)
        let summary = WorkflowLiveRuns.Summary(going)
        let state = make([good], going: summary)
        #expect(state == .running(summary, shown: good))
        #expect(state.isRunning)
        #expect(HomeWidgetWords.footer(state, now: now, style: utc) == nil, "the step shows above the result")
        #expect(HomeWidgetWords.progress(summary, stepName: "Read the inbox") == "Read the inbox, step 2 of 4")
        #expect(HomeWidgetWords.progress(summary, stepName: nil) == "Running, step 2 of 4")
    }

    // MARK: Which run

    @Test func testsAndStepsOfOtherWorkflowsAreNotShown() {
        #expect(HomeWidgetModel.shows(run(.completed, hoursAgo: 1), scope: [:]))
        #expect(!HomeWidgetModel.shows(run(.completed, hoursAgo: 1, kind: .test), scope: [:]))
        #expect(!HomeWidgetModel.shows(run(.completed, hoursAgo: 1, kind: .workflow), scope: [:]))
        #expect(make([run(.completed, hoursAgo: 1, kind: .test)]) == .notRunYet)
    }

    @Test func aWidgetWithRunInputShowsOnlyThoseRuns() {
        let aapl = run(.completed, hoursAgo: 1, input: widgetJSON(#"{"symbol":"AAPL","days":5}"#))
        let msft = run(.completed, hoursAgo: 2, input: widgetJSON(#"{"symbol":"MSFT"}"#))
        let wanted = widgetJSON(#"{"symbol":"AAPL"}"#).objectValue ?? [:]
        #expect(HomeWidgetModel.shows(aapl, scope: wanted), "extra inputs are fine")
        #expect(!HomeWidgetModel.shows(msft, scope: wanted))
        #expect(HomeWidgetModel.shows(msft, scope: [:]))
        #expect(HomeWidgetModel.shows(msft, scope: [:]))

        let model = HomeWidgetModel()
        model.merge([aapl, msft], into: workflowID)
        #expect(model.runs(for: workflowID, scope: wanted).map(\.id) == [aapl.id])
        #expect(model.runs(for: workflowID, scope: [:]).count == 2)
    }

    @Test func runsATeammateAskedForThroughASharedAgentAreNotShown() {
        var shared = run(.completed, hoursAgo: 1)
        shared.caller.onBehalfOf = Participant(kind: .teammate, handle: "rex-42", wallet: "0xabc")
        #expect(!HomeWidgetModel.shows(shared, scope: [:]))
    }

    @Test func twoCopiesWithDifferentInputsShowTheirOwnRunsAndRunning() {
        let nvda = run(.completed, hoursAgo: 1, input: .object(["symbol": .string("NVDA")]))
        let tsla = run(.completed, hoursAgo: 2, input: .object(["symbol": .string("TSLA")]))
        let model = HomeWidgetModel()
        model.merge([nvda, tsla], into: workflowID)
        #expect(model.runs(for: workflowID, scope: ["symbol": .string("NVDA")]).map(\.id) == [nvda.id])
        #expect(model.runs(for: workflowID, scope: ["symbol": .string("TSLA")]).map(\.id) == [tsla.id])

        var going = run(.running, hoursAgo: 0, input: .object(["symbol": .string("TSLA")]))
        going.caller.widgetInstanceID = UUID()
        let summary = WorkflowLiveRuns.Summary(going)
        #expect(summary.input == going.input)
        #expect(HomeWidgetModel.matches(caller: summary.caller, input: summary.input, scope: ["symbol": .string("TSLA")]))
        #expect(
            !HomeWidgetModel.matches(caller: summary.caller, input: summary.input, scope: ["symbol": .string("NVDA")]),
            "the NVDA copy does not show TSLA's run as going")
    }

    @Test func aQuietWidgetKeepsItsOwnRunsBesideBusyOnes() {
        let quiet = UUID()
        var old = run(.completed, hoursAgo: 500)
        old.caller.widgetInstanceID = quiet
        let busy = (0..<HomeWidgetModel.runLimit).map { run(.completed, hoursAgo: Double($0) + 1) }
        let newestFirst = busy + [old]
        #expect(HomeWidgetModel.kept(newestFirst, widgets: []).count == HomeWidgetModel.runLimit)
        #expect(HomeWidgetModel.kept(newestFirst, widgets: [quiet]).last?.id == old.id)

        let own = (0..<(HomeWidgetModel.runLimit + 3)).map { index -> WorkflowRun in
            var r = run(.completed, hoursAgo: Double(index) + 1)
            r.caller.widgetInstanceID = quiet
            return r
        }
        #expect(HomeWidgetModel.kept(own, widgets: [quiet]).count == HomeWidgetModel.runLimit, "each widget keeps its newest")
    }

    @Test func subRunsAreNotTheWidgetsRuns() {
        var caller = WorkflowCaller(kind: .user)
        caller.widgetInstanceID = UUID()
        #expect(caller.nested(parentRunID: UUID(), parentWorkflowID: UUID()).widgetInstanceID == nil)
        let decoded = try? JSONDecoder().decode(WorkflowCaller.self, from: JSONEncoder().encode(caller))
        #expect(decoded?.widgetInstanceID == caller.widgetInstanceID)
    }

    @Test func earlierRunsEndAtTheShownOneOldestFirst() {
        let model = HomeWidgetModel()
        let runs = (0..<5).map { run(.completed, hoursAgo: Double($0 + 1), output: .object(["n": .number(Double($0))])) }
        model.merge(runs + [run(.failed, hoursAgo: 0.5), run(.completed, hoursAgo: 0.2, kind: .test)], into: workflowID)
        let earlier = model.earlierRuns(for: workflowID, scope: [:], count: 3, upTo: runs[1])
        #expect(earlier.map(\.id) == [runs[3].id, runs[2].id, runs[1].id])
        #expect(model.earlierRuns(for: workflowID, scope: [:], count: 0, upTo: nil).isEmpty)
    }

    @Test func runRowsAreOldestFirst() {
        let a = run(.completed, hoursAgo: 2, output: .number(1))
        let b = run(.completed, hoursAgo: 1, output: .number(2))
        let rows = WidgetRunRows.make([b, a])
        #expect(rows.map { $0.objectValue?["output"] } == [.number(1), .number(2)])
        #expect(rows.first?.objectValue?["ran_at"]?.stringValue?.hasPrefix("2026-12-02T10:00") == true)
    }

    // MARK: Words

    @Test func footerWords() {
        let good = run(.completed, hoursAgo: 4)
        #expect(
            HomeWidgetWords.footer(.upToDate(good), now: now, style: utc)
                == HomeWidgetWords.updated(good.finishedAt!, now: now, style: utc))
        #expect(HomeWidgetWords.updated(now.addingTimeInterval(-4 * 3600), now: now, style: utc) == "Updated 4 hours ago")
        #expect(HomeWidgetWords.footer(.notRunYet, now: now, style: utc) == "Not run yet")
        #expect(HomeWidgetWords.footer(.needsSetup, now: now, style: utc) == nil)
        #expect(HomeWidgetWords.footer(.failed(run(.failed, hoursAgo: 1), lastGood: nil), now: now, style: utc) == nil)
        #expect(HomeWidgetWords.updated(now.addingTimeInterval(-20), now: now, style: utc) == "Updated just now")
        let exact = HomeWidgetWords.exactly(now.addingTimeInterval(-4 * 3600), now: now, style: utc)
        #expect(exact.replacingOccurrences(of: "\u{202F}", with: " ") == "today, 8:00 AM")
        let ran = HomeWidgetWords.ran(now.addingTimeInterval(-86400), now: now, style: utc)
        #expect(ran.hasPrefix("Ran yesterday, "))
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

    // MARK: Actions

    @Test func actionsResolveAgainstTheRow() {
        let resolver = WidgetResolver(
            data: widgetJSON(#"{"link":"https://example.com/a"}"#), item: widgetJSON(#"{"from":"Ada","subject":"Hi"}"#),
            style: utc)
        let ask = WidgetAction.resolve(
            widgetJSON(#"{"ask":{"agent":"Courier","message":{"@call":"formatString","value":"Reply to ${from} about ${subject}"}}}"#),
            resolver: resolver)
        #expect(ask == .ask(agent: "Courier", message: "Reply to Ada about Hi"))
        let open = WidgetAction.resolve(widgetJSON(#"{"open":{"@path":"/link"}}"#), resolver: resolver)
        #expect(open == .openURL(URL(string: "https://example.com/a")!))
        let run = WidgetAction.resolve(
            widgetJSON(#"{"run":{"input":{"who":{"@path":"from"},"none":{"@path":"missing"}}}}"#), resolver: resolver)
        #expect(run == .run(input: ["who": .string("Ada")], fields: []))
    }

    @Test func openReachesOnlyHttpsPagesAndFiles() {
        #expect(WidgetAction.open("https://osaurus.ai/x") == .openURL(URL(string: "https://osaurus.ai/x")!))
        #expect(WidgetAction.open("osaurus://workflows") == .openRoute(URL(string: "osaurus://workflows")!))
        #expect(WidgetAction.open("osaurus://install/abc") == nil)
        #expect(WidgetAction.open("osaurus://signin") == nil)
        #expect(WidgetAction.open("http://example.com") == nil)
        #expect(WidgetAction.open("file:///etc/passwd") == nil)
        #expect(WidgetAction.open("Lease.pdf") == .openFile("Lease.pdf"))
        #expect(WidgetAction.open("  ") == nil)
        #expect(WidgetAction.httpsURL("https://") == nil)
    }

    @Test func unknownActionIsNothing() {
        let resolver = WidgetResolver(data: .object([:]), style: utc)
        #expect(WidgetAction.resolve(widgetJSON(#"{"type":"open_url","url":"https://x.test"}"#), resolver: resolver) == nil)
        #expect(WidgetAction.resolve(widgetJSON(#"{"delete":{}}"#), resolver: resolver) == nil)
        #expect(WidgetAction.resolve(widgetJSON(#"{"ask":{"message":"hi"}}"#), resolver: resolver) == nil)
    }

    @Test func runFieldsComeFromTheInputSchema() throws {
        let def = try WidgetFixtures.definition("capture-research-brief")
        let action = WidgetAction.resolve(
            widgetJSON(#"{"run":{"input":{"source":"widget"},"fields":["topic","depth",{"name":"notes","placeholder":"Anything else"}]}}"#),
            resolver: WidgetResolver(output: nil), inputSchema: def.inputSchema)
        guard case .run(let input, let fields)? = action else {
            Issue.record("not a run: \(String(describing: action))")
            return
        }
        #expect(input == ["source": .string("widget")])
        #expect(fields.map(\.name) == ["topic", "depth", "notes"])
        #expect(fields[0].label == "Topic" && fields[0].kind == .text && fields[0].placeholder == "What to research")
        #expect(fields[1].kind == .choice && fields[1].options.map(\.label) == ["quick", "thorough"])
        #expect(fields[1].startingValue == .string("quick"))
        #expect(fields[2].label == "Notes" && fields[2].placeholder == "Anything else")
        #expect(WidgetAction.declaresFields(widgetJSON(#"{"run":{"fields":["topic"]}}"#)))
        #expect(!WidgetAction.declaresFields(widgetJSON(#"{"run":{}}"#)))
    }

    @Test func theFormGivesTheRunWhatItShows() {
        let text = WidgetRunField.make(.string("topic"), inputSchema: nil)!
        let choice = WidgetRunField.make(widgetJSON(#"{"name":"depth","options":["quick","thorough"]}"#), inputSchema: nil)!
        let toggle = WidgetRunField.make(widgetJSON(#"{"name":"urgent","kind":"toggle"}"#), inputSchema: nil)!
        let fields = [text, choice, toggle]
        #expect(
            WidgetForm.input(fields: fields, typed: [:], base: ["source": .string("widget")])
                == ["source": .string("widget"), "depth": .string("quick"), "urgent": .bool(false)])
        #expect(
            WidgetForm.input(fields: fields, typed: ["topic": .string("  "), "depth": .string("deep"), "urgent": .bool(true)])
                == ["depth": .string("quick"), "urgent": .bool(true)], "empty text is left out; a choice is one of its options")
        #expect(WidgetForm.input(fields: fields, typed: ["topic": .string("Solar")])["topic"] == .string("Solar"))
        #expect(WidgetRunField.make(widgetJSON(#"{"name":"x","kind":"choice"}"#), inputSchema: nil) == nil)
    }

    @Test func hintsSayWhatAControlDoes() {
        #expect(WidgetAction.openFile("/tmp/a/Lease.pdf").accessibilityHint == "Opens Lease.pdf")
        #expect(WidgetAction.openURL(URL(string: "https://osaurus.ai")!).accessibilityHint == "Opens osaurus.ai in your browser")
        #expect(WidgetAction.ask(agent: "Courier", message: "").accessibilityHint == "Starts a message to Courier")
        #expect(WidgetAction.run(input: [:], fields: []).accessibilityHint == "Runs the workflow")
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

    // MARK: Fit

    @Test func aResultFromBeforeTheOutputChangedDoesNotFit() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        #expect(WidgetFit.draws(widget, output: widgetJSON(#"{"unread": 3}"#)))
        #expect(!WidgetFit.draws(widget, output: widgetJSON(#"{"triage": "Needs a reply: ..."}"#)))
        #expect(!WidgetFit.draws(widget, output: nil))
        let button = try WorkflowWidget.decode(
            widgetJSON(
                #"{"id":"go","title":"Go","catalog":"osaurus.home/1","components":[{"id":"root","component":"Button","label":"Run","action":{"run":{}}}]}"#
            ))
        #expect(WidgetFit.draws(button, output: nil), "a widget that reads nothing always draws")
    }

    @Test func absolutePathsLeaveOutRows() throws {
        let paths = WidgetValidator.absolutePaths(try WidgetFixtures.widget("list-mail-triage"))
        #expect(Set(paths) == ["/unread", "/needs_reply_count", "/needs_reply"])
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

    @Test func onlyHttpsMarkdownLinksStayLinks() {
        let text = WidgetMarkdown.inline("See [the doc](https://example.com) and **bold**")
        #expect(String(text.characters) == "See the doc and bold")
        #expect(text.runs.compactMap(\.link) == [URL(string: "https://example.com")!])
        let other = WidgetMarkdown.inline("[a](http://example.com) [b](file:///etc/passwd) [c](osaurus://install/x)")
        #expect(String(other.characters) == "a b c")
        #expect(other.runs.allSatisfy { $0.link == nil })
    }

    // MARK: Charts

    @Test func chartPointsSkipValuesThatAreNotNumbers() {
        let resolver = WidgetResolver(data: .object([:]), style: utc)
        let rows = widgetJSON(#"[{"day":"Mon","n":3,"m":1},{"day":"Tue","n":"x","m":2},{"day":"Wed","n":5}]"#).arrayValue!
        let points = WidgetChartView.points(
            rows: rows, x: "day", series: [("n", "Commits"), ("m", "Reviews")], resolver: resolver)
        #expect(points.map(\.x) == ["Mon", "Mon", "Tue", "Wed"])
        #expect(points.map(\.y) == [3, 1, 2, 5])
        #expect(points.map(\.series) == ["Commits", "Reviews", "Reviews", "Commits"])
        #expect(points.allSatisfy { $0.date == nil })
    }

    @Test func chartOverRunsReadsEachRunsOutput() {
        let rows = WidgetRunRows.make([
            run(.completed, hoursAgo: 2, output: widgetJSON(#"{"price":10}"#)),
            run(.completed, hoursAgo: 1, output: widgetJSON(#"{"price":12}"#)),
        ])
        let points = WidgetChartView.points(
            rows: rows, x: "ran_at", series: [("output/price", "Price")], resolver: WidgetResolver(output: nil))
        #expect(points.map(\.y) == [10, 12])
        #expect(points.allSatisfy { $0.date != nil }, "run times make a time axis")
    }

    @Test func axisDatesDomainAndLabels() {
        #expect(WidgetChartAxis.dates(["2026-11-30", "2026-12-01"])?.count == 2)
        #expect(WidgetChartAxis.dates(["Mon", "2026-12-01"]) == nil)
        #expect(WidgetChartAxis.dates([]) == nil)
        #expect(WidgetChartAxis.yDomain([226, 231], zeroBased: false) == 225.5...231.5)
        #expect(WidgetChartAxis.yDomain([3, 5], zeroBased: true) == 0...5)
        #expect(WidgetChartAxis.yDomain([-2, 5], zeroBased: true) == -2...5)
        #expect(WidgetChartAxis.yDomain([], zeroBased: true) == nil)
        let flat = WidgetChartAxis.yDomain([100, 100], zeroBased: false)!
        #expect(flat.lowerBound < 100 && flat.upperBound > 100)
        let labels = (1...20).map { "d\($0)" }
        #expect(WidgetChartAxis.thinned(labels) == ["d1", "d7", "d14", "d20"])
        #expect(WidgetChartAxis.thinned(["a", "b"]) == ["a", "b"])
    }

    // MARK: Text preview

    @Test func textPreviewSaysWhatThePersonSees() throws {
        let widget = try WidgetFixtures.widget("stock-ticker")
        let lines = WidgetTextPreview.lines(widget, output: widget.sample)
        let price = WidgetResolver(output: widget.sample).formatCurrency(231.42, code: "USD")
        #expect(lines.contains("Stat: AAPL · \(price) · change 1.24%"), "\(lines)")
        #expect(lines.contains("Chart line: 5 points from `/history`; close 226.1–231.42"), "\(lines)")
        var broken = widget
        broken.components[1].properties["label"] = .string("/symbol")
        #expect(WidgetTextPreview.lines(broken, output: widget.sample).contains { $0.contains("/symbol") })
        #expect(WidgetTextPreview.lines(widget, output: nil).contains { $0.contains("(empty)") })
    }

    /// An agenda row is drawn with its time formatted and its detail under
    /// the title, and the preview says so: a raw timestamp and no detail read
    /// as a widget that needs rework.
    @Test func textPreviewShowsAnAgendaRowAsItIsDrawn() throws {
        let sample = try #require(
            JSONValue.parse(
                #"{"meetings": [{"title": "Design review", "start": "2026-01-15T09:30:00Z", "location": "Room 2B"}]}"#))
        let widget = try WidgetPreset.expand([
            "id": .string("agenda"), "title": .string("Today"), "preset": .string("agenda"),
            "items": .string("meetings"), "time": .string("start"), "row_title": .string("title"),
            "detail": .string("location"), "sample": sample,
        ])
        let lines = WidgetTextPreview.lines(widget, output: sample)
        let row = try #require(lines.first { $0.contains("Design review") }, "\(lines)")
        let shown = WidgetResolver(output: sample).reading(sample.objectValue!["meetings"]!.arrayValue![0])
            .timelineTime(.object(["@path": .string("start")]))
        #expect(!shown.contains("2026-01-15T"), "the time is formatted: \(shown)")
        #expect(row.contains(shown), "\(lines)")
        #expect(row.hasSuffix("Design review · Room 2B"), "\(lines)")
        #expect(!row.contains("2026-01-15T09:30"), "\(lines)")
    }

    /// A stat's preview carries its format, so a percent written as 12.5
    /// reads 1,250% there, as it will on Home.
    @Test func textPreviewShowsAStatInItsFormat() throws {
        let sample = try #require(JSONValue.parse(#"{"revenue": 1248.5, "change_percent": 12.5}"#))
        let widget = try WidgetPreset.expand([
            "id": .string("revenue"), "title": .string("Today"), "preset": .string("stat"),
            "stats": .array([
                .object(["value": .string("revenue"), "label": .string("Today"), "format": .string("currency"), "currency": .string("USD")]),
                .object(["value": .string("change_percent"), "label": .string("vs yesterday"), "format": .string("percent")]),
            ]),
            "sample": sample,
        ])
        let lines = WidgetTextPreview.lines(widget, output: sample)
        let resolver = WidgetResolver(output: sample)
        let money = resolver.formatCurrency(1248.5, code: "USD")
        let percent = resolver.formatNumber(12.5, style: "percent", digits: nil)
        #expect(lines.contains { $0.contains("Today · \(money)") }, "\(lines)")
        #expect(lines.contains { $0.contains("vs yesterday · \(percent)") }, "\(lines)")
        #expect(!lines.contains { $0.hasSuffix("· 12.5") }, "\(lines)")
    }

    /// A form's result can carry a caption, drawn above the value it names.
    @Test func captureShowsItsResultUnderALabel() throws {
        let sample = try #require(JSONValue.parse(#"{"month_total": 182.55}"#))
        let widget = try WidgetPreset.expand([
            "id": .string("log"), "title": .string("Log Expense"), "preset": .string("capture"),
            "fields": .array([.string("amount"), .string("note")]), "button": .string("Log"),
            "show": .string("month_total"), "label": .string("This month"), "sample": sample,
        ])
        let lines = WidgetTextPreview.lines(widget, output: sample)
        #expect(lines.first?.hasSuffix("This month") == true, "\(lines)")
        #expect(lines.contains { $0.contains("182.55") }, "\(lines)")
        #expect(throws: WidgetPreset.Failure.self) {
            try WidgetPreset.expand([
                "id": .string("go"), "title": .string("Go"), "preset": .string("quick_action"),
                "button": .string("Run"), "label": .string("Result"), "sample": sample,
            ])
        }
    }
}
