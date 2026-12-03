//
//  HomeAddWidgetTests.swift
//  osaurusTests
//
//  Home ▸ Add widget and the edit board: each widget's kind, search and
//  sort over sixty workflows, what each source lists, the lines on the
//  cards and tiles, and the default card for a workflow with no widget.
//

import Foundation
import Testing

@testable import OsaurusCore

private let us = AutomationSentence.Style(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

private func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
}

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private func widget(_ components: String, title: String? = nil) -> WorkflowWidget {
    let titleField = title.map { #""title":"\#($0)","# } ?? ""
    return try! WorkflowWidget.decode(
        json(
            #"{"version":1,"catalog":"osaurus.widget/1",\#(titleField)"sizes":["small","wide"],"roots":{"small":"root","wide":"root"},"components":\#(components)}"#
        ))
}

private func installed(_ name: String, widget: WorkflowWidget? = nil) -> InstalledWorkflow {
    InstalledWorkflow(
        template: Template(id: UUID(), name: name, payload: .workflow(WorkflowDefinition(widget: widget))),
        bindings: InstallBindings())
}

private func daily(_ workflow: InstalledWorkflow, enabled: Bool = true) -> WorkflowsSidebarModel.AutomationFacts {
    WorkflowsSidebarModel.AutomationFacts(
        event: OsaurusEvent(
            name: "Test", isEnabled: enabled, source: .schedule(ScheduleSourceConfig(frequency: .daily(hour: 8, minute: 0))),
            action: .workflow(WorkflowEventAction(workflowID: workflow.id))))
}

@MainActor
struct HomeAddWidgetTests {
    // MARK: Kind

    @Test func theStartersNameTheirKind() throws {
        func kind(_ name: String) throws -> WidgetKind? {
            try #require(TeamSeeder.loadBundled(name)).workflow?.widget?.kind
        }
        #expect(try kind("default-workflow-morning-brief") == .list)
        #expect(try kind("default-workflow-mail-triage") == .list)
        #expect(try kind("default-workflow-meeting-prep") == .text)
        #expect(try kind("default-workflow-new-download") == .table)
    }

    @Test func aWorkflowWithoutADrawableWidgetIsBasic() {
        let plain = installed("Plain")
        var future = widget(#"[{"id":"root","component":"Divider"}]"#)
        future.version = 2
        let later = installed("Later", widget: future)
        let items = HomeAddWidgetModel.items(workflows: [plain, later], onBoard: [], style: us)
        #expect(items.map(\.kind) == [.basic, .basic])
        #expect(items.allSatisfy { !$0.hasDesignedWidget })
    }

    @Test func aStatIsANumberAndTextIsText() {
        #expect(widget(#"[{"id":"root","component":"Stat","value":3}]"#).kind == .number)
        #expect(widget(#"[{"id":"root","component":"Markdown","text":"Hi"}]"#).kind == .text)
        #expect(
            widget(#"[{"id":"root","component":"Column","children":["s","l"]},{"id":"s","component":"Stat","value":1},{"id":"l","component":"List","children":{"path":"/output/x","componentId":"i"}},{"id":"i","component":"ListItem","title":"a"}]"#)
                .kind == .list, "a list under a number reads as a list")
    }

    // MARK: Sixty workflows

    /// Sixty workflows, a few with widgets and automations, run at
    /// different times.
    private static func sixty(now: Date) -> (items: [HomeAddWidgetItem], workflows: [InstalledWorkflow]) {
        var workflows = (1...56).map { installed(String(format: "Workflow %02d", $0)) }
        workflows.append(installed("Competitor prices"))
        workflows.append(installed("Unpaid invoices", widget: widget(#"[{"id":"root","component":"Stat","value":3}]"#)))
        workflows.append(
            installed("Mail Triage", widget: widget(#"[{"id":"root","component":"Markdown","text":"x"}]"#, title: "Inbox")))
        workflows.append(installed("Résumé review"))
        var lastRun: [UUID: Date] = [:]
        for (index, workflow) in workflows.enumerated() where index % 3 == 0 {
            lastRun[workflow.id] = now.addingTimeInterval(-Double(index) * 3600)
        }
        let automated = workflows.filter { $0.name == "Workflow 10" || $0.name == "Competitor prices" }
        let automations = Dictionary(uniqueKeysWithValues: automated.map { ($0.id, [daily($0)]) })
        let onBoard: Set<UUID> = [workflows[0].id, workflows[57].id]
        let items = HomeAddWidgetModel.items(
            workflows: workflows, onBoard: onBoard, lastRunAt: lastRun, automations: automations, now: now, style: us)
        return (items, workflows)
    }

    @Test func aFewLettersFindOneOfSixty() {
        let (items, _) = Self.sixty(now: Date())
        #expect(items.count == 60)
        let found = HomeAddWidgetModel.shown(items, source: .all, query: "comp", sort: .recentlyRun)
        #expect(found.map(\.name) == ["Competitor prices"])
        #expect(HomeAddWidgetModel.shown(items, source: .all, query: "resume", sort: .name).map(\.name) == ["Résumé review"])
        #expect(
            HomeAddWidgetModel.shown(items, source: .all, query: "inbox", sort: .name).map(\.name) == ["Mail Triage"],
            "the widget's own title is searched too")
        #expect(HomeAddWidgetModel.shown(items, source: .all, query: "work 07", sort: .name).map(\.name) == ["Workflow 07"])
        #expect(HomeAddWidgetModel.shown(items, source: .all, query: "nothing like it", sort: .name).isEmpty)
    }

    @Test func sortsByRecentRunNameOrRunningOnItsOwn() {
        let now = Date()
        let (items, _) = Self.sixty(now: now)
        let recent = HomeAddWidgetModel.shown(items, source: .all, query: "", sort: .recentlyRun)
        #expect(recent.first?.name == "Workflow 01")
        let ran = recent.prefix { $0.lastRunAt != nil }
        #expect(ran.count == 20)
        #expect(zip(ran, ran.dropFirst()).allSatisfy { $0.lastRunAt! >= $1.lastRunAt! })
        let never = recent.dropFirst(ran.count).map(\.title)
        #expect(never == never.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "never run goes last, by name")

        let byName = HomeAddWidgetModel.shown(items, source: .all, query: "", sort: .name).map(\.title)
        #expect(byName.first == "Competitor prices")
        #expect(byName == byName.sorted { $0.localizedStandardCompare($1) == .orderedAscending })

        let alone = HomeAddWidgetModel.shown(items, source: .all, query: "", sort: .runsOnItsOwn)
        #expect(alone.prefix(2).map(\.name) == ["Workflow 10", "Competitor prices"], "ran more recently first")
        #expect(alone.dropFirst(2).allSatisfy { !$0.runsOnItsOwn })
    }

    @Test func sourcesListAndCount() {
        let (items, workflows) = Self.sixty(now: Date())
        let counts = HomeAddWidgetModel.counts(items, query: "")
        #expect(counts[.all] == 60)
        #expect(counts[.onBoard] == 2)
        #expect(counts[.suggested] == 1, "Unpaid invoices is on the board; Mail Triage is not")
        #expect(HomeAddWidgetModel.listed(items, in: .suggested).map(\.id) == [workflows[58].id])
        #expect(HomeAddWidgetModel.counts(items, query: "workflow")[.all] == 56)
        #expect(HomeAddWidgetModel.initialSource(items) == .suggested)
        #expect(HomeAddWidgetModel.initialSource(items.filter { !$0.hasDesignedWidget }) == .all)
    }

    @Test func cardLines() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let workflow = installed("Brief")
        #expect(
            plain(HomeAddWidgetModel.line(needsSetup: false, lastRunAt: now.addingTimeInterval(-60), automation: nil, now: now, style: us))
                .hasPrefix("Ran today, "))
        #expect(HomeAddWidgetModel.line(needsSetup: false, lastRunAt: nil, automation: nil, style: us) == "Run by hand")
        #expect(
            plain(HomeAddWidgetModel.line(needsSetup: false, lastRunAt: nil, automation: daily(workflow).event, style: us))
                == "Daily at 8:00 AM")
        #expect(HomeAddWidgetModel.line(needsSetup: true, lastRunAt: now, automation: nil, style: us) == "Needs setup")
    }

    @Test func editTileLines() {
        let workflow = installed("Brief")
        #expect(
            plain(HomeBoardEditWords.line(agentName: "Planner", automation: daily(workflow).event, style: us))
                == "From Planner. Daily at 8:00 AM.")
        #expect(HomeBoardEditWords.line(agentName: nil, automation: nil, style: us) == "Run by hand")
        #expect(HomeBoardEditWords.line(agentName: "Scout", automation: nil, style: us) == "From Scout. Run by hand.")
        var wideOnly = widget(#"[{"id":"root","component":"Divider"}]"#)
        wideOnly.sizes = [.wide]
        #expect(HomeBoardEditWords.sizes(wideOnly) == [.wide])
        #expect(HomeBoardEditWords.sizes(nil) == [.small, .wide], "the default card takes either size")
    }

    // MARK: Default card

    @Test func textShowsItsFirstLines() {
        #expect(WidgetDefaultShape.make(.string("  Line one\nLine two "), schema: .null) == .text("Line one\nLine two"))
        let schema = json(#"{"type":"object","properties":{"digest":{"type":"string"}},"required":["digest"]}"#)
        let long = String(repeating: "word ", count: 30)
        #expect(
            WidgetDefaultShape.make(json(#"{"digest":"\#(long)"}"#), schema: schema)
                == .text(long.trimmingCharacters(in: .whitespaces)))
    }

    @Test func anObjectShowsItsNumbersAndShortStrings() {
        let schema = json(
            #"{"type":"object","properties":{"unread":{"type":"integer","title":"Unread"},"status":{"type":"string"},"done":{"type":"boolean"},"a":{"type":"array"},"b":{"type":"array"}},"required":["unread"]}"#
        )
        let output = json(#"{"unread":14,"status":"All clear","done":true,"a":[1],"b":[2]}"#)
        #expect(
            WidgetDefaultShape.make(output, schema: schema)
                == .pairs([.init(label: "Unread", value: "14"), .init(label: "Status", value: "All clear")]))
    }

    @Test func aListShowsItsCountAndFirstThree() {
        let output = json(
            #"[{"subject":"Contract","from":"Legal"},{"name":"Lease.pdf"},{"id":"x","note":"First\nSecond"},{"title":"Fourth"}]"#)
        #expect(
            WidgetDefaultShape.make(output, schema: .null)
                == .list(count: 4, label: nil, items: ["Contract", "Lease.pdf", "x"]))
        let schema = json(#"{"type":"object","properties":{"files":{"type":"array","title":"New files"},"note":{"type":"string"}}}"#)
        #expect(
            WidgetDefaultShape.make(json(#"{"files":["a.pdf","b.png"],"note":"Two files"}"#), schema: schema)
                == .list(count: 2, label: "New files", items: ["a.pdf", "b.png"]),
            "an object whose main value is a list")
    }

    @Test func anythingElseOpensTheResult() {
        #expect(WidgetDefaultShape.make(nil, schema: .null) == .openResult)
        #expect(WidgetDefaultShape.make(.number(3), schema: .null) == .openResult)
        #expect(WidgetDefaultShape.make(.string("  "), schema: .null) == .openResult)
        #expect(WidgetDefaultShape.make(json(#"{"a":[1],"b":[2],"ok":false}"#), schema: .null) == .openResult)
    }
}
