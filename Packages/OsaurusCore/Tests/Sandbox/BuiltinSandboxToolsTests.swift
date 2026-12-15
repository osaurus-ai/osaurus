import Combine
import Containerization
import Foundation
import Testing

@testable import OsaurusCore

/// Extract the `result` dict from a `ToolEnvelope.success` JSON output.
/// The sandbox tool suite asserts success-path payloads field-by-field,
/// so flatten to the old shape locally rather than threading envelope
/// access through every assertion.
private func successPayload(_ raw: String) throws -> [String: Any] {
    try #require(ToolEnvelope.successPayload(raw) as? [String: Any])
}

/// Extract the failure envelope fields for assertion on the failure path.
private func failurePayload(_ raw: String) throws -> [String: Any] {
    let data = try #require(raw.data(using: .utf8))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

/// The whole envelope (success or failure) as a dictionary — for
/// top-level fields like `warnings`.
private func parseEnvelope(_ raw: String) -> [String: Any] {
    guard let data = raw.data(using: .utf8),
        let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { return [:] }
    return dict
}

@Suite(.serialized)
struct BuiltinSandboxToolsTests {
    @Test @MainActor
    func sandboxPipInstall_bootstrapsPythonAndReturnsInstalledOnSuccess() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [.init(stdout: "installed ok", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"pip","packages":["flask","pytest"]}"#
            )
        }

        let payload = try successPayload(output)
        let installed = try #require(payload["installed"] as? [String])
        #expect(installed == ["flask", "pytest"])
        #expect(payload["manager"] as? String == "pip")
        #expect(payload["requested"] == nil)
        #expect(payload["exit_code"] as? Int == 0)
        // First-attempt success — no recovery retry happened.
        #expect(payload["retried"] == nil)
        // Trim: the verbose installer log is dropped on success — the model
        // gets the `installed` list + a one-line summary, not the raw output.
        #expect(payload["output"] == nil)
        #expect((payload["summary"] as? String)?.contains("flask") == true)

        let calls = await runner.calls
        #expect(calls.count == 2)
        #expect(calls[0] == .root("test -x /usr/bin/python3"))
        guard case .agent(_, let command) = calls[1] else {
            Issue.record("Expected agent install call")
            return
        }
        #expect(command.contains("/usr/bin/python3 -m venv"))
        #expect(command.contains(".venv/bin/python3"))
        #expect(command.contains("-m pip install"))
        // Hardening flags: silence pip's version warning and refuse to
        // block on a credential prompt for private indexes.
        #expect(command.contains("--disable-pip-version-check"))
        #expect(command.contains("--no-input"))
        #expect(command.contains("'flask' 'pytest'"))
    }

    @Test @MainActor
    func sandboxInstall_compactDescriptionSeparatesGuessedAliases() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        try await withRegisteredSandboxTools(runner: runner) {
            let full = try #require(
                ToolRegistry.shared.specs(forTools: ["sandbox_install"]).first
            )
            let compact = SystemPromptComposer.compactBootstrapSpec(full)
            let description = compact.function.description ?? ""

            #expect(description.contains("exact package specifiers"))
            #expect(description.contains("guessed alternative names separately"))
            #expect(!description.contains("sandbox_exec"))
        }
    }

    @Test @MainActor
    func sandboxPipInstall_packageResolutionFailureIsNonRetryableAndComplete() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [
                .init(
                    stdout: "Collecting youtube-dl\n",
                    stderr:
                        "ERROR: Could not find a version that satisfies the requirement yt-dl\n"
                        + "ERROR: No matching distribution found for yt-dl\n",
                    exitCode: 1
                )
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON:
                    #"{"manager":"pip","packages":["youtube-dl","yt-dl"]}"#
            )
        }

        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "execution_error")
        #expect(payload["retryable"] as? Bool == false)
        #expect(payload["manager"] as? String == "pip")
        #expect(payload["requested"] as? [String] == ["youtube-dl", "yt-dl"])
        #expect(payload["retried"] as? Bool == false)
        #expect(payload["failure_class"] as? String == "package_resolution")
        #expect(payload["exit_code"] as? Int == 1)
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("Collecting youtube-dl\nERROR:"))
        #expect(message.contains("Do not retry this request unchanged"))
        #expect(message.contains("try guessed alternatives separately"))

        let calls = await runner.calls
        #expect(calls.count == 2, "root runtime probe + one install; deterministic failures do not retry")
    }

    @Test @MainActor
    func sandboxInstall_rejectsOptionInjectionBeforeExec() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON:
                    #"{"manager":"pip","packages":["--index-url=https://evil.example","flask"]}"#
            )
        }

        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        #expect(payload["field"] as? String == "packages")
        #expect((payload["message"] as? String ?? "").contains("starts with `-`"))
        #expect(payload["manager"] as? String == "pip")
        #expect(
            payload["requested"] as? [String]
                == ["--index-url=https://evil.example", "flask"]
        )
        #expect(payload["retried"] as? Bool == false)
        #expect(payload["failure_class"] as? String == "invalid_specifier")
        #expect(await runner.calls.isEmpty)
    }

    @Test @MainActor
    func sandboxInstall_networkDisabledFailsBeforeExec() async throws {
        // AgentStore/AgentManager read OsaurusPaths.overrideRoot; hold the storage lock (outside the sandbox
        // lock) so a storage-path suite can't flip the root between save and lookup (SandboxTestLock.swift).
        try await StoragePathsTestLock.shared.run { @MainActor in
            let agent = Agent(
                name: "Network Disabled \(UUID().uuidString.prefix(6))",
                autonomousExec: AutonomousExecConfig(
                    enabled: true,
                    pluginCreate: true,
                    sandboxNetworkEnabled: false
                )
            )
            AgentStore.save(agent)
            AgentManager.shared.refresh()
            defer {
                _ = AgentStore.delete(id: agent.id)
                AgentManager.shared.refresh()
            }

            let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
            let output = try await withRegisteredSandboxTools(runner: runner) {
                try await ChatExecutionContext.$currentAgentId.withValue(agent.id) {
                    try await ToolRegistry.shared.execute(
                        name: "sandbox_install",
                        argumentsJSON: #"{"manager":"pip","packages":["flask"]}"#
                    )
                }
            }

            let payload = try failurePayload(output)
            #expect(payload["kind"] as? String == "rejected")
            #expect((payload["message"] as? String ?? "").contains("network access is disabled"))
            #expect(payload["manager"] as? String == "pip")
            #expect(payload["requested"] as? [String] == ["flask"])
            #expect(payload["retried"] as? Bool == false)
            #expect(payload["failure_class"] as? String == "network_disabled")
            #expect(await runner.calls.isEmpty)
        }
    }

    @Test @MainActor
    func successfulInstallFlowsFromImmediateResultIntoNextTurnDynamicState() async throws {
        // AgentStore/AgentManager read OsaurusPaths.overrideRoot; hold the storage lock (outside the sandbox
        // lock) so a storage-path suite can't flip the root between save and lookup (SandboxTestLock.swift).
        try await StoragePathsTestLock.shared.run { @MainActor in
            let id = UUID()
            let agentName = SandboxAgentProvisioner.linuxName(for: id.uuidString)
            let runner = MockSandboxToolCommandRunner(
                rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
                agentResults: [.init(stdout: "installed", stderr: "", exitCode: 0)]
            )
            defer {
                SandboxPackageManifest.shared.clear(agentId: id.uuidString)
                _ = AgentStore.delete(id: id)
                AgentManager.shared.refresh()
            }

            let (output, nextTurn) = try await withRegisteredSandboxTools(
                runner: runner,
                agentId: id.uuidString,
                agentName: agentName
            ) {
                let output = try await ToolRegistry.shared.execute(
                    name: "sandbox_install",
                    argumentsJSON: #"{"manager":"pip","packages":["flask"]}"#
                )
                AgentStore.save(
                    Agent(
                        id: id,
                        name: "Install Context",
                        autonomousExec: AutonomousExecConfig(enabled: true)
                    )
                )
                AgentManager.shared.refresh()
                let nextTurn = await SystemPromptComposer.composeChatContext(
                    agentId: id,
                    executionMode: .sandbox(hostRead: nil),
                    model: "gpt-5",
                    query: "use the dependency"
                )
                return (output, nextTurn)
            }

            let immediate = try successPayload(output)
            #expect(immediate["installed"] as? [String] == ["flask"])
            #expect(immediate["exit_code"] as? Int == 0)
            #expect((immediate["summary"] as? String ?? "").contains("flask"))
            #expect(nextTurn.prompt.contains("Python (pip): flask"))
            #expect(!nextTurn.staticPrefix.contains("Python (pip): flask"))
            #expect(
                nextTurn.manifest.sections.contains {
                    $0.id == "sandboxState" && $0.cacheability == .dynamic
                }
            )
        }
    }

    @Test @MainActor
    func sandboxPipInstall_recoversFromReadTimeout() async throws {
        // First attempt fails with a transient read timeout. The harness
        // runs `pip cache purge` and retries. Second attempt succeeds.
        // Result envelope carries `retried: true`.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [
                // Attempt 1 — fails with the recoverable timeout signature.
                .init(
                    stdout: "",
                    stderr: "urllib3.exceptions.ReadTimeoutError: HTTPSConnectionPool timed out",
                    exitCode: 1
                ),
                // Cleanup — pip cache purge returns success.
                .init(stdout: "", stderr: "", exitCode: 0),
                // Attempt 2 — succeeds after cleanup.
                .init(stdout: "Successfully installed flask-3.0.0", stderr: "", exitCode: 0),
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"pip","packages":["flask"]}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["retried"] as? Bool == true)
        #expect(payload["exit_code"] as? Int == 0)

        let calls = await runner.calls
        #expect(calls.count == 4, "expected: root probe + install + cache purge + retry")
        // Cleanup call is the third one (index 2): `pip cache purge`.
        guard case .agent(_, let cleanupCmd) = calls[2] else {
            Issue.record("Expected agent cleanup call")
            return
        }
        #expect(cleanupCmd.contains("pip"))
        #expect(cleanupCmd.contains("cache purge"))
    }

    /// Cleanup-throws path: the install fails recoverably, but the
    /// recovery harness's own cleanup throws. The tool surfaces a
    /// structured failure envelope (with the `cleanup_failed` flag and
    /// the original first-attempt output) instead of letting the throw
    /// propagate and become a generic `execution_error` envelope.
    @Test @MainActor
    func sandboxPipInstall_surfacesCleanupErrorAsStructuredFailure() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [
                // Attempt 1 — recoverable failure.
                .init(
                    stdout: "",
                    stderr: "urllib3.exceptions.ReadTimeoutError: HTTPSConnectionPool timed out",
                    exitCode: 1
                )
                // (No second result needed — cleanup throws before
                //  attempt 2 fires.)
            ],
            // Throw on the second agent call (index 1) — that's the
            // cleanup `pip cache purge`. Index 0 is the install attempt.
            throwOnAgentCallIndex: 1
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"pip","packages":["flask"]}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "execution_error")
        // Critical: the structured `cleanup_failed` metadata flag rides
        // the failure envelope so callers can branch on it.
        #expect(payload["cleanup_failed"] as? Bool == true)
        #expect(payload["retried"] as? Bool == false)
        #expect(payload["manager"] as? String == "pip")
        #expect(payload["requested"] as? [String] == ["flask"])
        #expect(payload["failure_class"] as? String == "cleanup_failed")

        let message = payload["message"] as? String ?? ""
        #expect(message.contains("recovery cleanup also failed"))
        #expect(message.contains("First attempt output"))

        let calls = await runner.calls
        // root probe + attempt 1 + (throw) cleanup = 3 calls; no retry.
        #expect(calls.count == 3)
    }

    @Test @MainActor
    func sandboxPipInstall_returnsErrorWhenPythonMissing() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 1)],
            agentResults: []
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"pip","packages":["flask","pytest"]}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "unavailable")
        #expect(payload["message"] as? String == "python3 is not installed in the sandbox image")

        let calls = await runner.calls
        #expect(calls.count == 1)
        #expect(calls[0] == .root("test -x /usr/bin/python3"))
    }

    @Test @MainActor
    func sandboxNpmInstall_returnsFailureEnvelopeOnBadExit() async throws {
        // Non-recoverable failure (no idealTree / EEXIST signature) →
        // surface the failure verbatim, no retry. The npm tool now uses
        // `exec` (not `execAsAgent`) so the install result rides in
        // `execResults` rather than `agentResults`.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [],
            execResults: [.init(stdout: "", stderr: "npm: not found", exitCode: 127)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"npm","packages":["vite"]}"#
            )
        }

        // install-family failures surface the combined output + exit code
        // in the failure envelope `message` so the model can diagnose.
        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "execution_error")
        #expect(payload["retryable"] as? Bool == false)
        #expect(payload["failure_class"] as? String == "execution")
        #expect(payload["manager"] as? String == "npm")
        #expect(payload["requested"] as? [String] == ["vite"])
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("exit 127"))
        #expect(message.contains("npm: not found"))

        let calls = await runner.calls
        // Just the root probe + one install attempt — no retry because
        // "npm: not found" isn't in the recoverable signature list.
        #expect(calls.count == 2)
        #expect(calls[0] == .root("test -x /usr/bin/node && test -x /usr/bin/npm"))
    }

    @Test @MainActor
    func sandboxNpmInstall_bootstrapsPackageJsonAndUsesWorkdir() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [],
            execResults: [.init(stdout: "added 1 package", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"npm","packages":["express"]}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["exit_code"] as? Int == 0)
        #expect(payload["retried"] == nil)

        let calls = await runner.calls
        // root probe + one install attempt.
        #expect(calls.count == 2)
        guard case .exec(let user, let command, let env) = calls[1] else {
            Issue.record("expected install call to use exec (not execAsAgent)")
            return
        }
        #expect(user == "agent-test-agent")
        // Workdir, idempotent package.json bootstrap, no-network flags.
        #expect(command.contains(".osaurus/node_workspace"))
        #expect(command.contains("mkdir -p"))
        #expect(command.contains("[ -f package.json ] || npm init -y"))
        #expect(command.contains("ln -s"))
        #expect(command.contains("/node_modules"))
        #expect(command.contains("npm install"))
        #expect(command.contains("--no-audit"))
        #expect(command.contains("--no-fund"))
        #expect(command.contains("--no-update-notifier"))
        #expect(command.contains("express"))
        #expect(env["NODE_PATH"]?.hasSuffix("/.osaurus/node_workspace/node_modules") == true)
        // Regression guard: the install command must NOT start with an
        // outer `cd '<workdir>' && …` prepend. `SandboxManager.exec`
        // adds that prefix when its `cwd:` arg is non-nil, and on a
        // fresh agent home the workdir doesn't exist yet — so an outer
        // `cd` runs before our `mkdir -p` and the whole command fails
        // with `bash: line 1: cd: …: No such file or directory`. Our
        // mock mirrors that prepend (see `MockSandboxToolCommandRunner.exec`),
        // so this assertion catches the bug at unit-test time.
        #expect(
            !command.hasPrefix("cd "),
            "install command must own its own mkdir + cd; outer cd would run before mkdir on a fresh agent home"
        )
    }

    @Test @MainActor
    func sandboxNpmInstall_recoversFromIdealTreeError() async throws {
        // First attempt fails with the well-known "Tracker idealTree
        // already exists" message → harness wipes the lockfile + clears
        // npm cache, retries, succeeds. Result carries `retried: true`.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [],
            execResults: [
                // Attempt 1 — recoverable failure.
                .init(
                    stdout: "",
                    stderr: "npm error Tracker \"idealTree\" already exists\n",
                    exitCode: 1
                ),
                // Cleanup — wipe lockfile + cache clean.
                .init(stdout: "", stderr: "", exitCode: 0),
                // Attempt 2 — succeeds after cleanup.
                .init(stdout: "added 5 packages", stderr: "", exitCode: 0),
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"npm","packages":["@stripe/link-cli"]}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["retried"] as? Bool == true)
        #expect(payload["exit_code"] as? Int == 0)

        let calls = await runner.calls
        // root probe + attempt 1 + cleanup + attempt 2 = 4.
        #expect(calls.count == 4)
        // Cleanup is the third call (index 2).
        guard case .exec(_, let cleanupCmd, _) = calls[2] else {
            Issue.record("expected cleanup to use exec")
            return
        }
        #expect(cleanupCmd.contains("rm -rf node_modules/.package-lock.json"))
        #expect(cleanupCmd.contains("npm cache clean"))
    }

    @Test @MainActor
    func sandboxNpmInstall_givesUpAfterOneRetry() async throws {
        // Both attempts fail with the same recoverable signature →
        // retry runs once, then we surface the second failure verbatim.
        // No third attempt fires.
        let trackerError = "npm error Tracker \"idealTree\" already exists\n"
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: [],
            execResults: [
                // Attempt 1
                .init(stdout: "", stderr: trackerError, exitCode: 1),
                // Cleanup
                .init(stdout: "", stderr: "", exitCode: 0),
                // Attempt 2 — same failure
                .init(stdout: "", stderr: trackerError, exitCode: 1),
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"npm","packages":["express"]}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("after retry"))
        #expect(message.contains("idealTree"))
        // The `retried: true` metadata flag rides the failure envelope
        // too (not just the success envelope) so a programmatic caller
        // can branch on retry status without parsing prose.
        #expect(payload["retried"] as? Bool == true)
        #expect(payload["retryable"] as? Bool == true)
        #expect(payload["failure_class"] as? String == "transient")

        let calls = await runner.calls
        // root probe + attempt 1 + cleanup + attempt 2 = 4 (no third attempt).
        #expect(calls.count == 4)
    }

    @Test @MainActor
    func sandboxApkInstall_runsUpdateBeforeAdd() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [.init(stdout: "", stderr: "", exitCode: 0)],
            agentResults: []
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_install",
                argumentsJSON: #"{"manager":"apk","packages":["ffmpeg"]}"#
            )
        }

        // Seatbelt backend: apk doesn't exist — the tool must reject the
        // manager up front with a clear error, without running anything.
        guard SandboxBackend.current == .virtualMachine else {
            #expect(ToolEnvelope.isError(output))
            let payload = try failurePayload(output)
            let message = payload["message"] as? String ?? ""
            #expect(message.contains("Linux VM"))
            let calls = await runner.calls
            #expect(calls.isEmpty)
            return
        }

        let payload = try successPayload(output)
        #expect(payload["exit_code"] as? Int == 0)

        let calls = await runner.calls
        #expect(calls.count == 1)
        guard case .root(let command) = calls[0] else {
            Issue.record("expected apk install via execAsRoot")
            return
        }
        // apk runs in the calling agent's own container, not a shared one.
        #expect(await runner.rootTargets == [.agent("test-agent")])
        // Refresh the index first so a stale apk db can't poison `add`.
        #expect(command.contains("apk update --quiet"))
        #expect(command.contains("apk add --no-cache"))
        #expect(command.contains("ffmpeg"))
    }

    @Test @MainActor
    func sandboxExec_backgroundReturnsPidAndLogFile() async throws {
        // Background mode collapses the old `sandbox_exec_background`
        // into a flag on `sandbox_exec`. Pid + log_file ride back in
        // the success envelope; sandbox_process can poll/wait/kill.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [],
            execResults: [.init(stdout: "12345\n", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_exec",
                argumentsJSON: #"{"command":"python3 server.py","background":true}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["pid"] as? String == "12345")
        #expect(payload["background"] as? Bool == true)
        #expect((payload["log_file"] as? String)?.contains("/bg-") == true)

        let calls = await runner.calls
        guard case .exec(_, let command, _) = try #require(calls.first) else {
            Issue.record("Expected exec call")
            return
        }
        // Background is wrapped via `nohup setsid bash -c 'set -o pipefail;
        // <cmd>'` so a pipeline failure in the spawned command surfaces as
        // the rightmost non-zero exit (mirroring the foreground path) and
        // the wrapper leads its own process group so `kill -- -<pid>` can
        // take down the whole job tree.
        #expect(command.contains("nohup setsid bash -c 'set -o pipefail; {\npython3 server.py\n} 2>&1 | "))
        #expect(command.contains("head -c \(SandboxExecTool.backgroundLogCapBytes)"))
        #expect(command.contains("echo $!"))
        #expect(calls.count == 2, "the launch and its owned liveness probe must both finish in this fixture")
        guard case .agent(let pollAgent, let pollCommand) = try #require(calls.last) else {
            Issue.record("Expected the fixture's background liveness probe")
            return
        }
        #expect(pollAgent == "test-agent")
        #expect(pollCommand.contains("kill -0 12345"))
        #expect(pollCommand.contains("/proc/12345/status"))
    }

    /// A completed test fixture must not leave a background liveness poll
    /// using whichever shell runner the next fixture installs. Keep the
    /// document's no-shell-write assertion intact and exercise the actual
    /// production poll and host document writer together.
    @Test(arguments: ["success", "throw", "cancelled"]) @MainActor
    func backgroundFixtureDoesNotPollTheNextDocumentRunner(completion: String) async throws {
        try await StoragePathsTestLock.shared.run {
            let previousRoot = OsaurusPaths.overrideRoot
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("sandbox-background-fixture-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            OsaurusPaths.overrideRoot = root
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                try? FileManager.default.removeItem(at: root)
            }
            DocumentAdaptersBootstrap.registerBuiltIns()

            let callId = "fixture-background-\(UUID().uuidString)"
            let pid = "543210"
            let backgroundAgent = "fixture-background-agent"
            let documentAgent = "fixture-document-agent"
            let unrelatedId = "unrelated-fixture-\(UUID().uuidString)"
            await LiveExecRegistry.shared.register(
                .init(
                    toolCallId: unrelatedId,
                    pid: "unrelated",
                    command: "unrelated fixture",
                    startedAt: Date(),
                    outputPublisher: Empty<Data, Never>().eraseToAnyPublisher(),
                    statusPublisher: Empty<LiveExecRegistry.LiveExecStatus, Never>().eraseToAnyPublisher(),
                    currentStatus: { .running },
                    seed: { Data() },
                    terminate: { _ in Issue.record("Fixture cleanup must not terminate an unrelated entry") }
                )
            )
            let backgroundRunner = MockSandboxToolCommandRunner(
                rootResults: [],
                agentResults: [],
                execResults: [.init(stdout: "\(pid)\n", stderr: "", exitCode: 0)]
            )
            // Cancel only this owned child in the cancellation row; the
            // surrounding test and following document fixture stay alive.
            let fixture = Task { @MainActor in
                try await ChatExecutionContext.$currentToolCallId.withValue(callId) {
                    try await withRegisteredSandboxTools(
                        runner: backgroundRunner,
                        backgroundEnabled: true,
                        agentName: backgroundAgent
                    ) {
                        let output = try await ToolRegistry.shared.execute(
                            name: "sandbox_exec",
                            argumentsJSON: #"{"command":"python3 server.py","background":true}"#
                        )
                        #expect(try successPayload(output)["pid"] as? String == pid)
                        if completion == "cancelled" {
                            withUnsafeCurrentTask { $0?.cancel() }
                            throw CancellationError()
                        }
                        if completion == "throw" { throw SandboxFixtureBodyError.expected }
                    }
                }
            }
            do {
                try await fixture.value
                #expect(completion == "success")
            } catch is CancellationError {
                #expect(completion == "cancelled")
            } catch SandboxFixtureBodyError.expected {
                #expect(completion == "throw")
            }
            let leftover = await LiveExecRegistry.shared.handle(toolCallId: callId)
            #expect(leftover == nil, "the background fixture must drain its own live entry before resetting its runner")
            let backgroundCalls = await backgroundRunner.calls
            let polledByOwningRunner = backgroundCalls.contains { call in
                if case .agent(let agent, let command) = call {
                    return agent == backgroundAgent && command.contains("kill -0 \(pid)")
                }
                return false
            }
            #expect(polledByOwningRunner, "the real liveness poll must finish through the fixture that started it")
            let unrelated = await LiveExecRegistry.shared.handle(toolCallId: unrelatedId)
            #expect(unrelated?.currentStatus() == .running, "fixture cleanup must preserve unrelated registry entries")

            let documentRunner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
            try await withRegisteredSandboxTools(runner: documentRunner, agentName: documentAgent) {
                let writtenOutput = try await ToolRegistry.shared.execute(
                    name: "sandbox_write_file",
                    argumentsJSON: ##"{"path":"report.docx","content":"# Report\n\nQuarterly total: 42."}"##
                )
                #expect(try successPayload(writtenOutput)["kind"] as? String == "document_write_result")
                let file = OsaurusPaths.containerAgentDir(documentAgent).appendingPathComponent("report.docx")
                #expect(try Data(contentsOf: file).prefix(2) == Data([0x50, 0x4B]))

                // A broken fixture has an owned leftover. Wait for its real
                // poll to reach this second mock so the baseline reproduces
                // the CI failure rather than depending on export timing.
                if leftover != nil {
                    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
                    while ContinuousClock.now < deadline {
                        if await documentRunner.calls.contains(where: { call in
                            if case .agent(_, let command) = call { return command.contains("kill -0 \(pid)") }
                            return false
                        }) { break }
                        try await Task.sleep(nanoseconds: 10_000_000)
                    }
                }
                let calls = await documentRunner.calls
                let receivedOwnedPoll = calls.contains { call in
                    if case .agent(let agent, let command) = call {
                        return agent == backgroundAgent && command.contains("kill -0 \(pid)")
                    }
                    return false
                }
                if leftover != nil {
                    #expect(receivedOwnedPoll, "a leftover baseline must actually reproduce the cross-fixture poll")
                }
                #expect(calls.isEmpty, "document bytes must not travel through the shell bridge")

                let observed: [String: Any] = [
                    "pid": ProcessInfo.processInfo.processIdentifier,
                    "completion": completion,
                    "owned_tool_call_id": callId,
                    "mock_background_pid": pid,
                    "leftover_live_entry": leftover != nil,
                    "owned_poll_observed_by_own_runner": polledByOwningRunner,
                    "unrelated_entry_preserved": unrelated?.currentStatus() == .running,
                    "owned_poll_reached_next_document_runner": receivedOwnedPoll,
                    "document_runner_calls": calls.map { call -> [String: String] in
                        switch call {
                        case .agent(let agent, let command): return ["kind": "agent", "agent": agent, "command": command]
                        case .root(let command): return ["kind": "root", "command": command]
                        case .exec(_, let command, _): return ["kind": "exec", "command": command]
                        }
                    },
                    "runtime_flags": ProcessInfo.processInfo.environment.filter { key, _ in
                        ["OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS", "OSAURUS_TEST_ROOT", "OSU_MODELS_DIR",
                         "OSAURUS_PREFILL_DEBUG", "OSAURUS_IMAGE_MODELS_DIR"].contains(key)
                    },
                ]
                if let evidenceRoot = ProcessInfo.processInfo.environment["OSAURUS_TEST_ROOT"] {
                    let receipt = URL(fileURLWithPath: evidenceRoot)
                        .appendingPathComponent("background-fixture-crossflow-observation-\(completion).json")
                    try JSONSerialization.data(withJSONObject: observed, options: [.prettyPrinted, .sortedKeys])
                        .write(to: receipt, options: .atomic)
                }

                // Only this test's fake job is touched, even on a failing
                // baseline. No terminateAll/clearAll and no process signals.
                leftover?.onDrop?()
                await LiveExecRegistry.shared.unregister(toolCallId: callId)
                await SandboxBackgroundJobs.shared.unregister(agentName: backgroundAgent, pid: pid)
                await LiveExecRegistry.shared.unregister(toolCallId: unrelatedId)
            }
        }
    }

    @Test
    func backgroundCommand_capsTheLogWithoutStoppingTheJob() async throws {
        let command = SandboxExecTool.backgroundCommand(
            "for i in $(seq 1 3); do echo it'\''s $i; done # trailing comment", cwd: "/tmp", logFile: "/tmp/bg-test.log")
        // The cap filter drains everything past the limit instead of exiting,
        // so the job never sees SIGPIPE; a trailing comment can't swallow the
        // closing brace.
        #expect(command.contains("cat > /dev/null"))
        #expect(command.contains("# trailing comment\n} 2>&1"))
        #expect(command.hasSuffix("> /tmp/bg-test.log 2>&1 & echo $!"))
    }

    @Test
    func sandboxExec_usesTheRequestAgentsKeysNotTheRegisteringAgents() async throws {
        try await SandboxTestLock.runWithStoragePaths {
            try await CredentialStore.$taskLocalStore.withValue(CredentialStore.makeIsolated()) {
                let manager = AgentManager.shared
                let registering = Agent(
                    name: "Exec Registering", agentAddress: "test-exec-registering",
                    autonomousExec: AutonomousExecConfig(enabled: true))
                let requesting = Agent(
                    name: "Exec Requesting", agentAddress: "test-exec-requesting",
                    autonomousExec: AutonomousExecConfig(enabled: true))
                manager.add(registering)
                manager.add(requesting)
                let store = CredentialStore.current
                store.save("TOKEN", scope: .agent(registering.id), value: "registering-secret", origin: .user)
                store.save("TOKEN", scope: .agent(requesting.id), value: "requesting-secret", origin: .user)

                let runner = MockSandboxToolCommandRunner(
                    rootResults: [], agentResults: [],
                    execResults: [.init(stdout: "requesting-secret\n", stderr: "", exitCode: 0)])
                await SandboxToolCommandRunnerRegistry.shared.setRunner(runner)
                ToolRegistry.shared.unregisterAllSandboxTools()
                BuiltinSandboxTools.register(
                    agentId: registering.id.uuidString,
                    agentName: SandboxAgentProvisioner.linuxName(for: registering.id.uuidString),
                    config: AutonomousExecConfig(enabled: true))

                let output = try? await ChatExecutionContext.$currentAgentId.withValue(requesting.id) {
                    try await withSandboxToolScope {
                        try await ToolRegistry.shared.execute(
                            name: "sandbox_exec", argumentsJSON: #"{"command":"echo $TOKEN"}"#)
                    }
                }
                let calls = await runner.calls
                let logScrub = await runner.logScrubSecrets
                ToolRegistry.shared.unregisterAllSandboxTools()
                await SandboxToolCommandRunnerRegistry.shared.reset()
                _ = await manager.delete(id: registering.id)
                _ = await manager.delete(id: requesting.id)

                let text = try #require(output)
                guard case .exec(let user, _, let env) = try #require(calls.first) else {
                    Issue.record("Expected exec call")
                    return
                }
                #expect(env["TOKEN"] == "requesting-secret")
                #expect(logScrub.first?["TOKEN"] == "requesting-secret", "the live log redacts it too")
                #expect(user == "agent-\(SandboxAgentProvisioner.linuxName(for: requesting.id.uuidString))")
                #expect(!text.contains("requesting-secret"), "the request agent's value is scrubbed")
            }
        }
    }

    @Test @MainActor
    func sandboxProcess_pollReportsAlive() async throws {
        // Zombie-aware probe returns "alive" → tool surfaces alive=true.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "alive\n", stderr: "", exitCode: 0)
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_process",
                argumentsJSON: #"{"action":"poll","pid":"42","tail_lines":0}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["pid"] as? String == "42")
        #expect(payload["alive"] as? Bool == true)
        // No tracked job → log_tail empty (poll skips the tail call).
        #expect(payload["log_tail"] as? String == "")

        let calls = await runner.calls
        #expect(calls.count == 1)
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent call")
            return
        }
        // The probe must be zombie-aware: `kill -0` alone reports a dead
        // unreaped wrapper as alive forever.
        #expect(command.contains("kill -0 42"))
        #expect(command.contains("/proc/42/status"))
    }

    @Test @MainActor
    func sandboxProcess_waitTimesOutWhenProcessKeepsRunning() async throws {
        // The wait loop returns "timeout" if the pid is still alive at
        // every probe — the tool surfaces exited=false, timed_out=true.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "timeout\n", stderr: "", exitCode: 0)
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_process",
                argumentsJSON: #"{"action":"wait","pid":"42","timeout":1,"tail_lines":0}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["exited"] as? Bool == false)
        #expect(payload["timed_out"] as? Bool == true)

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent call")
            return
        }
        #expect(command.contains("for i in $(seq 1 1)"))
        #expect(command.contains("kill -0 42"))
        #expect(command.contains("/proc/42/status"))
    }

    @Test @MainActor
    func sandboxProcess_killForceUsesSigkill() async throws {
        // `force:true` selects SIGKILL (-9) instead of the SIGTERM default.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "dead\n", stderr: "", exitCode: 0)
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_process",
                argumentsJSON: #"{"action":"kill","pid":"42","force":true}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["killed"] as? Bool == true)
        #expect(payload["signal"] as? String == "SIGKILL")

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent call")
            return
        }
        // Group kill first (jobs are setsid leaders), bare-pid fallback for
        // pre-setsid jobs, then a zombie-aware dead check.
        #expect(command.contains("kill -9 -- -42"))
        #expect(command.contains("kill -9 42"))
        #expect(command.contains("/proc/42/status"))
    }

    @Test @MainActor
    func sandboxProcess_rejectsNonNumericPid() async throws {
        // Agents have been observed passing job names ("server") instead
        // of the numeric pid. We reject early with a clear envelope so
        // the model fixes the call instead of running `kill server`.
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_process",
                argumentsJSON: #"{"action":"poll","pid":"server"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        #expect(payload["field"] as? String == "pid")

        let calls = await runner.calls
        #expect(calls.isEmpty, "rejected calls must not exec")
    }

    @Test @MainActor
    func backgroundDisabled_stripsProcessToolAndRejectsBackgroundExec() async throws {
        // Canonical control-plane tools remain registered process-wide, but
        // the prompt composer omits sandbox_process and sandbox_exec no longer
        // advertises the background flag. A stale direct call still fails.
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [], execResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            #expect(!ToolRegistry.shared.specs(forTools: ["sandbox_process"]).isEmpty)
            return try await ToolRegistry.shared.execute(
                name: "sandbox_exec",
                argumentsJSON: #"{"command":"python3 server.py","background":true}"#
            )
        }

        #expect(ToolEnvelope.isError(output))

        let calls = await runner.calls
        #expect(calls.isEmpty, "background-disabled exec must not spawn anything")
    }

    @Test @MainActor
    func backgroundDisabled_foregroundExecStillWorks() async throws {
        // Sanity: with background off, an ordinary foreground command runs
        // normally (the gate only removes the background affordance).
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [],
            execResults: [.init(stdout: "hello\n", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_exec",
                argumentsJSON: #"{"command":"echo hello"}"#
            )
        }

        #expect(!ToolEnvelope.isError(output))
        let calls = await runner.calls
        #expect(!calls.isEmpty, "foreground exec should run")
    }

    @Test @MainActor
    func sandboxSearchFiles_targetFilesUsesFind() async throws {
        // `sandbox_find_files` is gone — same behaviour now comes from
        // `sandbox_search_files(target:"files")`. This pins the find
        // command + the unified `matches` result key.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [.init(stdout: "/workspace/agents/test-agent/foo.py", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_search_files",
                argumentsJSON: #"{"pattern":"*.py","target":"files"}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["target"] as? String == "files")
        #expect((payload["matches"] as? String)?.contains("foo.py") == true)

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent call")
            return
        }
        #expect(command.contains("find "))
        // A glob pattern is passed through, case-insensitively (`-iname`).
        #expect(command.contains("-type f -iname '*.py'"))
    }

    @Test @MainActor
    func sandboxSearchFiles_bareWordWrapsAsCaseInsensitiveSubstring() async throws {
        // A bare word (no glob metacharacters) becomes `-iname '*word*'` so
        // `q4` matches `q4_sales_report.xlsx`, mirroring the host route.
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(
                    stdout: "/workspace/agents/test-agent/q4_sales_report.xlsx",
                    stderr: "",
                    exitCode: 0
                )
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_search_files",
                argumentsJSON: #"{"pattern":"q4","target":"files"}"#
            )
        }

        let payload = try successPayload(output)
        #expect((payload["matches"] as? String)?.contains("q4_sales_report.xlsx") == true)

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent call")
            return
        }
        #expect(command.contains("-type f -iname '*q4*'"))
    }

    @Test @MainActor
    func sandboxExec_prefersAgentVenvOnPath() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [],
            execResults: [.init(stdout: "", stderr: "sh: pytest: not found", exitCode: 127)]
        )

        _ = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_exec",
                argumentsJSON: #"{"command":"pytest test_app.py -v"}"#
            )
        }

        let calls = await runner.calls
        guard case .exec(let user, let command, let env) = try #require(calls.first) else {
            Issue.record("Expected exec call")
            return
        }
        #expect(user == "agent-test-agent")
        // `sandbox_exec` defaults `cwd` to the agent home, prepends
        // `set -o pipefail; ` to the model's command (so pipelines
        // surface the rightmost non-zero exit), and the mock mirrors
        // `SandboxManager.exec`'s `cd '<cwd>' && …` prepend so we see
        // exactly what bash would run inside the container.
        #expect(
            command
                == "cd /workspace/agents/test-agent && set -o pipefail; pytest test_app.py -v"
        )
        #expect(env["VIRTUAL_ENV"]?.contains(".venv") == true)
        #expect(env["PATH"]?.contains(".venv/bin") == true)
        #expect(env["NODE_PATH"]?.contains(".osaurus/node_workspace/node_modules") == true)
    }

    @Test @MainActor
    func concurrentProcessCallsRouteToEachRequestAgent() async throws {
        // AgentStore/AgentManager read OsaurusPaths.overrideRoot; hold the storage lock (outside the sandbox
        // lock) so a storage-path suite can't flip the root between save and lookup (SandboxTestLock.swift).
        try await StoragePathsTestLock.shared.run { @MainActor in
            let config = AutonomousExecConfig(
                enabled: true,
                pluginCreate: true,
                backgroundProcessEnabled: true
            )
            let first = Agent(name: "Route A", autonomousExec: config)
            let second = Agent(name: "Route B", autonomousExec: config)
            AgentStore.save(first)
            AgentStore.save(second)
            AgentManager.shared.refresh()
            defer {
                _ = AgentStore.delete(id: first.id)
                _ = AgentStore.delete(id: second.id)
                AgentManager.shared.refresh()
            }

            let runner = MockSandboxToolCommandRunner(
                rootResults: [],
                agentResults: [
                    .init(stdout: "alive\n", stderr: "", exitCode: 0),
                    .init(stdout: "alive\n", stderr: "", exitCode: 0),
                ]
            )
            try await withRegisteredSandboxTools(runner: runner, backgroundEnabled: true) {
                async let firstResult = ChatExecutionContext.$currentAgentId.withValue(first.id) {
                    try await ToolRegistry.shared.execute(
                        name: "sandbox_process",
                        argumentsJSON: #"{"action":"poll","pid":"41","tail_lines":0}"#
                    )
                }
                async let secondResult = ChatExecutionContext.$currentAgentId.withValue(second.id) {
                    try await ToolRegistry.shared.execute(
                        name: "sandbox_process",
                        argumentsJSON: #"{"action":"poll","pid":"42","tail_lines":0}"#
                    )
                }
                let outputs = try await [firstResult, secondResult]
                #expect(outputs.allSatisfy { !ToolEnvelope.isError($0) })
            }

            let expectedNames = Set([
                SandboxAgentProvisioner.linuxName(for: first.id.uuidString),
                SandboxAgentProvisioner.linuxName(for: second.id.uuidString),
            ])
            let routedNames = Set(
                await runner.calls.compactMap { call -> String? in
                    guard case .agent(let name, _) = call else { return nil }
                    return name
                }
            )
            #expect(routedNames == expectedNames)
        }
    }

    @Test @MainActor
    func sandboxReadFile_supportsTailAndMaxChars() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [.init(stdout: "tail-output", stderr: "", exitCode: 0)]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_read_file",
                argumentsJSON: #"{"path":"build.log","tail_lines":20,"max_chars":1200}"#
            )
        }

        let payload = try successPayload(output)
        #expect(payload["content"] as? String == "tail-output")
        #expect(payload["tail_lines"] as? Int == 20)
        #expect(payload["max_chars"] as? Int == 1200)

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("Expected agent read call")
            return
        }
        #expect(command.contains("tail -n 20"))
        #expect(command.contains("| head -c 1200"))
    }

    // MARK: - Screenshot bug regression

    /// The original bug: `sandbox_write_file` called with only `path`
    /// returned `{"error": "Invalid arguments"}` — the model had no way
    /// to tell which argument was missing. Now every per-step validator
    /// returns a structured envelope pointing at the failed field.
    @Test @MainActor
    func sandboxWriteFile_missingContentReportsFieldByName() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"need-moar-compute/index.html"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        // Critical: the error names the missing field so the model can
        // retry correctly on the next turn.
        #expect(payload["field"] as? String == "content")
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("content"))
    }

    @Test @MainActor
    func sandboxWriteFile_missingPathReportsFieldByName() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"content":"hello"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        #expect(payload["field"] as? String == "path")
    }

    // MARK: - Merged write/edit (`sandbox_write_file`)

    /// `sandbox_write_file` with `content` writes the whole file (the
    /// pre-merge behavior): `mkdir -p` the parent `&& printf … > path`.
    @Test @MainActor
    func sandboxWriteFile_contentWritesWholeFile() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"notes/index.html","content":"<h1>hi</h1>"}"#
            )
        }

        let payload = try successPayload(output)
        #expect((payload["path"] as? String)?.contains("notes/index.html") == true)
        #expect(payload["content_write_complete"] as? Bool == true)
        let verification = try #require(payload["verification"] as? [String: Any])
        #expect(verification["status"] as? String == "not_run")

        let calls = await runner.calls
        let commands = calls.compactMap { call -> String? in
            if case .agent(_, let c) = call { return c }
            return nil
        }
        #expect(commands.contains { $0.contains("printf") && $0.contains("notes/index.html") })
        // The whole-file write must NOT touch the in-place edit machinery.
        #expect(!commands.contains { $0.contains("python3 -c") })
    }

    /// The text bridge is one `sh -c` string per command and the VM kernel
    /// caps a single argv string at 128 KiB, so a large `content` must be
    /// delivered as consecutive `printf` appends — never refused or
    /// truncated because of its size. Overwrite starts with `>`; every later
    /// part (and every part of an append) uses `>>`.
    @Test @MainActor
    func sandboxWriteFile_largeContentIsWrittenInShellSizedParts() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let content = String(repeating: "line of text with a quote ' in it\n", count: 7_000)  // ~235 KB
        #expect(content.utf8.count > 2 * SandboxWriteFileTool.shellWritePartBytes)
        let args = try JSONSerialization.data(withJSONObject: ["path": "big/report.md", "content": content])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: String(decoding: args, as: UTF8.self)
            )
        }
        let payload = try successPayload(output)
        #expect(payload["size"] as? Int == content.utf8.count)

        let calls = await runner.calls
        let printfs = calls.compactMap { call -> String? in
            guard case .agent(_, let c) = call, c.contains("printf '%s'") else { return nil }
            return c
        }
        #expect(printfs.count == SandboxWriteFileTool.shellWriteParts(content).count)
        #expect(printfs.count >= 3, "expected several parts, got \(printfs.count)")
        #expect(printfs[0].contains(" > '"), "first part must create/truncate: \(printfs[0].suffix(60))")
        for later in printfs.dropFirst() {
            #expect(later.contains(" >> '"), "later parts must append: \(later.suffix(60))")
        }
        for command in printfs {
            #expect(command.utf8.count < 128 * 1024, "one shell command must stay under MAX_ARG_STRLEN")
        }

        // Append mode: every part appends.
        let appendRunner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let appendArgs = try JSONSerialization.data(withJSONObject: [
            "path": "big/report.md", "content": content, "mode": "append",
        ])
        _ = try await withRegisteredSandboxTools(runner: appendRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: String(decoding: appendArgs, as: UTF8.self)
            )
        }
        let appendPrintfs = (await appendRunner.calls).compactMap { call -> String? in
            guard case .agent(_, let c) = call, c.contains("printf '%s'") else { return nil }
            return c
        }
        #expect(appendPrintfs.count == printfs.count)
        #expect(appendPrintfs.allSatisfy { $0.contains(" >> '") })
    }

    /// WRITABLE combined mode: a `/workspace/...` `file_write` with
    /// `source_path` reads the source through the sandbox's own reader
    /// (`SandboxReadFileTool`, whole-file `cat`) — the same route `file_read`
    /// takes for text under `/workspace` — so the VM sanitizer and the agent
    /// user's permissions apply. Nothing is read from the VirtioFS share
    /// host-side, and the text then lands through the ordinary shell write.
    @Test @MainActor
    func combinedMode_fileWrite_sourcePathReadsThroughSandboxReader() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "# Hello\n\nFrom the VM.\n", stderr: "", exitCode: 0),  // cat source
                .init(stdout: "0\n", stderr: "", exitCode: 0),  // readForDiff: no prior file
                .init(stdout: "", stderr: "", exitCode: 0),  // mkdir -p && printf write
            ]
        )
        let bridge = SandboxReadBridge(agentName: "test-agent", home: "/workspace/agents/test-agent")
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-source-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/out.md","source_path":"/workspace/agents/test-agent/in.md"}"#
                )
            }
        }
        let payload = try successPayload(output)
        #expect(payload["path"] as? String == "/workspace/agents/test-agent/out.md")

        let commands = (await runner.calls).compactMap { call -> String? in
            guard case .agent(_, let c) = call else { return nil }
            return c
        }
        #expect(commands.first == "cat '/workspace/agents/test-agent/in.md'", "\(commands)")
        #expect(commands.contains { $0.contains("printf '%s' '# Hello\n\nFrom the VM.\n'") }, "\(commands)")
    }

    /// A `source_path` the sandbox sanitizer rejects (outside the agent home
    /// and `/workspace/shared`) is refused before any command runs, with the
    /// reader's own verdict re-attributed to `file_write` / `source_path`.
    @Test @MainActor
    func combinedMode_fileWrite_sourcePathOutsideAgentHomeIsRefused() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let bridge = SandboxReadBridge(agentName: "test-agent", home: "/workspace/agents/test-agent")
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-source-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/out.md","source_path":"/etc/passwd"}"#
                )
            }
        }
        let payload = try failurePayload(output)
        #expect(payload["tool"] as? String == "file_write")
        #expect(payload["field"] as? String == "source_path")
        #expect(payload["retryable"] as? Bool == false)
        let calls = await runner.calls
        #expect(calls.isEmpty, "a rejected source_path must not run any sandbox command")
    }

    @Test func shellWriteParts_preserveContentAndCharacterBoundaries() {
        #expect(SandboxWriteFileTool.shellWriteParts("") == [""])
        #expect(SandboxWriteFileTool.shellWriteParts("small") == ["small"])

        // Multi-byte characters and quotes (which quadruple under escaping)
        // never straddle a part, and the parts concatenate to the original.
        let content = String(repeating: "é'日本語 ", count: 40_000)
        let parts = SandboxWriteFileTool.shellWriteParts(content)
        #expect(parts.count > 1)
        #expect(parts.joined() == content)
        for part in parts {
            let escaped = part.replacingOccurrences(of: "'", with: "'\\''")
            #expect(escaped.utf8.count <= SandboxWriteFileTool.shellWritePartBytes)
        }
    }

    /// `.docx`/`.xlsx`/`.pdf` are generated host-side into the VirtioFS
    /// share: a real package lands under the agent's host home and the
    /// text bridge (shell `printf`) is never used for the bytes.
    @Test @MainActor
    func sandboxWriteFile_generatesDocumentHostSideWithoutShellWrite() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        try await StoragePathsTestLock.shared.run {
            let previousRoot = OsaurusPaths.overrideRoot
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("sandbox-doc-write-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            OsaurusPaths.overrideRoot = root
            defer {
                OsaurusPaths.overrideRoot = previousRoot
                try? FileManager.default.removeItem(at: root)
            }
            DocumentAdaptersBootstrap.registerBuiltIns()

            let output = try await withRegisteredSandboxTools(runner: runner) {
                try await ToolRegistry.shared.execute(
                    name: "sandbox_write_file",
                    argumentsJSON: ##"{"path":"report.docx","content":"# Report\n\nQuarterly total: 42."}"##
                )
            }

            let payload = try successPayload(output)
            #expect(payload["kind"] as? String == "document_write_result")
            #expect(payload["format"] as? String == "docx")
            #expect(payload["path"] as? String == "/workspace/agents/test-agent/report.docx")
            let written = OsaurusPaths.containerAgentDir("test-agent").appendingPathComponent("report.docx")
            let bytes = try Data(contentsOf: written)
            #expect(bytes.prefix(2) == Data([0x50, 0x4B]), "expected an OOXML zip package")
            let calls = await runner.calls
            #expect(calls.isEmpty, "document bytes must not travel through the shell bridge")
        }
    }

    /// Formats with no writer at all (`.key`) are refused with a pivot that
    /// names what the tool does produce, before any shell command runs.
    @Test @MainActor
    func sandboxWriteFile_rejectsUnsupportedDocumentExtension() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"deck.key","content":"not a real package"}"#
            )
        }

        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "rejected")
        #expect(payload["field"] as? String == "path")
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("presentation format"))
        #expect(message.contains(".pptx"))
        let calls = await runner.calls
        #expect(calls.isEmpty)
    }

    /// `sandbox_write_file` with `old_string` selects the in-place edit
    /// path — the presence of the argument decides edit-vs-write, with no
    /// separate `sandbox_edit_file` tool. The file is read back, the edit
    /// is applied host-side with the shared `file_edit` matcher, and the
    /// whole result is staged to a temp file then spliced into the target.
    @Test @MainActor
    func sandboxWriteFile_oldStringRoutesToInPlaceEdit() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                // The read emits a `1`/`0` existence marker line then the contents.
                .init(stdout: "1\ndef f():\n    old()\n", stderr: "", exitCode: 0),  // read
                .init(stdout: "", stderr: "", exitCode: 0),  // printf chunk > tmp
                .init(stdout: "", stderr: "", exitCode: 0),  // cat tmp > target
            ]
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON:
                    #"{"path":"app.py","old_string":"old()","new_string":"new()"}"#
            )
        }

        let payload = try successPayload(output)
        #expect((payload["summary"] as? String)?.contains("applied 1 edit") == true, "\(payload)")
        #expect(payload["replacements"] as? Int == 1)
        #expect(payload["match_strategy"] as? String == "exact")
        #expect(payload["matched_lines"] as? [String] == ["2"])
        #expect((payload["diff"] as? String)?.contains("+    new()") == true, "\(payload)")

        let calls = await runner.calls
        let commands = calls.compactMap { call -> String? in
            if case .agent(_, let c) = call { return c }
            return nil
        }
        #expect(commands.count == 3, "\(commands)")
        // No Python in the loop any more: the matcher runs on the host.
        #expect(!commands.contains { $0.contains("python3") })
        // The staged content is the complete edited file, written with
        // printf (no heredoc / echo quoting hazards) into a sibling temp file.
        #expect(commands[1].hasPrefix("printf '%s' 'def f():\n    new()\n' > '/workspace/agents/test-agent/app.py.osaurus-edit-"), "\(commands[1])")
        #expect(commands[2].hasPrefix("cat '/workspace/agents/test-agent/app.py.osaurus-edit-"), "\(commands[2])")
        #expect(commands[2].contains("> '/workspace/agents/test-agent/app.py'; EC=$?; rm -f"), "\(commands[2])")
    }

    /// The sandbox edit branch shares `file_edit`'s contract: atomic
    /// `edits` batches, `replace_all`, the tolerance cascade (with
    /// `match_strategy` reported), and `dry_run` previews that never write.
    @Test @MainActor
    func sandboxWriteFile_editsBatchReplaceAllToleranceAndDryRun() async throws {
        let file = "1\n\tfoo = 1\n\tbar = 2\n\tbaz = foo + bar\n"
        // Batch: tab-indented file, model sends 4-space indentation for one
        // edit and an exact match for the other. Both land; the file's tabs
        // are kept for the unchanged text.
        let batchRunner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: file, stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
            ]
        )
        let batch = try await withRegisteredSandboxTools(runner: batchRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON:
                    #"{"path":"calc.py","edits":[{"old_string":"    foo = 1","new_string":"    foo = 10"},{"old_string":"\tbaz = foo + bar","new_string":"\tbaz = foo * bar"}]}"#
            )
        }
        let batchPayload = try successPayload(batch)
        #expect(batchPayload["edits_applied"] as? [Int] == [1, 1], "\(batchPayload)")
        #expect(batchPayload["edit_strategies"] as? [String] == ["whitespace_normalized", "exact"], "\(batchPayload)")
        #expect(batchPayload["match_strategy"] as? String == "whitespace_normalized")
        let batchCommands = await batchRunner.calls.compactMap { call -> String? in
            if case .agent(_, let c) = call { return c }
            return nil
        }
        #expect(batchCommands[1].contains("'\tfoo = 10\n\tbar = 2\n\tbaz = foo * bar\n'"), "\(batchCommands[1])")
        let batchWarnings = (parseEnvelope(batch)["warnings"] as? [String]) ?? []
        #expect(batchWarnings.contains { $0.contains("did not match the file byte-for-byte") }, "\(batchWarnings)")

        // replace_all: every occurrence goes in one write.
        let allRunner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "1\na b a\na\n", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
            ]
        )
        let all = try await withRegisteredSandboxTools(runner: allRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"n.txt","old_string":"a","new_string":"z","replace_all":true}"#
            )
        }
        #expect(try successPayload(all)["replacements"] as? Int == 3, "\(all)")

        // Ambiguous without replace_all: refused, nothing written, retry hint.
        let ambiguousRunner = MockSandboxToolCommandRunner(
            rootResults: [], agentResults: [.init(stdout: "1\na b a\n", stderr: "", exitCode: 0)])
        let ambiguous = try await withRegisteredSandboxTools(runner: ambiguousRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"n.txt","old_string":"a","new_string":"z"}"#
            )
        }
        #expect(ToolEnvelope.isError(ambiguous))
        #expect((try failurePayload(ambiguous)["message"] as? String)?.contains("Found 2 matches") == true, "\(ambiguous)")
        #expect(await ambiguousRunner.calls.count == 1, "no write after a refused edit")

        // dry_run: diff and PREVIEW warning, no write commands at all.
        let dryRunner = MockSandboxToolCommandRunner(
            rootResults: [], agentResults: [.init(stdout: "1\nhello\n", stderr: "", exitCode: 0)])
        let dry = try await withRegisteredSandboxTools(runner: dryRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"h.txt","old_string":"hello","new_string":"bye","dry_run":true}"#
            )
        }
        let dryPayload = try successPayload(dry)
        #expect(dryPayload["dry_run"] as? Bool == true)
        #expect((dryPayload["diff"] as? String)?.contains("+bye") == true, "\(dryPayload)")
        #expect(((parseEnvelope(dry)["warnings"] as? [String]) ?? []).contains { $0.contains("PREVIEW ONLY") })
        #expect(await dryRunner.calls.count == 1, "dry_run must not write")

        // Missing file: a pointed not_found, not a Python traceback.
        let missingRunner = MockSandboxToolCommandRunner(
            rootResults: [], agentResults: [.init(stdout: "0\n", stderr: "", exitCode: 0)])
        let missing = try await withRegisteredSandboxTools(runner: missingRunner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"nope.txt","old_string":"a","new_string":"b"}"#
            )
        }
        #expect(try failurePayload(missing)["kind"] as? String == "not_found", "\(missing)")
    }

    /// `old_string` without `new_string` is the merge's only new
    /// validation: an in-place edit needs both, so it returns `invalid_args`
    /// pointing at `new_string` rather than silently writing nothing.
    @Test @MainActor
    func sandboxWriteFile_oldStringWithoutNewStringIsInvalidArgs() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_write_file",
                argumentsJSON: #"{"path":"app.py","old_string":"old()"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        #expect(payload["field"] as? String == "new_string")

        // Nothing should have run — the edit was rejected before dispatch.
        let calls = await runner.calls
        #expect(calls.isEmpty)
    }

    /// After the merge, `sandbox_edit_file` is no longer a registered tool —
    /// its behavior lives in `sandbox_write_file`. The schema must show one
    /// write tool, not two.
    @Test @MainActor
    func sandboxEditFile_isUnregisteredAfterMerge() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        try await withRegisteredSandboxTools(runner: runner) {
            #expect(ToolRegistry.shared.specs(forTools: ["sandbox_edit_file"]).isEmpty)
            #expect(ToolRegistry.shared.specs(forTools: ["sandbox_write_file"]).count == 1)
        }
    }

    /// The silent-cwd-fallback bug: `sandbox_exec` with a bad `cwd` used
    /// to run without `cd`, ending up in the wrong directory with no
    /// signal to the model. Now it returns an `invalid_args` envelope
    /// pointing at `cwd` with the sanitizer reason.
    @Test @MainActor
    func sandboxExec_badCwdReturnsInvalidArgsNotSilentFallback() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_exec",
                argumentsJSON: #"{"command":"ls","cwd":"../etc"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        #expect(payload["field"] as? String == "cwd")

        // The command must NOT have run (no silent fallback to agent home).
        let calls = await runner.calls
        #expect(calls.isEmpty, "no exec call should be made when cwd is rejected")
    }

    /// Host-vs-sandbox confusion regression: a small model handed a host
    /// filesystem path to `sandbox_read_file`. The rejection must say the
    /// sandbox cannot reach the Mac and point at the Folder chip, never at
    /// `file_read`, which runs inside the same VM in sandbox mode. The full
    /// wording is pinned in `HostPathRedirectTests`.
    @Test @MainActor
    func sandboxReadFile_hostPathRedirectsToFileTools() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_read_file",
                argumentsJSON: #"{"path":"/Users/tpae/Desktop"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("Folder chip"))
        #expect(!message.contains("file_read"))

        // The read must NOT have run against the sandbox.
        let calls = await runner.calls
        #expect(calls.isEmpty, "no read call should be made when the path is rejected")
    }

    /// osaurus#2680: a raw sandbox read of a PDF decoded to nothing and the
    /// model abandoned the document. When the host share cannot serve the
    /// file (no share root in this harness) the read must be refused before
    /// any exec, naming the `/workspace` share, `read_knowledge`, and shell
    /// extraction as the working paths.
    @Test @MainActor
    func sandboxReadFile_refusesBinaryDocumentWithExtractionHint() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ToolRegistry.shared.execute(
                name: "sandbox_read_file",
                argumentsJSON: #"{"path":"invoice.pdf"}"#
            )
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["kind"] as? String == "invalid_args")
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("PDF"))
        #expect(message.contains("/workspace/"))
        #expect(message.contains("read_knowledge"))
        #expect(message.contains("pdftotext"))

        let calls = await runner.calls
        #expect(calls.isEmpty, "no read call should be made for a binary document")
    }

    /// The combined-mode `file_read` bridge must surface the same refusal
    /// (relabelled to `file_read`) rather than an empty-file success.
    @Test @MainActor
    func combinedMode_fileRead_workspacePdfRefusedWithHint() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-pdf-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileReadTool(rootPath: hostRoot).execute(
                    argumentsJSON: #"{"path":"/workspace/agents/test-agent/invoice.pdf"}"#
                )
            }
        }

        #expect(ToolEnvelope.isError(output))
        let payload = try failurePayload(output)
        #expect(payload["tool"] as? String == "file_read")
        let message = payload["message"] as? String ?? ""
        #expect(message.contains("read_knowledge"))

        let calls = await runner.calls
        #expect(calls.isEmpty, "no sandbox read should be issued for a binary document")
    }

    // MARK: - Combined-mode unified file routing

    /// Combined mode: the unified host `file_read` serves an absolute
    /// `/workspace/...` path from the Linux sandbox via the bridge,
    /// translating the host `start_line`/`end_line` range to the sandbox
    /// `start_line`/`line_count` convention.
    @Test @MainActor
    func combinedMode_fileRead_workspacePathRoutesToSandbox() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [.init(stdout: "sandbox-line-5\n", stderr: "", exitCode: 0)]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-route-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileReadTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/notes.txt","start_line":5,"end_line":6}"#
                )
            }
        }

        // Normalized to the host-style text envelope (one shape per tool,
        // regardless of route).
        let payload = try successPayload(output)
        #expect((payload["text"] as? String)?.contains("sandbox-line-5") == true)
        #expect(payload["content"] == nil, "sandbox-route output must be normalized to `text`")

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("expected the sandbox bridge to issue an agent read")
            return
        }
        // start_line 5 + end_line 6 -> sandbox sed range 5,6.
        #expect(command.contains("sed -n '5,6p'"))
        #expect(command.contains("/workspace/agents/test-agent/notes.txt"))
    }

    /// Combined mode: `file_read(tail_lines:)` on a `/workspace/...` path
    /// issues a `tail -n N` against the sandbox (log-style read) and is
    /// normalized to the host text envelope.
    @Test @MainActor
    func combinedMode_fileRead_tailLinesIssuesTailCommand() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [.init(stdout: "last-log-line\n", stderr: "", exitCode: 0)]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-route-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileReadTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/server.log","tail_lines":20}"#
                )
            }
        }

        let payload = try successPayload(output)
        #expect((payload["text"] as? String)?.contains("last-log-line") == true)

        let calls = await runner.calls
        guard case .agent(_, let command) = try #require(calls.first) else {
            Issue.record("expected the sandbox bridge to issue an agent tail")
            return
        }
        #expect(command.contains("tail -n 20"))
        #expect(command.contains("/workspace/agents/test-agent/server.log"))
    }

    /// Combined mode: `file_read` on a `/workspace/...` DIRECTORY lists it
    /// through the sandbox. The unified reader first attempts a read, sees
    /// the "Is a directory" failure, and falls back to a depth-bounded
    /// `find` — the path (not a separate `file_tree` tool) decides
    /// file-vs-directory on the sandbox route too.
    @Test @MainActor
    func combinedMode_fileRead_workspaceDirectoryListsViaSandbox() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                // 1) the read attempt fails because the path is a directory
                .init(
                    stdout: "",
                    stderr: "cat: /workspace/agents/test-agent: Is a directory",
                    exitCode: 1
                ),
                // 2) the depth-bounded listing fallback — `find -printf '%y\t%p'`
                //    emits a type letter + path per entry (root dir first).
                .init(
                    stdout:
                        "d\t/workspace/agents/test-agent\n"
                        + "f\t/workspace/agents/test-agent/a.py\n"
                        + "f\t/workspace/agents/test-agent/b.py",
                    stderr: "",
                    exitCode: 0
                ),
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-route-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileReadTool(rootPath: hostRoot).execute(
                    argumentsJSON: #"{"path":"/workspace/agents/test-agent","max_depth":2}"#
                )
            }
        }

        // Structured, actionable listing — entries (typed paths), not prose.
        let payload = try successPayload(output)
        #expect(payload["kind"] as? String == "listing")
        let entries = try #require(payload["entries"] as? [[String: Any]])
        let paths = entries.compactMap { $0["path"] as? String }
        #expect(paths.contains("/workspace/agents/test-agent/a.py"))
        #expect(paths.contains("/workspace/agents/test-agent/b.py"))
        // The search root itself is not a child entry.
        #expect(!paths.contains("/workspace/agents/test-agent"))
        #expect(entries.allSatisfy { $0["type"] as? String == "file" })
        #expect(payload["text"] == nil, "a listing must not hand the model a prose tree")

        let calls = await runner.calls
        guard calls.count >= 2, case .agent(_, let listCmd) = calls[1] else {
            Issue.record("expected a read attempt followed by a listing fallback")
            return
        }
        // Depth-bounded listing honors `max_depth` and emits typed entries.
        #expect(listCmd.contains("find "))
        #expect(listCmd.contains("-maxdepth 2"))
        #expect(listCmd.contains("-printf"))
    }

    /// Combined mode: `file_search(target:"files")` on a `/workspace/...`
    /// path maps to a sandbox `find -name <glob>`; `file_search` content
    /// route escapes regex metacharacters so it matches the same literal
    /// substring the host route does, and forwards `file_pattern` as the
    /// ripgrep `--glob` include.
    @Test @MainActor
    func combinedMode_fileSearch_filesAndContentRoutes() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "/workspace/agents/test-agent/a.py\n", stderr: "", exitCode: 0),
                .init(stdout: "a.py:1: TODO(x)\n", stderr: "", exitCode: 0),
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-route-\(UUID().uuidString)")

        let (filesOut, contentOut) = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                let files = try await FileSearchTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"pattern":"*.py","target":"files","path":"/workspace/agents/test-agent"}"#
                )
                let content = try await FileSearchTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"pattern":"TODO(x)","path":"/workspace/agents/test-agent","file_pattern":"*.py"}"#
                )
                return (files, content)
            }
        }

        // Both routes normalized to the host text envelope.
        #expect((try successPayload(filesOut)["text"] as? String)?.contains("a.py") == true)
        #expect((try successPayload(contentOut)["text"] as? String)?.contains("TODO(x)") == true)

        let calls = await runner.calls
        guard case .agent(_, let filesCmd) = try #require(calls.first),
            calls.count >= 2,
            case .agent(_, let contentCmd) = calls[1]
        else {
            Issue.record("expected two sandbox search commands")
            return
        }
        // target=files -> find -iname glob (case-insensitive).
        #expect(filesCmd.contains("find "))
        #expect(filesCmd.contains("-iname '*.py'"))
        // content -> rg with the regex-escaped literal + the include glob.
        #expect(contentCmd.contains("rg -n"))
        #expect(contentCmd.contains(#"TODO\(x\)"#))
        #expect(contentCmd.contains("--glob"))
    }

    /// Combined mode mirrors the host retry: grep syntax that matches nothing
    /// literally is searched once more unescaped, and the answer says so.
    @Test @MainActor
    func combinedMode_fileSearch_retriesGrepSyntaxUnescaped() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "", stderr: "", exitCode: 1),
                .init(stdout: "recipes.py:3:def running_max(it):\n", stderr: "", exitCode: 0),
            ]
        )
        let bridge = SandboxReadBridge(agentName: "test-agent", home: "/workspace/agents/test-agent")
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-route-\(UUID().uuidString)")
        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileSearchTool(rootPath: hostRoot).execute(
                    argumentsJSON: #"{"pattern":"running_min|running_max","path":"/workspace/agents/test-agent"}"#
                )
            }
        }
        let text = try successPayload(output)["text"] as? String ?? ""
        #expect(text.hasPrefix("No literal match for 'running_min|running_max'"))
        #expect(text.contains("recipes.py:3:"))
        let commands = await runner.calls.compactMap { call -> String? in
            if case .agent(_, let command) = call { return command }
            return nil
        }
        #expect(commands.count == 2)
        #expect(commands.first?.contains(#"running_min\|running_max"#) == true)
        #expect(commands.last?.contains("'running_min|running_max'") == true)
    }

    /// A bound VM bridge is authoritative. Legacy combined-mode callers
    /// cannot recover host reads through a relative/default path.
    @Test @MainActor
    func legacyCombinedMode_fileReadCannotReachHostWorkspace() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osaurus-host-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: hostRoot,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: hostRoot) }
        try "hi".write(
            to: hostRoot.appendingPathComponent("hello.txt"),
            atomically: true,
            encoding: .utf8
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileReadTool(rootPath: hostRoot).execute(argumentsJSON: #"{"path":"."}"#)
            }
        }

        #expect(!output.contains("hello.txt"))
        let calls = await runner.calls
        #expect(!calls.isEmpty, "a VM-bound public file_read must use the sandbox backend")
    }

    /// WRITABLE combined mode: `file_write` on a `/workspace/...` path
    /// routes to the sandbox writer (readForDiff → mkdir + printf) and
    /// re-labels the success envelope with the calling tool's name, so
    /// `file_write` keeps one output shape on both routes.
    @Test @MainActor
    func combinedMode_fileWrite_workspacePathRoutesToSandboxWriter() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "0\n", stderr: "", exitCode: 0),  // readForDiff: no prior file
                .init(stdout: "", stderr: "", exitCode: 0),  // mkdir -p && printf write
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-write-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/notes.txt","content":"hello"}"#
                )
            }
        }

        let payload = try successPayload(output)
        #expect(payload["path"] as? String == "/workspace/agents/test-agent/notes.txt")
        #expect(payload["action"] as? String == "create")
        // Envelope re-labeled as the calling tool.
        #expect(output.contains(#""tool":"file_write""#) || output.contains(#""tool" : "file_write""#))

        let calls = await runner.calls
        let writeCmd = calls.compactMap { call -> String? in
            guard case .agent(_, let cmd) = call else { return nil }
            return cmd.contains("printf") ? cmd : nil
        }.first
        #expect(writeCmd?.contains("/workspace/agents/test-agent/notes.txt") == true)
    }

    @Test @MainActor
    func vmFileWrite_appendNeverFallsBackToOverwriteWhenDiffReadFails() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "", stderr: "transient read failure", exitCode: 1),
                .init(stdout: "", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool().execute(
                    argumentsJSON:
                        #"{"path":"notes.txt","content":"new chunk","mode":"append"}"#
                )
            }
        }

        #expect(ToolEnvelope.isSuccess(output))
        let calls = await runner.calls
        let writeCommand = calls.compactMap { call -> String? in
            guard case .agent(_, let command) = call, command.contains("printf") else {
                return nil
            }
            return command
        }.first
        #expect(writeCommand?.contains(">> '/workspace/agents/test-agent/notes.txt'") == true)
        #expect(writeCommand?.contains("new chunk") == true)
    }

    /// WRITABLE combined mode: `file_edit` on a `/workspace/...` path
    /// routes to the sandbox writer's in-place edit branch (`old_string`
    /// present selects it — same argument shape as the host tool).
    @Test @MainActor
    func combinedMode_fileEdit_workspacePathRoutesToSandboxEditBranch() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "1\nold text\n", stderr: "", exitCode: 0),  // read
                .init(stdout: "", stderr: "", exitCode: 0),  // printf chunk > tmp
                .init(stdout: "", stderr: "", exitCode: 0),  // cat tmp > target
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-edit-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileEditTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/app.py","old_string":"old","new_string":"new"}"#
                )
            }
        }

        #expect(!ToolEnvelope.isError(output), "edit route should succeed: \(output)")
        #expect(output.contains(#""tool":"file_edit""#) || output.contains(#""tool" : "file_edit""#))
        let payload = try successPayload(output)
        #expect(payload["match_strategy"] as? String == "exact", "\(payload)")
        #expect(payload["matched_lines"] as? [String] == ["1"], "\(payload)")

        let commands = await runner.calls.compactMap { call -> String? in
            if case .agent(_, let cmd) = call { return cmd }
            return nil
        }
        #expect(commands.count == 3, "\(commands)")
        #expect(commands[1].contains("printf '%s' 'new text\n' >"), "\(commands[1])")
        #expect(commands[2].contains("> '/workspace/agents/test-agent/app.py'"), "\(commands[2])")
    }

    /// WRITABLE combined mode: `file_edit`'s batch, `replace_all` and
    /// `dry_run` forms reach the sandbox route intact — one contract on
    /// both routes, no "not supported for /workspace paths" refusals.
    @Test @MainActor
    func combinedMode_fileEdit_workspacePathSupportsBatchReplaceAllAndDryRun() async throws {
        let bridge = SandboxReadBridge(agentName: "test-agent", home: "/workspace/agents/test-agent")
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-edit-\(UUID().uuidString)")

        let batchRunner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "1\nalpha\nbeta\nalpha\n", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
            ]
        )
        let batch = try await withRegisteredSandboxTools(runner: batchRunner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileEditTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/w.txt","edits":[{"old_string":"alpha","new_string":"A"},{"old_string":"beta","new_string":"B"}],"replace_all":true}"#
                )
            }
        }
        let batchPayload = try successPayload(batch)
        #expect(batchPayload["edits_applied"] as? [Int] == [2, 1], "\(batch)")
        let batchCommands = await batchRunner.calls.compactMap { call -> String? in
            if case .agent(_, let cmd) = call { return cmd }
            return nil
        }
        #expect(batchCommands.count == 3, "\(batchCommands)")
        #expect(batchCommands[1].contains("'A\nB\nA\n'"), "\(batchCommands[1])")

        let dryRunner = MockSandboxToolCommandRunner(
            rootResults: [], agentResults: [.init(stdout: "1\nalpha\n", stderr: "", exitCode: 0)])
        let dry = try await withRegisteredSandboxTools(runner: dryRunner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileEditTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/w.txt","old_string":"alpha","new_string":"A","dry_run":true}"#
                )
            }
        }
        #expect(!ToolEnvelope.isError(dry), "\(dry)")
        #expect(dry.contains("PREVIEW ONLY"), "\(dry)")
        #expect(await dryRunner.calls.count == 1, "dry_run reads but never writes")
    }

    /// A bound VM bridge is authoritative. A relative public write resolves
    /// under the VM home and cannot mutate the legacy host root.
    @Test @MainActor
    func legacyCombinedMode_fileWriteRelativePathStaysInVM() async throws {
        let runner = MockSandboxToolCommandRunner(
            rootResults: [],
            agentResults: [
                .init(stdout: "0\n", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
                .init(stdout: "", stderr: "", exitCode: 0),
            ]
        )
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osaurus-host-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: hostRoot) }

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool(rootPath: hostRoot).execute(
                    argumentsJSON: #"{"path":"notes.txt","content":"hello host"}"#
                )
            }
        }

        #expect(!ToolEnvelope.isError(output))
        #expect(!FileManager.default.fileExists(atPath: hostRoot.appendingPathComponent("notes.txt").path))
        let calls = await runner.calls
        let writeCommand = calls.compactMap { call -> String? in
            guard case .agent(_, let command) = call, command.contains("printf") else {
                return nil
            }
            return command
        }.first
        #expect(writeCommand?.contains("/workspace/agents/test-agent/notes.txt") == true)
    }

    /// `dry_run` previews are host-only; the sandbox route refuses them
    /// with a clear invalid-args envelope instead of silently writing.
    @Test @MainActor
    func combinedMode_fileWrite_dryRunOnWorkspacePathIsRefused() async throws {
        let runner = MockSandboxToolCommandRunner(rootResults: [], agentResults: [])
        let bridge = SandboxReadBridge(
            agentName: "test-agent",
            home: "/workspace/agents/test-agent"
        )
        let hostRoot = URL(fileURLWithPath: "/tmp/osaurus-combined-dryrun-\(UUID().uuidString)")

        let output = try await withRegisteredSandboxTools(runner: runner) {
            try await ChatExecutionContext.$sandboxReadBridge.withValue(bridge) {
                try await FileWriteTool(rootPath: hostRoot).execute(
                    argumentsJSON:
                        #"{"path":"/workspace/agents/test-agent/x.txt","content":"y","dry_run":true}"#
                )
            }
        }

        #expect(ToolEnvelope.isError(output))
        #expect(output.contains("dry_run"))
        let calls = await runner.calls
        #expect(calls.isEmpty, "a refused dry_run must not touch the sandbox")
    }

    /// Combined mode: secret-file writes on the HOST branch are refused
    /// (the write channel is the tampering half of the agent-as-bridge
    /// surface); the same write succeeds in plain folder mode (no scope).
    @Test @MainActor
    func combinedMode_fileWrite_refusesHostSecretPaths() async throws {
        let hostRoot = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("osaurus-secret-write-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: hostRoot) }

        // Combined mode (host scope bound): refuse.
        let refused = try await ChatExecutionContext.$hostReadOnlyScope.withValue(hostRoot) {
            try await FileWriteTool(rootPath: hostRoot).execute(
                argumentsJSON: #"{"path":".env","content":"SECRET=1"}"#
            )
        }
        #expect(ToolEnvelope.isError(refused))
        #expect(refused.contains("secret"))
        #expect(!FileManager.default.fileExists(atPath: hostRoot.appendingPathComponent(".env").path))

        // Same gate covers file_edit.
        let editRefused = try await ChatExecutionContext.$hostReadOnlyScope.withValue(hostRoot) {
            try await FileEditTool(rootPath: hostRoot).execute(
                argumentsJSON: #"{"path":".env","old_string":"a","new_string":"b"}"#
            )
        }
        #expect(ToolEnvelope.isError(editRefused))
        #expect(editRefused.contains("secret"))

        // Plain folder mode (no scope): the gate is inert.
        let allowed = try await FileWriteTool(rootPath: hostRoot).execute(
            argumentsJSON: #"{"path":".env","content":"SECRET=1"}"#
        )
        #expect(!ToolEnvelope.isError(allowed))
        #expect(FileManager.default.fileExists(atPath: hostRoot.appendingPathComponent(".env").path))
    }
}

