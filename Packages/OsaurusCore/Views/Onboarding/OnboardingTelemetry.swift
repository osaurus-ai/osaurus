//
//  OnboardingTelemetry.swift
//  osaurus
//
//  Maps onboarding funnel moments onto `TelemetryService` events. Kept
//  separate from the generic service so the event names and the step
//  vocabulary live next to the onboarding UI they describe.
//

import Aptabase
import Foundation

@MainActor
enum OnboardingTelemetry {
    // The `service` parameter defaults to the shared instance for app use;
    // tests inject a recording service to assert the exact event name and
    // properties each funnel moment produces.

    /// Which DMG the user installed from. `full` ships Raptor 0.7 inside the
    /// app (see `BundledModelSeeder`) and skips the Configure AI step, so
    /// every funnel event carries this so the two flows can be compared.
    enum Distribution: String {
        case light
        case full

        /// Resolved from the installed bundle; overridable for tests.
        static var current: Distribution {
            if let override = overrideForTests { return override }
            return BundledModelSeeder.isFullDistribution ? .full : .light
        }

        nonisolated(unsafe) static var overrideForTests: Distribution?
    }

    static let distributionKey = "distribution"

    private static func withDistribution(
        _ props: [String: Value],
        _ distribution: Distribution
    ) -> [String: Value] {
        var props = props
        props[distributionKey] = distribution.rawValue
        return props
    }

    /// Onboarding began (fired once per run, regardless of entry step).
    static func started(
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("onboarding_started", withDistribution([:], distribution))
    }

    /// A step became visible. The primary funnel signal — counting users per
    /// step yields both reach-per-step and the drop-off point.
    static func stepViewed(
        _ step: OnboardingStep,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track(
            "onboarding_step_viewed",
            withDistribution(["step": step.telemetryName, "step_index": step.rawValue], distribution)
        )
    }

    /// The user committed to a brain on the Configure AI step. `source` is the
    /// low-cardinality path (`hosted` | `local` | `provider_key`); the
    /// bring-your-own-key path also carries the closed-enum `provider` type,
    /// and the local path carries `download_started` — whether committing
    /// kicked off a background model download (vs. an already-downloaded
    /// model). `surface` is `onboarding` or `chat_sheet` (Choose a Brain over
    /// the first-run chat). No key, model id, or URL is ever attached.
    /// Selection is payment-free — this fires at the proceed moment, not on
    /// any checkout.
    static func brainSourceSelected(
        _ source: BrainSource,
        downloadStarted: Bool? = nil,
        surface: String = "onboarding",
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = ["source": source.telemetryValue, "surface": surface]
        if let provider = source.providerTelemetryValue {
            props["provider"] = provider
        }
        if let downloadStarted {
            props["download_started"] = downloadStarted
        }
        service.track("brain_source_selected", withDistribution(props, distribution))
    }

    /// The user actively skipped a step via its secondary "Skip" control —
    /// distinguishes "skipped" from "completed" for a given step. The full
    /// distribution also reports Configure AI here when the bundled model
    /// let onboarding bypass the step on the user's behalf.
    static func stepSkipped(
        _ step: OnboardingStep,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track(
            "onboarding_step_skipped",
            withDistribution(["step": step.telemetryName], distribution)
        )
    }

    /// Onboarding closed. `via` separates a genuine finish (Configure AI's
    /// download / connect / set-up-later paths) from an early skip (Skip
    /// setup); `lastStep` is the step they were on when they left — the
    /// skip drop-off point.
    ///
    /// Note: usage consent is now decided on the *first* (Welcome) step. If
    /// the user opted in there, this event — including a `skipButton`
    /// drop-off at any later step — is sent live, which is the whole point of
    /// moving the opt-in up front. If they never opted in, consent stays
    /// undecided and the event is buffered, then dropped when
    /// `finishOnboarding` finalizes the decline.
    ///
    /// The Classic upgrade screen adds `raptor_download`: whether its
    /// Get Raptor 0.7 switch started a download.
    static func completed(
        lastStep: OnboardingStep,
        via: Completion,
        raptorDownload: Bool? = nil,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = ["last_step": lastStep.telemetryName, "via": via.rawValue]
        if let raptorDownload { props["raptor_download"] = raptorDownload }
        service.track("onboarding_completed", withDistribution(props, distribution))
    }

    enum Completion: String {
        /// Finished the flow through Configure AI (download, provider
        /// connect, or "Set up later").
        case finishButton = "finish_button"
        /// Left early via Skip setup; Home's Start card still follows.
        case skipButton = "skip_button"
        /// Finished Configure AI after an installed bundle skipped the
        /// welcome step; Home opens without its Start card.
        case bundleSkip = "bundle_skip"
        /// The Classic upgrade screen's Add starter team: the team and
        /// default workflows were added, and Home's Start card follows.
        case classicInstall = "classic_install"
        /// The Classic upgrade screen's Keep my setup (or Skip setup):
        /// nothing was created.
        case classicKeep = "classic_keep"
    }

    // MARK: - First run in chat

    // Every property below is a closed token (a brain state, a path, a step,
    // a discovery item) or a count. No message text, file or folder name,
    // workflow output, or model id is attached.

