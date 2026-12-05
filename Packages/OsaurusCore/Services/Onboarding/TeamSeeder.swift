//
//  TeamSeeder.swift
//  osaurus
//
//  Creates the day-one team and installs its default workflows. A fresh
//  install is seeded once, at the end of the onboarding window; a flag in
//  UserDefaults records it, so a teammate the person deletes is never
//  recreated. Settings' Create Starter Agents calls `createTeam` to make
//  the same team on purpose.
//
//  Teammates go through the declarative `ConfigApplier` path like any
//  template-made agent. What the declarative entry cannot carry (the fixed
//  template id that workflow steps and worker superseding key on, and the
//  avatar) is set on the created agent afterwards.
//

import CryptoKit
import Foundation
import OsaurusRepository

@MainActor
public enum TeamSeeder {
    nonisolated public static let seededDefaultsKey = "onboardingTeamSeeded"

    /// Repo Digest reads Builder's project, so it ships only with Builder.
    nonisolated static let repoDigestTemplateID = UUID(uuidString: "0f5c1a4e-6b7d-4c1a-9a01-000000000207")!

    /// The bundled default workflows' template ids.
    nonisolated static let defaultWorkflowTemplateIDs: Set<UUID> = Set(
        (201...207).compactMap { UUID(uuidString: "0f5c1a4e-6b7d-4c1a-9a01-000000000\($0)") })

    static let defaultWorkflowResourceNames = [
        "default-workflow-morning-brief",
        "default-workflow-meeting-prep",
        "default-workflow-mail-triage",
        "default-workflow-new-download",
        "default-workflow-end-of-day",
        "default-workflow-research-brief",
        "default-workflow-repo-digest",
    ]

    public struct Options: Sendable, Equatable {
        /// Builder and Repo Digest come only with a developer Mac.
        public var developerMac: Bool
        /// The writing steps stay on this Mac when the brain does. On a
        /// provider the person chose, a local-only slot would block every
        /// run, so the slot allows the cloud and setup says where it goes.
        public var brainIsLocal: Bool
        /// Teammates an installed bundle left out. The default workflows
        /// that use them are left out too.
        public var excludedTeammates: TeammateExclusion

        public init(developerMac: Bool, brainIsLocal: Bool, excludedTeammates: TeammateExclusion = .none) {
            self.developerMac = developerMac
            self.brainIsLocal = brainIsLocal
            self.excludedTeammates = excludedTeammates
        }

        /// The teammates the seed creates on this Mac.
        var teammates: [Teammate] {
            TeamSeeder.teammates(developerMac: developerMac).filter { !excludedTeammates.excludes($0.rawValue) }
        }
    }

    /// Test seam: replaces a teammate's working folder (Keeper's Downloads),
    /// so a test never asks for access to the real one.
    @TaskLocal static var workingFolderOverrideForTests: String?

