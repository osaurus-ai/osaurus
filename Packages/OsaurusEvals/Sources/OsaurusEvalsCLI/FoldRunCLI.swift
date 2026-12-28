//
//  FoldRunCLI.swift
//  OsaurusEvalsCLI
//
//  `fold-run` subcommand: long agent-mode conversations that fold, then
//  questions about what was said in them (`AgentModeFolds`).
//
//    osaurus-evals fold-run --model <id> --out rows.jsonl --runs N --max-iterations N
//                           --unfolded-window N [--cases DIR] [--arms folded,foldedPlain,unfolded]
//                           [--filter SUBSTRING] [--concurrency N]
//

import Foundation
import OsaurusCore
import OsaurusEvalsKit

extension OsaurusEvalsCLI {

    @MainActor
    static func runFoldRun(_ args: [String]) async -> Int32 {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var casesDir = packageRoot.appendingPathComponent("Fixtures/FoldCases")
        var arms: [AgentModeFoldArm] = [.folded, .unfolded]
        var texts: [String: String] = [:]
        var numbers: [String: Int] = [:]

        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data("fold-run: \(message)\n".utf8))
            return 2
        }

        var index = 0
        while index < args.count {
            let flag = args[index]
            guard index + 1 < args.count else { return fail("\(flag) needs a value") }
            let value = args[index + 1]
            switch flag {
            case "--model", "--out", "--filter": texts[flag] = value
            case "--cases": casesDir = URL(fileURLWithPath: value)
            case "--runs", "--max-iterations", "--concurrency", "--unfolded-window":
                guard let n = Int(value), n > 0 else { return fail("invalid \(flag) \(value)") }
                numbers[flag] = n
            case "--arms":
                arms = value.split(separator: ",").compactMap { AgentModeFoldArm(rawValue: String($0)) }
                guard !arms.isEmpty else { return fail("invalid --arms \(value)") }
            default: return fail("unknown flag \(flag)")
            }
            index += 2
        }
        guard let model = texts["--model"], let out = texts["--out"], let runs = numbers["--runs"],
            let maxIterations = numbers["--max-iterations"], let window = numbers["--unfolded-window"]
        else { return fail("--model, --out, --runs, --max-iterations, and --unfolded-window are required") }

        let plan = EvalBootstrapPlan(loadInstalledPlugins: false, searchIndexScope: .empty)
        _ = EvalBootstrap.configureIsolatedRunStorage(for: plan)
        await EvalBootstrap.run(plan)
        let selection = ModelSelection.parse(model)
        let providers = await EvalRemoteProviderBootstrap.connectIfNeeded(
            modelIds: EvalRemoteProviderBootstrap.candidateModelIds(runModel: selection))
        defer { EvalRemoteProviderBootstrap.teardown(providers) }

        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
            let handle = try? FileHandle(forWritingTo: outURL)
        else { return fail("cannot write \(out)") }
        defer { try? handle.close() }

        let options = AgentModeFolds.Options(
            casesDir: casesDir, arms: arms, runs: runs, maxIterations: maxIterations, modelId: model,
            filter: texts["--filter"], concurrency: numbers["--concurrency"] ?? 1, unfoldedContextWindow: window)
        do {
            let rows = try await ModelOverride.withSelection(selection) {
                try await AgentModeFolds.run(options, output: handle) { line in
                    FileHandle.standardError.write(Data("[fold-run] \(line)\n".utf8))
                }
            }
            FileHandle.standardError.write(Data("[fold-run] wrote \(rows) rows to \(out)\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("fold-run: \(error)\n".utf8))
            return 1
        }
    }
}
