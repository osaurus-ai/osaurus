//
//  NativeMarkdownTableViewLayoutTests.swift
//  osaurusTests
//
//  Table cells are positioned by frame. These tests pin that an outside
//  frame change (e.g. an Auto Layout pass when the window changes key state)
//  is undone by the next `layout()` without re-measuring any row, and that
//  the cells never take part in Auto Layout.
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite(.serialized)
@MainActor
struct NativeMarkdownTableViewLayoutTests {

    private let headers = ["Name", "Description", "Value"]
    private let rows = [
        ["alpha", "first row with enough text to wrap onto a second line", "1"],
        ["beta", "second", "22"],
        ["gamma", "third row **bold**", "333"],
    ]

    private func makeTable(width: CGFloat) -> NativeMarkdownTableView {
        let table = NativeMarkdownTableView(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        table.configure(headers: headers, rows: rows, width: width, theme: CustomizableTheme.light())
        table.layout()
        return table
    }

    private func cells(_ table: NativeMarkdownTableView) -> [CellTextView] {
        table.subviews.compactMap { $0 as? CellTextView }
    }

    @Test func layoutRestoresCellFramesWithoutRemeasuring() {
        let table = makeTable(width: 400)
        let expected = cells(table).map(\.frame)
        let measured = table.measuredRowCount
        #expect(expected.count == 12)
        #expect(expected.allSatisfy { $0.width > 0 && $0.height > 0 })

        for cell in cells(table) { cell.frame = .zero }
        table.layout()

        #expect(cells(table).map(\.frame) == expected)
        #expect(table.measuredRowCount == measured)
    }

    @Test func widthChangeStillRemeasures() {
        let table = makeTable(width: 400)
        let before = cells(table).map(\.frame)
        let measured = table.measuredRowCount

        table.frame.size.width = 600
        table.layout()

        #expect(table.measuredRowCount > measured)
        #expect(cells(table).map(\.frame) != before)
    }

    @Test func cellsAreFrameBasedAndUnambiguousInAWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        window.contentView = content

        let table = NativeMarkdownTableView(frame: .zero)
        content.addSubview(table)
        NSLayoutConstraint.activate([
            table.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            table.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            table.topAnchor.constraint(equalTo: content.topAnchor),
        ])
        table.configure(headers: headers, rows: rows, width: 400, theme: CustomizableTheme.light())
        content.layoutSubtreeIfNeeded()
        let expected = cells(table).map(\.frame)

        for cell in cells(table) {
            #expect(cell.translatesAutoresizingMaskIntoConstraints)
            #expect(!cell.hasAmbiguousLayout)
        }

        table.needsUpdateConstraints = true
        table.needsLayout = true
        content.layoutSubtreeIfNeeded()
        #expect(cells(table).map(\.frame) == expected)
    }
}
