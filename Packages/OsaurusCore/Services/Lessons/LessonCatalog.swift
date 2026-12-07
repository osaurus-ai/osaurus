//
//  LessonCatalog.swift
//  osaurus
//
//  Loads the lessons that ship in Resources/Lessons: `lessons-index.json`
//  (Start here and the lesson groups), `lesson-<id>.json` for each lesson
//  the index names, and `lessons-interview.json`. Debug builds read
//  OSAURUS_LESSONS_DIR instead when it is set, so a lesson can be edited
//  and reloaded without rebuilding.
//

import Foundation

struct LessonCatalog: Equatable, Sendable {
    var index: LessonIndex
    var lessons: [String: Lesson]
    var interview: LessonInterview

    static let empty = LessonCatalog(
        index: LessonIndex(version: 1, startHere: [], groups: []), lessons: [:],
        interview: LessonInterview(questions: []))

    /// Every lesson in index order.
    var orderedLessons: [Lesson] {
        var seen: Set<String> = []
        return index.groups.flatMap(\.lessons).compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return lessons[id]
        }
    }

    func lesson(_ id: String) -> Lesson? { lessons[id] }

    // MARK: - Loading

    enum LoadError: Error, CustomStringConvertible {
        case missing(String)
        case malformed(String, Error)

        var description: String {
            switch self {
            case .missing(let name): return "\(name).json is missing"
            case .malformed(let name, let error): return "\(name).json: \(error)"
            }
        }
    }

    /// The shipped catalog; empty, never crashing, when a file is broken.
    static let bundled: LessonCatalog = {
        do {
            return try load()
        } catch {
            print("[Osaurus] Lessons failed to load: \(error)")
            return .empty
        }
    }()

    static func load(directory: URL? = overrideDirectory) throws -> LessonCatalog {
        let read: (String) throws -> Data = { name in
            guard let url = resourceURL(name, directory: directory) else { throw LoadError.missing(name) }
            return try Data(contentsOf: url)
        }
        return try load(read: read)
    }

    /// Builds the catalog from `read`, which returns a file's bytes by name.
    static func load(read: (String) throws -> Data) throws -> LessonCatalog {
        func decode<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
            let data = try read(name)
            do {
                return try JSONDecoder().decode(type, from: data)
            } catch {
                throw LoadError.malformed(name, error)
            }
        }
        let index = try decode(LessonIndex.self, "lessons-index")
        var ids = index.groups.flatMap(\.lessons)
        for quest in index.startHere {
            if case .lesson(let id) = quest.opens { ids.append(id) }
        }
        var lessons: [String: Lesson] = [:]
        for id in ids where lessons[id] == nil {
            lessons[id] = try decode(Lesson.self, "lesson-\(id)")
        }
        let interview = try decode(LessonInterview.self, "lessons-interview")
        return LessonCatalog(index: index, lessons: lessons, interview: interview)
    }

    private static var overrideDirectory: URL? {
        #if DEBUG
            if let path = ProcessInfo.processInfo.environment["OSAURUS_LESSONS_DIR"], !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        #endif
        return nil
    }

    private static func resourceURL(_ name: String, directory: URL?) -> URL? {
        if let directory {
            let url = directory.appendingPathComponent("\(name).json")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Lessons")
            ?? Bundle.module.url(forResource: name, withExtension: "json")
    }

    // MARK: - Validation

    /// Every problem a lesson file has that decoding can't catch: unknown
    /// lesson or anchor ids, duplicate ids, empty steps.
    func problems(knownAnchors: Set<String> = LessonAnchors.all) -> [String] {
        var problems: [String] = []
        var lessonIds: Set<String> = []
        for group in index.groups {
            for id in group.lessons {
                if !lessonIds.insert(id).inserted { problems.append("lesson `\(id)` is listed twice") }
                if lessons[id] == nil { problems.append("group `\(group.id)` names missing lesson `\(id)`") }
            }
        }
        for id in index.essentials where !lessonIds.contains(id) {
            problems.append("essential `\(id)` isn't a lesson any group lists")
        }
        var questIds: Set<String> = []
        for quest in index.startHere {
            if !questIds.insert(quest.id).inserted { problems.append("quest `\(quest.id)` is listed twice") }
            if case .lesson(let id) = quest.opens, !lessonIds.contains(id) {
                problems.append("quest `\(quest.id)` opens `\(id)`, which no group lists")
            }
            for id in quest.existing?.when.lessonIds ?? [] where lessons[id] == nil {
                problems.append("quest `\(quest.id)` names missing lesson `\(id)`")
            }
        }
        for (id, lesson) in lessons {
            if lesson.id != id { problems.append("lesson-\(id).json has id `\(lesson.id)`") }
            if lesson.steps.isEmpty { problems.append("lesson `\(id)` has no steps") }
            var stepIds: Set<String> = []
            for step in lesson.steps {
                if !stepIds.insert(step.id).inserted { problems.append("lesson `\(id)` repeats step `\(step.id)`") }
                if let anchor = step.highlight, !knownAnchors.contains(anchor) {
                    problems.append("lesson `\(id)` step `\(step.id)` highlights unknown anchor `\(anchor)`")
                }
                if step.reveal == .modelPicker, !(step.highlight ?? "").hasPrefix("lessons.modelPicker") {
                    problems.append("lesson `\(id)` step `\(step.id)` reveals the model picker without highlighting in it")
                }
                if let link = step.learnMore, link.url.scheme != "https" || link.url.host == nil {
                    problems.append("lesson `\(id)` step `\(step.id)` links to `\(link.url)`, which isn't an https page")
                }
                var named = step.completeWhen?.lessonIds ?? []
                for note in step.notes ?? [] { named.formUnion(note.when.lessonIds) }
                for other in named where lessons[other] == nil {
                    problems.append("lesson `\(id)` step `\(step.id)` names missing lesson `\(other)`")
                }
            }
        }
        var milestoneIds: Set<String> = []
        for milestone in index.milestones {
            if !milestoneIds.insert(milestone.id).inserted {
                problems.append("milestone `\(milestone.id)` is listed twice")
            }
            if !milestone.when.countsToBaseline.isEmpty {
                problems.append("milestone `\(milestone.id)` uses `increased`, which needs a step to compare against")
            }
            for id in milestone.when.lessonIds where lessons[id] == nil {
                problems.append("milestone `\(milestone.id)` names missing lesson `\(id)`")
            }
        }
        var questionIds: Set<String> = []
        for question in interview.questions {
            if !questionIds.insert(question.id).inserted { problems.append("question `\(question.id)` is listed twice") }
            if question.options.count < 2 { problems.append("question `\(question.id)` has fewer than two options") }
            var optionIds: Set<String> = []
            for option in question.options {
                if !optionIds.insert(option.id).inserted {
                    problems.append("question `\(question.id)` repeats option `\(option.id)`")
                }
                for lesson in option.weights.keys where lessons[lesson] == nil {
                    problems.append("question `\(question.id)` option `\(option.id)` weights missing lesson `\(lesson)`")
                }
            }
        }
        return problems.sorted()
    }
}
