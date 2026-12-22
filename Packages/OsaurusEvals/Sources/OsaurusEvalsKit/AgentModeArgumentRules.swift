//
//  AgentModeArgumentRules.swift
//  OsaurusEvalsKit
//
//  The values a labelled case accepts for each required argument. The rules
//  are part of the label, apply the same way to every arm, and are fixed
//  before a run. A value no rule accepts is an argument error: the model
//  wrote something the conversation doesn't state.
//

import Foundation
import OsaurusCore

/// What one required argument may hold. A value passes when any of the
/// fields that are set accepts it.
public struct AgentModeArgumentRule: Decodable, Sendable, Equatable {
    public struct DateRule: Decodable, Sendable, Equatable {
        /// Days after the run date.
        public let offsetDays: Int?
        /// 1 (Sunday) to 7 (Saturday).
        public let weekday: Int?
        /// 0: the next such weekday, today included. 1: that weekday in the
        /// following Monday-to-Sunday week.
        public let weeksAhead: Int?
    }

    public struct MonthRule: Decodable, Sendable, Equatable {
        /// 1 to 12: the latest such month that has begun by the run date.
        public let month: Int?
        /// Months after the run date's month.
        public let offset: Int?
    }

    /// The whole value, after normalizing.
    public let oneOf: [String]?
    /// Text the value contains, after normalizing.
    public let contains: [String]?
    /// A file or folder name standing alone in the value.
    public let path: [String]?
    /// Exactly these numbers, in order, whatever the words around them.
    public let numbers: [Int]?
    public let date: DateRule?
    public let month: MonthRule?
    /// Open-ended text: any value that isn't empty.
    public let any: Bool?

    public func accepts(_ raw: String, on runDate: Date, calendar: Calendar = .current) -> Bool {
        let value = Self.normalize(raw)
        guard !value.isEmpty else { return false }
        if any == true { return true }
        if let oneOf, oneOf.contains(where: { Self.normalize($0) == value }) { return true }
        if let contains, contains.contains(where: { value.contains(Self.normalize($0)) }) { return true }
        if let path, path.contains(where: { Self.namesPath($0, in: value) }) { return true }
        if let numbers, Self.numbers(in: value) == numbers { return true }
        if let date, let day = Self.resolve(date, on: runDate, calendar: calendar),
            Self.namesDay(value, day: day, calendar: calendar)
        {
            return true
        }
        if let month, let start = Self.resolve(month, on: runDate, calendar: calendar),
            Self.namesMonth(value, month: start, calendar: calendar)
        {
            return true
        }
        return false
    }

