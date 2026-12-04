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
