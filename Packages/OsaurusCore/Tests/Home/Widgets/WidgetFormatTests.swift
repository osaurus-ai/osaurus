//
//  WidgetFormatTests.swift
//  osaurusTests
//
//  The widget block: the six spec examples read and round-trip, JSON
//  Pointer, the value functions, the limits, broken bindings as warnings,
//  and a workflow whose block this build cannot read.
//

import Foundation
import Testing

@testable import OsaurusCore

private enum WidgetFixtures {
    static let names = [
        "chart-repo-digest", "form-research-brief", "keyvalues-meeting-prep", "list-mail-triage",
        "number-unpaid-invoices", "table-new-downloads",
    ]

    static var directory: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("WidgetFixtures", isDirectory: true)
    }

    static func raw(_ name: String) throws -> JSONValue {
        let data = try Data(contentsOf: directory.appendingPathComponent("\(name).json"))
        let file = try JSONDecoder().decode(JSONValue.self, from: data)
        return try #require(file.objectValue?["widget"])
    }

    static func widget(_ name: String) throws -> WorkflowWidget { try WorkflowWidget.decode(raw(name)) }
}

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

private let mailSchema = json(
    """
    {"type":"object","properties":{
      "unread":{"type":"integer"},
      "needs_reply_count":{"type":"integer"},
      "needs_reply":{"type":"array","items":{"type":"object","properties":{
        "from":{"type":"string"},"subject":{"type":"string"},"received_at":{"type":"string"}}}}
    }}
    """)

private func widget(components: String, roots: String = #"{"small":"root"}"#, extra: String = "") -> JSONValue {
    json(
        """
        {"version":1,"catalog":"osaurus.widget/1","sizes":["small"],"roots":\(roots),
         "components":\(components)\(extra)}
        """)
}

struct WidgetFormatTests {
    private let utc = AutomationSentence.Style(
        locale: Locale(identifier: "en_US"), timeZone: TimeZone(identifier: "UTC")!)

    // MARK: Examples

    @Test func everyExampleReadsWithoutShapeIssues() throws {
        for name in WidgetFixtures.names {
            let raw = try WidgetFixtures.raw(name)
            let read = WidgetValidator.read(raw)
            #expect(read.widget != nil, "\(name)")
            #expect(read.issues.isEmpty, "\(name): \(read.issues.map(\.message))")
        }
    }

    @Test func everyExampleRoundTrips() throws {
        for name in WidgetFixtures.names {
            let widget = try WidgetFixtures.widget(name)
            let again = try WorkflowWidget.decode(widget.jsonValue)
            #expect(again == widget, "\(name)")
            #expect(widget.jsonValue == (try WidgetFixtures.raw(name)), "\(name) keeps every key it was given")
        }
    }

    @Test func examplesNameTheirKind() throws {
        #expect(try WidgetFixtures.widget("number-unpaid-invoices").kind == .number)
        #expect(try WidgetFixtures.widget("list-mail-triage").kind == .list)
        #expect(try WidgetFixtures.widget("table-new-downloads").kind == .table)
        #expect(try WidgetFixtures.widget("chart-repo-digest").kind == .chart)
        #expect(try WidgetFixtures.widget("form-research-brief").kind == .form)
    }

    // MARK: Pointer

