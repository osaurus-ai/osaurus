//
//  LessonCatalogTests.swift
//  osaurusTests
//
//  The bundled lesson files: they load, agree with each other, point only
//  at anchors a view renders, and a typo fails instead of shipping.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct LessonCatalogTests {
    static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    @Test func theBundledLessonsLoad_andAgree() throws {
        let catalog = try LessonCatalog.load(directory: nil)
        #expect(catalog.problems().isEmpty, "\(catalog.problems())")
        #expect(catalog.orderedLessons.count == OnboardingEvalHarness.requiredLessons.count)
        #expect(catalog == LessonCatalog.bundled)
    }

    @Test func theEvalRowsPass() async {
        for check in ["lessons_catalog", "lessons_wording"] {
            let outcome = await OnboardingEvalHarness.run(check)
            #expect(outcome.passed, "\(check): \(outcome.checks.filter { $0.hasPrefix("FAIL") })")
        }
    }

    /// Every anchor a lesson may point at is drawn by some view: a lesson
    /// anchor with `lessonAnchor`, a settings anchor where search lands.
    @Test func everyAnchorIsRendered() throws {
        var source = ""
        for root in ["Views", "Managers", "PrivacyFilter"] {
            let url = Self.packageRoot.appendingPathComponent(root)
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift", file.lastPathComponent != "LessonAnchors.swift" else { continue }
                source += try String(contentsOf: file, encoding: .utf8)
            }
        }
        // The agent cards take theirs from `AgentsView.lessonAnchor(for:in:)`.
        let agentCards = Set(["planner", "courier", "keeper", "newest"].map { "lessons.agent.\($0)" })
        func applied(_ id: String, by modifiers: String) -> Bool {
            let quoted = NSRegularExpression.escapedPattern(for: "\"\(id)\"")
            return source.range(of: "(\(modifiers))[^\\n]{0,60}\(quoted)", options: .regularExpression) != nil
        }
        for id in LessonAnchors.lessonOnly where !agentCards.contains(id) {
            #expect(applied(id, by: "[lL]essonAnchor[(:]"), "\(id) is not on any view")
        }
        for id in LessonAnchors.settings {
            #expect(applied(id, by: "settingsLandingAnchor\\(|anchorId: |headerAnchor: "), "\(id) is not on any view")
        }
        #expect(agentCards.isSubset(of: LessonAnchors.all))
    }

    /// Every highlight a lesson step names is a known anchor.
    @Test func everyHighlightResolvesToAnAnchor() {
        for lesson in LessonCatalog.bundled.orderedLessons {
            for step in lesson.steps {
                guard let id = step.highlight else { continue }
                #expect(LessonAnchors.all.contains(id), "\(lesson.id).\(step.id) points at \(id)")
            }
        }
    }

    /// A step that finishes when a chat starts finishes while the answer is
    /// still coming, so the step after it must not take the person away.
    @Test func noStepLeavesAChatBeforeItsAnswer() {
        for lesson in LessonCatalog.bundled.orderedLessons {
            for (step, next) in zip(lesson.steps, lesson.steps.dropFirst()) {
                guard step.completeWhen?.countsToBaseline.contains(.chats) == true else { continue }
                #expect(next.go == nil, "\(lesson.id).\(next.id) leaves the chat \(step.id) just started")
            }
        }
    }

    @Test func theAgentCardsCarryTheirRoles_andTheNewestOwnAgentIsMarked() {
        let planner = Agent(name: "Planner", sourceTemplateID: Teammate.planner.templateID)
        let scout = Agent(name: "Scout", sourceTemplateID: Teammate.scout.templateID)
        let older = Agent(name: "Older", createdAt: Date(timeIntervalSince1970: 1))
        let newer = Agent(name: "Newer", createdAt: Date(timeIntervalSince1970: 2))
        let agents = [planner, scout, older, newer]
        #expect(AgentsView.lessonAnchor(for: planner, in: agents) == "lessons.agent.planner")
        #expect(AgentsView.lessonAnchor(for: scout, in: agents) == nil)
        #expect(AgentsView.lessonAnchor(for: older, in: agents) == nil)
        #expect(AgentsView.lessonAnchor(for: newer, in: agents) == "lessons.agent.newest")
    }

    @Test func anUnknownDestinationOrCountFailsToDecode() {
        let bad = [
            #"{"id":"s","title":"T","body":"B.","go":"nowhere"}"#,
            #"{"id":"s","title":"T","body":"B.","completeWhen":{"increased":"cats"}}"#,
            #"{"id":"s","title":"T","body":"B.","completeWhen":{"has":"chats","surface":"home"}}"#,
            #"{"id":"s","title":"T","body":"B.","control":{"permission":"telepathy"}}"#,
        ]
        for json in bad {
            #expect(throws: (any Error).self, "\(json)") {
                try JSONDecoder().decode(LessonStep.self, from: Data(json.utf8))
            }
        }
    }

    @Test func aMissingLessonOrAnchorIsAProblem() throws {
        var catalog = try LessonCatalog.load(directory: nil)
        catalog.index.groups[0].lessons.append("not-a-lesson")
        catalog.lessons["start-a-chat"]?.steps[0].highlight = "lessons.nowhere"
        let problems = catalog.problems()
        #expect(problems.contains { $0.contains("not-a-lesson") })
        #expect(problems.contains { $0.contains("lessons.nowhere") })
    }

    @Test func aLearnMoreLinkMustBeAnHttpsPage() throws {
        var catalog = try LessonCatalog.load(directory: nil)
        catalog.lessons["start-a-chat"]?.steps[0].learnMore = .init(title: "Read", url: URL(string: "http://example.com")!)
        #expect(catalog.problems().contains { $0.contains("http://example.com") })
        catalog.lessons["start-a-chat"]?.steps[0].learnMore = .init(title: "Read", url: URL(string: "https://example.com/a")!)
        #expect(catalog.problems().isEmpty)
    }

    @Test func theEncryptedLessonPointsAtTheLockAndLinksOut() throws {
        let lesson = try #require(LessonCatalog.bundled.lesson("private-cloud-chats"))
        #expect(lesson.steps.first?.completeWhen == .model(.encrypted))
        #expect(lesson.steps.contains { $0.highlight == "lessons.encryptedChip" })
        #expect(lesson.steps.contains { $0.go == .privacy && $0.highlight == "privacy.filter.encrypted" })
        #expect(lesson.steps.contains { $0.learnMore?.url.host == "docs.near.ai" })
    }

    @Test func aDirectoryOverridesTheBundle() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lessons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(
            #"{"version":1,"startHere":[],"groups":[{"id":"g","title":"G","lessons":["one"]}]}"#.utf8
        ).write(to: dir.appendingPathComponent("lessons-index.json"))
        try Data(
            #"{"id":"one","title":"One","summary":"S.","icon":"star","minutes":1,"steps":[{"id":"a","title":"A","body":"B."}]}"#
                .utf8
        ).write(to: dir.appendingPathComponent("lesson-one.json"))
        try Data(#"{"questions":[]}"#.utf8).write(to: dir.appendingPathComponent("lessons-interview.json"))
        let catalog = try LessonCatalog.load(directory: dir)
        #expect(catalog.orderedLessons.map(\.id) == ["one"])

        try FileManager.default.removeItem(at: dir.appendingPathComponent("lesson-one.json"))
        #expect(throws: (any Error).self) { try LessonCatalog.load(directory: dir) }
    }

    // MARK: Conditions

    @Test func conditionsReadTheSnapshot() throws {
        var snapshot = LessonSnapshot()
        snapshot.counts[.chats] = 3
        snapshot.surface = .workflows
        snapshot.fields[.workflowBrief] = "  "
        snapshot.grantedPermissions = [.calendar]
        snapshot.model = .init(id: "m", displayName: "M", kinds: [.local, .smallLocal])

        func decode(_ json: String) throws -> LessonCondition {
            try JSONDecoder().decode(LessonCondition.self, from: Data(json.utf8))
        }
        #expect(try decode(#"{"has":"chats"}"#).holds(in: snapshot))
        #expect(try !decode(#"{"has":"spaces"}"#).holds(in: snapshot))
        #expect(try decode(#"{"surface":"workflows"}"#).holds(in: snapshot))
        #expect(try !decode(#"{"filled":"workflowBrief"}"#).holds(in: snapshot), "whitespace is empty")
        #expect(try decode(#"{"permission":"calendar"}"#).holds(in: snapshot))
        #expect(try decode(#"{"model":"smallLocal"}"#).holds(in: snapshot))
        #expect(try !decode(#"{"model":"none"}"#).holds(in: snapshot))
        #expect(try decode(#"{"all":[{"model":"local"},{"not":{"model":"remote"}}]}"#).holds(in: snapshot))
        #expect(try decode(#"{"any":[{"has":"spaces"},{"has":"chats"}]}"#).holds(in: snapshot))
        #expect(try decode(#"{"lessonDone":"x"}"#).holds(in: snapshot, completed: ["x"]))

        let increased = try decode(#"{"increased":"chats"}"#)
        #expect(!increased.holds(in: snapshot), "no baseline, no change")
        #expect(!increased.holds(in: snapshot, baseline: [.chats: 3]))
        #expect(increased.holds(in: snapshot, baseline: [.chats: 2]))
        #expect(increased.countsToBaseline == [.chats])

        snapshot.model = nil
        #expect(try decode(#"{"model":"none"}"#).holds(in: snapshot))
    }

    @Test func encryptedCloudModelsAreTheirOwnKind() {
        let router = ModelPickerItem.Source.remote(
            providerName: "Osaurus", providerId: RemoteProviderManager.osaurusRouterProviderId)
        let sealed = ModelPickerItem(
            id: "osaurus/sealed", displayName: "Sealed", source: router, privacyLevel: .e2ee,
            supportsEncryptedChat: true, encryptedUpstreamModel: "upstream/sealed")
        let plain = ModelPickerItem(id: "osaurus/plain", displayName: "Plain", source: router)
        #expect(LessonModelReading.kinds(of: sealed, encryptedChatEnabled: true).isSuperset(of: [.osaurusCloud, .encrypted]))
        #expect(!LessonModelReading.kinds(of: sealed, encryptedChatEnabled: false).contains(.encrypted))
        #expect(!LessonModelReading.kinds(of: plain, encryptedChatEnabled: true).contains(.encrypted))
    }

    @Test func modelSizesAreReadFromTheirLabels() {
        #expect(LessonModelReading.billions("7B") == 7)
        #expect(LessonModelReading.billions("1.7B") == 1.7)
        #expect(LessonModelReading.billions("30B-A3B") == 30)
        #expect(LessonModelReading.billions("270M") == 0.27)
        #expect(LessonModelReading.billions("Q4") == nil)
        #expect(LessonModelReading.billions(nil) == nil)
    }
}
