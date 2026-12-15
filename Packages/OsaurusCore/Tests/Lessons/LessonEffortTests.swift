//
//  LessonEffortTests.swift
//  osaurusTests
//
//  The Choosing Effort lesson: what a model's Effort column offers and the
//  level in use become model kinds, each kind shows its note, and the
//  model picker's column headings fall back to the picker button while
//  the picker is closed.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct LessonEffortTests {
    private func runner(_ host: FakeLessonHost) -> LessonRunner {
        let name = "lessons-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return LessonRunner(
            catalog: .bundled, store: LessonProgressStore(defaults: defaults), host: host, polls: false, actionDelay: 0)
    }

    // MARK: Kinds

    @Test func aModelWithLevels_saysWhichLevelIsInUse() {
        let raptor = ["none", "low", "high"]
        #expect(LessonModelReading.effortKinds(levels: raptor, hasThinking: true, effort: "low") == [.effortLevels, .lightEffort])
        #expect(LessonModelReading.effortKinds(levels: raptor, hasThinking: true, effort: "high") == [.effortLevels, .highEffort])
        #expect(LessonModelReading.effortKinds(levels: raptor, hasThinking: true, effort: "none") == [.effortLevels, .effortNone])
        #expect(LessonModelReading.effortKinds(levels: raptor, hasThinking: false, effort: nil) == [.effortLevels])
        let full = ["none", "low", "medium", "high", "xhigh", "max"]
        #expect(LessonModelReading.effortKinds(levels: full, hasThinking: false, effort: "xhigh").contains(.highEffort))
        #expect(LessonModelReading.effortKinds(levels: full, hasThinking: false, effort: "medium") == [.effortLevels])
    }

    @Test func onAndOffIsThinkingOnly() {
        #expect(LessonModelReading.effortKinds(levels: nil, hasThinking: true, effort: nil) == [.thinkingOnly])
        #expect(LessonModelReading.effortKinds(levels: ["none", "high"], hasThinking: false, effort: "high") == [.thinkingOnly])
    }

    @Test func noControl_isClaimedOnlyOnceTheBundleIsRead() {
        #expect(LessonModelReading.effortKinds(levels: nil, hasThinking: false, effort: nil) == [.noEffort])
        #expect(LessonModelReading.effortKinds(levels: [], hasThinking: false, effort: nil, resolved: false).isEmpty)
    }

    // MARK: Notes

    @Test func aModelThatCantThinkHarder_isWarned_andOfferedOneThatCan() throws {
        let host = FakeLessonHost()
        host.models = [.effortModel: "Raptor 0.7"]
        host.current.model = .init(id: "apple", displayName: "Apple", kinds: [.foundation, .noEffort])
        let runner = runner(host)
        runner.open(lesson: "choosing-effort", source: .index)
        let step = try #require(runner.currentStep)
        let notes = runner.notes(for: step)
        #expect(notes.map(\.tone) == [.warning])
        #expect(notes.map(\.offer) == [.effortModel])
        #expect(host.heldAnchor == "lessons.modelPicker.effort")

        host.current.model = .init(id: "raptor", displayName: "Raptor", kinds: [.local, .effortLevels, .lightEffort])
        runner.refresh()
        #expect(runner.notes(for: step).map(\.tone) == [.info])
        #expect(runner.notes(for: step).allSatisfy { $0.offer == nil })
    }

    @Test func theLevelNote_followsTheLevelInUse() throws {
        let host = FakeLessonHost()
        host.current.model = .init(id: "raptor", displayName: "Raptor", kinds: [.local, .effortLevels, .highEffort])
        let runner = runner(host)
        runner.open(lesson: "choosing-effort", source: .index)
        runner.completeStep()
        let step = try #require(runner.currentStep)
        #expect(step.id == "levels")
        #expect(runner.notes(for: step).map(\.text).first?.contains("**Light**") == true)

        host.current.model?.kinds = [.local, .effortLevels, .lightEffort]
        runner.refresh()
        #expect(runner.notes(for: step).count == 1)
        #expect(runner.notes(for: step).first?.text.hasPrefix("Light") == true)

        host.current.model?.kinds = [.local, .effortLevels, .effortNone]
        runner.refresh()
        #expect(runner.notes(for: step).first?.text.contains("**None**") == true)
    }

    @Test func pickingAModel_pointsAtEachColumn() throws {
        let lesson = try #require(LessonCatalog.bundled.lesson("picking-a-model"))
        let highlights = lesson.steps.compactMap(\.highlight)
        #expect(highlights.contains("lessons.modelPicker.provider"))
        #expect(highlights.contains("lessons.modelPicker.model"))
    }

    // MARK: Anchors

    @Test func aColumnHeading_fallsBackToThePickerButton() {
        #expect(LessonAnchors.candidates(for: "lessons.modelPicker.provider") == ["lessons.modelPicker.provider", "lessons.modelPicker"])
        #expect(LessonAnchors.candidates(for: "lessons.composer") == ["lessons.composer"])
        #expect(LessonAnchors.isTarget("lessons.modelPicker", whileHolding: "lessons.modelPicker.provider"))
        #expect(!LessonAnchors.isTarget("lessons.modelPicker.provider", whileHolding: "lessons.modelPicker"))
        #expect(!LessonAnchors.isTarget("lessons.modelPicker", whileHolding: nil))
        for (anchor, standIns) in LessonAnchors.fallback {
            #expect(LessonAnchors.all.contains(anchor))
            #expect(standIns.allSatisfy(LessonAnchors.all.contains))
        }
    }

    /// A model with no Effort column opens a picker without it: the ring
    /// goes to the Model heading, where another model is chosen, and to the
    /// picker button while the picker is closed.
    @Test func theEffortRing_fallsBackToTheModelHeadingThenTheButton() {
        #expect(
            LessonAnchors.candidates(for: "lessons.modelPicker.effort")
                == ["lessons.modelPicker.effort", "lessons.modelPicker.model", "lessons.modelPicker"])
        #expect(LessonAnchors.isTarget("lessons.modelPicker.model", whileHolding: "lessons.modelPicker.effort"))
    }

    @Test func showMe_opensThePicker_onlyOnStepsThatRevealIt() throws {
        let catalog = LessonCatalog.bundled
        let revealing = catalog.lessons.values.flatMap { lesson in
            lesson.steps.filter { $0.reveal == .modelPicker }.map { "\(lesson.id).\($0.id)" }
        }
        #expect(
            Set(revealing)
                == ["choosing-effort.check", "choosing-effort.levels", "picking-a-model.provider", "picking-a-model.model"])
        var broken = catalog
        broken.lessons["start-a-chat"]?.steps[0].reveal = .modelPicker
        #expect(broken.problems().contains { $0.contains("reveals the model picker") })
    }

    @Test func theEffortRing_goesOnTheSectionThatSetsHowHardItThinks() {
        func section(_ id: String) -> ChatPickerOptionsSnapshot.Section {
            .init(id: id, title: id, rows: [], footnote: nil, reset: nil)
        }
        func effortID(_ ids: [String]) -> String? {
            ChatPickerOptionsSnapshot(modelID: "m", sections: ids.map(section)).effortSectionID
        }
        #expect(effortID(["reasoningEffort"]) == "reasoningEffort")
        #expect(effortID(["thinking", "reasoningEffort", "nativeMTPDepth"]) == "reasoningEffort")
        #expect(effortID(["thinking", "nativeMTPDepth"]) == "thinking")
        #expect(effortID(["nativeMTPDepth"]) == nil)
    }
}