/// In-memory fake of `SandboxToolCommandRunning` for the sandbox tool
/// suite. Each variant of `exec` / `execAsRoot` / `execAsAgent` consumes
/// one entry from its respective queue (defaulting to a benign success
/// result when the queue is exhausted) and records the call so tests can
/// assert on what the tool actually issued.
///
/// `throwOnAgentCallIndex` is a fault-injection knob: when set, the
/// Nth `execAsAgent` invocation (0-indexed) throws
/// `MockSandboxRunnerError.injectedFailure` instead of returning a
/// result. Used by the cleanup-throws regression test to exercise the
/// install tools' "transport layer died mid-recovery" branch directly.
/// Calls before / after the throw still consume from `agentResults` as
/// usual.
private actor MockSandboxToolCommandRunner: SandboxToolCommandRunning {
    enum Call: Equatable {
        case exec(String?, String, [String: String])
        case root(String)
        case agent(String, String)
    }

    private(set) var calls: [Call] = []
    /// Container each `execAsRoot` targeted, in call order.
    private(set) var rootTargets: [SandboxExecTarget] = []
    /// What the live sandbox log would redact for each `exec`.
    private(set) var logScrubSecrets: [[String: String]] = []
    private var execResults: [ContainerExecResult]
    private var rootResults: [ContainerExecResult]
    private var agentResults: [ContainerExecResult]

    private let throwOnAgentCallIndex: Int?
    private var agentCallCount: Int = 0

    init(
        rootResults: [ContainerExecResult],
        agentResults: [ContainerExecResult],
        execResults: [ContainerExecResult] = [],
        throwOnAgentCallIndex: Int? = nil
    ) {
        self.rootResults = rootResults
        self.agentResults = agentResults
        self.execResults = execResults
        self.throwOnAgentCallIndex = throwOnAgentCallIndex
    }

    func exec(
        user: String?,
        command: String,
        env: [String: String],
        cwd: String?,
        timeout _: TimeInterval?,
        streamToLogs _: Bool,
        logSource _: String?,
        stdoutTee _: (any Writer)?,
        stderrTee _: (any Writer)?,
        onProcessStarted _: (@Sendable (ProcessHandle) -> Void)?
    ) async throws -> ContainerExecResult {
        // Mirror `SandboxManager.exec`'s wire-level shell composition so
        // tests that inspect the recorded command see exactly what the
        // container would actually run — including the outer `cd '<cwd>'
        // && …` prepend when `cwd` is non-nil. Without this the
        // double-`cd` regression that produced `bash: line 1: cd: …: No
        // such file or directory` on a fresh agent home would slip past
        // the unit tests.
        let recorded = cwd.map { "cd \($0) && \(command)" } ?? command
        calls.append(.exec(user, recorded, env))
        logScrubSecrets.append(SandboxLogScrubbing.secrets)
        return execResults.isEmpty ? .init(stdout: "", stderr: "", exitCode: 0) : execResults.removeFirst()
    }

    func execAsRoot(
        command: String,
        target: SandboxExecTarget,
        timeout _: TimeInterval?,
        streamToLogs _: Bool,
        logSource _: String?,
        stdoutTee _: (any Writer)?,
        stderrTee _: (any Writer)?
    ) async throws -> ContainerExecResult {
        calls.append(.root(command))
        rootTargets.append(target)
        return rootResults.isEmpty ? .init(stdout: "", stderr: "", exitCode: 0) : rootResults.removeFirst()
    }

    func execAsAgent(
        _ agentName: String,
        command: String,
        pluginName _: String?,
        env _: [String: String],
        timeout _: TimeInterval?,
        streamToLogs _: Bool,
        logSource _: String?,
        stdoutTee _: (any Writer)?,
        stderrTee _: (any Writer)?,
        onProcessStarted _: (@Sendable (ProcessHandle) -> Void)?
    ) async throws -> ContainerExecResult {
        calls.append(.agent(agentName, command))
        let index = agentCallCount
        agentCallCount += 1
        if let throwAt = throwOnAgentCallIndex, index == throwAt {
            throw MockSandboxRunnerError.injectedFailure
        }
        return agentResults.isEmpty ? .init(stdout: "", stderr: "", exitCode: 0) : agentResults.removeFirst()
    }
}

