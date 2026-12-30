//
//  CommandPaletteModel.swift
//  osaurus
//
//  What the ⌘K command palette lists, as a pure function of its inputs:
//  open tabs, saved chats, commands and the chats whose messages matched,
//  ranked against the query and grouped into sections. Also the rules for
//  moving the highlight with the arrow keys.
//

import Foundation

enum CommandPaletteModel {

    /// One chat the palette can switch to: an open tab, a saved chat, or
    /// a saved chat that is open in a tab.
    struct Chat: Equatable, Identifiable, Sendable {
        /// The saved chat's id, or the tab's id for a chat never saved.
        let id: UUID
        let title: String
        let agentName: String
        let updatedAt: Date
        var isPinned = false
        /// When the tab holding this chat was last on screen; nil when no
        /// tab in this window holds it.
        var tabActivatedAt: Date? = nil
        /// The chat on screen behind the palette.
        var isCurrent = false
        /// The title is the agent's name, so the row doesn't repeat it.
        var isNamedAfterAgent = false

        var isOpen: Bool { tabActivatedAt != nil }
    }

    /// Something the palette runs instead of opening a chat.
    struct Command: Equatable, Identifiable, Sendable {
        let id: String
        let title: String
        /// Other words that find the command, ranked below its title.
        var keywords: [String] = []
        /// Listed before anything is typed.
        var isSuggested = false
    }

    enum Item: Equatable, Identifiable, Sendable {
        case chat(Chat)
        case command(Command)
        /// Hands the query to the All chats page.
        case searchAllChats(String)

        var id: String {
            switch self {
            case .chat(let chat): "chat:\(chat.id.uuidString)"
            case .command(let command): "command:\(command.id)"
            case .searchAllChats: "searchAllChats"
            }
        }
    }

    enum SectionKind: String, Sendable {
        case tabs
        case recent
        case chats
        case commands
        case messages
        case more
    }

    struct Section: Equatable, Identifiable, Sendable {
        let kind: SectionKind
        let items: [Item]
        var id: SectionKind { kind }
    }

    static let tabLimit = 6
    static let recentLimit = 6
    static let chatLimit = 20
    static let commandLimit = 6
    static let messageLimit = 8
    /// Fewer message matches go ahead of commands, so those stay in reach.
    static let messageLimitAheadOfCommands = 4
    /// Shorter queries match too many messages to be worth a scan.
    static let minimumMessageQueryLength = 2
    /// The score of a query whose every word starts a word of the text.
    private static let wordStartScore = 80

    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func searchesMessages(_ query: String) -> Bool {
        normalized(query).count >= minimumMessageQueryLength
    }

    // MARK: Sections

    static func sections(
        chats: [Chat],
        commands: [Command],
        query: String,
        messageMatches: Set<UUID> = []
    ) -> [Section] {
        let query = normalized(query)
        guard !query.isEmpty else { return suggestions(chats: chats, commands: commands) }
        let needle = Needle(query)

        let rankedChats = chats.compactMap { chat -> (chat: Chat, score: Int)? in
            guard let score = score(needle, chat: chat) else { return nil }
            return (chat, score)
        }
        .sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.chat.isOpen != rhs.chat.isOpen { return lhs.chat.isOpen }
            if lhs.chat.isPinned != rhs.chat.isPinned { return lhs.chat.isPinned }
            return newerFirst(lhs.chat, rhs.chat)
        }

