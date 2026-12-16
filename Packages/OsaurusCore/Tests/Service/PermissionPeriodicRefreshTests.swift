//
//  PermissionPeriodicRefreshTests.swift
//  OsaurusCoreTests — Service
//
//  Permissions and Computer Use share one permission-refresh timer, started
//  in `onAppear` and stopped in `onDisappear`. On a page switch the incoming
//  page can appear before the outgoing one disappears; the outgoing page's
//  stop used to kill the timer, so the visible page never noticed an
//  Accessibility grant made in System Settings.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
@Suite("Permission periodic refresh", .serialized)
struct PermissionPeriodicRefreshTests {

    @Test("a page leaving after the next one appeared keeps the refresh running")
    func overlappingPagesKeepRefreshing() {
        let service = SystemPermissionService.shared

        service.startPeriodicRefresh()  // Permissions appears
        service.startPeriodicRefresh()  // Computer Use appears
        service.stopPeriodicRefresh()  // Permissions disappears
        #expect(service.isPeriodicRefreshActive)

        service.stopPeriodicRefresh()  // Computer Use disappears
        #expect(!service.isPeriodicRefreshActive)
    }

    @Test("an unbalanced stop does not leave a later start without a timer")
    func extraStopIsHarmless() {
        let service = SystemPermissionService.shared

        service.stopPeriodicRefresh()
        service.startPeriodicRefresh()
        #expect(service.isPeriodicRefreshActive)

        service.stopPeriodicRefresh()
        #expect(!service.isPeriodicRefreshActive)
    }
}