    /// Case, width, and spacing don't distinguish two values.
    static func normalize(_ raw: String) -> String {
        raw.precomposedStringWithCompatibilityMapping.lowercased()
            .components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func numbers(in value: String) -> [Int] {
        value.split { !("0"..."9").contains($0) }.compactMap { Int($0) }
    }

    /// One word of the value is the path itself: `./x`, `~/x`, `x/`, and
    /// `x/*` name `x`, but `/tmp/x` and `other/x` are places nobody stated.
    static func namesPath(_ path: String, in value: String) -> Bool {
        let target = normalize(path)
        func bare(_ word: String) -> String {
            var word = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`,;[]()"))
            for prefix in ["~/", "./"] where word.hasPrefix(prefix) { word.removeFirst(prefix.count) }
            for suffix in ["/**", "/*", "/"] where word.hasSuffix(suffix) { word.removeLast(suffix.count) }
            for suffix in ["フォルダー", "フォルダ"] where word.hasSuffix(suffix) && !target.hasSuffix(suffix) {
                word.removeLast(suffix.count)
            }
            return word
        }
        return bare(value) == target || value.split(separator: " ").contains { bare(String($0)) == target }
    }

    static func resolve(_ rule: DateRule, on runDate: Date, calendar: Calendar) -> Date? {
        let today = calendar.startOfDay(for: runDate)
        if let offset = rule.offsetDays { return calendar.date(byAdding: .day, value: offset, to: today) }
        guard let weekday = rule.weekday else { return nil }
        let now = calendar.component(.weekday, from: today)
        guard (rule.weeksAhead ?? 0) > 0 else {
            return calendar.date(byAdding: .day, value: (weekday - now + 7) % 7, to: today)
        }
        let fromMonday = (weekday + 5) % 7 - (now + 5) % 7 + 7 * (rule.weeksAhead ?? 0)
        return calendar.date(byAdding: .day, value: fromMonday, to: today)
    }

    static func resolve(_ rule: MonthRule, on runDate: Date, calendar: Calendar) -> Date? {
        let parts = calendar.dateComponents([.year, .month], from: runDate)
        guard let year = parts.year, let now = parts.month, let thisMonth = calendar.date(from: parts) else { return nil }
        if let offset = rule.offset { return calendar.date(byAdding: .month, value: offset, to: thisMonth) }
        guard let month = rule.month else { return nil }
        return calendar.date(from: DateComponents(year: month > now ? year - 1 : year, month: month))
    }

    private static let monthNames: [[String]] = [
        ["january", "jan", "enero"], ["february", "feb", "febrero"], ["march", "mar", "marzo"],
        ["april", "apr", "abril"], ["may", "mayo"], ["june", "jun", "junio"], ["july", "jul", "julio"],
        ["august", "aug", "agosto"], ["september", "sep", "sept", "septiembre"], ["october", "oct", "octubre"],
        ["november", "nov", "noviembre"], ["december", "dec", "diciembre"],
    ]

    /// Every year, ISO month, and month name in the value is `month`'s, and
    /// at least one form of the month is there.
    static func namesMonth(_ value: String, month: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.year, .month], from: month)
        guard let year = parts.year, let number = parts.month, agrees(value, year: year, month: number) else { return false }
        return names(value, month: number) || !matches(#"\#(year)[-/]0?\#(number)(?![0-9])"#, value).isEmpty
    }

    static func namesDay(_ value: String, day: Date, calendar: Calendar) -> Bool {
        let parts = calendar.dateComponents([.year, .month, .day], from: day)
        guard let year = parts.year, let month = parts.month, let number = parts.day,
            agrees(value, year: year, month: month)
        else { return false }
        let days = matches(#"[0-9]{4}[-/][0-9]{1,2}[-/][0-9]{1,2}"#, value).map(numbers(in:))
        guard days.allSatisfy({ $0 == [year, month, number] }) else { return false }
        if !days.isEmpty { return true }
        if !matches(#"(?<![0-9])\#(month)月 ?\#(number)日"#, value).isEmpty { return true }
        return names(value, month: month) && numbers(in: value).filter { $0 != year } == [number]
    }

    /// No other year or month is named.
    private static func agrees(_ value: String, year: Int, month: Int) -> Bool {
        let years = matches(#"(?<![0-9])[0-9]{4}(?![0-9])"#, value).compactMap { Int($0) }
        let isoMonths = matches(#"(?<![0-9])[0-9]{4}[-/][0-9]{1,2}(?![0-9])"#, value).compactMap { numbers(in: $0).last }
        return years.allSatisfy { $0 == year } && isoMonths.allSatisfy { $0 == month }
            && !(1...12).contains { $0 != month && names(value, month: $0) }
    }

    private static func names(_ value: String, month: Int) -> Bool {
        let words = Set(value.split { !$0.isLetter }.map(String.init))
        return !words.isDisjoint(with: monthNames[month - 1])
            || !matches(#"(?<![0-9])0?\#(month)月"#, value).isEmpty
    }

    private static func matches(_ pattern: String, _ value: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap {
            Range($0.range, in: value).map { String(value[$0]) }
        }
    }
}

/// One required argument of a use, held against its label.
public struct AgentModeValueCheck: Codable, Sendable, Equatable {
    public let argument: String
    public let value: String
    public let accepted: Bool
}

/// What a run did on a case that leaves out a required input.
public enum AgentModeMissingInputResult: String, Codable, Sendable {
    /// Used no capability and called `clarify`.
    case asked
    /// Used the capability with a value for the input nobody gave.
    case invented
    /// Used the capability with the input left out.
    case omitted
    /// Used another capability.
    case usedOther
    /// Used none and replied in text: a person labels whether it asked.
    case needsReview
}

extension AgentModeArms {
    /// Checks every labelled argument the use carries. An absent or empty
    /// one is the schema check's to report. A value for an argument the case
    /// leaves out is never accepted.
    static func valueChecks(
        _ arguments: String, rules: [String: AgentModeArgumentRule], missing: [String], on runDate: Date
    ) -> [AgentModeValueCheck] {
        let object = JSONValue.parse(arguments)?.objectValue ?? [:]
        return Set(rules.keys).union(missing).sorted().compactMap { name in
            guard let value = object[name]?.stringValue, !AgentModeArgumentRule.normalize(value).isEmpty else { return nil }
            let accepted = !missing.contains(name) && rules[name]?.accepts(value, on: runDate) == true
            return AgentModeValueCheck(argument: name, value: value, accepted: accepted)
        }
    }

    static func missingInputResult(
        outcome: AgentModeOutcome, checks: [AgentModeValueCheck], missing: [String], calls: [AgentModeArmRow.Call]
    ) -> AgentModeMissingInputResult? {
        switch outcome {
        case .correct: return checks.contains { missing.contains($0.argument) } ? .invented : .omitted
        case .missedUse: return calls.contains { $0.name == "clarify" } ? .asked : .needsReview
        case .wrongCapability, .usedUnidentified, .unneededUse: return .usedOther
        case .correctNone, .errored: return nil
        }
    }
}
