//
//  EvalServeCLI.swift
//  osaurus-evals
//
//  `serve` subcommand — hosts the in-process `OsaurusServer` on a fixed
//  loopback port inside the same hermetic run storage every eval process
//  gets, so an external harness (Pi via `scripts/evals/pi-harness-runner.mjs`)
//  talks to exactly the build, model store, and runtime settings the
//  in-process `agent_loop` lane uses — without launching or touching the
//  user's installed app or `~/.osaurus`.
//
//    osaurus-evals serve [--port 1347] [--model <provider/name>]
//
//  `--model` only matters for remote ids (e.g. `xai/grok-4.3`): it connects
//  the ephemeral env-keyed provider so the served `/v1/models` lists it.
//  Local models load lazily on the first request. Runs until SIGINT/SIGTERM.
//

import Darwin
import Foundation
import OsaurusCore
import OsaurusEvalsKit

extension OsaurusEvalsCLI {

    @MainActor
    static func runServe(_ args: [String]) async -> Int32 {
        LocalRuntimeBootstrap.registerBackends()

        var port = 1347
        var model: String?
        var index = 0
        while index < args.count {
            let flag = args[index]
            guard index + 1 < args.count else {
                FileHandle.standardError.write(Data("serve: \(flag) needs a value\n".utf8))
                return 2
            }
            let value = args[index + 1]
            switch flag {
            case "--port":
                guard let parsed = Int(value), parsed > 0 else {
                    FileHandle.standardError.write(Data("serve: invalid --port \(value)\n".utf8))
                    return 2
                }
                port = parsed
            case "--model":
                model = value
            default:
                FileHandle.standardError.write(Data("serve: unknown flag \(flag)\n".utf8))
                return 2
            }
            index += 2
        }

        let bootstrapPlan = EvalBootstrapPlan(loadInstalledPlugins: false, searchIndexScope: .empty)
        _ = EvalBootstrap.configureIsolatedRunStorage(for: bootstrapPlan)
        await EvalBootstrap.run(bootstrapPlan)
        let ephemeralProviderIds = await EvalRemoteProviderBootstrap.connectIfNeeded(
            modelIds: model.map { [$0] } ?? []
        )
        // Remote models are off the served catalog until exposed, and the
        // external harness looks the model up there before its first request.
        // The exposure lands in this run's isolated storage only.
        if let model, !ephemeralProviderIds.isEmpty {
            ModelExposureStore.shared.setExposed(true, id: model, kind: .remote)
        }

        let server = OsaurusServer()
        do {
            try await server.start(OsaurusServer.Config(host: "127.0.0.1", port: port, trustLoopback: true))
        } catch {
            FileHandle.standardError.write(Data("serve: failed to start on 127.0.0.1:\(port): \(error)\n".utf8))
            EvalRemoteProviderBootstrap.teardown(ephemeralProviderIds)
            return 1
        }
        let boundPort = await server.boundPort() ?? port
        FileHandle.standardError.write(
            Data("[evals] serve: listening on http://127.0.0.1:\(boundPort)/v1\n".utf8)
        )

        await waitForTerminationSignal()
        FileHandle.standardError.write(Data("[evals] serve: shutting down\n".utf8))
        _ = await server.stop()
        EvalRemoteProviderBootstrap.teardown(ephemeralProviderIds)
        return 0
    }

    private static func waitForTerminationSignal() async {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = ResumeOnce()
            let sources = [SIGINT, SIGTERM].map { DispatchSource.makeSignalSource(signal: $0, queue: .main) }
            for source in sources {
                source.setEventHandler {
                    guard resumed.claim() else { return }
                    sources.forEach { $0.cancel() }
                    continuation.resume()
                }
                source.resume()
            }
        }
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private var claimed = false
    private let lock = NSLock()

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
