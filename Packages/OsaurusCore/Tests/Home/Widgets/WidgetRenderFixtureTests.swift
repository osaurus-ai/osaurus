//
//  WidgetRenderFixtureTests.swift
//  osaurusTests
//
//  Every preset and every example drawn at half and full size over full,
//  sparse and empty data: each draws, stays inside the size's height, and
//  draws something when there is data. Set WIDGET_RENDER_DIR to keep the
//  pictures for a look.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
struct WidgetRenderFixtureTests {
    /// The preset ops, each over the fields of `full` below.
    static let presets: [(String, String)] = [
        ("stat", #""preset": "stat", "value": "unread", "label": "Unread", "change": "delta", "direction": "up""#),
        ("stats", #""preset": "stat", "stats": [{"value": "unread", "label": "Unread"}, {"value": "flagged", "label": "Flagged"}]"#),
        ("list", #""preset": "list", "items": "emails", "row_title": "subject", "detail": "from", "value": "unread", "label": "unread""#),
        ("grouped", #""preset": "grouped_list", "groups": "folders", "heading": "name", "items": "emails", "row_title": "subject""#),
        ("table", #""preset": "table", "rows": "emails", "columns": ["subject", "from", "received_at"]"#),
        ("bar", #""preset": "chart", "kind": "bar", "data": "days", "x": "day", "series": "count""#),
        ("line", #""preset": "chart", "kind": "line", "data": "history", "x": "date", "series": "close", "value": "price", "format": "currency", "currency": "USD""#),
        ("donut", #""preset": "chart", "kind": "donut", "data": "days", "x": "day", "series": "count""#),
        ("digest", #""preset": "digest", "text": "summary", "heading": "Today""#),
        ("agenda", #""preset": "agenda", "items": "events", "time": "starts_at", "row_title": "title""#),
        ("progress", #""preset": "progress", "value": "done", "total": 10, "label": "Done""#),
        ("files", #""preset": "media", "files": "attachments""#),
        ("quick", #""preset": "quick_action", "button": "Check now", "show": "summary""#),
        ("capture", #""preset": "capture", "fields": ["topic"], "button": "Research", "show": "summary""#),
    ]

    static let full: JSONValue = widgetJSON(
        #"""
        {"unread": 14, "flagged": 3, "delta": "+2", "price": 231.42, "done": 6,
         "summary": "## Today\nThree things need you.\n- Sign the lease\n- Reply to Dana\n- Pay the invoice\n\nEverything else can wait.",
         "emails": [
           {"subject": "Revised quote by Thursday?", "from": "Sender One", "received_at": "2026-12-02T08:10:00Z"},
           {"subject": "Two invoices waiting", "from": "Sender Two", "received_at": "2026-12-02T07:40:00Z"},
           {"subject": "Lunch?", "from": "Dana", "received_at": "2026-12-01T12:00:00Z"},
           {"subject": "Weekly report", "from": "Reports", "received_at": "2026-12-01T09:00:00Z"},
           {"subject": "A very long subject line that keeps going well past where any widget could show it all", "from": "Long", "received_at": "2026-11-30T09:00:00Z"},
           {"subject": "Sixth", "from": "Six", "received_at": "2026-11-29T09:00:00Z"},
           {"subject": "Seventh", "from": "Seven", "received_at": "2026-11-28T09:00:00Z"}],
         "folders": [
           {"name": "Work", "emails": [{"subject": "Quote"}, {"subject": "Invoices"}]},
           {"name": "Home", "emails": [{"subject": "Lunch?"}]}],
         "days": [{"day": "Mon", "count": 3}, {"day": "Tue", "count": 7}, {"day": "Wed", "count": 2},
                  {"day": "Thu", "count": 5}, {"day": "Fri", "count": 9}],
         "history": [{"date": "2026-11-26", "close": 226.1}, {"date": "2026-11-27", "close": 228.0},
                     {"date": "2026-11-30", "close": 229.3}, {"date": "2026-12-01", "close": 228.6},
                     {"date": "2026-12-02", "close": 231.42}],
         "events": [{"starts_at": "2026-12-02T09:00:00Z", "title": "Standup"}, {"starts_at": "2026-12-02T13:00:00Z", "title": "Design review"},
                    {"starts_at": "2026-12-02T16:30:00Z", "title": "1:1 with Dana"}],
         "attachments": ["Downloads/Lease.pdf", "Downloads/Photo.heic"]}
        """#)

    static let sparse: JSONValue = widgetJSON(
        #"""
        {"unread": 0, "done": 0, "summary": "Nothing new.", "emails": [{"subject": "Only one"}], "folders": [],
         "days": [{"day": "Mon", "count": 1}], "history": [{"date": "2026-12-02", "close": 10}], "events": [],
         "attachments": []}
        """#)

    static let empty: JSONValue = .object([:])

    static func widgets() throws -> [(String, WorkflowWidget)] {
        var out: [(String, WorkflowWidget)] = []
        for (name, fields) in presets {
            guard case .setWidget(let widget) = try WorkflowDraftOp.parse(widgetJSON(#"{"op": "set_widget", "title": "\#(name)", \#(fields)}"#))
            else { continue }
            out.append((name, widget))
        }
        for name in WidgetFixtures.names { out.append((name, try WidgetFixtures.widget(name))) }
        for name in BundledWorkflowContractTests.starterWidgetWorkflows {
            let widget = try #require(TeamSeeder.loadBundled(name)?.workflow?.widgets.first, "\(name)")
            out.append((name, widget))
        }
        return out
    }

    private func draw(_ widget: WorkflowWidget, size: WorkflowWidget.Size, output: JSONValue) -> CGImage? {
        let theme: ThemeProtocol = CustomizableTheme.light()
        let width: CGFloat = size == .half ? 320 : 660
        let context = WidgetContext(widget: widget, perform: { _ in }, locateFile: { _ in nil }, isPreview: true)
        let view = WidgetCappedContent(size: size, onOpenResult: {}) {
            WidgetRenderer(context: context, resolver: WidgetResolver(output: output))
        }
        .environment(\.widgetSize, size)
        .frame(width: width)
        .padding(16)
        .background(theme.surface.canvas)
        .environment(\.theme, theme)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        return renderer.cgImage
    }

    @Test func everyWidgetDrawsAtBothSizesOverAnyData() throws {
        let directory = ProcessInfo.processInfo.environment["WIDGET_RENDER_DIR"].map { URL(fileURLWithPath: $0) }
        for (name, widget) in try Self.widgets() {
            #expect(WidgetValidator.shapeIssues(widget).isEmpty, "\(name)")
            for size in WorkflowWidget.Size.allCases {
                for (dataName, output) in [("full", Self.full), ("sparse", Self.sparse), ("empty", Self.empty)] {
                    let data = name.contains("-") ? (dataName == "full" ? widget.sample ?? .null : dataName == "sparse" ? Self.sparse : Self.empty) : output
                    let image = try #require(draw(widget, size: size, output: data), "\(name) \(size) \(dataName)")
                    let cap = HomeWidgetLayout.contentCap(size)
                    #expect(CGFloat(image.height) <= cap + 32 + 60, "\(name) \(size) \(dataName): \(image.height) high")
                    if dataName == "full" { #expect(image.height > 40, "\(name) \(size) draws its data") }
                    if let directory {
                        let rep = NSBitmapImageRep(cgImage: image)
                        try rep.representation(using: .png, properties: [:])?
                            .write(to: directory.appendingPathComponent("\(name)-\(size.rawValue)-\(dataName).png"))
                    }
                }
            }
        }
    }
}
