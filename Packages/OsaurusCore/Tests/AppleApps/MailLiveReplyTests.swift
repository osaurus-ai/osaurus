//
//  MailLiveReplyTests.swift
//  OsaurusCoreTests — AppleApps
//
//  Opt-in integration tests against the real Apple Mail app. Skipped in CI
//  unless OSAURUS_MAIL_LIVE_TESTS=1 is set in the environment.
//
//  Optional environment overrides:
//    OSAURUS_MAIL_LIVE_ACCOUNT  — Mail account name to receive the original
//    OSAURUS_MAIL_LIVE_ADDRESS  — email address on that account
//

import Foundation
import Testing

@testable import OsaurusCore

@Suite(
    "Mail live reply integration",
    .serialized,
    .enabled(if: ProcessInfo.processInfo.environment["OSAURUS_MAIL_LIVE_TESTS"] == "1")
)
struct MailLiveReplyTests {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    @Test("reply(send: true) delivers a non-empty body to the local account")
    func replySendDeliversNonEmptyBody() async throws {
        let accounts = try await listLocalAccounts()
        let target = try resolveTargetAccount(from: accounts)
        let service = AppleScriptMailService()
        let token = "osaurus-live-reply-\(UUID().uuidString.prefix(8).lowercased())"
        let originalSubject = "[\(token)] Original"
        let originalBody = "Original message body for \(token)."
        let replyBody = "Verified non-empty reply body for \(token)."

        // 1. Send an original message to the local account.
        let composed = try await service.compose(
            MailDraft(to: [target.address], subject: originalSubject, body: originalBody, send: true)
        )
        #expect(composed.sent, "compose(send: true) must report sent=true")

        var trashTargets: [(id: String, mailboxPath: String)] = []
        let cleanup: () async -> Void = {
            for item in trashTargets {
                _ = try? await service.move(id: item.id, mailboxPath: item.mailboxPath, to: "Trash")
            }
        }

        do {
            // 2. Wait for the original message to arrive in the target account's INBOX (or Sent on single-account Gmail self-send).
            let original = try await waitForMessage(
                service: service,
                syncAccounts: [target.account],
                mailboxPaths: [target.inboxPath, "Sent"],
                subjectContains: token,
                excludingIds: []
            )
            trashTargets.append((original.summary.id, original.mailboxPath))

            // 3. Reply with send=true via AppleScriptMailService.reply.
            let replyResult = try await service.reply(
                id: original.summary.id,
                mailboxPath: original.mailboxPath,
                body: replyBody,
                replyAll: false,
                send: true
            )
            #expect(replyResult.sent, "reply(send: true) must report sent=true")
            #expect(
                replyResult.subject.lowercased().hasPrefix("re:"),
                "reply subject should be prefixed with Re:, got: \(replyResult.subject)"
            )

            // 4. Determine where the reply will be delivered (the original sender's local account).
            let senderAddr = MailScripts.extractAddresses(original.summary.sender).first?.lowercased()
            let recipientAccount =
                accounts.first { acct in
                    senderAddr.map { addr in acct.addresses.contains { $0.lowercased() == addr } } ?? false
                } ?? target
            let deliveryPaths =
                recipientAccount.inboxPath == target.inboxPath
                ? [recipientAccount.inboxPath, "Sent"]
                : [recipientAccount.inboxPath]

            let delivered = try await waitForMessage(
                service: service,
                syncAccounts: Array(Set([target.account, recipientAccount.account])),
                mailboxPaths: deliveryPaths,
                subjectContains: token,
                excludingIds: [original.summary.id]
            )
            trashTargets.append((delivered.summary.id, delivered.mailboxPath))

            let full = try await service.read(id: delivered.summary.id, mailboxPath: delivered.mailboxPath)
            let trimmed = full.content.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(!trimmed.isEmpty, "Delivered reply body must not be empty")
            #expect(
                trimmed.contains(replyBody),
                "Delivered reply body should contain reply text `\(replyBody)`, got: \(trimmed)"
            )
            #expect(
                trimmed.contains(originalBody),
                "Delivered reply body should quote the original text `\(originalBody)`, got: \(trimmed)"
            )
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test("reply(send: false) opens a draft whose body is non-empty")
    func replyDraftRetainsBody() async throws {
        let accounts = try await listLocalAccounts()
        let target = try resolveTargetAccount(from: accounts)
        let service = AppleScriptMailService()
        let listing = try await service.list(MailQuery(mailboxPath: target.inboxPath, limit: 1))
        let first = try #require(listing.messages.first, "Expected at least one message in \(target.inboxPath)")

        let marker = "osaurus-draft-check-\(UUID().uuidString.prefix(8).lowercased())"
        let result = try await service.reply(
            id: first.id,
            mailboxPath: target.inboxPath,
            body: marker,
            replyAll: false,
            send: false
        )
        #expect(!result.sent, "Draft reply must report sent=false")
        #expect(result.subject.lowercased().hasPrefix("re:"))

        // Inspect the newly opened outgoing draft window in Mail, assert body is intact, then close it.
        let found = try await AppleScriptBridge.run(
            """
            tell application "Mail"
                set matched to false
                repeat with om in outgoing messages
                    set txt to ""
                    try
                        set txt to (content of om) as text
                    end try
                    if txt contains \(AppleScriptBridge.literal(marker)) then
                        set matched to true
                        try
                            delete om
                        on error
                            try
                                close om saving no
                            end try
                        end try
                        exit repeat
                    end if
                end repeat
                return matched as text
            end tell
            """,
            permission: .automationMail,
            appName: AppleScriptMailService.appName,
            timeout: 30
        )
        #expect(found.trimmingCharacters(in: .whitespacesAndNewlines) == "true")
    }

    // MARK: - Helpers

    private struct LocalAccount {
        let account: String
        let addresses: [String]
        var address: String { addresses[0] }
        var inboxPath: String { MailboxPath.join([account, "INBOX"]) }
    }

    private func listLocalAccounts() async throws -> [LocalAccount] {
        let raw = try await AppleScriptBridge.run(
            """
            tell application "Mail"
                set rows to {}
                repeat with a in accounts
                    set addrs to email addresses of a
                    if (count of addrs) > 0 then
                        set AppleScript's text item delimiters to ","
                        set joined to addrs as text
                        set AppleScript's text item delimiters to ""
                        set end of rows to (name of a) & tab & joined
                    end if
                end repeat
                set AppleScript's text item delimiters to linefeed
                set outText to rows as text
                set AppleScript's text item delimiters to ""
                return outText
            end tell
            """,
            permission: .automationMail,
            appName: AppleScriptMailService.appName,
            timeout: 30
        )
        let accounts: [LocalAccount] = raw
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line in
                let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return nil }
                let addrs = parts[1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                guard !addrs.isEmpty else { return nil }
                return LocalAccount(account: parts[0], addresses: addrs)
            }
        #expect(!accounts.isEmpty, "At least one Mail account with an email address must be configured")
        return accounts
    }

    private func resolveTargetAccount(from accounts: [LocalAccount]) throws -> LocalAccount {
        let accountOverride = env["OSAURUS_MAIL_LIVE_ACCOUNT"].flatMap { $0.isEmpty ? nil : $0 }
        let addressOverride = env["OSAURUS_MAIL_LIVE_ADDRESS"].flatMap { $0.isEmpty ? nil : $0 }
        if let accountOverride, let addressOverride {
            return LocalAccount(account: accountOverride, addresses: [addressOverride])
        }
        if let accountOverride, let match = accounts.first(where: { $0.account == accountOverride }) {
            return match
        }
        return try #require(accounts.first, "No Mail account configured")
    }

    private func waitForMessage(
        service: AppleScriptMailService,
        syncAccounts: [String],
        mailboxPaths: [String],
        subjectContains needle: String,
        excludingIds: Set<String>,
        timeout: TimeInterval = 60
    ) async throws -> (summary: MailMessageSummary, mailboxPath: String) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for account in syncAccounts {
                _ = try? await AppleScriptBridge.run(
                    "tell application \"Mail\" to synchronize with account \(AppleScriptBridge.literal(account))",
                    permission: .automationMail,
                    appName: AppleScriptMailService.appName,
                    timeout: 15
                )
            }
            for mailboxPath in mailboxPaths {
                let listing = try await service.search(
                    MailSearchQuery(text: needle, field: .subject, mailboxPath: mailboxPath, limit: 10)
                )
                if let hit = listing.messages.first(where: { !excludingIds.contains($0.id) }) {
                    return (hit, mailboxPath)
                }
            }
            try await Task.sleep(nanoseconds: 3_000_000_000)
        }
        Issue.record("Timed out waiting for message matching `\(needle)` in \(mailboxPaths.joined(separator: ", "))")
        throw CancellationError()
    }
}
