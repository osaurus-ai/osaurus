//
//  SyncDeviceFeedContract.swift
//  osaurus
//
//  App data for what an iPhone does with a Mac besides chatting
//  (docs/SYNC_MOBILE_CONTRACT.md): the Mac's attention feed, and managing
//  its agents. Each lives in one synced conversation per Mac, tagged
//  `ai.osaurus.kind` and `ai.osaurus.device` like the agent directory.
//  The Mac writes the state namespaces; the user's iPhones write the
//  answer and request namespaces.
//

import Foundation
import OsaurusSync

enum SyncDeviceFeedContract {
    static let attentionKind = "attention"
    static let manageKind = "manage"

    /// Mac: what needs the user, and what was settled recently.
    static let attentionNamespace = "ai.osaurus.attention/1"
    /// iPhone: answers to attention items. One namespace per iPhone,
    /// `<prefix><device key>`; the unsuffixed one is read for one release.
    static let attentionAnswerNamespace = "ai.osaurus.attention-answer/1"
    static let attentionAnswerNamespacePrefix = "ai.osaurus.attention-answer/1/"
    /// Mac: its agents and chat models.
    static let manageStateNamespace = "ai.osaurus.manage-state/1"
    /// iPhone: changes to make. Per iPhone like the attention answers.
    static let manageRequestNamespace = "ai.osaurus.manage-request/1"
    static let manageRequestNamespacePrefix = "ai.osaurus.manage-request/1/"
    /// Mac: how each change went, per requesting iPhone.
    static let manageResultNamespace = "ai.osaurus.manage-result/1"
    static let manageResultNamespacePrefix = "ai.osaurus.manage-result/1/"

    static func attentionAnswerNamespace(device: String) -> String { attentionAnswerNamespacePrefix + device }
    static func manageRequestNamespace(device: String) -> String { manageRequestNamespacePrefix + device }
    static func manageResultNamespace(device: String) -> String { manageResultNamespacePrefix + device }

    /// What this build does beyond `docs/SYNC_MOBILE_CONTRACT.md` v1, listed
    /// in the agent directory so an iPhone checks before relying on it.
    static let features = [
        "per_device_answers",
        "presence",
        "host_run_options",
        "run_progress",
        "context_usage",
        "manage_models",
        "agent_detail",
        "set_tool",
        "warm",
        "attention_detail",
        "privacy_review",
        "image_runs",
        "workspace_agents",
        "artifact_blobs",
        "history_filters",
        "continue_own_chats",
        "workflow_forms",
        "workflow_runs",
        "workflow_library",
        "workflow_outputs",
        "workflow_details",
        "workflow_push",
        "agent_calls",
        "workflow_step_details",
        "directory_models",
        "manage_workflows",
        "workflow_file_inputs",
        "workflow_live_steps",
        "workflow_run_approvals",
        "workflow_file_fetch",
        "callback_inbox",
        "workflow_architect",
        "workflow_step_edit",
        "workflow_setup",
        "workflow_recovery",
        "mac_paths",
        "mac_paths_paged",
        "workflow_test_file_inputs",
        "workflow_cancel",
        "workflow_publish",
        "privacy_settings",
        "router_link",
        "agent_abilities",
        "agent_model_lock",
    ]

    /// Each device's record under `prefix`, keyed by device key. With
    /// `writtenByThatDevice`, a value another device signed is dropped:
    /// requests and answers name their writer, results name their reader.
    /// With `signedOnly`, an unsigned value is dropped too: one written before 0.1.0-beta.6 is let
    /// through elsewhere, but these records came later, so an unsigned one names no writer to trust.
    static func perDevice<T: Decodable>(
        _ type: T.Type,
        prefix: String,
        in conversation: Conversation,
        writtenByThatDevice: Bool,
        signedOnly: Bool = false
    ) -> [String: T] {
        var result: [String: T] = [:]
        for entry in conversation.appData where entry.namespace.hasPrefix(prefix) {
            let device = String(entry.namespace.dropFirst(prefix.count))
            guard !device.isEmpty,
                !writtenByThatDevice || SyncHostedRunContract.isSigned(entry, byNamespaceDevice: device),
                !signedOnly || SyncHostedRunContract.signatureState(of: entry).signer != nil,
                let decoded = try? JSONDecoder().decode(type, from: entry.bytes)
            else { continue }
            result[device] = decoded
        }
        return result
    }

