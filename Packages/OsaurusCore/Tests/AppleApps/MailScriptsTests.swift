//
//  MailScriptsTests.swift
//  OsaurusCoreTests — AppleApps
//
//  Pins the AppleScript the Mail service emits and the Swift side of its
//  column reads. Mail reloads the whole mailbox for every message it
//  resolves by index (`message 5`, `messages 1 thru 20`, each `whose`
//  match), so a script that does so freezes Mail on a large mailbox
//  regardless of `limit`. No Mail access is touched.
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite("MailScripts")
struct MailScriptsTests {
    private static let since = Date(timeIntervalSince1970: 1_790_000_000)

    // MARK: Resolve

    @Test("cached resolve addresses the internal id directly and verifies the RFC id")
    func cachedResolve() throws {
        let script = try MailScripts.resolve(
            messageId: "<abc@example.com>", cached: (path: "iCloud/INBOX", internalId: 4242), scan: nil)
        #expect(script.contains("set msg to «class mssg» id 4242 of (mailbox \"INBOX\" of account \"iCloud\")"))
        #expect(script.contains("if (message id of msg) is not \"<abc@example.com>\" then set msg to missing value"))
        #expect(!script.contains("whose"))
        #expect(script.hasSuffix("error \"\(MailScripts.notFoundMarker)\" number -1728"))
    }

    @Test("scan resolve tests the received date before the Message-ID")
    func scanResolve() throws {
        let script = try MailScripts.resolve(messageId: "<x@y>", cached: nil, scan: (path: "Work/Projects", since: Self.since))
        let ref = "mailbox \"Projects\" of account \"Work\""
        #expect(script.contains("set msg to first message of (\(ref)) whose date received is greater than or equal to "))
        let date = try #require(script.range(of: "date received is greater than or equal to"))
        let id = try #require(script.range(of: "message id is \"<x@y>\""))
        #expect(date.lowerBound < id.lowerBound)
        #expect(!script.contains("«class mssg»"))
    }

    @Test("scan resolve of a unified mailbox asks the unified mailbox, not each member")
    func unifiedScanResolve() throws {
        let script = try MailScripts.resolve(messageId: "<x@y>", cached: nil, scan: (path: "INBOX", since: Self.since))
        #expect(script.contains("set msg to first message of (inbox) whose date received is greater than or equal to"))
        #expect(!script.contains("mailboxes of"))
    }

