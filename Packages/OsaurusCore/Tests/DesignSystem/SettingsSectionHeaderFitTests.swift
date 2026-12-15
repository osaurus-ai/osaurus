//
//  SettingsSectionHeaderFitTests.swift
//  osaurusTests
//
//  A section header with buttons, rendered at three widths: the buttons sit
//  beside the title with labels, then as icons, then under the title, so
//  the title never breaks mid-word. Set `WORKFLOW_RENDER_DIR=/some/dir` to
//  also write each render as a PNG.
//

import AppKit
import Foundation
import SwiftUI
import Testing

@testable import OsaurusCore

@MainActor
@Suite(.serialized)
struct SettingsSectionHeaderFitTests {
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }

    private struct Header: View {
        @Environment(\.theme) private var theme

        var body: some View {
            SettingsSectionHeader(
                title: "Action Bar", caption: "4 custom",
                subtitle: "Quick prompts shown under the composer in a new chat."
            ) {
                HStack(spacing: theme.space.s8) {
                    SettingsButton(.tertiary, "Reset to Defaults", icon: "arrow.uturn.backward", size: .compact) {}
                    SettingsButton(.secondary, "Suggest Prompts", icon: "sparkles", size: .compact) {}
                    SettingsButton(.secondary, "Add Action", icon: "plus", size: .compact) {}
                }
            }
        }
    }

    /// Shaped like an agent's page header: avatar, name, a template chip,
    /// Share and the overflow menu.
    private struct PageHeader: View {
        var body: some View {
            SettingsPageHeader(
                title: "Planner",
                verbatimTitle: true,
                subtitle: "Calendar and reminders. Use for events, the schedule, availability, to-dos, and due dates.",
                verbatimSubtitle: true,
                subtitleLineLimit: 2,
                leading: { RoundedRectangle(cornerRadius: 12).frame(width: 48, height: 48) },
                status: { StatusChip("From the Planner template") },
                utilities: { SettingsIconButton("square.and.arrow.up", help: "Share Agent") {} },
                overflow: { Button(action: {}) { Text(verbatim: "Delete Agent…") } }
            )
        }
    }

    /// Renders the header `width` points wide and returns its height.
    private static func height(width: CGFloat) async throws -> CGFloat {
        try await height(of: Header(), width: width, name: "section-header")
    }

    private static func height<Content: View>(of content: Content, width: CGFloat, name: String) async throws
        -> CGFloat
    {
        let theme: ThemeProtocol = CustomizableTheme.dark()
        let root = content
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .background(theme.surface.canvas)
            .environment(\.theme, theme)
        let host = NSHostingView(rootView: root)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        let window = KeyWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        // The header settles over a few passes as it measures each form.
        for _ in 0 ..< 4 {
            try await Task.sleep(nanoseconds: 250_000_000)
            host.frame.size = NSSize(width: width, height: host.fittingSize.height)
            host.layoutSubtreeIfNeeded()
        }
        if let dir = ProcessInfo.processInfo.environment["WORKFLOW_RENDER_DIR"],
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)
        {
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(Int(width)).png"))
        }
        return host.fittingSize.height
    }

    /// Multi-button section headers without an explicit `HStack`, matching
    /// real call sites like Memory → Profile ("About You") and Diagnostics ("Pipeline").
    private struct AboutYouSection: View {
        var body: some View {
            SettingsSection(title: "About You") {
                SettingsButton(.secondary, "Distill pending", icon: "wand.and.stars", size: .compact) {}
                SettingsButton(.secondary, "Sync", icon: "arrow.triangle.2.circlepath", size: .compact) {}
                SettingsButton(.secondary, "Edit", icon: "pencil", size: .compact) {}
            } content: {
                Text(verbatim: "Identity summary preview")
                    .font(SettingsFont.body)
            }
        }
    }

    private struct PipelineSection: View {
        var body: some View {
            SettingsSection(title: "Pipeline") {
                SettingsButton(.secondary, "Backfill history", icon: "tray.and.arrow.down", size: .compact) {}
                SettingsButton(.secondary, "Test buffer", icon: "syringe", size: .compact) {}
            } content: {
                Text(verbatim: "Pipeline status preview")
                    .font(SettingsFont.body)
            }
        }
    }

    private struct MultiChildHeaderOnly: View {
        var body: some View {
            SettingsSectionHeader(title: "About You") {
                SettingsButton(.secondary, "Distill pending", icon: "wand.and.stars", size: .compact) {}
                SettingsButton(.secondary, "Sync", icon: "arrow.triangle.2.circlepath", size: .compact) {}
                SettingsButton(.secondary, "Edit", icon: "pencil", size: .compact) {}
            }
        }
    }

    @Test func buttons_collapseThenStack_asThePageNarrows() async throws {
        let wide = try await Self.height(width: 640)
        let iconsBeside = try await Self.height(width: 360)
        let stacked = try await Self.height(width: 240)
        // Beside the title (labels or icons) the header keeps the title's two lines.
        #expect(abs(wide - iconsBeside) < 4)
        // Under the title it gains a row.
        #expect(stacked > wide + 16)
    }

    @Test func multiChildAccessoryWithoutHStack_staysHorizontalOnWidePage() async throws {
        let headerHeight = try await Self.height(of: MultiChildHeaderOnly(), width: 640, name: "about-you-header")
        // Three buttons stacked vertically would exceed ~84pt; horizontal single row stays under 45pt.
        #expect(headerHeight < 48, "Multi-child accessory stacked vertically (\(headerHeight)pt)")

        // Also render the full Memory sections (About You & Pipeline) for visual snapshot verification.
        let aboutHeight = try await Self.height(of: AboutYouSection(), width: 640, name: "memory-about-you")
        let pipelineHeight = try await Self.height(of: PipelineSection(), width: 640, name: "memory-pipeline")
        #expect(aboutHeight < 120)
        #expect(pipelineHeight < 120)
    }

    @Test func pageActions_moveUnderTheTitle_onANarrowPage() async throws {
        let wide = try await Self.height(of: PageHeader(), width: 900, name: "page-header")
        let narrow = try await Self.height(of: PageHeader(), width: 420, name: "page-header")
        #expect(narrow > wide + 16)
    }
}