/// Sentinel error the mock throws when a caller asks it to simulate a
/// transport-layer failure on a specific agent call.
private enum MockSandboxRunnerError: Error, LocalizedError {
    case injectedFailure
    var errorDescription: String? { "injected sandbox runner failure" }
}

@MainActor
private func withRegisteredSandboxTools<T: Sendable>(
    runner: some SandboxToolCommandRunning,
    backgroundEnabled: Bool = false,
    agentId: String = "test-agent",
    agentName: String? = nil,
    _ body: () async throws -> T
) async throws -> T {
    try await SandboxTestLock.shared.run {
        let resolvedAgentName = agentName ?? agentId
        let config = AutonomousExecConfig(
            enabled: true,
            maxCommandsPerTurn: 10,
            pluginCreate: true,
            backgroundProcessEnabled: backgroundEnabled
        )
        await SandboxToolCommandRunnerRegistry.shared.setRunner(runner)
        ToolRegistry.shared.unregisterAllSandboxTools()
        BuiltinSandboxTools.register(
            agentId: agentId,
            agentName: resolvedAgentName,
            config: config
        )

        // The background fixture launches one mock job. Give it an owned
        // tool-call id so teardown can drain that job without clearing the
        // shared registry or touching another test's entry.
        let backgroundCallId = backgroundEnabled
            ? (ChatExecutionContext.currentToolCallId ?? "sandbox-test-\(UUID().uuidString)")
            : nil

        @MainActor func finishFixture() async {
            if let backgroundCallId {
                // An unstructured cleanup task stays uncancelled when the
                // fixture body throws CancellationError or cancels itself.
                await Task { @MainActor in
                    await drainBackgroundFixture(toolCallId: backgroundCallId, agentName: resolvedAgentName)
                }.value
            }
            ToolRegistry.shared.unregisterAllSandboxTools()
            await SandboxToolCommandRunnerRegistry.shared.reset()
        }

        do {
            let result: T
            if let backgroundCallId {
                result = try await ChatExecutionContext.$currentToolCallId.withValue(backgroundCallId) {
                    try await withSandboxToolScope { try await body() }
                }
            } else {
                result = try await withSandboxToolScope { try await body() }
            }
            await finishFixture()
            return result
        } catch {
            await finishFixture()
            throw error
        }
    }
}

