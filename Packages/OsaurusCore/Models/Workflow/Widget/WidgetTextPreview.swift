//
//  WidgetTextPreview.swift
//  osaurus
//
//  What a widget shows, as text, one line per component it draws, read
//  against the latest test output or the widget's `sample`. The Architect
//  reads it in `widget_preview` to see what the person will see: a path
//  written as plain text shows up as the path, an empty value as
//  "(empty)".
//

import Foundation

public enum WidgetTextPreview {
    /// The lines for `widget` read against `output`, at most `limit`.
    public static func lines(_ widget: WorkflowWidget, output: JSONValue?, limit: Int = 24) -> [String] {
        let resolver = WidgetResolver(output: output)
        var byID: [String: WidgetComponent] = [:]
        for component in widget.components where byID[component.id] == nil { byID[component.id] = component }
        var out: [String] = []
        var visiting = Set<String>()

        func shown(_ value: JSONValue?, _ r: WidgetResolver) -> String {
            let text = r.text(value).replacingOccurrences(of: "\n", with: " ")
            guard !text.isEmpty else { return "(empty)" }
            return text.count > 80 ? String(text.prefix(79)) + "…" : text
        }
        func visit(_ id: String, _ r: WidgetResolver, depth: Int) {
            guard out.count < limit, depth <= WorkflowWidget.maximumDepth + 1, let c = byID[id],
                visiting.insert(id).inserted
            else { return }
            defer { visiting.remove(id) }
            let indent = String(repeating: "  ", count: max(0, depth - 1))
            func line(_ text: String) { if out.count < limit { out.append(indent + text) } }
            if let visible = c["visible"], !r.isVisible(visible) {
                line("\(c.component) \(c.id): hidden")
                return
            }
            switch c.component {
            case "Column", "Row", "Grid", "Section", "List":
                if let heading = c["heading"] { line("Section: \(shown(heading, r))") }
                switch c.children {
                case .ids(let list)?:
                    for child in list { visit(child, r, depth: depth + (c.component == "Section" ? 1 : 0)) }
                case .template(let path, let child)?:
                    let rows = r.array(atPath: path) ?? []
                    let cap = min(c.int("limit") ?? WorkflowWidget.maximumRows, WorkflowWidget.maximumRows)
                    if rows.isEmpty {
                        line("\(c.component): no rows at `\(path)`" + (c.string("empty_text").map { "; shows \"\($0)\"" } ?? ""))
                    } else {
                        line("\(c.component): \(min(rows.count, cap)) of \(rows.count) rows from `\(path)`")
                        for row in rows.prefix(min(cap, 3)) { visit(child, r.reading(row), depth: depth + 1) }
                    }
                case nil:
                    break
                }
            case "Text", "Markdown", "Tag":
                line("\(c.component): \(shown(c["text"], r))")
            case "Stat":
                // As the stat is drawn: a percent of 12.5 reads 1,250%.
                let format = c["format"]?.stringValue
                let currency = r.text(c["currency"])
                let value = WidgetStatFormat.value(
                    r.resolve(c["value"]), format: format, currency: currency.isEmpty ? nil : currency, resolver: r)
                var parts = [value.isEmpty ? "(empty)" : value]
                if let label = c["label"] { parts.insert(shown(label, r), at: 0) }
                if let change = c["change"] {
                    let text = WidgetStatFormat.change(r.resolve(change), format: format, resolver: r)
                    parts.append("change \(text.isEmpty ? "(empty)" : text)")
                }
                line("Stat: " + parts.joined(separator: " · "))
            case "KeyValue":
                if case .array(let pairs)? = c["items"] {
                    let text = pairs.compactMap(\.objectValue).map { "\(shown($0["label"], r)): \(shown($0["value"], r))" }
                    line("KeyValue: " + text.joined(separator: "; "))
                } else if case .object(let o)? = c["items"], let path = o["path"]?.stringValue {
                    let rows = r.array(atPath: path) ?? []
                    let text = rows.prefix(3).map { "\(shown(o["label"], r.reading($0))): \(shown(o["value"], r.reading($0)))" }
                    line("KeyValue: \(rows.count) pairs from `\(path)`" + (text.isEmpty ? "" : "; " + text.joined(separator: "; ")))
                }
            case "Table":
                let path = c.string("rows") ?? ""
                let rows = r.array(atPath: path) ?? []
                let titles = (c["columns"]?.arrayValue ?? []).compactMap { $0.objectValue?["title"]?.stringValue }
                line("Table: \(rows.count) rows from `\(path)`, columns \(titles.joined(separator: ", "))")
                if let first = rows.first {
                    let cells = (c["columns"]?.arrayValue ?? []).map { shown($0.objectValue?["value"], r.reading(first)) }
                    line("  first row: " + cells.joined(separator: " | "))
                }
            case "Chart":
                let rows: [JSONValue]
                let source: String
                if c.string("over") == "runs" {
                    rows = r.runs
                    source = "earlier runs"
                } else {
                    source = "`\(c.string("data") ?? "")`"
                    rows = r.array(atPath: c.string("data") ?? "") ?? []
                }
                var text = "Chart \(c.string("kind") ?? ""): \(rows.count) points from \(source)"
                for series in c["series"]?.arrayValue ?? [] {
                    guard let field = series.objectValue?["value"]?.stringValue else { continue }
                    let values = rows.compactMap { WidgetResolver.number($0.value(atPointer: field)) }
                    if let low = values.min(), let high = values.max() {
                        text += "; \(field) \(r.display(.number(low)))–\(r.display(.number(high)))"
                    } else {
                        text += "; \(field) has no numbers"
                    }
                }
                line(text)
            case "Progress":
                line("Progress: \(shown(c["value"], r))" + (c["total"].map { " of \(shown($0, r))" } ?? ""))
            case "Timeline":
                let path = c.string("items") ?? ""
                let rows = r.array(atPath: path) ?? []
                line("Timeline: \(rows.count) entries from `\(path)`")
                for row in rows.prefix(3) {
                    let ir = r.reading(row)
                    // As the row is drawn: the time formatted, then the
                    // title, then the detail under it.
                    let time = ir.timelineTime(c["time"])
                    let detail = c["detail"].map { " · \(shown($0, ir))" } ?? ""
                    line("  \(time.isEmpty ? "(empty)" : time) \(shown(c["title"], ir))\(detail)")
                }
            case "Item":
                var parts = [shown(c["title"], r)]
                if let detail = c["detail"] { parts.append(shown(detail, r)) }
                if let meta = c["meta"] { parts.append(shown(meta, r)) }
                line("Item: " + parts.joined(separator: " · "))
            case "Button", "Link":
                line("\(c.component): \(shown(c["label"], r))")
            case "Image", "FileChip":
                line("\(c.component): \(shown(c["file"], r))")
            case "Avatar":
                line("Avatar: \(c.string("agent") ?? shown(c["name"], r))")
            case "Icon":
                line("Icon: \(c.string("name") ?? "")")
            default:
                break
            }
        }
        visit(WorkflowWidget.rootID, resolver, depth: 1)
        return out
    }
}
