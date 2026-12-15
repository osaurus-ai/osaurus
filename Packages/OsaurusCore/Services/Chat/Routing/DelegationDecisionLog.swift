//
//  DelegationDecisionLog.swift
//  osaurus
//
//  Answered Confirm Before Delegating cards, one JSON line each, in
//  `~/.osaurus/training/delegation-decisions.jsonl`. Saved only when Save
//  My Decisions is on, readable only by the user, and never read or
//  uploaded by Osaurus. Each line keeps the request, a few prior turns as
//  text, and the roster as offered rather than the rendered system prompt,
//  so an example can be rebuilt against whatever the prompt is later.
//

import Foundation

actor DelegationDecisionLog {
    static let shared = DelegationDecisionLog()

    static let schemaVersion = 1
    /// Prior turns kept per line, and the characters kept per turn.
    static let historyTurnLimit = 6
    static let historyTextLimit = 2000

    struct Call: Codable, Sendable, Equatable {
        let workflow: String
        let input: JSONValue

        init(_ proposal: DelegationReview.Proposal) {
            workflow = proposal.workflow
            input = proposal.input
        }
    }

    struct Entry: Codable, Sendable {
        let v: Int
        let id: UUID
        let at: Date
        let app: String
        let model: String?
        let request: String?
        let history: [DelegationReview.HistoryLine]
        let roster: [DelegationReview.Target]
        let proposed: Call
        let decision: String
        let final: Call?
        let decisionMilliseconds: Int

        enum CodingKeys: String, CodingKey {
            case v, id, at, app, model, request, history, roster, proposed, decision, final
            case decisionMilliseconds = "decision_ms"
        }

        init(
            request: DelegationReview.Request, decision: DelegationReview.Decision,
            history: [DelegationReview.HistoryLine], model: String?, decisionMilliseconds: Int,
            id: UUID = UUID(), at: Date = Date()
        ) {
            v = DelegationDecisionLog.schemaVersion
            self.id = id
            self.at = at
            app = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
            self.model = model
            self.request = request.userRequest
            self.history = history
            roster = request.roster
            proposed = Call(request.proposal)
            self.decision = decision.logValue
            switch decision {
            case .run: final = Call(request.proposal)
            case .edited(let edited): final = Call(edited)
            case .declined: final = nil
            }
            self.decisionMilliseconds = decisionMilliseconds
        }
    }

    private let file: @Sendable () -> URL

    init(file: @escaping @Sendable () -> URL = { OsaurusPaths.delegationDecisionsFile() }) {
        self.file = file
    }

    /// One JSON line for `entry`.
    static func line(for entry: Entry) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(entry)
        data.append(0x0A)
        return data
    }

    func append(_ entry: Entry) {
        let url = file()
        do {
            let data = try Self.line(for: entry)
            let fm = FileManager.default
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: url.path) {
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            print("[DelegationDecisionLog] could not save a decision: \(error.localizedDescription)")
        }
        NotificationCenter.default.post(name: .delegationDecisionsChanged, object: nil)
    }

    func deleteAll() {
        try? FileManager.default.removeItem(at: file())
        NotificationCenter.default.post(name: .delegationDecisionsChanged, object: nil)
    }

    /// Saved decisions, one per line.
    nonisolated static func count(in url: URL = OsaurusPaths.delegationDecisionsFile()) -> Int {
        guard let data = try? Data(contentsOf: url) else { return 0 }
        return data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
    }

    /// The chat's turns before the current request, as capped text.
    @MainActor
    static func history(from turns: [ChatTurn]) -> [DelegationReview.HistoryLine] {
        var lines: [DelegationReview.HistoryLine] = []
        var droppedRequest = false
        for turn in turns.reversed() {
            guard turn.role == .user || turn.role == .assistant else { continue }
            let text = turn.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if turn.role == .user, !droppedRequest {
                droppedRequest = true
                continue
            }
            guard droppedRequest else { continue }
            lines.append(.init(role: turn.role.rawValue, text: String(text.prefix(historyTextLimit))))
            if lines.count == historyTurnLimit { break }
        }
        return lines.reversed()
    }
}

extension Notification.Name {
    static let delegationDecisionsChanged = Notification.Name("osaurus.delegationDecisionsChanged")
}