    /// Names of the user's other devices that are still in the account.
    static func deviceNames(_ devices: [Device]) -> [String: String] {
        var names: [String: String] = [:]
        for device in devices where !device.isSelf && !device.revoked {
            names[device.id] = device.name.isEmpty ? L("Your iPhone") : device.name
        }
        return names
    }

    /// Settled items the attention feed keeps after the pending ones.
    static let recentLimit = 20
    /// Requests and answers older than this are ignored.
    static let requestTTLMs: Int64 = 24 * 3600 * 1000

    // MARK: - Attention

    /// `action` is one the item offers: `approve`, `deny`,
    /// `allow_for_conversation`, `reply` (with `text`) or `dismiss`; or
    /// `submit` (with `values`) for a `workflow_dialog` that carries its form.
    struct AttentionAnswer: Codable, Equatable, Sendable {
        var action: String
        var text: String?
        /// `privacy_review` with `approve`: the detections to replace with
        /// their placeholders. Missing redacts every detection.
        var redact: [String]?
        /// `submit`: the form's answers by field key.
        var values: [String: JSONValue]?
        var answeredMs: Int64

        init(
            action: String, text: String? = nil, redact: [String]? = nil, values: [String: JSONValue]? = nil,
            answeredMs: Int64
        ) {
            self.action = action
            self.text = text
            self.redact = redact
            self.values = values
            self.answeredMs = answeredMs
        }
    }

    /// The answer that fills in a workflow form from the iPhone.
    static let submitAction = "submit"

    struct AttentionAnswers: Codable, Equatable, Sendable {
        var v: Int = 1
        var answers: [String: AttentionAnswer]

        init(answers: [String: AttentionAnswer]) {
            self.answers = answers
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
            let raw = try container.decodeIfPresent([String: Lenient<AttentionAnswer>].self, forKey: .answers) ?? [:]
            answers = raw.compactMapValues(\.value)
        }
    }

    static func outcome(for action: String) -> AttentionResolution.Outcome? {
        switch action {
        case "approve": return .approved
        case "deny": return .denied
        case "allow_for_conversation": return .allowedForConversation
        case "reply": return .replied
        case "dismiss": return .dismissed
        case "approve_rest": return .allowedForConversation
        default: return nil
        }
    }

    // MARK: - Managing agents

