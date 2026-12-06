//
//  LessonPlan.swift
//  osaurus
//
//  Turns the interview's answers into a learning plan: every lesson an
//  answer recommends, strongest first, ties in index order. Lessons the
//  person already finished go to the back rather than vanish, so the plan
//  still reads as theirs.
//

import Foundation

enum LessonPlan {
    static func recommend(answers: [String: [String]], catalog: LessonCatalog, completed: Set<String> = []) -> [String] {
        var score: [String: Int] = [:]
        for question in catalog.interview.questions {
            let chosen = Set(answers[question.id] ?? [])
            for option in question.options where chosen.contains(option.id) {
                for (lesson, weight) in option.weights where catalog.lessons[lesson] != nil {
                    score[lesson, default: 0] += weight
                }
            }
        }
        let order = catalog.orderedLessons.map(\.id)
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return score.filter { $0.value > 0 }.keys.sorted { a, b in
            let doneA = completed.contains(a), doneB = completed.contains(b)
            if doneA != doneB { return !doneA }
            if score[a] != score[b] { return score[a, default: 0] > score[b, default: 0] }
            return position[a, default: .max] < position[b, default: .max]
        }
    }
}
