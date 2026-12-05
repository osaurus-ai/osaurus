//
//  WidgetFormatTests.swift
//  osaurusTests
//
//  The `osaurus.home/1` format: the examples read and round-trip, JSON
//  Pointer, the functions, each limit, paths checked against the
//  workflow's schemas, which problems block a save, and the definition's
//  `widgets` list.
//

import Foundation
import Testing

@testable import OsaurusCore

enum WidgetFixtures {
    static let names = [
        "capture-research-brief", "chart-repo-digest", "keyvalue-meeting-prep", "list-mail-triage",
        "stat-unpaid-invoices", "stock-ticker", "table-new-downloads",
    ]

    static var directory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("WidgetFixtures", isDirectory: true)
    }

    static func file(_ name: String) throws -> [String: JSONValue] {
        let data = try Data(contentsOf: directory.appendingPathComponent("\(name).json"))
        return try #require(try JSONDecoder().decode(JSONValue.self, from: data).objectValue)
    }

    static func raw(_ name: String) throws -> JSONValue { try #require(try file(name)["widget"]) }

    static func widget(_ name: String) throws -> WorkflowWidget { try WorkflowWidget.decode(raw(name)) }

    /// A workflow with the fixture's schemas and its widget.
    static func definition(_ name: String) throws -> WorkflowDefinition {
        let file = try file(name)
        return WorkflowDefinition(
            inputSchema: file["input_schema"] ?? .object(["type": .string("object")]),
            outputSchema: file["output_schema"] ?? .object([:]),
            widgets: [try widget(name)])
    }
}