    struct ManagedAgent: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var description: String?
        var avatar: String?
        /// The Mac's Default agent: its model can change, nothing else.
        var isDefault: Bool?
        /// The model it runs, after defaults.
        var model: String?
        /// `model` is set in the agent's configuration, so its chats run on nothing else (`agent_model_lock`).
        var modelLocked: Bool?
        /// Nil for the Default agent.
        var settings: PhoneAgentEditing.Settings?
        /// Abilities the Mac keeps outside the agent's settings (`agent_abilities`); nil for the Default agent.
        var abilities: AgentAbilities? = nil
    }

    /// A custom agent's Abilities the iPhone can change (`agent_abilities`): which workflows it may call, and its
    /// calls. Kept apart from `settings`, which the paired phone's HTTP routes share.
    struct AgentAbilities: Codable, Equatable, Sendable {
        /// The workflows it may call, installed or run on a teammate's Mac, by id (lowercased).
        var workflows: [String]
        /// Phone Calls: it has call tools at all.
        var phoneCalls: Bool
        /// Call You: it may ring the iPhone on its own.
        var callYou: Bool
        /// Calls a Day, within `callsPerDayMin`...`callsPerDayMax`.
        var callsPerDay: Int
        var callsPerDayMin: Int
        var callsPerDayMax: Int
    }

    /// A workflow added from a workspace that runs on a teammate's Mac (`agent_abilities`).
    struct TeammateWorkflow: Codable, Equatable, Sendable {
        /// The id an agent's `workflows` lists (lowercased).
        var id: String
        var name: String
        /// Whose Mac runs it, as the Mac's list names it.
        var host: String
    }

    /// One unsaved draft and the Architect chat it is built in.
    struct ManagedDraft: Codable, Equatable, Sendable {
        var id: String
        /// The chat to continue it in; nil for one with no chat to open.
        var sessionId: String?
        var name: String
        var summary: String?
        var steps: Int
        /// The installed workflow it makes the next version of.
        var editing: String?
        /// A save the Architect proposed waits on the person.
        var saveWaiting: Bool?
        /// The steps changed and no test has passed since.
        var needsTest: Bool?
    }

    struct ManagedModel: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var provider: String
    }

    /// A teammate's agent shared to one of this Mac's workspaces, which the
    /// iPhone can chat with through this Mac (`workspaceAgent` on a session).
    struct WorkspaceAgent: Codable, Equatable, Sendable {
        var workspaceId: String
        var workspaceName: String
        /// The agent's address, as `AgentRef` names it.
        var address: String
        var name: String
        var ownerName: String?
        var avatar: String?
    }

    /// A filter the Mac's chat history offers: a project, a plugin or a
    /// workspace, as `GET /projects` lists them.
    struct HistoryFilter: Codable, Equatable, Sendable {
        var id: String
        var name: String
    }

    struct ManageState: Codable, Equatable, Sendable {
        var v: Int = 1
        var device: String
        var agents: [ManagedAgent]
        var models: [ManagedModel]
        var workspaceAgents: [WorkspaceAgent]?
        /// Matched against a chat's `projectId`, `sourcePluginId` and
        /// `workspace.workspaceId`.
        var projects: [HistoryFilter]?
        var plugins: [HistoryFilter]?
        var workspaces: [HistoryFilter]?
        /// Installed workflows and their input forms (`workflow_library`).
        var workflows: [ManagedWorkflow]?
        /// The iPhones this Mac holds a push registration for (`workflow_push`), by device key.
        var pushRegistered: [String]?
        /// The agent call this Mac is placing (`agent_calls`), until a minute after it ends.
        var call: CallState?
        /// The calls the user arranged (`callback_inbox`, §5.10).
        var callbacks: [ArrangedCall]?
        /// The Architect (`workflow_architect`, §5.11): the agent a chat that builds a workflow runs as. Never in
        /// `agents`; the phone opens it from its Workflows tab only.
        var architect: ManagedAgent?
        /// Unsaved drafts (`workflow_architect`, §5.11), as the Mac's Workflows sidebar lists them under Drafts,
        /// newest first: the phone's Drafts chip.
        var drafts: [ManagedDraft]?
        /// The Privacy Filter page's switches (`privacy_settings`).
        var privacy: PrivacySettings?
        /// The Osaurus ID this account's devices act as on the Osaurus Router (`router_link`); absent until this
        /// Mac linked the account as it is now.
        var routerLink: RouterLink?
        /// Workflows added from a workspace that run on a teammate's Mac (`agent_abilities`): what an agent's
        /// Abilities → Workflows lists under On Teammates' Macs. Only their names and whose Mac runs them.
        var teammateWorkflows: [TeammateWorkflow]? = nil
        var updatedMs: Int64
    }

    /// This Mac's Osaurus ID, linked on the Osaurus Router for the account `root` (`router_link`): the account's
    /// iPhones sign Help and push registration with their device keys and act as `address`.
    struct RouterLink: Codable, Equatable, Sendable {
        var address: String
        var root: String
    }

    /// The Privacy Filter page's switches (`privacy_settings`): Scrub Personal Data, Skip Code Blocks, and
    /// Encrypt Chats With Attested Models. Also `setPrivacy`'s answer.
    struct PrivacySettings: Codable, Equatable, Sendable {
        var enabled: Bool
        var skipCodeBlocks: Bool
        var encryptedChat: Bool
    }

    // MARK: Models and agent detail (messages in the manage conversation)

    /// Message app data on the manage conversation's models message: every
    /// model the Mac's picker lists, with `/models/picker`'s fields, and its
    /// favourites. `models` is a blob reference (`{"$blob": 0, "size": n}`)
    /// when the list is too large to sit inline.
    static let manageModelsNamespace = "ai.osaurus.manage-models/1"
    /// Message app data on an agent's detail message: what the agent list
    /// leaves out (system prompt, avatar image, tools).
    static let agentDetailNamespace = "ai.osaurus.agent-detail/1"
    /// Content of those messages, so they're never taken for chat.
    static let modelsMessageContent = "models"
    static let agentDetailMessageContent = "agent"
    /// Message app data on the manage conversation's workflows message (`manage_workflows`): the
    /// workflow library, `workflows` a blob reference when too large to sit inline.
    static let manageWorkflowsNamespace = "ai.osaurus.manage-workflows/1"
    static let workflowsMessageContent = "workflows"

    // MARK: Requests

    struct ManageRequest: Codable, Equatable, Sendable {
        enum Op: String, Codable, Sendable {
            case createAgent, updateAgent, setModel, setToolPreset, deleteAgent
            /// Heart or unheart a model: `key` (the row's `favorite_key`), `favorite`.
            case setFavorite
            /// `model`: answers with its options (`data`), as `/models/options` does.
            case getModelOptions
            /// `model`, `option`, `value` (a segment id or a bool; `clearValue` resets).
            case setModelOption
            /// `agentId`, `name` (the tool), and any of `enabled`, `agentEnabled`, `policy`.
            case setTool
            /// `agentId`, optional `model`: loads the model ahead of a voice call.
            case warm
            /// `scope` (the chat), `agentId`, optional `model`: writes the chat's
            /// `ai.osaurus.context-usage/1` and answers with it.
            case contextUsage
            /// `workflowId`, `input` (the form's values): starts the workflow and answers with its `runId`.
            case runWorkflow
            /// `runId`: writes a finished run's output message (§5.5) and answers once it's written.
            case workflowOutput
            /// `runId`, `fileId` (`workflow_file_fetch`): writes one of a finished run's files too large for its output
            /// as its own message, and answers once it's written.
            case workflowFile
            /// `callbackId` (`callback_inbox`): calls off an arranged call, ringing or not.
            case cancelCallback
            /// `sessionId`, `draftId`, `trigger` (`workflow_architect`): saves the draft the Architect proposed,
            /// as the save card's Save does, and answers with the installed workflow.
            case saveWorkflowDraft
            /// `sessionId`, `draftId` (`workflow_architect`): the save card's Not Now.
            case dismissWorkflowSave
            /// `workflowId`, `sessionId`, `fresh` (`workflow_architect`): answers `{"sessionId"}`, the chat to open:
            /// the latest Architect chat that edited the workflow, or (none, or `fresh`) the phone's new one, seeded.
            /// With `runId` (`workflow_recovery`): Ask Osaurus to Fix It, the failed run handed to the draft and
            /// `brief` answered, the message the phone sends.
            case editWorkflow
            /// `path` (`mac_paths`): one folder of this Mac's home, for answering a form's file or folder field.
            case listMacFolder
            /// `draftId` (`workflow_architect`): the Drafts list's Delete Draft, as the Mac's: the draft and its test
            /// runs go, its chat stays.
            case deleteWorkflowDraft
            /// `sessionId`, `draftId` (`workflow_architect`): the builder's Undo Last Change, as the Mac's preview
            /// has it.
            case undoWorkflowDraft
            /// `sessionId`, `draftId`, `input` (`workflow_architect`): the builder's Try It, one test run of the draft.
            case tryWorkflowDraft
            /// `sessionId`, `draftId`: the builder's Stop, while a try runs.
            case stopWorkflowDraftTry
            /// `runId` (`workflow_cancel`): stops a run still going, as the Mac's Stop does.
            case cancelWorkflowRun
            /// `sessionId`, `draftId`, `stepId`, `values`? (`workflow_step_edit`): the step's Edit Step sheet
            /// (`DraftStepForm`), with the phone's unsaved values when given.
            case workflowDraftStepForm
            /// `sessionId`, `draftId`, `stepId`, `values` (`workflow_step_edit`): the sheet's Save.
            case editWorkflowDraftStep
            /// `sessionId`, `draftId`, `stepId`, `model` (`workflow_step_edit`): the step's Runs On; nil or empty for
            /// the workflow's choice.
            case setWorkflowDraftStepModel
            /// `sessionId`, `draftId`, `stepId`, `bypassed` (`workflow_step_edit`): Bypass This Step / Run This Step.
            case setWorkflowDraftStepBypassed
            /// `sessionId`, `draftId`, `stepId` (`workflow_step_edit`): Delete Step.
            case deleteWorkflowDraftStep
            /// `sessionId`, `draftId`, `stepId` (`workflow_step_edit`): Test From This Step; answers `{"runId"}`.
            case testWorkflowDraftFromStep
            /// `workflowId`, `slot` (`workflow_setup`): the slot's Runs On choices, answered as `{"options"}`.
            case workflowModelChoices
            /// `workflowId`, `slot`, `model` (`workflow_setup`): the model a saved workflow's slot runs on; nil or
            /// empty for the workflow's choice.
            case setWorkflowModel
            /// `workflowId`, `key` (`workflow_setup`): a one-use key to seal the workflow key's value to, answered as
            /// `{"sealId", "sealKey"}`.
            case workflowSecretSealKey
            /// `workflowId`, `key`, `sealId`, `sealed` (`workflow_setup`): the value, sealed to that one-use key: only
            /// this Mac opens it. Stored as the Set Up sheet stores a key.
            case setWorkflowSecret
            /// `workflowId`, `key`, `path` (`workflow_setup`): the folder a workflow's folder `key` uses; only a path
            /// this Mac listed to the phone (`listMacFolder`).
            case setWorkflowFolder
            /// `sessionId`, `draftId` (`workflow_setup`): what a draft's test still needs, as the Set Up Test Run
            /// wizard opens on, answered as `{"steps"}` (its steps, each with every requirement). The setup ops take
            /// `sessionId` and `draftId` in place of `workflowId` to set a draft's test settings.
            case workflowDraftSetup
            /// `runId` (`workflow_recovery`): Retry from Failed Step, as the Mac's run page; answers `{"runId"}`.
            case retryWorkflowRun
            /// `workflowId` (`workflow_publish`): what the phone's Publish sheet needs (`WorkflowPublishForm`):
            /// whether it can be published, as whom, what is live, the listing to start from, and a one-use key to
            /// seal a password to.
            case workflowPublishForm
            /// `workflowId`, `visibility`, `name`?, `description`? (summary), `topics`?, `version`? (publish as this
            /// version, above the registry's), `sealId` + `sealed` for a password (`workflow_publish`): the Share
            /// sheet's Publish, signed by this Mac's Osaurus ID; answers `WorkflowPublishOutcome`.
            case publishWorkflow
            /// `workflowId`, `visibility`, `sealId` + `sealed` for a password (`workflow_publish`): Manage Published's
            /// visibility; answers `WorkflowPublishOutcome`.
            case setWorkflowVisibility
            /// `workflowId`, `name`?, `description`?, `topics`? (`workflow_publish`): the listing as the store shows
            /// it; answers `WorkflowPublishOutcome`.
            case editWorkflowListing
            /// `workflowId` (`workflow_publish`): Take Down. Its page stops working; publishing again brings it back.
            case unpublishWorkflow
            /// Any of `privacyEnabled`, `skipCodeBlocks`, `encryptedChat` (`privacy_settings`): the Privacy Filter
            /// page's switches; answers the `PrivacySettings` as they now are.
            case setPrivacy
            /// (`privacy_settings`) The Privacy Filter page's Forget Redactions in Every Conversation.
            case forgetRedactions
            /// `agentId`, `workflowId`, `enabled` (`agent_abilities`): whether a custom agent may call one installed
            /// workflow, or one run on a teammate's Mac, as Abilities → Workflows sets it. One workflow per request, so a
            /// phone that read an older list never undoes another device's change.
            case setAgentWorkflow
            /// `agentId` and any of `phoneCallsEnabled`, `callYouEnabled`, `callsPerDay` (`agent_abilities`): the
            /// agent's Phone Calls, Call You and Calls a Day, with the Mac's rules.
            case setAgentCalls
            /// An op this Mac's build doesn't know.
            case unsupported

            init(from decoder: Decoder) throws {
                let raw = try decoder.singleValueContainer().decode(String.self)
                self = Op(rawValue: raw).flatMap { $0 == .unsupported ? nil : $0 } ?? .unsupported
            }
        }

        var id: String
        var op: Op
        var agentId: String?
        var name: String?
        var description: String?
        var systemPrompt: String?
        var toolsEnabled: Bool?
        var memoryEnabled: Bool?
        var webSearchEnabled: Bool?
        var autonomousExecEnabled: Bool?
        var temperature: Float?
        var clearTemperature: Bool?
        var maxTokens: Int?
        var clearMaxTokens: Bool?
        /// `setModel`: nil or empty goes back to the default.
        var model: String?
        /// `setModel` (`agent_model_lock`): the choice comes from the agent's settings, so it sets the agent's model,
        /// and locks a custom agent to it (empty lets each chat choose). Without it, it is a model picked in a chat.
        var configure: Bool?
        /// `setToolPreset`: `all`, `essential` or `none`.
        var preset: String?
        /// `setFavorite`
        var key: String?
        var favorite: Bool?
        /// `setModelOption`
        var option: String?
        var value: JSONValue?
        var clearValue: Bool?
        /// `setTool`: Mac-wide on/off, the agent's own choice, `auto | ask | deny`.
        var enabled: Bool?
        var agentEnabled: Bool?
        var policy: String?
        /// `contextUsage`: the chat's conversation scope.
        var scope: String?
        /// `runWorkflow`
        var workflowId: String?
        var input: JSONValue?
        /// `runWorkflow` (`workflow_file_inputs`), `tryWorkflowDraft` (`workflow_test_file_inputs`): files the phone
        /// attached, by field key.
        var files: [String: WorkflowFileRef]?
        /// `workflowOutput`
        var runId: String?
        /// `workflowOutput` (`workflow_live_steps`): a run still going too, with its finished steps' details.
        var partial: Bool?
        /// `workflowFile`: the file's id in the run's output.
        var fileId: String?
        /// `cancelCallback`: the arranged call's id.
        var callbackId: String?
        /// `saveWorkflowDraft`, `dismissWorkflowSave`, `editWorkflow`: the Architect chat's session id.
        var sessionId: String?
        /// `saveWorkflowDraft`, `dismissWorkflowSave`: the draft the save card names.
        var draftId: String?
        /// `saveWorkflowDraft`: also create the automation the Architect proposed.
        var trigger: Bool?
        /// `editWorkflow`: start a new chat rather than continue the latest one that edited the workflow (the phone
        /// doesn't have that chat).
        var fresh: Bool?
        /// `listMacFolder`: the folder to list; nil for the starting places.
        var path: String?
        /// `listMacFolder` (`mac_paths_paged`): where the page starts in the folder, as the last page's `nextOffset`.
        var offset: Int?
        /// The `workflow_step_edit` ops: the draft's step.
        var stepId: String?
        /// `editWorkflowDraftStep`: the sheet's values by field key (`DraftStepField.key`), as text.
        var values: [String: JSONValue]?
        /// `setWorkflowDraftStepBypassed`
        var bypassed: Bool?
        /// `workflowModelChoices`, `setWorkflowModel`: the model slot.
        var slot: String?
        /// `setWorkflowSecret`: the one-use key's id (`workflowSecretSealKey`) and the value sealed to it.
        var sealId: String?
        var sealed: PairingKeyEnvelope.Sealed?
        /// `publishWorkflow`, `setWorkflowVisibility`: `public`, `hidden` (unlisted) or `password`.
        var visibility: String?
        /// `publishWorkflow`, `editWorkflowListing`: the store topics (`ListingTopic` ids), at most 3.
        var topics: [String]?
        /// `publishWorkflow`, `editWorkflowListing`: the runs to show as examples, by id, in order (at most 6); `[]`
        /// clears them, none leaves them.
        var exampleRunIds: [String]?
        /// `publishWorkflow`: publish as this version, the one the Mac offered after `version_not_newer`.
        var version: Int?
        /// `setPrivacy`: the switches to change; one left out stays as it is.
        var privacyEnabled: Bool?
        var skipCodeBlocks: Bool?
        var encryptedChat: Bool?
        /// `setAgentCalls` (`agent_abilities`).
        var phoneCallsEnabled: Bool?
        var callYouEnabled: Bool?
        var callsPerDay: Int?
        var requestedMs: Int64

        init(
            id: String, op: Op, agentId: String? = nil, name: String? = nil, description: String? = nil,
            systemPrompt: String? = nil, model: String? = nil, preset: String? = nil, key: String? = nil,
            favorite: Bool? = nil, option: String? = nil, value: JSONValue? = nil, enabled: Bool? = nil,
            agentEnabled: Bool? = nil, policy: String? = nil, scope: String? = nil, requestedMs: Int64
        ) {
            self.id = id
            self.op = op
            self.agentId = agentId
            self.name = name
            self.description = description
            self.systemPrompt = systemPrompt
            self.model = model
            self.preset = preset
            self.key = key
            self.favorite = favorite
            self.option = option
            self.value = value
            self.enabled = enabled
            self.agentEnabled = agentEnabled
            self.policy = policy
            self.scope = scope
            self.requestedMs = requestedMs
        }
    }

    /// A file the phone attached for one `runWorkflow` field: its message on the manage conversation and the
    /// attachment's hash there. A reference, never a path (`SyncWorkflowInputs`).
    struct WorkflowFileRef: Codable, Equatable, Sendable {
        var message: String
        var blob: String
    }

    struct ManageRequests: Codable, Equatable, Sendable {
        var v: Int = 1
        var requests: [ManageRequest]

        init(requests: [ManageRequest]) {
            self.requests = requests
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
            let raw = try container.decodeIfPresent([Lenient<ManageRequest>].self, forKey: .requests) ?? []
            requests = raw.compactMap(\.value)
        }
    }

    struct ManageResult: Codable, Equatable, Sendable {
        var ok: Bool
        /// `agent_not_editable`, `bad_request`, `sandbox_unavailable`,
        /// `agent_shared`, `tools_loading`, `agent_not_found`, `interrupted`,
        /// `failed`, `host_declined` (a device off this Mac's list).
        var error: String?
        var message: String?
        /// The new agent's id, for `createAgent`.
        var agentId: String?
        /// What a read op answers with (`getModelOptions`, `setModelOption`,
        /// `setTool`, `warm`, `contextUsage`).
        var data: JSONValue?
        var doneMs: Int64

        init(
            ok: Bool, error: String? = nil, message: String? = nil, agentId: String? = nil, data: JSONValue? = nil,
            doneMs: Int64
        ) {
            self.ok = ok
            self.error = error
            self.message = message
            self.agentId = agentId
            self.data = data
            self.doneMs = doneMs
        }
    }

    /// Longest `data` a result carries; larger answers fail with `too_large`.
    static let resultDataLimit = 16 * 1024

    struct ManageResults: Codable, Equatable, Sendable {
        var v: Int = 1
        var results: [String: ManageResult]
    }

    // MARK: - Conversations

    /// A record a newer version spells differently decodes to nil.
    struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    /// This device's conversation of `kind`, if it made one.
    /// Synced only: signing out and keeping chats leaves this device's old
    /// feeds behind as device-local copies that nothing else reads.
    static func conversation(kind: String, device: String, core: SyncCore) throws -> Conversation? {
        let tags = [
            Tag(key: SyncConversationMapper.TagKey.kind, value: kind),
            Tag(key: SyncConversationMapper.TagKey.device, value: device),
        ]
        let user = try core.userKey()
        let pinKey = "SyncSystemConversation.\(user).\(kind).\(device)"
        // The one used before, looked up by its scope: among many tagged ones (another user's
        // shared ones can carry the same tags) a list could leave it out, and the fallbacks below
        // would then pick another. Still checked to be synced and tagged as asked.
        if let pinned = UserDefaults.standard.string(forKey: pinKey),
            let conversation = try? core.conversation(scope: pinned),
            conversation.replication == .synced,
            tags.allSatisfy({ tag in conversation.tags.contains(tag) })
        {
            return conversation
        }
        let filter = ConversationFilter(tags: tags, replication: .synced, limit: 50)
        // Tags are ordinary conversation data, so a conversation another user shared with this one
        // could carry the same two and be taken for this Mac's own, and the requests in it run as this
        // user. So: the one used before, once found; else one no other user is in (agents may be);
        // else one holding app data `device` signed, which no other user's device can. The last is
        // for a conversation that still lists this user's identity from before a change of phrase, and
        // is never remembered: a conversation chosen only because no other was found mustn't keep its
        // place once the real one is. Remembered per account, so another account's, or the one before a
        // change of phrase, is never taken for this one's.
        let found = try core.conversationsFiltered(filter: filter)
        let me = "u:" + user
        if let own = found.first(where: { conversation in
            conversation.members.allSatisfy { !$0.principal.hasPrefix("u:") || $0.principal == me }
        }) {
            UserDefaults.standard.set(own.scope, forKey: pinKey)
            return own
        }
        return found.first { conversation in
            conversation.appData.contains {
                SyncHostedRunContract.signatureState(of: $0).signer?.lowercased() == device.lowercased()
            }
        }
    }

    /// This device's conversation of `kind`, made when missing.
    static func ensureConversation(kind: String, title: String, core: SyncCore) throws -> String {
        let me = core.deviceKey()
        if let existing = try conversation(kind: kind, device: me, core: core) { return existing.scope }
        let scope = try core.createConversation(title: title, replication: .synced)
        try core.setConversationTags(
            scope: scope,
            tags: [
                Tag(key: SyncConversationMapper.TagKey.device, value: me),
                Tag(key: SyncConversationMapper.TagKey.kind, value: kind),
            ].sorted { $0.key < $1.key }
        )
        offerSystemConversationsFirst(core: core)
        return scope
    }

    /// This Mac's agent directory goes to a catching-up iPhone before any chat: it can't list agents
    /// or open a chat without it, and on an account with hundreds of chats it otherwise waited behind
    /// them (`setOfferFirst`). Only the directory: the manage and attention conversations keep every
    /// request, result and change ever written, and offered first, a new iPhone spent its first
    /// minutes on their history while its recent chats waited. Called when the core opens and when
    /// one of them is made.
    nonisolated static func offerSystemConversationsFirst(core: SyncCore) {
        let me = core.deviceKey()
        let scope = { (kind: String) in (try? conversation(kind: kind, device: me, core: core))?.scope }
        // Fail only on a closed core; the next open sets them again.
        try? core.setOfferFirst(scopes: [SyncHostedRunContract.directoryKind].compactMap(scope))
        // After the chats: their history is the largest of all, and offered by activity it came first.
        // Until it is in, a new iPhone has no model options or workflows (a snapshot would fix that).
        try? core.setOfferLast(scopes: [manageKind, attentionKind].compactMap(scope))
    }
}
