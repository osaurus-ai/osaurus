//
//  SyncHostPaths.swift
//  osaurus
//
//  Keeps the Mac's file paths out of synced chats. Shared artifacts,
//  screenshots and generated images live in Mac files other devices can't
//  open, and their paths name the Mac's user and folders. Synced turns name
//  those files by context id and filename; the paths stay on this Mac, in its
//  local session state (`SyncLocalSessionState.hostPaths`).
//

import Foundation
import os

enum SyncHostPaths {
    /// Share marker metadata keys that hold a Mac path: the copy in the
    /// artifacts folder, and the file it was copied from.
    static let markerPathKeys = ["host_path", "path"]

    private static let markerStart = "---SHARED_ARTIFACT_START---"

    // MARK: - Data folder

    /// The Osaurus data folder as text may spell it: as configured, with
    /// symlinks resolved, percent-encoded and abbreviated with `~`. Longest
    /// first, so a shorter spelling never cuts a longer one short.
    static func dataFolderSpellings() -> [String] {
        let root = OsaurusPaths.root()
        if let cached = spellingsCache.withLock({ $0 }), cached.root == root.path { return cached.spellings }
        let computed = spellings(of: root)
        spellingsCache.withLock { $0 = (root.path, computed) }
        return computed
    }

    private static let spellingsCache = OSAllocatedUnfairLock<(root: String, spellings: [String])?>(initialState: nil)

    private static func spellings(of root: URL) -> [String] {
        var spellings: Set<String> = []
        for path in [root.standardizedFileURL.path, root.resolvingSymlinksInPath().path] where path.count > 1 {
            spellings.insert(path)
            if let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
                spellings.insert(encoded)
            }
            spellings.insert((path as NSString).abbreviatingWithTildeInPath)
        }
        return spellings.sorted { $0.count > $1.count }
    }

    /// `text` with every path inside the Osaurus data folder written from the
    /// folder down: `/Users/me/.osaurus/generated-images/x.png` becomes
    /// `/generated-images/x.png`, in file URLs and JSON strings too.
    static func relativeToDataFolder(_ text: String) -> String {
        var result = text
        for spelling in dataFolderSpellings() {
            for separator in ["/", "\\/"] {
                let prefix = spelling.replacingOccurrences(of: "/", with: separator) + separator
                if result.contains(prefix) {
                    result = result.replacingOccurrences(of: prefix, with: separator)
                }
            }
        }
        return result
    }

    // MARK: - Turns

    /// A reply's text as other devices get it. Paths into the data folder
    /// are the app's, never the user's words, so they go relative.
    static func replyText(_ text: String) -> String {
        relativeToDataFolder(text)
    }

    /// A tool result as other devices get it: share markers without their
    /// Mac paths, and data folder paths relative.
    static func toolResult(_ result: String) -> String {
        relativeToDataFolder(withoutMarkerPaths(result))
    }

    /// `content` of a turn in `role` as other devices get it. The user's own
    /// text is never changed.
    static func syncedContent(_ content: String, role: MessageRole) -> String {
        switch role {
        case .assistant: return replyText(content)
        case .tool: return toolResult(content)
        case .user, .system: return content
        }
    }

    /// The reply text a stream may carry so far: `replyText`, holding back
    /// an ending that could still grow into a data folder path.
    static func streamableReply(_ text: String) -> String {
        let synced = replyText(text)
        var held = 0
        for spelling in dataFolderSpellings() {
            let full = spelling + "/"
            for length in stride(from: min(full.count - 1, synced.count), to: held, by: -1)
            where synced.hasSuffix(String(full.prefix(length))) {
                held = length
                break
            }
        }
        return String(synced.dropLast(held))
    }

    // MARK: - Share markers

    /// `result` with `markerPathKeys` removed from every share marker in it,
    /// whether the markers are the plain text or inside a JSON envelope.
    /// Returned unchanged when there is nothing to remove.
    static func withoutMarkerPaths(_ result: String) -> String {
        guard result.contains(markerStart) else { return result }
        if result.first == "{" || result.first == "[",
            let data = result.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data)
        {
            var changed = false
            let stripped = withoutMarkerPaths(inJSON: object, changed: &changed)
            guard changed else { return result }
            if let envelope = stripped as? [String: Any], let encoded = ToolEnvelope.encode(envelope: envelope) {
                return encoded
            }
            guard
                let encoded = try? JSONSerialization.data(
                    withJSONObject: JSONCanonicalization.shortestFractions(stripped),
                    options: .osaurusCanonical
                )
            else { return result }
            return String(decoding: encoded, as: UTF8.self)
        }
        return withoutMarkerPaths(inText: result)
    }

    private static func withoutMarkerPaths(inJSON value: Any, changed: inout Bool) -> Any {
        if let text = value as? String {
            let stripped = withoutMarkerPaths(inText: text)
            if stripped != text { changed = true }
            return stripped
        }
        if let object = value as? [String: Any] {
            return object.mapValues { withoutMarkerPaths(inJSON: $0, changed: &changed) }
        }
        if let array = value as? [Any] {
            return array.map { withoutMarkerPaths(inJSON: $0, changed: &changed) }
        }
        return value
    }

    /// Plain marker text: each marker's first line is its JSON metadata.
    private static func withoutMarkerPaths(inText text: String) -> String {
        var output = ""
        var rest = Substring(text)
        var changed = false
        while let start = rest.range(of: SharedArtifact.startMarker),
            let end = rest.range(of: SharedArtifact.endMarker, range: start.upperBound ..< rest.endIndex)
        {
            output += rest[..<start.upperBound]
            let inner = rest[start.upperBound ..< end.lowerBound]
            let lineEnd = inner.firstIndex(of: "\n") ?? inner.endIndex
            if var metadata = (try? JSONSerialization.jsonObject(with: Data(inner[..<lineEnd].utf8))) as? [String: Any],
                markerPathKeys.contains(where: { metadata[$0] != nil })
            {
                for key in markerPathKeys { metadata.removeValue(forKey: key) }
                if let line = try? JSONSerialization.data(withJSONObject: metadata, options: .osaurusCanonical) {
                    output += String(decoding: line, as: UTF8.self)
                    output += inner[lineEnd...]
                    changed = true
                } else {
                    output += inner
                }
            } else {
                output += inner
            }
            output += rest[end]
            rest = rest[end.upperBound...]
        }
        return changed ? output + rest : text
    }
}
