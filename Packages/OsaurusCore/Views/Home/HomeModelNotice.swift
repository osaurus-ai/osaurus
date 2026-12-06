//
//  HomeModelNotice.swift
//  osaurus
//
//  Home's one line about the model, said in place above Start here: Osaurus
//  Cloud that Skip setup chose, no model at all, or the private model still
//  downloading. Hidden once the model needs no explaining.
//

import SwiftUI

// MARK: - State

/// Where Home's answers are written, from the default model: the same
/// states the chat's first run reads, without a chat.
@MainActor
enum HomeCloudNotice {
    static let skippedToCloudKey = "home.firstRun.skippedToCloud"

    /// Skip setup started this Mac on Osaurus Cloud, which nothing on
    /// screen chose.
    static func noteSkippedToCloud(_ defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: skippedToCloudKey)
    }

    static func skippedToCloud(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: skippedToCloudKey)
    }

    static func currentBrain() -> OnboardingBrainState {
        let model = ChatConfigurationStore.load().defaultModel ?? DefaultAgentConfigurationStore.load().defaultModel
        let items = ModelPickerItemCache.shared.items
        let pending = LocalSetupBridge.isPending(model, availableIds: items.map(\.id))
        let source: OnboardingBrainState.Inputs.Source
        if pending {
            source =
                LocalSetupBridge.standIn(for: model, items: items) != nil
                ? .remote(providerName: OnboardingBrainState.osaurusCloudName, isOsaurusRouter: true) : .none
        } else if let model, !model.isEmpty {
            switch items.first(where: { $0.id == model })?.source {
            case .local: source = .local(modelName: model)
            case .foundation: source = .foundation
            case .remote(let name, let providerId):
                source = .remote(
                    providerName: name, isOsaurusRouter: providerId == RemoteProviderManager.osaurusRouterProviderId)
            case .imageGeneration: source = .none
            case nil:
                // The picker has not loaded yet; the catalog still knows a
                // model on this Mac.
                source =
                    SetupChecker.isLocalModel(model, catalog: ConfigModelReference.liveCatalog())
                    ? .local(modelName: model) : .none
            }
        } else {
            source = .none
        }
        let memory = SystemMonitorService.shared.totalMemoryGB
        return OnboardingBrainState.resolve(
            .init(
                pendingLocalDownload: pending, source: source, cloudPending: OnboardingBrainPin.cloudPending,
                isCompatible: { name in
                    ModelManager.findInstalledMLXModelFromCache(named: name)?.compatibility(totalMemoryGB: memory)
                        == .compatible
                }))
    }

    /// Said after Skip setup put the person on Osaurus Cloud, so the cloud
    /// and its credit are never a surprise. The credit is named only while
    /// the claim has not been refused.
    static func skippedToCloudNotice(
        _ brain: OnboardingBrainState, skippedToCloud: Bool, credit: WelcomeCreditService.Resolution?
    ) -> String? {
        guard skippedToCloud, brain == .provider(OnboardingBrainState.osaurusCloudName) else { return nil }
        if credit == nil || credit == .granted {
            return L(
                "You're on Osaurus Cloud, with free credit to start. What you ask is sent there to be answered, or you can keep everything on this Mac."
            )
        }
        return L("You're on Osaurus Cloud. What you ask is sent there to be answered, or you can keep everything on this Mac.")
    }

    enum Kind: Equatable {
        case skippedToCloud(String)
        case noModel
        case downloading
    }

    static func kind(
        _ brain: OnboardingBrainState, skippedToCloud: Bool, credit: WelcomeCreditService.Resolution?
    ) -> Kind? {
        if let text = skippedToCloudNotice(brain, skippedToCloud: skippedToCloud, credit: credit) {
            return .skippedToCloud(text)
        }
        switch brain {
        case .none: return .noModel
        case .bridged, .downloadingLocked: return .downloading
        default: return nil
        }
    }
}

// MARK: - View

struct HomeModelNotice: View {
    @Environment(\.theme) private var theme
    @State private var kind: HomeCloudNotice.Kind?

    var body: some View {
        Group {
            if let kind { row(kind) }
        }
        .task {
            refresh()
            // A download finishing or a model being chosen changes the line.
            while !Task.isCancelled, kind != nil {
                try? await Task.sleep(for: .seconds(3))
                refresh()
            }
        }
    }

    private func refresh() {
        let next = HomeCloudNotice.kind(
            HomeCloudNotice.currentBrain(), skippedToCloud: HomeCloudNotice.skippedToCloud(),
            credit: WelcomeCreditService.shared.resolution)
        if next != kind { kind = next }
    }

    @ViewBuilder
    private func row(_ kind: HomeCloudNotice.Kind) -> some View {
        switch kind {
        case .skippedToCloud(let text):
            notice(symbol: "cloud", text: text) {
                SettingsButton(.secondary, "Use This Mac", size: .compact) {
                    LessonRunner.shared.open(lesson: "picking-a-model", source: .notice)
                }
                .help(L("Pick a model that runs on this Mac."))
            }
        case .noModel:
            notice(
                symbol: "cpu", text: L("Osaurus needs a model to write its answers. Choose one to get started.")
            ) {
                SettingsButton(.secondary, "Choose a Model", size: .compact) {
                    LessonRunner.shared.open(lesson: "picking-a-model", source: .notice)
                }
            }
        case .downloading:
            notice(
                symbol: "arrow.down.circle",
                text: L("Your private model is downloading. You can chat now; anything that reads your own data waits until it is ready.")
            ) { EmptyView() }
        }
    }

    private func notice<Action: View>(symbol: String, text: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .center, spacing: theme.space.s12) {
            Image(systemName: symbol)
                .glyphSize(.body, weight: .medium)
                .foregroundStyle(theme.text.secondary)
                .accessibilityHidden(true)
            Text(verbatim: text)
                .font(SettingsFont.body)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
        }
        .padding(theme.space.s12)
        .settingsChrome(.inset)
        .accessibilityElement(children: .combine)
    }
}
