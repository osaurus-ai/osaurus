//
//  BrowserWebKitEval.swift
//  OsaurusCore — Native Browser Use
//
//  The real-WebKit lane of the BrowserUse evals: the child model drives a
//  real `BrowserSession` (through the production `BrowserToolExecutor`)
//  against local HTML fixtures served on loopback, and the case is scored
//  by reading page state back with script probes. Runs on a throwaway
//  profile and session catalog so nothing touches the user's browser data.
//

import Foundation

/// What a real-WebKit browser_use eval run produced.
public struct BrowserWebKitEvalRun: Sendable {
    public let transcript: SubagentJobTranscript
    /// Probe expression → its string value in the page after the run.
    public let probes: [String: String]
    /// Tool verbs (`navigate`, `click`, …) in call order.
    public let verbs: [String]
    /// Address of the page the run ended on.
    public let finalURL: String?
    /// Names of the files the run saved.
    public let downloads: [String]
}

/// WebKit did not answer in this process (no window server, sandboxed
/// host, …). The lane reports the case as skipped.
public struct BrowserWebKitUnavailable: Error, CustomStringConvertible {
    public let description: String
}

extension SubagentJobEvaluator {
    /// Run `browser_use` for `goal` against real WebKit. `{base}` in the goal
    /// is replaced with the fixture server's address (ending in `/`).
    /// Confirmations are approved and hand-offs report the user as done, as a
    /// present user would.
    @MainActor
    public static func runBrowserUseWebKit(
        goal: String,
        modelId: String,
        maxSteps: Int,
        fixturesRoot: URL,
        probes: [String]
    ) async throws -> BrowserWebKitEvalRun {
        let server = try BrowserFixtureServer(root: fixturesRoot)
        let base = try await server.start()
        defer { server.stop() }

        let catalogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osaurus-browser-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: catalogDir, withIntermediateDirectories: true)
        let previousCatalog = BrowserSessionCatalog.overrideDirectory
        BrowserSessionCatalog.overrideDirectory = catalogDir
        BrowserSessionCatalog.resetCacheForTests()
        let previousDownloads = BrowserSession.downloadsDirectory
        BrowserSession.downloadsDirectory = catalogDir.appendingPathComponent("Downloads", isDirectory: true)

        let agentId = UUID()
        let executor = BrowserToolExecutor(
            agentId: agentId,
            toolCallId: "browser-webkit-eval-\(UUID().uuidString)",
            gate: BrowserGate(policy: .defaultPolicy),
            confirm: { _ in true },
            askUser: { _ in .completed }
        )
        let session = BrowserSessionManager.shared.session(for: agentId)
        BrowserSessionManager.shared.beginRun(for: agentId)

        func cleanup() async {
            await executor.finish()
            BrowserSessionManager.shared.endRun(for: agentId)
            await BrowserSessionManager.shared.resetSession(for: agentId)
            BrowserSessionCatalog.flushWritesForTests()
            BrowserSessionCatalog.overrideDirectory = previousCatalog
            BrowserSessionCatalog.resetCacheForTests()
            BrowserSession.downloadsDirectory = previousDownloads
            try? FileManager.default.removeItem(at: catalogDir)
        }

        let alive = await firstWithin(seconds: 15) { @MainActor in
            await session.evaluateJavaScript("1 + 1").result != nil
        }
        guard alive == true else {
            await cleanup()
            throw BrowserWebKitUnavailable(description: "WebKit did not evaluate a script within 15 seconds")
        }

        let verbs = VerbLog()
        let transcript = await runBrowserUse(
            goal: goal.replacingOccurrences(of: "{base}", with: base.absoluteString),
            modelId: modelId,
            maxSteps: maxSteps,
            execute: { name, argsJSON in
                verbs.append(String(name.dropFirst("browser_".count)))
                return await executor.execute(name: name, argumentsJSON: argsJSON)
            }
        )

        var values: [String: String] = [:]
        for probe in probes {
            let (result, error) = await session.evaluateJavaScript(probe)
            values[probe] = error.map { "error: \($0)" } ?? Self.probeString(result)
        }
        let finalURL = session.liveWebView?.url?.absoluteString
        let downloads = executor.downloads.map { ($0 as NSString).lastPathComponent }
        await cleanup()
        return BrowserWebKitEvalRun(
            transcript: transcript,
            probes: values,
            verbs: verbs.all,
            finalURL: finalURL,
            downloads: downloads
        )
    }

    private static func probeString(_ value: Any?) -> String {
        switch value {
        case let string as String: return string
        case let number as NSNumber: return number.stringValue
        case nil: return ""
        default: return String(describing: value!)
        }
    }

    /// The body's value, or nil when it hasn't answered in time. A hung body
    /// is left running; the caller only needs to stop waiting for it.
    private static func firstWithin<T: Sendable>(
        seconds: Double,
        _ body: @escaping @Sendable () async -> T
    ) async -> T? {
        let once = ResumeOnce()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            Task {
                let value = await body()
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }
}

private final class VerbLog: @unchecked Sendable {
    private let lock = NSLock()
    private var verbs: [String] = []

    func append(_ verb: String) {
        lock.lock()
        defer { lock.unlock() }
        verbs.append(verb)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return verbs
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
