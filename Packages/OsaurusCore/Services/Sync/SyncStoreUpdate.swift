//
//  SyncStoreUpdate.swift
//  osaurus
//
//  The one-time update of how synced chats are stored, as the person sees it:
//  how far it is, how it ended, and the numbers a report about it carries. The
//  core makes a copy first and puts it back if anything goes wrong; this only
//  says so. `SyncService` runs it as part of opening.
//

import Foundation
import OsaurusSync

@MainActor
final class SyncStoreUpdate: ObservableObject {
    static let shared = SyncStoreUpdate()

    enum Step: Int, CaseIterable, Sendable {
        case backingUp, updating, checking

        init(_ stage: UpdateStage) {
            switch stage {
            case .backingUp: self = .backingUp
            case .updating: self = .updating
            case .checking: self = .checking
            }
        }
    }

    /// Why the chats are still in the old format.
    struct Failure: Equatable, Sendable {
        /// Where it stopped, as the core names it.
        var step: String
        var cause: UInt32
        /// The chats are back as they were. False while that isn't done yet; the next try goes on with it.
        var restored: Bool
        /// The chats can be read here in the meantime.
        var canRead: Bool

        /// It didn't fail: the person went back to the earlier version.
        var wentBack: Bool { step == "went_back" }
    }

    enum State: Equatable, Sendable {
        case none
        /// `fraction` is how much of the step is done, if that is known.
        case running(Step, fraction: Double?)
        /// `keptUntil` is for an account that can go back to the copy. `startOver`: the account is from an earlier
        /// beta, and doesn't sync until the person starts over.
        case done(keptUntil: Date?, startOver: Bool = false)
        /// There is no room for the copy, so nothing was changed.
        case noRoom(needed: UInt64, free: UInt64, canRead: Bool)
        case failed(Failure)
    }

    @Published private(set) var state: State = .none
    /// What a report about it says (`SupportReportExtras`).
    private(set) var report: Report?

    /// How an update ended that went through. An account on version 2 can't go back, so its copy isn't mentioned.
    nonisolated static func done(backupExpiresMs: UInt64?, isVersion2: Bool, needsReset: Bool) -> State {
        let keptUntil = isVersion2 ? nil : backupExpiresMs.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        return .done(keptUntil: keptUntil, startOver: needsReset)
    }

    /// The chats can be read and not written: they wait for the update.
    var isWaiting: Bool {
        switch state {
        case .failed, .noRoom: true
        case .none, .running, .done: false
        }
    }

    /// What the composer says while `isWaiting`.
    var readOnlyNotice: String { Self.readOnlyNotice(state) }

    nonisolated static func readOnlyNotice(_ state: State) -> String {
        if case .failed(let failure) = state, failure.wentBack {
            return L("You went back to an earlier version. You can read your chats here, but not write.")
        }
        return L("The update of your chats didn't finish. You can read them here, but not write.")
    }

    /// Whether `next` opens the window by itself: when an update starts, and when one didn't go through.
    nonisolated static func opensWindow(from old: State, to next: State) -> Bool {
        switch (old, next) {
        case (.running, .running): false
        case (_, .running): true
        case (.failed(let a), .failed(let b)): a != b
        case (_, .failed), (_, .noRoom): true
        default: false
        }
    }

    func set(_ next: State, report: Report? = nil) {
        if let report { self.report = report }
        guard state != next else { return }
        let old = state
        let opens = Self.opensWindow(from: old, to: next)
        state = next
        if opens, !RuntimeEnvironment.isUnderTests { SyncUpdateWindow.show() }
        if !RuntimeEnvironment.isUnderTests { count(old: old) }
    }

    /// For the opt-in usage counts: once for each update that ran, not for a start that only finds an old failure.
    private func count(old: State) {
        guard case .running = old, let report else { return }
        switch state {
        case .none, .running: break
        case .done: FeatureTelemetry.syncStoreUpdate(outcome: report.result, restored: nil)
        case .noRoom: FeatureTelemetry.syncStoreUpdate(outcome: report.result, restored: true)
        case .failed(let failure): FeatureTelemetry.syncStoreUpdate(outcome: report.result, restored: failure.restored)
        }
    }

    /// From any thread, in order.
    nonisolated static func post(_ state: State, report: Report? = nil) {
        DispatchQueue.main.async { MainActor.assumeIsolated { shared.set(state, report: report) } }
    }

    #if DEBUG
        func _resetForTesting() {
            state = .none
            report = nil
        }
    #endif

    /// Versions, sizes, times and codes. No names, ids, paths or text.
    struct Report: Equatable, Sendable {
        var from: UInt32
        var to: UInt32
        var result: String
        var step: String?
        var cause: UInt32?
        var restored: Bool?
        var seconds: Double?
        var storeBytes: UInt64
        var freeBytes: UInt64?
        var neededBytes: UInt64
        /// Conversations missing from the list after the update, and ones that couldn't be prepared for reading.
        var fewerListed: UInt64?
        var failedViews: UInt64?
        /// The build that ran before this one.
        var previousBuild: String?

        init(_ needed: UpdateNeeded, result: String) {
            from = needed.from
            to = needed.to
            self.result = result
            storeBytes = needed.storeBytes
            freeBytes = needed.freeBytes
            neededBytes = needed.neededBytes
        }

        var json: JSONValue {
            var object: [String: JSONValue] = [
                "from_version": .number(Double(from)), "to_version": .number(Double(to)), "result": .string(result),
                "store_bytes": .number(Double(storeBytes)), "needed_bytes": .number(Double(neededBytes)),
            ]
            if let step { object["step"] = .string(step) }
            if let cause { object["error_code"] = .number(Double(cause)) }
            if let restored { object["restored"] = .bool(restored) }
            if let seconds { object["seconds"] = .number((seconds * 10).rounded() / 10) }
            if let freeBytes { object["free_bytes"] = .number(Double(freeBytes)) }
            if let fewerListed { object["fewer_listed"] = .number(Double(fewerListed)) }
            if let failedViews { object["failed_views"] = .number(Double(failedViews)) }
            if let previousBuild { object["previous_build"] = .string(previousBuild) }
            return .object(object)
        }
    }
}

/// Passes on the core's progress when the step or the whole percent changes: it is told far more often.
final class SyncUpdateProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (SyncStoreUpdate.Step, Int)?
    private let post: @Sendable (SyncStoreUpdate.State) -> Void

    init(post: @escaping @Sendable (SyncStoreUpdate.State) -> Void = { SyncStoreUpdate.post($0) }) {
        self.post = post
    }

    func report(_ stage: UpdateStage, _ done: UInt64, _ total: UInt64) {
        let step = SyncStoreUpdate.Step(stage)
        let fraction = total > 0 ? min(1, Double(done) / Double(total)) : nil
        let percent = fraction.map { Int($0 * 100) } ?? -1
        let changed = lock.withLock {
            guard last?.0 != step || last?.1 != percent else { return false }
            last = (step, percent)
            return true
        }
        if changed { post(.running(step, fraction: fraction)) }
    }
}
