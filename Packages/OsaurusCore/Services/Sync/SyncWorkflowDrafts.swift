//
//  SyncWorkflowDrafts.swift
//  osaurus
//
//  The Architect's drafts for the iPhone (`workflow_architect`,
//  docs/SYNC_MOBILE_CONTRACT.md §5.11). Each Architect chat's draft is written
//  on that chat's own conversation, so the phone shows what is being built
//  and the save card the Architect proposed; the chat's run ends with no
//  window to raise the card in. Saving, Not Now and editing an installed
//  workflow are manage requests its own device signed (`SyncManageFeed`).
//

import Combine
import Foundation
import OsaurusSync
import os

extension SyncDeviceFeedContract {
    /// Conversation app data on an Architect chat: its draft as it stands.
    static let workflowDraftNamespace = "ai.osaurus.workflow-draft/1"

    struct WorkflowDraftRecord: Codable, Equatable, Sendable {
        var v = 1
        var draftId: String
        var name: String
        var summary: String?
        /// The installed workflow the draft makes the next version of.
        var editing: DraftEditingInfo?
        /// In run order, with the fields a workflow page's steps have (`workflow_details`) and the builder's.
        var steps: [DraftStep]
        var inputs: [WorkflowInputField]
        /// Where it stands, as the Mac's living preview says it (`ArchitectPreviewPhase`): imagining, building,
        /// needsSomething, almostThere, readyToTry, trying, didntWork, worked, added, live. Kept open.
        var phase: String?
        /// What the Architect is doing to it, or how a try is going: the preview's live line.
        var liveLine: String?
        /// The Architect's own sentence for its latest change (`workflow_draft` `patch` `why`), in every phase: the
        /// phone's status line, so it says in the model's words what was done rather than a fixed phrase.
        var why: String?
        /// What has to be set up on this Mac before it can run.
        var blockers: [String]?
        /// The draft's examples, to fill the Try It form with.
        var examples: [DraftExample]?
        /// What the last try ran on, the phone's fields only (never a path or a secret): the form starts there.
        var prefill: [String: JSONValue]?
        /// The latest try.
        var lastTry: DraftTry?
        var outputs: [String]
        /// What stops a save, in the validator's words.
        var issues: [String]
        /// What it reads and writes on this Mac; `needs` is left empty.
        var access: WorkflowAccess?
        var tests: DraftTests
        /// The save the Architect proposed, waiting on the person.
        var save: DraftSave?
        /// Set once the draft as it stands is saved.
        var saved: DraftSaved?
        /// Something to undo: the draft's edit history isn't empty. Absent from a Desktop before Undo.
        var canUndo: Bool?
        /// When the draft last changed.
        var updatedMs: Int64
    }

    /// A step as the builder shows it: `name`, `kind`, `icon` and `badges` as a workflow page's step has them.
    struct DraftStep: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var kind: String
        var icon: String
        var badges: [WorkflowChip]
        /// What it does, in the Architect's words, when it wrote more than the name.
        var sentence: String?
        /// In the latest try (`WorkflowStoryView.StepState`): running, done, failed, skipped; nil before any.
        var state: String?
        /// The Architect's latest change touched it: it glows in.
        var changed: Bool?
        /// Opened, as the Mac's preview card has it (`ArchitectPreviewPanel.stepDetail`): what kind of step and
        /// where it runs ("Uses a model · …", "Asks you"), a glance at its instructions, and whether it is bypassed.
        /// Nil from a Desktop before them.
        var meta: String?
        var instructions: String?
        var bypassed: Bool?
    }

    struct DraftExample: Codable, Equatable, Sendable {
        var name: String
        var input: JSONValue
    }

    struct DraftTry: Codable, Equatable, Sendable {
        var runId: String
        var status: String
        /// "3 of 3 steps", "failed at Download".
        var progress: String
        var failedStep: String?
        var error: String?
        /// What it gave back, shortened.
        var output: String?
    }

    struct DraftEditingInfo: Codable, Equatable, Sendable {
        var workflowId: String?
        var name: String
        var version: Int
    }

    struct DraftTests: Codable, Equatable, Sendable {
        /// Since the steps last changed.
        var passed: Int
        var failed: Int
        /// The steps changed and no test has passed since; saving waits for one.
        var needsTest: Bool
        var blocker: String?
        /// Newest first.
        var runs: [DraftTestRun]
    }

    struct DraftTestRun: Codable, Equatable, Sendable {
        var runId: String
        var label: String
        /// `WorkflowRunStatus`: running, completed, failed, cancelled, …
        var status: String
        var failedStep: String?
        var error: String?
        var startedMs: Int64
    }

    struct DraftSave: Codable, Equatable, Sendable {
        var version: Int
        var changelog: String
        /// The installed workflow this save updates.
        var updates: String?
        /// What saving does to the installed workflow's name.
        var rename: String?
        /// What the tests proved, in one line.
        var evidence: String
        var trigger: DraftTrigger?
    }

    struct DraftTrigger: Codable, Equatable, Sendable {
        var name: String
        var summary: String
    }

    struct DraftSaved: Codable, Equatable, Sendable {
        var workflowId: String
        var name: String
        var version: Int
    }
}

