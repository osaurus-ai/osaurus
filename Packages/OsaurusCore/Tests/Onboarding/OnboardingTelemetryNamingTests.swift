//
//  OnboardingTelemetryNamingTests.swift
//  osaurusTests
//
//  Locks the onboarding telemetry "contract" — the stable string names
//  for each funnel step and each completion path. These strings are the
//  dimension values the analytics dashboards group by, so an accidental
//  rename (or a reordered/removed step) would silently split or break the
//  funnel without any compile error. These tests fail loudly instead.
//

import Testing

@testable import OsaurusCore

@MainActor
struct OnboardingTelemetryNamingTests {

    @Test func step_names_match_the_documented_contract() {
        #expect(OnboardingStep.welcome.telemetryName == "welcome")
        #expect(OnboardingStep.configureAI.telemetryName == "configure_ai")
        #expect(OnboardingStep.classicUpgrade.telemetryName == "classic_upgrade")
    }

    /// `telemetryName` is intentionally decoupled from `rawValue` so the
    /// funnel survives reordering. Guard that every case still maps to a
    /// distinct, non-empty name — a duplicate would merge two steps in the
    /// dashboard, an empty one would drop a step.
    @Test func every_step_has_a_unique_non_empty_name() {
        let names = OnboardingStep.allCases.map(\.telemetryName)
        #expect(names.allSatisfy { !$0.isEmpty })
        #expect(Set(names).count == OnboardingStep.allCases.count)
    }

    @Test func completion_raw_values_match_the_documented_contract() {
        #expect(OnboardingTelemetry.Completion.finishButton.rawValue == "finish_button")
        #expect(OnboardingTelemetry.Completion.skipButton.rawValue == "skip_button")
        #expect(OnboardingTelemetry.Completion.bundleSkip.rawValue == "bundle_skip")
        #expect(OnboardingTelemetry.Completion.classicInstall.rawValue == "classic_install")
        #expect(OnboardingTelemetry.Completion.classicKeep.rawValue == "classic_keep")
    }

    /// Home's Start card: `task` on the first-task events and `via` on
    /// `home_start_card_ended`.
    @Test func start_card_values_match_the_documented_contract() {
        #expect(FirstTask.allCases.map(\.rawValue) == [
            "see_my_day", "catch_up_on_email", "look_something_up", "tidy_downloads", "catch_up_on_project",
        ])
        #expect(HomeFirstRunStore.Ending.finished.rawValue == "finished")
        #expect(HomeFirstRunStore.Ending.skipped.rawValue == "skipped")
        #expect(HomeFirstRunStore.Ending.asked.rawValue == "asked")
        #expect(HomeFirstRunStore.Ending.unavailable.rawValue == "unavailable")
    }

    /// `brain_source_selected`'s `source` dimension is a dashboard contract:
    /// `hosted` (managed Osaurus default), `local`, and `provider_key` must
    /// stay distinguishable and stable.
    @Test func brain_source_values_match_the_documented_contract() {
        #expect(BrainSource.osaurus.telemetryValue == "hosted")
        #expect(BrainSource.local.telemetryValue == "local")
        #expect(BrainSource.providerKey(.openai).telemetryValue == "provider_key")
        #expect(BrainSource.providerKey(.openai).providerTelemetryValue == "openai")
        #expect(BrainSource.osaurus.providerTelemetryValue == nil)
        #expect(BrainSource.local.providerTelemetryValue == nil)
    }
}
