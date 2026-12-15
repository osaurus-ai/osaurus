import Foundation
import Testing

@testable import OsaurusCore

@Suite("Max Steps per Run")
struct DelegatedStepLimitTests {

    // MARK: - Limit

    @Test func userLimitIsTheDefaultAndTheCeiling() {
        #expect(DelegatedStepLimit.effective(requested: nil, userLimit: 120) == 120)
        #expect(DelegatedStepLimit.effective(requested: 30, userLimit: 120) == 30)
        #expect(DelegatedStepLimit.effective(requested: 500, userLimit: 120) == 120)
        #expect(DelegatedStepLimit.effective(requested: 0, userLimit: 120) == 1)
        #expect(DelegatedStepLimit.effective(requested: nil, userLimit: 5_000) == 300)
        #expect(DelegatedStepLimit.effective(requested: nil, userLimit: 1) == 10)
    }

    @Test func oldConfigFilesDecodeToTheDefault() throws {
        let policy = try JSONDecoder().decode(
            AutonomyPolicy.self,
            from: Data(#"{"globalPreset":"balanced","lockAppWhileWorking":false}"#.utf8)
        )
        #expect(policy.maxStepsPerRun == DelegatedStepLimit.defaultValue)
        #expect(!policy.lockAppWhileWorking)

        let browser = try JSONDecoder().decode(
            BrowserConfiguration.self,
            from: Data(#"{"pluginProfilesMigrated":true}"#.utf8)
        )
        #expect(browser.maxStepsPerRun == DelegatedStepLimit.defaultValue)
        #expect(browser.pluginProfilesMigrated)
    }

    @Test func storedLimitsRoundTripAndClamp() throws {
        let policy = try JSONDecoder().decode(
            AutonomyPolicy.self,
            from: JSONEncoder().encode(AutonomyPolicy(maxStepsPerRun: 180))
        )
        #expect(policy.maxStepsPerRun == 180)
        let tooHigh = try JSONDecoder().decode(AutonomyPolicy.self, from: Data(#"{"maxStepsPerRun":9000}"#.utf8))
        #expect(tooHigh.maxStepsPerRun == 300)

        let browser = try JSONDecoder().decode(
            BrowserConfiguration.self,
            from: JSONEncoder().encode(BrowserConfiguration(maxStepsPerRun: 70))
        )
        #expect(browser.maxStepsPerRun == 70)
    }

    @Test func browserWallClockGrowsWithTheStepCap() {
        #expect(BrowserUseKind.wallClockSeconds(maxSteps: 40) == 900)
        #expect(BrowserUseKind.wallClockSeconds(maxSteps: 200) == 4_000)
    }

    // MARK: - Computer Use result mapping

    private func progress() -> ComputerUseProgress {
        var progress = ComputerUseProgress()
        progress.record(step: 1, label: "Open Mail", check: .notChecked)
        progress.record(step: 2, label: "Click button \"New Message\" in Mail", check: .changed)
        progress.record(step: 3, label: "Type 18 characters into text field \"To\" in Mail", check: .noVisibleChange)
        progress.app = "Mail"
        progress.window = "New Message"
        return progress
    }

    private func result(_ outcome: RunOutcome, steps: Int) -> ComputerUseRunResult {
        var metrics = ComputerUseRunMetrics()
        metrics.steps = steps
        return ComputerUseRunResult(outcome: outcome, metrics: metrics, progress: progress())
    }

    @Test func stepCapReturnsAPartialResultToContinueFrom() throws {
        let mapped = try ComputerUseKind.mapOutcome(result(.stepCapReached, steps: 50), model: "m", maxSteps: 50)
        #expect(mapped.payload["partial"] as? Bool == true)
        #expect(mapped.payload["success"] as? Bool == false)
        #expect(mapped.payload["steps"] as? Int == 50)
        #expect(mapped.payload["max_steps"] as? Int == 50)
        #expect(mapped.payload["current_app"] as? String == "Mail")
        #expect(mapped.payload["current_window"] as? String == "New Message")
        let completed = try #require(mapped.payload["completed"] as? [String])
        #expect(
            completed == [
                "Step 1: Open Mail",
                "Step 2: Click button \"New Message\" in Mail",
                "Step 3: Type 18 characters into text field \"To\" in Mail (no visible change)",
            ]
        )
        #expect(mapped.payload["next"] as? String == ComputerUseKind.continueInstruction)
        let summary = try #require(mapped.payload["summary"] as? String)
        #expect(summary.hasPrefix("Stopped after all 50 steps without finishing."))
        #expect(summary.contains("Ended in: Mail — New Message"))
    }

    @Test func timeLimitIsAlsoContinuable() throws {
        let mapped = try ComputerUseKind.mapOutcome(
            result(.deadEnd(reason: RunOutcome.timeLimitReason), steps: 31),
            model: "m",
            maxSteps: 80
        )
        #expect(mapped.payload["partial"] as? Bool == true)
        let summary = try #require(mapped.payload["summary"] as? String)
        #expect(summary.hasPrefix("Stopped at the time limit after 31 of 80 steps"))
    }

    @Test func otherFailuresCarryTheProgressInTheirMessage() {
        do {
            _ = try ComputerUseKind.mapOutcome(
                result(.gaveUp(reason: "No To field"), steps: 3),
                model: "m",
                maxSteps: 50
            )
            Issue.record("gaveUp must stay a failure")
        } catch let SubagentError.executionFailed(message, retryable, _, _) {
            #expect(!retryable)
            #expect(message.hasPrefix("Gave up: No To field"))
            #expect(message.contains("Progress before stopping:\nActions taken:\n- Step 1: Open Mail"))
        } catch {
            Issue.record("expected executionFailed, got \(error)")
        }
    }

    @Test func progressListsOnlyTheNewestActions() {
        var progress = ComputerUseProgress()
        for step in 1 ... 25 { progress.record(step: step, label: "Click \(step)", check: .failed) }
        let lines = progress.lines()
        #expect(lines.count == 21)
        #expect(lines.first == "(5 earlier actions not listed)")
        #expect(lines.last == "Step 25: Click 25 (failed)")
    }

    // MARK: - Browser Use

    @Test func browserCapFallsBackToTheStepLog() {
        let log = BrowserStepLog()
        log.record(
            step: log.increment(),
            label: "Open example.com",
            result: "[ok] open -> navigated to https://example.com"
        )
        log.record(step: log.increment(), label: "Click “Next”", result: "click failed: not found. Try again.")
        let steps = log.report()
        #expect(
            steps == [
                "Step 1: Open example.com -> Navigated to https://example.com",
                "Step 2: Click “Next” -> Not found (failed)",
            ]
        )
        #expect(BrowserUseKind.capProgress(digest: "Found two of three.", steps: steps) == "Found two of three.")
        #expect(BrowserUseKind.capProgress(digest: "", steps: steps) == "\n- " + steps.joined(separator: "\n- "))
        #expect(BrowserUseKind.capProgress(digest: "", steps: []) == nil)
    }

    @Test func browserTimeLimitKeepsTheStepLog() throws {
        let steps = ["Step 1: Open example.com -> Navigated to https://example.com"]
        let summary = try #require(BrowserUseKind.timeLimitSummary(iterations: 6, maxSteps: 40, steps: steps))
        #expect(summary.hasPrefix("Stopped at the time limit after 6 of 40 steps without finishing."))
        #expect(summary.contains(steps[0]))
        #expect(BrowserUseKind.timeLimitSummary(iterations: 1, maxSteps: 40, steps: []) == nil)
    }

    @Test func browserPartialResultTellsTheParentToContinue() {
        let result = BrowserUseKind.result(
            model: "m",
            summary: "Stopped",
            success: false,
            steps: 50,
            maxSteps: 50,
            partial: true,
            visited: ["https://example.com"],
            completed: ["Step 1: Open example.com"],
            usage: AgentSubagentUsage()
        )
        #expect(result.payload["max_steps"] as? Int == 50)
        #expect(result.payload["completed"] as? [String] == ["Step 1: Open example.com"])
        #expect(result.payload["next"] as? String == BrowserUseKind.continueInstruction)

        let finished = BrowserUseKind.result(
            model: "m",
            summary: "Done",
            success: true,
            steps: 4,
            maxSteps: 50,
            partial: false,
            visited: [],
            usage: AgentSubagentUsage()
        )
        #expect(finished.payload["next"] == nil)
    }
}
