//
//  WorkflowRunFailureCard.swift
//  osaurus
//
//  What went wrong on a failed run's page, and the fix where it can be made
//  in place: a new value for the key the service refused (saved, then the
//  run again from its failed step), the fix the failure names, Set Up on
//  the step that holds it, Retry from Failed Step, and Ask Osaurus to Fix
//  It last. The error's own words sit under Technical details.
//

import AppKit
import SwiftUI

struct WorkflowRunFailureCard: View {
    @Environment(\.theme) private var theme
    let run: WorkflowRun
    let workflow: InstalledWorkflow
    let windowAgent: UUID
    /// Retry from Failed Step, where the run can be.
    var onRetry: (() -> Void)?
    /// Fix It: the Architect, starting from this run.
    var onFix: (() -> Void)?
    /// Set Up, opened on the step that holds the fix.
    let onSetUp: (WorkflowSetupWizardView.Step?) -> Void
    /// A new key was saved: the run again.
    let onKeySaved: () -> Void

    @State private var showsDetails = false

    private var definition: WorkflowDefinition? { run.workflowID == workflow.id ? workflow.definition : nil }

    var body: some View {
        let explanation = WorkflowFailureSentence.explain(run, definition: definition)
        let failure = WorkflowRunRecovery.failedStep(run).failure
        let focus = failure.flatMap(WorkflowRunRecovery.setupFocus)
        let secrets = WorkflowRunRecovery.secrets(
            for: run, definition: definition, declared: workflow.template.requirements.secrets)
        let remedy = shownRemedy(explanation.remedy, fixesKeysInPlace: !secrets.isEmpty)
        VStack(alignment: .leading, spacing: theme.space.s12) {
            HStack(alignment: .top, spacing: theme.space.s10) {
                Image(systemName: "xmark.octagon.fill")
                    .glyphSize(.body, weight: .semibold)
                    .foregroundStyle(theme.statusInk(.error))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: theme.space.s4) {
                    Text(verbatim: explanation.sentence)
                        .textStyle(.body, weight: 500)
                        .foregroundStyle(theme.text.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if secrets.isEmpty, let hint = failure?.hint, !hint.isEmpty {
                        Text(verbatim: hint)
                            .font(SettingsFont.footnote)
                            .foregroundStyle(theme.text.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !secrets.isEmpty { keyFix(secrets) }
            actions(remedy: remedy, focus: focus, reviewsSetup: focus != nil && !remedyOpensSetup(remedy))
            if let reason = run.error?.reason, !reason.isEmpty { technicalDetails(reason) }
        }
        .padding(theme.space.s16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .settingsChrome(.status(.error))
    }

    // MARK: Key

    /// The step's keys: a field for each the person can replace, and for a
    /// key the run read from an agent's own value, where that value lives.
    @ViewBuilder
    private func keyFix(_ secrets: [SecretRequirement]) -> some View {
        let ownValues = Dictionary(
            uniqueKeysWithValues: secrets.compactMap { secret in
                WorkflowRunRecovery.ownValueAgent(
                    run: run, workflowID: workflow.id, key: secret.key, bindings: workflow.bindings
                ).map { (secret.key, $0) }
            })
        let editable = secrets.filter { ownValues[$0.key] == nil }
        VStack(alignment: .leading, spacing: theme.space.s8) {
            ForEach(secrets.filter { ownValues[$0.key] != nil }) { secret in
                if let agent = ownValues[secret.key] { ownValueRow(secret, agent: agent) }
            }
            if !editable.isEmpty {
                let retriesOnSave = editable.count == 1
                WorkflowSecretsStep(
                    secrets: editable, scope: workflow.id, bindings: workflow.bindings,
                    items: WorkflowRunStarter.setupReport(workflow, windowAgent: windowAgent).items
                        .filter { $0.kind == .secret },
                    workflowName: workflow.name, compact: true,
                    saveLabel: retriesOnSave ? "Save and Retry" : "Save",
                    onSaved: { key, account in
                        bind(key, to: account)
                        if retriesOnSave { onKeySaved() }
                    })
                .settingsLandingAnchor("workflows.runReplaceKey")
            }
        }
    }

    private func ownValueRow(_ secret: SecretRequirement, agent: UUID) -> some View {
        let name = AgentManager.shared.agent(for: agent)?.displayName ?? L("this agent")
        return HStack(alignment: .center, spacing: theme.space.s8) {
            Image(systemName: "key")
                .glyphSize(.footnote)
                .foregroundStyle(theme.text.secondary)
                .accessibilityHidden(true)
            Text(verbatim: L("This run used \(name)'s own \(secret.label). Change it in the Vault."))
                .font(SettingsFont.footnote)
                .foregroundStyle(theme.text.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: theme.space.s8)
            SettingsButton(.secondary, "Open Vault", icon: "key", size: .small) {
                WorkflowRunLauncher.openKeys(agentId: agent)
            }
        }
        .padding(theme.space.s12)
        .settingsChrome(.inset)
    }

    /// Points the workflow at the account the value was saved under.
    private func bind(_ key: String, to account: String) {
        let store = InstalledWorkflowStore.shared
        guard var current = store.workflow(id: workflow.id), current.bindings.secrets[key] != account else { return }
        current.bindings.secrets[key] = account
        WorkflowErrorText.saving(L("Couldn’t save the key")) { try store.save(current) }
    }

    // MARK: Actions

    /// The failure's own fix, unless the key field above already is it.
    private func shownRemedy(_ remedy: WorkflowActivityRemedy?, fixesKeysInPlace: Bool) -> WorkflowActivityRemedy? {
        guard let remedy else { return nil }
        switch remedy {
        case .signInAgain, .replaceKey, .addKeys: return fixesKeysInPlace ? nil : remedy
        case .fixAutomation: return nil
        case .fix, .setUp: return remedy
        }
    }

    private func remedyOpensSetup(_ remedy: WorkflowActivityRemedy?) -> Bool {
        switch remedy {
        case .signInAgain?, .replaceKey?, .setUp?: return true
        default: return false
        }
    }

    private func actions(remedy: WorkflowActivityRemedy?, focus: WorkflowSetupWizardView.Step?, reviewsSetup: Bool)
        -> some View
    {
        FlowLayout(spacing: theme.space.s8) {
            if let remedy {
                SettingsButton(.primary, remedy.title, size: .small, verbatim: true) { perform(remedy, focus: focus) }
            }
            if reviewsSetup {
                SettingsButton(
                    .secondary, "Review Setup", icon: "checklist", size: .small,
                    help: "Opens Set Up on the step that holds this fix"
                ) { onSetUp(focus) }
                .settingsLandingAnchor("workflows.runReviewSetup")
            }
            if let onRetry {
                SettingsButton(
                    .secondary, "Retry from Failed Step", icon: "arrow.uturn.forward", size: .small,
                    help: "Runs the failed step and everything after it again, keeping the steps that finished."
                ) { onRetry() }
            }
            if let onFix {
                SettingsButton(
                    .tertiary, "Fix It", icon: "wand.and.stars", size: .small,
                    help: "Opens the workflow in an Architect chat that reads this run, fixes the failed step, and re-tests it."
                ) { onFix() }
                .settingsLandingAnchor("workflows.runFix")
            }
        }
    }

    private func perform(_ remedy: WorkflowActivityRemedy, focus: WorkflowSetupWizardView.Step?) {
        switch remedy {
        case .fix(let fix): fix.perform(over: NSApp.keyWindow) { onRetry?() }
        case .signInAgain, .replaceKey: onSetUp(.secrets)
        case .setUp, .fixAutomation: onSetUp(focus)
        case .addKeys: WorkflowRunLauncher.openKeys(agentId: run.caller.credentialAgentID)
        }
    }

    // MARK: Technical details

    private func technicalDetails(_ reason: String) -> some View {
        VStack(alignment: .leading, spacing: theme.space.s6) {
            WorkflowTextLink(
                title: showsDetails ? L("Hide technical details") : L("Technical details"),
                icon: showsDetails ? "chevron.down" : "chevron.right"
            ) {
                withAnimation(theme.motion.quick) { showsDetails.toggle() }
            }
            if showsDetails {
                Text(verbatim: reason)
                    .font(SettingsFont.monoSmall)
                    .foregroundStyle(theme.text.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(theme.space.s8)
                    .settingsChrome(.code)
            }
        }
    }
}
