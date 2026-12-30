//
//  CapabilityUseLog.swift
//  osaurus
//
//  How often the agent-mode Orchestrator runs each installed tool, by day,
//  and which of them that promotes to native tools. Counting never changes a
//  prompt: `CapabilityIndexStore` reads the promotions only at an idle
//  rebuild. The app turns promotion on at launch; evals never do, so their
//  hot set stays the one each run names.
//

import Foundation

struct HotSetConfig: Decodable, Sendable, Equatable {
    var provisional: Bool
    var source: String
    /// The most entries promoted by use.
    var maxEntries: Int
    /// Runs within the window an entry needs to be promoted.
    var minUses: Int
    var windowDays: Int
}

struct CapabilityUseCounts: Codable, Sendable, Equatable {
    /// Runs per capability and day number.
    private(set) var runs: [String: [Int: Int]] = [:]

    static func day(_ date: Date) -> Int { Int((date.timeIntervalSince1970 / 86_400).rounded(.down)) }

    mutating func note(_ name: String, at date: Date, windowDays: Int) {
        let today = Self.day(date)
        runs[name, default: [:]][today, default: 0] += 1
        runs = runs.compactMapValues { days in
            let kept = days.filter { $0.key > today - windowDays }
            return kept.isEmpty ? nil : kept
        }
    }

    /// The most used of `eligible`. On equal use an entry already promoted
    /// stays, since swapping it would change the prompt for nothing.
    func promoted(eligible: Set<String>, current: Set<String>, config: HotSetConfig, now: Date) -> [String] {
        let oldest = Self.day(now) - config.windowDays
        let totals = runs.filter { eligible.contains($0.key) }
            .mapValues { $0.filter { $0.key > oldest }.values.reduce(0, +) }
            .filter { $0.value >= config.minUses }
        return totals.sorted { a, b in
            if a.value != b.value { return a.value > b.value }
            if current.contains(a.key) != current.contains(b.key) { return current.contains(a.key) }
            return a.key < b.key
        }.prefix(max(0, config.maxEntries)).map(\.key)
    }
}

@MainActor
enum CapabilityUseLog {
    /// Off until the app starts it.
    static var isOn = false
    static var config = AgentModeRuntimeConfig.bundled?.hotSet

    static func read() -> CapabilityUseCounts {
        guard let data = try? Data(contentsOf: OsaurusPaths.capabilityUseFile()) else { return CapabilityUseCounts() }
        return (try? JSONDecoder().decode(CapabilityUseCounts.self, from: data)) ?? CapabilityUseCounts()
    }

    /// Counts one run, through the gateway or as a native tool, and leaves an
    /// idle rebuild due if it changes what would be promoted.
    static func noteRun(_ tool: String, now: Date = Date()) {
        guard isOn, let config, ChatExecutionContext.currentAgentId == Agent.defaultId,
            DefaultAgentConfigurationStore.currentOrchestratorMode == .agent,
            CapabilityIndexStore.snapshot().entry(named: tool)?.backing == .tool
        else { return }
        var counts = read()
        counts.note(tool, at: now, windowDays: config.windowDays)
        do {
            OsaurusPaths.ensureExistsSilent(OsaurusPaths.config())
            try JSONEncoder().encode(counts).write(to: OsaurusPaths.capabilityUseFile(), options: .atomic)
        } catch {
            print("[Osaurus] capability use not saved: \(error.localizedDescription)")
            return
        }
        if CapabilityIndexStore.hotSetWouldChange(now: now) { CapabilityIndexIdleRebuilder.shared.installedSetChanged() }
    }

    static func promoted(eligible: Set<String>, current: Set<String>, now: Date) -> [String] {
        guard isOn, let config else { return [] }
        return read().promoted(eligible: eligible, current: current, config: config, now: now)
    }
}