    @Test func pointerUnescapesAndReads() {
        #expect(WidgetPointer.tokens("/a~1b/c~0d") == ["a/b", "c~d"])
        #expect(WidgetPointer.tokens("from") == ["from"])
        #expect(WidgetPointer.tokens("") == [])
        #expect(WidgetPointer.isAbsolute("/output/x"))
        #expect(!WidgetPointer.isAbsolute("x/y"))
        let data = json(#"{"output":{"rows":[{"a/b":1},{"a/b":2}]}}"#)
        #expect(data.value(atPointer: "/output/rows/1/a~1b") == .number(2))
        #expect(data.value(atPointer: "/output/rows/2") == nil)
        #expect(data.value(atPointer: "/output/rows/x") == nil)
    }

    @Test func relativePathsReadTheItem() {
        let resolver = WidgetResolver(data: json(#"{"output":{}}"#), item: json(#"{"from":"Ada"}"#), style: utc)
        #expect(resolver.text(json(#"{"@path":"from"}"#)) == "Ada")
        #expect(resolver.text(json(#"{"@path":"/output/missing"}"#)) == "")
        #expect(WidgetResolver(data: .object([:]), style: utc).text(json(#"{"@path":"from"}"#)) == "")
    }

    @Test func nonObjectOutputIsWrappedAsValue() {
        #expect(WidgetDataModel.wrapped(.string("hi")) == .object(["value": .string("hi")]))
        #expect(WidgetDataModel.wrapped(nil) == .object([:]))
        let model = WidgetDataModel.make(output: .number(3))
        #expect(model.value(atPointer: "/output/value") == .number(3))
    }

    // MARK: Functions

    @Test func textInterpolatesPaths() {
        let resolver = WidgetResolver(data: json(#"{"output":{"n":3,"who":"Ada"}}"#), style: utc)
        let value = json(#"{"@call":"text","args":{"value":"${/output/n} from ${/output/who}"}}"#)
        #expect(resolver.text(value) == "3 from Ada")
        #expect(WidgetResolver.interpolatedPaths("${/output/n} and ${ from }") == ["/output/n", "from"])
    }

    @Test func pluralPicksTheForm() {
        let resolver = WidgetResolver(data: json(#"{"output":{"zero":0,"one":1,"many":5}}"#), style: utc)
        func plural(_ path: String) -> String {
            resolver.text(
                json(
                    #"{"@call":"plural","args":{"count":{"@path":"\#(path)"},"zero":"None","one":"{count} file","other":"{count} files"}}"#
                ))
        }
        #expect(plural("/output/zero") == "None")
        #expect(plural("/output/one") == "1 file")
        #expect(plural("/output/many") == "5 files")
    }

    @Test func defaultFallsBackOnEmpty() {
        let resolver = WidgetResolver(data: json(#"{"output":{"a":"","b":[],"c":"x"}}"#), style: utc)
        for path in ["/output/a", "/output/b", "/output/none"] {
            #expect(resolver.text(json(#"{"@call":"default","args":{"value":{"@path":"\#(path)"},"fallback":"—"}}"#)) == "—")
        }
        #expect(resolver.text(json(#"{"@call":"default","args":{"value":{"@path":"/output/c"},"fallback":"—"}}"#)) == "x")
    }

    @Test func numbersCountsAndCurrency() {
        let resolver = WidgetResolver(data: json(#"{"output":{"p":0.25,"big":12400,"list":[1,2,3],"usd":1234.5}}"#), style: utc)
        #expect(resolver.text(json(#"{"@call":"number","args":{"value":{"@path":"/output/p"},"style":"percent"}}"#)) == "25%")
        #expect(resolver.text(json(#"{"@call":"number","args":{"value":{"@path":"/output/big"},"style":"compact"}}"#)) == "12.4K")
        #expect(resolver.text(json(#"{"@call":"count","args":{"value":{"@path":"/output/list"}}}"#)) == "3")
        #expect(resolver.text(json(#"{"@call":"currency","args":{"value":{"@path":"/output/usd"},"code":"USD"}}"#)) == "$1,234.50")
        #expect(resolver.text(json(#"{"@path":"/output/big"}"#)) == "12,400")
    }

    @Test func datesReadIsoAndEpoch() {
        let resolver = WidgetResolver(data: json(#"{"output":{"iso":"2026-12-02T08:10:00Z","epoch":1796112600}}"#), style: utc)
        let time = resolver.text(json(#"{"@call":"date","args":{"value":{"@path":"/output/iso"},"style":"time"}}"#))
        #expect(time.replacingOccurrences(of: "\u{202F}", with: " ") == "8:10 AM")
        #expect(resolver.text(json(#"{"@call":"date","args":{"value":{"@path":"/output/iso"},"style":"weekday"}}"#)) == "Wednesday")
        #expect(!resolver.text(json(#"{"@call":"date","args":{"value":{"@path":"/output/epoch"},"style":"date"}}"#)).isEmpty)
        #expect(resolver.text(json(#"{"@call":"date","args":{"value":"not a date"}}"#)) == "")
    }

    @Test func longTextIsCapped() {
        let long = String(repeating: "a", count: 5000)
        let resolver = WidgetResolver(data: .object(["output": .object(["t": .string(long)])]), style: utc)
        #expect(resolver.text(json(#"{"@path":"/output/t"}"#)).count <= WorkflowWidget.maximumTextLength + 1)
    }

    // MARK: Limits and shape

    @Test func unknownComponentAndPropertyAreShapeIssues() {
        let raw = widget(components: #"[{"id":"root","component":"Carousel"},{"id":"t","component":"Text","text":"x","color":"red"}]"#)
        let read = WidgetValidator.read(raw)
        #expect(read.widget == nil)
        #expect(read.issues.contains { $0.message.contains("Carousel") })
    }

    @Test func unknownPropertyIsNamed() {
        let raw = widget(components: #"[{"id":"root","component":"Text","text":"x","color":"red"}]"#)
        let read = WidgetValidator.read(raw)
        #expect(read.widget == nil)
        #expect(read.issues.contains { $0.componentID == "root" && $0.message.contains("`color`") })
    }

    @Test func idsMustBeValidAndUnique() {
        let raw = widget(components: #"[{"id":"root","component":"Column","children":["root"]},{"id":"root","component":"Text","text":"x"},{"id":"9bad","component":"Divider"}]"#)
        let messages = WidgetValidator.read(raw).issues.map(\.message)
        #expect(messages.contains("id is used twice"))
        #expect(messages.contains { $0.hasPrefix("id must start") })
    }

    @Test func cyclesAndDepthAreCaught() {
        let cycle = widget(components: #"[{"id":"root","component":"Column","children":["a"]},{"id":"a","component":"Row","children":["root"]}]"#)
        #expect(WidgetValidator.read(cycle).issues.contains { $0.message.contains("contains itself") })

        var components: [String] = []
        for level in 0..<10 {
            let next = level == 9 ? "" : #","children":["c\#(level + 1)"]"#
            components.append(#"{"id":"c\#(level)","component":"Column"\#(next)}"#)
        }
        let deep = widget(components: "[" + components.joined(separator: ",") + "]", roots: #"{"small":"c0"}"#)
        #expect(WidgetValidator.read(deep).issues.contains { $0.message.contains("nests deeper") })
    }

    @Test func componentCountIsCapped() {
        var components = [#"{"id":"root","component":"Divider"}"#]
        for i in 0..<WorkflowWidget.maximumComponents { components.append(#"{"id":"d\#(i)","component":"Divider"}"#) }
        let raw = widget(components: "[" + components.joined(separator: ",") + "]")
        #expect(WidgetValidator.read(raw).issues.contains { $0.message.contains("the most is \(WorkflowWidget.maximumComponents)") })
    }

    @Test func rootsMustCoverSizesAndExist() {
        let raw = json(
            #"{"version":1,"catalog":"osaurus.widget/1","sizes":["small","wide"],"roots":{"small":"nope"},"components":[{"id":"root","component":"Divider"}]}"#
        )
        let messages = WidgetValidator.read(raw).issues.map(\.message)
        #expect(messages.contains { $0.contains("root `nope`") })
        #expect(messages.contains { $0.contains("no root for wide") })
    }

    @Test func unknownTopLevelKeyIsNamed() {
        let raw = widget(components: #"[{"id":"root","component":"Divider"}]"#, extra: #","theme":"dark""#)
        #expect(WidgetValidator.read(raw).issues.contains { $0.message.contains("unknown field `theme`") })
    }

    @Test func iconsComeFromTheAllowlist() {
        let raw = widget(components: #"[{"id":"root","component":"Icon","name":"trash.slash.fill.bogus"}]"#)
        #expect(WidgetValidator.read(raw).widget == nil)
    }

    @Test func functionsMustBeKnown() {
        let raw = widget(components: #"[{"id":"root","component":"Text","text":{"@call":"eval","args":{}}}]"#)
        #expect(WidgetValidator.read(raw).issues.contains { $0.message.contains("`@call` must be one of") })
    }

    // MARK: Bindings

    @Test func mailTriageBindsCleanlyToItsSchema() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        let def = WorkflowDefinition(outputSchema: mailSchema, widget: widget)
        #expect(WidgetValidator.bindingIssues(widget, definition: def).isEmpty)
        #expect(WorkflowValidator.widgetWarnings(def).isEmpty)
    }

    @Test func missingFieldIsAWarningNamingTheComponent() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        var schema = mailSchema.objectValue!
        var props = schema["properties"]!.objectValue!
        props["unread"] = nil
        schema["properties"] = .object(props)
        let def = WorkflowDefinition(outputSchema: .object(schema), widget: widget)
        let issues = WidgetValidator.bindingIssues(widget, definition: def)
        #expect(issues.contains { $0.componentID == "count" && $0.kind == .missingField(componentType: "Stat", path: "/output/unread", field: "unread") })
        let warnings = WorkflowValidator.warnings(def)
        #expect(warnings.contains { $0.message.hasPrefix("widget `count`:") })
        #expect(WorkflowValidator.validate(def, allowPlaceholders: true).allSatisfy { !$0.message.contains("widget") }, "a widget never blocks a save")
    }

    @Test func wrongTypeIsAWarning() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        let schema = json(#"{"type":"object","properties":{"unread":{"type":"array"},"needs_reply_count":{"type":"integer"},"needs_reply":{"type":"string"}}}"#)
        let issues = WidgetValidator.bindingIssues(widget, definition: WorkflowDefinition(outputSchema: schema))
        #expect(issues.contains { $0.componentID == "count" && $0.kind == .wrongType(componentType: "Stat", path: "/output/unread") })
        #expect(issues.contains { $0.componentID == "list" && $0.kind == .wrongType(componentType: "List", path: "/output/needs_reply") })
    }

    @Test func itemFieldsAreCheckedAgainstTheItemSchema() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        let schema = json(#"{"type":"object","properties":{"unread":{"type":"integer"},"needs_reply_count":{"type":"integer"},"needs_reply":{"type":"array","items":{"type":"object","properties":{"from":{"type":"string"}}}}}}"#)
        let issues = WidgetValidator.bindingIssues(widget, definition: WorkflowDefinition(outputSchema: schema))
        #expect(issues.contains { $0.componentID == "row" && $0.message.contains("`subject`") })
    }

    @Test func sampleMustMatchTheOutputSchema() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        let schema = json(#"{"type":"object","properties":{"unread":{"type":"string"},"needs_reply_count":{"type":"integer"},"needs_reply":{"type":"array"}}}"#)
        let issues = WidgetValidator.bindingIssues(widget, definition: WorkflowDefinition(outputSchema: schema))
        #expect(issues.contains { $0.kind == .sample })
    }

    @Test func runInputsMustBeDeclared() throws {
        let widget = try WidgetFixtures.widget("form-research-brief")
        let inputs = json(#"{"type":"object","properties":{"topic":{"type":"string"}}}"#)
        let output = json(#"{"type":"object","properties":{"summary":{"type":"string"}}}"#)
        let issues = WidgetValidator.bindingIssues(widget, definition: WorkflowDefinition(inputSchema: inputs, outputSchema: output))
        #expect(issues.contains { $0.kind == .runInput(name: "depth") })
        #expect(!issues.contains { $0.kind == .runInput(name: "topic") })
    }

    @Test func pathsOutsideTheRootsAreRejected() {
        let raw = widget(components: #"[{"id":"root","component":"Text","text":{"@path":"/secrets/key"}}]"#)
        let w = WidgetValidator.read(raw).widget!
        let issues = WidgetValidator.bindingIssues(w, definition: WorkflowDefinition())
        #expect(issues.contains { $0.message.contains("a path starts with /output") })
    }

    @Test func untypedOutputSchemaWarnsAboutNothing() throws {
        let widget = try WidgetFixtures.widget("table-new-downloads")
        let def = WorkflowDefinition(outputSchema: .object([:]))
        #expect(WidgetValidator.bindingIssues(widget, definition: def).filter { $0.kind != .sample }.isEmpty)
    }

    // MARK: Definition

    @Test func definitionWithoutWidgetEncodesWithoutTheKey() throws {
        let data = try JSONEncoder().encode(WorkflowDefinition())
        let object = try JSONDecoder().decode(JSONValue.self, from: data).objectValue!
        #expect(object["widget"] == nil)
    }

    @Test func definitionKeepsItsWidget() throws {
        let widget = try WidgetFixtures.widget("list-mail-triage")
        let def = WorkflowDefinition(outputSchema: mailSchema, widget: widget)
        let again = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(def))
        #expect(again.widget == widget)
        #expect(again == def)
    }

    @Test func unreadableWidgetLeavesTheWorkflowReadable() throws {
        var object = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(WorkflowDefinition())).objectValue!
        object["widget"] = json(#"{"version":"two","components":7}"#)
        let def = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(JSONValue.object(object)))
        #expect(def.widget == nil)
    }

    @Test func olderDecoderIgnoresTheKey() throws {
        struct OlderDefinition: Decodable {
            var nodes: [WorkflowNode]
            var output: WorkflowBinding
        }
        let def = WorkflowDefinition(outputSchema: mailSchema, widget: try WidgetFixtures.widget("list-mail-triage"))
        let older = try JSONDecoder().decode(OlderDefinition.self, from: JSONEncoder().encode(def))
        #expect(older.nodes.isEmpty)
    }
}
