//
//  ArmRunCLI.swift
//  osaurus-evals
//
//  `arm-run` subcommand: runs the agent-mode arms (router, native-all, and
//  gateway) over the OrchestratorAgent dev cases and writes one JSON line
//  per case, catalog, arm, and run.
//
//    osaurus-evals arm-run --model <id> --out rows.jsonl --runs N --max-iterations N
//        [--suite dir,dir] [--catalogs Fixtures/Catalogs]
//        [--catalog small,medium,large] [--arms router,nativeAll,gateway]
//        [--hot-set name,name] [--hot-arm-set name,name] [--concurrency N] [--filter <case id substring>]
//        [--with-builtin-skills] [--heldout]
//
//  The default suites are the v2 dev cases and the missing-input cases. A
//  suite without a slash is a folder under Suites. Skills that ship with the
//  app stay out of the gateway's index unless `--with-builtin-skills` is
//  given, so that every arm exposes the same capabilities.
//
//  `--hot-set` promotes entries in the gateway arm, `--hot-arm-set` in the
//  gatewayHot arm, which runs only when `--arms` names it.
//
//  `--runs`, `--max-iterations`, and the hot sets come from
//  Config/agent-mode.json; the lane scripts read them there. `--heldout` reads the cases from
//  OSAURUS_EVALS_HELDOUT_DIR and writes only `AgentModeAggregate` counts to
//  --out: no rows, case ids, or text, and progress lines name no case.
//

import Foundation
import OsaurusCore
import OsaurusEvalsKit

extension OsaurusEvalsCLI {

    @MainActor
    static func runArmRun(_ args: [String]) async -> Int32 {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let suitesRoot = packageRoot.appendingPathComponent("Suites")
        var suites = ["OrchestratorAgentV2", "OrchestratorAgentMissingInput"].map { suitesRoot.appendingPathComponent($0) }
        var catalogsDir = packageRoot.appendingPathComponent("Fixtures/Catalogs")
        var catalogs = ["small", "medium", "large"]
        var arms: [AgentModeArm] = [.router, .nativeAll, .gateway]
        var model: String?
        var out: String?
        var filter: String?
        var runs: Int?
        var maxIterations: Int?
        var hotSet: [String] = []
        var hotArmSet: [String] = []
        var concurrency = 1

        func fail(_ message: String) -> Int32 {
            FileHandle.standardError.write(Data("arm-run: \(message)\n".utf8))
            return 2
        }

        var heldOut = false
        var builtInSkills = false
        var index = 0
        while index < args.count {
            let flag = args[index]
            if flag == "--heldout" {
                heldOut = true
                index += 1
                continue
            }
            if flag == "--with-builtin-skills" {
                builtInSkills = true
                index += 1
                continue
            }
            guard index + 1 < args.count else { return fail("\(flag) needs a value") }
            let value = args[index + 1]
            switch flag {
            case "--model": model = value
            case "--out": out = value
            case "--suite":
                suites = value.split(separator: ",").map {
                    $0.contains("/") ? URL(fileURLWithPath: String($0)) : suitesRoot.appendingPathComponent(String($0))
                }
            case "--catalogs": catalogsDir = URL(fileURLWithPath: value)
            case "--catalog": catalogs = value.split(separator: ",").map(String.init)
            case "--filter": filter = value
            case "--hot-set": hotSet = value.split(separator: ",").map(String.init)
            case "--hot-arm-set": hotArmSet = value.split(separator: ",").map(String.init)
            case "--concurrency":
                guard let n = Int(value), n > 0 else { return fail("invalid --concurrency \(value)") }
                concurrency = n
            case "--runs":
                guard let n = Int(value), n > 0 else { return fail("invalid --runs \(value)") }
                runs = n
            case "--max-iterations":
                guard let n = Int(value), n > 0 else { return fail("invalid --max-iterations \(value)") }
                maxIterations = n
            case "--arms":
                let parsed = value.split(separator: ",").compactMap { AgentModeArm(rawValue: String($0)) }
                guard !parsed.isEmpty else { return fail("invalid --arms \(value)") }
                arms = parsed
            default:
                return fail("unknown flag \(flag)")
            }
            index += 2
        }
        guard let model, let out, let runs, let maxIterations else {
            return fail("--model, --out, --runs, and --max-iterations are required")
        }
        if heldOut {
            guard filter == nil else { return fail("--heldout takes no --filter") }
            guard let dir = ProcessInfo.processInfo.environment["OSAURUS_EVALS_HELDOUT_DIR"], !dir.isEmpty else {
                return fail("--heldout needs OSAURUS_EVALS_HELDOUT_DIR")
            }
            suites = [URL(fileURLWithPath: dir)]
        }
        if arms.contains(.gatewayHot), hotArmSet.isEmpty { return fail("the gatewayHot arm needs --hot-arm-set") }

        let bootstrapPlan = EvalBootstrapPlan(loadInstalledPlugins: false, searchIndexScope: .empty)
        _ = EvalBootstrap.configureIsolatedRunStorage(for: bootstrapPlan)
        await EvalBootstrap.run(bootstrapPlan)
        let selection = ModelSelection.parse(model)
        let ephemeralProviderIds = await EvalRemoteProviderBootstrap.connectIfNeeded(
            modelIds: EvalRemoteProviderBootstrap.candidateModelIds(runModel: selection))
        defer { EvalRemoteProviderBootstrap.teardown(ephemeralProviderIds) }

        let outURL = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(
            at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: outURL.path, contents: nil),
            let handle = try? FileHandle(forWritingTo: outURL)
        else { return fail("cannot write \(out)") }
        defer { try? handle.close() }

        let options = AgentModeArms.Options(
            suiteDirs: suites, catalogsDir: catalogsDir, catalogs: catalogs, arms: arms, runs: runs,
            maxIterations: maxIterations, modelId: model, filter: filter, hotSet: hotSet,
            builtInSkills: builtInSkills, hotArmSet: hotArmSet, concurrency: concurrency)
        do {
            let rows = try await ModelOverride.withSelection(selection) {
                try await AgentModeArms.run(options, heldOut: heldOut, output: handle) { line in
                    FileHandle.standardError.write(Data("[arm-run] \(line)\n".utf8))
                }
            }
            let written = heldOut ? "held-out aggregates over \(rows) runs" : "\(rows) rows"
            FileHandle.standardError.write(Data("[arm-run] wrote \(written) to \(out)\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("arm-run: \(error)\n".utf8))
            return 1
        }
    }
}
