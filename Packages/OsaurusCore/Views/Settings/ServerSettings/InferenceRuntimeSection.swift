//
//  InferenceRuntimeSection.swift
//  osaurus
//
//  Settings → Server → Inference Runtime.
//  Selects the local inference engine (Automatic / vMLX / TREX), globally and
//  per model, surfaces TREX link/backend status and `OSAURUS_ENGINE` overrides,
//  and exposes TREX-specific load options (memory, speculative decoding,
//  PLE / N-gram placement, and accelerator mode).
//

import SwiftUI

struct InferenceRuntimeSection: View {
    @State private var settings = LocalRuntimeBackendStore.shared.settings()
    @State private var offloadPercentDraft: Double = Self.draftPercent(
        from: LocalRuntimeBackendStore.shared.settings()
    )
    @State private var installed: [MLXModel] = []
    @State private var imageModelIDs: [String] = []
    @Environment(\.theme) private var theme

    private static func draftPercent(from settings: LocalRuntimeBackendSettings) -> Double {
        Double(min(max(settings.trexExpertOffloadPercent ?? 100, 0), 100))
    }

    private var trexLinked: Bool { LocalRuntimeBackends.isTrexLinked }
    private var trexReady: Bool { LocalRuntimeBackends.isTrexTextAvailable }

    private var environmentOverride: LocalInferenceEngine? {
        LocalRuntimeBackendPolicy.parseEnvironmentOverride(
            ProcessInfo.processInfo.environment[LocalRuntimeBackendPolicy.envVarName]
        )
    }

    private var automaticLabel: String {
        "Automatic (\(LocalRuntimeBackendPolicy.automaticEngine().displayName))"
    }

    private var runtimeStatusBadge: String {
        if let env = environmentOverride {
            return "\(LocalRuntimeBackendPolicy.envVarName)=\(env.rawValue)"
        }
        if trexReady {
            return L("TREX Ready")
        }
        if trexLinked {
            return L("TREX Linked")
        }
        return L("vMLX Only")
    }

    private var runtimeDescription: String {
        if let env = environmentOverride {
            if env == .trex && !trexReady {
                return
                    "Environment override \(LocalRuntimeBackendPolicy.envVarName)=trex is set, but TREX is not active in this build; requests fall back to vMLX."
            }
            return
                "Environment override \(LocalRuntimeBackendPolicy.envVarName)=\(env.rawValue) takes precedence over saved choices for this process."
        }
        if trexReady {
            return
                "Engine for local models without a per-model choice below. TREX is linked and available."
        }
        if trexLinked {
            return
                "TREX SDK is linked in this build; text execution remains on vMLX while backend activation completes."
        }
        return "TREX is not linked in this build, so all local models run on vMLX."
    }

    private var addableModelsEmpty: Bool {
        let remainingText = installed.contains { settings.modelOverrides[$0.id] == nil }
        let remainingImages = imageModelIDs.contains { settings.modelOverrides[$0] == nil }
        return !remainingText && !remainingImages
    }

