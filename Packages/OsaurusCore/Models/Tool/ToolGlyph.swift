//
//  ToolGlyph.swift
//  osaurus
//
//  Leading SF Symbol for a tool in a list, read from the action the tool
//  performs: `calendar_create_event` → plus, `notes_delete` → trash. The
//  name is checked first; descriptions conventionally open with the same
//  imperative verb ("List or search calendar events…"), so the first word
//  of the description covers names that are only nouns (`calendar_events`).
//

import Foundation

enum ToolGlyph {
    /// Used when neither the name nor the description names a known action.
    static let fallback = "function"

    static func symbol(forToolName name: String, description: String = "") -> String {
        for word in words(in: name) {
            if let symbol = verbSymbols[word] { return symbol }
        }
        if let lead = words(in: description).first, let symbol = verbSymbols[lead] {
            return symbol
        }
        return fallback
    }

    /// Lowercased words of an identifier or sentence: splits on anything
    /// that is not a letter or digit, and on lower→upper camelCase steps.
    static func words(in text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousWasLower = false
        for character in text {
            guard character.isLetter || character.isNumber else {
                if !current.isEmpty { words.append(current) }
                current = ""
                previousWasLower = false
                continue
            }
            if character.isUppercase, previousWasLower, !current.isEmpty {
                words.append(current)
                current = ""
            }
            current.append(contentsOf: character.lowercased())
            previousWasLower = character.isLowercase
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private static let verbSymbols: [String: String] = {
        let groups: [(symbol: String, verbs: [String])] = [
            ("plus", ["create", "creates", "add", "adds", "new", "insert", "inserts", "append", "appends", "make"]),
            ("trash", ["delete", "deletes", "remove", "removes", "drop", "clear", "purge", "erase"]),
            ("pencil", ["update", "updates", "edit", "edits", "modify", "modifies", "set", "sets", "rename", "patch", "write", "writes", "change", "changes"]),
            ("list.bullet", ["list", "lists", "enumerate"]),
            ("magnifyingglass", ["search", "searches", "find", "finds", "query", "queries", "lookup", "look"]),
            ("eye", ["get", "gets", "read", "reads", "view", "views", "inspect", "inspects", "describe", "describes", "return", "returns", "show", "shows", "fetch", "fetches", "retrieve", "retrieves"]),
            ("arrow.up.forward.app", ["open", "opens", "launch", "launches", "reveal", "reveals"]),
            ("paperplane", ["send", "sends", "post", "posts", "publish", "publishes", "reply", "replies", "notify", "notifies"]),
            ("play", ["run", "runs", "execute", "executes", "exec", "start", "starts", "invoke", "invokes", "call", "calls", "trigger", "triggers"]),
            ("stop.circle", ["stop", "stops", "cancel", "cancels", "kill", "abort", "pause"]),
            ("arrow.down.circle", ["download", "downloads", "import", "imports", "load", "loads", "pull", "pulls"]),
            ("square.and.arrow.up", ["upload", "uploads", "export", "exports", "share", "shares", "push", "pushes"]),
            ("square.and.arrow.down", ["save", "saves", "store", "stores"]),
            ("doc.on.doc", ["copy", "copies", "duplicate", "duplicates", "clone"]),
            ("arrow.right", ["move", "moves"]),
            ("calendar.badge.clock", ["schedule", "schedules", "reschedule"]),
            ("bell", ["remind", "reminds", "alert", "alerts"]),
            ("checkmark.circle", ["complete", "completes", "approve", "approves", "mark", "marks", "confirm", "confirms", "check", "checks", "validate", "validates", "verify", "verifies"]),
            ("globe", ["browse", "browses", "navigate", "navigates", "visit", "visits", "crawl", "scrape"]),
            ("cursorarrow.click", ["click", "clicks", "tap", "taps", "press", "presses"]),
            ("camera.viewfinder", ["screenshot", "capture", "captures", "snap"]),
            ("speaker.wave.2", ["speak", "speaks", "say", "says"]),
            ("waveform", ["transcribe", "transcribes", "listen", "listens", "record", "records"]),
            ("sparkles", ["generate", "generates", "draft", "drafts", "compose", "composes"]),
            ("text.alignleft", ["summarize", "summarizes", "extract", "extracts", "parse", "parses"]),
            ("character.bubble", ["translate", "translates"]),
            ("plus.forwardslash.minus", ["calculate", "calculates", "compute", "computes", "convert", "converts"]),
            ("arrow.clockwise", ["sync", "syncs", "refresh", "refreshes", "reload", "reloads"]),
            ("questionmark.bubble", ["ask", "asks", "clarify", "clarifies"]),
        ]
        var map: [String: String] = [:]
        for group in groups {
            for verb in group.verbs where map[verb] == nil { map[verb] = group.symbol }
        }
        return map
    }()
}
