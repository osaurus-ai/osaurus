//
//  MemorySafetySection.swift
//  osaurus
//
//  User-facing controls for the vMLX memory-safety policy. These
//  controls persist into `VMLXServerRuntimeSettings.memorySafety` and
//  take effect through `ModelRuntime.resolveMemorySafetyLoadPlan(...)`
//  on the next model load. The explicit KV retention override is owned by
//  CacheSection; this panel only reports the profile's resolved consequence.
//

@preconcurrency import MLXLMCommon
import SwiftUI

struct MemorySafetySection: View {
    @Environment(\.theme) private var theme
    @Binding var draft: VMLXServerRuntimeSettings

    private var resolvedPlan: VMLXResolvedMemorySafetyPlan {
        ServerRuntimeSettingsStore.resolvedMemorySafetyPlan(
            for: draft,
            baseLoadConfiguration: .osaurusProduction,
            host: MemoryStatus.snapshot()
        )
    }

    var body: some View {
        ServerSettingsCard(
            section: .memorySafety,
            status: .engineReady,
            blurb:
                "Controls the load-time memory policy used by local vMLX models. Saving a changed profile unloads resident models so the next request reloads them with the new policy."
        ) {
            SettingsRow(
                title: "Mode",
                description:
                    "Safe Auto is the default. Strict can refuse before load when a request cannot fit the selected budget."
            ) {
                SettingsMenuPicker(selection: memorySafetyModeBinding) {
                    ForEach(VMLXMemorySafetyMode.allCases, id: \.self) { mode in
                        Text(modeTitle(mode)).tag(mode)
                    }
                }
            }
            .settingsLandingAnchor("settings.server.memorySafetyMode")

            SettingsSlider(
                title: "Safety Level",
                valueText: sliderLabel,
                description: "0 favors performance, 2 is Safe Auto, 3 is strict, and 4 removes automatic Osaurus caps.",
                value: sliderBinding,
                range: 0 ... 4,
                step: 1
            )
            .settingsLandingAnchor("settings.server.memorySafetyLevel")

            SettingsToggle(
                title: "Lock Model Memory",
                description:
                    "Stops macOS compressing or swapping the loaded model, which keeps replies fast. Up to about a third of your Mac's memory stays reserved for other apps (at least 8 GB). Released when the model unloads. Takes effect after reload.",
                isOn: $draft.memorySafety.keepModelInMemory
            )
            .accessibilityIdentifier("server.memorySafety.keepModelInMemory")
            .settingsLandingAnchor("server.memorySafety.keepModelInMemory")

            SettingsFieldRow(label: "Resolved Plan") {
                VStack(alignment: .leading, spacing: theme.space.s8) {
                    Text(resolvedPlan.displaySummary)
                        .font(SettingsFont.monoSmall)
                        .textSelection(.enabled)

                    HStack(spacing: theme.space.s12) {
                        summaryPill(L("Load"), value: loadCapSummary)
                        summaryPill(L("Load Allocator Cap"), value: allocatorCapSummary)
                            .settingsLandingAnchor("server.memorySafety.loadAllocatorCap")
                        summaryPill(L("KV"), value: kvCapSummary)
                        summaryPill(L("Concurrency"), value: concurrencySummary)
                    }

                    Text(
                        L(
                            "The load allocator cap sets a freed-buffer reuse target while loading. Inference uses a separate process-wide target based on loaded models and the active execution path. An explicit Allocator Cache Cap bounds the selected target in both phases. The pool can exceed that target until the next allocation trims it. These targets do not cap live weights, KV state, or physical RAM."
                        )
                    )
                        .font(SettingsFont.rowDescription)
                        .foregroundStyle(theme.text.secondary)

                    ForEach(resolvedPlan.warnings, id: \.self) { warning in
                        Text(warning)
                            .font(SettingsFont.rowDescription)
                            .foregroundStyle(theme.text.secondary)
                    }
                }
            }


            SettingsFieldRow(label: "Advanced Overrides") {
                VStack(alignment: .leading, spacing: theme.space.s12) {
                    SettingsToggle(
                        title: "Fail Closed When Estimate Is Unknown",
                        description:
                            "Strict diagnostic behavior for environments that prefer refusal over unknown memory risk.",
                        isOn: $draft.memorySafety.failClosedWhenEstimateUnknown
                    )
                    .settingsLandingAnchor("settings.server.failClosedUnknownEstimate")

                    OptionalDoubleField(
                        label: "Custom Physical Memory Fraction",
                        placeholder: "Blank = mode default",
                        help: "Fraction from 0.10 to 1.00.",
                        value: $draft.memorySafety.customPhysicalMemoryFraction,
                        clamp: 0.10 ... 1.00,
                        format: "%.2f"
                    )
                    .settingsLandingAnchor("settings.server.physicalMemoryFraction")

                    OptionalIntField(
                        label: "Allocator Cache Cap (MB)",
                        placeholder: "Blank = automatic",
                        help:
                            "Freed-buffer reuse target for loading and inference, in MiB. The pool can temporarily exceed it; the next allocation trims it. Blank retains the profile's load target and runtime-managed inference reuse. This is not a physical RAM cap.",
                        value: allocatorCacheMB,
                        clamp: 1 ... 262144
                    )
                    .settingsLandingAnchor("settings.server.allocatorCacheCap")

                    OptionalIntField(
                        label: "Max Concurrent Sequences",
                        placeholder: "Blank = mode default",
                        help: "Upper bound for concurrent decode slots under this memory mode.",
                        value: $draft.memorySafety.customMaxConcurrentSequences,
                        clamp: 1 ... 32
                    )
                    .settingsLandingAnchor("settings.server.maxConcurrentSequences")
                }
            }
        }
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(draft.memorySafety.slider) },
            set: { newValue in
                let level = Int(newValue.rounded()).clamped(to: 0 ... 4)
                draft.memorySafety.slider = level
                if level == 4 {
                    draft.memorySafety.customPhysicalMemoryFraction = nil
                }
            }
        )
    }

    private var memorySafetyModeBinding: Binding<VMLXMemorySafetyMode> {
        Binding(
            get: { draft.memorySafety.mode },
            set: { newMode in
                draft.memorySafety.mode = newMode
                if newMode == .diagnosticDangerous {
                    draft.memorySafety.customPhysicalMemoryFraction = nil
                }
            }
        )
    }

    private var allocatorCacheMB: Binding<Int?> {
        Binding(
            get: {
                draft.memorySafety.customAllocatorCacheBytes.map {
                    Int($0 / UInt64(1 << 20))
                }
            },
            set: { newValue in
                guard let newValue else {
                    draft.memorySafety.customAllocatorCacheBytes = nil
                    return
                }
                draft.memorySafety.customAllocatorCacheBytes = UInt64(max(1, newValue)) * UInt64(1 << 20)
            }
        )
    }

    private var sliderLabel: String {
        switch draft.memorySafety.slider {
        case 0: return L("Performance")
        case 1: return L("Balanced")
        case 2: return L("Safe Auto")
        case 3: return L("Strict")
        default: return L("No Automatic Limits (Dangerous)")
        }
    }

    private var loadCapSummary: String {
        capSummary(resolvedPlan.loadConfiguration.memoryLimit)
    }

    private var allocatorCapSummary: String {
        capSummary(resolvedPlan.loadConfiguration.maxResidentBytes)
    }

    private var kvCapSummary: String {
        resolvedPlan.cache.defaultMaxKVSize.map(String.init)
            ?? (draft.memorySafety.mode == .diagnosticDangerous ? "unlimited" : "default")
    }

    private var concurrencySummary: String {
        resolvedPlan.concurrency.maxConcurrentSequences.map(String.init) ?? "default"
    }

    private func summaryPill(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s2) {
            Text(label)
                .font(SettingsFont.chip)
                .foregroundStyle(theme.text.secondary)
            Text(value)
                .font(SettingsFont.monoSmall)
                .lineLimit(1)
        }
        .padding(.horizontal, theme.space.s8)
        .padding(.vertical, theme.space.s8)
        .settingsChrome(.inset)
    }

    private func capSummary(_ cap: ResidentCap) -> String {
        switch cap {
        case .unlimited:
            return "unlimited"
        case .fraction(let fraction):
            return String(format: "%.0f%%", fraction * 100)
        case .absolute(let bytes):
            return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
        }
    }

    private func modeTitle(_ mode: VMLXMemorySafetyMode) -> String {
        switch mode {
        case .performance: return L("Performance")
        case .balanced: return L("Balanced")
        case .safeAuto: return L("Safe Auto")
        case .strict: return L("Strict")
        case .diagnosticDangerous: return L("No Automatic Limits (Dangerous)")
        }
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
