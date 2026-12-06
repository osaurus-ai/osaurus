//
//  LessonCopyTests.swift
//  osaurusTests
//
//  Lesson wording the person reads: every bold label names something the
//  app really draws, and neither the lessons nor the window use internal
//  names or point by position. The rules are in Resources/Lessons/README.md.
//

import Foundation
import Testing

@testable import OsaurusCore

@MainActor
struct LessonCopyTests {
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Every string literal in the app's own source.
    private static func appLiterals() throws -> Set<String> {
        var literals: Set<String> = []
        let pattern = try NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)
        for root in ["Views", "Models", "Managers", "Services", "AppleApps"] {
            let url = packageRoot.appendingPathComponent(root)
            let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
            while let file = files?.nextObject() as? URL {
                guard file.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                let range = NSRange(text.startIndex..., in: text)
                for match in pattern.matches(in: text, range: range) {
                    if let literal = Range(match.range(at: 1), in: text) { literals.insert(String(text[literal])) }
                }
            }
        }
        return literals
    }

    private static func lessonTexts() -> [(label: String, text: String)] {
        LessonCatalog.bundled.orderedLessons.flatMap { lesson in
            lesson.steps.flatMap { step in
                [("\(lesson.id).\(step.id)", step.body)]
                    + (step.notes ?? []).map { ("\(lesson.id).\(step.id) note", $0.text) }
            }
        }
    }

    @Test func everyBoldLabelIsOnScreenText() throws {
        let literals = try Self.appLiterals()
        var labels = 0
        for (place, text) in Self.lessonTexts() {
            for label in LessonText.labels(in: text) {
                labels += 1
                #expect(literals.contains(label), "\(place): **\(label)** is not a label in the app")
            }
        }
        #expect(labels > 0)
    }

    @Test func boldIsParsed_andCountsAreOfTheVisibleText() {
        let text = "Click **Add Automation** to begin."
        #expect(LessonText.labels(in: text) == ["Add Automation"])
        #expect(LessonText.plain(text) == "Click Add Automation to begin.")
    }

    @Test func theBannedWordsAreCaught() {
        #expect(OnboardingEvalHarness.lessonBannedWords(in: "Open the Architect below.") == ["Architect", "below"])
        #expect(OnboardingEvalHarness.lessonBannedWords(in: "Pick a **Working Folder**.").isEmpty)
        #expect(OnboardingEvalHarness.lessonBannedWords(in: "Choose a working folder.") == ["working folder"])
        #expect(OnboardingEvalHarness.lessonBannedWords(in: "Add a tool server!").count == 2)
    }

    /// The window's own lines follow the lessons' rules.
    @Test func theWindowSpeaksPlainly() throws {
        let url = Self.packageRoot.appendingPathComponent("Views/Lessons/LessonsWindowView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        // Anything that reads as words: a capital, then at least one space.
        let pattern = try NSRegularExpression(pattern: #""([A-Z](?:[^"\\\n]|\\.)*\s(?:[^"\\\n]|\\.)*)""#)
        let lines = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
        #expect(lines.count > 20)
        for line in lines {
            #expect(OnboardingEvalHarness.lessonBannedWords(in: line).isEmpty, "“\(line)”")
        }
    }
}
