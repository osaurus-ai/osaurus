//
//  DelegationGuidanceTests.swift
//  OsaurusCoreTests — Subagent framework
//
//  The custom-agent delegation prompt and schema: one tool (`run_workflow`),
//  one parallelism rule, one follow-up rule, and the launching agent's
//  actual runnable targets. Availability lifecycle coverage lives in
//  SpawnTargetAvailabilityTests.
//

import Foundation
import Testing

@testable import OsaurusCore

struct DelegationGuidanceTests {

    private func agent(
        _ name: String,
        id: UUID = UUID(uuidString: "5E80D9D2-B821-4B43-AE3B-8C0C7F83E005")!,
        description: String? = nil,
        modelId: String? = nil,
        isLocal: Bool? = nil,
        provider: String? = nil,
        folder: String? = nil
    ) -> SpawnAgentDescriptor {
        SpawnAgentDescriptor(
            id: id,
            name: name,
            description: description,
            modelId: modelId,
            isLocal: isLocal,
            providerName: provider,
            workingFolderPath: folder
        )
    }

    // MARK: - Renderer: descriptor detail

    @Test("the agent list renders name, description, model locality, and own folder")
    func agentLinesCarryDescriptorDetail() {
        let text = SystemPromptTemplates.delegationGuidance(
            agents: [
                agent(
                    "sparky",
                    description: "Concise helper",
                    modelId: "qwen3-4b-4bit",
                    isLocal: true
                ),
                agent(
                    "cloudy",
                    id: UUID(uuidString: "4A78F152-34AC-4867-AD7C-CB5FB6905E70")!,
                    description: "Frontier reasoning",
                    modelId: "gpt-4o-mini",
                    isLocal: false,
                    provider: "OpenAI",
                    folder: "/Users/me/Project"
                ),
            ]
        )

        #expect(text.contains("## Delegating work (run_workflow)"))
        #expect(text.contains("exact name as `workflow`"))
        #expect(text.contains("\"name\":\"sparky\""))
        #expect(text.contains("\"description\":\"Concise helper\""))
        #expect(text.contains("5E80D9D2-B821-4B43-AE3B-8C0C7F83E005"))
        #expect(text.contains("model: qwen3-4b-4bit (local)"))
        #expect(text.contains("\"name\":\"cloudy\""))
        #expect(text.contains("\"description\":\"Frontier reasoning\""))
        #expect(text.contains("gpt-4o-mini (remote) via OpenAI"))
        #expect(text.contains("own folder: /Users/me/Project"))
    }

    @Test("an empty pool renders the rules but no agent list")
    func emptyPoolRendersNoList() {
        let text = SystemPromptTemplates.delegationGuidance(agents: [])
        #expect(text.contains("`run_workflow`"))
        #expect(!text.contains("Your agents"))
    }

    // MARK: - One delegation story

    @Test("no spawn_agent vocabulary renders")
    func spawnVocabularyIsGone() {
        let text = SystemPromptTemplates.delegationGuidance(agents: [agent("helper")])
        #expect(!text.contains("spawn_agent"))
        #expect(!text.contains("spawn_model"))
        #expect(!text.contains("spawn_batch"))
        #expect(!text.contains("`background: true`"))
        #expect(!text.contains("target_type"))
    }

    @Test("several independent tasks are several run_workflow calls in one message")
    func parallelStoryIsUnified() {
        let text = SystemPromptTemplates.delegationGuidance(agents: [agent("helper")])
        #expect(text.contains("call `run_workflow` several times in the SAME message"))
        #expect(text.contains("each call returns its own answer"))
        #expect(text.contains("as soon as memory allows"))
    }

    @Test("follow-ups use continue with the session_id; needs_input is answered the same way")
    func followUpRuleIsPresent() {
        let text = SystemPromptTemplates.delegationGuidance(agents: [agent("helper")])
        #expect(text.contains("`\"continue\"`"))
        #expect(text.contains("`session_id`"))
        #expect(text.contains("`needs_input: true`"))
    }

