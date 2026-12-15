//
//  WorkflowPublishVersions.swift
//  osaurus
//
//  What a publish makes live and the library versions it saves first, shared
//  by the Share sheet and the iPhone's Publish (`SyncWorkflowPublish`).
//

import Foundation

@MainActor
enum WorkflowPublishVersions {

    /// This Mac's model choices and MCP server hints for `template`: what the sheet's "Suggest the models I use"
    /// and server hints add, both on by default.
    static func suggestions(for template: Template, bindings: InstallBindings?)
        -> (models: [String: String], hints: [MCPServerHint])
    {
        let models = TemplateShareOptions.suggestableModels(template, bindings: bindings)
        let hints = TemplateShareOptions.suggestableHints(
            template, servers: TemplateShareOptions.liveServers(for: template, bindings: bindings),
            directory: MCPProviderTemplate.allTemplates)
        return (models, hints)
    }

    /// `template` as it goes out, with the suggestions chosen.
    static func outgoing(_ template: Template, models: [String: String]?, hints: [MCPServerHint]?) -> Template {
        var t = template
        if let models { t = TemplateShareOptions.withSuggestedModels(t, models) }
        if let hints { t = TemplateShareOptions.withHints(t, hints) }
        return t
    }

    /// Content changes are saved as a new version only from the latest one.
    static func savesNewVersion(_ outgoing: Template, from current: Template) -> Bool {
        outgoing.contentHash != current.contentHash
            && TemplateStore.shared.latest(id: current.id)?.version == current.version
    }

    /// Saves the suggestions as the next library version.
    static func saveNewVersion(_ template: Template, pinnedAt versions: [Int]) throws -> Template {
        let saved = try TemplateStore.shared.save(template, changelog: L("Added setup suggestions for sharing"))
        try movePinnedInstall(to: saved, pinnedAt: versions)
        return saved
    }

    /// Saves `template` as exactly `version`, above what the registry already has.
    static func saveVersion(_ template: Template, as version: Int, changelog: String, pinnedAt versions: [Int])
        throws -> Template
    {
        var next = template
        next.version = version
        next.changelog = changelog
        next.createdAt = Date()
        let saved = try TemplateStore.shared.store(exactVersion: next.sealed())
        try movePinnedInstall(to: saved, pinnedAt: versions)
        return saved
    }

    /// An install pinned to one of `versions` (what was being published) moves to the version just saved.
    static func movePinnedInstall(to saved: Template, pinnedAt versions: [Int]) throws {
        let installs = InstalledWorkflowStore.shared
        guard saved.kind == .workflow, let pinned = installs.workflow(templateID: saved.id),
            versions.contains(pinned.templateVersion)
        else { return }
        _ = try installs.install(saved, bindings: pinned.bindings)
    }

    /// The first version above both the registry's and the library's.
    static func nextVersion(afterPublished latest: Int, current: Template, saved: Template?) -> Int {
        let local = TemplateStore.versionNumbers(current.id).last ?? current.version
        return max(latest, local, (saved ?? current).version) + 1
    }
}