        let rankedCommands = commands.enumerated().compactMap {
            index,
            command -> (command: Command, score: Int, index: Int)? in
            guard let score = score(needle, command: command) else { return nil }
            return (command, score, index)
        }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }

        let chatSection = Section(kind: .chats, items: rankedChats.prefix(chatLimit).map { .chat($0.chat) })
        let commandSection = Section(
            kind: .commands,
            items: rankedCommands.prefix(commandLimit).map { .command($0.command) }
        )

        let listed = Set(rankedChats.map(\.chat.id))
        let messages =
            chats
            .filter { messageMatches.contains($0.id) && !listed.contains($0.id) }
            .sorted(by: newerFirst)
        func messageSection(limit: Int) -> Section {
            Section(kind: .messages, items: messages.prefix(limit).map { .chat($0) })
        }

        // The better match leads, so Return runs "New Tab" when that is
        // what was typed. Chats win a tie. Commands keep the lead over
        // message matches only when the query names one of them.
        var sections: [Section]
        if let command = rankedCommands.first?.score, command > (rankedChats.first?.score ?? Int.min),
            messages.isEmpty || rankedCommands.contains(where: { names(needle, $0.command) })
        {
            sections = [commandSection, chatSection, messageSection(limit: messageLimit)]
        } else {
            // Otherwise every chat found comes ahead of the commands.
            let limit = rankedCommands.isEmpty ? messageLimit : messageLimitAheadOfCommands
            sections = [chatSection, messageSection(limit: limit), commandSection]
        }
        sections.append(Section(kind: .more, items: [.searchAllChats(query)]))
        return sections.filter { !$0.items.isEmpty }
    }

    /// Whether message matches still on their way may take the lead from
    /// a command the query only loosely matches. Return waits for them,
    /// so it doesn't depend on how fast it was pressed.
    static func awaitsMessages(chats: [Chat], commands: [Command], query: String) -> Bool {
        guard searchesMessages(query),
            case .command = sections(chats: chats, commands: commands, query: query).first?.items.first
        else { return false }
        let needle = Needle(normalized(query))
        return !commands.contains { names(needle, $0) }
    }

    /// Before typing: the other open tabs, most recent first, so ⌘K then
    /// Return goes back to the previous chat; then recent chats and the
    /// suggested commands.
    private static func suggestions(chats: [Chat], commands: [Command]) -> [Section] {
        let others = chats.filter { !$0.isCurrent }
        let tabs =
            others
            .filter(\.isOpen)
            .sorted { lhs, rhs in
                let left = lhs.tabActivatedAt ?? .distantPast
                let right = rhs.tabActivatedAt ?? .distantPast
                return left != right ? left > right : newerFirst(lhs, rhs)
            }
            .prefix(tabLimit)
        let recent = others.filter { !$0.isOpen }.sorted(by: newerFirst).prefix(recentLimit)
        let suggested = commands.filter(\.isSuggested)
        return [
            Section(kind: .tabs, items: tabs.map { .chat($0) }),
            Section(kind: .recent, items: recent.map { .chat($0) }),
            Section(kind: .commands, items: suggested.map { .command($0) }),
        ].filter { !$0.items.isEmpty }
    }

    private static func newerFirst(_ lhs: Chat, _ rhs: Chat) -> Bool {
        lhs.updatedAt != rhs.updatedAt ? lhs.updatedAt > rhs.updatedAt : lhs.id.uuidString < rhs.id.uuidString
    }

    // MARK: Matching

    private struct Needle {
        let text: String
        let words: [String]

        init(_ query: String) {
            text = CommandPaletteModel.fold(query)
            words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        }
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
    }

    private static func words(in text: String) -> [Substring] {
        text.split { !$0.isLetter && !$0.isNumber }
    }

    private static func score(_ needle: Needle, chat: Chat) -> Int? {
        let title = fold(chat.title)
        if let score = score(needle, folded: title) { return score }
        let agent = fold(chat.agentName)
        if let score = score(needle, folded: agent, allowsAbbreviations: false) { return 30 + score / 10 }
        // "budget coder": each word in the title or the agent's name.
        guard needle.words.count > 1 else { return nil }
        let both = title + " " + agent
        return needle.words.allSatisfy { both.contains($0) } ? 45 : nil
    }

    private static func score(_ needle: Needle, command: Command) -> Int? {
        if let score = score(needle, folded: fold(command.title)) { return score }
        let keyword = command.keywords
            .compactMap { score(needle, folded: fold($0), allowsAbbreviations: false) }
            .max()
        return keyword.map { 30 + $0 / 10 }
    }

    /// Whether the query names `command`: each of its words starts a word
    /// of the title, or it spells out one of the keywords.
    private static func names(_ needle: Needle, _ command: Command) -> Bool {
        if let score = score(needle, folded: fold(command.title)), score >= wordStartScore { return true }
        return command.keywords.contains { fold($0) == needle.text }
    }

    /// How well `query` matches `text`, higher is better; nil for no match.
    static func score(_ query: String, in text: String) -> Int? {
        let query = normalized(query)
        guard !query.isEmpty else { return nil }
        return score(Needle(query), folded: fold(text))
    }

    private static func score(_ needle: Needle, folded text: String, allowsAbbreviations: Bool = true) -> Int? {
        guard !text.isEmpty, !needle.words.isEmpty else { return nil }
        if text == needle.text { return 100 }
        if text.hasPrefix(needle.text) { return 90 }
        let textWords = words(in: text)
        let startsWord = { (word: String) in textWords.contains { $0.hasPrefix(word) } }
        if needle.words.allSatisfy(startsWord) { return wordStartScore }
        if text.contains(needle.text) { return 70 }
        if needle.words.allSatisfy({ text.contains($0) }) { return 60 }
        guard allowsAbbreviations, needle.words.count == 1, needle.text.count >= 2 else { return nil }
        let initials = String(textWords.compactMap(\.first))
        if initials.hasPrefix(needle.text) { return 50 }
        return isAbbreviation(needle.text, of: textWords) ? 40 : nil
    }

    /// "bdgt" for "budget": the letters in order, starting a word and
    /// staying close together, so a long title doesn't match everything.
    private static func isAbbreviation(_ needle: String, of textWords: [Substring]) -> Bool {
        let letters = Array(needle)
        guard letters.count >= 3, let first = letters.first else { return false }
        let characters = Array(textWords.joined(separator: " "))
        for start in characters.indices where characters[start] == first {
            guard start == 0 || characters[start - 1] == " " else { continue }
            let end = min(characters.count, start + letters.count * 3)
            var matched = 0
            for index in start ..< end where characters[index] == letters[matched] {
                matched += 1
                if matched == letters.count { return true }
            }
        }
        return false
    }

    // MARK: Highlight

    static func items(in sections: [Section]) -> [Item] {
        sections.flatMap(\.items)
    }

    /// The highlighted row: the one picked while it is still listed, else
    /// the first.
    static func highlighted(_ id: String?, in items: [Item]) -> String? {
        if let id, items.contains(where: { $0.id == id }) { return id }
        return items.first?.id
    }

    /// ↑ / ↓. Stops at both ends, like the sidebar's arrow keys.
    static func moved(_ id: String?, by offset: Int, in items: [Item]) -> String? {
        guard !items.isEmpty else { return nil }
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return offset < 0 ? items.last?.id : items.first?.id
        }
        return items[min(max(index + offset, 0), items.count - 1)].id
    }
}

