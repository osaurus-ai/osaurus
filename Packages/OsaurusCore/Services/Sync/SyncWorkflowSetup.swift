//
//  SyncWorkflowSetup.swift
//  osaurus
//
//  Setting a workflow up from the iPhone (`workflow_setup`), as the Mac's Set Up wizard does: the model each of
//  its slots runs on (from the same choices), a typed key (sealed so only this Mac opens it), and a folder (one this
//  Mac listed to the phone). For a saved workflow (`workflowId`), the workflow's bindings, its "Needs setup" flag
//  cleared once its check passes; for a draft (`sessionId`, `draftId`), its test settings, as the wizard's Set Up Test
//  Run saves them, and `draftSetup` lists what a test still needs, as that wizard opens on.
//

import CryptoKit
import Foundation

@MainActor
enum SyncWorkflowSetup {
    enum Failure: Error, Equatable {
        case badRequest(String)
        case workflowNotFound
        case draftNotFound
        case slotNotFound
        /// The workflow names the one model the slot runs on: nothing to choose.
        case fixedModel
        case notSaved
        case secretNotFound
        /// A sign-in (OAuth): done in a browser on the Mac, not typed.
        case signInOnly
        /// The one-use key is gone (used, or past its time), or the value didn't open with it.
        case sealExpired
        case folderNotFound
        /// A path this Mac didn't list to the phone, or one outside what it lists (hidden, ~/Library, past home).
        case folderNotAllowed
        /// A model the slot can't run, in this Mac's words (`WorkflowModelChoices.refusal`): a local-only slot, tools,
        /// typed results, or a model this Mac doesn't have.
        case modelRefused(String)
    }

    // MARK: What is set up

    /// A saved workflow or a draft: what it needs, what it has, and how a change is kept.
    struct Subject {
        /// The scope its keys are kept under, and the seal binds to: the workflow's id, or the draft's.
        let id: UUID
        let name: String
        let requirements: TemplateRequirements
        let bindings: InstallBindings
        let isDraft: Bool

        /// Keeps `bindings`: the workflow saved, or the draft's test settings set. On the main actor, as the stores are
        /// (a nested type doesn't take its enclosing type's isolation).
        @MainActor
        func keep(_ bindings: InstallBindings) -> Bool {
            guard bindings != self.bindings else { return true }
            if isDraft {
                WorkflowDraftStore.shared.setBindings(id, bindings)
                return true
            }
            let store = InstalledWorkflowStore.shared
            guard var workflow = store.workflow(id: id) else { return false }
            workflow.bindings = bindings
            do {
                try store.save(workflow)
            } catch {
                return false
            }
            // Set up now, it runs: the flag goes as the Set Up sheet's Done takes it away.
            store.clearStaleSetupFlags(ids: [id])
            return true
        }
    }

