//
//  WidgetPointer.swift
//  osaurus
//
//  JSON Pointers (RFC 6901) over `JSONValue`, the path form widget
//  bindings use: "/output/needs_reply/0/from". Inside a repeated
//  component a path without the leading "/" reads the current item.
//

import Foundation

public enum WidgetPointer {
    /// The pointer's reference tokens, unescaped. "" is the whole value;
    /// a relative path ("from", "event/title") has no leading "/".
    public static func tokens(_ pointer: String) -> [String] {
        let body = pointer.hasPrefix("/") ? String(pointer.dropFirst()) : pointer
        guard !body.isEmpty else { return [] }
        return body.split(separator: "/", omittingEmptySubsequences: false).map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    public static func isAbsolute(_ pointer: String) -> Bool { pointer.hasPrefix("/") }

    /// The first token of an absolute pointer: `output`, `run`, `inputs`,
    /// `history`, or `form`.
    public static func root(_ pointer: String) -> String? {
        guard isAbsolute(pointer) else { return nil }
        return tokens(pointer).first
    }
}

extension JSONValue {
    /// The value `pointer` addresses, or nil when a token does not exist.
    public func value(atPointer pointer: String) -> JSONValue? {
        value(atTokens: WidgetPointer.tokens(pointer))
    }

    public func value(atTokens tokens: [String]) -> JSONValue? {
        var current = self
        for token in tokens {
            switch current {
            case .object(let dict):
                guard let next = dict[token] else { return nil }
                current = next
            case .array(let list):
                guard let index = Int(token), list.indices.contains(index) else { return nil }
                current = list[index]
            default:
                return nil
            }
        }
        return current
    }
}
