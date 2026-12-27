//
//  CapabilityIndexIdleRebuilder.swift
//  osaurus
//
//  Applies what was installed, removed, granted, or promoted since the
//  capability index was built, once the user is away and nothing is running.
//  Until then the Orchestrator's prompt and tool schema keep their bytes.
//

import AppKit
import Combine
import Foundation

@MainActor
final class CapabilityIndexIdleRebuilder {
    static let shared = CapabilityIndexIdleRebuilder()

    private let idle: AgentModeRuntimeConfig.Idle?
    private let secondsSinceLastInput: @MainActor () -> TimeInterval
    private let isWorkInProgress: @MainActor () -> Bool
    private var observers: [NSObjectProtocol] = []
    private var workflowChanges: AnyCancellable?
    private var pending: Task<Void, Never>?

    init(
        idle: AgentModeRuntimeConfig.Idle? = AgentModeRuntimeConfig.bundled?.idle,
        secondsSinceLastInput: @escaping @MainActor () -> TimeInterval = CapabilityIndexIdleRebuilder.systemIdleSeconds,
        isWorkInProgress: @escaping @MainActor () -> Bool = CapabilityIndexIdleRebuilder.appIsWorking
    ) {
        self.idle = idle
        self.secondsSinceLastInput = secondsSinceLastInput
        self.isWorkInProgress = isWorkInProgress
    }

    /// Watches for changes. The app calls this once at launch.
    func start() {
        guard observers.isEmpty else { return }
        CapabilityUseLog.isOn = true
        for name in [Notification.Name.toolsListChanged, .agentUpdated, .appConfigurationChanged] {
            observers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.installedSetChanged() }
                })
        }
        workflowChanges = InstalledWorkflowStore.shared.$workflows.dropFirst().map { _ in }
            .merge(with: HostedWorkflowLinkStore.shared.$links.dropFirst().map { _ in })
            .sink { [weak self] in self?.installedSetChanged() }
    }

    func installedSetChanged() {
        CapabilityIndexStore.markStale()
        guard !observers.isEmpty, pending == nil, CapabilityIndexStore.isStale, let idle else { return }
        pending = Task { [weak self] in
            while !Task.isCancelled, CapabilityIndexStore.isStale {
                try? await Task.sleep(for: .seconds(idle.checkSeconds))
                guard let self else { return }
                self.rebuildIfIdle()
            }
            self?.pending = nil
        }
    }

    /// Rebuilds a stale index if the user is away and nothing is running.
    @discardableResult
    func rebuildIfIdle() -> Bool {
        guard let idle, CapabilityIndexStore.isStale, SkillManager.shared.hasLoaded, !isWorkInProgress(),
            secondsSinceLastInput() >= idle.thresholdSeconds
        else { return false }
        CapabilityIndexStore.idleRebuild()
        return true
    }

    private static func appIsWorking() -> Bool {
        ChatWindowManager.shared.hasSessionInProgress
            || BackgroundTaskManager.shared.backgroundTasks.values.contains { $0.status.isActive }
    }

    private static func systemIdleSeconds() -> TimeInterval {
        // kCGAnyInputEventType: keyboard, mouse, trackpad, tablet.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }
}
