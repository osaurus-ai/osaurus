//
//  MailService.swift
//  osaurus
//
//  Apple Mail access over AppleScript. Fixes carried over from the plugin
//  port: dates come back in local time WITH the local offset (the plugin
//  emitted a local wall-clock string suffixed "Z"), `mailbox_path` values
//  round-trip between `mail_mailboxes`, `mail_list`, `mail_read` and
//  `mail_move`, date filters use component-built dates (locale-safe), and a
//  small LRU maps RFC Message-IDs to Mail's internal ids so follow-up calls
//  do not rescan the mailbox.
//
//  Mailbox paths are `Account/Mailbox[/Sub…]`; "On My Mac" mailboxes use the
//  pseudo-account `Local`. The special single-segment values `INBOX`,
//  `Drafts`, `Sent`, `Trash`, `Junk` address the unified mailboxes, and
//  `Account/INBOX` is accepted too. A `/` inside a mailbox name is escaped
//  as `\/` in every path this service emits or accepts.
//
//  Scripting notes that shaped this file:
//    - `message id <int>` is NOT a by-id specifier in Mail: `message id` is
//      the RFC Message-ID *property*, so that form does not compile. The
//      internal id is addressed with the raw `«class mssg» id <int>` form.
//      Internal ids are unique across Mail, so the form finds the message
//      whatever mailbox it names; callers verify the RFC id.
//    - `header`, `sender`, `subject`, `content`, `id`, `name` are Mail
//      terminology and cannot be used as script variables.
//    - Mail has no per-index accessor: every message reached by index
//      (`message 1`, `messages 1 thru n`, each match of a `whose`) reloads
//      the whole mailbox, about 80 ms per message at 32k messages. A
//      property of every message (`id of messages of mb`) is one load. So
//      listings read a few such columns, filter and sort in Swift, and
//      fetch only the chosen rows by internal id. A `whose` is used only
//      where it matches one message, with a cheap date test first: Mail
//      evaluates `and` left to right, so the Message-ID header (slow to
//      read) is checked only for messages that pass the date test.
//

import AppKit
import Foundation

struct MailboxInfo: Codable, Sendable, Equatable {
    let path: String
    let name: String
    let account: String
    let unreadCount: Int
}

struct MailMessageSummary: Codable, Sendable, Equatable {
    /// RFC Message-ID (globally unique). Pass back as `id`.
    let id: String
    let subject: String
    let sender: String
    let dateReceived: String?
    let dateSent: String?
    let isRead: Bool
    let isFlagged: Bool
    let mailboxPath: String
}

struct MailAttachmentInfo: Codable, Sendable, Equatable {
    let name: String
    let sizeBytes: Int?
    let mimeType: String?
}

struct MailMessageContent: Codable, Sendable, Equatable {
    let id: String
    let subject: String
    let sender: String
    let to: [String]
    let cc: [String]
    let replyTo: String?
    let dateReceived: String?
    let dateSent: String?
    let isRead: Bool
    let isFlagged: Bool
    let isJunk: Bool
    let mailboxPath: String
    let content: String
    let attachments: [MailAttachmentInfo]
}

struct MailQuery: Sendable, Equatable {
    var mailboxPath: String?
    var unreadOnly: Bool = false
    var since: Date?
    /// Received at or before; pages back through more mail than `limit`.
    var until: Date?
    var limit: Int = 25
}

struct MailSearchQuery: Sendable, Equatable {
    enum Field: String, Sendable { case any, subject, sender }
    var text: String
    var field: Field = .any
    var mailboxPath: String?
    var limit: Int = 25
}

/// The result of `list` / `search` / `thread`.
struct MailListing: Sendable, Equatable {
    var messages: [MailMessageSummary]
    /// Messages the filter was checked against (the whole mailbox); nil
    /// when the service cannot tell.
    var scanned: Int?
    /// Messages that matched before `limit`; nil when the service cannot tell.
    var matched: Int?

    init(_ messages: [MailMessageSummary] = [], scanned: Int? = nil, matched: Int? = nil) {
        self.messages = messages
        self.scanned = scanned
        self.matched = matched
    }

    /// The shared tool payload fields. `truncated` is exact when `matched`
    /// is known and otherwise means the result filled `limit`.
    func payload(limit: Int) -> [String: Any] {
        var fields: [String: Any] = [
            "messages": messages, "count": messages.count,
            "truncated": matched.map { $0 > messages.count } ?? (messages.count >= limit),
        ]
        if let scanned { fields["scanned"] = scanned }
        if let matched { fields["matched"] = matched }
        return fields
    }
}

struct MailDraft: Sendable, Equatable {
    var to: [String]
    var cc: [String] = []
    var bcc: [String] = []
    var subject: String
    var body: String
    var send: Bool = false
}

struct MailStatusPatch: Sendable, Equatable {
    var read: Bool?
    var flagged: Bool?
    var junk: Bool?
}

protocol MailServicing: Sendable {
    func mailboxes() async throws -> [MailboxInfo]
    func list(_ query: MailQuery) async throws -> MailListing
    func search(_ query: MailSearchQuery) async throws -> MailListing
    func read(id: String, mailboxPath: String?) async throws -> MailMessageContent
    /// Returns the outgoing message's subject + recipients; `sent` tells
    /// whether it went out or sits in a compose window / Drafts.
    func compose(_ draft: MailDraft) async throws -> (sent: Bool, subject: String)
    func reply(id: String, mailboxPath: String?, body: String, replyAll: Bool, send: Bool) async throws -> (
        sent: Bool, subject: String
    )
    func move(id: String, mailboxPath: String?, to destinationPath: String) async throws -> MailMessageSummary
    func setStatus(id: String, mailboxPath: String?, patch: MailStatusPatch) async throws -> MailMessageSummary
    func thread(id: String, mailboxPath: String?, limit: Int) async throws -> MailListing
    /// How many accounts Mail has, or nil when the service cannot tell.
    /// Asked only after an empty listing, to tell "no mail" from "no account".
    func accountCount() async throws -> Int?
}

extension MailServicing {
    func accountCount() async throws -> Int? { nil }
}

enum MailAccountCheck {
    static let noAccountMessage =
        "Mail has no account set up, so there is no mail to read. Add an account in Mail → Settings → Accounts, then ask again."

    /// Throws the no-account error when an empty `rows` result comes from a
    /// Mail with no accounts at all.
    static func throwIfNoAccount<T>(_ rows: [T], service: MailServicing) async throws {
        guard rows.isEmpty, let count = try? await service.accountCount(), count == 0 else { return }
        throw AppleToolError.unavailable(noAccountMessage, retryable: false)
    }
}

// MARK: - Mailbox paths

/// Pure helpers for the `Account/Mailbox[/Sub]` path syntax (testable
/// without Mail).
enum MailboxPath {
    /// Pseudo-account used for "On My Mac" mailboxes.
    static let localAccount = "Local"

