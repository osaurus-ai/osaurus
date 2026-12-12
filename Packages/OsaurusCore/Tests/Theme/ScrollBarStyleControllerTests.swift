//
//  ScrollBarStyleControllerTests.swift
//  osaurus
//

import AppKit
import Foundation
import Testing

@testable import OsaurusCore

@Suite("Scroll bar style")
@MainActor
struct ScrollBarStyleControllerTests {
    private func isolatedDefaults() -> UserDefaults {
        let name = "ScrollBarStyleControllerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func macOSAlwaysWinsOverEveryChoice() {
        for choice in ThemeScrollBars.allCases {
            #expect(ScrollBarStyleController.effective(choice, systemAlwaysShows: true) == .system)
            #expect(ScrollBarStyleController.effective(choice, systemAlwaysShows: false) == choice)
        }
    }

    @Test func onlyFollowMacOSLeavesTheLaunchValueToMacOS() {
        #expect(ScrollBarStyleController.launchValue(for: .system) == nil)
        #expect(ScrollBarStyleController.launchValue(for: .whenScrolling) == "WhenScrolling")
        #expect(ScrollBarStyleController.launchValue(for: .minimal) == "WhenScrolling")
    }

    @Test func applyWritesTheAppDomainValueAndFollowMacOSRemovesIt() {
        let name = "ScrollBarStyleControllerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let controller = ScrollBarStyleController(defaults: defaults)
        let systemAlways = ScrollBarStyleController.systemAlwaysShows()
        // Only the suite's own domain: reads fall through to the process's
        // and the global domain, which other suites and macOS also write.
        func written() -> String? {
            defaults.persistentDomain(forName: name)?[ScrollBarStyleController.defaultsKey] as? String
        }

        controller.apply(.minimal)
        #expect(written() == (systemAlways ? nil : "WhenScrolling"))

        controller.apply(.system)
        #expect(written() == nil)
    }

    @Test func minimalThinsAScrollViewAndAnotherChoiceRestoresIt() {
        guard !ScrollBarStyleController.systemAlwaysShows() else { return }
        let controller = ScrollBarStyleController(defaults: isolatedDefaults())
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .legacy

        controller.apply(.minimal)
        controller.style(scrollView)
        #expect(scrollView.scrollerStyle == .overlay)
        #expect(scrollView.verticalScroller?.controlSize == .small)
        #expect(scrollView.verticalScroller?.alphaValue == ScrollBarStyleController.minimalAlpha)

        controller.apply(.system)
        controller.style(scrollView)
        #expect(scrollView.scrollerStyle == NSScroller.preferredScrollerStyle)
        #expect(scrollView.verticalScroller?.controlSize == .regular)
        #expect(scrollView.verticalScroller?.alphaValue == 1)
    }

    @Test func followMacOSLeavesAViewThatChoseOverlayAlone() {
        let controller = ScrollBarStyleController(defaults: isolatedDefaults())
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        scrollView.scrollerStyle = .overlay

        controller.apply(.system)
        controller.style(scrollView)
        #expect(scrollView.scrollerStyle == .overlay)
    }

    @Test func gutterIsTheWidthTheScrollBarTakes() {
        #expect(SettingsScrollerGutter().width == 0)
        #expect(SettingsScrollerGutter(viewportWidth: 800, contentWidth: 800).width == 0)
        #expect(SettingsScrollerGutter(viewportWidth: 800, contentWidth: 785).width == 15)
        #expect(SettingsScrollerGutter(viewportWidth: 800, contentWidth: 0).width == 0)
    }
}

@Suite("Settings sidebar re-click", .serialized)
@MainActor
struct SettingsSidebarReselectTests {
    @Test func clickingThePageOnScreenRestartsIt() {
        let manager = ManagementStateManager.shared
        let original = manager.selectedTab
        defer { manager.jump(to: original) }

        manager.jump(to: .memory)
        let before = manager.pageRestarts
        manager.selectFromSidebar(.memory)
        #expect(manager.pageRestarts == before + 1)
        #expect(manager.selectedTab == .memory)
    }

    @Test func clickingAnotherPageDoesNotCountAsARestart() {
        let manager = ManagementStateManager.shared
        let original = manager.selectedTab
        defer { manager.jump(to: original) }

        manager.jump(to: .memory)
        let before = manager.pageRestarts
        manager.selectFromSidebar(.voice)
        #expect(manager.pageRestarts == before)
        #expect(manager.selectedTab == .voice)
    }
}
