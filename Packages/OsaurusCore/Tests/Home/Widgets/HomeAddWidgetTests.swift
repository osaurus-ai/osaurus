//
//  HomeAddWidgetTests.swift
//  osaurusTests
//
//  Home ▸ Add widget: each widget's kind, one group per workflow with its
//  widgets (its Last result only when it has none), search over sixty
//  workflows, newest run first, where the gallery opens, the lines in it,
//  and the default card for a workflow with no widget.
//

import Foundation
import Testing

@testable import OsaurusCore

private let us = AutomationSentence.Style(locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

private func plain(_ text: String) -> String {
    text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
}

private func json(_ text: String) -> JSONValue { widgetJSON(text) }

private func widget(_ components: String, id: String = "main", title: String = "Main", summary: String? = nil)
    -> WorkflowWidget
{
    var widget = try! WorkflowWidget.decode(
        json(#"{"id":"\#(id)","title":"\#(title)","catalog":"osaurus.home/1","components":\#(components)}"#))
    widget.summary = summary
    return widget
}

private func installed(_ name: String, widgets: [WorkflowWidget] = []) -> InstalledWorkflow {
    InstalledWorkflow(
        template: Template(id: UUID(), name: name, payload: .workflow(WorkflowDefinition(widgets: widgets))),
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

    @Test func theDefaultsNameTheirKind() throws {
        func kind(_ name: String) throws -> WidgetKind? {
            try #require(TeamSeeder.loadBundled(name)).workflow?.widgets.first?.kind
        }
        #expect(try kind("default-workflow-morning-brief") == .agenda)
        #expect(try kind("default-workflow-mail-triage") == .list)
        #expect(try kind("default-workflow-meeting-prep") == .list)
        #expect(try kind("default-workflow-new-download") == .table)
        #expect(try kind("default-workflow-end-of-day") == .list)
        #expect(try kind("default-workflow-repo-digest") == .list)
        #expect(try kind("default-workflow-research-brief") == .capture)
    }

    @Test func kindsFollowTheMainComponent() {
        #expect(widget(#"[{"id":"root","component":"Stat","value":3}]"#).kind == .stat)
        #expect(widget(#"[{"id":"root","component":"Markdown","text":"Hi"}]"#).kind == .digest)
        #expect(widget(#"[{"id":"root","component":"Progress","value":3}]"#).kind == .progress)
        #expect(widget(#"[{"id":"root","component":"Button","label":"Go","action":{"run":{}}}]"#).kind == .quickAction)
        #expect(
            widget(#"[{"id":"root","component":"Button","label":"Go","action":{"run":{"fields":["topic"]}}}]"#).kind == .capture)
        #expect(
            widget(
                #"[{"id":"root","component":"Column","children":["s","l"]},{"id":"s","component":"Stat","value":1},{"id":"l","component":"List","children":{"path":"/x","componentId":"i"}},{"id":"i","component":"Item","title":"a"}]"#
            ).kind == .list, "a list under a number reads as a list")
    }

    // MARK: Groups

    @Test func aWorkflowListsItsWidgets_andItsLastResultOnlyWithoutOne() {
        let mail = installed(
            "Mail Triage",
            widgets: [
                widget(#"[{"id":"root","component":"Stat","value":3}]"#, id: "count", title: "Unread", summary: "How many"),
                widget(#"[{"id":"root","component":"Markdown","text":"x"}]"#, id: "digest", title: "Digest"),
            ])
        let plain = installed("Plain")
        let groups = HomeAddWidgetModel.groups(
            workflows: [plain, mail], onBoard: ["\(mail.id.uuidString)/count"], style: us)
        let mailGroup = groups.first { $0.workflowID == mail.id }!
        #expect(mailGroup.items.map(\.widgetID) == ["count", "digest"])
        #expect(mailGroup.items.map(\.isOnBoard) == [true, false])
        #expect(mailGroup.onBoardCount == 1)
        #expect(mailGroup.items[0].summary == "How many" && mailGroup.items[0].kind == .stat)
        #expect(mailGroup.hasWidgets)
        let plainGroup = groups.first { $0.workflowID == plain.id }!
        #expect(plainGroup.items.map(\.kind) == [.lastResult])
        #expect(plainGroup.items.first?.title == "Last result")
        #expect(!plainGroup.hasWidgets, "Design a widget is offered")
    }

    @Test func aWidgetThisBuildCannotDrawIsNotOffered() {
        var later = widget(#"[{"id":"root","component":"Divider"}]"#)
        later.catalog = "osaurus.home/2"
        let groups = HomeAddWidgetModel.groups(workflows: [installed("Later", widgets: [later])], onBoard: [], style: us)
        #expect(groups.first?.items.map(\.kind) == [.lastResult])
        #expect(groups.first?.hasWidgets == false)
    }

    // MARK: Sixty workflows

    /// Sixty workflows, a few with widgets and automations, run at
    /// different times.
    private static func sixty(now: Date) -> (groups: [HomeAddWidgetGroup], workflows: [InstalledWorkflow]) {
        var workflows = (1...56).map { installed(String(format: "Workflow %02d", $0)) }
        workflows.append(installed("Competitor prices"))
        workflows.append(
            installed("Unpaid invoices", widgets: [widget(#"[{"id":"root","component":"Stat","value":3}]"#, title: "Total due")]))
        workflows.append(
            installed("Mail Triage", widgets: [widget(#"[{"id":"root","component":"Markdown","text":"x"}]"#, title: "Inbox")]))
        workflows.append(installed("Résumé review"))
        var lastRun: [UUID: Date] = [:]
        for (index, workflow) in workflows.enumerated() where index % 3 == 0 {
            lastRun[workflow.id] = now.addingTimeInterval(-Double(index) * 3600)
        }
        let automated = workflows.filter { $0.name == "Competitor prices" }
        let automations = Dictionary(uniqueKeysWithValues: automated.map { ($0.id, [daily($0)]) })
        let onBoard: Set<String> = [
            "\(workflows[0].id.uuidString)/\(HomeBoardEntry.lastResultID)", "\(workflows[57].id.uuidString)/main",
        ]
        let groups = HomeAddWidgetModel.groups(
            workflows: workflows, onBoard: onBoard, lastRunAt: lastRun, automations: automations, now: now, style: us)
        return (groups, workflows)
    }

    @Test func aFewLettersFindOneOfSixty() {
        let (groups, _) = Self.sixty(now: Date())
        #expect(groups.count == 60)
        func names(_ query: String) -> [String] { HomeAddWidgetModel.shown(groups, query: query).map(\.name) }
        #expect(names("comp") == ["Competitor prices"])
        #expect(names("resume") == ["Résumé review"])
        #expect(names("inbox") == ["Mail Triage"], "a widget's own title is searched too")
        #expect(names("work 07") == ["Workflow 07"])
        #expect(names("nothing like it").isEmpty)
    }

    @Test func aSearchFindsTheWorkflowByItsWidget() {
        let (groups, _) = Self.sixty(now: Date())
        let found = HomeAddWidgetModel.shown(groups, query: "inbox")
        #expect(found.map(\.name) == ["Mail Triage"])
        #expect(found.first?.items.map(\.title) == ["Inbox"])
        #expect(HomeAddWidgetModel.shown(groups, query: "").count == 60)
    }

    @Test func newestRunFirstThenNeverRunByName() {
        let now = Date()
        let (groups, _) = Self.sixty(now: now)
        #expect(groups.first?.name == "Workflow 01")
        let ran = groups.prefix { $0.lastRunAt != nil }
        #expect(ran.count == 20)
        #expect(zip(ran, ran.dropFirst()).allSatisfy { $0.lastRunAt! >= $1.lastRunAt! })
        let never = groups.dropFirst(ran.count).map(\.name)
        #expect(never == never.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, "never run goes last, by name")
    }

    @Test func theGalleryOpensOnTheFirstWorkflowWithSomethingToAdd() {
        let (groups, workflows) = Self.sixty(now: Date())
        #expect(groups.first?.workflowID == workflows[0].id, "newest run first")
        #expect(groups.first?.onBoardCount == 1)
        #expect(HomeAddWidgetModel.firstSelection(groups) == groups[1].workflowID, "the first is all on the board")
        let allOn = HomeAddWidgetModel.groups(
            workflows: [workflows[0]], onBoard: ["\(workflows[0].id.uuidString)/\(HomeBoardEntry.lastResultID)"], style: us)
        #expect(HomeAddWidgetModel.firstSelection(allOn) == workflows[0].id, "else the first")
        #expect(HomeAddWidgetModel.firstSelection([]) == nil)
    }

    @Test func galleryLines() {
        let (groups, _) = Self.sixty(now: Date())
        let mail = groups.first { $0.name == "Mail Triage" }!
        #expect(HomeAddWidgetModel.rowLine(mail).hasPrefix("1 widget · "))
        let competitor = groups.first { $0.name == "Competitor prices" }!
        #expect(plain(HomeAddWidgetModel.rowLine(competitor)) == "No widget · Daily at 8:00 AM")
        let inbox = mail.items[0]
        #expect(HomeAddWidgetModel.showsTitle(inbox, in: mail), "Inbox is not the workflow's name")
        let echo = HomeAddWidgetGroup(
            workflowID: mail.workflowID, name: "Mail triage", line: mail.line, lastRunAt: nil, hasWidgets: true,
            items: [HomeAddWidgetItem(
                workflowID: mail.workflowID, widgetID: "main", title: "Mail Triage", summary: nil, kind: .list, size: .half,
                isOnBoard: false)])
        #expect(!HomeAddWidgetModel.showsTitle(echo.items[0], in: echo), "named like the workflow, it goes")
        typealias Source = HomeAddWidgetModel.PreviewSource
        #expect(Source.make(hasRun: true, hasSample: true, drawsWithoutResult: false) == .latestRun)
        #expect(Source.make(hasRun: false, hasSample: true, drawsWithoutResult: false) == .sample)
        #expect(Source.make(hasRun: false, hasSample: false, drawsWithoutResult: true) == .noResultNeeded)
        #expect(Source.make(hasRun: false, hasSample: false, drawsWithoutResult: false) == .none)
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
        #expect(HomeBoardEditWords.line(agentName: nil, automation: nil, style: us) == "Run by hand.")
        #expect(
            HomeBoardEditWords.line(agentName: "Scout", automation: nil, style: us)
                == "From Scout. Run by hand.")
        #expect(
            plain(HomeBoardEditWords.line(agentName: nil, automation: daily(workflow).event, style: us))
                == "Daily at 8:00 AM.")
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