@MainActor
private func drainBackgroundFixture(toolCallId: String, agentName: String) async {
    guard let entry = await LiveExecRegistry.shared.handle(toolCallId: toolCallId) else { return }
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))
    while ContinuousClock.now < deadline {
        if await LiveExecRegistry.shared.handle(toolCallId: toolCallId) == nil { break }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    let remaining = await LiveExecRegistry.shared.handle(toolCallId: toolCallId)
    #expect(remaining == nil, "the fixture's mock background job must finish and leave its normal grace tail")
    #expect(entry.currentStatus() == .exited(0), "the real poll must report the mock process exited")
    if remaining != nil {
        // A failed teardown must not leak another poll into later tests.
        // Preserve the failed assertions; cancel only this owned resource.
        entry.onDrop?()
        await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)
    }
    await SandboxBackgroundJobs.shared.unregister(agentName: agentName, pid: entry.pid)
}

private enum SandboxFixtureBodyError: Error {
    case expected
}

/// The sandbox adapters run by name only inside a request scope, as they do
/// behind a chat or agent request.
func withSandboxToolScope<T: Sendable>(
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> T
) async rethrows -> T {
    let names = await MainActor.run {
        ToolRegistry.sandboxBackendAdapterToolNames
            .union(ToolRegistry.sandboxControlPlaneToolNames)
            .union(ToolRegistry.shared.builtInSandboxToolNamesSnapshot)
    }
    let scope = ToolExecutionScope(
        exposed: names.sorted().map {
            Tool(type: "function", function: ToolFunction(name: $0, description: nil, parameters: nil))
        }
    )
    return try await ChatExecutionContext.$toolExecutionScope.withValue(scope) { try await body() }
}

private func parseJSON(_ string: String) throws -> [String: Any]? {
    guard let data = string.data(using: .utf8) else { return nil }
    return try JSONSerialization.jsonObject(with: data) as? [String: Any]
}