func widgetJSON(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

/// A widget with `components`, and any extra top-level fields.
private func raw(_ components: String, extra: String = "") -> JSONValue {
    widgetJSON(
        #"{"id":"main","title":"Test","size":"half","catalog":"osaurus.home/1","components":\#(components)\#(extra)}"#)
}

struct WidgetFormatTests {
    private let utc = AutomationSentence.Style(
        locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

    private func resolver(_ output: String, item: String? = nil) -> WidgetResolver {
        WidgetResolver(data: widgetJSON(output), item: item.map(widgetJSON), style: utc)
    }

    // MARK: Examples

    @Test func everyExampleReadsAndBindsCleanly() throws {
        for name in WidgetFixtures.names {
            let read = WidgetValidator.read(try WidgetFixtures.raw(name))
            #expect(read.widget != nil, "\(name)")
            #expect(read.issues.isEmpty, "\(name): \(read.issues.map(\.message))")
            let def = try WidgetFixtures.definition(name)
            let blocking = WidgetValidator.issues(def).filter(\.blocksSave)
            #expect(blocking.isEmpty, "\(name): \(blocking.map(\.message))")
            #expect(WorkflowValidator.widgetIssues(def).isEmpty, "\(name)")
        }
    }

    @Test func everyExampleRoundTrips() throws {
        for name in WidgetFixtures.names {
            let widget = try WidgetFixtures.widget(name)
            #expect(try WorkflowWidget.decode(widget.jsonValue) == widget, "\(name)")
            #expect(widget.jsonValue == (try WidgetFixtures.raw(name)), "\(name) keeps every key it was given")
        }
    }

    @Test func examplesNameTheirKind() throws {
        #expect(try WidgetFixtures.widget("stat-unpaid-invoices").kind == .stat)
        #expect(try WidgetFixtures.widget("list-mail-triage").kind == .list)
        #expect(try WidgetFixtures.widget("table-new-downloads").kind == .table)
        #expect(try WidgetFixtures.widget("chart-repo-digest").kind == .chart)
        #expect(try WidgetFixtures.widget("stock-ticker").kind == .chart)
        #expect(try WidgetFixtures.widget("keyvalue-meeting-prep").kind == .digest)
        #expect(try WidgetFixtures.widget("capture-research-brief").kind == .capture)
    }

    @Test func sizeDefaultsToHalfAndOnlyHalfOrFullRead() throws {
        let noSize = widgetJSON(
            #"{"id":"a","title":"A","catalog":"osaurus.home/1","components":[{"id":"root","component":"Divider"}]}"#)
        #expect(try WorkflowWidget.decode(noSize).size == .half)
        let small = widgetJSON(
            #"{"id":"a","title":"A","size":"small","catalog":"osaurus.home/1","components":[{"id":"root","component":"Divider"}]}"#)
        let read = WidgetValidator.read(small)
        #expect(read.widget == nil)
        #expect(read.issues.contains { $0.message.contains("half or full") })
    }

    @Test func anotherCatalogIsNotDrawn() throws {
        var widget = try WidgetFixtures.widget("stat-unpaid-invoices")
        widget.catalog = "osaurus.home/2"
        #expect(!widget.isDrawable)
        #expect(WidgetValidator.shapeIssues(widget).contains { $0.message.contains("osaurus.home/1") })
    }

    // MARK: Pointer

    @Test func pointerUnescapesAndReads() {
        #expect(WidgetPointer.tokens("/a~1b/c~0d") == ["a/b", "c~d"])
        #expect(WidgetPointer.tokens("from") == ["from"])
        #expect(WidgetPointer.tokens("") == [])
        #expect(WidgetPointer.isAbsolute("/rows"))
        #expect(!WidgetPointer.isAbsolute("x/y"))
        let data = widgetJSON(#"{"rows":[{"a/b":1},{"a/b":2}]}"#)
        #expect(data.value(atPointer: "/rows/1/a~1b") == .number(2))
        #expect(data.value(atPointer: "/rows/2") == nil)
        #expect(data.value(atPointer: "/rows/x") == nil)
    }

    @Test func relativePathsReadTheRow() {
        let r = resolver(#"{"from":"Top"}"#, item: #"{"from":"Ada"}"#)
        #expect(r.text(widgetJSON(#"{"@path":"from"}"#)) == "Ada")
        #expect(r.text(widgetJSON(#"{"@path":"/from"}"#)) == "Top")
        #expect(r.text(widgetJSON(#"{"@path":"/missing"}"#)) == "")
        #expect(resolver("{}").text(widgetJSON(#"{"@path":"from"}"#)) == "", "no row outside a list")
    }

    @Test func anEmptyRelativePathIsTheRowItself() {
        let r = resolver("{}").reading(.string("Lease.pdf"))
        #expect(r.text(widgetJSON(#"{"@path":""}"#)) == "Lease.pdf")
        #expect(WidgetResolver(output: nil).text(widgetJSON(#"{"@path":"/x"}"#)) == "")
    }

    // MARK: Functions

    @Test func formatStringFillsPaths() {
        let r = resolver(#"{"n":3,"who":"Ada"}"#)
        #expect(r.text(widgetJSON(#"{"@call":"formatString","value":"${/n} from ${/who}"}"#)) == "3 from Ada")
        #expect(WidgetResolver.interpolatedPaths("${/n} and ${ from }") == ["/n", "from"])
    }

    @Test func pluralizePicksTheForm() {
        let r = resolver(#"{"zero":0,"one":1,"many":5}"#)
        func plural(_ path: String) -> String {
            r.text(
                widgetJSON(
                    #"{"@call":"pluralize","count":{"@path":"\#(path)"},"zero":"None","one":"{count} file","other":"{count} files"}"#
                ))
        }
        #expect(plural("/zero") == "None")
        #expect(plural("/one") == "1 file")
        #expect(plural("/many") == "5 files")
    }

    @Test func numbersAndCurrency() {
        let r = resolver(#"{"p":0.25,"big":12400,"usd":1234.5,"pi":3.14159}"#)
        #expect(r.text(widgetJSON(#"{"@call":"formatNumber","value":{"@path":"/p"},"style":"percent"}"#)) == "25%")
        #expect(r.text(widgetJSON(#"{"@call":"formatNumber","value":{"@path":"/big"},"style":"compact"}"#)) == "12.4K")
        #expect(r.text(widgetJSON(#"{"@call":"formatNumber","value":{"@path":"/pi"},"digits":2}"#)) == "3.14")
        #expect(r.text(widgetJSON(#"{"@call":"formatCurrency","value":{"@path":"/usd"},"currency":"USD"}"#)) == "$1,234.50")
        #expect(r.text(widgetJSON(#"{"@path":"/big"}"#)) == "12,400")
        #expect(r.text(widgetJSON(#"{"@call":"formatNumber","value":"not a number"}"#)) == "")
    }

    @Test func datesReadIsoAndEpoch() {
        let r = resolver(#"{"iso":"2026-12-02T08:10:00Z","epoch":1796112600}"#)
        let time = r.text(widgetJSON(#"{"@call":"formatDate","value":{"@path":"/iso"},"style":"time"}"#))
        #expect(time.replacingOccurrences(of: "\u{202F}", with: " ") == "8:10 AM")
        #expect(r.text(widgetJSON(#"{"@call":"formatDate","value":{"@path":"/iso"},"style":"weekday"}"#)) == "Wednesday")
        #expect(!r.text(widgetJSON(#"{"@call":"formatDate","value":{"@path":"/epoch"},"style":"date"}"#)).isEmpty)
        #expect(r.text(widgetJSON(#"{"@call":"formatDate","value":"not a date"}"#)) == "")
    }

    @Test func logicDecidesVisibility() {
        let r = resolver(#"{"on":true,"off":false,"none":[],"some":[1],"blank":"  "}"#)
        #expect(r.isVisible(widgetJSON(#"{"@path":"/on"}"#)))
        #expect(!r.isVisible(widgetJSON(#"{"@path":"/off"}"#)))
        #expect(!r.isVisible(widgetJSON(#"{"@path":"/none"}"#)))
        #expect(!r.isVisible(widgetJSON(#"{"@path":"/blank"}"#)))
        #expect(!r.isVisible(widgetJSON(#"{"@path":"/missing"}"#)))
        #expect(r.isVisible(nil), "no `visible` shows the component")
        #expect(r.isVisible(widgetJSON(#"{"@call":"and","values":[{"@path":"/on"},{"@path":"/some"}]}"#)))
        #expect(!r.isVisible(widgetJSON(#"{"@call":"and","values":[{"@path":"/on"},{"@path":"/none"}]}"#)))
        #expect(r.isVisible(widgetJSON(#"{"@call":"or","values":[{"@path":"/off"},{"@path":"/some"}]}"#)))
        #expect(r.isVisible(widgetJSON(#"{"@call":"not","value":{"@path":"/off"}}"#)))
    }

    @Test func listsJoinAndLongTextIsCapped() {
        #expect(resolver(#"{"names":["Ada","Grace","Linus"]}"#).text(widgetJSON(#"{"@path":"/names"}"#)) == "Ada, Grace, and Linus")
        let long = String(repeating: "a", count: 5000)
        let r = WidgetResolver(data: .object(["t": .string(long)]), style: utc)
        #expect(r.text(widgetJSON(#"{"@path":"/t"}"#)).count == WorkflowWidget.maximumTextLength)
    }

    // MARK: Shape and limits

    @Test func unknownComponentIsNamedWithAHint() {
        let read = WidgetValidator.read(raw(#"[{"id":"root","component":"Checklist"}]"#))
        #expect(read.widget == nil)
        #expect(read.issues.contains { $0.message.contains("`Checklist` is not in the catalog") && $0.message.contains("run") })
        let tabs = WidgetValidator.read(raw(#"[{"id":"root","component":"Tabs"}]"#))
        #expect(tabs.issues.contains { $0.message.contains("use Section") })
    }

    @Test func unknownPropertyIsNamed() {
        let read = WidgetValidator.read(raw(#"[{"id":"root","component":"Text","text":"x","color":"red"}]"#))
        #expect(read.widget == nil)
        #expect(read.issues.contains { $0.componentID == "root" && $0.message.contains("`color`") })
    }

    @Test func unknownTopLevelFieldIsNamed() {
        let read = WidgetValidator.read(raw(#"[{"id":"root","component":"Divider"}]"#, extra: #","theme":"dark""#))
        #expect(read.issues.contains { $0.message.contains("unknown field `theme`") })
    }

    @Test func idsMustBeValidAndUnique() {
        let messages = WidgetValidator.read(
            raw(
                #"[{"id":"root","component":"Column","children":["x"]},{"id":"x","component":"Text","text":"a"},{"id":"x","component":"Divider"},{"id":"9bad","component":"Divider"}]"#
            )
        ).issues.map(\.message)
        #expect(messages.contains("id is used twice"))
        #expect(messages.contains { $0.hasPrefix("id must start") })
        #expect(WidgetCatalog.isValidID("stock-quote") && WidgetCatalog.isValidID("p1_stat"))
        #expect(!WidgetCatalog.isValidID("-x") && !WidgetCatalog.isValidID("a/b") && !WidgetCatalog.isValidID("a b"))
    }

    @Test func rootMustExistAndChildrenToo() {
        let messages = WidgetValidator.read(raw(#"[{"id":"top","component":"Column","children":["gone"]}]"#)).issues.map(
            \.message)
        #expect(messages.contains { $0.contains("no component has the id `root`") })
        #expect(messages.contains { $0.contains("names `gone`") })
    }

    @Test func cyclesAndDepthAreCaught() {
        let cycle = raw(#"[{"id":"root","component":"Column","children":["a"]},{"id":"a","component":"Row","children":["root"]}]"#)
        #expect(WidgetValidator.read(cycle).issues.contains { $0.message.contains("contains itself") })

        var components: [String] = []
        for level in 0..<10 {
            let id = level == 0 ? "root" : "c\(level)"
            let next = level == 9 ? "" : #","children":["c\#(level + 1)"]"#
            components.append(#"{"id":"\#(id)","component":"Column"\#(next)}"#)
        }
        #expect(WidgetValidator.read(raw("[" + components.joined(separator: ",") + "]")).issues.contains {
            $0.message.contains("nests deeper")
        })
    }

    @Test func componentCountIsCapped() {
        var components = [#"{"id":"root","component":"Divider"}"#]
        for i in 0..<WorkflowWidget.maximumComponents { components.append(#"{"id":"d\#(i)","component":"Divider"}"#) }
        #expect(WidgetValidator.read(raw("[" + components.joined(separator: ",") + "]")).issues.contains {
            $0.message.contains("the most is \(WorkflowWidget.maximumComponents)")
        })
    }

    @Test func byteSizeIsCapped() {
        let text = String(repeating: "x", count: 190)
        var components = [#"{"id":"root","component":"Column","children":[]}"#]
        for i in 0..<140 { components.append(#"{"id":"t\#(i)","component":"Text","text":"\#(text)","style":"body","tone":"neutral","max_lines":3}"#) }
        var widget = try! WorkflowWidget.decode(raw("[" + components.joined(separator: ",") + "]"))
        widget.sample = .object(["blob": .string(String(repeating: "y", count: WorkflowWidget.maximumBytes))])
        #expect(WidgetValidator.shapeIssues(widget).contains { $0.message.contains("KB") })
    }

    @Test func titleSummaryAndIconAreChecked() {
        let long = String(repeating: "t", count: 41)
        let read = WidgetValidator.read(
            widgetJSON(
                #"{"id":"a","title":"\#(long)","icon":"trash.slash.bogus","catalog":"osaurus.home/1","components":[{"id":"root","component":"Divider"}]}"#
            ))
        #expect(read.issues.contains { $0.message.contains("longer than 40") })
        #expect(read.issues.contains { $0.message.contains("not an allowed symbol") })
    }

    @Test func listLimitsAreCapped() {
        let read = WidgetValidator.read(
            raw(
                #"[{"id":"root","component":"List","limit":51,"children":{"path":"/rows","componentId":"row"}},{"id":"row","component":"Item","title":{"@path":"name"}}]"#
            ))
        #expect(read.issues.contains { $0.message.contains("from 1 to 50") })
    }

    @Test func functionsMustBeKnownAndWellFormed() {
        let unknown = WidgetValidator.read(raw(#"[{"id":"root","component":"Text","text":{"@call":"eval","value":"x"}}]"#))
        #expect(unknown.issues.contains { $0.message.contains("`@call` must be one of") })
        let nested = WidgetValidator.read(
            raw(#"[{"id":"root","component":"Text","text":{"@call":"formatString","args":{"value":"x"}}}]"#))
        #expect(nested.issues.contains { $0.message.contains("not under `args`") })
        let missing = WidgetValidator.read(raw(#"[{"id":"root","component":"Text","text":{"@call":"pluralize","count":1}}]"#))
        #expect(missing.issues.contains { $0.message.contains("pluralize needs `other`") })
    }

    @Test func actionsAreOnlyOpenRunOrAsk() {
        let bad = WidgetValidator.read(
            raw(#"[{"id":"root","component":"Button","label":"Go","action":{"type":"open_url","url":"https://x.test"}}]"#))
        #expect(bad.issues.contains { $0.message.contains("{\"open\": …}") })
        let http = WidgetValidator.read(raw(#"[{"id":"root","component":"Button","label":"Go","action":{"open":"http://x.test"}}]"#))
        #expect(http.issues.contains { $0.message.contains("opens only https links") })
        let install = WidgetValidator.read(
            raw(#"[{"id":"root","component":"Button","label":"Go","action":{"open":"osaurus://install/x"}}]"#))
        #expect(install.widget == nil, "an import or install link is never a widget's")
    }

    @Test func chartNeedsDataOrRunsAndAnAxis() {
        let both = WidgetValidator.read(
            raw(#"[{"id":"root","component":"Chart","kind":"line","data":"/a","over":"runs","x":"d","series":[{"value":"v"}]}]"#))
        #expect(both.issues.contains { $0.message.contains("not both") })
        let noX = WidgetValidator.read(raw(#"[{"id":"root","component":"Chart","kind":"line","data":"/a","series":[{"value":"v"}]}]"#))
        #expect(noX.issues.contains { $0.message.contains("Chart needs `x`") })
        let donut = WidgetValidator.read(raw(#"[{"id":"root","component":"Chart","kind":"donut","data":"/a","series":[{"value":"v"}]}]"#))
        #expect(donut.widget != nil)
    }

    @Test func atMostFiveWidgetsWithDistinctIDs() throws {
        let one = try WidgetFixtures.widget("stat-unpaid-invoices")
        let six = WorkflowDefinition(widgets: Array(repeating: one, count: 6))
        let issues = WidgetValidator.issues(six)
        #expect(issues.contains { $0.message.contains("at most 5") })
        #expect(issues.contains { $0.message.contains("two widgets have this id") })
    }

    // MARK: Paths against the schemas

    @Test func missingFieldBlocksTheSaveNamingTheComponent() throws {
        var def = try WidgetFixtures.definition("list-mail-triage")
        var schema = def.outputSchema.objectValue!
        var props = schema["properties"]!.objectValue!
        props["unread"] = nil
        schema["properties"] = .object(props)
        schema["required"] = nil
        def.outputSchema = .object(schema)
        let issues = WidgetValidator.issues(def)
        #expect(
            issues.contains {
                $0.componentID == "count" && $0.kind == .missingField(componentType: "Stat", path: "/unread", field: "unread")
            })
        #expect(WorkflowValidator.widgetIssues(def).contains { $0.message.contains("component `count`") })
        #expect(!WorkflowValidator.saveIssues(def, allowPlaceholders: true).isEmpty, "a broken path blocks the save")
        #expect(
            WorkflowValidator.validate(def, allowPlaceholders: true).allSatisfy { !$0.message.contains("widget") },
            "runs and tests never look at widgets")
    }

    @Test func wrongTypeIsNamed() throws {
        var def = try WidgetFixtures.definition("list-mail-triage")
        def.outputSchema = widgetJSON(
            #"{"type":"object","properties":{"unread":{"type":"array"},"needs_reply_count":{"type":"integer"},"needs_reply":{"type":"string"}}}"#
        )
        def.widgets[0].sample = nil
        let issues = WidgetValidator.issues(def)
        #expect(issues.contains { $0.componentID == "count" && $0.kind == .wrongType(componentType: "Stat", path: "/unread") })
        #expect(issues.contains { $0.componentID == "list" && $0.kind == .wrongType(componentType: "List", path: "/needs_reply") })
    }

    @Test func rowFieldsAreCheckedAgainstTheItems() throws {
        var def = try WidgetFixtures.definition("list-mail-triage")
        def.outputSchema = widgetJSON(
            #"{"type":"object","properties":{"unread":{"type":"integer"},"needs_reply_count":{"type":"integer"},"needs_reply":{"type":"array","items":{"type":"object","properties":{"from":{"type":"string"}}}}}}"#
        )
        let issues = WidgetValidator.issues(def)
        #expect(issues.contains { $0.componentID == "row" && $0.message.contains("`subject`") })
    }

    @Test func chartFieldsAreChecked() throws {
        var def = try WidgetFixtures.definition("chart-repo-digest")
        def.widgets[0].components[1].properties["series"] = widgetJSON(#"[{"value":"merges"}]"#)
        #expect(WidgetValidator.issues(def).contains { $0.componentID == "chart" && $0.message.contains("`merges`") })
    }

    @Test func aRelativePathOutsideAListIsRefused() {
        let widget = try! WorkflowWidget.decode(raw(#"[{"id":"root","component":"Text","text":{"@path":"title"}}]"#))
        let issues = WidgetValidator.bindingIssues(widget, definition: WorkflowDefinition())
        #expect(issues.contains { $0.message.contains("outside a repeated list") })
    }

    @Test func sampleMustMatchTheOutputSchema() throws {
        var def = try WidgetFixtures.definition("list-mail-triage")
        def.widgets[0].sample = widgetJSON(#"{"unread":"many","needs_reply_count":1,"needs_reply":[]}"#)
        #expect(WidgetValidator.issues(def).contains { $0.kind == .sample && $0.blocksSave })
    }

    @Test func runFieldsAndRunInputMustBeDeclared() throws {
        var def = try WidgetFixtures.definition("capture-research-brief")
        #expect(WidgetValidator.issues(def).filter(\.blocksSave).isEmpty)
        def.widgets[0].components[2].properties["action"] = widgetJSON(#"{"run":{"fields":["topic","audience"]}}"#)
        def.widgets[0].runInput = widgetJSON(#"{"region":"EU"}"#)
        let issues = WidgetValidator.issues(def)
        #expect(issues.contains { $0.kind == .runInput(name: "audience") && $0.componentID == "go" })
        #expect(issues.contains { $0.kind == .runInput(name: "region") })
        #expect(!issues.contains { $0.kind == .runInput(name: "topic") })
    }

    @Test func anUntypedOutputChecksNothing() throws {
        var def = try WidgetFixtures.definition("table-new-downloads")
        def.outputSchema = .object([:])
        #expect(WidgetValidator.issues(def).filter(\.blocksSave).isEmpty)
    }

    // MARK: Lints

    @Test func lintsNeverBlock() throws {
        var def = try WidgetFixtures.definition("stat-unpaid-invoices")
        def.widgets[0].sample = nil
        def.widgets[0].components[0].properties["label"] = .string("/count")
        let issues = WidgetValidator.issues(def)
        #expect(issues.contains { $0.kind == .lint && $0.message.contains("has no `sample`") })
        #expect(issues.contains { $0.kind == .lint && $0.message.contains(#"{"@path": "/count"}"#) })
        #expect(issues.filter(\.blocksSave).isEmpty)
        #expect(WorkflowValidator.widgetIssues(def).isEmpty)
        #expect(!WorkflowValidator.widgetWarnings(def).isEmpty)
    }

    @Test func aFieldNameWrittenAsTextAndRawInterpolationAreLinted() throws {
        let widget = try WorkflowWidget.decode(
            raw(
                #"[{"id":"root","component":"Column","children":["a","b"]},{"id":"a","component":"Stat","value":"unpaid"},{"id":"b","component":"Text","text":"${/count} left"}]"#
            ))
        var def = try WidgetFixtures.definition("stat-unpaid-invoices")
        def.widgets = [widget]
        let lints = WidgetValidator.issues(def).filter { $0.kind == .lint }
        #expect(lints.contains { $0.componentID == "a" && $0.message.contains("the name of an output field") })
        #expect(lints.contains { $0.componentID == "b" && $0.message.contains("outside formatString") })
        #expect(lints.contains { $0.message.contains("reads nothing from the output") })
    }

    // MARK: Definition

    @Test func definitionWithoutWidgetsEncodesWithoutTheKey() throws {
        let object = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(WorkflowDefinition())).objectValue!
        #expect(object["widgets"] == nil)
        #expect(object["widget"] == nil)
    }

    @Test func definitionKeepsItsWidgets() throws {
        var def = try WidgetFixtures.definition("list-mail-triage")
        def.widgets.append(try WidgetFixtures.widget("stat-unpaid-invoices"))
        let again = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(def))
        #expect(again.widgets.map(\.id) == ["inbox", "unpaid"])
        #expect(again == def)
        #expect(!again.widgetLeftOut)
    }

    @Test func anUnreadableWidgetIsLeftOutAndTheOthersStay() throws {
        var object = try JSONDecoder().decode(
            JSONValue.self, from: JSONEncoder().encode(try WidgetFixtures.definition("list-mail-triage"))
        ).objectValue!
        var widgets = object["widgets"]!.arrayValue!
        widgets.append(widgetJSON(#"{"id":"later","components":7}"#))
        object["widgets"] = .array(widgets)
        let def = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(JSONValue.object(object)))
        #expect(def.widgets.map(\.id) == ["inbox"])
        #expect(def.widgetLeftOut)
    }

    @Test func theOldWidgetKeyIsIgnored() throws {
        var object = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(WorkflowDefinition())).objectValue!
        object["widget"] = widgetJSON(
            #"{"version":1,"catalog":"osaurus.widget/1","sizes":["small"],"roots":{"small":"root"},"components":[{"id":"root","component":"Divider"}]}"#
        )
        let def = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(JSONValue.object(object)))
        #expect(def.widgets.isEmpty)
        #expect(!def.widgetLeftOut, "nothing is migrated and nothing is reported")
    }

    @Test func widgetsNeedFormatSeven() throws {
        #expect(Template.currentFormatVersion == 7)
        #expect(try WidgetFixtures.definition("stat-unpaid-invoices").requiredFormatVersion == 7)
        #expect(WorkflowDefinition().requiredFormatVersion < 7)
    }

    @Test func olderDecoderIgnoresTheKey() throws {
        struct OlderDefinition: Decodable {
            var nodes: [WorkflowNode]
            var output: WorkflowBinding
        }
        let def = try WidgetFixtures.definition("list-mail-triage")
        let older = try JSONDecoder().decode(OlderDefinition.self, from: JSONEncoder().encode(def))
        #expect(older.nodes.isEmpty)
    }
}