    public static func hasSeeded(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: seededDefaultsKey)
    }

    /// The fresh-install seed: the team, the default workflows, and the
    /// Privacy Filter file. Returns the teammates it created; empty when
    /// this install was seeded before.
    ///
    /// The install counts as seeded only when the roster was empty by
    /// choice (a bundle left every teammate out) or a teammate it asked for
    /// now exists. A seed that made nobody stays unseeded, so the Create
    /// Your Team discovery card can still offer the team.
    @discardableResult
    public static func seedFreshInstall(_ options: Options, defaults: UserDefaults = .standard) async -> [Agent] {
        guard !hasSeeded(defaults) else { return [] }
        let wanted = options.teammates
        let created = await create(wanted, bookmarkingGuardedFolders: false)
        let workflows = installDefaultWorkflows(options)
        writePrivacyFilterIfMissing()
        let seeded = seedCounts(wanted: wanted, present: Set(AgentManager.shared.agents.compactMap(\.teammate)))
        if seeded { defaults.set(true, forKey: seededDefaultsKey) }
        FeatureTelemetry.teamSeeded(
            source: seeded ? "fresh_install" : "fresh_install_failed", teammates: created.count,
            workflows: workflows, developerMac: options.developerMac)
        return created
    }

    /// The upgrade seed, for an install that came from Classic and chose
    /// the team on the upgrade screen: the team and the default workflows.
    /// The Privacy Filter is left alone, so an existing setup keeps behaving
    /// as it did. Marked seeded by the same rule as the fresh seed.
    @discardableResult
    public static func seedClassicUpgrade(_ options: Options, defaults: UserDefaults = .standard) async -> [Agent] {
        guard !hasSeeded(defaults) else { return [] }
        let wanted = options.teammates
        let created = await create(wanted, bookmarkingGuardedFolders: false)
        let workflows = installDefaultWorkflows(options)
        let seeded = seedCounts(wanted: wanted, present: Set(AgentManager.shared.agents.compactMap(\.teammate)))
        if seeded { defaults.set(true, forKey: seededDefaultsKey) }
        FeatureTelemetry.teamSeeded(
            source: seeded ? "classic_upgrade" : "classic_upgrade_failed", teammates: created.count,
            workflows: workflows, developerMac: options.developerMac)
        return created
    }

    nonisolated static func seedCounts(wanted: [Teammate], present: Set<Teammate>) -> Bool {
        wanted.isEmpty || wanted.contains(where: present.contains)
    }

    /// Records the install as seeded, for a team made on purpose after
    /// onboarding (the Create Your Team card).
    public static func markSeeded(_ defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: seededDefaultsKey)
    }

    /// The teammates for this Mac, in roster order.
    nonisolated static func teammates(developerMac: Bool) -> [Teammate] {
        Teammate.allCases.filter { $0 != .builder || developerMac }
    }

    /// Creates each teammate that has no agent yet, on the Orchestrator's
    /// model (`ConfigApplier`'s create default). A name someone already uses
    /// gets a number, so an existing agent is never patched into a teammate.
    @discardableResult
    public static func createTeam(developerMac: Bool) async -> [Agent] {
        let created = await create(teammates(developerMac: developerMac))
        FeatureTelemetry.teamSeeded(
            source: "starter_agents", teammates: created.count, workflows: 0, developerMac: developerMac)
        return created
    }

    /// Creates `teammates` with each working folder at `workingFolder`, so
    /// an eval run never reads the person's Downloads.
    @discardableResult
    public static func create(_ teammates: [Teammate], workingFolder: String) async -> [Agent] {
        await $workingFolderOverrideForTests.withValue(workingFolder) { await create(teammates) }
    }

    /// Creates each of `teammates` that has no agent yet. A discovery adds
    /// one teammate this way without bringing back one that was deleted.
    ///
    /// Bookmarking a folder macOS guards raises its dialog. The fresh-install
    /// seed passes `bookmarkingGuardedFolders: false`: such a teammate gets
    /// the path alone, and `bookmarkWaitingFolders` adds the bookmark when
    /// the first run asks for that folder.
    @discardableResult
    static func create(_ teammates: [Teammate], bookmarkingGuardedFolders: Bool = true) async -> [Agent] {
        let manager = AgentManager.shared
        let present = Set(manager.agents.compactMap(\.teammate))
        var takenSlugs = Set(manager.agents.map { Template.slug(for: $0.name) })
        var planned: [(teammate: Teammate, name: String)] = []
        var document = OsaurusConfigDocument()
        document.version = 1
        var entries: [AgentEntry] = []
        var slugs: [String] = []
        var waitingFolders: [String: String] = [:]
        for teammate in teammates where !present.contains(teammate) {
            guard let template = template(for: teammate), var entry = template.document().agents?.first else {
                continue
            }
            slugs.append(template.slug)
            let name = Template.availableName(for: entry.name, takenSlugs: takenSlugs)
            takenSlugs.insert(Template.slug(for: name))
            entry.name = name
            entry.sourceTemplate = template.name
            if let folder = workingFolderOverrideForTests, entry.workingFolder.isSpecified {
                entry.workingFolder = .value(folder)
            }
            if !bookmarkingGuardedFolders, case .value(let folder) = entry.workingFolder,
                let guarded = guardedFolder(folder)
            {
                waitingFolders[name] = guarded
                entry.workingFolder = .absent
            }
            entries.append(entry)
            planned.append((teammate, name))
        }
        guard !entries.isEmpty else { return [] }
        document.agents = entries
        _ = await TelemetryContext.$agentCreationOrigin.withValue("team_seed") {
            await ConfigApplier.apply(
                document: document, prune: false, caller: .templateInstall(templateId: slugs.joined(separator: ", ")))
        }

        var created: [Agent] = []
        for (teammate, name) in planned {
            guard
                var agent = manager.agents.first(where: {
                    !$0.isBuiltIn && $0.name.caseInsensitiveCompare(name) == .orderedSame
                })
            else { continue }
            agent.sourceTemplateID = teammate.templateID
            agent.avatar = teammate.avatar.rawValue
            // Quick actions ride on the template envelope, not the config
            // schema.
            agent.chatQuickActions = template(for: teammate)?.quickActions
            if let path = waitingFolders[name] {
                agent.workingFolderPath = path
                agent.workingFolderBookmark = nil
            }
            manager.update(agent)
            created.append(manager.agent(for: agent.id) ?? agent)
        }
        return created
    }

    /// The folder's expanded path when macOS asks before an app reads it:
    /// Downloads, Documents, or Desktop.
    nonisolated static func guardedFolder(_ raw: String) -> String? {
        let path = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
        let fm = FileManager.default
        let guarded: [FileManager.SearchPathDirectory] = [.downloadsDirectory, .documentDirectory, .desktopDirectory]
        return guarded.contains { fm.urls(for: $0, in: .userDomainMask).first?.standardizedFileURL.path == path }
            ? path : nil
    }

    /// Bookmarks `folder` on each teammate that has its path and no
    /// bookmark, once the person has let Osaurus read it.
    static func bookmarkWaitingFolders(at folder: URL) {
        let path = folder.standardizedFileURL.path
        let manager = AgentManager.shared
        let waiting = manager.agents.filter { agent in
            agent.teammate != nil && agent.workingFolderBookmark == nil
                && agent.workingFolderPath.map { URL(fileURLWithPath: $0).standardizedFileURL.path } == path
        }
        guard !waiting.isEmpty,
            let bookmark = FolderContextService.makeSecurityScopedBookmark(for: URL(fileURLWithPath: path, isDirectory: true))
        else { return }
        for agent in waiting {
            manager.updateWorkingFolder(for: agent.id, bookmark: bookmark, path: path)
        }
    }

    /// Installs the default workflows, off until asked: visible to the
    /// Orchestrator, with no automation. Returns how many installed.
    @discardableResult
    static func installDefaultWorkflows(_ options: Options) -> Int {
        let store = InstalledWorkflowStore.shared
        var installedCount = 0
        for template in defaultWorkflowTemplates(options) {
            do {
                let installed = try store.install(template, bindings: InstallBindings())
                installedCount += 1
                if !installed.orchestratorVisible {
                    try store.setOrchestratorVisible(true, id: installed.id)
                }
            } catch {
                print("[Osaurus] Default workflow \(template.name) did not install: \(error)")
            }
        }
        return installedCount
    }

    /// The default workflows for this Mac, with the writer slot's locality
    /// set from where the brain runs. A workflow whose steps run as a
    /// teammate the seed leaves out is left out with it: those steps fail
    /// without their agent.
    static func defaultWorkflowTemplates(_ options: Options) -> [Template] {
        let missing = Set(Teammate.allCases).subtracting(options.teammates)
        return bundledDefaultWorkflows()
            .filter { $0.id != repoDigestTemplateID || options.developerMac }
            .filter { template in missing.allSatisfy { !uses($0, template) } }
            .map { options.brainIsLocal ? $0 : allowingCloudWriter($0) }
    }

    /// Whether a workflow names the teammate as a step's agent. Steps refer
    /// to teammates by template id.
    static func uses(_ teammate: Teammate, _ template: Template) -> Bool {
        guard let text = try? template.jsonString() else { return false }
        return text.uppercased().contains(teammate.templateID.uuidString)
    }

    static func allowingCloudWriter(_ template: Template) -> Template {
        guard case .workflow(var def) = template.payload else { return template }
        for index in def.modelSlots.indices where def.modelSlots[index].locality == .localOnly {
            def.modelSlots[index].locality = .cloudAllowed
        }
        var copy = template
        copy.payload = .workflow(def)
        return copy.sealed()
    }

    // MARK: - Upgrading unedited starters

    /// Fingerprints of earlier bundled definitions, by template id. An
    /// install still holding one of them was never edited, so it may take
    /// the bundled version.
    nonisolated static let earlierBundledFingerprints: [UUID: Set<String>] = {
        // An install saved with the earlier single `widget` reads without
        // it, so these are the earlier files' definitions with no widget.
        let earlier: [(Int, String)] = [
            (201, "58e255f25e22a56dcdce82dec666955ad1a64e5d85a814592f19d20d201d507e"),
            (202, "533190c72eae434d7a36fbe15972414b3b7d13619c20cd6f8d02e11afe8943a5"),
            (203, "1ed73b113d8d5071c0b24a0c9c329fbe9c850d9b0794bc69738a1e2275f752b4"),
            (204, "ba1e0b34044fd0bb9592f987b80b741ea244b3dabe185c80d5ede4def5215822"),
            (201, "60509b5f0fe16c6d8cb25a2f52e478d2418fef6e1ef7f8f41c04e2ac01403c68"),
            (202, "881772f266e01d8862d0bea87b4fa7b22477340e67df74aa36a0bdf489065183"),
            (203, "d67b5e91e23fe5d3ae871791756e920a5e46a4ff46927c31e16d03fe7cf2ab98"),
            (204, "06199c28cdcf694f795a8be6575061b395c60a3eb95ec496e2f3d4c990f751aa"),
            (205, "a9f5c7deb19a46eb78f9123edf80cac458e370445b1a54cd9cacd32b60a4dea6"),
            (206, "348432f43001651e5b01cae74accebc17d93ee63e045ac5a75ecbfbdfdea651f"),
            (207, "e9d04c4daf190a71c33ce7c975c1f8b260e72352511e61bb3cab2e46d2acfa9e"),
            // The first versions with widgets, before the house style.
            (201, "886b1d25fa9a02463f679739aef443f362c46b64ca36c32a61563b32ebbf5e01"),
            (202, "7b441550f4917af5473f8f540cde4a7dc7286422a2911a93b2ad6a20e61c27b0"),
            (203, "e911119cc7ad59a74764ac2dd1766bfe79564149cdf0200065d612df94743eb7"),
            (204, "56faa19382aef46955c4eb97a4ea4a38ae6c34b8265c7d4ab84713245bfdba06"),
            (205, "ac4e5b6058fc2988d3204cc8f07122a00981f4c68dad5c46a91778c093246e77"),
            (206, "21aff8c3bd3a29fbc157de219d5d9d86eeadc4fae667ee74f3b65f0e768b9275"),
            (207, "5128df18d7fa18554f05627aab21661e9a5127952a87adb50be4783ed2eb7183"),
            // Shipped in 1.0.0 to 1.0.4: Research Brief's first version and
            // Repo Digest's first two wordings.
            (206, "fb19639f5d365f9cce5f9b00540fa7ac0ab87223c8644082fe6bedbb0708ec93"),
            (207, "5012a20d7c1f83bc0531025f379d17607b8e5720303cebf5bef83a87a5430267"),
            (207, "efe7bfe7ab09f5de76c6243a68b9b6682a6b3ac42e559233a64859720325930c"),
        ]
        var prints: [UUID: Set<String>] = [:]
        for (number, print) in earlier {
            guard let id = UUID(uuidString: "0f5c1a4e-6b7d-4c1a-9a01-000000000\(number)") else { continue }
            prints[id, default: []].insert(print)
        }
        return prints
    }()

    /// A definition as the upgrade compares it: its sorted encoding with
    /// every slot local only, since the seed opens the writer to the cloud
    /// when the brain runs there.
    nonisolated static func fingerprint(_ definition: WorkflowDefinition) -> String {
        var copy = definition
        for index in copy.modelSlots.indices { copy.modelSlots[index].locality = .localOnly }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(copy) else { return "" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Moves each installed default workflow that still holds an earlier
    /// bundled definition to the bundled version, keeping its slots'
    /// locality, bindings, name and automation. One the person edited is
    /// left alone. Returns the upgraded ids.
    @discardableResult
    static func upgradeUneditedDefaultWorkflows(
        store: InstalledWorkflowStore = .shared, bundled templates: [Template]? = nil,
        earlier earlierBundledFingerprints: [UUID: Set<String>] = earlierBundledFingerprints
    ) -> [UUID] {
        var upgraded: [UUID] = []
        for bundled in templates ?? bundledDefaultWorkflows() {
            guard let installed = store.workflow(templateID: bundled.id),
                let next = upgrade(installed, to: bundled, earlier: earlierBundledFingerprints)
            else { continue }
            do {
                try store.save(next, reviewed: true)
                upgraded.append(next.id)
            } catch {
                print("[Osaurus] Default workflow \(bundled.name) did not upgrade: \(error)")
            }
        }
        return upgraded
    }

    /// `installed` on the bundled version, keeping its slots' locality; nil
    /// when it is edited, already current, or not a default.
    static func upgrade(
        _ installed: InstalledWorkflow, to bundled: Template,
        earlier earlierBundledFingerprints: [UUID: Set<String>] = earlierBundledFingerprints
    ) -> InstalledWorkflow? {
        guard let earlier = earlierBundledFingerprints[bundled.id],
            installed.templateVersion < bundled.version,
            earlier.contains(fingerprint(installed.definition)),
            case .workflow(var definition) = bundled.payload
        else { return nil }
        let localities = Dictionary(
            installed.definition.modelSlots.map { ($0.slot, $0.locality) }, uniquingKeysWith: { first, _ in first })
        for index in definition.modelSlots.indices {
            if let kept = localities[definition.modelSlots[index].slot] {
                definition.modelSlots[index].locality = kept
            }
        }
        var template = bundled
        template.payload = .workflow(definition)
        var next = installed
        next.template = template.sealed()
        next.templateVersion = bundled.version
        return next
    }

    /// The first-run Privacy Filter: on, regex layer only, review sheet on.
    /// Written only when no file exists, so a choice already made stands.
    static func writePrivacyFilterIfMissing() {
        guard PrivacyFilterStore.load() == nil else { return }
        var config = PrivacyFilterConfiguration.freshInstall()
        config.enabled = true
        config.aiDetectionEnabled = false
        config.defaultReviewPolicy = .ask
        PrivacyFilterStore.save(config)
    }

    // MARK: - Bundled resources

    static func template(for teammate: Teammate) -> Template? {
        loadBundled(teammate.resourceName)
    }

    static func bundledDefaultWorkflows() -> [Template] {
        defaultWorkflowResourceNames.compactMap(loadBundled)
    }

    /// Bundled team resources live outside `Templates/` and without
    /// `-template-` in their names, so the template gallery does not list
    /// them for installs that never get the team.
    static func loadBundled(_ name: String) -> Template? {
        let url =
            Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Team")
            ?? Bundle.module.url(forResource: name, withExtension: "json")
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8),
            let template = try? Template.parse(text)
        else {
            assertionFailure("Bundled team resource failed to load: \(name)")
            return nil
        }
        return template
    }
}