    @Test("isResolveMiss matches only the resolver's own not-found")
    func resolveMiss() {
        #expect(
            AppleScriptMailService.isResolveMiss(
                AppleToolError.notFound("Mail could not find the requested item (\(MailScripts.notFoundMarker)).")))
        #expect(!AppleScriptMailService.isResolveMiss(AppleToolError.notFound("Can't get mailbox \"X\".")))
        #expect(!AppleScriptMailService.isResolveMiss(AppleToolError.timeout("slow")))
    }

    // MARK: Columns

    @Test("column read of an account mailbox reads every message's columns in one place")
    func accountColumns() {
        let script = MailScripts.columns(ref: "mailbox \"INBOX\" of account \"iCloud\"", unified: false, fields: [.subject])
        #expect(script.contains("set knownPath to my mailboxPath(mailbox \"INBOX\" of account \"iCloud\")"))
        #expect(script.contains("return my encodeColumns(mailbox \"INBOX\" of account \"iCloud\", knownPath, {\"subject\"}, FS, RS)"))
    }

    @Test("column read of a unified mailbox reads it as a whole with no path")
    func unifiedColumns() {
        let script = MailScripts.columns(ref: "inbox", unified: true, fields: [])
        #expect(script == "return my encodeColumns(inbox, \"\", {}, FS, RS)")
    }

    @Test("decodeColumns reads columns in Column order whatever the caller's order")
    func decodeColumns() {
        let fs = MailScripts.fieldSeparator, rs = MailScripts.recordSeparator
        let out = ["iCloud/INBOX", "11\(rs)12", "20260301:3600\(rs)20260302:0", "false\(rs)true", "Hi\(rs)Re: Hi", "a\(rs)b"]
            .joined(separator: fs)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let entries = MailScripts.decodeColumns(out, fields: [.sender, .read, .subject], calendar: utc)
        #expect(entries.count == 2)
        #expect(entries[0] == MailScripts.ColumnEntry(
            path: "iCloud/INBOX", internalId: 11, received: Date(timeIntervalSince1970: 1_772_326_800),
            isRead: false, subject: "Hi", sender: "a"))
        #expect(entries[1].isRead == true && entries[1].subject == "Re: Hi" && entries[1].sender == "b")
        #expect(MailScripts.decodeColumns(["INBOX", "", "", ""].joined(separator: fs), fields: [.subject]).isEmpty)
    }

    @Test("subjects salted with ASCII control characters stay in their own column")
    func controlCharactersInSubjects() {
        let fs = MailScripts.fieldSeparator, rs = MailScripts.recordSeparator
        let spam = "\u{05}N\u{1C}e\u{1F}w Re\u{1C}ve\u{1D}rs\u{1E}e"
        let out = ["INBOX", "1\(rs)2", "20260301:0\(rs)20260301:1", "\(spam)\(rs)getaway", "a\u{1F}\(rs)b"].joined(separator: fs)
        let entries = MailScripts.decodeColumns(out, fields: [.subject, .sender])
        #expect(entries.map(\.subject) == [spam, "getaway"])
        #expect(entries.map(\.sender) == ["a\u{1F}", "b"])
        #expect(MailScripts.records("x\(fs)\u{1E}y\(rs)\(rs)z") == [["x", "\u{1E}y"], ["z"]])
    }

    @Test("a separator before a combining mark still splits a string bridged from NSString")
    func bridgedCombiningMark() {
        let rs = MailScripts.recordSeparator
        let bridged = NSString(string: "a\(rs)\u{301}b\(rs)\u{FE0F}c\(rs)") as String
        #expect(MailScripts.items(bridged, rs) == ["a", "\u{301}b", "\u{FE0F}c", ""])
    }

    @Test("a column whose item count disagrees with the ids is dropped, not misaligned")
    func misalignedColumn() {
        let fs = MailScripts.fieldSeparator, rs = MailScripts.recordSeparator
        let out = ["INBOX", "1\(rs)2", "20260301:0\(rs)20260301:1", "one\(rs)two\(rs)extra"].joined(separator: fs)
        let entries = MailScripts.decodeColumns(out, fields: [.subject])
        #expect(entries.map(\.internalId) == [1, 2])
        #expect(entries.allSatisfy { $0.subject == nil && $0.received != nil })
    }

    @Test("decodeDay maps the script's local date and time back to the same wall clock")
    func decodeDay() throws {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let date = try #require(MailScripts.decodeDay("20251201:45296", calendar: tokyo))
        let parts = tokyo.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        #expect([parts.year, parts.month, parts.day, parts.hour, parts.minute, parts.second] == [2025, 12, 1, 12, 34, 56])
        // A wall-clock time on a DST change day keeps its local reading.
        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let summer = try #require(MailScripts.decodeDay("20260708:3600", calendar: newYork))
        #expect(newYork.component(.hour, from: summer) == 1 && newYork.component(.day, from: summer) == 8)
        #expect(MailScripts.decodeDay("") == nil)
        #expect(MailScripts.decodeDay("x:1") == nil)
        #expect(MailScripts.decodeDay("20261341:0") == nil)
    }

    // MARK: Selection

    private static func entry(_ id: Int, _ offset: TimeInterval?, read: Bool? = nil, subject: String? = nil)
        -> MailScripts.ColumnEntry
    {
        .init(path: "INBOX", internalId: id, received: offset.map { since.addingTimeInterval($0) }, isRead: read, subject: subject)
    }

    @Test("newest picks the newest matches, undated last, and counts every match")
    func newestSelection() {
        let entries = [Self.entry(1, 10), Self.entry(2, nil), Self.entry(3, 30), Self.entry(4, 20), Self.entry(5, 30)]
        let all = MailScripts.newest(entries, limit: 3) { _ in true }
        #expect(all.picked.map(\.internalId) == [5, 3, 4])
        #expect(all.matched == 5)
        let odd = MailScripts.newest(entries, limit: 10) { $0.internalId % 2 == 1 }
        #expect(odd.picked.map(\.internalId) == [5, 3, 1])
        #expect(odd.matched == 3)
        #expect(MailScripts.newest(entries, limit: 10) { $0.received == nil }.picked.map(\.internalId) == [2])
    }

    @Test("recentBound is the date of the cap-th newest message")
    func recentBound() {
        let entries = (1 ... 10).map { Self.entry($0, TimeInterval($0)) } + [Self.entry(99, nil)]
        #expect(MailScripts.recentBound(entries, cap: 3) == Self.since.addingTimeInterval(8))
        #expect(MailScripts.recentBound(entries, cap: 50) == Self.since.addingTimeInterval(1))
        #expect(MailScripts.recentBound([Self.entry(1, nil)], cap: 3) == nil)
        #expect(MailScripts.recentBound([], cap: 3) == nil)
    }

    @Test("list filters apply to every column entry")
    func listMatches() {
        var query = MailQuery()
        query.unreadOnly = true
        query.since = Self.since.addingTimeInterval(5)
        query.until = Self.since.addingTimeInterval(20)
        #expect(AppleScriptMailService.matches(Self.entry(1, 10, read: false), query))
        #expect(!AppleScriptMailService.matches(Self.entry(1, 10, read: true), query))
        #expect(!AppleScriptMailService.matches(Self.entry(1, 10, read: nil), query))
        #expect(!AppleScriptMailService.matches(Self.entry(1, 5, read: false), query))  // since is exclusive
        #expect(AppleScriptMailService.matches(Self.entry(1, 20, read: false), query))  // until is inclusive
        #expect(!AppleScriptMailService.matches(Self.entry(1, nil, read: false), query))
        #expect(AppleScriptMailService.matches(Self.entry(1, nil), MailQuery()))
    }

    @Test("search matches subject and sender case- and diacritic-insensitively")
    func searchMatches() {
        let entry = MailScripts.ColumnEntry(
            path: "INBOX", internalId: 1, received: nil, subject: "Café Getaway", sender: "Ann <ann@example.com>")
        #expect(AppleScriptMailService.matches(entry, MailSearchQuery(text: "cafe getaway", field: .subject)))
        #expect(!AppleScriptMailService.matches(entry, MailSearchQuery(text: "ann@", field: .subject)))
        #expect(AppleScriptMailService.matches(entry, MailSearchQuery(text: "ANN@", field: .sender)))
        #expect(AppleScriptMailService.matches(entry, MailSearchQuery(text: "ann@", field: .any)))
        #expect(!AppleScriptMailService.matches(entry, MailSearchQuery(text: "nope", field: .any)))
    }

    @Test("thread membership compares normalized subjects")
    func threadMembership() {
        #expect(AppleScriptMailService.inThread("RE: Fwd: Launch plan", normalized: "launch plan"))
        #expect(!AppleScriptMailService.inThread("Launch plan v2", normalized: "launch plan"))
        #expect(!AppleScriptMailService.inThread(nil, normalized: "launch plan"))
    }

    // MARK: Rows and move

    @Test("rows addresses each pick by internal id and skips vanished ones")
    func rowsScript() {
        let script = MailScripts.rows(
            [
                .init(path: "iCloud/INBOX", internalId: 7, received: nil),
                .init(path: "", internalId: 8, received: nil),
            ], container: "trash mailbox")
        #expect(script.contains("my encodeMessage(«class mssg» id 7 of (mailbox \"INBOX\" of account \"iCloud\"), FS, \"iCloud/INBOX\")"))
        #expect(script.contains("my encodeMessage(«class mssg» id 8 of (trash mailbox), FS, \"\")"))
        #expect(script.components(separatedBy: "end try").count == 3)
        #expect(script.hasSuffix("return my joinItems(rows, RS)"))
    }

    @Test("the moved-copy lookup tests the captured date first and tries three times")
    func movedLookup() {
        let script = MailScripts.movedLookup(dest: "mailbox \"Archive\" of account \"iCloud\"", messageId: "<m@x>")
        #expect(script.contains("if movedDate is not missing value then"))
        #expect(script.contains("repeat 3 times"))
        #expect(
            script.contains(
                "first message of (mailbox \"Archive\" of account \"iCloud\") whose date received is movedDate and message id is \"<m@x>\""))
    }

    // MARK: Guard

    /// Non-comment lines of MailService.swift.
    private static func serviceSource() throws -> [String] {
        var url = URL(fileURLWithPath: #filePath)
        url.deleteLastPathComponent()  // AppleApps/
        url.deleteLastPathComponent()  // Tests/
        url.deleteLastPathComponent()  // OsaurusCore/
        let text = try String(contentsOf: url.appendingPathComponent("AppleApps/Mail/MailService.swift"), encoding: .utf8)
        return text.components(separatedBy: .newlines).filter {
            !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//")
        }
    }

    @Test("no Mail script resolves messages by index or counts a whose clause")
    func noIndexedAccess() throws {
        let forbidden = [
            #"\bthru\b"#,  // messages a thru b
            #"\bmessages?\s+[0-9(]"#,  // message 5, messages (c - n + 1)
            #"\bmessage\s+[a-z]\s+of\b"#,  // message i of
            #"count of \(.*whose"#,  // fetches every match
            #"\bwhose\s+message id\b"#,  // Message-ID read for every message
            #"\bwhose\s+id is\b"#,
            #"\bmailboxes of inbox\b|mailboxes of \(\\\(ref\)\)"#,  // member-by-member reads of a unified mailbox
            #"\bround\b"#,  // a scripting-addition call per message is an Apple Event each
        ]
        let lines = try Self.serviceSource()
        for pattern in forbidden {
            let regex = try NSRegularExpression(pattern: pattern)
            let hits = lines.filter { regex.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            #expect(hits.isEmpty, "`\(pattern)` in MailService.swift: \(hits)")
        }
    }

    @Test("every whose clause tests the received date first")
    func whoseStartsWithDate() throws {
        let regex = try NSRegularExpression(pattern: #"\bwhose\s+(\S+(?:\s+\S+)?)"#)
        for line in try Self.serviceSource() {
            for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)) {
                let next = (line as NSString).substring(with: match.range(at: 1))
                // `\(test)` is resolve's clause, pinned below.
                #expect(next == "date received" || next.hasPrefix("\\(test)"), "whose not date-first: \(line)")
            }
        }
        let scripts = [
            try MailScripts.resolve(messageId: "<x@y>", cached: nil, scan: (path: "INBOX", since: Self.since)),
            try MailScripts.resolve(messageId: "<x@y>", cached: nil, scan: (path: "Work/INBOX", since: Self.since)),
            MailScripts.movedLookup(dest: "inbox", messageId: "<x@y>"),
        ]
        for script in scripts {
            for part in script.components(separatedBy: "whose ").dropFirst() {
                #expect(part.hasPrefix("date received"), "whose not date-first: \(part.prefix(60))")
            }
        }
    }

    // MARK: Paths and ordering

    @Test("mailbox references: unified, account, Local (On My Mac), nesting and escaped slashes")
    func mailboxReferences() throws {
        #expect(try MailboxPath.reference("INBOX") == "inbox")
        #expect(try MailboxPath.reference("trash") == "trash mailbox")
        #expect(try MailboxPath.reference("iCloud/INBOX") == "mailbox \"INBOX\" of account \"iCloud\"")
        #expect(try MailboxPath.reference("Local/Receipts") == "mailbox \"Receipts\"")
        #expect(try MailboxPath.reference("Local/Receipts/2026") == "mailbox \"2026\" of mailbox \"Receipts\"")
        #expect(
            try MailboxPath.reference("Work/Clients/Acme\\/Beta")
                == "mailbox \"Acme/Beta\" of mailbox \"Clients\" of account \"Work\"")
        #expect(MailboxPath.segments("A\\/B/C") == ["A/B", "C"])
        #expect(MailboxPath.join(["A/B", "C"]) == "A\\/B/C")
        #expect(MailboxPath.isUnified("Junk"))
        #expect(!MailboxPath.isUnified("Work/Junk"))
        #expect(throws: AppleToolError.self) { try MailboxPath.reference("Archive") }
        #expect(throws: AppleToolError.self) { try MailboxPath.reference("  ") }
    }

    @Test("sortedNewestFirst orders by parsed date and sinks undated rows")
    func sortNewestFirst() {
        func row(_ id: String, _ date: String?) -> MailMessageSummary {
            MailMessageSummary(id: id, subject: "", sender: "", dateReceived: date, dateSent: nil, isRead: false, isFlagged: false, mailboxPath: "INBOX")
        }
        let sorted = AppleScriptMailService.sortedNewestFirst([
            row("old", "2026-01-01T10:00:00+00:00"), row("none", nil), row("new", "2026-03-01T10:00:00+00:00"),
        ])
        #expect(sorted.map(\.id) == ["new", "old", "none"])
    }

    @Test("normalizedSubject strips reply/forward prefixes")
    func normalizedSubject() {
        #expect(AppleScriptMailService.normalizedSubject("Re: Fwd: RE:  Hello ") == "hello")
        #expect(AppleScriptMailService.normalizedSubject("Hello") == "hello")
    }
}
