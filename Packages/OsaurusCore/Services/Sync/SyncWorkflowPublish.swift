//
//  SyncWorkflowPublish.swift
//  osaurus
//
//  The iPhone's Publish (`workflow_publish`): the phone asks, this Mac
//  publishes with its own `WorkflowShareService`, signed by its Osaurus ID,
//  as the Share sheet does. The template never crosses Sync: the phone sends
//  the sheet's choices and gets a small answer back. A password comes sealed
//  to a one-use key, as a workflow's keys do (`SyncWorkflowSetup`).
//
//  Workflows only. Workspace sharing, example runs and agents stay on the Mac.
//

import CryptoKit
import Foundation

@MainActor
enum SyncWorkflowPublish {

    // MARK: - Answers

    /// What the phone's Publish sheet starts from.
    struct Form: Codable, Equatable, Sendable {
        var workflowId: String
        var name: String
        /// The version Publish makes live.
        var version: Int
        /// Why it can't be published from the phone; nil when it can.
        var blocked: String?
        /// Who it's published as: the claimed `@handle`, nil for the Osaurus ID itself.
        var author: String?
        /// What is published now; nil when it never was.
        var live: Live?
        /// The listing to start from: what the store shows, else the workflow's own.
        var listing: Listing
        var topicChoices: [Topic]
        var maxTopics: Int
        /// Finished runs on this Mac the phone can show as examples, newest first, already redacted here.
        var exampleChoices: [Example]
        /// How many examples the store's page shows now; nil when it never was published.
        var examplesOnStore: Int?
        var maxExamples: Int
        var passwordLength: [Int]
        /// The one-use key a password is sealed to.
        var sealId: String
        var sealKey: String
    }

    struct Live: Codable, Equatable, Sendable {
        var url: String
        var visibility: String
        /// The version the store has.
        var version: Int
        /// Taken down: its page is off until it is published again.
        var takenDown: Bool
        var review: Review?
    }

    /// Where the store's review stands, as the Mac's chip and panel say it.
    struct Review: Codable, Equatable, Sendable {
        /// `inReview`, `changesRequested`, `listed`, `linkOnly`, `takenDown`, `removed`.
        var phase: String
        var headline: String
        var note: String?
    }

    struct Listing: Codable, Equatable, Sendable {
        var name: String
        var summary: String
        var topics: [String]
    }

    struct Topic: Codable, Equatable, Sendable {
        var id: String
        var title: String
    }

    /// A run offered as an example: what the phone lists to choose from.
    struct Example: Codable, Equatable, Sendable {
        /// The run's id, sent back to choose it.
        var id: String
        var title: String
        var succeeded: Bool
        var dateMs: Int64
        var durationMs: Int?
        /// Pictures that go with it, without their location or camera details.
        var images: Int
    }

    /// What a publish, visibility or listing change answers.
    struct Outcome: Codable, Equatable, Sendable {
        var live: Live
        /// Published, but a part didn't save (the password, the listing): said, to try again from Manage.
        var warning: String?
    }

    enum Failure: Error, Equatable {
        case badRequest(String)
        case workflowNotFound
        case notPublished
        case blocked(String)
        case sealExpired
        case versionNotNewer(next: Int)
        case refused(code: String, message: String)
    }

    // MARK: - The sheet