    var body: some View {
        ServerSettingsCard(
            section: .runtime,
            status: trexReady ? .engineReady : .partial,
            blurb:
                "The engine that runs local models. vMLX is the default; TREX is an optional local runtime you can enable globally or per model. Automatic stays on vMLX until TREX qualifies on this platform."
        ) {
            SettingsRow(
                title: "Local Runtime",
                description: runtimeDescription,
                badge: runtimeStatusBadge,
                anchorId: "settings.server.runtime.default",
                verbatimDescription: true
            ) {
                SettingsMenuPicker(selection: binding(\.defaultChoice)) {
                    Text(verbatim: automaticLabel).tag(LocalInferenceEngineChoice.automatic)
                    Text(verbatim: "vMLX").tag(LocalInferenceEngineChoice.vmlx)
                    Text(verbatim: "TREX").tag(LocalInferenceEngineChoice.trex)
                }
                .accessibilityIdentifier("server.runtime.default")
            }

            SettingsRow(
                title: "TREX Memory",
                description:
                    "Auto keeps weights resident and places the prompt cache where Server → Cache configures it. RAM keeps prompt history in memory only. SSD streams large routed MoE experts from disk. Applies on the next TREX load.",
                anchorId: "settings.server.runtime.trexMemory"
            ) {
                AssignedBaseSegmentedPicker(
                    selection: binding(\.trexMemory),
                    options: [
                        .init(.auto, "Auto"),
                        .init(.ram, "RAM"),
                        .init(.ssd, "SSD"),
                    ]
                )
                .fixedSize()
                .accessibilityIdentifier("server.runtime.trexMemory")
            }
            .disabled(!trexLinked)

            SettingsRow(
                title: "TREX Expert SSD Offload",
                description:
                    "Stream routed MoE experts from SSD to save unified memory (0% = all RAM/GPU, 100% = stream all routed experts). Auto lets TREX decide.",
                anchorId: "settings.server.runtime.trexExpertOffload"
            ) {
                AssignedBaseSegmentedPicker(
                    selection: binding(\.trexExpertOffload),
                    options: [
                        .init(.auto, "Auto"),
                        .init(.off, "Off"),
                        .init(.on, "On"),
                    ]
                )
                .fixedSize()
                .accessibilityIdentifier("server.runtime.trexExpertOffload")
            }
            .disabled(!trexLinked)

            if settings.trexExpertOffload == .on {
                SettingsSlider(
                    title: "Expert Offload Percentage",
                    valueText: "\(Int(offloadPercentDraft))%",
                    description:
                        "Percentage of routed MoE experts streamed from SSD on the next TREX load (0% = all RAM/GPU, 100% = stream all routed experts).",
                    value: $offloadPercentDraft,
                    range: 0 ... 100,
                    step: 5,
                    anchorId: "settings.server.runtime.trexExpertOffloadPercent",
                    onEditingChanged: { editing in
                        if !editing {
                            let committed = min(max(Int(offloadPercentDraft.rounded()), 0), 100)
                            LocalRuntimeBackendStore.shared.update {
                                $0.trexExpertOffloadPercent = committed
                            }
                            settings = LocalRuntimeBackendStore.shared.settings()
                        }
                    }
                )
                .accessibilityIdentifier("server.runtime.trexExpertOffloadPercent")
                .disabled(!trexLinked)
            }

            SettingsRow(
                title: "TREX Speculative Decoding",
                description:
                    "Auto uses the checkpoint's bundled draft head (MTP, DFlash 2, DSpark) with TREX's adaptive depth controller. Off forces plain autoregressive decode. Applies on the next TREX load.",
                anchorId: "settings.server.runtime.trexSpeculation"
            ) {
                AssignedBaseSegmentedPicker(
                    selection: binding(\.trexSpeculation),
                    options: [
                        .init(.auto, "Auto"),
                        .init(.off, "Off"),
                    ]
                )
                .fixedSize()
                .accessibilityIdentifier("server.runtime.trexSpeculation")
            }
            .disabled(!trexLinked)

            SettingsRow(
                title: "TREX PLE / N-gram Placement",
                description:
                    "Where large Per-Layer Embedding (PLE), Engram, and N-gram lookup tables live. Auto and SSD read tables on demand via pread without wiring unified memory; RAM pins them in memory when headroom allows.",
                anchorId: "settings.server.runtime.trexNgramPlacement"
            ) {
                AssignedBaseSegmentedPicker(
                    selection: binding(\.trexNgramPlacement),
                    options: [
                        .init(.auto, "Auto"),
                        .init(.ssd, "SSD"),
                        .init(.ram, "RAM"),
                    ]
                )
                .fixedSize()
                .accessibilityIdentifier("server.runtime.trexNgramPlacement")
            }
            .disabled(!trexLinked)

            SettingsRow(
                title: "TREX Accelerator Mode",
                description:
                    "Compute backend used by TREX. Automatic selects the fastest qualified Apple Silicon path (Metal 4 / NAX on M5+, Metal 3 on M1–M4). Metal forces the GPU path; ANE / CoreML routes eligible workloads through the Apple Neural Engine.",
                anchorId: "settings.server.runtime.trexAccelerator"
            ) {
                SettingsMenuPicker(selection: binding(\.trexAccelerator)) {
                    Text(L("Automatic")).tag(TrexAcceleratorMode.auto)
                    Text(verbatim: "Metal").tag(TrexAcceleratorMode.metal)
                    Text(verbatim: "ANE / CoreML").tag(TrexAcceleratorMode.aneCoreml)
                }
                .accessibilityIdentifier("server.runtime.trexAccelerator")
            }
            .disabled(!trexLinked)

            perModelOverrides
                .settingsLandingAnchor("settings.server.runtime.perModel")
        }
        .onAppear {
            offloadPercentDraft = Self.draftPercent(from: settings)
        }
        .task {
            installed = await ModelManager.discoverLocalModelsOffMain()
                .sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
            imageModelIDs = ((try? await ImageGenerationService.shared.availableModels()) ?? [])
                .map(\.id)
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        .onReceive(
            NotificationCenter.default.publisher(for: LocalRuntimeBackendStore.didChangeNotification)
        ) { _ in
            settings = LocalRuntimeBackendStore.shared.settings()
            offloadPercentDraft = Self.draftPercent(from: settings)
        }
        .onReceive(
            NotificationCenter.default.publisher(for: .localModelsChanged)
        ) { _ in
            Task {
                installed = await ModelManager.discoverLocalModelsOffMain()
                    .sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
            }
        }
    }

    @ViewBuilder
    private var perModelOverrides: some View {
        VStack(alignment: .leading, spacing: theme.space.s8) {
            HStack {
                Text(L("Per-Model Runtime"))
                    .font(SettingsFont.smallLabel)
                    .foregroundColor(theme.text.secondary)
                Spacer()
                SettingsMenuButton(.secondary, "Add Model…", icon: "plus", size: .compact) {
                    let textModels = installed.filter {
                        !$0.isDecision && !$0.isEmbedding && settings.modelOverrides[$0.id] == nil
                    }
                    if !textModels.isEmpty {
                        Section(L("Language & Vision Models")) {
                            ForEach(textModels, id: \.id) { model in
                                Button(model.id) {
                                    LocalRuntimeBackendStore.shared.setOverride(.trex, modelId: model.id)
                                }
                            }
                        }
                    }
                    let images = imageModelIDs.filter { settings.modelOverrides[$0] == nil }
                    if !images.isEmpty {
                        Section(L("Image & Video Models")) {
                            ForEach(images, id: \.self) { id in
                                Button(id) {
                                    LocalRuntimeBackendStore.shared.setOverride(.trex, modelId: id)
                                }
                            }
                        }
                    }
                    let specialized = installed.filter {
                        ($0.isDecision || $0.isEmbedding) && settings.modelOverrides[$0.id] == nil
                    }
                    if !specialized.isEmpty {
                        Section(L("Embedding & Decision Models")) {
                            ForEach(specialized, id: \.id) { model in
                                Button(model.id) {
                                    LocalRuntimeBackendStore.shared.setOverride(.trex, modelId: model.id)
                                }
                            }
                        }
                    }
                }
                .disabled(addableModelsEmpty)
                .accessibilityIdentifier("server.runtime.addModel")
            }

            if settings.modelOverrides.isEmpty {
                Text(L("No per-model choices. Every local model uses the runtime above."))
                    .font(SettingsFont.footnote)
                    .foregroundColor(theme.text.tertiary)
            }

            ForEach(settings.modelOverrides.keys.sorted(), id: \.self) { modelId in
                SettingsRow(
                    title: modelId,
                    description: overrideDescription(modelId),
                    verbatimTitle: true,
                    verbatimDescription: true
                ) {
                    HStack(spacing: theme.space.s8) {
                        AssignedBaseSegmentedPicker(
                            selection: overrideBinding(modelId),
                            options: LocalInferenceEngine.allCases.map {
                                .init($0, $0.displayName, verbatim: true)
                            }
                        )
                        .fixedSize()
                        SettingsIconButton(
                            "xmark",
                            help: "Remove",
                            size: .compact,
                            isDestructive: true
                        ) {
                            LocalRuntimeBackendStore.shared.setOverride(nil, modelId: modelId)
                        }
                    }
                }
            }
        }
    }

    private func overrideDescription(_ modelId: String) -> String {
        let engine = settings.modelOverrides[modelId] ?? .vmlx
        if let env = environmentOverride {
            return "Overridden by \(LocalRuntimeBackendPolicy.envVarName)=\(env.rawValue) for this process."
        }
        if imageModelIDs.contains(modelId) {
            if engine == .trex, !LocalRuntimeBackends.isTrexImageVideoAvailable {
                return "Image/video model. TREX media execution is not active in this build, so it runs on vMLX."
            }
            return "Image/video model. Runs on \(engine.displayName)."
        }
        guard let model = installed.first(where: { $0.id == modelId }) else {
            return "Not installed."
        }
        if model.isEmbedding {
            if engine == .trex, !LocalRuntimeBackends.isTrexEmbeddingAvailable {
                return "Embedding model. TREX embeddings are not active in this build, so it runs on vMLX."
            }
            return "Embedding model. Runs on \(engine.displayName)."
        }
        if model.isDecision {
            if engine == .trex, !LocalRuntimeBackends.isTrexDecisionAvailable {
                return "Decision model. TREX System One execution is not active in this build, so it runs on vMLX."
            }
            return "Decision model. Runs on \(engine.displayName)."
        }
        if engine == .trex, !trexReady {
            return "TREX is not active in this build, so this model runs on vMLX."
        }
        return "Runs on \(engine.displayName)."
    }

    private func binding<Value>(
        _ keyPath: WritableKeyPath<LocalRuntimeBackendSettings, Value>
    ) -> Binding<Value> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { value in
                LocalRuntimeBackendStore.shared.update { $0[keyPath: keyPath] = value }
                settings = LocalRuntimeBackendStore.shared.settings()
            }
        )
    }

    private func overrideBinding(_ modelId: String) -> Binding<LocalInferenceEngine> {
        Binding(
            get: { settings.modelOverrides[modelId] ?? .vmlx },
            set: { engine in
                LocalRuntimeBackendStore.shared.setOverride(engine, modelId: modelId)
                settings = LocalRuntimeBackendStore.shared.settings()
            }
        )
    }
}