    /// The authored opening appeared in the first chat. `brain` is where
    /// the chat runs: `local`, `bridged`, `downloading`, `provider`, `none`.
    static func agentOpeningShown(
        brain: OnboardingBrainState,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("onboarding_agent_opening_shown", withDistribution(["brain": brain.telemetryName], distribution))
    }

    /// A teammate card was chosen. `path` is the path id.
    static func agentPathSelected(
        _ pathId: String,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("onboarding_agent_path_selected", withDistribution(["path": pathId], distribution))
    }

    /// The first run ended. `reason` is `first_task` or `dismissed`; `step`
    /// is the step it ended on; `ask` is whether an authored ask ran.
    static func agentFinished(
        reason: OnboardingPlan.FinishReason,
        step: String?,
        ask: Bool,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        var props: [String: Value] = ["reason": reason.rawValue, "ask": ask]
        if let step { props["step"] = step }
        service.track("onboarding_agent_finished", withDistribution(props, distribution))
    }

    /// An offer to keep a default workflow running settled. `offer` is
    /// `turn_on`; `outcome` is `taken`, `declined`, or `failed`.
    static func keepResolved(
        offer: String,
        outcome: OnboardingKeep.Outcome,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track(
            "onboarding_keep_resolved",
            withDistribution(["offer": offer, "outcome": outcome.telemetryName], distribution)
        )
    }

    /// The Choose a Brain sheet opened over the first-run chat.
    static func brainChooserOpened(
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("onboarding_brain_chooser_opened", withDistribution([:], distribution))
    }

    // MARK: - Start card on Home

    // Closed tokens and counts only: no topic, file, folder, result or
    // model id.

    /// Home's Start card appeared, once per launch. `brain` is where the
    /// answers are written, as for the chat opening.
    static func startCardShown(
        brain: OnboardingBrainState,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("home_start_card_shown", withDistribution(["brain": brain.telemetryName], distribution))
    }

    /// A first task was picked on the card.
    static func firstTaskPicked(
        _ task: FirstTask,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("home_first_task_picked", withDistribution(["task": task.rawValue], distribution))
    }

    /// The access step settled: `granted` or `denied` (a refused macOS
    /// dialog or a cancelled project panel).
    static func firstTaskAccess(
        _ task: FirstTask,
        granted: Bool,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track(
            "home_first_task_access",
            withDistribution(["task": task.rawValue, "outcome": granted ? "granted" : "denied"], distribution))
    }

    /// A run started from the card settled. `next` is true for a Try next
    /// run; `outcome` is `completed` or `failed`.
    static func firstTaskFinished(
        _ task: FirstTask,
        next: Bool,
        completed: Bool,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track(
            "home_first_task_finished",
            withDistribution(
                ["task": task.rawValue, "next": next, "outcome": completed ? "completed" : "failed"], distribution))
    }

    /// The card ended. `via` is `finished`, `skipped`, `asked` or
    /// `unavailable`; `tried` counts the first tasks that finished.
    static func startCardEnded(
        via: HomeFirstRunStore.Ending,
        tried: Int,
        distribution: Distribution = .current,
        service: TelemetryService = .shared
    ) {
        service.track("home_start_card_ended", withDistribution(["via": via.rawValue, "tried": tried], distribution))
    }

    // MARK: - Discovery

    /// A discovery card showed in a new chat. `new` is false when the card
    /// was shown before.
    static func discoveryShown(_ item: DiscoveryItem, new: Bool, service: TelemetryService = .shared) {
        service.track("discovery_card_shown", ["item": item.rawValue, "new": new])
    }

    /// A discovery was opened from its card or from Set Up Osaurus.
    static func discoveryOpened(_ item: DiscoveryItem, from source: String, service: TelemetryService = .shared) {
        service.track("discovery_opened", ["item": item.rawValue, "source": source])
    }

    /// A discovery's primary action was taken.
    static func discoveryTaken(_ item: DiscoveryItem, service: TelemetryService = .shared) {
        service.track("discovery_taken", ["item": item.rawValue])
    }

    /// A card was dismissed (retired for good) or Not Now was chosen in its
    /// walkthrough. `via` is `dismiss` or `not_now`.
    static func discoveryDeclined(_ item: DiscoveryItem, via: String, service: TelemetryService = .shared) {
        service.track("discovery_declined", ["item": item.rawValue, "via": via])
    }

    /// An item that had shown as a card became done in app state.
    static func discoveryCompleted(_ item: DiscoveryItem, service: TelemetryService = .shared) {
        service.track("discovery_completed", ["item": item.rawValue])
    }
}

extension OnboardingBrainState {
    var telemetryName: String {
        switch self {
        case .local: return "local"
        case .bridged: return "bridged"
        case .downloadingLocked: return "downloading"
        case .provider: return "provider"
        case .cloudConnecting: return "cloud_connecting"
        case .none: return "none"
        }
    }
}

extension OnboardingStep {
    /// Stable, human-readable name used in telemetry. Decoupled from
    /// `rawValue` so the funnel survives reordering or removal of steps in the
    /// upcoming onboarding revamp.
    var telemetryName: String {
        switch self {
        case .welcome: return "welcome"
        case .configureAI: return "configure_ai"
        case .classicUpgrade: return "classic_upgrade"
        }
    }
}
