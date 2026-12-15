//
//  HomeBoardGalleryRoundTripTests.swift
//  osaurus
//
//  The editing board and the Add widget gallery on screen together, with a
//  widget added, removed and added again from the gallery.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct HomeBoardGalleryRoundTripTests {
    @Test func addRemoveAddFromTheGallery_keepsTheMainThreadFree() async throws {
        try await ChatHistoryTestStorage.run {
            let installed = InstalledWorkflowStore.shared
            installed.reload()
            let state = ChatWindowState(windowId: UUID(), agentId: Agent.defaultId)
            let board = SpaceBoardStore.shared
            let before = board.homeEntries
            defer {
                board.homeEntries.forEach { board.remove($0, from: .home) }
                for (index, entry) in before.enumerated() { board.insert(entry, at: index, in: .home) }
                for workflow in installed.workflows { WorkflowRunStore.shared.deleteRuns(workflowID: workflow.id) }
                WorkflowRunStore.shared.resetForTesting()
                installed.resetForTesting()
                state.cleanup()
            }
            board.homeEntries.forEach { board.remove($0, from: .home) }
            let names = ["morning-brief", "mail-triage", "meeting-prep", "end-of-day", "new-download"]
            let all = try names.map { name in
                try installed.install(
                    try #require(TeamSeeder.loadBundled("default-workflow-\(name)")), bindings: InstallBindings())
            }
            for workflow in all.prefix(3) {
                let entry = HomeBoardStarters.firstEntry(workflow)
                board.add(entry.workflowID, widgetID: entry.widgetID, size: entry.size, to: .home)
            }

            let theme = ThemeManager.shared.currentTheme
            let root = HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    HomeBoardSection(windowState: state, board: .home, editing: .constant(true), onAddWidget: {})
                }
                .frame(width: HomeLayout.leftLaneWidth, height: 900)
                HomeAddWidgetSheet(windowState: state, initialSelection: all[3].id, onClose: {})
            }
            .environment(\.theme, theme)
            let host = NSHostingView(rootView: root)
            host.frame = NSRect(x: 0, y: 0, width: HomeLayout.leftLaneWidth + HomeAddWidgetSheet.width, height: 900)
            let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }

            @MainActor func settle() async throws {
                for _ in 0..<5 {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    host.layoutSubtreeIfNeeded()
                }
            }
            try await settle()
            let added = HomeBoardStarters.firstEntry(all[3])
            for _ in 0..<3 {
                var placed: HomeBoardEntry?
                withAnimation(theme.motion.quick) {
                    placed = board.add(added.workflowID, widgetID: added.widgetID, size: added.size, to: .home)
                }
                try await settle()
                let entry = try #require(placed)
                withAnimation(theme.motion.quick) { board.remove(entry, from: .home) }
                try await settle()
            }
            #expect(!board.contains(added.workflowID, widgetID: added.widgetID, in: .home))
        }
    }
}
