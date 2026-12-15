//
//  ModelResidencyWakeObserver.swift
//  osaurus
//
//  Applies time spent asleep to model idle deadlines.
//

import AppKit
import os

/// On wake, fires idle unloads whose deadline passed while the Mac slept.
///
/// Idle timers sleep on a task, and that task does not advance during system
/// sleep, so a 1-hour Idle Limit could otherwise survive an overnight sleep.
/// Wake needs no sleep hold, so the observer never blocks the main thread.
@MainActor
final class ModelResidencyWakeObserver {
    static let shared = ModelResidencyWakeObserver()

    private static let log = Logger(subsystem: "com.dinoki.osaurus", category: "ModelResidency")
    private var observer: NSObjectProtocol?

    private init() {}

    /// Idempotent; called once at launch.
    func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { _ in
            Self.log.info("wake: firing idle unloads whose deadline passed during sleep")
            Task { await ModelResidencyManager.shared.fireOverdue(now: Date()) }
        }
    }
}
