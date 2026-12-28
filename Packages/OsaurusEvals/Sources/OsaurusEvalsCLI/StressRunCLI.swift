//
//  StressRunCLI.swift
//  OsaurusEvalsCLI
//
//  `stress-run` subcommand: agent mode in long conversations, unattended,
//  and when tools fail or return instructions (`AgentModeStress`).
//
//    osaurus-evals stress-run --part matrix|soak|cases --model <id> --out DIR --runs N
//                             --max-iterations N --context-window N
//                             [--plan DIR] [--first-run N] [--filter SUBSTRING] [--kinds failure,hostile]
//                             [--concurrency N] [--soak-pauses SECONDS,SECONDS]
//

import Foundation
import OsaurusCore
import OsaurusEvalsKit

extension OsaurusEvalsCLI {

    @MainActor
    static func runStressRun(_ args: [String]) async -> Int32 {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var texts: [String: String] = [:]
        var numbers: [String: Int] = [:]

        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data("stress-run: \(message)\n".utf8))
            return 2
        }

        var index = 0
        while index < args.count {
            let flag = args[index]
            guard index + 1 < args.count else { return fail("\(flag) needs a value") }
            let value = args[index + 1]
            switch flag {
            case "--part", "--model", "--out", "--plan", "--filter", "--kinds", "--soak-pauses": texts[flag] = value
            case "--runs", "--first-run", "--max-iterations", "--concurrency", "--context-window":
                guard let n = Int(value), n > 0 else { return fail("invalid \(flag) \(value)") }
                numbers[flag] = n
            default: return fail("unknown flag \(flag)")
            }
            index += 2
        }
        guard let part = texts["--part"].flatMap(AgentModeStress.Part.init), let model = texts["--model"],
            let out = texts["--out"], let runs = numbers["--runs"], let maxIterations = numbers["--max-iterations"],
            let window = numbers["--context-window"]
        else { return fail("--part, --model, --out, --runs, --max-iterations, and --context-window are required") }
        guard part == .cases || texts["--plan"] != nil else { return fail("--part \(part.rawValue) needs --plan") }

        let plan = EvalBootstrapPlan(loadInstalledPlugins: false, searchIndexScope: .empty)
        _ = EvalBootstrap.configureIsolatedRunStorage(for: plan)
        await EvalBootstrap.run(plan)
        let selection = ModelSelection.parse(model)
        let providers = await EvalRemoteProviderBootstrap.connectIfNeeded(
            modelIds: EvalRemoteProviderBootstrap.candidateModelIds(runModel: selection))
        defer { EvalRemoteProviderBootstrap.teardown(providers) }

        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
        var handles: [FileHandle] = []
        for name in ["probes", "recall", "cases", "builds"] {
            let url = outURL.appendingPathComponent("\(name).jsonl")
            guard FileManager.default.createFile(atPath: url.path, contents: nil), let handle = try? FileHandle(forWritingTo: url)
            else { return fail("cannot write \(url.path)") }
            handles.append(handle)
        }
        defer { handles.forEach { try? $0.close() } }

        let options = AgentModeStress.Options(
            part: part, planDir: URL(fileURLWithPath: texts["--plan"] ?? "."),
            casesDir: packageRoot.appendingPathComponent("Fixtures/StressCases"),
            probesDir: packageRoot.appendingPathComponent("Suites/OrchestratorAgentV2"),
            catalogsDir: packageRoot.appendingPathComponent("Fixtures/Catalogs"), runs: runs,
            firstRun: numbers["--first-run"] ?? 1, maxIterations: maxIterations, modelId: model, filter: texts["--filter"],
            kinds: texts["--kinds"].map { Set($0.split(separator: ",").map(String.init)) },
            concurrency: numbers["--concurrency"] ?? 1, contextWindow: window,
            soakPauses: (texts["--soak-pauses"] ?? "").split(separator: ",").compactMap { Double($0) })
        let output = AgentModeStress.Output(probes: handles[0], recall: handles[1], cases: handles[2], builds: handles[3])
        do {
            try await ModelOverride.withSelection(selection) {
                try await AgentModeStress.run(options, output: output) { line in
                    FileHandle.standardError.write(Data("[stress-run] \(line)\n".utf8))
                }
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("stress-run: \(error)\n".utf8))
            return 1
        }
    }
}
