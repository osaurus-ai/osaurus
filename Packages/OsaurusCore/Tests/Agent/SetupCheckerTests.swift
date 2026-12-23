//
//  SetupCheckerTests.swift
//  OsaurusCoreTests
//
//  The first-run gate must catch exactly the things a creator cannot grant
//  on someone else's Mac, and nothing else: a clean agent must never be
//  prompted, and a folder path without a bookmark must always block.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct SetupCheckerTests {

    private func env(
        tools: Set<String> = ["fetch", "time"],
        locals: [String] = ["mlx-community/Qwen3-4bit"],
        granted: Set<SystemPermission> = [.accessibility, .automation],
        bookmarkOK: Bool = true,
        collections: Set<UUID> = []
    ) -> SetupChecker.Environment {
        SetupChecker.Environment(
            registeredToolNames: tools,
            modelCatalog: ConfigModelReference.Catalog(localModelIds: locals, providers: []),
            isPermissionGranted: { granted.contains($0) },
            bookmarkResolves: { _ in bookmarkOK },
            knowledgeCollectionExists: { collections.contains($0) })
    }

    private func agent() -> Agent {
        AgentManager.newCustomAgentRecord(name: "Probe")
    }

    @Test
    func cleanAgent_hasNoItems() {
        var a = agent()
        a.defaultModel = "mlx-community/Qwen3-4bit"
        a.toolSelectionMode = .manual
        a.manualToolNames = ["fetch"]
        #expect(SetupChecker.check(a, environment: env()).isClean)
    }

    @Test
    func folderPathWithoutBookmark_blocks() {
        var a = agent()
        a.workingFolderPath = "/Users/someone/Downloads/Medical Stuff"
        a.workingFolderBookmark = nil
        let report = SetupChecker.check(a, environment: env())
        #expect(report.hasBlockers)
        #expect(report.blocking.first?.kind == .workingFolder)
    }

    /// Keeper waiting on Downloads is asked for it in place; any other gap
    /// goes to the full setup card, which keeps its buttons.
    @Test
    func aTeammateWaitingOnlyOnDownloads_isAskedForTheFolder() throws {
        let downloads = try #require(FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
        var keeper = agent()
        keeper.sourceTemplateID = Teammate.keeper.templateID
        keeper.workingFolderPath = downloads.path
        keeper.workingFolderBookmark = nil
        let report = SetupChecker.check(keeper, environment: env())
        #expect(AgentSetupPromptCoordinator.waitingFolder(in: report, for: keeper) == downloads.standardizedFileURL.path)

        var custom = keeper
        custom.sourceTemplateID = nil
        #expect(AgentSetupPromptCoordinator.waitingFolder(in: report, for: custom) == nil, "not a teammate")

        var elsewhere = keeper
        elsewhere.workingFolderPath = "/Users/someone/Projects/app"
        let elsewhereReport = SetupChecker.check(elsewhere, environment: env())
        #expect(AgentSetupPromptCoordinator.waitingFolder(in: elsewhereReport, for: elsewhere) == nil)

        var alsoNeedsAModel = keeper
        alsoNeedsAModel.defaultModel = "qwen3-coder-next-mlx"
        let both = SetupChecker.check(alsoNeedsAModel, environment: env())
        #expect(AgentSetupPromptCoordinator.waitingFolder(in: both, for: alsoNeedsAModel) == nil)
    }

    @Test
    func staleBookmark_blocks_andResolvingBookmarkDoesNot() {
        var a = agent()
        a.workingFolderPath = "/tmp/x"
        a.workingFolderBookmark = Data([1, 2, 3])
        #expect(SetupChecker.check(a, environment: env(bookmarkOK: false)).hasBlockers)
        #expect(SetupChecker.check(a, environment: env(bookmarkOK: true)).isClean)
    }

    @Test
    func missingModel_blocks() {
        var a = agent()
        a.defaultModel = "qwen3-coder-next-mlx"
        let report = SetupChecker.check(a, environment: env())
        #expect(report.blocking.map(\.kind) == [.model])
    }

    private func downloading(standIn: String?) -> SetupChecker.Environment {
        var e = env()
        e.modelDownloading = { $0 == "mlx-community/Gemma-4-4bit" }
        e.modelStandIn = { _ in standIn }
        return e
    }

    /// A fresh install pins each teammate to the model still downloading;
    /// its hand-offs run on the Cloud stand-in until it lands.
    @Test
    func aModelStillDownloading_withAStandIn_isAdvisory() {
        var a = agent()
        a.lastUsedModel = "mlx-community/Gemma-4-4bit"
        let report = SetupChecker.check(a, environment: downloading(standIn: "osaurus/router-auto"))
        #expect(!report.hasBlockers)
        #expect(report.items.map(\.kind) == [.model])
        #expect(report.items.first?.isModelDownloading == true)
        #expect(report.items.first?.detail.contains("still downloading") == true)
    }

    @Test
    func aModelStillDownloading_withNoStandIn_orALock_blocks() {
        var a = agent()
        a.lastUsedModel = "mlx-community/Gemma-4-4bit"
        let noStandIn = SetupChecker.check(a, environment: downloading(standIn: nil))
        #expect(noStandIn.blocking.map(\.kind) == [.model])
        #expect(noStandIn.blocking.first?.detail.contains("still downloading") == true)
        #expect(noStandIn.blocking.first?.isModelDownloading == false)

        a.defaultModel = "mlx-community/Gemma-4-4bit"
        let locked = SetupChecker.check(a, environment: downloading(standIn: "osaurus/router-auto"))
        #expect(locked.blocking.map(\.kind) == [.model])
        #expect(locked.blocking.first?.detail.contains("still downloading") == true)
    }

    @Test
    func aDownloadingModel_doesNotExcuseAFolderWithoutABookmark() {
        var a = agent()
        a.lastUsedModel = "mlx-community/Gemma-4-4bit"
        a.workingFolderPath = "/Users/someone/Downloads"
        a.workingFolderBookmark = nil
        let report = SetupChecker.check(a, environment: downloading(standIn: "osaurus/router-auto"))
        #expect(report.blocking.map(\.kind) == [.workingFolder])
        #expect(!report.items.allSatisfy { $0.isModelDownloading })
    }

    @Test
    func knowledgeOnWithoutCollections_isAdvisory() {
        var a = agent()
        a.settings.knowledgeEnabled = true
        a.settings.knowledgeCollectionIds = [UUID()]  // exists nowhere here
        let report = SetupChecker.check(a, environment: env())
        #expect(!report.hasBlockers)
        #expect(report.items.map(\.kind) == [.knowledgeCollection])
    }

    @Test
    func computerUseWithoutAccessibility_blocks() {
        var a = agent()
        a.settings.computerUseEnabled = true
        let report = SetupChecker.check(a, environment: env(granted: []))
        #expect(report.blocking.map(\.value) == [SystemPermission.accessibility.rawValue])
    }

    @Test
    func unknownManualTools_areAdvisory_autoModeIgnored() {
        var a = agent()
        a.toolSelectionMode = .manual
        a.manualToolNames = ["fetch", "linear_search", "notes_create"]
        let report = SetupChecker.check(a, environment: env())
        #expect(!report.hasBlockers)
        #expect(report.items.first?.value == "linear_search, notes_create")
        a.toolSelectionMode = .auto
        #expect(SetupChecker.check(a, environment: env()).isClean)
    }
}

