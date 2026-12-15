//
//  DelegatedStepLimit.swift
//  OsaurusCore — Subagent framework
//
//  The user's "Max Steps per Run" limit for Computer Use and Browser Use.
//  The setting is both the default and the ceiling: a parent model's
//  `max_steps` can lower it for one run but never raise it.
//

import Foundation

public enum DelegatedStepLimit {
    /// Accepted values, shared by the store clamp and the settings stepper.
    public static let range: ClosedRange<Int> = 10 ... 300
    public static let defaultValue = 50

    public static func clamp(_ value: Int) -> Int {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// The cap one run gets: the user's limit, or a smaller `requested` value.
    public static func effective(requested: Int?, userLimit: Int) -> Int {
        let ceiling = clamp(userLimit)
        guard let requested else { return ceiling }
        return min(max(requested, 1), ceiling)
    }
}
