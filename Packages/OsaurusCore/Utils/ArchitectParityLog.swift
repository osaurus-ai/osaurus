//
//  ArchitectParityLog.swift
//  osaurus
//
//  What the Mac shows while building a workflow, one line per moment, so the iPhone's own trail
//  (`ArchitectParityLog` there, pulled by `tmp/collect-architect-parity.sh`) can be laid beside it and any
//  difference read off: a question the Architect asked, the draft record sent to the phone (phase, steps,
//  blockers, save proposal), the Set Up wizard opening, an Edit Step save. Debug builds only, to
//  `tmp/architect-parity.log` in the checkout; release builds write nothing. Never a key's value.
//

import Foundation

enum ArchitectParityLog {
    #if DEBUG
        /// `<checkout>/tmp/architect-parity.log`: …/Packages/OsaurusCore/Utils/ArchitectParityLog.swift, four up.
        static let fileURL: URL = {
            let root = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()  // Utils
                .deletingLastPathComponent()  // OsaurusCore
                .deletingLastPathComponent()  // Packages
                .deletingLastPathComponent()  // checkout
            let url = root.appendingPathComponent("tmp", isDirectory: true)
                .appendingPathComponent("architect-parity.log")
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return url
        }()

        /// Off the caller's thread, the main one included: a write never waits on the disk there.
        private static let queue = DispatchQueue(label: "ai.osaurus.architect-parity-log", qos: .utility)
    #endif

    /// One line: `<ISO time> mac <event> key=value …`. `event` is shared with the phone's lines (`question`,
    /// `draft`, `setup`, `step-edit`), so the two trails sort into one.
    static func write(_ event: String, _ fields: [(String, Any?)] = []) {
        #if DEBUG
            let now = Date()
            let detail = fields.compactMap { key, value in value.map { "\(key)=\(describe($0))" } }
                .joined(separator: " ")
            queue.async {
                let stamp = ISO8601DateFormatter()
                stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                let line = "\(stamp.string(from: now)) mac \(event) \(detail)\n"
                guard let data = line.data(using: .utf8) else { return }
                if let handle = try? FileHandle(forWritingTo: fileURL) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                } else {
                    try? data.write(to: fileURL)
                }
            }
        #endif
    }

    /// A value on one line: quoted text with its newlines shown, lists joined.
    private static func describe(_ value: Any) -> String {
        switch value {
        case let text as String:
            let flat = text.replacingOccurrences(of: "\n", with: "\\n")
            return "\"\(flat.count > 160 ? String(flat.prefix(160)) + "…" : flat)\""
        case let list as [String]:
            return "[" + list.map(describe).joined(separator: ", ") + "]"
        default:
            return "\(value)"
        }
    }
}
