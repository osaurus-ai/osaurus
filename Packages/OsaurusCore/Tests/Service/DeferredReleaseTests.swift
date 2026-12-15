//
//  DeferredReleaseTests.swift
//  OsaurusCoreTests
//
//  Regression coverage for APPLE-MACOS-48J: unloading the speech model must
//  not run the (multi-second) Core ML teardown on the main thread.
//

import Foundation
import Testing

@testable import OsaurusCore

private final class DeinitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _deinitOnMainThread: Bool?

    var deinitOnMainThread: Bool? { lock.withLock { _deinitOnMainThread } }

    func record(onMainThread: Bool) {
        lock.withLock { _deinitOnMainThread = onMainThread }
    }
}

private final class ExpensiveResource {
    let recorder: DeinitRecorder
    init(recorder: DeinitRecorder) { self.recorder = recorder }
    deinit { recorder.record(onMainThread: Thread.isMainThread) }
}

@Suite
struct DeferredReleaseTests {

    /// Creates the resource inside a helper so the test keeps no reference to it.
    private static func load(_ release: DeferredRelease, recorder: DeinitRecorder) {
        release.take(ExpensiveResource(recorder: recorder))
    }

    @MainActor
    @Test("object handed off from the main actor deallocates off the main thread")
    func deallocatesOffMainThread() async {
        let recorder = DeinitRecorder()
        let release = DeferredRelease()
        Self.load(release, recorder: recorder)

        #expect(recorder.deinitOnMainThread == nil)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            release.releaseInBackground { continuation.resume() }
        }

        #expect(recorder.deinitOnMainThread == false)
    }

    @Test("taking nil is a no-op")
    func takingNilIsNoOp() async {
        let release = DeferredRelease()
        let nothing: AnyObject? = nil
        release.take(nothing)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            release.releaseInBackground { continuation.resume() }
        }
    }
}
