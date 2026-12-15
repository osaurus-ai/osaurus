import Foundation
import Testing

@testable import OsaurusCore

@Suite("Download activity tracker")
struct DownloadActivityTrackerTests {
    @Test func startsListingWithNoRoute() {
        let activity = DownloadActivityTracker().activity
        #expect(activity.route == nil)
        #expect(activity.phase == .listingFiles)
        #expect(activity.fallbacks.isEmpty)
    }

    @Test func routeCombinesEveryFile() {
        var tracker = DownloadActivityTracker()
        tracker.plan(["a": .internet, "b": .internet], fallbacks: [])
        #expect(tracker.activity.route == .internet)

        tracker.plan(["a": .nearby(host: "Studio"), "b": .nearby(host: "air")], fallbacks: [])
        #expect(tracker.activity.route == .nearby(["air", "Studio"]))

        tracker.setRoute("b", .internet)
        #expect(tracker.activity.route == .mixed(["Studio"]))
    }

    @Test func skippedFilesLeaveTheRoute() {
        var tracker = DownloadActivityTracker()
        tracker.plan(["a": .nearby(host: "Studio"), "b": .internet], fallbacks: [])
        tracker.skipFile("b")
        #expect(tracker.activity.route == .nearby(["Studio"]))
    }

    @Test func movingBytesWinOverVerifyingAndWaiting() {
        var tracker = DownloadActivityTracker()
        tracker.plan(["a": .nearby(host: "Studio"), "b": .nearby(host: "Studio"), "c": .internet], fallbacks: [])
        #expect(tracker.activity.phase == .transferring)

        tracker.setFileStage("a", .waiting(host: "Studio"))
        #expect(tracker.activity.phase == .waitingForHost("Studio"))

        tracker.setFileStage("b", .verifying)
        #expect(tracker.activity.phase == .verifying)

        tracker.setFileStage("c", .transferring)
        #expect(tracker.activity.phase == .transferring)

        tracker.finishFile("c")
        tracker.finishFile("b")
        #expect(tracker.activity.phase == .waitingForHost("Studio"))
    }

    @Test func lateReportsForFinishedFilesAreIgnored() {
        var tracker = DownloadActivityTracker()
        tracker.plan(["a": .internet, "b": .internet], fallbacks: [])
        tracker.setFileStage("b", .verifying)
        tracker.finishFile("a")
        tracker.setFileStage("a", .transferring)
        #expect(tracker.activity.phase == .verifying)
    }

    @Test func stagesOutsideTransferDropFileStages() {
        var tracker = DownloadActivityTracker()
        tracker.setStage(.checkingFiles(done: 3, total: 11))
        #expect(tracker.activity.phase == .checkingFiles(done: 3, total: 11))

        tracker.plan(["a": .internet], fallbacks: [])
        tracker.setFileStage("a", .verifying)
        tracker.setStage(.finalizing)
        #expect(tracker.activity.phase == .finalizing)
        tracker.setStage(.transferring)
        #expect(tracker.activity.phase == .transferring)
    }

    @Test func fallbacksMergeByReason() {
        var tracker = DownloadActivityTracker()
        tracker.plan(
            ["a": .nearby(host: "Studio"), "b": .internet, "c": .internet],
            fallbacks: [.init(fileCount: 2, reason: .hostLacksFile(host: "Studio"))]
        )
        tracker.addFallback(.transferFailed(host: "Studio", message: "timed out"))
        tracker.addFallback(.transferFailed(host: "Studio", message: "timed out"))
        tracker.addFallback(.noChecksum, files: 0)
        #expect(
            tracker.activity.fallbacks == [
                .init(fileCount: 2, reason: .hostLacksFile(host: "Studio")),
                .init(fileCount: 2, reason: .transferFailed(host: "Studio", message: "timed out")),
            ]
        )

        tracker.plan(["a": .internet], fallbacks: [])
        #expect(tracker.activity.fallbacks.isEmpty)
    }

    @Test func nearbyStatesMapToFileStages() {
        typealias Stage = DownloadActivityTracker.FileStage
        #expect(Stage(.waitingForSlot, host: "Studio") == .waiting(host: "Studio"))
        #expect(Stage(.hostBusy, host: "Studio") == .waiting(host: "Studio"))
        #expect(Stage(.receiving, host: "Studio") == .transferring)
        #expect(Stage(.verifying, host: "Studio") == .verifying)
    }

    @Test func percentNeverReadsDoneEarly() {
        #expect(DownloadActivity.percent(0) == 0)
        #expect(DownloadActivity.percent(0.426) == 42)
        #expect(DownloadActivity.percent(0.996) == 99)
        #expect(DownloadActivity.percent(1) == 99)
        #expect(DownloadActivity.percent(1.2) == 99)
        #expect(DownloadActivity.percent(-0.1) == 0)
        #expect(DownloadActivity.percent(.nan) == 0)
        #expect(DownloadProgressText.percent(0.999) == "99%")
    }

    @Test func phaseLabelOnlyWhileBytesArentMoving() {
        func label(_ phase: DownloadActivity.Phase) -> String? {
            DownloadActivity(route: .internet, phase: phase).phaseLabel
        }
        #expect(label(.transferring) == nil)
        #expect(label(.checkingFiles(done: 3, total: 11)) == "Checking 3/11")
        #expect(label(.waitingForHost("Studio")) == "Waiting for Studio")
        #expect(label(.verifying) == "Verifying…")
        #expect(label(.finalizing) == "Finishing…")
    }

    @Test func fallbackNoteSaysWhy() {
        let activity = DownloadActivity(
            route: .mixed(["Studio"]),
            phase: .transferring,
            fallbacks: [.init(fileCount: 2, reason: .hostCopyDiffers(host: "Studio"))]
        )
        #expect(activity.fallbackNote?.contains("Studio's copy doesn't match the current version") == true)
        #expect(DownloadActivity(route: .nearby(["Studio"]), phase: .transferring).fallbackNote == nil)
    }

    @Test func resumeWordingIsNotRepairWording() {
        #expect(
            ModelDownloadService.repairScanMessage(remaining: 3, isResume: true, nearbyOnlyHost: nil)
                == "Downloading 3 remaining file(s)…"
        )
        #expect(
            ModelDownloadService.repairScanMessage(remaining: 3, isResume: false, nearbyOnlyHost: nil)
                == "Restoring 3 model file(s)…"
        )
        #expect(
            ModelDownloadService.repairScanMessage(remaining: 0, isResume: false, nearbyOnlyHost: "Studio")
                == "All model files match Studio's copy."
        )
    }
}
