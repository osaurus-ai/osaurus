//
//  SignalReplayCLI.swift
//  osaurus-evals
//
//  `signal-replay` subcommand: loads one local model, replays the
//  OrchestratorAgent dev cases through the local probability probes, and
//  writes one JSON line per case, catalog, and framing.
//
//    osaurus-evals signal-replay --model <local id> --out rows.jsonl
//        [--suite Suites/OrchestratorAgentV2] [--catalogs Fixtures/Catalogs]
//        [--framing Fixtures/SignalReplay/framing.json]
//        [--catalog small,medium,large] [--framings gateway,nativeAll]
//        [--filter <case id substring>] [--embeddings-only]
//
//  `--embeddings-only` loads no chat model: every probe reading is missing,
//  and only the embedding ranking is recorded, against the last user message
//  instead of a query the chat model wrote.
//

import Darwin
import Foundation
import OsaurusCore
import OsaurusEvalsKit

extension OsaurusEvalsCLI {

    @MainActor
    static func runSignalReplay(_ args: [String]) async -> Int32 {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var suite = packageRoot.appendingPathComponent("Suites/OrchestratorAgentV2")
        var catalogsDir = packageRoot.appendingPathComponent("Fixtures/Catalogs")
        var framingFile = packageRoot.appendingPathComponent("Fixtures/SignalReplay/framing.json")
        var catalogs = ["small", "medium", "large"]
        var framings = SignalReplayFramingKind.allCases
        var model: String?
        var out: String?
        var filter: String?

        var embeddingsOnly = false

        var index = 0
        while index < args.count {
            let flag = args[index]
            if flag == "--embeddings-only" {
                embeddingsOnly = true
                index += 1
                continue
            }
            guard index + 1 < args.count else {
                FileHandle.standardError.write(Data("signal-replay: \(flag) needs a value\n".utf8))
                return 2
            }
            let value = args[index + 1]
            switch flag {
            case "--model": model = value
            case "--out": out = value
            case "--suite": suite = URL(fileURLWithPath: value)
            case "--catalogs": catalogsDir = URL(fileURLWithPath: value)
            case "--framing": framingFile = URL(fileURLWithPath: value)
            case "--catalog": catalogs = value.split(separator: ",").map(String.init)
            case "--filter": filter = value
            case "--framings":
                let parsed = value.split(separator: ",").compactMap { SignalReplayFramingKind(rawValue: String($0)) }
                guard !parsed.isEmpty else {
                    FileHandle.standardError.write(Data("signal-replay: invalid --framings \(value)\n".utf8))
                    return 2
                }
                framings = parsed
            default:
                FileHandle.standardError.write(Data("signal-replay: unknown flag \(flag)\n".utf8))
                return 2
            }
            index += 2
        }
        guard let model, let out else {
            FileHandle.standardError.write(Data("signal-replay: --model and --out are required\n".utf8))
            return 2
        }

        let bootstrapPlan = EvalBootstrapPlan(loadInstalledPlugins: false, searchIndexScope: .empty)
        _ = EvalBootstrap.configureIsolatedRunStorage(for: bootstrapPlan)
        await EvalBootstrap.run(bootstrapPlan)

        do {
            if !embeddingsOnly { try await ModelRuntime.preloadForProbe(modelName: model) }
        } catch {
            FileHandle.standardError.write(Data("signal-replay: could not load \(model): \(error)\n".utf8))
            return 1
        }

        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
            let handle = try? FileHandle(forWritingTo: outURL)
        else {
            FileHandle.standardError.write(Data("signal-replay: cannot write \(out)\n".utf8))
            return 2
        }
        defer { try? handle.close() }

        let provider: any ModelSignalProvider =
            embeddingsOnly
            ? UnavailableModelSignalProvider(reason: "not probed: --embeddings-only") : LocalProbeModelSignalProvider()
        let writeQuery: @Sendable (SignalPrompt, Int) async -> SignalReading<String> = { prompt, maxTokens in
            await LocalProbeModelSignalProvider.writeText(prompt, maxTokens: maxTokens)
        }
        let options = SignalReplay.Options(
            suiteDir: suite, catalogsDir: catalogsDir, framingFile: framingFile, catalogs: catalogs,
            framings: framings, modelId: model, filter: filter)
        do {
            let rows = try await SignalReplay.run(
                options, provider: provider,
                queryWriter: embeddingsOnly ? nil : writeQuery,
                output: handle
            ) { line in
                FileHandle.standardError.write(Data("[signal-replay] \(line)\n".utf8))
            }
            FileHandle.standardError.write(Data("[signal-replay] wrote \(rows) rows to \(out)\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("signal-replay: \(error)\n".utf8))
            return 1
        }
    }
}