    /// The saved workflow `workflowId`, or else the draft `draftId` of the chat `sessionId`.
    static func subject(workflowId: String?, sessionId: String?, draftId: String?) -> Result<Subject, Failure> {
        if let workflowId {
            let store = InstalledWorkflowStore.shared
            guard let id = UUID(uuidString: workflowId), let workflow = store.workflow(id: id) else {
                return .failure(.workflowNotFound)
            }
            let reach = WorkflowRequirementsDeriver.reach(workflow.definition) { store.workflow(named: $0)?.definition }
            return .success(
                Subject(
                    id: workflow.id, name: workflow.name, requirements: reach.requirements,
                    bindings: workflow.bindings, isDraft: false))
        }
        switch SyncWorkflowDrafts.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let draft):
            return .success(
                Subject(
                    id: draft.id, name: draft.name, requirements: DraftRevisionCache.template(draft).requirements,
                    bindings: draft.bindings, isDraft: true))
        case .failure(.badRequest):
            return .failure(.badRequest("Expected workflowId, or sessionId and draftId"))
        case .failure:
            return .failure(.draftNotFound)
        }
    }

    /// One step of the Set Up Test Run wizard, as its rail shows it (`WorkflowSetupWizardView.steps`): its title and
    /// icon, done / required / optional as the rail decides, and every requirement in it with where it stands, each
    /// carrying what the phone can set (a model's slot, a typed key, a folder) or nothing (done on the Mac).
    struct SetupStep: Encodable, Equatable {
        let title: String
        let icon: String
        /// `done`, `required` or `optional`.
        let state: String
        let rows: [SyncDeviceFeedContract.WorkflowAccessRow]
    }

    /// What a draft's test needs, as the Set Up Test Run wizard opens on: the wizard's own steps (Review aside, the
    /// phone's Test It standing for it), each with all it lists, set or not.
    static func draftSetup(sessionId: String?, draftId: String?) -> Result<[SetupStep], Failure> {
        let draft: WorkflowDraft
        switch SyncWorkflowDrafts.draft(sessionId: sessionId, draftId: draftId) {
        case .success(let found): draft = found
        case .failure(.badRequest(let message)): return .failure(.badRequest(message))
        case .failure: return .failure(.draftNotFound)
        }
        let drafts = WorkflowDraftStore.shared
        let template = DraftRevisionCache.template(draft)
        let bindings = drafts.testBindings(draft.id)
        // The index's presence, never an exact Keychain read: this runs on the main thread.
        let report = SetupChecker.check(template, bindings: bindings, subjectId: draft.id, agentsByName: true)
        let subject = WorkflowSetupSubject.draft(draft)
        let reqs = template.requirements
        let env = SetupChecker.Environment.live()
        typealias Row = SyncDeviceFeedContract.WorkflowAccessRow

        var steps: [SetupStep] = []
        for step in WorkflowSetupWizardView.steps(for: subject, report: report, newRequirements: nil) {
            guard step != .review, step != .answers else { continue }
            let items = step.items(in: report)
            let state = items.isEmpty ? "done" : items.contains(where: \.isBlocking) ? "required" : "optional"
            func issue(_ value: String) -> SetupItem? { items.first { $0.value == value } }
            var rows: [Row] = []
            switch step {
            case .models:
                for slot in reqs.models {
                    let item = issue(slot.slot)
                    let model = SetupChecker.resolvedModel(for: slot, bindings: bindings, environment: env)
                    var row = Row(
                        icon: "cube", title: WorkflowSummary.slotLabel(slot.slot, in: template.workflow),
                        detail: item?.detail ?? model.map(WorkflowModelChoices.runsOn) ?? L("Not chosen yet"),
                        problem: item == nil ? nil : true)
                    if slot.requiredModel == nil { row.slot = slot.slot }
                    if slot.locality == .localOnly { row.localOnly = true }
                    rows.append(row)
                }
                // A media model this Mac lacks: told, set up on the Mac.
                for item in items where item.kind != .model {
                    rows.append(Row(icon: "photo", title: item.title, detail: item.detail, problem: true))
                }
            case .secrets:
                for secret in reqs.secrets {
                    let item = issue(secret.key)
                    // A typed key only: a key bound to a connection is changed on the Mac, never typed over.
                    let connection = bindings.secrets[secret.key].map(WorkflowSecretsKeychain.isConnectionAccount)
                    let typed = secret.oauth2 == nil && connection != true
                    var row = Row(
                        icon: "key", title: secret.label, detail: Self.keyDetail(item, typed: typed),
                        problem: item == nil ? nil : true)
                    if typed { row.secret = secret.key }
                    rows.append(row)
                }
            case .folders:
                for folder in reqs.folders {
                    let item = issue(folder.key)
                    var row = Row(
                        icon: "folder", title: folder.label,
                        detail: item?.detail ?? bindings.folders[folder.key] ?? L("Not chosen yet"),
                        problem: item == nil ? nil : true)
                    row.folder = folder.key
                    rows.append(row)
                }
            default:
                // Apps, agents, tools, packages, permissions: what's left, done on the Mac.
                rows = items.map {
                    Row(icon: step.icon, title: $0.title, detail: $0.detail, problem: $0.isBlocking ? true : nil)
                }
            }
            steps.append(SetupStep(title: step.title, icon: step.icon, state: state, rows: rows))
        }
        ArchitectParityLog.write(
            "setup-for-phone",
            [("draft", draft.id.uuidString), ("steps", steps.map { "\($0.title): \($0.state)" })])
        return .success(steps)
    }

    // MARK: Models

    /// The subject's slot `slot`, as its setup lists it.
    private static func slot(_ subject: Subject, _ slot: String?) -> Result<ModelRequirement, Failure> {
        guard let slot, !slot.isEmpty else { return .failure(.badRequest("Expected slot")) }
        guard let requirement = subject.requirements.models.first(where: { $0.slot == slot }) else {
            return .failure(.slotNotFound)
        }
        guard requirement.requiredModel == nil else { return .failure(.fixedModel) }
        return .success(requirement)
    }

    /// What `workflowModelChoices` answers: the menu, and the chosen option's id ("" for the workflow's choice).
    struct ModelChoices: Encodable, Equatable {
        let options: [SyncDeviceFeedContract.DraftStepOption]
        let value: String
    }

    /// The slot's Runs On menu: the workflow's choice, then the models that can run it.
    static func modelChoices(
        workflowId: String?, sessionId: String? = nil, draftId: String? = nil, slot: String?
    ) -> Result<ModelChoices, Failure> {
        let subject: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): subject = found
        case .failure(let failure): return .failure(failure)
        }
        switch Self.slot(subject, slot) {
        case .success(let requirement):
            let bound = subject.bindings.models[requirement.slot]
            return .success(
                ModelChoices(
                    options: SyncWorkflowDrafts.modelOptions(for: requirement, bound: bound), value: bound ?? ""))
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// The model the slot runs on; nil or empty for the workflow's choice.
    static func setModel(
        workflowId: String?, sessionId: String? = nil, draftId: String? = nil, slot: String?, model: String?
    ) -> Result<Void, Failure> {
        let subject: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): subject = found
        case .failure(let failure): return .failure(failure)
        }
        switch Self.slot(subject, slot) {
        case .success(let requirement):
            if let why = SyncWorkflowDrafts.modelRefusal(
                model, for: requirement, bound: subject.bindings.models[requirement.slot])
            {
                return .failure(.modelRefused(why))
            }
            var bindings = subject.bindings
            bindings.models[requirement.slot] = model.flatMap { $0.isEmpty ? nil : $0 }
            guard subject.keep(bindings) else { return .failure(.notSaved) }
            ArchitectParityLog.write(
                "setup-from-phone", [("what", "model"), ("subject", subject.id.uuidString), ("draft", subject.isDraft)])
            return .success(())
        case .failure(let failure):
            return .failure(failure)
        }
    }

    // MARK: Keys

    /// One-use keys handed out for a key, by id: the phone seals the value to one, so only this Mac opens it, never
    /// a synced record or another device. Kept in memory only, dropped once used or after `sealLifetime`.
    private struct Seal {
        let key: Curve25519.KeyAgreement.PrivateKey
        let subject: UUID
        let secret: String
        let until: Date
    }
    private static var seals: [UUID: Seal] = [:]
    static let sealLifetime: TimeInterval = 600

    /// What `workflowSecretSealKey` answers: the one-use key to seal to, and its id to send back with the value.
    struct SealKey: Encodable, Equatable {
        let sealId: String
        let sealKey: String
    }

    /// The sealed value's HPKE info, so it opens only for this key of this workflow (or draft).
    static func secretSealInfo(sealId: String, workflowId: String, key: String) -> Data {
        Data("osaurus-sync-workflow-secret-v1:\(sealId.lowercased()):\(workflowId.lowercased()):\(key)".utf8)
    }

    /// The subject's typed key `key` (a sign-in is the Mac's to do).
    private static func secret(_ subject: Subject, _ key: String?) -> Result<SecretRequirement, Failure> {
        guard let key, !key.isEmpty else { return .failure(.badRequest("Expected key")) }
        guard let secret = subject.requirements.secrets.first(where: { $0.key == key }) else {
            return .failure(.secretNotFound)
        }
        guard secret.oauth2 == nil else { return .failure(.signInOnly) }
        return .success(secret)
    }

    /// A key row's line on the phone: "Stored", or "Not set" for a typed key with no value (the Mac's own words
    /// point at its Settings → Vault, which the phone hasn't); else the Mac's words (an expired sign-in, a gone
    /// connection).
    static func keyDetail(_ item: SetupItem?, typed: Bool) -> String {
        guard let item else { return L("Stored") }
        return typed ? L("Not set") : item.detail
    }

    /// A one-use key for the phone to seal `key`'s value to. Answered with the subject's id too: the phone binds its
    /// seal to it (`secretSealInfo`), a draft's id being one it may not know.
    static func secretSealKey(
        workflowId: String?, sessionId: String? = nil, draftId: String? = nil, key: String?, now: Date = Date()
    ) -> Result<SealKey, Failure> {
        let subject: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): subject = found
        case .failure(let failure): return .failure(failure)
        }
        switch secret(subject, key) {
        case .success(let secret):
            seals = seals.filter { $0.value.until > now }
            let recipient = PairingKeyEnvelope.generateRecipientKey()
            let id = UUID()
            seals[id] = Seal(
                key: recipient.privateKey, subject: subject.id, secret: secret.key,
                until: now.addingTimeInterval(sealLifetime))
            return .success(SealKey(sealId: id.uuidString.lowercased(), sealKey: recipient.publicKeyBase64url))
        case .failure(let failure):
            return .failure(failure)
        }
    }

    /// Opens the phone's sealed value with its one-use key (dropped either way) and stores it as the Set Up wizard's
    /// "only this workflow" save does, the workflow (or draft) then using it. The value is never logged nor kept.
    static func setSecret(
        workflowId: String?, sessionId: String? = nil, draftId: String? = nil, key: String?, sealId: String?,
        sealed: PairingKeyEnvelope.Sealed?, now: Date = Date()
    ) async -> Result<Void, Failure> {
        let subject: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): subject = found
        case .failure(let failure): return .failure(failure)
        }
        let secret: SecretRequirement
        switch Self.secret(subject, key) {
        case .success(let found): secret = found
        case .failure(let failure): return .failure(failure)
        }
        guard let sealed, let sealId, let id = UUID(uuidString: sealId) else {
            return .failure(.badRequest("Expected sealId and sealed"))
        }
        // The seal names the workflow's id for a saved workflow, and the draft's for a draft: the info the phone
        // sealed with (`workflowId` it sent, else the draft id it was given).
        let bound = workflowId ?? draftId ?? ""
        guard let seal = seals.removeValue(forKey: id), seal.until > now, seal.subject == subject.id,
            seal.secret == secret.key,
            let value = try? PairingKeyEnvelope.open(
                sealed, privateKey: seal.key, info: secretSealInfo(sealId: sealId, workflowId: bound, key: secret.key))
        else { return .failure(.sealExpired) }
        // Off the main thread: a Keychain write can block for seconds (a locked keychain, an access prompt), as
        // Settings saves (`CredentialStore.perform`).
        let (scope, name, secretKey) = (subject.id, subject.name, secret.key)
        let saved = await CredentialStore.current.perform { store in
            WorkflowCredentials.saveSeparate(value, scope: scope, key: secretKey, workflowName: name, store: store)
        }
        guard saved else { return .failure(.notSaved) }
        // Read again after the wait: the workflow or draft may have changed meanwhile.
        let fresh: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): fresh = found
        case .failure(let failure): return .failure(failure)
        }
        var bindings = fresh.bindings
        bindings.secrets[secret.key] = WorkflowSecretsKeychain.secretAccount(scope: fresh.id, key: secret.key)
        guard fresh.keep(bindings) else { return .failure(.notSaved) }
        ArchitectParityLog.write(
            "setup-from-phone", [("what", "key"), ("subject", fresh.id.uuidString), ("draft", fresh.isDraft)])
        return .success(())
    }

    // MARK: Folders

    /// The folder a folder `key` uses, as the Set Up wizard's Choose… binds it: only a path this Mac listed to the
    /// phone lately (`SyncMacFolders.wasListed`), as a form's folder answer is taken.
    static func setFolder(
        workflowId: String?, sessionId: String? = nil, draftId: String? = nil, key: String?, path: String?,
        device: String? = nil
    ) -> Result<Void, Failure> {
        guard let key, !key.isEmpty, let path, !path.isEmpty else {
            return .failure(.badRequest("Expected key and path"))
        }
        let subject: Subject
        switch Self.subject(workflowId: workflowId, sessionId: sessionId, draftId: draftId) {
        case .success(let found): subject = found
        case .failure(let failure): return .failure(failure)
        }
        guard subject.requirements.folders.contains(where: { $0.key == key }) else {
            return .failure(.folderNotFound)
        }
        guard SyncMacFolders.wasListed(path, device: device),
            let folder = SyncMacFolders.allowed(path, home: SyncMacFolders.home)
        else { return .failure(.folderNotAllowed) }
        var bindings = subject.bindings
        bindings.folders[key] = folder.path
        guard subject.keep(bindings) else { return .failure(.notSaved) }
        ArchitectParityLog.write(
            "setup-from-phone", [("what", "folder"), ("subject", subject.id.uuidString), ("draft", subject.isDraft)])
        return .success(())
    }
}