    /// Split a path on unescaped `/`, unescaping `\/` inside segments.
    static func segments(_ path: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var escaping = false
        for ch in path {
            if escaping {
                if ch != "/" { current.append("\\") }
                current.append(ch)
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else if ch == "/" {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaping { current.append("\\") }
        parts.append(current)
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Escape `/` in one segment.
    static func escape(_ segment: String) -> String {
        segment.replacingOccurrences(of: "/", with: "\\/")
    }

    /// Join segments back into a path.
    static func join(_ segments: [String]) -> String {
        segments.map(escape).joined(separator: "/")
    }

    /// The unified special mailboxes addressable by a single segment.
    static let unifiedNames: [String: String] = [
        "INBOX": "inbox", "DRAFTS": "drafts mailbox", "SENT": "sent mailbox", "TRASH": "trash mailbox",
        "JUNK": "junk mailbox", "OUTBOX": "outbox",
    ]

    /// AppleScript reference expression for a mailbox path.
    static func reference(_ path: String) throws -> String {
        let parts = segments(path)
        guard !parts.isEmpty else {
            throw AppleToolError.invalidArgs("`mailbox_path` must not be empty.", field: "mailbox_path")
        }
        if parts.count == 1 {
            if let unified = unifiedNames[parts[0].uppercased()] { return unified }
            throw AppleToolError.invalidArgs(
                "`mailbox_path` must be `Account/Mailbox[/Sub]` (or `Local/Mailbox` for On My Mac) or one of INBOX, Drafts, Sent, Trash, Junk. Got `\(path)`.",
                field: "mailbox_path", expected: "Account/Mailbox from mail_mailboxes"
            )
        }
        var ref: String
        let names = Array(parts.dropFirst())
        if parts[0].caseInsensitiveCompare(localAccount) == .orderedSame {
            ref = "mailbox \(AppleScriptBridge.literal(names[0]))"
        } else {
            ref = "mailbox \(AppleScriptBridge.literal(names[0])) of account \(AppleScriptBridge.literal(parts[0]))"
        }
        for name in names.dropFirst() {
            ref = "mailbox \(AppleScriptBridge.literal(name)) of \(ref)"
        }
        return ref
    }

    /// Whether `path` addresses one of the unified special mailboxes.
    static func isUnified(_ path: String) -> Bool {
        let parts = segments(path)
        return parts.count == 1 && unifiedNames[parts[0].uppercased()] != nil
    }
}

// MARK: - Script builders

/// Pure AppleScript fragment builders for the Mail service, split out so
/// tests can assert the exact object specifiers without driving Mail.
enum MailScripts {
    /// A message whose RFC id is not cached is looked for among this many of
    /// the mailbox's newest messages, never the whole mailbox.
    static let resolveScanCap = 2_000

    /// Raised by `resolve` when no message matched; Swift tells this apart
    /// from other -1728s the script body raises.
    static let notFoundMarker = "OSAURUS_MAIL_NOT_FOUND"

    /// Bind `msg` to the message with RFC Message-ID `messageId`.
    ///
    /// The cached internal id is tried first (one by-id lookup, RFC id
    /// verified). Otherwise `scan` looks in `scan.path` for the first
    /// message received on or after `scan.since` whose Message-ID matches;
    /// the date test comes first so only messages newer than `since` have
    /// their headers read.
    static func resolve(
        messageId: String, cached: (path: String, internalId: Int)?, scan: (path: String, since: Date)?
    ) throws -> String {
        let lit = AppleScriptBridge.literal(messageId)
        var lines: [String] = ["set msg to missing value"]
        if let cached {
            let ref = (try? MailboxPath.reference(cached.path)) ?? "inbox"
            lines.append(
                """
                try
                    set msg to «class mssg» id \(cached.internalId) of (\(ref))
                    if (message id of msg) is not \(lit) then set msg to missing value
                on error
                    set msg to missing value
                end try
                """
            )
        }
        if let scan {
            let ref = try MailboxPath.reference(scan.path)
            lines.append(
                """
                if msg is missing value then
                    try
                        set msg to first message of (\(ref)) whose date received is greater than or equal to \(AppleScriptBridge.dateExpression(scan.since)) and message id is \(lit)
                    end try
                end if
                """
            )
        }
        lines.append("if msg is missing value then error \(AppleScriptBridge.literal(notFoundMarker)) number -1728")
        return lines.joined(separator: "\n")
    }

    /// Mail scripts separate fields and records with an ASCII separator
    /// followed by U+2063: subjects in real mailboxes carry stray control
    /// characters (spam salts words with them), and one single-character
    /// separator inside a subject would shift every column after it.
    static let fieldSeparator = "\u{1F}\u{2063}"
    static let recordSeparator = "\u{1E}\u{2063}"
    static let separatorPrelude = """
        set FS to (character id 31) & (character id 8291)
        set RS to (character id 30) & (character id 8291)
        """

    /// `out` split into records on `recordSeparator` (empty records
    /// dropped) and each record into fields on `fieldSeparator`.
    static func records(_ out: String) -> [[String]] {
        items(out, recordSeparator).filter { !$0.isEmpty }.map { items($0, fieldSeparator) }
    }

    /// `text` split on `separator` (an ASCII byte first), byte by byte;
    /// empty text has no items. Not `components(separatedBy:)`: on a
    /// string bridged from the script's reply that search is non-literal
    /// and misses a separator followed by a combining mark.
    static func items(_ text: String, _ separator: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var text = text
        text.makeContiguousUTF8()
        let sep = Array(separator.utf8)
        return text.utf8.withContiguousStorageIfAvailable { bytes -> [String] in
            var result: [String] = []
            var start = 0
            var i = 0
            while let base = bytes.baseAddress, i < bytes.count,
                let hit = memchr(base + i, Int32(sep[0]), bytes.count - i)
            {
                let at = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
                if at + sep.count <= bytes.count, bytes[at..<at + sep.count].elementsEqual(sep) {
                    result.append(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self))
                    start = at + sep.count
                    i = start
                } else {
                    i = at + 1
                }
            }
            result.append(String(decoding: UnsafeBufferPointer(rebasing: bytes[start...]), as: UTF8.self))
            return result
        } ?? text.components(separatedBy: separator)
    }

    /// Optional columns `columns` reads besides id and received date.
    enum Column: String, Sendable, CaseIterable {
        case read, subject, sender
    }

    /// Read the internal id and received date of every message in `ref`,
    /// plus `fields`, one property of every message at a time (one mailbox
    /// load each). A unified mailbox is read as a whole, with an empty path:
    /// its members read one by one (`mailboxes of inbox`) are far slower,
    /// and each fetched row reports its own mailbox. Output: columns
    /// separated by FS, items by RS; the first column is the mailbox path.
    static func columns(ref: String, unified: Bool, fields: [Column]) -> String {
        let names = AppleScriptBridge.listLiteral(fields.map(\.rawValue))
        if unified {
            return "return my encodeColumns(\(ref), \"\", \(names), FS, RS)"
        }
        return """
            set knownPath to ""
            try
                set knownPath to my mailboxPath(\(ref))
            end try
            return my encodeColumns(\(ref), knownPath, \(names), FS, RS)
            """
    }

    /// One message's place in a `columns` read.
    struct ColumnEntry: Sendable, Equatable {
        var path: String
        var internalId: Int
        var received: Date?
        var isRead: Bool?
        var subject: String?
        var sender: String?
    }

    /// Parse `columns` output. A column whose item count disagrees with the
    /// ids (a separator inside a subject, a message that arrived between two
    /// reads) is dropped for that mailbox rather than misaligned.
    static func decodeColumns(_ out: String, fields: [Column], calendar: Calendar = .current) -> [ColumnEntry] {
        let cols = items(out, fieldSeparator)
        guard cols.count >= 3 else { return [] }
        let ids = items(cols[1], recordSeparator)
        let dates = items(cols[2], recordSeparator)
        var extra: [Column: [String]] = [:]
        for (offset, field) in Column.allCases.filter(fields.contains).enumerated() where cols.count > 3 + offset {
            let values = items(cols[3 + offset], recordSeparator)
            if values.count == ids.count { extra[field] = values }
        }
        let datesAligned = dates.count == ids.count
        return ids.enumerated().compactMap { i, rawId in
            guard let internalId = Int(rawId) else { return nil }
            return ColumnEntry(
                path: cols[0], internalId: internalId,
                received: datesAligned ? decodeDay(dates[i], calendar: calendar) : nil,
                isRead: extra[.read].map { AppleScriptBridge.bool($0[i]) },
                subject: extra[.subject]?[i], sender: extra[.sender]?[i])
        }
    }

    /// `yyyymmdd:seconds` (local calendar date, seconds since local
    /// midnight) back to a `Date` in `calendar`'s time zone. Built in the
    /// script from the date's own properties: date arithmetic there would
    /// need a reference date, and `current date` is a scripting-addition
    /// call.
    static func decodeDay(_ text: String, calendar: Calendar = .current) -> Date? {
        let parts = text.split(separator: ":")
        guard parts.count == 2, let ymd = Int(parts[0]), ymd > 0, let seconds = Int(parts[1]) else { return nil }
        var components = DateComponents()
        components.year = ymd / 10_000
        components.month = ymd / 100 % 100
        components.day = ymd % 100
        components.hour = seconds / 3600
        components.minute = seconds / 60 % 60
        components.second = seconds % 60
        guard components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }

    /// The `limit` newest entries passing `matches`, and how many passed.
    static func newest(_ entries: [ColumnEntry], limit: Int, where matches: (ColumnEntry) -> Bool) -> (
        picked: [ColumnEntry], matched: Int
    ) {
        let hits = entries.filter(matches)
        let sorted = hits.sorted { a, b in
            switch (a.received, b.received) {
            case (let x?, let y?): return x != y ? x > y : a.internalId > b.internalId
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.internalId > b.internalId
            }
        }
        return (Array(sorted.prefix(max(limit, 0))), hits.count)
    }

    /// The received date of the `cap`-th newest entry (the oldest one when
    /// there are fewer), or nil when no entry has a date.
    static func recentBound(_ entries: [ColumnEntry], cap: Int = resolveScanCap) -> Date? {
        let dates = entries.compactMap(\.received).sorted(by: >)
        guard !dates.isEmpty else { return nil }
        return dates[min(max(cap, 1), dates.count) - 1]
    }

    /// Encode the given messages, addressed by internal id, as RS-separated
    /// rows. A message that disappeared since the column read is skipped.
    /// Entries without a path (from a unified read) are addressed in
    /// `container` and report their own mailbox.
    static func rows(_ entries: [ColumnEntry], container: String) -> String {
        var lines = ["set rows to {}"]
        for entry in entries {
            let ref = entry.path.isEmpty ? container : ((try? MailboxPath.reference(entry.path)) ?? container)
            lines.append(
                """
                try
                    set end of rows to my encodeMessage(«class mssg» id \(entry.internalId) of (\(ref)), FS, \(AppleScriptBridge.literal(entry.path)))
                end try
                """
            )
        }
        lines.append("return my joinItems(rows, RS)")
        return lines.joined(separator: "\n")
    }

    /// After a move, bind `afterRow` to the re-homed copy in `dest`: same
    /// received date (captured as `movedDate` before the move) and RFC id.
    /// Tried three times while the server files it.
    static func movedLookup(dest: String, messageId: String) -> String {
        """
        set afterRow to ""
        if movedDate is not missing value then
            repeat 3 times
                delay 0.5
                try
                    set moved to first message of (\(dest)) whose date received is movedDate and message id is \(AppleScriptBridge.literal(messageId))
                    set afterRow to my encodeMessage(moved, FS, "")
                    exit repeat
                end try
            end repeat
        end if
        """
    }

    // MARK: Outgoing messages and replies

    /// Raised by `outgoingMessage` when Mail's read-back `content` does not
    /// contain the expected body text, so Swift can surface a clear error
    /// instead of a generic script failure.
    static let bodyUnverifiedMarker = "OSAURUS_MAIL_BODY_UNVERIFIED"

    struct OutgoingMessageSpec: Sendable, Equatable {
        var to: [String]
        var cc: [String] = []
        var bcc: [String] = []
        var subject: String
        var content: String
        /// User-authored text that must be present in Mail's outgoing message
        /// content when read back before sending (or accepting a non-empty draft).
        var expectedBody: String
        var sender: String? = nil
        var send: Bool = false
        /// Noun used in Mail-side error text ("message" or "reply").
        var kind: String = "message"
    }

    struct ReplyOriginal: Sendable, Equatable {
        var subject: String
        var sender: String
        var replyTo: String?
        var to: [String]
        var cc: [String]
        var dateSent: Date?
        var dateReceived: Date?
        var body: String
        var accountFullName: String?
        var accountAddresses: [String]
        var internalId: Int?
    }

    /// Normalize CRLF/CR line endings to LF so Mail's outgoing-message
    /// readback matches what was passed in `make new outgoing message`.
    static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Script that creates an outgoing message with `make new outgoing message
    /// with properties {...}` (setting `content` at creation), adds recipients,
    /// reads back `content` to verify the body text survived, deletes the
    /// outgoing message and errors if verification fails, and optionally sends.
    static func outgoingMessage(_ spec: OutgoingMessageSpec) -> String {
        func recipients(_ kind: String, _ list: [String]) -> String {
            list.map { "make new \(kind) at end of \(kind)s with properties {address:\(AppleScriptBridge.literal($0))}" }
                .joined(separator: "\n")
        }
        let normalizedContent = normalizeNewlines(spec.content)
        let expected = normalizeNewlines(spec.expectedBody).trimmingCharacters(in: .whitespacesAndNewlines)

        var props: [String] = [
            "subject:\(AppleScriptBridge.literal(spec.subject))",
            "content:\(AppleScriptBridge.literal(normalizedContent))",
            "visible:\(spec.send ? "false" : "true")",
        ]
        if let sender = spec.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
            props.append("sender:\(AppleScriptBridge.literal(sender))")
        }

        var recipientLines: [String] = []
        if !spec.to.isEmpty { recipientLines.append(recipients("to recipient", spec.to)) }
        if !spec.cc.isEmpty { recipientLines.append(recipients("cc recipient", spec.cc)) }
        if !spec.bcc.isEmpty { recipientLines.append(recipients("bcc recipient", spec.bcc)) }

        var lines: [String] = [
            "tell application \"Mail\"",
            "    set newMsg to make new outgoing message with properties {\(props.joined(separator: ", "))}",
        ]
        if !recipientLines.isEmpty {
            lines.append("    tell newMsg")
            for block in recipientLines {
                for line in block.split(separator: "\n") {
                    lines.append("        \(line)")
                }
            }
            lines.append("    end tell")
        }

        if spec.send || !expected.isEmpty {
            let checkCondition =
                expected.isEmpty
                ? "actualBody is \"\""
                : "actualBody is \"\" or actualBody does not contain \(AppleScriptBridge.literal(expected))"
            lines.append(
                """
                    set actualBody to ""
                    try
                        set rawContent to content of newMsg
                        if rawContent is not missing value then set actualBody to rawContent as text
                    end try
                    if \(checkCondition) then
                        try
                            delete newMsg
                        on error
                            try
                                close newMsg saving no
                            end try
                        end try
                        error \(AppleScriptBridge.literal(bodyUnverifiedMarker)) number -10000
                    end if
                """
            )
        }

        if spec.send {
            lines.append(
                """
                    set ok to send newMsg
                    if ok is false then error \(AppleScriptBridge.literal("Mail refused to send the \(spec.kind).")) number -10000
                    return "sent"
                """
            )
        } else {
            lines.append("    return \"draft\"")
        }
        lines.append("end tell")
        return lines.joined(separator: "\n")
    }

    /// Script that reads the original message's headers, body, and receiving
    /// account metadata so Swift can construct a reply outgoing message.
    static func replyOriginal(resolve: String) -> String {
        """
        tell application "Mail"
            \(resolve)
            set GS to character id 29
            set subjText to ""
            try
                set v to subject of msg
                if v is not missing value then set subjText to v as text
            end try
            set senderText to ""
            try
                set v to sender of msg
                if v is not missing value then set senderText to v as text
            end try
            set replyToText to ""
            try
                set v to reply to of msg
                if v is not missing value then set replyToText to v as text
            end try
            set dateSentText to ""
            try
                set dateSentText to my isoDate(date sent of msg)
            end try
            set dateRecvText to ""
            try
                set dateRecvText to my isoDate(date received of msg)
            end try
            set toList to {}
            try
                repeat with rcpt in to recipients of msg
                    set end of toList to (address of rcpt)
                end repeat
            end try
            set ccList to {}
            try
                repeat with rcpt in cc recipients of msg
                    set end of ccList to (address of rcpt)
                end repeat
            end try
            set acctFullName to ""
            set acctAddrs to {}
            try
                set acct to account of (mailbox of msg)
                try
                    set v to full name of acct
                    if v is not missing value then set acctFullName to v as text
                end try
                try
                    set acctAddrs to email addresses of acct
                end try
            end try
            set internalIdText to ""
            try
                set v to id of msg
                if v is not missing value then set internalIdText to v as text
            end try
            set bodyText to ""
            try
                set v to content of msg
                if v is not missing value then set bodyText to v as text
            end try
            set toText to my joinItems(toList, GS)
            set ccText to my joinItems(ccList, GS)
            set acctAddrsText to my joinItems(acctAddrs, GS)
            return subjText & FS & senderText & FS & replyToText & FS & dateSentText & FS & dateRecvText & FS & toText & FS & ccText & FS & acctFullName & FS & acctAddrsText & FS & internalIdText & RS & bodyText
        end tell
        """
    }

    static func decodeReplyOriginal(_ out: String) -> ReplyOriginal? {
        var sections = items(out, recordSeparator)
        if sections.count > 2 {
            sections = [sections[0], sections[1...].joined(separator: recordSeparator)]
        }
        guard !sections.isEmpty else { return nil }
        let fields = items(sections[0], fieldSeparator)
        guard fields.count >= 10 else { return nil }
        let splitGS: (String) -> [String] = {
            $0.split(separator: "\u{1D}", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        let replyTo = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
        let acctFull = fields[7].trimmingCharacters(in: .whitespacesAndNewlines)
        return ReplyOriginal(
            subject: fields[0],
            sender: fields[1],
            replyTo: replyTo.isEmpty ? nil : replyTo,
            to: splitGS(fields[5]),
            cc: splitGS(fields[6]),
            dateSent: AppleScriptBridge.date(fields[3]),
            dateReceived: AppleScriptBridge.date(fields[4]),
            body: sections.count > 1 ? sections[1] : "",
            accountFullName: acctFull.isEmpty ? nil : acctFull,
            accountAddresses: splitGS(fields[8]),
            internalId: AppleScriptBridge.int(fields[9])
        )
    }

    static func replySubject(_ original: String) -> String {
        let trimmed = original.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("re:") { return trimmed }
        return trimmed.isEmpty ? "Re:" : "Re: " + trimmed
    }

    static func extractAddresses(_ raw: String) -> [String] {
        EmailMIME.addresses(raw)
            .map { $0.address.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Compute `to` and `cc` recipients for a reply.
    /// - `to`: original's `replyTo` if present, else `sender`.
    /// - `replyAll`: add original's `to` and `cc` recipients minus the sending
    ///   account's own addresses and deduplicated case-insensitively.
    static func replyRecipients(
        sender: String,
        replyTo: String?,
        originalTo: [String],
        originalCc: [String],
        replyAll: Bool,
        accountAddresses: [String]
    ) -> (to: [String], cc: [String]) {
        let own = Set(accountAddresses.flatMap(extractAddresses).map { $0.lowercased() })
        var seen = Set<String>()
        var to: [String] = []
        var cc: [String] = []

        let primaryRaw = replyTo.map(extractAddresses).flatMap { $0.isEmpty ? nil : $0 } ?? extractAddresses(sender)
        for address in primaryRaw {
            let key = address.lowercased()
            if seen.insert(key).inserted {
                to.append(address)
            }
        }

        if replyAll {
            for raw in originalTo {
                for address in extractAddresses(raw) {
                    let key = address.lowercased()
                    if !own.contains(key), seen.insert(key).inserted {
                        to.append(address)
                    }
                }
            }
            for raw in originalCc {
                for address in extractAddresses(raw) {
                    let key = address.lowercased()
                    if !own.contains(key), seen.insert(key).inserted {
                        cc.append(address)
                    }
                }
            }
        }
        return (to, cc)
    }

    /// Pick the `sender` header for the account that received the original:
    /// prefers an address from the account that appeared in the original's
    /// recipients, falling back to the account's primary address.
    static func replySender(
        accountFullName: String?,
        accountAddresses: [String],
        originalTo: [String],
        originalCc: [String]
    ) -> String? {
        let own = accountAddresses.flatMap(extractAddresses)
        guard !own.isEmpty else { return nil }
        let originalRecipients = Set((originalTo + originalCc).flatMap(extractAddresses).map { $0.lowercased() })
        let chosen = own.first(where: { originalRecipients.contains($0.lowercased()) }) ?? own[0]
        if let name = accountFullName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "\(name) <\(chosen)>"
        }
        return chosen
    }

    /// Compose the reply body: user text, blank line, attribution line, and
    /// `>`-quoted original text.
    static func replyContent(
        body: String,
        originalSender: String,
        originalDate: Date?,
        originalBody: String,
        dateFormatter: DateFormatter? = nil
    ) -> String {
        let normalizedBody = normalizeNewlines(body)
        let who = originalSender.trimmingCharacters(in: .whitespacesAndNewlines)
        let formattedDate: String? = originalDate.map { date in
            if let dateFormatter { return dateFormatter.string(from: date) }
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }
        let attribution: String
        switch (formattedDate, who.isEmpty ? nil : who) {
        case (let d?, let w?): attribution = "On \(d), \(w) wrote:"
        case (nil, let w?): attribution = "\(w) wrote:"
        case (let d?, nil): attribution = "On \(d):"
        case (nil, nil): attribution = "Original message:"
        }
        let trimmedOriginal = normalizeNewlines(originalBody).trimmingCharacters(in: .newlines)
        guard !trimmedOriginal.isEmpty else {
            return "\(normalizedBody)\n\n\(attribution)"
        }
        let quoted = trimmedOriginal
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.isEmpty ? ">" : "> \($0)" }
            .joined(separator: "\n")
        return "\(normalizedBody)\n\n\(attribution)\n\(quoted)"
    }

    /// Build the `OutgoingMessageSpec` for replying to `original`.
    static func buildReply(
        original: ReplyOriginal,
        body: String,
        replyAll: Bool,
        send: Bool,
        dateFormatter: DateFormatter? = nil
    ) throws -> OutgoingMessageSpec {
        let normalizedBody = normalizeNewlines(body)
        guard !normalizedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppleToolError.invalidArgs("Reply `body` must not be empty.", field: "body", expected: "non-empty reply text")
        }
        let recipients = replyRecipients(
            sender: original.sender,
            replyTo: original.replyTo,
            originalTo: original.to,
            originalCc: original.cc,
            replyAll: replyAll,
            accountAddresses: original.accountAddresses
        )
        guard !recipients.to.isEmpty else {
            throw AppleToolError.execution("Cannot reply to this message because it has no sender or reply-to address.")
        }
        let subject = replySubject(original.subject)
        let content = replyContent(
            body: normalizedBody,
            originalSender: original.sender,
            originalDate: original.dateSent ?? original.dateReceived,
            originalBody: original.body,
            dateFormatter: dateFormatter
        )
        let sender = replySender(
            accountFullName: original.accountFullName,
            accountAddresses: original.accountAddresses,
            originalTo: original.to,
            originalCc: original.cc
        )
        return OutgoingMessageSpec(
            to: recipients.to,
            cc: recipients.cc,
            bcc: [],
            subject: subject,
            content: content,
            expectedBody: normalizedBody,
            sender: sender,
            send: send,
            kind: "reply"
        )
    }
}

// MARK: - Service

final class AppleScriptMailService: MailServicing, @unchecked Sendable {
    static let bundleIdentifier = "com.apple.mail"
    static let appName = "Mail"

    /// Script budgets. Measured on a 32k-message mailbox (43k unified): a
    /// column read takes 3-7 s, a row about 0.15 s, a cache-miss resolve
    /// about 4 s.
    static let columnsTimeout: TimeInterval = 45
    static let readTimeout: TimeInterval = 45
    static func rowsTimeout(_ count: Int) -> TimeInterval { min(90, 15 + Double(count) * 0.4) }

    /// RFC Message-ID → (mailbox path, Mail internal id), shared by every
    /// instance (the tools, the Email channel and each mailbox check) so a
    /// listing in one serves a reply in another.
    private static let idCache = MailIdCache(capacity: 512)

    private func remember(_ messageId: String, path: String, internalId: Int) {
        Self.idCache.remember(messageId, path: path, internalId: internalId)
    }

    private func cached(_ messageId: String) -> (path: String, internalId: Int)? {
        Self.idCache.lookup(messageId)
    }

    private func forget(_ messageId: String) {
        Self.idCache.forget(messageId)
    }

    // MARK: Script plumbing

    /// Run `body` with the shared handlers. The Apple Event timeout is set
    /// slightly below the executor budget so Mail's own `-1712` surfaces as
    /// a typed timeout instead of the executor giving up on a live script.
    ///
    /// Mail keeps working on a request after we stop waiting, so a timeout
    /// is never retryable and marks Mail busy: the next call first checks
    /// that Mail answers instead of queueing more work behind it.
    private func run(
        _ body: String, timeout: TimeInterval = AppleScriptBridge.defaultTimeout, isWrite: Bool = false
    ) async throws -> String {
        guard await AppleScriptBridge.ensureRunning(bundleIdentifier: Self.bundleIdentifier, appName: Self.appName) else {
            throw AppleToolError.unavailable("Mail could not be launched on this Mac.", retryable: true)
        }
        try await MailBusyGate.shared.check(probe: Self.probeResponsive)
        do {
            return try await runScript(body, timeout: timeout, isWrite: isWrite)
        } catch AppleToolError.timeout(let message, let outcomeUnknown, _) {
            MailBusyGate.shared.noteTimeout()
            throw AppleToolError.timeout(
                message + " " + MailBusyGate.timeoutAdvice, outcomeUnknown: outcomeUnknown, retryable: false)
        }
    }

    /// A cheap request Mail answers at once unless it is still busy.
    private static func probeResponsive() async throws {
        _ = try await AppleScriptBridge.run(
            "with timeout of \(Int(MailBusyGate.probeTimeout)) seconds\ntell application \"Mail\" to count of accounts\nend timeout",
            permission: .automationMail, appName: appName, timeout: MailBusyGate.probeTimeout + 2)
    }

    private func runScript(_ body: String, timeout: TimeInterval, isWrite: Bool) async throws -> String {
        let eventBudget = max(Int(timeout) - 5, 10)
        let source = """
            \(MailScripts.separatorPrelude)
            \(AppleScriptBridge.isoDateHandler)
            \(AppleScriptBridge.makeDateHandler)
            \(Self.helperHandlers)
            with timeout of \(eventBudget) seconds
            \(body)
            end timeout
            """
        return try await AppleScriptBridge.runRetryingIfAppGone(
            bundleIdentifier: Self.bundleIdentifier, appName: Self.appName, isWrite: isWrite
        ) {
            try await AppleScriptBridge.run(
                source, permission: .automationMail, appName: Self.appName, timeout: timeout, isWrite: isWrite
            )
        }
    }

    /// Shared handlers: mailbox path rendering, mailbox tree encoding,
    /// list joining, column reads and one-row message encoding (batched
    /// property get, per-property fallback). Handlers must live at top level — the
    /// body runs inside `with timeout`, which cannot contain `on` blocks.
    ///
    /// Large lists live in top-level properties and are reached through
    /// `my`, which keeps item access constant-time. A `script` object
    /// declared inside a handler would do the same, but disposing a script
    /// whose handler-local script object held Mail's reply crashes
    /// `NSAppleScript` intermittently (`UASDeleteID`).
    private static let helperHandlers = """
        property colIds : {}
        property colDates : {}
        property colDays : {}
        property joinInput : {}
        property joinOutput : {}
        on escapeSlash(t)
            set AppleScript's text item delimiters to "/"
            set pieces to text items of (t as text)
            set AppleScript's text item delimiters to ("\\\\" & "/")
            set joined to pieces as text
            set AppleScript's text item delimiters to ""
            return joined
        end escapeSlash
        on mailboxPath(mb)
            using terms from application "Mail"
                set parts to {}
                set cur to mb
                repeat 16 times
                    set beginning of parts to my escapeSlash(name of cur)
                    try
                        set parentRef to container of cur
                        if class of parentRef is mailbox then
                            set cur to parentRef
                        else
                            exit repeat
                        end if
                    on error
                        exit repeat
                    end try
                end repeat
                set acctName to ""
                try
                    set acctName to name of (account of mb)
                end try
                if acctName is "" or acctName is missing value then set acctName to "\(MailboxPath.localAccount)"
                set beginning of parts to my escapeSlash(acctName)
                set AppleScript's text item delimiters to "/"
                set p to parts as text
                set AppleScript's text item delimiters to ""
                return p
            end using terms from
        end mailboxPath
        on encodeTree(mb, acctName, depth, FS)
            using terms from application "Mail"
                set rows to {my encodeMailbox(mb, acctName, FS)}
                if depth < 12 then
                    try
                        repeat with sub in mailboxes of mb
                            set rows to rows & my encodeTree(sub, acctName, depth + 1, FS)
                        end repeat
                    end try
                end if
                return rows
            end using terms from
        end encodeTree
        on encodeMailbox(mb, acctName, FS)
            using terms from application "Mail"
                set unreadCountValue to 0
                try
                    set unreadCountValue to unread count of mb
                end try
                return my mailboxPath(mb) & FS & (name of mb) & FS & acctName & FS & (unreadCountValue as text)
            end using terms from
        end encodeMailbox
        on joinItems(theItems, sep)
            try
                set AppleScript's text item delimiters to sep
                set joined to theItems as text
                set AppleScript's text item delimiters to ""
                return joined
            on error
                set AppleScript's text item delimiters to ""
            end try
            set joinInput to theItems
            set joinOutput to {}
            repeat with i from 1 to count of my joinInput
                set x to item i of my joinInput
                set t to ""
                if x is not missing value then
                    try
                        set t to x as text
                    end try
                end if
                set end of my joinOutput to t
            end repeat
            set AppleScript's text item delimiters to sep
            set joined to (my joinOutput) as text
            set AppleScript's text item delimiters to ""
            set joinInput to {}
            set joinOutput to {}
            return joined
        end joinItems
        on encodeColumns(mb, knownPath, fieldNames, FS, RS)
            using terms from application "Mail"
                set colIds to id of messages of mb
                set colDates to date received of messages of mb
                set colDays to {}
                repeat with d in my colDates
                    set d to contents of d
                    if class of d is date then
                        set ymd to (year of d) * 10000 + (month of d as integer) * 100 + (day of d)
                        set end of my colDays to (ymd as text) & ":" & ((time of d) as text)
                    else
                        set end of my colDays to ""
                    end if
                end repeat
                set parts to {knownPath, my joinItems(my colIds, RS), my joinItems(my colDays, RS)}
                set colIds to {}
                set colDates to {}
                set colDays to {}
                if fieldNames contains "read" then set end of parts to my joinItems(read status of messages of mb, RS)
                if fieldNames contains "subject" then set end of parts to my joinItems(subject of messages of mb, RS)
                if fieldNames contains "sender" then set end of parts to my joinItems(sender of messages of mb, RS)
                return my joinItems(parts, FS)
            end using terms from
        end encodeColumns
        on encodeMessage(msg, FS, knownPath)
            using terms from application "Mail"
                set msgIdText to ""
                set subjectText to ""
                set senderText to ""
                set dateRecvText to ""
                set dateSentText to ""
                set readText to "false"
                set flagText to "false"
                set internalIdText to ""
                try
                    set {mid, subj, sndr, dr, ds, readVal, flagVal, iid} to {message id, subject, sender, date received, date sent, read status, flagged status, id} of msg
                    if mid is not missing value then set msgIdText to mid as text
                    if subj is not missing value then set subjectText to subj as text
                    if sndr is not missing value then set senderText to sndr as text
                    set dateRecvText to my isoDate(dr)
                    set dateSentText to my isoDate(ds)
                    if readVal is not missing value then set readText to readVal as text
                    if flagVal is not missing value then set flagText to flagVal as text
                    if iid is not missing value then set internalIdText to iid as text
                on error
                    try
                        set msgIdText to message id of msg
                    end try
                    try
                        set subjectText to subject of msg
                    end try
                    try
                        set senderText to sender of msg
                    end try
                    try
                        set readText to (read status of msg) as text
                    end try
                    try
                        set flagText to (flagged status of msg) as text
                    end try
                    try
                        set dateRecvText to my isoDate(date received of msg)
                    end try
                    try
                        set dateSentText to my isoDate(date sent of msg)
                    end try
                    try
                        set internalIdText to (id of msg) as text
                    end try
                end try
                set mboxPathText to knownPath
                if mboxPathText is "" then
                    try
                        set mboxPathText to my mailboxPath(mailbox of msg)
                    end try
                end if
                return msgIdText & FS & subjectText & FS & senderText & FS & dateRecvText & FS & dateSentText & FS & readText & FS & flagText & FS & mboxPathText & FS & internalIdText
            end using terms from
        end encodeMessage
        """

    /// AppleScript reference expression for a mailbox path.
    static func mailboxReference(_ path: String) throws -> String {
        try MailboxPath.reference(path)
    }

    private static func decodeRows(_ out: String) -> [(summary: MailMessageSummary, internalId: Int?)] {
        MailScripts.records(out).compactMap { r in
            guard r.count >= 9 else { return nil }
            let summary = MailMessageSummary(
                id: r[0], subject: r[1], sender: r[2],
                dateReceived: AppleScriptBridge.isoOutput(r[3]), dateSent: AppleScriptBridge.isoOutput(r[4]),
                isRead: AppleScriptBridge.bool(r[5]), isFlagged: AppleScriptBridge.bool(r[6]),
                mailboxPath: r[7]
            )
            return (summary, AppleScriptBridge.int(r[8]))
        }
    }

    /// Decode rows and cache each under `addressedIn`, the mailbox its
    /// internal id was read from. Not the row's reported mailbox: Mail
    /// reports a Gmail message as `[Gmail]/All Mail`, whose copy has a
    /// different internal id.
    private func decodeAndRemember(_ out: String, addressedIn: String) -> [MailMessageSummary] {
        Self.decodeRows(out).map { row in
            if !row.summary.id.isEmpty, let internalId = row.internalId {
                remember(row.summary.id, path: addressedIn, internalId: internalId)
            }
            return row.summary
        }
    }

    /// Newest first; rows without a parseable date sink to the end.
    static func sortedNewestFirst(_ rows: [MailMessageSummary]) -> [MailMessageSummary] {
        rows.sorted { a, b in
            let da = a.dateReceived.flatMap { AppleDateParsing.parse($0)?.date }
            let db = b.dateReceived.flatMap { AppleDateParsing.parse($0)?.date }
            switch (da, db) {
            case (let x?, let y?): return x > y
            case (_?, nil): return true
            default: return false
            }
        }
    }

    // MARK: Message resolution

    private func notFound(_ id: String, _ mailboxPath: String?) -> AppleToolError {
        .notFound(
            "No message with id `\(id)` among the newest \(MailScripts.resolveScanCap) messages of `\(mailboxPath ?? "INBOX")`. Pass the `mailbox_path` returned by mail_list / mail_search, or list or search again."
        )
    }

    /// Whether `error` is the resolver's own not-found (not a -1728 raised
    /// later in the script body).
    static func isResolveMiss(_ error: Error) -> Bool {
        guard case .notFound(let message)? = error as? AppleToolError else { return false }
        return message.contains(MailScripts.notFoundMarker)
    }

    /// Run `body(resolveScript)`, a script that binds `msg` first. A cached
    /// internal id is tried alone; on a miss (or with nothing cached) the
    /// script runs again with a scan of the newest `resolveScanCap`
    /// messages of `mailboxPath` (default INBOX). The resolve comes before
    /// any change in the body, so the second run of a write is safe.
    /// Returns the output and the mailbox `msg` was bound in.
    private func runResolved(
        _ id: String, _ mailboxPath: String?, timeout: TimeInterval, isWrite: Bool = false,
        body: (String) throws -> String
    ) async throws -> (out: String, path: String) {
        if let cached = cached(id) {
            do {
                let resolve = try MailScripts.resolve(messageId: id, cached: cached, scan: nil)
                return (try await run(try body(resolve), timeout: timeout, isWrite: isWrite), cached.path)
            } catch where Self.isResolveMiss(error) {
                forget(id)
            }
        }
        let path = mailboxPath ?? "INBOX"
        guard let since = MailScripts.recentBound(try await columns(path: path, fields: [])) else {
            throw notFound(id, mailboxPath)
        }
        do {
            let resolve = try MailScripts.resolve(messageId: id, cached: nil, scan: (path, since))
            return (try await run(try body(resolve), timeout: timeout, isWrite: isWrite), path)
        } catch where Self.isResolveMiss(error) {
            throw notFound(id, mailboxPath)
        }
    }

    // MARK: Listing

    /// Every message's id and received date in `path`, plus `fields`.
    private func columns(path: String, fields: [MailScripts.Column]) async throws -> [MailScripts.ColumnEntry] {
        let ref = try MailboxPath.reference(path)
        let out = try await run(
            """
            tell application "Mail"
                \(MailScripts.columns(ref: ref, unified: MailboxPath.isUnified(path), fields: fields))
            end tell
            """,
            timeout: Self.columnsTimeout
        )
        return MailScripts.decodeColumns(out, fields: fields)
    }

    /// Full summaries of `entries` (read from `path`), newest first.
    private func rows(_ entries: [MailScripts.ColumnEntry], path: String) async throws -> [MailMessageSummary] {
        guard !entries.isEmpty else { return [] }
        let out = try await run(
            """
            tell application "Mail"
                \(MailScripts.rows(entries, container: try MailboxPath.reference(path)))
            end tell
            """,
            timeout: Self.rowsTimeout(entries.count)
        )
        return Self.sortedNewestFirst(decodeAndRemember(out, addressedIn: path))
    }

    /// Read the columns `fields` of `path`, keep the newest `limit` entries
    /// passing `matches`, and fetch those rows.
    private func listing(
        path: String, fields: [MailScripts.Column], limit: Int, where matches: (MailScripts.ColumnEntry) -> Bool
    ) async throws -> MailListing {
        let entries = try await columns(path: path, fields: fields)
        let selection = MailScripts.newest(entries, limit: limit, where: matches)
        return MailListing(try await rows(selection.picked, path: path), scanned: entries.count, matched: selection.matched)
    }

    // MARK: MailServicing

    func accountCount() async throws -> Int? {
        AppleScriptBridge.int(try await run("tell application \"Mail\" to return count of accounts", timeout: 30))
    }

    func mailboxes() async throws -> [MailboxInfo] {
        let out = try await run(
            """
            tell application "Mail"
                set rows to {}
                repeat with acct in accounts
                    set acctName to name of acct
                    repeat with mb in mailboxes of acct
                        set rows to rows & my encodeTree(mb, acctName, 0, FS)
                    end repeat
                end repeat
                try
                    repeat with mb in mailboxes
                        set rows to rows & my encodeTree(mb, "\(MailboxPath.localAccount)", 0, FS)
                    end repeat
                end try
                set AppleScript's text item delimiters to RS
                set outText to rows as text
                set AppleScript's text item delimiters to ""
                return outText
            end tell
            """,
            timeout: 120
        )
        // Mail lists the same account-level mailbox under `mailboxes` (all
        // accounts) too; dedupe on path.
        var seen = Set<String>()
        return MailScripts.records(out).compactMap { r in
            guard r.count >= 4, !r[0].isEmpty, !seen.contains(r[0]) else { return nil }
            seen.insert(r[0])
            return MailboxInfo(path: r[0], name: r[1], account: r[2], unreadCount: Int(r[3]) ?? 0)
        }
    }

    func list(_ query: MailQuery) async throws -> MailListing {
        let path = query.mailboxPath ?? "INBOX"
        return try await listing(path: path, fields: query.unreadOnly ? [.read] : [], limit: query.limit) { entry in
            Self.matches(entry, query)
        }
    }

    /// Whether `entry` passes `query`'s unread / since / until filters.
    static func matches(_ entry: MailScripts.ColumnEntry, _ query: MailQuery) -> Bool {
        if query.unreadOnly, entry.isRead != false { return false }
        if let since = query.since {
            guard let received = entry.received, received > since else { return false }
        }
        if let until = query.until {
            guard let received = entry.received, received <= until else { return false }
        }
        return true
    }

    func search(_ query: MailSearchQuery) async throws -> MailListing {
        let path = query.mailboxPath ?? "INBOX"
        let fields: [MailScripts.Column] =
            switch query.field {
            case .subject: [.subject]
            case .sender: [.sender]
            case .any: [.subject, .sender]
            }
        return try await listing(path: path, fields: fields, limit: query.limit) { entry in
            Self.matches(entry, query)
        }
    }

    /// Case- and diacritic-insensitive substring match on the searched headers.
    static func matches(_ entry: MailScripts.ColumnEntry, _ query: MailSearchQuery) -> Bool {
        switch query.field {
        case .subject: AppleServiceSupport.matches(entry.subject, query: query.text)
        case .sender: AppleServiceSupport.matches(entry.sender, query: query.text)
        case .any:
            AppleServiceSupport.matches(entry.subject, query: query.text)
                || AppleServiceSupport.matches(entry.sender, query: query.text)
        }
    }

    func read(id: String, mailboxPath: String?) async throws -> MailMessageContent {
        let (out, resolvedIn) = try await runResolved(id, mailboxPath, timeout: Self.readTimeout) { resolve in
            """
            tell application "Mail"
                \(resolve)
                set GS to character id 29
                set US to character id 28
                set headerRow to my encodeMessage(msg, FS, "")
                set toList to {}
                try
                    repeat with rcpt in to recipients of msg
                        set end of toList to (address of rcpt)
                    end repeat
                end try
                set ccList to {}
                try
                    repeat with rcpt in cc recipients of msg
                        set end of ccList to (address of rcpt)
                    end repeat
                end try
                set replyToText to ""
                try
                    set replyToText to reply to of msg
                end try
                set junkText to "false"
                try
                    set junkText to (junk mail status of msg) as text
                end try
                set attList to {}
                try
                    repeat with att in mail attachments of msg
                        set sizeText to ""
                        try
                            set sizeText to (file size of att) as text
                        end try
                        set mimeText to ""
                        try
                            set mimeText to MIME type of att
                        end try
                        set end of attList to (name of att) & US & sizeText & US & mimeText
                    end repeat
                end try
                set AppleScript's text item delimiters to ","
                set toText to toList as text
                set ccText to ccList as text
                set AppleScript's text item delimiters to GS
                set attText to attList as text
                set AppleScript's text item delimiters to ""
                set bodyText to ""
                try
                    set bodyText to content of msg
                end try
                return headerRow & RS & toText & FS & ccText & FS & replyToText & FS & junkText & FS & attText & RS & bodyText
            end tell
            """
        }
        var sections = MailScripts.items(out, MailScripts.recordSeparator)
        if sections.count > 3 { sections = Array(sections[..<2]) + [sections[2...].joined(separator: MailScripts.recordSeparator)] }
        guard sections.count >= 2, let row = Self.decodeRows(sections[0]).first else {
            throw notFound(id, mailboxPath)
        }
        if let internalId = row.internalId, !row.summary.id.isEmpty {
            remember(row.summary.id, path: resolvedIn, internalId: internalId)
        }
        let meta = MailScripts.items(sections[1], MailScripts.fieldSeparator)
        let body = sections.count > 2 ? sections[2] : ""
        let split: (String) -> [String] = { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        let attachments: [MailAttachmentInfo] = (meta.count > 4 ? meta[4] : "")
            .split(separator: "\u{1D}", omittingEmptySubsequences: true)
            .map { raw in
                let p = raw.split(separator: "\u{1C}", omittingEmptySubsequences: false).map(String.init)
                return MailAttachmentInfo(
                    name: p.first ?? "", sizeBytes: p.count > 1 ? Int(p[1]) : nil,
                    mimeType: p.count > 2 && !p[2].isEmpty ? p[2] : nil
                )
            }
        let s = row.summary
        return MailMessageContent(
            id: s.id, subject: s.subject, sender: s.sender,
            to: split(meta.first ?? ""), cc: split(meta.count > 1 ? meta[1] : ""),
            replyTo: meta.count > 2 && !meta[2].isEmpty ? meta[2] : nil,
            dateReceived: s.dateReceived, dateSent: s.dateSent, isRead: s.isRead, isFlagged: s.isFlagged,
            isJunk: meta.count > 3 ? AppleScriptBridge.bool(meta[3]) : false,
            mailboxPath: s.mailboxPath, content: body, attachments: attachments
        )
    }

    private func sendOutgoing(_ spec: MailScripts.OutgoingMessageSpec) async throws -> Bool {
        // A draft stays visible in a compose window inside Mail (no
        // `activate`, so focus does not move); a send closes it. Before `send`,
        // the script reads back `content` of the outgoing message and deletes
        // it instead of sending if Mail failed to retain the body. `send`
        // returns a boolean; `false` means Mail refused (no account, offline
        // queue disabled, …) and must not be reported as sent.
        let out: String
        do {
            out = try await run(MailScripts.outgoingMessage(spec), isWrite: true)
        } catch AppleToolError.execution(let message) where message.contains(MailScripts.bodyUnverifiedMarker) {
            if spec.send {
                throw AppleToolError.execution(
                    "The \(spec.kind) could not be prepared: Mail did not retain the message body, so nothing was sent."
                )
            }
            throw AppleToolError.execution(
                "The \(spec.kind) draft could not be prepared: Mail did not retain the message body."
            )
        }
        let status = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if spec.send {
            guard status == "sent" else {
                throw AppleToolError.execution("Mail did not confirm that the \(spec.kind) was sent.")
            }
            return true
        }
        return false
    }

    func compose(_ draft: MailDraft) async throws -> (sent: Bool, subject: String) {
        let normalizedBody = MailScripts.normalizeNewlines(draft.body)
        if draft.send, normalizedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw AppleToolError.invalidArgs(
                "`body` must not be empty when sending.", field: "body", expected: "non-empty message text"
            )
        }
        let spec = MailScripts.OutgoingMessageSpec(
            to: draft.to,
            cc: draft.cc,
            bcc: draft.bcc,
            subject: draft.subject,
            content: normalizedBody,
            expectedBody: normalizedBody,
            sender: nil,
            send: draft.send,
            kind: "message"
        )
        let sent = try await sendOutgoing(spec)
        return (sent, draft.subject)
    }

    func reply(id: String, mailboxPath: String?, body: String, replyAll: Bool, send: Bool) async throws -> (
        sent: Bool, subject: String
    ) {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppleToolError.invalidArgs("Reply `body` must not be empty.", field: "body", expected: "non-empty reply text")
        }
        // Build replies the same way as compose() (`make new outgoing message
        // with properties {...}`) rather than `reply msg` + `set content`: in
        // Mail scripting, `set content` on a `reply`-created outgoing message
        // is ignored and an immediate `send` delivers a blank body.
        let (out, resolvedIn) = try await runResolved(id, mailboxPath, timeout: Self.readTimeout) { resolve in
            MailScripts.replyOriginal(resolve: resolve)
        }
        guard let original = MailScripts.decodeReplyOriginal(out) else {
            throw notFound(id, mailboxPath)
        }
        if let internalId = original.internalId {
            remember(id, path: resolvedIn, internalId: internalId)
        }
        let spec = try MailScripts.buildReply(original: original, body: body, replyAll: replyAll, send: send)
        let sent = try await sendOutgoing(spec)
        return (sent, spec.subject)
    }

    func move(id: String, mailboxPath: String?, to destinationPath: String) async throws -> MailMessageSummary {
        let dest = try MailboxPath.reference(destinationPath)
        let isTrash = MailboxPath.segments(destinationPath).first?.uppercased() == "TRASH" && MailboxPath.isUnified(destinationPath)
        // Capture the summary and received date from the original reference
        // *before* the move (the specifier points at the old location
        // afterwards), then look in the destination for the re-homed copy.
        // If the server is slow the pre-move row is returned with the
        // destination path.
        let moveStatement = isTrash ? "delete msg" : "set mailbox of msg to (\(dest))"
        let out = try await runResolved(id, mailboxPath, timeout: AppleScriptBridge.defaultTimeout, isWrite: true) { resolve in
            """
            tell application "Mail"
                \(resolve)
                set beforeRow to my encodeMessage(msg, FS, "")
                set movedDate to missing value
                try
                    set movedDate to date received of msg
                end try
                \(moveStatement)
                \(MailScripts.movedLookup(dest: dest, messageId: id))
                return beforeRow & RS & afterRow
            end tell
            """
        }
        forget(id)
        let rows = Self.decodeRows(out.out)
        guard let before = rows.first else { throw notFound(id, mailboxPath) }
        if rows.count > 1, !rows[1].summary.id.isEmpty {
            if let internalId = rows[1].internalId { remember(id, path: destinationPath, internalId: internalId) }
            return rows[1].summary
        }
        let s = before.summary
        return MailMessageSummary(
            id: s.id, subject: s.subject, sender: s.sender, dateReceived: s.dateReceived, dateSent: s.dateSent,
            isRead: s.isRead, isFlagged: s.isFlagged, mailboxPath: destinationPath
        )
    }

    func setStatus(id: String, mailboxPath: String?, patch: MailStatusPatch) async throws -> MailMessageSummary {
        var sets: [String] = []
        if let r = patch.read { sets.append("set read status of msg to \(r)") }
        if let f = patch.flagged { sets.append("set flagged status of msg to \(f)") }
        if let j = patch.junk { sets.append("set junk mail status of msg to \(j)") }
        let out = try await runResolved(id, mailboxPath, timeout: AppleScriptBridge.defaultTimeout, isWrite: true) { resolve in
            """
            tell application "Mail"
                \(resolve)
                \(sets.joined(separator: "\n"))
                return my encodeMessage(msg, FS, "")
            end tell
            """
        }
        guard let summary = decodeAndRemember(out.out, addressedIn: out.path).first else {
            throw notFound(id, mailboxPath)
        }
        return summary
    }

    func thread(id: String, mailboxPath: String?, limit: Int) async throws -> MailListing {
        // Headers only — the root body is not needed to group a thread.
        let rootOut = try await runResolved(id, mailboxPath, timeout: AppleScriptBridge.defaultTimeout) { resolve in
            """
            tell application "Mail"
                \(resolve)
                return my encodeMessage(msg, FS, "")
            end tell
            """
        }
        guard let root = decodeAndRemember(rootOut.out, addressedIn: rootOut.path).first else {
            throw notFound(id, mailboxPath)
        }
        let normalized = Self.normalizedSubject(root.subject)
        guard !normalized.isEmpty else { return MailListing([root]) }
        // The mailbox the root was found in, not its reported one: a Gmail
        // message reports `Account/All Mail`, which drops the `[Gmail]`
        // level and does not resolve.
        let found = try await listing(path: rootOut.path, fields: [.subject], limit: max(limit, 1)) { entry in
            Self.inThread(entry.subject, normalized: normalized)
        }
        var rows = found.messages
        if !rows.contains(where: { $0.id == root.id }) { rows.append(root) }
        let oldestFirst = Array(Self.sortedNewestFirst(rows).reversed())
        return MailListing(Array(oldestFirst.suffix(limit)), scanned: found.scanned, matched: found.matched)
    }

    /// Whether `subject` belongs to the thread whose normalized subject is
    /// `normalized`. The substring check skips the regex for most messages.
    static func inThread(_ subject: String?, normalized: String) -> Bool {
        guard let subject, subject.range(of: normalized, options: .caseInsensitive) != nil else { return false }
        return normalizedSubject(subject) == normalized
    }

    private static let replyPrefix = try? NSRegularExpression(
        pattern: "^(?:(?:re|fwd?|aw|wg|sv|vs)\\s*:\\s*)+", options: [.caseInsensitive])

    /// Strip Re:/Fwd:/Fw:/AW: prefixes for thread grouping.
    static func normalizedSubject(_ subject: String) -> String {
        var s = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if let pattern = replyPrefix {
            let range = NSRange(s.startIndex..., in: s)
            s = pattern.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// RFC Message-ID → (mailbox path, Mail internal id). Bounded LRU.
final class MailIdCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (path: String, internalId: Int)] = [:]
    private var order: [String] = []
    private let capacity: Int

    init(capacity: Int) { self.capacity = capacity }

    func remember(_ messageId: String, path: String, internalId: Int) {
        lock.lock()
        defer { lock.unlock() }
        if entries[messageId] == nil {
            order.append(messageId)
            if order.count > capacity {
                entries.removeValue(forKey: order.removeFirst())
            }
        }
        entries[messageId] = (path, internalId)
    }

    func lookup(_ messageId: String) -> (path: String, internalId: Int)? {
        lock.lock()
        defer { lock.unlock() }
        return entries[messageId]
    }

    func forget(_ messageId: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeValue(forKey: messageId)
        order.removeAll { $0 == messageId }
    }
}

/// Tracks whether Mail may still be working on a request we stopped
/// waiting for. Once a call times out, each later call first sends Mail a
/// cheap probe; while the probe also times out, calls fail fast instead of
/// queueing more work behind the stuck request.
final class MailBusyGate: @unchecked Sendable {
    static let shared = MailBusyGate()
    static let probeTimeout: TimeInterval = 4
    static let timeoutAdvice =
        "Mail keeps working on a request after Osaurus stops waiting, so do not retry right away: wait a minute, or pass a narrower `mailbox_path`."
    static let busyMessage =
        "Mail is still busy with an earlier request and did not answer. Wait a minute, then try again."

    private let lock = NSLock()
    private var busy = false

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return busy
    }

    func noteTimeout() { setBusy(true) }

    /// No-op unless a timeout was noted. Otherwise runs `probe`: an answer
    /// (or any non-timeout failure, left for the real call to report)
    /// clears the flag; a timeout throws `busyMessage`.
    func check(probe: () async throws -> Void) async throws {
        guard isBusy else { return }
        do {
            try await probe()
        } catch AppleToolError.timeout {
            throw AppleToolError.unavailable(Self.busyMessage, retryable: false)
        } catch {}
        setBusy(false)
    }

    private func setBusy(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        busy = value
    }
}

extension MailMessageSummary {
    init(from content: MailMessageContent) {
        self.init(
            id: content.id, subject: content.subject, sender: content.sender, dateReceived: content.dateReceived,
            dateSent: content.dateSent, isRead: content.isRead, isFlagged: content.isFlagged,
            mailboxPath: content.mailboxPath
        )
    }
}
