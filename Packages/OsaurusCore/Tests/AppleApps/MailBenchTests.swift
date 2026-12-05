//
//  MailBenchTests.swift
//  OsaurusCoreTests — AppleApps
//
//  Live timings of the Mail service against the real Mail app. Skipped
//  unless OSAURUS_MAIL_BENCH=1. One row per run (OSAURUS_MAIL_BENCH_ROW),
//  so a row that wedges Mail cannot skew the next one; the runner restarts
//  Mail between rows. Row input comes from the environment:
//  OSAURUS_MAIL_BENCH_PATH (mailbox path), OSAURUS_MAIL_BENCH_ID (an RFC
//  Message-ID in that mailbox), OSAURUS_MAIL_BENCH_QUERY (search text).
//
//  XCTest rather than Swift Testing: an async XCTest waits by turning the
//  main run loop, as the app's main thread does, and the script thread's
//  Apple event replies from Mail arrive through it. Without that, a large
//  reply stalls until the event times out.
//

import Foundation
import XCTest

@testable import OsaurusCore

final class MailBenchTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    func testRow() async throws {
        try XCTSkipUnless(env["OSAURUS_MAIL_BENCH"] == "1", "set OSAURUS_MAIL_BENCH=1 to time Mail")
        let row = env["OSAURUS_MAIL_BENCH_ROW"] ?? "list"
        let path = env["OSAURUS_MAIL_BENCH_PATH"] ?? "INBOX"
        let id = env["OSAURUS_MAIL_BENCH_ID"] ?? ""
        let query = env["OSAURUS_MAIL_BENCH_QUERY"] ?? "getaway"
        let service = AppleScriptMailService()
        let since = Date().addingTimeInterval(-2 * 86_400)

        if row == "read_hit" { _ = try? await service.read(id: id, mailboxPath: path) }
        func rows(_ listing: MailListing) -> String {
            "\(listing.messages.count) rows, matched \(listing.matched.map(String.init) ?? "?"), scanned \(listing.scanned.map(String.init) ?? "?")"
        }
        let start = Date()
        var detail = ""
        do {
            switch row {
            case "list":
                detail = rows(try await service.list(MailQuery(mailboxPath: path, limit: 20)))
            case "list_unread":
                detail = rows(try await service.list(MailQuery(mailboxPath: path, unreadOnly: true, limit: 20)))
            case "list_since":
                detail = rows(try await service.list(MailQuery(mailboxPath: path, since: since, limit: 20)))
            case "search":
                detail = rows(try await service.search(MailSearchQuery(text: query, mailboxPath: path, limit: 20)))
            case "read_hit", "read_miss":
                detail = try await service.read(id: id, mailboxPath: path).subject
            case "thread":
                detail = rows(try await service.thread(id: id, mailboxPath: path, limit: 20))
            default:
                XCTFail("unknown row \(row)")
            }
        } catch {
            detail = "error: \(error)"
        }
        let seconds = Date().timeIntervalSince(start)
        let line = String(format: "%-12@ %-28@ %8.2fs  %@\n", row as NSString, path as NSString, seconds, String(detail.prefix(80)) as NSString)
        print("MAILBENCH " + line, terminator: "")
        if let out = env["OSAURUS_MAIL_BENCH_OUT"], let handle = FileHandle(forWritingAtPath: out) ?? {
            FileManager.default.createFile(atPath: out, contents: nil)
            return FileHandle(forWritingAtPath: out)
        }() {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        }
    }
}