    static func form(workflowId: String?, now: Date = Date()) -> Result<Form, Failure> {
        let workflow: InstalledWorkflow
        switch Self.workflow(workflowId) {
        case .success(let found): workflow = found
        case .failure(let failure): return .failure(failure)
        }
        let record = WorkflowRegistryRecordStore.shared.record(for: workflow.templateID)
        let template = workflow.template
        let summary = (template.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let seal = newSeal(for: workflow.id, now: now)
        return .success(
            Form(
                workflowId: workflow.id.uuidString.lowercased(),
                name: workflow.name,
                version: publishVersion(workflow),
                blocked: blocked(workflow),
                author: OsaurusIDService.shared.claimedHandle.map { "@" + $0 },
                live: record.map(live),
                listing: Listing(
                    name: record?.listingName ?? template.name,
                    summary: record?.listingSummary ?? summary,
                    topics: (record?.topics ?? []).map(\.rawValue)),
                topicChoices: ListingTopic.allCases.map { Topic(id: $0.rawValue, title: $0.title) },
                maxTopics: ListingTopic.maxSelected,
                exampleChoices: ListingExampleBuilder.runCandidates(for: template).map(example),
                examplesOnStore: record?.exampleCount,
                maxExamples: ListingEdits.maxExamples,
                passwordLength: [
                    WorkflowVisibility.passwordLength.lowerBound, WorkflowVisibility.passwordLength.upperBound,
                ],
                sealId: seal.sealId,
                sealKey: seal.sealKey))
    }

    // MARK: - Publish and manage

    /// The Share sheet's Publish, with its defaults: this Mac's models and server hints suggested, saved as a new
    /// library version first when they change the content.
    static func publish(
        workflowId: String?, visibility raw: String?, name: String?, summary: String?, topics: [String]?,
        version asVersion: Int?, examples runIds: [String]? = nil, sealId: String?, sealed: PairingKeyEnvelope.Sealed?,
        now: Date = Date()
    ) async -> Result<Outcome, Failure> {
        let workflow: InstalledWorkflow
        switch Self.workflow(workflowId) {
        case .success(let found): workflow = found
        case .failure(let failure): return .failure(failure)
        }
        // The Osaurus ID is checked by the publish itself (`noMasterKey`): the cached check can be cold.
        if let why = changedOutside(workflow) { return .failure(.blocked(why)) }
        let visibility: WorkflowVisibility
        let password: String?
        switch choice(raw, workflow: workflow, sealId: sealId, sealed: sealed, now: now) {
        case .success(let chosen): (visibility, password) = chosen
        case .failure(let failure): return .failure(failure)
        }
        let chosenTopics: [ListingTopic]?
        switch Self.topics(topics) {
        case .success(let parsed): chosenTopics = parsed
        case .failure(let failure): return .failure(failure)
        }

        let current = workflow.template
        let pinned = [current.version]
        let suggestions = WorkflowPublishVersions.suggestions(for: current, bindings: workflow.bindings)
        let outgoing = WorkflowPublishVersions.outgoing(current, models: suggestions.models, hints: suggestions.hints)
        var final = outgoing
        do {
            if let asVersion {
                guard asVersion > current.version else { return .failure(.badRequest("Expected a newer version")) }
                final = try WorkflowPublishVersions.saveVersion(
                    outgoing, as: asVersion, changelog: L("Published update"), pinnedAt: pinned)
            } else if WorkflowPublishVersions.savesNewVersion(outgoing, from: current) {
                final = try WorkflowPublishVersions.saveNewVersion(outgoing, pinnedAt: pinned)
            }
        } catch {
            return .failure(.refused(code: "not_saved", message: L("The new version couldn't be saved on your Mac.")))
        }

        let record = WorkflowRegistryRecordStore.shared.record(for: final.id)
        let listing = edits(
            name: name, summary: summary, topics: chosenTopics, examples: examples(runIds, of: final), template: final,
            record: record)
        do {
            let outcome = try await WorkflowShareService.shared.share(
                final, authorName: OsaurusIDService.shared.claimedHandle.map { "@" + $0 }, visibility: visibility,
                password: password, listing: listing.isEmpty ? nil : listing)
            ArchitectParityLog.write(
                "published-from-phone",
                [("workflow", workflow.id.uuidString), ("version", final.version), ("visibility", visibility.rawValue)])
            var warning: String?
            if outcome.visibilityError != nil {
                warning = L("It's published as Unlisted: the password didn't save. Set it again from Manage.")
            } else if let result = outcome.listing,
                result.detailsError != nil || result.topicsError != nil || result.examplesError != nil
            {
                warning = L("It's published, but part of its listing didn't save. Edit it from Manage.")
            }
            return .success(Outcome(live: live(outcome.record), warning: warning))
        } catch {
            return .failure(failure(error, workflow: workflow, saved: final))
        }
    }

    /// Manage Published's visibility.
    static func setVisibility(
        workflowId: String?, visibility raw: String?, sealId: String?, sealed: PairingKeyEnvelope.Sealed?,
        now: Date = Date()
    ) async -> Result<Outcome, Failure> {
        let workflow: InstalledWorkflow
        switch Self.workflow(workflowId) {
        case .success(let found): workflow = found
        case .failure(let failure): return .failure(failure)
        }
        guard WorkflowRegistryRecordStore.shared.record(for: workflow.templateID) != nil else {
            return .failure(.notPublished)
        }
        let visibility: WorkflowVisibility
        let password: String?
        switch choice(raw, workflow: workflow, sealId: sealId, sealed: sealed, now: now) {
        case .success(let chosen): (visibility, password) = chosen
        case .failure(let failure): return .failure(failure)
        }
        do {
            let record = try await WorkflowShareService.shared.setVisibility(
                templateID: workflow.templateID, visibility: visibility, password: password)
            return .success(Outcome(live: live(record)))
        } catch {
            return .failure(failure(error, workflow: workflow, saved: nil))
        }
    }

    /// The listing's name, summary and topics, as Manage Published edits them.
    static func editListing(
        workflowId: String?, name: String?, summary: String?, topics: [String]?, examples runIds: [String]? = nil
    ) async
        -> Result<Outcome, Failure>
    {
        let workflow: InstalledWorkflow
        switch Self.workflow(workflowId) {
        case .success(let found): workflow = found
        case .failure(let failure): return .failure(failure)
        }
        guard let record = WorkflowRegistryRecordStore.shared.record(for: workflow.templateID) else {
            return .failure(.notPublished)
        }
        let chosenTopics: [ListingTopic]?
        switch Self.topics(topics) {
        case .success(let parsed): chosenTopics = parsed
        case .failure(let failure): return .failure(failure)
        }
        let listing = edits(
            name: name, summary: summary, topics: chosenTopics, examples: examples(runIds, of: workflow.template),
            template: workflow.template, record: record)
        guard !listing.isEmpty else { return .success(Outcome(live: live(record))) }
        do {
            let result = try await WorkflowShareService.shared.applyListingEdits(
                templateID: workflow.templateID, listing)
            let fresh = WorkflowRegistryRecordStore.shared.record(for: workflow.templateID) ?? record
            let failed = [result.detailsError, result.topicsError, result.examplesError].compactMap { $0 }.first
            return .success(Outcome(live: live(fresh), warning: failed))
        } catch {
            return .failure(failure(error, workflow: workflow, saved: nil))
        }
    }

    /// Take Down.
    static func unpublish(workflowId: String?) async -> Result<Void, Failure> {
        let workflow: InstalledWorkflow
        switch Self.workflow(workflowId) {
        case .success(let found): workflow = found
        case .failure(let failure): return .failure(failure)
        }
        guard WorkflowRegistryRecordStore.shared.record(for: workflow.templateID) != nil else {
            return .failure(.notPublished)
        }
        do {
            try await WorkflowShareService.shared.unpublish(templateID: workflow.templateID)
            return .success(())
        } catch {
            return .failure(failure(error, workflow: workflow, saved: nil))
        }
    }

    // MARK: - Pieces

    private static func workflow(_ id: String?) -> Result<InstalledWorkflow, Failure> {
        guard let id = id.flatMap(UUID.init(uuidString:)) else { return .failure(.badRequest("Expected workflowId")) }
        guard let workflow = InstalledWorkflowStore.shared.workflow(id: id) else { return .failure(.workflowNotFound) }
        return .success(workflow)
    }

    /// Why this Mac won't publish it for the phone: no Osaurus ID to sign with, or a file changed outside Osaurus
    /// that needs a look in setup first.
    static func blocked(_ workflow: InstalledWorkflow) -> String? {
        // Cached: this runs on the main thread. A key that went missing meanwhile is `noMasterKey` from the publish.
        if !MasterKey.existsCached() { return L("Set up your Osaurus ID on your Mac to publish.") }
        return changedOutside(workflow)
    }

    private static func changedOutside(_ workflow: InstalledWorkflow) -> String? {
        guard InstalledWorkflowStore.shared.modifiedOutsideApp.contains(workflow.id) else { return nil }
        return L("This workflow's file changed outside Osaurus. Review it in setup on your Mac first.")
    }

    /// The version Publish would make live: the next one when this Mac's suggestions change the content.
    private static func publishVersion(_ workflow: InstalledWorkflow) -> Int {
        let current = workflow.template
        let suggestions = WorkflowPublishVersions.suggestions(for: current, bindings: workflow.bindings)
        let outgoing = WorkflowPublishVersions.outgoing(current, models: suggestions.models, hints: suggestions.hints)
        return WorkflowPublishVersions.savesNewVersion(outgoing, from: current) ? current.version + 1 : current.version
    }

    static func live(_ record: WorkflowRegistryRecord) -> Live {
        let review = PublishReviewState(record: record)
        return Live(
            url: record.url.absoluteString,
            visibility: record.visibility.rawValue,
            version: record.liveVersion ?? record.registryLatestVersion ?? record.version,
            takenDown: !record.isLive,
            review: Review(
                phase: "\(review.phase)", headline: review.headline,
                note: review.phase == .changesRequested ? record.review?.message : nil))
    }

    /// The listing edits that take the store's page to what the phone chose, as the sheet works them out.
    private static func edits(
        name: String?, summary: String?, topics: [ListingTopic]?, examples: [ListingExampleDraft]?, template: Template,
        record: WorkflowRegistryRecord?
    ) -> ListingEdits {
        let own = (template.name, (template.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        let shown = (record?.listingName ?? own.0, record?.listingSummary ?? own.1)
        var details: ListingEdits.Details?
        if name != nil || summary != nil {
            details = ListingEdits.details(
                name: name ?? shown.0, summary: summary ?? shown.1, template: own, shown: shown,
                edited: record?.listingName != nil)
        }
        let changedTopics = topics.flatMap { $0 == (record?.topics ?? []) ? nil : $0 }
        return ListingEdits(details: details, topics: changedTopics, examples: examples)
    }

    /// A run as the phone lists it to choose from.
    private static func example(_ draft: ListingExampleDraft) -> Example {
        var id = ""
        if case .run(let runID) = draft.source { id = runID.uuidString.lowercased() }
        return Example(
            id: id, title: draft.title, succeeded: draft.status == .succeeded,
            dateMs: Int64(draft.date.timeIntervalSince1970 * 1000), durationMs: draft.durationMs,
            images: draft.includedImages.count)
    }

    /// The runs chosen as examples, built and redacted here as the sheet's picker does, in the order chosen; nil
    /// leaves the listing's as they are, `[]` clears them. A run gone from this Mac meanwhile is left out.
    private static func examples(_ runIds: [String]?, of template: Template) -> [ListingExampleDraft]? {
        guard let runIds else { return nil }
        let candidates = ListingExampleBuilder.runCandidates(for: template)
        let chosen = runIds.prefix(ListingEdits.maxExamples).compactMap { id in
            candidates.first { example($0).id == id.lowercased() }
        }
        // Every one gone: the listing keeps what it shows rather than losing it.
        return chosen.isEmpty && !runIds.isEmpty ? nil : chosen
    }

    private static func topics(_ raw: [String]?) -> Result<[ListingTopic]?, Failure> {
        guard let raw else { return .success(nil) }
        let parsed = raw.compactMap(ListingTopic.init(rawValue:))
        guard parsed.count == raw.count, parsed.count <= ListingTopic.maxSelected else {
            return .failure(.badRequest("Expected at most \(ListingTopic.maxSelected) known topics"))
        }
        return .success(parsed)
    }

    /// The visibility chosen, with its password opened when it has one. Workspaces are the Mac's to choose.
    private static func choice(
        _ raw: String?, workflow: InstalledWorkflow, sealId: String?, sealed: PairingKeyEnvelope.Sealed?, now: Date
    ) -> Result<(WorkflowVisibility, String?), Failure> {
        guard let visibility = raw.flatMap(WorkflowVisibility.init(rawValue:)), visibility != .workspace else {
            return .failure(.badRequest("Expected visibility public, hidden or password"))
        }
        guard visibility == .password else { return .success((visibility, nil)) }
        guard let sealId, let sealed, let id = UUID(uuidString: sealId) else {
            return .failure(.badRequest("Expected sealId and sealed"))
        }
        guard let seal = seals.removeValue(forKey: id), seal.until > now, seal.workflow == workflow.id,
            let password = try? PairingKeyEnvelope.open(
                sealed, privateKey: seal.key, info: sealInfo(sealId: sealId, workflowId: workflow.id.uuidString))
        else { return .failure(.sealExpired) }
        guard WorkflowVisibility.passwordLength.contains(password.count) else {
            return .failure(.refused(code: "invalid_password", message: WorkflowShareError.invalidPassword.message))
        }
        return .success((visibility, password))
    }

    /// The registry's and this Mac's errors as the phone shows them: what happened and what to do, never a
    /// system message.
    private static func failure(_ error: Error, workflow: InstalledWorkflow, saved: Template?) -> Failure {
        guard let error = error as? WorkflowShareError else {
            return .refused(code: "failed", message: L("It couldn't be published. Try again."))
        }
        switch error {
        case .versionNotNewer(let latest):
            let next = WorkflowPublishVersions.nextVersion(
                afterPublished: latest, current: workflow.template, saved: saved)
            return .versionNotNewer(next: next)
        case .noMasterKey:
            return .blocked(L("Set up your Osaurus ID on your Mac to publish."))
        case .identity:
            return .refused(
                code: "identity",
                message: L("Your Mac couldn't use your Osaurus ID. Open Osaurus on your Mac and try again."))
        case .api(.transport), .api(.invalidResponse), .api(.server):
            return .refused(code: "store_unreachable", message: L("Couldn't reach the Osaurus store. Try again."))
        case .api(let api):
            return .refused(code: "store_refused", message: api.errorDescription ?? L("The store refused it."))
        default:
            return .refused(code: "store_refused", message: error.message)
        }
    }

    // MARK: - The password's one-use key

    /// A one-use key for a listing password, kept in memory only and dropped once used or after `sealLifetime`.
    private struct Seal {
        let key: Curve25519.KeyAgreement.PrivateKey
        let workflow: UUID
        let until: Date
    }
    private static var seals: [UUID: Seal] = [:]

    private static func newSeal(for workflow: UUID, now: Date) -> SyncWorkflowSetup.SealKey {
        seals = seals.filter { $0.value.until > now }
        let recipient = PairingKeyEnvelope.generateRecipientKey()
        let id = UUID()
        seals[id] = Seal(
            key: recipient.privateKey, workflow: workflow,
            until: now.addingTimeInterval(SyncWorkflowSetup.sealLifetime))
        return SyncWorkflowSetup.SealKey(sealId: id.uuidString.lowercased(), sealKey: recipient.publicKeyBase64url)
    }

    /// The sealed password's HPKE info, so it opens only for this key of this workflow.
    static func sealInfo(sealId: String, workflowId: String) -> Data {
        Data("osaurus-sync-workflow-publish-password-v1:\(sealId.lowercased()):\(workflowId.lowercased())".utf8)
    }
}

extension WorkflowShareError {
    /// The error's own copy, for the phone.
    fileprivate var message: String { errorDescription ?? L("It couldn't be published. Try again.") }
}
