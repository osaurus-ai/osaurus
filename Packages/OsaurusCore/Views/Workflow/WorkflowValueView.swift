//
//  WorkflowValueView.swift
//  osaurus
//
//  Structured workflow data as a person reads it, wherever a run's output
//  or a step's value is shown: a dated series of numbers as a line with
//  where it started and ended, a list of records as a short table, a list
//  of words as bullets, an object as labelled fields. A cut list or table
//  opens to every row with Show N more. In full, where a run's result is
//  read, records are a table with every column and value, sortable and
//  copyable. Raw JSON is behind Show Raw Data, at a capped height. Values
//  are shown as written, never localized.
//

import AppKit
import Charts
import SwiftUI

/// What a value is drawn as, decided apart from drawing so it can be tested.
indirect enum WorkflowValueShape: Equatable {
    struct Point: Equatable {
        let label: String
        let date: Date?
        let value: Double
    }

    struct Field: Equatable {
        let label: String
        let shape: WorkflowValueShape
    }

    case text(String)
    case bullets([String], more: Int)
    case table(headers: [String], rows: [[String]], more: Int)
    /// `name` is the number's field, `points` oldest first as given.
    case series(name: String, points: [Point])
    case fields([Field])
    /// Records in full: every column and value.
    case records(WorkflowRecordTable)
    case empty

    static let rowLimit = 5
    /// Rows once Show N more is pressed; past this, Show Raw Data has them.
    static let expandedRowLimit = 500
    /// Rows of a list in full before Show N more.
    static let fullRowLimit = 20
    static let columnLimit = 4
    static let fieldLimit = 8
    /// A series needs a few points to read as a trend.
    static let seriesMinimum = 3
    static let cellLength = 60

    /// `full` lays records out as a `WorkflowRecordTable` instead of a cut table.
    static func make(_ value: JSONValue, depth: Int = 0, rowLimit: Int = rowLimit, full: Bool = false)
        -> WorkflowValueShape
    {
        switch value {
        case .null: return .empty
        case .string(let text):
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .empty : .text(scalar(value))
        case .number, .bool: return .text(scalar(value))
        case .array(let items): return array(items, depth: depth, rowLimit: rowLimit, full: full)
        case .object(let fields): return object(fields, depth: depth, rowLimit: rowLimit, full: full)
        }
    }

    /// Whether a list or table anywhere in it was cut.
    var isCut: Bool {
        switch self {
        case .bullets(_, let more), .table(_, _, let more): return more > 0
        case .fields(let fields): return fields.contains { $0.shape.isCut }
        case .text, .series, .records, .empty: return false
        }
    }

    /// A one-line stand-in for a value too deep to lay out.
    static func summary(_ value: JSONValue) -> String {
        switch value {
        case .array(let items): return items.count == 1 ? L("1 item") : L("\(items.count) items")
        case .object(let fields): return fields.count == 1 ? L("1 field") : L("\(fields.count) fields")
        default: return scalar(value)
        }
    }

    private static func array(_ items: [JSONValue], depth: Int, rowLimit: Int, full: Bool) -> WorkflowValueShape {
        guard !items.isEmpty else { return .empty }
        if depth >= 2 { return .text(summary(.array(items))) }
        if items.allSatisfy(isScalar) {
            let shown = items.prefix(rowLimit).map(scalar)
            return .bullets(Array(shown), more: items.count - shown.count)
        }
        let records = items.compactMap(\.objectValue)
        if records.count == items.count, records.allSatisfy({ $0.values.allSatisfy(isScalar) }) {
            if let series = series(records) { return series }
            return full ? .records(WorkflowRecordTable(records: records)) : table(records, rowLimit: rowLimit)
        }
        let shown = items.prefix(rowLimit).map { WidgetDefaultShape.title($0) ?? summary($0) }
        return .bullets(Array(shown), more: items.count - shown.count)
    }

    private static func object(_ fields: [String: JSONValue], depth: Int, rowLimit: Int, full: Bool)
        -> WorkflowValueShape
    {
        if depth >= 2 { return .text(summary(.object(fields))) }
        let keys = ordered(Array(fields.keys))
        let shown = keys.prefix(fieldLimit).compactMap { key -> Field? in
            guard let value = fields[key] else { return nil }
            if let field = duration(key, value) { return field }
            let shape = make(value, depth: depth + 1, rowLimit: rowLimit, full: full)
            return shape == .empty ? nil : Field(label: WorkflowOutputLayout.humanize(key), shape: shape)
        }
        // Single values read as a header above the lists and tables.
        let simple = shown.filter { if case .text = $0.shape { true } else { false } }
        let rest = shown.filter { if case .text = $0.shape { false } else { true } }
        return shown.isEmpty ? .empty : .fields(simple + rest)
    }

    /// A number whose key names its unit, as a duration: `waited_seconds: 2`
    /// reads "Waited 2.0 s".
    private static func duration(_ key: String, _ value: JSONValue) -> Field? {
        guard let number = value.numberValue, number >= 0 else { return nil }
        let units: [(suffix: String, seconds: Double)] = [("_seconds", 1), ("_secs", 1), ("_ms", 0.001)]
        guard let unit = units.first(where: { key.hasSuffix($0.suffix) && key.count > $0.suffix.count }) else {
            return nil
        }
        let label = WorkflowOutputLayout.humanize(String(key.dropLast(unit.suffix.count)))
        return Field(label: label, shape: .text(WorkflowRunView.duration(number * unit.seconds)))
    }

    /// Records with exactly one date field and a number field: the first
    /// number field by name, else the first by order.
    private static func series(_ records: [[String: JSONValue]]) -> WorkflowValueShape? {
        guard records.count >= seriesMinimum else { return nil }
        let common = records.dropFirst().reduce(Set(records[0].keys)) { $0.intersection($1.keys) }
        let dateKeys = common.filter { key in
            records.allSatisfy { record in
                guard case .string(let text)? = record[key], text.contains("-") else { return false }
                return WidgetResolver.date(.string(text)) != nil
            }
        }
        let numberKeys = common.filter { key in records.allSatisfy { $0[key]?.numberValue != nil } }
        guard dateKeys.count == 1, let dateKey = dateKeys.first, !numberKeys.isEmpty else { return nil }
        let preferred = ["close", "value", "price", "amount", "total", "count"]
        let numberKey = preferred.first(where: numberKeys.contains) ?? numberKeys.sorted().first!
        let points = records.map { record in
            let label = record[dateKey]?.stringValue ?? ""
            return Point(label: label, date: WidgetResolver.date(.string(label)), value: record[numberKey]?.numberValue ?? 0)
        }
        return .series(name: WorkflowOutputLayout.humanize(numberKey), points: points)
    }

    private static func table(_ records: [[String: JSONValue]], rowLimit: Int) -> WorkflowValueShape {
        var keys: [String] = []
        for record in records {
            for key in ordered(Array(record.keys)) where !keys.contains(key) { keys.append(key) }
        }
        let columns = Array(keys.prefix(columnLimit))
        let rows = records.prefix(rowLimit).map { record in
            columns.map { key in record[key].map { cell(scalar($0)) } ?? "" }
        }
        return .table(headers: columns.map(WorkflowOutputLayout.humanize), rows: Array(rows), more: records.count - rows.count)
    }

    /// Name-like keys first, in `WidgetDefaultShape.titleFields` order, then
    /// the rest alphabetically.
    static func ordered(_ keys: [String]) -> [String] {
        let titles = WidgetDefaultShape.titleFields.filter(keys.contains)
        return titles + keys.filter { !titles.contains($0) }.sorted()
    }

    static func scalar(_ value: JSONValue) -> String {
        switch value {
        case .string(let text):
            if text.count >= 20, text.contains("T"), let date = WidgetResolver.date(value) {
                return date.formatted(date: .abbreviated, time: .shortened)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .number(let n): return n.formatted(.number)
        case .bool(let b): return b ? L("Yes") : L("No")
        case .null: return "—"
        default: return summary(value)
        }
    }

    private static func cell(_ text: String) -> String {
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
        return line.count > cellLength ? String(line.prefix(cellLength - 1)) + "…" : line
    }

    static func isScalar(_ value: JSONValue) -> Bool {
        switch value {
        case .array, .object: return false
        default: return true
        }
    }
}

/// A value drawn by its `WorkflowValueShape`, with Show Raw Data for
/// anything structured.
struct WorkflowValueView: View {
    let value: JSONValue
    /// The raw JSON's height before it scrolls; a long string's too.
    var maxHeight: CGFloat = 280
    /// Where a result is read: records in full and text uncut.
    var full = false

    @State private var showsRaw = false
    @State private var showsAll = false
    @Environment(\.theme) private var theme

    var body: some View {
        let cut = WorkflowValueShape.make(
            value, rowLimit: full ? WorkflowValueShape.fullRowLimit : WorkflowValueShape.rowLimit, full: full)
        VStack(alignment: .leading, spacing: theme.space.s8) {
            if showsRaw {
                WorkflowJSONText(text: value.prettyJSONString, maxHeight: maxHeight)
            } else if case .string(let text) = value {
                ScrollView {
                    WorkflowValueText(text: text.trimmingCharacters(in: .whitespacesAndNewlines))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: maxHeight)
                .fixedSize(horizontal: false, vertical: true)
            } else if showsAll {
                WorkflowValueShapeView(
                    shape: WorkflowValueShape.make(value, rowLimit: WorkflowValueShape.expandedRowLimit, full: full),
                    full: full)
            } else {
                WorkflowValueShapeView(shape: cut, onShowAll: { showsAll = true }, full: full)
            }
            if isStructured {
                HStack(spacing: theme.space.s12) {
                    if showsAll, !showsRaw, cut.isCut {
                        Button(L("Show Fewer")) { showsAll = false }
                    }
                    Button(showsRaw ? L("Show as Text") : L("Show Raw Data")) { showsRaw.toggle() }
                }
                .buttonStyle(.link)
                .textStyle(.footnote)
            }
        }
    }

    private var isStructured: Bool {
        switch value {
        case .array, .object: return true
        default: return false
        }
    }
}

struct WorkflowValueShapeView: View {
    let shape: WorkflowValueShape
    /// Shows every row; nil leaves "and N more" as text.
    var onShowAll: (() -> Void)?
    /// Text uncut, as `WorkflowValueView.full`.
    var full = false
    @Environment(\.theme) private var theme

    var body: some View {
        switch shape {
        case .empty:
            Text(verbatim: L("None"))
                .textStyle(.caption)
                .foregroundStyle(theme.text.tertiary)
        case .text(let text):
            WorkflowValueText(text: text, lineLimit: full ? nil : 6)
        case .bullets(let items, let more):
            VStack(alignment: .leading, spacing: theme.space.s4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: theme.space.s6) {
                        Text(verbatim: "•").foregroundStyle(theme.text.tertiary)
                        WorkflowValueText(text: item, lineLimit: full ? nil : 2)
                    }
                }
                moreLine(more)
            }
        case .table(let headers, let rows, let more):
            VStack(alignment: .leading, spacing: theme.space.s4) {
                WorkflowValueTable(headers: headers, rows: rows)
                moreLine(more)
            }
        case .series(let name, let points):
            WorkflowValueSeries(name: name, points: points)
        case .records(let table):
            WorkflowRecordTableView(table: table)
        case .fields(let fields):
            VStack(alignment: .leading, spacing: theme.space.s10) {
                ForEach(Array(fields.enumerated()), id: \.offset) { _, field in
                    fieldView(field)
                }
            }
        }
    }

    @ViewBuilder
    private func fieldView(_ field: WorkflowValueShape.Field) -> some View {
        if case .text(let text) = field.shape, text.count <= 40, !text.contains("\n") {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: field.label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                Spacer(minLength: theme.space.s8)
                Text(verbatim: text)
                    .textStyle(.caption, monospacedDigit: true, weight: 500)
                    .foregroundStyle(theme.text.primary)
                    .lineLimit(1)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)
        } else {
            VStack(alignment: .leading, spacing: theme.space.s4) {
                Text(verbatim: field.label)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.secondary)
                WorkflowValueShapeView(shape: field.shape, onShowAll: onShowAll, full: full)
            }
        }
    }

    @ViewBuilder
    private func moreLine(_ more: Int) -> some View {
        if more > 0 {
            if let onShowAll {
                Button(L("Show \(more) more"), action: onShowAll)
                    .buttonStyle(.link)
                    .textStyle(.caption)
            } else {
                Text(verbatim: L("and \(more) more"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
        }
    }
}

private struct WorkflowValueText: View {
    let text: String
    var lineLimit: Int?
    @Environment(\.theme) private var theme

    var body: some View {
        Text(verbatim: text)
            .textStyle(.caption)
            .foregroundStyle(theme.text.primary)
            .lineLimit(lineLimit)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Records as rows, the first column taking the room the rest leave.
private struct WorkflowValueTable: View {
    let headers: [String]
    let rows: [[String]]
    @Environment(\.theme) private var theme

    var body: some View {
        // Rows align on their centres: an empty cell has no baseline.
        Grid(alignment: .leading, horizontalSpacing: theme.space.s12, verticalSpacing: theme.space.s6) {
            GridRow {
                ForEach(Array(headers.enumerated()), id: \.offset) { index, header in
                    Text(verbatim: header)
                        .textStyle(.micro, weight: 600)
                        .foregroundStyle(theme.text.tertiary)
                        .lineLimit(1)
                        .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                }
            }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                        Text(verbatim: cell.isEmpty ? "—" : cell)
                            .textStyle(.caption, monospacedDigit: true)
                            .foregroundStyle(
                                cell.isEmpty ? theme.text.tertiary : index == 0 ? theme.text.primary : theme.text.secondary)
                            .lineLimit(1)
                            .textSelection(.enabled)
                            .frame(maxWidth: index == 0 ? .infinity : nil, alignment: .leading)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A dated series: the latest value, how far it moved since the first,
/// and the line between them.
private struct WorkflowValueSeries: View {
    let name: String
    let points: [WorkflowValueShape.Point]
    @Environment(\.theme) private var theme

    private struct Plotted: Identifiable {
        let id: Int
        let date: Date
        let value: Double
    }

    var body: some View {
        let first = points.first?.value ?? 0
        let last = points.last?.value ?? 0
        let change = last - first
        let percent = first != 0 ? change / abs(first) : nil
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack(alignment: .firstTextBaseline, spacing: theme.space.s8) {
                Text(verbatim: last.formatted(.number.precision(.fractionLength(0...2))))
                    .textStyle(.title, monospacedDigit: true, weight: 600)
                    .foregroundStyle(theme.text.primary)
                StatusChip(
                    chipText(change, percent: percent),
                    tone: change > 0 ? .success : change < 0 ? .error : .neutral,
                    icon: change > 0 ? "arrow.up.right" : change < 0 ? "arrow.down.right" : "arrow.right")
                Spacer(minLength: theme.space.s8)
                Text(verbatim: name)
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
            chart
            if let start = points.first, let end = points.last {
                Text(verbatim: L("\(points.count) points, \(label(start)) to \(label(end))"))
                    .textStyle(.caption)
                    .foregroundStyle(theme.text.tertiary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: accessibilitySummary(change: change, percent: percent)))
    }

    @ViewBuilder
    private var chart: some View {
        let plotted = points.enumerated().compactMap { index, point in
            point.date.map { Plotted(id: index, date: $0, value: point.value) }
        }
        let domain = WidgetChartAxis.yDomain(plotted.map(\.value), zeroBased: false) ?? 0...1
        Chart(plotted) { point in
            AreaMark(x: .value("date", point.date), yStart: .value("low", domain.lowerBound), yEnd: .value(name, point.value))
                .foregroundStyle(theme.dataInk(.blue).opacity(0.12))
                .interpolationMethod(.monotone)
            LineMark(x: .value("date", point.date), y: .value(name, point.value))
                .foregroundStyle(theme.dataInk(.blue))
                .interpolationMethod(.monotone)
        }
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(theme.border.subtle)
                AxisValueLabel {
                    Text(verbatim: value.as(Double.self).map { $0.formatted(.number.notation(.compactName)) } ?? "")
                        .textStyle(.micro, monospacedDigit: true)
                        .foregroundStyle(theme.text.tertiary)
                }
            }
        }
        .frame(height: theme.space.s64 + theme.space.s16)
    }

    /// A date-only value is a calendar day, not midnight in UTC, so it is
    /// shown in UTC; the year only when it is not this one.
    private func label(_ point: WorkflowValueShape.Point) -> String {
        guard let date = point.date else { return point.label }
        var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
        if !point.label.contains("T"), let utc = TimeZone(identifier: "UTC") { style.timeZone = utc }
        var calendar = Calendar.current
        calendar.timeZone = style.timeZone
        if calendar.component(.year, from: date) != calendar.component(.year, from: Date()) { style = style.year() }
        return date.formatted(style)
    }

    private func changeText(_ change: Double, percent: Double?) -> String {
        let amount = change.formatted(.number.precision(.fractionLength(0...2)).sign(strategy: .always()))
        guard let percent else { return amount }
        return "\(amount) (\(percent.formatted(.percent.precision(.fractionLength(1)).sign(strategy: .always()))))"
    }

    /// The move with its direction in words, so it is never told by color
    /// or arrow alone.
    private func chipText(_ change: Double, percent: Double?) -> String {
        if change == 0 { return L("No change") }
        let amount = changeText(abs(change), percent: percent.map(abs))
            .replacingOccurrences(of: "+", with: "")
        return change > 0 ? L("Up \(amount)") : L("Down \(amount)")
    }

    private func accessibilitySummary(change: Double, percent: Double?) -> String {
        guard let start = points.first, let end = points.last else { return name }
        return L(
            "\(name): \(end.value.formatted()) on \(label(end)), \(changeText(change, percent: percent)) since \(label(start)), \(points.count) points"
        )
    }
}

// MARK: - Records in full

/// Records as a table to read, sort and copy: every column, each value as
/// written, in the order given until a header sorts it.
struct WorkflowRecordTable: Equatable {
    let keys: [String]
    let titles: [String]
    let rows: [[JSONValue?]]
    /// Rows the records held; past `rowLimit` only Show Raw Data has them.
    let total: Int

    static let rowLimit = 500

    enum Link: Equatable {
        case file(URL)
        case web(URL)
    }

    init(records: [[String: JSONValue]]) {
        var keys: [String] = []
        for record in records {
            for key in WorkflowValueShape.ordered(Array(record.keys)) where !keys.contains(key) { keys.append(key) }
        }
        self.keys = keys
        titles = keys.map(WorkflowOutputLayout.humanize)
        rows = records.prefix(Self.rowLimit).map { record in keys.map { record[$0] } }
        total = records.count
    }

    /// Nil unless `value` is a list of flat records.
    init?(_ value: JSONValue) {
        guard case .array(let items) = value, !items.isEmpty else { return nil }
        let records = items.compactMap(\.objectValue)
        guard records.count == items.count, records.allSatisfy({ $0.values.allSatisfy(WorkflowValueShape.isScalar) })
        else { return nil }
        self.init(records: records)
    }

    /// A value as shown and copied; empty when there is none.
    static func text(_ value: JSONValue?) -> String {
        guard let value, value != .null else { return "" }
        return WorkflowValueShape.scalar(value)
    }

    /// Row indexes in `sort`'s order, blanks last either way; ties keep
    /// the order given.
    func order(_ sort: SettingsDataTableSort<Int>?) -> [Int] {
        let all = Array(rows.indices)
        guard let sort, keys.indices.contains(sort.key) else { return all }
        let column = sort.key
        return all.sorted { left, right in
            let a = Self.text(rows[left][column]), b = Self.text(rows[right][column])
            if a.isEmpty != b.isEmpty { return b.isEmpty }
            let result = a.isEmpty ? .orderedSame : Self.compare(rows[left][column]!, rows[right][column]!)
            if result == .orderedSame { return left < right }
            return (result == .orderedAscending) == sort.ascending
        }
    }

    /// Numbers by value, dates by time, the rest as Finder orders names.
    static func compare(_ a: JSONValue, _ b: JSONValue) -> ComparisonResult {
        if let x = a.numberValue, let y = b.numberValue {
            return x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
        }
        if case .string = a, case .string = b, let x = WidgetResolver.date(a), let y = WidgetResolver.date(b) {
            return x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
        }
        return text(a).localizedStandardCompare(text(b))
    }

    /// Tab-separated with a header line, which pastes into a spreadsheet
    /// as a table.
    func tsv(_ order: [Int]? = nil) -> String {
        ([Self.line(titles)] + (order ?? Array(rows.indices)).map(tsvRow)).joined(separator: "\n")
    }

    func tsvRow(_ row: Int) -> String {
        Self.line(rows[row].map(Self.text))
    }

    private static func line(_ cells: [String]) -> String {
        cells.map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
            .joined(separator: "\t")
    }

    /// A file on this Mac or a web page the value names.
    static func link(_ text: String) -> Link? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") {
            let path = (trimmed as NSString).expandingTildeInPath
            return FileManager.default.fileExists(atPath: path) ? .file(URL(fileURLWithPath: path)) : nil
        }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
            url.host != nil
        {
            return .web(url)
        }
        return nil
    }
}

/// A `WorkflowRecordTable` in full. Columns are as wide as their longest
/// value up to `wrapWidth`, wrapping past it, and the table scrolls sideways
/// when they don't fit. A header sorts; right-click a value to copy it, its
/// row or the table, or to show the file or open the page it names.
private struct WorkflowRecordTableView: View {
    let table: WorkflowRecordTable
    @State private var sort: SettingsDataTableSort<Int>?
    @State private var showsAll = false
    @State private var width: CGFloat = 0
    @State private var copied = false
    @State private var edges = Edges()
    @Environment(\.theme) private var theme

    static let wrapWidth: CGFloat = 280

    /// The sides with columns scrolled out of view.
    struct Edges: Equatable {
        var leading = false
        var trailing = false
    }

    var body: some View {
        let order = table.order(sort)
        let shown = showsAll ? order : Array(order.prefix(WorkflowValueShape.fullRowLimit))
        VStack(alignment: .leading, spacing: theme.space.s6) {
            ScrollView(.horizontal) {
                Grid(alignment: .topLeading, horizontalSpacing: theme.space.s16, verticalSpacing: theme.space.s0) {
                    GridRow {
                        ForEach(table.titles.indices, id: \.self) { header($0) }
                    }
                    Divider().gridCellUnsizedAxes(.horizontal)
                    ForEach(shown, id: \.self) { row in
                        GridRow {
                            ForEach(table.keys.indices, id: \.self) { column in
                                cell(row: row, column: column, order: order)
                            }
                        }
                        .accessibilityElement(children: .combine)
                        if row != shown.last { Divider().gridCellUnsizedAxes(.horizontal) }
                    }
                }
                .frame(minWidth: width, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .onScrollGeometryChange(for: Edges.self) { geo in
                Edges(
                    leading: geo.contentOffset.x > 1,
                    trailing: geo.contentOffset.x + geo.containerSize.width < geo.contentSize.width - 1)
            } action: { _, new in
                withAnimation(theme.motion.quick) { edges = new }
            }
            .mask {
                HStack(spacing: theme.space.s0) {
                    edgeFade(edges.leading, toward: .leading)
                    Rectangle()
                    edgeFade(edges.trailing, toward: .trailing)
                }
            }
            footer(order)
        }
    }

    /// Fades the side columns go out of view on, so the table reads as
    /// scrolling sideways.
    private func edgeFade(_ fading: Bool, toward end: Edge) -> some View {
        LinearGradient(
            colors: [.black, fading ? .clear : .black],
            startPoint: end == .leading ? .trailing : .leading,
            endPoint: end == .leading ? .leading : .trailing
        )
        .frame(width: theme.space.s32)
    }

    private func header(_ column: Int) -> some View {
        let title = table.titles[column]
        let active = sort?.key == column ? sort : nil
        return Button {
            withAnimation(theme.motion.quick) { sort = .next(after: sort, key: column, initialAscending: true) }
        } label: {
            HStack(spacing: theme.space.s4) {
                Text(verbatim: title)
                    .textStyle(.micro, weight: 600)
                    .foregroundStyle(active == nil ? theme.text.tertiary : theme.text.primary)
                    .lineLimit(1)
                if let active {
                    Image(systemName: active.ascending ? "chevron.up" : "chevron.down")
                        .glyphSize(.tiny, weight: .bold)
                        .foregroundStyle(theme.text.primary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, theme.space.s4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .help(L("Sort by \(title)"))
        .accessibilityLabel(Text(verbatim: L("Sort by \(title)")))
        .accessibilityValue(Text(verbatim: active.map { $0.ascending ? L("Ascending") : L("Descending") } ?? ""))
    }

    private func cell(row: Int, column: Int, order: [Int]) -> some View {
        let text = WorkflowRecordTable.text(table.rows[row][column])
        return WorkflowWrapToWidth(maxWidth: Self.wrapWidth) {
            Text(verbatim: text.isEmpty ? "—" : text)
                .textStyle(.caption, monospacedDigit: true)
                .foregroundStyle(
                    text.isEmpty ? theme.text.tertiary : column == 0 ? theme.text.primary : theme.text.secondary)
        }
        .padding(.vertical, theme.space.s6)
        .contentShape(Rectangle())
        .assignedContextMenu(chatMenu: false) {
            Button { Self.copy(text) } label: { Label(L("Copy"), systemImage: "doc.on.doc") }
                .disabled(text.isEmpty)
            Button { Self.copy(table.tsvRow(row)) } label: { Label(L("Copy Row"), systemImage: "text.alignleft") }
            Button { Self.copy(table.tsv(order)) } label: { Label(L("Copy Table"), systemImage: "tablecells") }
            switch WorkflowRecordTable.link(text) {
            case .file(let url)?:
                Divider()
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Label(L("Show in Finder"), systemImage: "folder")
                }
            case .web(let url)?:
                Divider()
                Button { NSWorkspace.shared.open(url) } label: { Label(L("Open Link"), systemImage: "safari") }
            case nil:
                EmptyView()
            }
        }
    }

    private func footer(_ order: [Int]) -> some View {
        HStack(spacing: theme.space.s12) {
            Text(verbatim: table.total == 1 ? L("1 row") : L("\(table.total) rows"))
                .foregroundStyle(theme.text.tertiary)
            if order.count > WorkflowValueShape.fullRowLimit {
                Button(showsAll ? L("Show Fewer") : L("Show \(order.count - WorkflowValueShape.fullRowLimit) more")) {
                    showsAll.toggle()
                }
            }
            if table.total > table.rows.count {
                Text(verbatim: L("The first \(table.rows.count) are here; Show Raw Data has every row."))
                    .foregroundStyle(theme.text.tertiary)
            }
            Spacer(minLength: theme.space.s8)
            Button(copied ? L("Copied") : L("Copy Table")) {
                Self.copy(table.tsv(order))
                withAnimation { copied = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { withAnimation { copied = false } }
            }
            .help(L("Copies it with tabs between columns, so it pastes into Numbers, Excel or Sheets as a table"))
        }
        .buttonStyle(.link)
        .textStyle(.caption)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Its content at its natural width up to `maxWidth`, wrapping past it.
private struct WorkflowWrapToWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let width = min(subview.sizeThatFits(.unspecified).width, maxWidth, proposal.width ?? .infinity)
        return subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
