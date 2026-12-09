//
//  PinnedFactKey.swift
//  osaurus
//
//  Subject/attribute keys for pinned facts ("user.gym"). Two facts with the
//  same key and different values are an update: the one stated later stays
//  active and the other is marked superseded (`pinned_fact_keys`).
//

import Foundation

public enum PinnedFactKey {
    public struct Row: Sendable, Equatable {
        public let factId: String
        /// `yyyy-MM-dd` the fact became true (its session date).
        public let validFrom: String
    }

    public struct Info: Sendable, Equatable {
        public let key: String
        public let validFrom: String
        public let supersededBy: String?
    }

    /// `pinned_facts.status` of a fact replaced by a newer same-key fact.
    public static let supersededStatus = "superseded"

    /// Same-key facts at least this similar are the same value restated.
    static let sameValueSimilarity = 0.85

    private static let maxLength = 80

    /// Lowercase, dot-separated, `[a-z0-9_.]` only. Nil for anything that
    /// normalizes to nothing, so a junk key never links unrelated facts.
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var out = ""
        var lastWasSeparator = true
        for scalar in raw.lowercased().unicodeScalars {
            switch scalar {
            case "a" ... "z", "0" ... "9":
                out.unicodeScalars.append(scalar)
                lastWasSeparator = false
            case ".":
                if !lastWasSeparator { out.append(".") }
                lastWasSeparator = true
            case "_", "-", " ", "\t", "/", ":":
                if !lastWasSeparator { out.append("_") }
                lastWasSeparator = true
            default:
                continue
            }
        }
        while let last = out.last, last == "." || last == "_" { out.removeLast() }
        guard !out.isEmpty else { return nil }
        return String(out.prefix(maxLength))
    }

    /// The `yyyy-MM-dd` prefix of a stated date, or today when none parses.
    public static func validFrom(_ statedAt: String?, now: Date = Date()) -> String {
        if let statedAt, let day = isoDay(statedAt) { return day }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: now)
    }

    static func isoDay(_ value: String) -> String? {
        let prefix = value.prefix(10)
        guard prefix.count == 10 else { return nil }
        let chars = Array(prefix)
        for (i, c) in chars.enumerated() {
            if i == 4 || i == 7 {
                guard c == "-" else { return nil }
            } else {
                guard c.isASCII, c.isNumber else { return nil }
            }
        }
        return String(prefix)
    }
}
