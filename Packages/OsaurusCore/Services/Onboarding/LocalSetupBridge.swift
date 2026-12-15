//
//  LocalSetupBridge.swift
//  osaurus
//
//  The temporary Osaurus Cloud model that stands in for a pinned local
//  model while its download is still in flight, paused, or failed. The
//  first-run chat runs on it (`ChatSession`); delegated agents and
//  workflow slots resolve through it too, so a teammate pinned to the same
//  model does not fail on a bundle that is not on disk yet. Nothing is
//  persisted: once the bundle lands every consumer is back on it.
//

import Foundation

@MainActor
enum LocalSetupBridge {
    /// Workflows behind the first run's asks that read nothing personal
    /// (Scout's Research Brief). Their local-only writer may run on the
    /// stand-in; every other local-only slot waits for the private model.
    static let bridgeableTemplateIDs: Set<UUID> = Set(
        OnboardingPaths.all.flatMap(\.asks).filter { !$0.readsPersonalData }.compactMap(\.workflowId))

    /// Whether `model` is a local model that is not usable yet: absent from
    /// `availableIds` with its download in flight, paused, or failed.
    static func isPending(
        _ model: String?,
        availableIds: [String],
        downloadState: (String) -> DownloadState? = { ModelManager.shared.downloadStates[$0] }
    ) -> Bool {
        // Cheap download-state lookup first; only scan `availableIds` for a
        // model that is actually mid-download.
        guard let model, !model.isEmpty, isUnfinished(downloadState(model)) else { return false }
        return !availableIds.contains(model)
    }

    /// Whether a download in `state` has not produced a usable bundle yet.
    private static func isUnfinished(_ state: DownloadState?) -> Bool {
        switch state {
        case .downloading, .paused, .failed:
            return true
        case .completed, .notStarted, nil:
            return false
        }
    }

    /// The Osaurus Router model to run on while `model` downloads, or nil
    /// when `model` is not pending or no Router model is listed.
    static func standIn(
        for model: String?,
        items: [ModelPickerItem] = ModelPickerItemCache.shared.items,
        downloadState: (String) -> DownloadState? = { ModelManager.shared.downloadStates[$0] }
    ) -> String? {
        // Check the download state before touching `items`, and test
        // membership without materialising an id array: this runs once per
        // agent on the main actor (`SpawnDescriptors.liveAgentSources`), and
        // rebuilding `items.map(\.id)` each time hung the UI with many agents
        // and a large picker list.
        guard let model, !model.isEmpty, isUnfinished(downloadState(model)),
            !items.contains(where: { $0.id == model })
        else { return nil }
        return ChatSession.osaurusRouterValueCandidate(in: items)?.id
    }

    /// `runModel(for:items:downloadState:)` over a precomputed picker id set
    /// and stand-in id, for callers resolving many models against one
    /// picker snapshot (e.g. every agent in `liveAgentSources`).
    static func runModel(
        for model: String?,
        availableIds: Set<String>,
        standInId: String?,
        downloadState: (String) -> DownloadState? = { ModelManager.shared.downloadStates[$0] }
    ) -> String? {
        guard let standInId, let model, !model.isEmpty, isUnfinished(downloadState(model)),
            !availableIds.contains(model)
        else { return model }
        return standInId
    }

    /// The model to run `model`'s work on now: its stand-in while it
    /// downloads, else `model` itself.
    static func runModel(
        for model: String?,
        items: [ModelPickerItem] = ModelPickerItemCache.shared.items,
        downloadState: (String) -> DownloadState? = { ModelManager.shared.downloadStates[$0] }
    ) -> String? {
        standIn(for: model, items: items, downloadState: downloadState) ?? model
    }

    /// The model an agent's delegated work runs on now. An agent locked to
    /// its model runs on it or fails; it never moves to the stand-in.
    static func runModel(
        forAgent id: UUID,
        items: [ModelPickerItem] = ModelPickerItemCache.shared.items,
        downloadState: (String) -> DownloadState? = { ModelManager.shared.downloadStates[$0] }
    ) -> String? {
        let model = AgentManager.shared.effectiveModel(for: id)
        guard AgentManager.shared.lockedModel(for: id) == nil else { return model }
        return runModel(for: model, items: items, downloadState: downloadState)
    }
}