    @Test("the delegation schema offers only the agent's names, a task, and an optional continue")
    func delegationSpecIsClosed() throws {
        let base = RunWorkflowTool().asOpenAITool()
        let spec = RunWorkflowTool.delegationSpec(base, agentNames: ["Writer", " Writer ", "Reviewer@Team", ""])
        #expect(RunWorkflowTool.isDelegationSpec(spec))
        #expect(!RunWorkflowTool.isDelegationSpec(base))
        #expect(spec.function.description?.contains("`input.continue`") == true)

        let params = try #require(spec.function.parameters?.objectValue)
        #expect(params["additionalProperties"]?.boolValue == false)
        let props = try #require(params["properties"]?.objectValue)
        let names = props["workflow"]?.objectValue?["enum"]?.arrayValue?.compactMap(\.stringValue)
        #expect(names == ["Writer", "Reviewer@Team"])
        let input = try #require(props["input"]?.objectValue)
        #expect(input["additionalProperties"]?.boolValue == false)
        #expect(input["required"]?.arrayValue?.compactMap(\.stringValue) == ["task"])
        #expect(Set(input["properties"]?.objectValue?.keys.map { $0 } ?? []) == ["task", "continue"])
    }

    // MARK: - Working folder / deliverables

    @Test("with a launcher folder, folder-less agents inherit it and deliverables go to disk")
    func launcherFolderInheritance() {
        let text = SystemPromptTemplates.agentWorkingFolderGuidance(
            agents: [agent("helper")],
            launcherHasFolder: true
        )
        #expect(text.contains("only `run_workflow` and `clarify` are removed"))
        #expect(text.contains("work in YOUR working folder"))
        #expect(text.contains("save deliverables"))
        #expect(text.contains("`file_read`"))
        #expect(text.contains("`share_artifact`"))
    }

    @Test("no folder anywhere: agents cannot write files, results come back in the answer")
    func noFolderAnywhere() {
        let text = SystemPromptTemplates.agentWorkingFolderGuidance(
            agents: [agent("helper")],
            launcherHasFolder: false
        )
        #expect(text.contains("cannot write files to disk"))
        #expect(text.contains("`share_artifact`"))
        #expect(!text.contains("YOUR working folder"))
    }

    @Test("agents with their own folder are named and win over inheritance")
    func ownFolderIsNamed() {
        let text = SystemPromptTemplates.agentWorkingFolderGuidance(
            agents: [
                agent("helper"),
                agent(
                    "coder", id: UUID(uuidString: "4A78F152-34AC-4867-AD7C-CB5FB6905E70")!,
                    folder: "/Users/me/Repo"),
            ],
            launcherHasFolder: true
        )
        #expect(text.contains("coder work in their own folder"))
        #expect(text.contains("work in YOUR working folder"))
    }

    // MARK: - Workspace agents

    @Test("shared agents render as Name@Workspace with owner, address, and the no-folder caveat")
    func workspaceAgentsRender() throws {
        let ref = try #require(
            WorkspaceAgentRef(
                key: "ws-team:0x0123456789abcdef0123456789abcdef01234567"
            )
        )
        let text = SystemPromptTemplates.delegationGuidance(
            agents: [],
            workspaceAgents: [
                SpawnWorkspaceAgentDescriptor(
                    ref: ref,
                    name: "Reviewer",
                    description: "Reviews PRs",
                    workspaceName: "Team",
                    ownerName: "Ana"
                )
            ]
        )
        #expect(text.contains("Teammates' shared agents"))
        #expect(text.contains("pass `Name@Workspace` as `workflow`"))
        #expect(text.contains("\"name\":\"Reviewer@Team\""))
        #expect(text.contains("Reviews PRs"))
        #expect(text.contains("owner: Ana"))
        #expect(text.contains(ref.agentAddress))
        #expect(text.contains("cannot see your folder"))
        #expect(text.contains("put the content in `task`"))
        #expect(text.contains("offline"))
        // Presence is deliberately absent so the prompt stays byte-stable.
        #expect(!text.contains("online"))
    }

    @Test("settings lookup is never delegated")
    func settingsLookupIsNotAWorkerJob() {
        let text = SystemPromptTemplates.delegationGuidance(agents: [agent("helper")])
        #expect(text.contains("never delegated"))
        #expect(text.contains("`osaurus_help`"))
        #expect(text.contains("`osaurus_config`"))
    }
}