/// What a key does while the command palette is open.
enum CommandPaletteKey: Equatable, Sendable {
    case move(Int)
    case open
    case dismiss
    /// Swallowed, so it can't reach the window behind the palette.
    case ignore

    static let pageStep = 8

    /// Nil leaves the key to the search field. `isComposing` hands every
    /// key to the input method.
    static func action(
        keyCode: UInt16,
        command: Bool = false,
        control: Bool = false,
        option: Bool = false,
        shift: Bool = false,
        isRepeat: Bool = false,
        isComposing: Bool = false
    ) -> CommandPaletteKey? {
        guard !isComposing else { return nil }
        let plain = !command && !control && !option && !shift
        switch keyCode {
        case 36, 76:  // Return, keypad Enter
            // ⌘↩ and ⇧↩ would otherwise reach a button behind the palette.
            return plain && !isRepeat ? .open : .ignore
        case 53:  // Escape
            guard plain else { return nil }
            return isRepeat ? .ignore : .dismiss
        case 125 where plain: return .move(1)
        case 126 where plain: return .move(-1)
        case 121 where plain: return .move(pageStep)
        case 116 where plain: return .move(-pageStep)
        case 48 where !command && !control && !option:
            // Tab stays in the palette instead of moving focus behind it.
            return .move(shift ? -1 : 1)
        case 45 where control && !command && !option && !shift: return .move(1)  // ⌃N
        case 35 where control && !command && !option && !shift: return .move(-1)  // ⌃P
        default: return nil
        }
    }
}

/// Geometry and ordering rules of the chat tab strip.
enum ChatTabStripLayout {
    /// Widest a tab grows; a few tabs sit at the leading edge instead of
    /// stretching across the window.
    static let maxTabWidth: Double = 240
    /// Tabs narrower than this fold into the overflow menu, so the ones
    /// shown keep a readable title.
    static let overflowTabWidth: Double = 112
    /// Floor for the one tab a very narrow strip still shows.
    static let minTabWidth: Double = 56

    /// How many of `count` tabs fit in `budget`.
    static func capacity(count: Int, budget: Double, gap: Double, overflowReserve: Double) -> Int {
        guard count > 0 else { return 0 }
        let needed = Double(count) * overflowTabWidth + Double(count - 1) * gap
        if needed <= budget { return count }
        let room = budget - overflowReserve + gap
        guard room > 0 else { return 1 }
        return min(count, max(1, Int(room / (overflowTabWidth + gap))))
    }

    static func tabWidth(count: Int, budget: Double, gap: Double) -> Double {
        let count = Double(max(count, 1))
        let shared = (budget - (count - 1) * gap) / count
        return min(maxTabWidth, max(minTabWidth, shared))
    }

    /// The slot `offset` away from `index`, wrapping at both ends.
    static func adjacentIndex(from index: Int, offset: Int, count: Int) -> Int? {
        guard count > 1, (0 ..< count).contains(index) else { return nil }
        return ((index + offset) % count + count) % count
    }

    /// The slot that takes over when the tab at `index` closes: the one
    /// after it, else the one before.
    static func neighborIndex(closing index: Int, count: Int) -> Int? {
        guard count > 1, (0 ..< count).contains(index) else { return nil }
        return index + 1 < count ? index + 1 : index - 1
    }
}