@MainActor
final class SyncWorkflowDrafts {
    static let shared = SyncWorkflowDrafts()

    nonisolated static let log = Logger(subsystem: "ai.osaurus", category: "sync.workflow-drafts")
    private static let publishDebounce: Duration = .milliseconds(400)
    /// Drafts left alone longer than this aren't written again; their chats keep the last record.
    static let freshFor: TimeInterval = 14 * 24 * 3600
    static let stepLimit = 60
    static let inputLimit = 30
    static let testRunLimit = 5
    static let textLimit = 500

    private var started = false
    private var cancellables: Set<AnyCancellable> = []
    private var observers: [NSObjectProtocol] = []
    private var publishTask: Task<Void, Never>?
    /// The draft write in flight; the next waits for it.
    private var writeTask: Task<Void, Never>?
    /// What the next publish looks at: every draft, or only those testing these runs.
    private var dirtyAll = false
    private var dirtyRuns: Set<UUID>?
    /// The live runs as last seen, to tell which moved.
    private var lastLive: [UUID: WorkflowRun] = [:]
    /// What was last written for each draft, by session: a record is written only when it changed.
    private var written: [UUID: SyncDeviceFeedContract.WorkflowDraftRecord] = [:]

    private init() {}

    func start() {
        guard !started else { return }
        started = true
        let drafts = WorkflowDraftStore.shared
        drafts.$drafts.map { _ in () }
            .merge(with: drafts.$openSaves.map { _ in () })
            .merge(with: InstalledWorkflowStore.shared.$workflows.map { _ in () })
            // The Architect starting or stopping for another device: Building, or not.
            .merge(with: SyncHostRunner.shared.$runningFor.map { _ in () })
            // Parked on a question, or answered: Building, or not.
            .merge(
                with: NotificationCenter.default.publisher(for: BackgroundTaskManager.clarifyChanged).map { _ in () }
            )
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { SyncWorkflowDrafts.shared.schedulePublish() } }
            .store(in: &cancellables)
        // A test run moving changes its draft's evidence, not the draft: only the drafts it belongs to are looked at
        // again, so a workflow run unrelated to any draft rebuilds nothing.
        WorkflowRunStore.shared.$live
            .receive(on: DispatchQueue.main)
            .sink { live in
                MainActor.assumeIsolated {
                    let feed = SyncWorkflowDrafts.shared
                    let moved = live.values.filter { feed.lastLive[$0.id] != $0 }
                    let ended = feed.lastLive.values.filter { live[$0.id] == nil }
                    feed.lastLive = live
                    // A phone's test that ended needs no more routing to the phone.
                    for run in moved + ended where run.status.isTerminal || live[run.id] == nil {
                        SyncWorkflowDrafts.phoneTries.remove(run.id)
                    }
                    // A step's own run counts for the test it belongs to.
                    let runs = Set((moved + ended).flatMap { [$0.id] + [$0.caller.rootRunID].compactMap { $0 } })
                    guard !runs.isEmpty else { return }
                    feed.schedulePublish(runs: runs)
                }
            }
            .store(in: &cancellables)
        observers += SyncService.shared.observeCore(
            attach: { _ in
                let feed = SyncWorkflowDrafts.shared
                feed.written = [:]
                feed.schedulePublish()
            },
            detach: {})
    }

    /// Every draft looked at again (`runs` nil), or only those with one of `runs` among their tests.
    func schedulePublish(runs: Set<UUID>? = nil) {
        if let runs {
            dirtyRuns = (dirtyRuns ?? []).union(runs)
        } else {
            dirtyAll = true
        }
        publishTask?.cancel()
        publishTask = Task { @MainActor in
            try? await Task.sleep(for: Self.publishDebounce)
            guard !Task.isCancelled else { return }
            let all = dirtyAll
            let runs = dirtyRuns ?? []
            dirtyAll = false
            dirtyRuns = nil
            publishNow(runs: all ? nil : runs)
        }
    }

    private func publishNow(runs: Set<UUID>?) {
        guard SyncService.shared.core != nil else { return }
        let cutoff = Date().addingTimeInterval(-Self.freshFor)
        var changed: [(UUID, SyncDeviceFeedContract.WorkflowDraftRecord)] = []
        for draft in WorkflowDraftStore.shared.drafts.values {
            guard !WorkflowDraftStore.isInline(draft),
                let session = draft.sessionID.flatMap(UUID.init(uuidString:)),
                draft.updatedAt > cutoff || WorkflowDraftStore.shared.openSaves[draft.id] != nil
            else { continue }
            if let runs, runs.isDisjoint(with: draft.testRunIDs) { continue }
            let record = Self.record(for: draft)
            guard written[session] != record else { continue }
            changed.append((session, record))
        }
        guard !changed.isEmpty else { return }
        // One write at a time, in order: an older record never lands after a newer one.
        let previous = writeTask
        writeTask = Task.detached(priority: .utility) {
            await previous?.value
            var done: [(UUID, SyncDeviceFeedContract.WorkflowDraftRecord)] = []
            for (session, record) in changed {
                // A chat that isn't synced (yet) has no scope; the next change tries again.
                guard let scope = SyncConversationStore.shared.scope(forSession: session) else {
                    // Not sent: the phone keeps what it had (`ArchitectParityLog`), a Preview that never moves.
                    ArchitectParityLog.write(
                        "draft-not-sent", [("session", session.uuidString.lowercased()), ("phase", record.phase)])
                    continue
                }
                do {
                    let wrote = try SyncConversationStore.shared.performWrite { core -> Bool in
                        let current = (try? core.conversation(scope: scope)).flatMap {
                            SyncHostedRunContract.read(
                                SyncDeviceFeedContract.WorkflowDraftRecord.self,
                                SyncDeviceFeedContract.workflowDraftNamespace, from: $0)
                        }
                        guard current != record else { return false }
                        try core.setConversationAppData(
                            scope: scope, namespace: SyncDeviceFeedContract.workflowDraftNamespace,
                            bytes: try SyncHostedRunContract.encode(record))
                        core.syncNow()
                        return true
                    }
                    if wrote {
                        Self.log.debug("draft \(record.draftId, privacy: .public) written")
                        // What the phone is now sent, to lay beside what it shows (`ArchitectParityLog`).
                        ArchitectParityLog.write(
                            "draft",
                            [
                                ("session", session.uuidString.lowercased()), ("phase", record.phase),
                                ("steps", record.steps.map(\.name)), ("blockers", record.blockers),
                                ("save", record.save.map { "v\($0.version)" }), ("saved", record.saved?.workflowId),
                            ])
                    }
                    done.append((session, record))
                } catch {
                    Self.log.error("draft write failed: \(error.syncLogDetail, privacy: .public)")
                }
            }
            await MainActor.run {
                let feed = SyncWorkflowDrafts.shared
                for (session, record) in done { feed.written[session] = record }
            }
        }
    }

    // MARK: - The Drafts list

    /// Drafts the phone's Drafts chip lists, at most.
    static let draftListLimit = 30

    /// `drafts` (`WorkflowDraftStore.libraryDrafts`, newest first) as the manage state lists them.
    static func managed(_ drafts: [WorkflowDraft]) -> [SyncDeviceFeedContract.ManagedDraft] {
        let store = WorkflowDraftStore.shared
        return drafts.prefix(draftListLimit).map { draft in
            let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let editing = DraftEditing(draft)?.name
            return SyncDeviceFeedContract.ManagedDraft(
                id: draft.id.uuidString.lowercased(),
                sessionId: draft.sessionID.flatMap(UUID.init(uuidString:))?.uuidString.lowercased(),
                name: name.isEmpty ? (editing ?? L("Untitled Workflow")) : name,
                summary: clip(draft.summary),
                steps: draft.definition.nodes.count,
                editing: editing,
                saveWaiting: store.openSaves[draft.id] != nil ? true : nil,
                needsTest: !draft.definition.nodes.isEmpty && store.testEvidence(draft.id).blocker != nil ? true : nil)
        }
    }

    // MARK: - The record

    static func record(for draft: WorkflowDraft) -> SyncDeviceFeedContract.WorkflowDraftRecord {
        let store = WorkflowDraftStore.shared
        let definition = draft.definition
        let fields = WorkflowFormFields.fields(fromInputSchema: definition.inputSchema)
        let installed = draft.templateID.flatMap { InstalledWorkflowStore.shared.workflow(templateID: $0) }
        let evidence = store.testEvidence(draft.id)
        let scope = WorkflowAccessScope.derive(definition)
        // The living preview's own reading (`ArchitectPreviewPanel`), so the phone and the Mac never disagree.
        let latest = draft.testRunIDs.last.flatMap { WorkflowRunStore.shared.run(id: $0) }
        let status = DraftRevisionCache.status(draft, latest: latest)
        let phase = ArchitectPreviewPhase.derive(draft: draft, status: status, isGenerating: isGenerating(draft))
        // The try its steps show, as the preview's: one going while it builds, the latest once tried.
        let shownRun: WorkflowRun? =
            switch phase {
            case .building: latest.flatMap { $0.status.isTerminal ? nil : $0 }
            // A saved workflow's Run in the builder tests it in place: its phase stays Added (or Live) before and
            // after, so its latest try is shown there too, or a quick one left nothing to see on the phone.
            case .trying, .didntWork, .worked, .added, .live: latest
            default: nil
            }
        var record = SyncDeviceFeedContract.WorkflowDraftRecord(
            draftId: draft.id.uuidString.lowercased(),
            name: draft.name,
            summary: clip(draft.summary),
            editing: DraftEditing(draft).map {
                .init(workflowId: installed?.id.uuidString.lowercased(), name: $0.name, version: $0.version)
            },
            steps: steps(draft, run: shownRun),
            inputs: fields.prefix(inputLimit).map {
                .init(
                    key: $0.key, label: $0.label, type: $0.type.rawValue, required: $0.required,
                    options: ($0.options?.isEmpty ?? true) ? nil : $0.options, help: $0.help.flatMap(clip),
                    default: $0.type == .secret ? nil : $0.defaultValue, lastUsed: nil)
            },
            outputs: WorkflowSummary.outputs(definition),
            issues: WorkflowValidator.saveIssues(definition).map(\.message),
            access: definition.nodes.isEmpty
                ? nil
                : .init(
                    files: scope.rows.map {
                        .init(icon: $0.systemImage, title: $0.title, detail: $0.value, problem: nil)
                    },
                    places: scope.places.map(\.title), note: scope.architectSentence, needs: []),
            tests: .init(
                passed: evidence.passed, failed: evidence.failed, needsTest: evidence.blocker != nil,
                blocker: evidence.blocker,
                runs: testRuns(draft)),
            save: nil,
            saved: nil,
            canUndo: !draft.history.isEmpty,
            updatedMs: Int64((draft.updatedAt.timeIntervalSince1970 * 1000).rounded())
        )
        if let proposal = store.openSaves[draft.id] {
            let trigger = WorkflowDraftTrigger.proposed(for: draft.id)
            record.save = .init(
                version: proposal.version, changelog: proposal.changelog, updates: proposal.updates,
                rename: WorkflowDraftSaver.renameNotice(for: draft),
                evidence: evidenceLine(evidence),
                trigger: trigger.map { .init(name: $0.entry.name, summary: $0.summary) })
        }
        if let installed, DraftSavedState.live(draft).isSaved {
            record.saved = .init(
                workflowId: installed.id.uuidString.lowercased(), name: installed.name,
                version: installed.template.version)
        }
        record.phase = phaseName(phase)
        record.why = latestWhy(draft).flatMap { clip($0) }
        if phase == .building || phase == .trying {
            record.liveLine = clip(ArchitectPreviewPanel.liveLine(draft, latest: latest))
        }
        if !status.blockers.isEmpty { record.blockers = status.blockers.map(\.title) }
        if !definition.examples.isEmpty {
            record.examples = definition.examples.prefix(exampleLimit).map { .init(name: $0.name, input: $0.input) }
        }
        let phoneFields = Set(fields.filter { WorkflowDialogAttention.phoneTypes.contains($0.type) }.map(\.key))
        if let input = latest?.input.objectValue?.filter({ phoneFields.contains($0.key) }), !input.isEmpty {
            record.prefill = input
        }
        if let latest {
            record.lastTry = .init(
                runId: latest.id.uuidString.lowercased(),
                status: latest.status.rawValue,
                progress: ArchitectPreviewPanel.progressSummary(latest, definition: definition),
                failedStep: latest.status == .failed
                    ? latest.error?.nodeID.flatMap { definition.node($0)?.name } : nil,
                error: latest.status == .failed ? latest.error.flatMap { clip($0.reason) } : nil,
                output: latest.status == .completed
                    ? latest.output.flatMap { clip(WorkflowSummary.preview($0, limit: textLimit)) } : nil)
        }
        return record
    }

    /// The `why` of the Architect's latest change that has one: what it last did, in its own words.
    static func latestWhy(_ draft: WorkflowDraft) -> String? {
        for edit in draft.history.reversed() where edit.source == .architect {
            let why = edit.why?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !why.isEmpty { return why }
        }
        return nil
    }

    static let exampleLimit = 5

    /// A chat another device is running here now and not parked on a question: the Architect is changing its draft.
    static func isGenerating(_ draft: WorkflowDraft) -> Bool {
        guard let session = draft.sessionID.flatMap(UUID.init(uuidString:)) else { return false }
        return SyncHostRunner.shared.isWorking(sessionId: session)
    }

    /// The steps in run order, each with what it does, how it went in `run`, and whether the last change touched it.
    private static func steps(_ draft: WorkflowDraft, run: WorkflowRun?) -> [SyncDeviceFeedContract.DraftStep] {
        let definition = draft.definition
        let changed = Set(draft.lastPatchedNodeIDs)
        let catalog = ConfigModelReference.liveCatalog()
        return WorkflowSummary.steps(definition).prefix(stepLimit).map { step in
            let node = definition.node(step.id)
            let sentence = node.map(WorkflowStoryView.sentence).flatMap { $0 == step.name ? nil : clip($0) }
            var state: String?
            if run != nil {
                switch WorkflowStoryView.state(step.id, in: run) {
                case .idle: state = nil
                case .running: state = "running"
                case .done: state = "done"
                case .failed: state = "failed"
                case .skipped: state = "skipped"
                }
            }
            // Opened on the phone, as the Mac's card: its badges, kind line, instructions glance, bypass.
            let badges = node.map { WorkflowStepRisk.badges(for: $0, in: draft, catalog: catalog) } ?? []
            var instructions: String?
            if case .inference(let spec)? = node?.kind {
                let lines = spec.instructions.split(separator: "\n", omittingEmptySubsequences: false)
                instructions = clip(lines.prefix(4).joined(separator: "\n"))
            }
            return .init(
                id: step.id, name: step.name, kind: step.kind, icon: step.icon,
                badges: badges.map(SyncDeviceFeedContract.WorkflowChip.init), sentence: sentence,
                state: state, changed: changed.contains(step.id) ? true : nil,
                meta: node.map { DraftStepDetail.meta($0, in: draft) },
                instructions: instructions, bypassed: node?.mode == .bypass ? true : nil)
        }
    }

    static func phaseName(_ phase: ArchitectPreviewPhase) -> String {
        switch phase {
        case .imagining: "imagining"
        case .building: "building"
        case .needsSomething: "needsSomething"
        case .almostThere: "almostThere"
        case .readyToTry: "readyToTry"
        case .trying: "trying"
        case .didntWork: "didntWork"
        case .worked: "worked"
        case .added: "added"
        case .live: "live"
        }
    }

    /// The draft's own test runs, newest first, as its evidence lists them.
    private static func testRuns(_ draft: WorkflowDraft) -> [SyncDeviceFeedContract.DraftTestRun] {
        draft.testRunIDs.reversed().prefix(testRunLimit).compactMap { id in
            guard let run = WorkflowRunStore.shared.run(id: id) else { return nil }
            return .init(
                runId: id.uuidString.lowercased(),
                label: L("Test run"),
                status: run.status.rawValue,
                failedStep: run.status == .failed ? run.error?.nodeID.flatMap { draft.definition.node($0)?.name } : nil,
                error: run.status == .failed ? run.error.map { clip($0.reason) ?? "" } : nil,
                startedMs: Int64((run.startedAt.timeIntervalSince1970 * 1000).rounded()))
        }
    }

    /// The save card's line on what trying it proved.
    static func evidenceLine(_ evidence: WorkflowTestEvidence) -> String {
        if let blocker = evidence.blocker { return blocker }
        if evidence.passed > 0 { return L("It worked when you tried it.") }
        return L("Only its name or description changed.")
    }

    private static func clip(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(textLimit))
    }

    // MARK: - Requests

    enum RequestFailure: Error, Equatable {
        case badRequest(String)
        case draftNotFound
        case noProposal
        case notSaved(String)
        case workflowNotFound
        case chatHasDraft
        case draftBusy
        case alreadyTrying
        case invalidInput(String)
        case needsSetup(String)
        case nothingToUndo
        case stepNotFound
        case runNotFound
        case cantTestFromStep(String)
    }

    /// The draft `draftId` of the chat `sessionId`.
    static func draft(sessionId: String?, draftId: String?) -> Result<WorkflowDraft, RequestFailure> {
        guard let session = sessionId.flatMap(UUID.init(uuidString:)),
            let id = draftId.flatMap(UUID.init(uuidString:))
        else { return .failure(.badRequest("Expected sessionId and draftId")) }
        guard let draft = WorkflowDraftStore.shared.draft(id: id),
            draft.sessionID.flatMap(UUID.init(uuidString:)) == session
        else { return .failure(.draftNotFound) }
        return .success(draft)
    }

    struct Saved: Codable, Equatable, Sendable {
        var workflowId: String
        var name: String
        var version: Int
        /// It needs setting up on the Mac before it runs.
        var needsSetup: Bool
        /// What happened to the proposed automation, when it was asked for.
        var trigger: String?
    }

    /// The save card's Save: saves the proposed version as the Mac's card does, the automation too when asked.
    static func save(sessionId: String?, draftId: String?, trigger: Bool) -> Result<Saved, RequestFailure> {
        let draft: WorkflowDraft
        switch Self.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let found): draft = found
        case .failure(let failure): return .failure(failure)
        }
        // The Architect's proposal, else the builder's Add to My Workflows, as the Mac's preview adds it. Either
        // way `WorkflowDraftSaver` refuses a change that hasn't passed a test.
        let proposal =
            WorkflowDraftStore.shared.openSaves[draft.id] ?? {
                let saved = draft.templateID.flatMap { TemplateStore.shared.latest(id: $0)?.version }
                let version = saved.map { $0 + 1 } ?? 1
                return WorkflowDraftStore.SaveProposal(
                    draftID: draft.id, name: draft.name, version: version,
                    changelog: version > 1 ? L("Updated") : L("First version"), updates: DraftEditing(draft)?.name)
            }()
        let card = WorkflowSavePromptState(
            draftID: draft.id, name: proposal.name, version: proposal.version, changelog: proposal.changelog,
            updates: proposal.updates, trigger: WorkflowDraftTrigger.proposed(for: draft.id))
        card.includeTrigger = trigger
        guard card.save(), let installed = card.saved else {
            return .failure(.notSaved(card.error ?? L("The workflow couldn't be saved.")))
        }
        WorkflowDraftStore.shared.clearOpenSave(draft.id)
        let current = InstalledWorkflowStore.shared.workflow(id: installed.id) ?? installed
        log.notice("saved draft \(draft.id.uuidString, privacy: .public) from another device")
        return .success(
            Saved(
                workflowId: current.id.uuidString.lowercased(), name: current.name,
                version: current.template.version, needsSetup: current.needsSetup,
                trigger: trigger ? card.triggerNote : nil))
    }

    /// The save card's Not Now.
    static func dismissSave(sessionId: String?, draftId: String?) -> Result<Void, RequestFailure> {
        switch Self.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let draft):
            guard WorkflowDraftStore.shared.openSaves[draft.id] != nil else { return .success(()) }
            WorkflowDraftStore.shared.clearOpenSave(draft.id)
            WorkflowDraftStore.shared.notePending(draft.id, "The user chose not to save yet.")
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Runs started from the phone's Try It: their forms and folder cards go to the phone, nobody being at the Mac.
    private(set) static var phoneTries: Set<UUID> = []

    /// A test the phone started some other way (Test From This Step): its forms and cards go to the phone too.
    static func notePhoneTry(_ runID: UUID) {
        phoneTries.insert(runID)
    }

    /// Try It, as the Mac's living preview tries it: one test run on `input`. The phone's fields come from the
    /// phone; a file or folder only as a path this Mac listed to it (`mac_paths`), else as the form starts it.
    /// `paths`: files the phone attached for file fields, saved on this Mac (`SyncWorkflowInputs.attached`).
    static func tryDraft(
        sessionId: String?, draftId: String?, input: JSONValue?, paths: [String: String] = [:],
        device: String? = nil
    ) -> Result<UUID, RequestFailure> {
        let draft: WorkflowDraft
        switch Self.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let found): draft = found
        case .failure(let failure): return .failure(failure)
        }
        guard !isGenerating(draft) else { return .failure(.draftBusy) }
        if let latest = draft.testRunIDs.last.flatMap({ WorkflowRunStore.shared.run(id: $0) }),
            !latest.status.isTerminal
        {
            return .failure(.alreadyTrying)
        }
        let schema = draft.definition.inputSchema
        let fields = WorkflowFormFields.fields(fromInputSchema: schema)
        var values = WorkflowDialogAttention.phoneValues(
            input?.objectValue ?? [:], fields: fields, prefill: [:], device: device)
        for (key, path) in paths { values[key] = .string(path) }
        let value = JSONValue.object(values)
        let problems = JSONSchemaValidator.validate(value, against: schema)
        guard problems.isEmpty else {
            return .failure(.invalidInput(problems.map(\.message).joined(separator: "; ")))
        }
        switch WorkflowDraftTester.startFromPanel(draftID: draft.id, input: value, sessionID: draft.sessionID) {
        case .success(let runID):
            phoneTries.insert(runID)
            log.notice("draft \(draft.id.uuidString, privacy: .public) tried from another device")
            return .success(runID)
        case .failure(.missingDraft):
            return .failure(.draftNotFound)
        case .failure(.invalid(let issues)):
            return .failure(.invalidInput(issues.map(\.message).joined(separator: "; ")))
        case .failure(.needsSetup(let blocking)):
            return .failure(.needsSetup(blocking.map(\.title).joined(separator: "; ")))
        }
    }

    /// Stop, while a try runs.
    static func stopTry(sessionId: String?, draftId: String?) -> Result<Void, RequestFailure> {
        switch Self.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let draft):
            guard let latest = draft.testRunIDs.last.flatMap({ WorkflowRunStore.shared.run(id: $0) }),
                !latest.status.isTerminal
            else { return .success(()) }
            WorkflowRunService.shared.cancel(latest.id)
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Undo Last Change, as the Mac's preview has it: the draft as it was before its last edit, the Architect told
    /// of it with its next turn. Not while it is working on the draft: its next patch would land on the undone one.
    static func undo(sessionId: String?, draftId: String?) -> Result<Void, RequestFailure> {
        switch draft(sessionId: sessionId, draftId: draftId) {
        case .success(let draft):
            if let session = draft.sessionID.flatMap(UUID.init(uuidString:)),
                SyncHostRunner.shared.isWorking(sessionId: session)
            {
                return .failure(.draftBusy)
            }
            guard !draft.history.isEmpty else { return .failure(.nothingToUndo) }
            WorkflowDraftStore.shared.undo(draft.id)
            log.notice("undid the last change to draft \(draft.id.uuidString, privacy: .public) from another device")
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Delete Draft, as the Mac's Workflows list does it: the draft and its test runs go; its chat stays, as
    /// any chat. Not while the Architect is working on it for another device: the next patch would bring it back.
    static func delete(draftId: String?) -> Result<Void, RequestFailure> {
        guard let id = draftId.flatMap(UUID.init(uuidString:)) else {
            return .failure(.badRequest("Expected draftId"))
        }
        guard let draft = WorkflowDraftStore.shared.draft(id: id) else { return .failure(.draftNotFound) }
        if let session = draft.sessionID.flatMap(UUID.init(uuidString:)),
            SyncHostRunner.shared.isWorking(sessionId: session)
        {
            return .failure(.draftBusy)
        }
        WorkflowDraftStore.shared.delete(id)
        log.notice("deleted draft \(id.uuidString, privacy: .public) from another device")
        return .success(())
    }

    /// What `editWorkflow` answers: the chat to open, and its draft's record as the chat's conversation would carry
    /// it, so the phone's Preview shows the workflow at once. A new chat has no conversation to carry the record
    /// until its first message.
    struct EditAnswer: Encodable, Equatable {
        let sessionId: String
        let draft: SyncDeviceFeedContract.WorkflowDraftRecord?
        /// With `runId` (Ask Osaurus to Fix It): the person's message to the Architect, for the phone to send as the
        /// chat's next message, as the Mac's button sends it (`WorkflowRepairBrief.message`).
        var brief: String? = nil

        /// The same, its draft without what Preview can do without (examples, the form's prefill, the last try's
        /// output, the test runs' list): for when the whole record is too large for an answer.
        var lean: EditAnswer {
            guard var draft else { return self }
            draft.examples = nil
            draft.prefill = nil
            draft.lastTry?.output = nil
            draft.tests.runs = []
            return EditAnswer(sessionId: sessionId, draft: draft, brief: brief)
        }
    }

    /// Edit from the phone. As the Desktop's Edit (`ArchitectLauncher.edit`), the latest saved Architect chat that
    /// built or edited the workflow continues, its draft brought up to the saved version; answered with that chat's
    /// session id, which the phone opens. With no such chat, or `fresh` (the phone doesn't have that chat), the
    /// phone's own `sessionId` is seeded with the workflow and answered.
    static func edit(
        workflowId: String?, sessionId: String?, fresh: Bool, repairRunId: String? = nil
    ) -> Result<EditAnswer, RequestFailure> {
        switch openForEditing(workflowId: workflowId, sessionId: sessionId, fresh: fresh) {
        case .success(let answer):
            guard let repairRunId else { return .success(answer) }
            return repair(answer, runId: repairRunId)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Ask Osaurus to Fix It from the phone, as the Mac's button (`ArchitectLauncher.repair`): the failed run handed to
    /// the chat's draft, so the Architect's tools default to it, its note on the draft, and the brief answered for the
    /// phone to send.
    private static func repair(_ answer: EditAnswer, runId: String) -> Result<EditAnswer, RequestFailure> {
        let drafts = WorkflowDraftStore.shared
        guard let id = UUID(uuidString: runId), let run = WorkflowRunStore.shared.run(id: id),
            let workflow = InstalledWorkflowStore.shared.workflow(id: run.workflowID)
        else { return .failure(.runNotFound) }
        guard let session = UUID(uuidString: answer.sessionId), let draft = drafts.draft(forSession: session.uuidString)
        else { return .failure(.draftNotFound) }
        drafts.setRepairRun(draft.id, runID: run.id)
        drafts.notePending(draft.id, WorkflowRepairBrief.note(run, workflow: workflow))
        var answer = answer
        answer.brief = WorkflowRepairBrief.message(run, definition: workflow.definition)
        return .success(answer)
    }

    private static func openForEditing(
        workflowId: String?, sessionId: String?, fresh: Bool
    ) -> Result<EditAnswer, RequestFailure> {
        guard let session = sessionId.flatMap(UUID.init(uuidString:)),
            let id = workflowId.flatMap(UUID.init(uuidString:))
        else { return .failure(.badRequest("Expected workflowId and sessionId")) }
        guard let workflow = InstalledWorkflowStore.shared.workflow(id: id) else { return .failure(.workflowNotFound) }
        let drafts = WorkflowDraftStore.shared
        // The Architect's tools find the draft by the chat's session id as the chat spells it.
        let key = session.uuidString
        func answer(_ chat: UUID) -> EditAnswer {
            EditAnswer(
                sessionId: chat.uuidString.lowercased(),
                draft: drafts.draft(forSession: chat.uuidString).map(record(for:)))
        }
        if let existing = drafts.draft(forSession: key) {
            return existing.templateID == workflow.templateID ? .success(answer(session)) : .failure(.chatHasDraft)
        }
        if !fresh, let earlier = ArchitectLauncher.earlierChat(editing: workflow) {
            drafts.rebase(earlier.0.id, onto: workflow.template)
            return .success(answer(earlier.1.id))
        }
        ArchitectLauncher.seed(sessionID: key, from: workflow.template)
        return .success(answer(session))
    }
}
