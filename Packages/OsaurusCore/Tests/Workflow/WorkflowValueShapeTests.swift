//
//  WorkflowValueShapeTests.swift
//  osaurusTests
//
//  How a result's structured fields read: a dated series as a line, records
//  as a capped table, words as bullets, objects as fields, deep nesting as a
//  count. Set WIDGET_RENDER_DIR to keep a picture of the stock result card.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
struct WorkflowValueShapeTests {
    static func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    static let quote = #"""
        {"symbol": "AAPL", "last": 333.43, "low": 275.13,
         "series": [{"date": "2026-06-03", "close": 310.26}, {"date": "2026-06-08", "close": 301.54},
                    {"date": "2026-06-12", "close": 291.13}, {"date": "2026-06-17", "close": 295.95},
                    {"date": "2026-07-30", "close": 333.43}]}
        """#

    @Test func datedNumbers_areASeries() throws {
        let value = try Self.json(Self.quote)
        guard case .fields(let fields) = WorkflowValueShape.make(value) else {
            Issue.record("not fields")
            return
        }
        #expect(fields.map(\.label) == ["Last", "Low", "Symbol", "Series"])
        guard case .series(let name, let points)? = fields.first(where: { $0.label == "Series" })?.shape else {
            Issue.record("series is not a series")
            return
        }
        #expect(name == "Close")
        #expect(points.count == 5)
        #expect(points.first?.value == 310.26)
        #expect(points.allSatisfy { $0.date != nil })
    }

    @Test func timestampsAndUnitNumbers_readAsDatesAndDurations() throws {
        let value = try Self.json(#"{"resumed_at": "2026-12-20T09:17:20Z", "waited_seconds": 2, "took_ms": 450}"#)
        guard case .fields(let fields) = WorkflowValueShape.make(value) else {
            Issue.record("not fields")
            return
        }
        let byLabel = Dictionary(uniqueKeysWithValues: fields.map { ($0.label, $0.shape) })
        #expect(byLabel["Waited"] == .text("2.0 s"))
        #expect(byLabel["Took"] == .text("450 ms"))
        guard case .text(let resumed)? = byLabel["Resumed at"] ?? byLabel["Resumed At"] else {
            Issue.record("no resumed field: \(fields.map(\.label))")
            return
        }
        #expect(!resumed.contains("T09"))
        #expect(resumed.contains("2026"))
    }

    @Test func fewPoints_orTwoDates_areATable() throws {
        let short = try Self.json(#"[{"date": "2026-06-03", "close": 1}, {"date": "2026-06-04", "close": 2}]"#)
        guard case .table(let headers, let rows, 0) = WorkflowValueShape.make(short) else {
            Issue.record("two points should be a table")
            return
        }
        #expect(headers == ["Close", "Date"])
        #expect(rows.count == 2)

        let twoDates = try Self.json(
            #"[{"from": "2026-06-01", "to": "2026-06-02", "n": 1}, {"from": "2026-06-03", "to": "2026-06-04", "n": 2}, {"from": "2026-06-05", "to": "2026-06-06", "n": 3}]"#
        )
        if case .series = WorkflowValueShape.make(twoDates) { Issue.record("two date fields is not a series") }
    }

    @Test func records_areACappedTable_nameFirst() throws {
        var rows: [String] = []
        for i in 1...8 { rows.append(#"{"size": \#(i), "name": "File \#(i)", "kind": "pdf", "path": "/a", "owner": "me"}"#) }
        let value = try Self.json("[\(rows.joined(separator: ","))]")
        guard case .table(let headers, let shown, let more) = WorkflowValueShape.make(value) else {
            Issue.record("not a table")
            return
        }
        #expect(headers.count == WorkflowValueShape.columnLimit)
        #expect(headers.first == "Name")
        #expect(shown.count == WorkflowValueShape.rowLimit)
        #expect(more == 3)
        #expect(shown[0][0] == "File 1")
    }

    @Test func aCutTable_opensToEveryRow() throws {
        var rows: [String] = []
        for i in 1...8 { rows.append(#"{"name": "File \#(i)", "kind": "pdf"}"#) }
        let value = try Self.json(#"{"files": [\#(rows.joined(separator: ","))], "note": "ok"}"#)
        #expect(WorkflowValueShape.make(value).isCut, "a table inside a field counts as cut")
        let all = WorkflowValueShape.make(value, rowLimit: WorkflowValueShape.expandedRowLimit)
        #expect(!all.isCut)
        guard case .fields(let fields) = all, case .table(_, let shown, 0)? = fields.last?.shape else {
            Issue.record("not a table under fields")
            return
        }
        #expect(shown.count == 8)
    }

    @Test func recordsInFull_keepEveryColumnAndValue_sortAndCopy() throws {
        let long = String(repeating: "long name ", count: 12)
        let value = try Self.json(
            #"[{"name": "b.zip", "size": 10, "kind": "zip", "path": "/tmp", "owner": "me", "note": "\#(long)"},"#
                + #"{"name": "a.gif", "size": 9, "kind": "gif\tanimated", "path": "/nowhere/at/all", "owner": "you"},"#
                + #"{"name": "c.pdf", "size": 100, "kind": "pdf", "path": "https://example.com/c", "owner": "me"}]"#)
        guard case .records(let table) = WorkflowValueShape.make(value, full: true) else {
            Issue.record("not records in full")
            return
        }
        #expect(table.keys.count == 6, "no column cap in full")
        #expect(table.titles.first == "Name")
        let note = try #require(table.keys.firstIndex(of: "note"))
        #expect(WorkflowRecordTable.text(table.rows[0][note]) == long.trimmingCharacters(in: .whitespaces), "no cell cut")
        #expect(WorkflowRecordTable.text(table.rows[1][note]).isEmpty)

        let size = try #require(table.keys.firstIndex(of: "size"))
        #expect(table.order(.init(key: size, ascending: true)) == [1, 0, 2], "numbers sort by value")
        #expect(table.order(.init(key: size, ascending: false)) == [2, 0, 1])
        #expect(table.order(.init(key: note, ascending: true)) == [0, 1, 2], "blanks last, ties as given")
        #expect(table.order(nil) == [0, 1, 2])

        let lines = table.tsv([1]).split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0].split(separator: "\t").first == "Name")
        #expect(lines[1].contains("gif animated"), "a tab inside a value doesn't split the column")
        #expect(table.tsvRow(1).split(separator: "\t", omittingEmptySubsequences: false).count == 6)

        #expect(WorkflowRecordTable.link("/tmp") == .file(URL(fileURLWithPath: "/tmp")))
        #expect(WorkflowRecordTable.link("/nowhere/at/all") == nil)
        #expect(WorkflowRecordTable.link("https://example.com/c") == .web(URL(string: "https://example.com/c")!))
        #expect(WorkflowRecordTable.link("javascript:alert(1)") == nil)

        #expect(WorkflowValueShape.make(value) != .records(table), "compact stays a cut table")
        let schema = try Self.json(#"{"type": "object", "properties": {"files": {"type": "array"}}}"#)
        let copied = WorkflowResultCard.copyText(.object(["files": value]), schema: schema)
        #expect(copied.hasPrefix("Files\nName\t"), "Copy gives a table that pastes into a spreadsheet")
    }

    @Test func words_areBullets_deepNesting_isCounted() throws {
        let words = try Self.json(#"["a", "b", "c", "d", "e", "f"]"#)
        #expect(WorkflowValueShape.make(words) == .bullets(["a", "b", "c", "d", "e"], more: 1))

        let deep = try Self.json(#"{"outer": {"inner": {"x": 1, "y": 2}}}"#)
        guard case .fields(let outer) = WorkflowValueShape.make(deep), case .fields(let inner) = outer.first?.shape else {
            Issue.record("not nested fields")
            return
        }
        #expect(inner.first?.shape == .text("2 fields"))
        #expect(WorkflowValueShape.make(.array([])) == .empty)
        #expect(WorkflowValueShape.make(.object(["x": .null])) == .empty)
    }

    @Test func resultCard_drawsTheStockQuote_withoutRawJSON() throws {
        let schema = try Self.json(
            #"{"type": "object", "properties": {"quote": {"type": "object"}, "note": {"type": "string"}}, "required": ["quote"]}"#)
        let output = try Self.json(#"{"quote": \#(Self.quote), "note": "Closed **up** for the week."}"#)
        let fields = try #require(WorkflowOutputLayout.fields(output, schema: schema))
        #expect(fields.first?.isStructured == true)
        #expect(fields.first?.value == output.objectValue?["quote"])

        let theme: ThemeProtocol = CustomizableTheme.light()
        let view = WorkflowResultCard(output: output, schema: schema, showsTitle: false)
            .frame(width: 360)
            .padding(16)
            .background(theme.surface.canvas)
            .environment(\.theme, theme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        // The raw series alone ran past 1,000 points high.
        #expect(CGFloat(image.height) / 2 < 520, "\(image.height / 2) high")
        if let directory = ProcessInfo.processInfo.environment["WIDGET_RENDER_DIR"] {
            let rep = NSBitmapImageRep(cgImage: image)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: directory).appendingPathComponent("result-stock-quote.png"))
        }
    }
}