@MainActor
struct SetupStateStoreTests {

    @Test
    func markClearPrune_persistAcrossReads() throws {
        let previous = OsaurusPaths.overrideRoot
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-setup-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        OsaurusPaths.overrideRoot = root
        defer {
            OsaurusPaths.overrideRoot = previous
            try? FileManager.default.removeItem(at: root)
        }
        let store = SetupStateStore.shared
        store.resetForTesting()
        let a = UUID(), b = UUID()
        store.markNeedsSetup(a)
        store.markNeedsSetup(b)
        store.markNeedsSetup(a)  // idempotent
        #expect(store.pending == [a, b])
        let onDisk = try JSONSerialization.jsonObject(
            with: Data(contentsOf: SetupStateStore.fileURL)) as? [String: Any]
        #expect((onDisk?["pending"] as? [String])?.count == 2)
        store.clear(a)
        #expect(store.pending == [b])
        store.prune(existing: [])
        #expect(store.pending.isEmpty)
    }
}

/// Source pins in the repo's wiring-guard style: a gate nobody calls is how
/// the first-run check silently regresses.
struct AgentSetupWiringGuardTests {
    private func source(_ relativePath: String) throws -> String {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // Agent/
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // OsaurusCore/
        return try String(contentsOf: packageRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test
    func creationHook_marksNeedsSetup() throws {
        let manager = try source("Managers/AgentManager.swift")
        #expect(manager.contains("SetupStateStore.shared.markNeedsSetup(agent.id)"))
        #expect(manager.contains("SetupStateStore.shared.clear(id)"))
    }

    @Test
    func delegation_runsTheSetupGate() throws {
        let workflows = try source("Tools/Workflow/WorkflowTools.swift")
        #expect(workflows.contains("agentSetupRefusal(agentID: id, tool: tool, check: setupCheck)"))
    }

    @Test
    func chatAdoption_promptsForSetup() throws {
        let state = try source("Managers/Chat/ChatWindowState.swift")
        #expect(state.contains("AgentSetupPromptCoordinator.shared.agentShown(newAgentId, windowId: windowId)"))
    }
}

struct AgentSetupTemplateGroupTests {

    @Test
    func addingTemplateGroupTools_addsAvailableGroupOnly() {
        var agent = Agent(name: "Plato")
        agent.toolSelectionMode = .manual
        agent.manualToolNames = ["web_search"]
        let updated = SetupChecker.addingTemplateGroupTools(
            to: agent,
            groups: [.mcpServer("Underwriting"), .plugin("osaurus.vision")],
            available: [.mcpServer("Underwriting"): ["uw_case_get", "uw_apps_list"]])
        #expect(updated.manualToolNames == ["web_search", "uw_case_get", "uw_apps_list"])
    }

    @Test
    func addingTemplateGroupTools_keepsDeliberateTrim() {
        var agent = Agent(name: "Plato")
        agent.toolSelectionMode = .manual
        agent.manualToolNames = ["uw_case_get"]
        let updated = SetupChecker.addingTemplateGroupTools(
            to: agent, groups: [.mcpServer("Underwriting")],
            available: [.mcpServer("Underwriting"): ["uw_case_get", "uw_apps_list"]])
        #expect(updated.manualToolNames == ["uw_case_get"])
    }

    @Test
    func canBind_onlyModelsThatCanRunTheSlot() {
        var e = SetupChecker.Environment(
            registeredToolNames: [],
            modelCatalog: ConfigModelReference.Catalog(
                localModelIds: ["mlx-community/Qwen3-4bit", "foundation"], providers: []),
            isPermissionGranted: { _ in true }, bookmarkResolves: { _ in true }, knowledgeCollectionExists: { _ in true })
        e.structuredOutput = { id, _ -> StructuredOutputSupport in
            id == "foundation" ? .supported : .unsupported("no constrained decoding")
        }
        let slot = ModelRequirement(slot: "main")
        #expect(SetupChecker.canBind("foundation", to: slot, environment: e))
        #expect(!SetupChecker.canBind("mlx-community/Qwen3-4bit", to: slot, environment: e), "can't enforce a schema")
        #expect(!SetupChecker.canBind("not-installed/model", to: slot, environment: e), "doesn't resolve here")
    }
}
