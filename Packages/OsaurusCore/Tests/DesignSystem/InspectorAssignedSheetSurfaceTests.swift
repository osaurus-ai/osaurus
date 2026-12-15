//
//  InspectorAssignedSheetSurfaceTests.swift
//  osaurusTests
//
//  The sheet restyle must leave the window a sheet. `isSheet` is the
//  `.docModalWindow` style bit, and AppKit asserts `documentWindow != nil`
//  when it positions a sheet over a full-screen window; the restyle runs
//  from `didBecomeKey`, which AppKit posts in the middle of `beginSheet`.
//

import AppKit
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct InspectorAssignedSheetSurfaceTests {
    private final class SheetWindow: NSWindow {}

    @Test func restyledMaskKeepsTheSheetBit() {
        let restyled = InspectorAssignedSheetSurface.SheetSurfaceMarker.restyledMask(
            from: [.titled, .docModalWindow, .fullSizeContentView])
        #expect(restyled == [.borderless, .resizable, .docModalWindow])
        #expect(InspectorAssignedSheetSurface.SheetSurfaceMarker.restyledMask(from: [.titled]) == [.resizable])
    }

    @Test func attachedSheetStaysASheetAndGetsItsStyleBack() throws {
        _ = NSApplication.shared
        let parent = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        parent.orderFrontRegardless()
        defer { parent.close() }

        let sheet = SheetWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let marker = InspectorAssignedSheetSurface.SheetSurfaceMarker()
        marker.radius = 16
        sheet.contentView?.addSubview(marker)
        // Captured before `beginSheet`: when the app is active the sheet
        // becomes key inside it, and the restyle has already run on return.
        let original = sheet.styleMask.union(.docModalWindow)

        parent.beginSheet(sheet) { _ in }
        defer { parent.endSheet(sheet) }
        #expect(sheet.isSheet)

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: sheet)
        #expect(!sheet.styleMask.contains(.titled), "the restyle ran")
        #expect(sheet.isSheet)
        #expect(sheet.sheetParent === parent)

        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        #expect(sheet.isSheet)

        marker.restoreSurface()
        #expect(sheet.styleMask == original)
        marker.stopObserving()
    }
}
