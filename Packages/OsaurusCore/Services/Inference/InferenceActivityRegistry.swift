//
//  InferenceActivityRegistry.swift
//  osaurus
//
//  Request-level live inference state. Batch diagnostics answer how an engine
//  is performing; this registry answers who asked it to run, which lifecycle
//  phase the request is in, and lets the operator stop that exact request.
//

import Foundation

enum InferenceActivityPhase: String, Sendable, CaseIterable {
    case queued
    case loading
    case prefilling
    case generating
    case finishing
    case unloading

    var displayName: String {
        switch self {
        case .queued: return L("Queued")
        case .loading: return L("Loading model")
        case .prefilling: return L("Processing prompt")
        case .generating: return L("Generating")
        case .finishing: return L("Saving cache")
        case .unloading: return L("Unloading model")
        }
    }
}

struct InferenceActivitySnapshot: Identifiable, Sendable, Equatable {
    let id: UUID
    let modelName: String
    let source: RequestSource
    let sessionID: String?
    let phase: InferenceActivityPhase
    let startedAt: Date
    let cancellationRequested: Bool
    let canCancel: Bool
}

actor InferenceActivityRegistry {
    static let shared = InferenceActivityRegistry()

    private final class ActivityTokenBox: @unchecked Sendable {
        let value: NSObjectProtocol
        init(_ value: NSObjectProtocol) { self.value = value }
    }

    typealias BeginActivity = @Sendable (ProcessInfo.ActivityOptions, String) -> NSObjectProtocol
    typealias EndActivity = @Sendable (NSObjectProtocol) -> Void

    private struct Entry {
        var snapshot: InferenceActivitySnapshot
        var cancel: (@Sendable () -> Void)?
        var refCount: Int
    }

    private let beginSystemActivity: BeginActivity
    private let endSystemActivity: EndActivity
    private var systemActivityToken: ActivityTokenBox?
    private var entries: [UUID: Entry] = [:]

    init(
        beginSystemActivity: @escaping BeginActivity = { options, reason in
            ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
        },
        endSystemActivity: @escaping EndActivity = { token in
            ProcessInfo.processInfo.endActivity(token)
        }
    ) {
        self.beginSystemActivity = beginSystemActivity
        self.endSystemActivity = endSystemActivity
    }

    deinit {
        if let box = systemActivityToken {
            endSystemActivity(box.value)
        }
    }

    private var hasLatencyCriticalActivity: Bool {
        entries.values.contains { $0.snapshot.phase != .unloading }
    }

    private func syncSystemActivityAssertion() {
        if hasLatencyCriticalActivity {
            if systemActivityToken == nil {
                let token = beginSystemActivity(
                    [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    "Osaurus local model inference"
                )
                systemActivityToken = ActivityTokenBox(token)
            }
        } else if let box = systemActivityToken {
            systemActivityToken = nil
            endSystemActivity(box.value)
        }
    }

    func begin(
        id: UUID,
        modelName: String,
        source: RequestSource,
        sessionID: String?,
        phase: InferenceActivityPhase
    ) {
        let nextRefCount = (entries[id]?.refCount ?? 0) + 1
        entries[id] = Entry(
            snapshot: InferenceActivitySnapshot(
                id: id,
                modelName: modelName,
                source: source,
                sessionID: sessionID,
                phase: phase,
                startedAt: Date(),
                cancellationRequested: false,
                canCancel: false
            ),
            cancel: nil,
            refCount: nextRefCount
        )
        // Hold an active latency-critical user-initiated assertion while any local
        // inference is running so macOS App Nap does not renice the background/menu-bar
        // server app to low priority (NI=5 / E-core throttling) mid-generation.
        syncSystemActivityAssertion()
    }

    func update(id: UUID, phase: InferenceActivityPhase) {
        guard var entry = entries[id] else { return }
        entry.snapshot = Self.copy(entry.snapshot, phase: phase)
        entries[id] = entry
        syncSystemActivityAssertion()
    }

    func installCancellation(id: UUID, cancel: @escaping @Sendable () -> Void) {
        guard var entry = entries[id] else { return }
        entry.cancel = cancel
        entry.snapshot = Self.copy(entry.snapshot, canCancel: true)
        entries[id] = entry
    }

    func finish(id: UUID) {
        if var existing = entries[id], existing.refCount > 1 {
            existing.refCount -= 1
            entries[id] = existing
        } else {
            entries.removeValue(forKey: id)
        }
        syncSystemActivityAssertion()
    }

    func snapshot() -> [InferenceActivitySnapshot] {
        entries.values.map(\.snapshot).sorted { lhs, rhs in
            if lhs.startedAt != rhs.startedAt { return lhs.startedAt < rhs.startedAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    @discardableResult
    func cancel(id: UUID) -> Bool {
        guard var entry = entries[id], let cancel = entry.cancel else { return false }
        entry.snapshot = Self.copy(entry.snapshot, cancellationRequested: true)
        entries[id] = entry
        cancel()
        return true
    }

    private static func copy(
        _ value: InferenceActivitySnapshot,
        phase: InferenceActivityPhase? = nil,
        cancellationRequested: Bool? = nil,
        canCancel: Bool? = nil
    ) -> InferenceActivitySnapshot {
        InferenceActivitySnapshot(
            id: value.id,
            modelName: value.modelName,
            source: value.source,
            sessionID: value.sessionID,
            phase: phase ?? value.phase,
            startedAt: value.startedAt,
            cancellationRequested: cancellationRequested ?? value.cancellationRequested,
            canCancel: canCancel ?? value.canCancel
        )
    }
}
