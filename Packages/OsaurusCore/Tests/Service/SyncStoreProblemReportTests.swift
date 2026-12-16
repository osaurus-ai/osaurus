//
//  SyncStoreProblemReportTests.swift
//  OsaurusCoreTests
//
//  A sync store that didn't open, or databases set aside for a recovery
//  phrase, reach Sentry as error codes and counts only, grouped by code.
//

import Testing

@testable import OsaurusCore

struct SyncStoreProblemReportTests {
    @Test
    func aFailedOpenIsGroupedByItsErrorCode() {
        let event = CrashReportingService.makeSyncStoreProblemEvent(.openFailed(code: 113, afterNewerBuild: false))
        #expect(event.fingerprint == ["sync-store-problem", "open-failed", "113"])
        #expect(event.tags?["sync.problem"] == "open_failed")
        #expect(event.tags?["sync.error_code"] == "113")
        #expect(event.tags?["sync.after_newer_build"] == "no")
        #expect(event.message?.formatted == "Sync store failed to open: code 113")
    }

    @Test
    func anErrorThatIsntASyncErrorReadsAsOther() {
        let event = CrashReportingService.makeSyncStoreProblemEvent(.openFailed(code: nil, afterNewerBuild: true))
        #expect(event.fingerprint == ["sync-store-problem", "open-failed", "other"])
        #expect(event.tags?["sync.after_newer_build"] == "yes")
    }

    @Test
    func setAsideDatabasesCarryOnlyTheirCount() throws {
        let event = CrashReportingService.makeSyncStoreProblemEvent(.setAside(count: 2))
        #expect(event.fingerprint == ["sync-store-problem", "set-aside"])
        #expect(event.tags == ["sync.problem": "set_aside"])
        let context = try #require(event.context?["sync_set_aside"] as? [String: Any])
        #expect(context["databases"] as? Int == 2)
    }

    @Test
    func eachKindAndCodeIsReportedOncePerLaunch() {
        typealias Problem = CrashReportingService.SyncStoreProblem
        #expect(Problem.openFailed(code: 113, afterNewerBuild: false).reportKey
            == Problem.openFailed(code: 113, afterNewerBuild: true).reportKey)
        #expect(Problem.openFailed(code: 113, afterNewerBuild: false).reportKey
            != Problem.openFailed(code: 114, afterNewerBuild: false).reportKey)
        #expect(Problem.setAside(count: 1).reportKey == Problem.setAside(count: 3).reportKey)
    }
}
