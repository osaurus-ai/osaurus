//
//  LessonPlan.swift
//  osaurus
//
//  Turns the interview's answers into a learning plan: the index's
//  essentials first, since every other lesson needs a model that works,
//  then every lesson an answer recommends, strongest first, ties in index
//  order. Lessons the person already finished go to the back rather than
//  vanish, so the plan still reads as theirs.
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
        var seen: Set<String> = []
        let essentials = catalog.index.essentials.filter { catalog.lessons[$0] != nil && seen.insert($0).inserted }
        let order = catalog.orderedLessons.map(\.id)
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let scored = score.filter { $0.value > 0 && !seen.contains($0.key) }.keys.sorted { a, b in
            if score[a] != score[b] { return score[a, default: 0] > score[b, default: 0] }
            return position[a, default: .max] < position[b, default: .max]
        }
        let plan = essentials + scored
        return plan.filter { !completed.contains($0) } + plan.filter { completed.contains($0) }
    }
}
