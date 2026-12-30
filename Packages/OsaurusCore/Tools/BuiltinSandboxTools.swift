//
//  BuiltinSandboxTools.swift
//  osaurus
//
//  Built-in sandbox tools that give agents filesystem, shell, and
//  package management access inside the shared Linux container.
//  All paths are validated on the host side before any container exec.
//

import Combine
import Containerization
import Foundation

// MARK: - Registration

enum BuiltinSandboxTools {
    /// Register the canonical process-wide sandbox runtime tools.
    /// Request-specific visibility and authorization are resolved from
    /// `ChatExecutionContext.currentAgentId`; the captured values are only a
    /// fallback for direct UI and test calls without a request context.
    ///
    /// The schema is deliberately lean so the model can keep the whole
    /// tool surface in working memory:
    ///   - reads/searches: `sandbox_read_file`, `sandbox_search_files`
    ///   - writes/edits: `sandbox_write_file` (whole-file write OR
    ///     in-place edit via `old_string`)
    ///   - exec: `sandbox_exec` (foreground; background via flag only when
    ///     the agent opts into `backgroundProcessEnabled`),
    ///     `sandbox_process` (poll/wait/kill background jobs; opt-in)
    ///   - installs: `sandbox_install` (one tool; `manager` selects
    ///     `apk` / `pip` / `npm`)
    ///
    /// Removed-by-design (use the consolidated alternative):
    ///   - `sandbox_list_directory` → `sandbox_search_files(target:"files")`
    ///   - `sandbox_find_files` → `sandbox_search_files(target:"files")`
    ///   - `sandbox_move` / `sandbox_delete` → `sandbox_exec("mv …" / "rm …")`
    ///   - `sandbox_exec_background` → `sandbox_exec(background:true)`
    ///   - `sandbox_pip_install` / `sandbox_npm_install` →
    ///     `sandbox_install(manager:"pip" / "npm")`
    ///   - `sandbox_run_script` / `sandbox_execute_code` →
    ///     `sandbox_write_file` the script then `sandbox_exec` to run it
    ///     (e.g. `python3 script.py`), or `sandbox_exec` with a heredoc
    ///     for short bash/node snippets.
    ///   - `sandbox_edit_file` → `sandbox_write_file` with `old_string` +
    ///     `new_string` (presence of `old_string` selects the edit path).
    @MainActor
    static func register(agentId: String, agentName: String, config: AutonomousExecConfig?) {
        let registry = ToolRegistry.shared
        let home = OsaurusPaths.inContainerAgentHome(agentName)
        // The public five-tool vocabulary is implemented by the native folder
        // tool objects and routed at execution time. Register those objects
        // even when no host folder has ever been selected.
        FolderToolManager.shared.ensureFolderToolsRegistered()

        // Keep a fallback identity for direct UI/test calls that do not bind
        // a request TaskLocal. Request-bound calls override this context.
        registry.setActiveSandboxAgentContext(
            agentId: agentId,
            agentName: agentName,
            home: home,
            config: config
        )

        // Always available (read-only)
        registry.registerSandboxTool(
            SandboxReadFileTool(agentName: agentName, home: home),
            runtimeManaged: true
        )
        registry.registerSandboxTool(
            SandboxSearchFilesTool(agentName: agentName, home: home),
            runtimeManaged: true
        )

        let maxCmdsPerTurn =
            config?.maxCommandsPerTurn
            ?? AutonomousExecConfig.default.maxCommandsPerTurn

        registry.registerSandboxTool(
            SandboxWriteFileTool(agentName: agentName, home: home),
            runtimeManaged: true
        )
        registry.registerSandboxTool(
            SandboxExecTool(
                agentId: agentId,
                agentName: agentName,
                home: home,
                maxCommandsPerTurn: maxCmdsPerTurn,
                backgroundEnabled: config?.backgroundProcessEnabled == true
            ),
            runtimeManaged: true
        )
        registry.registerSandboxTool(
            SandboxProcessTool(agentId: agentId, agentName: agentName, home: home),
            runtimeManaged: true
        )
        registry.registerSandboxTool(
            SandboxInstallTool(agentId: agentId, agentName: agentName, home: home),
            runtimeManaged: true
        )

        // Secret management tools
        registry.registerSandboxTool(
            SandboxSecretCheckTool(agentId: agentId),
            runtimeManaged: true
        )
        registry.registerSandboxTool(
            SandboxSecretSetTool(agentId: agentId),
            runtimeManaged: true
        )

        registry.registerSandboxTool(
            SandboxPluginRegisterTool(agentId: agentId, agentName: agentName),
            runtimeManaged: true
        )
    }

    /// Register a single transient placeholder when sandbox is enabled but
    /// the container isn't ready yet. Gives the model exactly one tool it
    /// can call and get a clear "still initialising" envelope back, instead
    /// of either having an empty schema or hallucinating sandbox names that
    /// will fail with `toolNotFound`. The placeholder is registered as a
    /// runtime-managed sandbox tool so it gets swept by
    /// `unregisterAllBuiltinSandboxTools()` the moment real sandbox tools
    /// come online.
    @MainActor
    static func registerInitPending(agentId: UUID) {
        ToolRegistry.shared.registerSandboxTool(
            SandboxInitPendingTool(agentId: agentId),
            runtimeManaged: true
        )
    }

    // No `unregisterAll()` here on purpose — tear-down goes through
    // `ToolRegistry.unregisterAllBuiltinSandboxTools()`, which uses the
    // registry's live `builtInSandboxToolNames` set so it can't drift
    // from what `register(...)` actually installed.
}

// MARK: - sandbox_init_pending (placeholder while sandbox boots)

extension BuiltinSandboxTools {
    /// Name of the placeholder tool registered while the sandbox container
    /// awaits first-use provisioning. Exposed so the prompt composer can keep
    /// it transient without duplicating the literal.
    public static let initPendingToolName = "sandbox_init_pending"
}

/// Placeholder tool registered when sandbox is enabled but the container
/// isn't running yet. Calling it awaits the on-demand boot (the sandbox chip
/// defaults ON but a never-set-up sandbox stays un-provisioned until first
/// use), then activates the real sandbox schemas in the same agent run.
private struct SandboxInitPendingTool: OsaurusTool, @unchecked Sendable {
    let agentId: UUID
    let name = BuiltinSandboxTools.initPendingToolName
    let description =
        "Start and provision the sandbox on first use. This call waits for startup; on "
        + "success the real file, shell, and enabled sandbox control tools become callable "
        + "in the next step of this run. Do not invent or guess sandbox tool names."

    var parameters: JSONValue? {
        .object(["type": .string("object"), "properties": .object([:])])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let context = await SandboxToolRequestContext.resolve(
            fallbackAgentId: agentId.uuidString,
            fallbackAgentName: SandboxAgentProvisioner.linuxName(for: agentId.uuidString)
        )
        if let rejection = context.rejection(for: .autonomous, tool: name) {
            return rejection
        }
        guard let requestAgentId = context.agentUUID else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message: "Sandbox provisioning requires a valid current agent.",
                tool: name,
                retryable: false
            )
        }
        let progressTask = ChatExecutionContext.currentToolCallId.map(Self.publishStartupProgress)
        defer { progressTask?.cancel() }
        do {
            try await SandboxToolRegistrar.shared.provisionOnDemand(for: requestAgentId)
            try Task.checkCancellation()

            // Publish only the newly available, request-authorized public
            // surface. Backend `sandbox_*` adapters remain private behind the
            // stable workspace names. The execution loop drains this buffer
            // immediately after the placeholder returns.
            let specs = await MainActor.run {
                let mode = ExecutionMode.sandbox(hostRead: nil)
                let snapshot = AgentConfigSnapshot.capture(agentId: requestAgentId)
                let visibleControl = SystemPromptComposer.visibleSandboxControlPlaneToolNames(
                    snapshot: snapshot,
                    executionMode: mode
                )
                let visibleNames = ToolRegistry.coreWorkspaceToolNames
                    .union(visibleControl)
                    .subtracting([BuiltinSandboxTools.initPendingToolName])
                return ToolRegistry.shared.alwaysLoadedSpecs(mode: mode)
                    .filter { visibleNames.contains($0.function.name) }
            }
            for spec in specs {
                await CapabilityLoadBuffer.shared.add(spec)
            }

            return ToolEnvelope.success(
                tool: name,
                result: [
                    "status": "ready",
                    "tools": specs.map(\.function.name),
                ]
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message:
                    "Sandbox could not be provisioned: \(error.localizedDescription). "
                    + "Open Sandbox settings to retry or inspect the startup failure.",
                tool: name,
                retryable: true
            )
        }
    }
}

extension SandboxInitPendingTool {
    /// Mirrors the sandbox's startup progress onto this call's chat row
    /// until cancelled, then clears it.
    static func publishStartupProgress(toolCallId: String) -> Task<Void, Never> {
        Task { @MainActor in
            defer { MCPToolProgressRegistry.shared.clear(toolCallId: toolCallId) }
            while !Task.isCancelled {
                let state = SandboxManager.State.shared
                let text =
                    state.currentActivity.flatMap { $0.isEmpty ? nil : $0 }
                    ?? state.journey?.inlineSummary(byteActivity: SandboxManager.formatByteActivity)
                    ?? state.provisioningPhase
                if let text, !text.isEmpty {
                    MCPToolProgressRegistry.shared.update(toolCallId: toolCallId, text: text)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

// MARK: - Path Validation

/// Back-compat path resolver used by call sites that already build their
/// own envelope. New tool bodies should use `requirePath(...)` so the
/// model gets a specific rejection reason.
private func validatePath(_ path: String, home: String) -> String? {
    SandboxPathSanitizer.sanitize(path, agentHome: home)
}

/// Validate a path argument; on rejection returns a fully-formed
/// `invalid_args` envelope carrying the sanitizer's reason (traversal,
/// dangerous char, outside roots, ...) so the model can self-correct.
internal func requirePath(
    _ path: String,
    home: String,
    field: String = "path",
    tool: String
) -> ArgumentRequirement<String> {
    switch SandboxPathSanitizer.validate(path, agentHome: home) {
    case .success(let resolved):
        return .value(resolved)
    case .failure(let rejection):
        var message = "Argument `\(field)` rejected: \(rejection.reason). Got `\(path)`."
        if let redirect = hostPathRedirectHint(path: path) {
            message += " " + redirect
        } else if rejection == .outsideAllowedRoots {
            // A sandbox path that is simply outside the agent home — most
            // often somewhere the model's OWN earlier `shell_run` put it
            // (`git clone` into `/tmp/...`). The bare rejection is a dead end:
            // in osaurus#2439 the model read it as the file tools being
            // broken and abandoned the read path entirely. `shell_run` still
            // reaches both sides, so name the one-step recovery.
            message +=
                " `shell_run` can still reach that path even though the file tools cannot: "
                + "copy it under the agent home first (e.g. "
                + "`cp -r \(path) \(home)/`) and then read it from there."
        }
        return .failure(
            ToolEnvelope.failure(
                kind: .invalidArgs,
                message: message,
                field: field,
                expected: "path under the agent home (relative or absolute under `\(home)`)",
                tool: tool
            )
        )
    }
}

/// macOS-distinctive absolute-path roots that cannot exist in the Linux
/// sandbox. Used to recognize a host path the model handed to a
/// `sandbox_*` tool by mistake. Excludes generic Linux roots
/// (`/etc`, `/usr`, `/var`, ...) so a legitimate sandbox read like
/// `/etc/os-release` is never misredirected.
private let macHostPathPrefixes = [
    "/Users/", "/Volumes/", "/Applications/", "/System/", "/Library/", "/private/",
]

/// When a sandbox-routed path tool is handed a path on the user's Mac,
/// say that nothing in this chat can reach it: every workspace tool in
/// sandbox mode runs inside the VM. Returns nil for relative paths and for
/// legitimate sandbox absolute paths (under the agent home, `/workspace`,
/// generic Linux roots).
internal func hostPathRedirectHint(path: String) -> String? {
    guard path.hasPrefix("/"), macHostPathPrefixes.contains(where: { path.hasPrefix($0) }) else { return nil }
    return hostPathOutsideSandboxMessage(path: path)
}

private func hostPathOutsideSandboxMessage(path: String) -> String {
    "`\(path)` looks like a path on the user's Mac. This chat works inside the sandbox, which cannot see "
        + "the Mac, and no tool here can reach that path. If the user wants it used, ask them to attach "
        + "that folder with Add folder in the chat input's + menu."
}

/// Refusal envelope for a raw sandbox read of a binary document package
/// (PDF, Word, Excel, PowerPoint, …). The sandbox route has no document
/// extraction — that lives on the host `file_read` route, which is
/// unreachable while the sandbox is on — so the raw bytes would only
/// produce an undecodable blob. Returns `nil` for anything else.
internal func sandboxBinaryDocumentRefusal(path: String, tool: String) -> String? {
    let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
    guard !ext.isEmpty, WorkspaceFileFormatPolicy.prefersDocumentExtraction(ext) else {
        return nil
    }
    let label = ext == "pdf" ? "PDF" : ".\(ext) document"
    let hostServed = WorkspaceShareRoute.servesRead(extension: ext)
    let pivot: String
    if hostServed {
        // The format IS supported — the file just isn't where the host can
        // reach it (outside `/workspace`, or missing).
        pivot =
            "Documents under `/workspace/...` (your sandbox home or `/workspace/shared`) are read "
            + "directly — text is extracted from PDF/Word/PowerPoint and XLSX is previewed. "
            + "This path is outside the share or does not exist: copy it under your sandbox home "
            + "(`cp` via the shell tool) and read it from there. "
    } else {
        pivot = "No built-in reader exists for .\(ext); "
    }
    return ToolEnvelope.failure(
        kind: .invalidArgs,
        message:
            "`\(path)` is a \(label). " + pivot
            + "If this document belongs to a knowledge collection, "
            + "read its text with `read_knowledge` using the collection-relative path from "
            + "`search_knowledge` / `list_knowledge`. Otherwise extract the text inside the "
            + "sandbox with the shell tool (e.g. `pdftotext`, or Python with `pypdf` / "
            + "`python-docx` / `openpyxl`) and read the output file.",
        field: "path",
        expected:
            "a text file, a document under `/workspace/...`, or a document read via `read_knowledge` / shell extraction",
        tool: tool,
        retryable: false,
        metadata: [
            "extension": ext,
            "readable_formats": WorkspaceFileFormatPolicy.readableFormatsSummary,
        ]
    )
}

/// A sandbox read was pointed at a directory, so `cat` fails with
/// "Is a directory". The model wanted to *list* it.
internal func sandboxDirectoryReadHint(stderr: String) -> String? {
    guard stderr.lowercased().contains("is a directory") else { return nil }
    return
        "That path is a directory, not a file. To list a directory inside the "
        + "sandbox, use `file_read` or `file_search` with `target=\"files\"`."
}

// MARK: - Combined-mode file routing
//
// In combined mode (`.sandbox(hostRead:)`) the host `file_*` tools are the
// single read family the model sees (the redundant `sandbox_read_file` /
// `sandbox_search_files` are hidden). They become path-routed: an absolute
// `/workspace/...` path is served from the Linux sandbox via the bridge
// below; everything else (relative or host-absolute) stays on the host
// workspace. The bridge is bound by `ToolRegistry.execute` only in
// combined mode, so plain folder and plain sandbox modes are untouched.

/// Sandbox identity needed to run read/list/search commands as the agent
/// for combined-mode `/workspace/...` requests routed from the host
/// `file_*` tools. Bound on `ChatExecutionContext.sandboxReadBridge`.
public struct SandboxReadBridge: Sendable {
    public let agentId: String
    public let agentName: String
    public let home: String
    public let maxCommandsPerTurn: Int
    public let backgroundEnabled: Bool

    public init(
        agentId: String = "",
        agentName: String,
        home: String,
        maxCommandsPerTurn: Int = AutonomousExecConfig.default.maxCommandsPerTurn,
        backgroundEnabled: Bool = false
    ) {
        self.agentId = agentId
        self.agentName = agentName
        self.home = home
        self.maxCommandsPerTurn = maxCommandsPerTurn
        self.backgroundEnabled = backgroundEnabled
    }
}

/// Which filesystem a combined-mode `file_*` call targets. Absolute
/// `/workspace/...` paths (agent home + `/workspace/shared`) are the Linux
/// sandbox; relative paths and host-absolute paths are the host workspace.
public enum CombinedFileRoute: Sendable {
    case host
    case sandbox
}

/// Classify a `file_*` path argument for combined-mode routing.
public func combinedFileRoute(path: String) -> CombinedFileRoute {
    // A folder supplied by a background dispatch (Watcher / schedule /
    // plugin) is the run's only filesystem. Never divert a `/workspace/...`
    // request into the VM here: the host tool then rejects the absolute
    // path with its "relative to the working directory" envelope, which
    // steers the model back to the watched folder instead of handing it the
    // agent's sandbox home to report on.
    if ChatExecutionContext.hostFolderIsDispatchTarget {
        return .host
    }
    // In VM mode there is no host root at all, so relative paths naturally
    // resolve against the sandbox cwd. The old `/workspace` discriminator is
    // retained only for compatibility callers that still publish both roots.
    if ChatExecutionContext.sandboxReadBridge != nil,
        ChatExecutionContext.currentFolderRoot == nil
    {
        return .sandbox
    }
    return path.hasPrefix("/workspace") ? CombinedFileRoute.sandbox : CombinedFileRoute.host
}

private func encodeBridgeArgs(_ dict: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []),
        let json = String(data: data, encoding: .utf8)
    else { return "{}" }
    return json
}

/// Read a sandbox file for a combined-mode `file_read("/workspace/...")`
/// call. Translates the host `start_line`/`end_line` range to the sandbox
/// `start_line`/`line_count` convention and threads through `tail_lines` /
/// `max_chars`. Normalizes the sandbox `{content}` payload into the
/// host-style text envelope so `file_read` has one shape on both routes.
/// When the path is a directory (the read fails with "Is a directory"),
/// falls back to a depth-bounded listing — the unified `file_read` reads
/// files and lists directories on the sandbox route too.
internal func sandboxBridgeRead(
    _ bridge: SandboxReadBridge,
    path: String,
    startLine: Int,
    endLine: Int,
    tailLines: Int,
    maxChars: Int,
    maxDepth: Int
) async throws -> String {
    var args: [String: Any] = ["path": path]
    if tailLines > 0 {
        args["tail_lines"] = tailLines
    } else if startLine > 0 {
        args["start_line"] = startLine
        if endLine >= startLine { args["line_count"] = endLine - startLine + 1 }
    }
    if maxChars > 0 { args["max_chars"] = maxChars }
    let raw = try await SandboxReadFileTool(agentName: bridge.agentName, home: bridge.home)
        .execute(argumentsJSON: encodeBridgeArgs(args))
    if ToolEnvelope.isError(raw), raw.lowercased().contains("is a directory") {
        return try await sandboxBridgeList(bridge, path: path, maxDepth: maxDepth > 0 ? maxDepth : 3)
    }
    return normalizedFileEnvelope(raw, tool: "file_read", payloadKey: "content", emptyText: "(empty file)")
}

/// Whole-file sandbox read for `file_write`'s `source_path` on the
/// `/workspace` route: the same `SandboxReadFileTool` `file_read` uses for
/// text under `/workspace` (VM path sanitizer, agent-user permissions), in
/// its `max_chars: 0` whole-file mode (plain `cat`) so nothing is truncated.
/// Returns the reader's raw envelope; the caller re-attributes failures.
internal func sandboxBridgeReadWholeFile(
    _ bridge: SandboxReadBridge,
    path: String
) async throws -> String {
    try await SandboxReadFileTool(agentName: bridge.agentName, home: bridge.home)
        .execute(argumentsJSON: encodeBridgeArgs(["path": path, "max_chars": 0]))
}

/// List a sandbox directory for a combined-mode `file_read("/workspace/...")`
/// call on a directory path. Uses a depth-bounded `find` so `max_depth` is
/// honored (the filename-search tool can't bound depth) and returns a
/// host-style text envelope.
internal func sandboxBridgeList(
    _ bridge: SandboxReadBridge,
    path: String,
    maxDepth: Int
) async throws -> String {
    let resolvedReq = requirePath(path, home: bridge.home, tool: "file_read")
    guard case .value(let resolved) = resolvedReq else { return resolvedReq.failureEnvelope ?? "" }

    let depth = max(1, maxDepth)
    // `-printf '%y\t%p'` emits a type letter (`d`/`f`/...) + path per entry so
    // we can return a structured `{name, path, type}` listing instead of a
    // prose tree (GNU find on the Linux sandbox). The model copies an entry's
    // `path` straight into the next `file_read` call.
    let listCap = 500
    let command =
        "find '\(resolved)' -maxdepth \(depth) -printf '%y\\t%p\\n' 2>/dev/null | head -\(listCap)"
    let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
        bridge.agentName,
        command: command
    )
    guard result.succeeded else {
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return sandboxExecutionFailure(
            tool: "file_read",
            message:
                "Failed to list `\(resolved)`: "
                + (stderr.isEmpty ? "exit code \(result.exitCode)" : stderr),
            retryable: false
        )
    }
    let rawLines = result.stdout.split(separator: "\n", omittingEmptySubsequences: true)
    var entries: [[String: Any]] = []
    for raw in rawLines {
        let line = String(raw)
        guard let tab = line.firstIndex(of: "\t") else { continue }
        let typeLetter = line[line.startIndex ..< tab]
        let entryPath = String(line[line.index(after: tab)...])
        // `find` lists the search root itself first; it is not a child entry.
        if entryPath == resolved { continue }
        let type = typeLetter == "d" ? "directory" : "file"
        let name = (entryPath as NSString).lastPathComponent
        entries.append(["name": name, "path": entryPath, "type": type])
    }
    return ToolEnvelope.listing(
        tool: "file_read",
        path: resolved,
        entries: entries,
        truncated: rawLines.count >= listCap
    )
}

/// Search a sandbox path for a combined-mode `file_search(..., path:"/workspace/...")`
/// call. Mirrors the host semantics: `target="content"` escapes the
/// pattern to a literal (case-insensitive) substring match, retries regex
/// syntax unescaped when that finds nothing, and honors `file_pattern`
/// (-> sandbox `include`); `target="files"` is a filename glob. Normalizes
/// the sandbox `{matches}` payload into a host-style text envelope.
internal func sandboxBridgeSearch(
    _ bridge: SandboxReadBridge,
    pattern: String,
    path: String,
    target: String,
    filePattern: String?,
    maxResults: Int,
    offset: Int = 0
) async throws -> String {
    // The sandbox search has no offset of its own: ask it for the page's
    // end plus one (so "more remain" is knowable without a full count) and
    // page the returned lines here, exactly like the host route.
    let requested = min(max(offset, 0) + max(maxResults, 1) + 1, ToolOutputCaps.searchMaxResults)
    var args: [String: Any] = [
        "path": path,
        "max_results": requested,
    ]
    if target == "files" {
        args["target"] = "files"
        args["pattern"] = pattern
    } else {
        args["target"] = "content"
        // Escape regex metacharacters so the sandbox `rg` route matches the
        // same literal substring the host route does.
        args["pattern"] = NSRegularExpression.escapedPattern(for: pattern)
        args["case_insensitive"] = true
        if let include = filePattern { args["include"] = include }
    }
    func search(_ args: [String: Any]) async throws -> String {
        try await SandboxSearchFilesTool(agentName: bridge.agentName, home: bridge.home)
            .execute(argumentsJSON: encodeBridgeArgs(args))
    }
    func matchLines(_ envelope: String) -> String {
        (ToolEnvelope.successPayload(envelope) as? [String: Any])?["matches"] as? String ?? ""
    }
    let raw = try await search(args)
    guard !ToolEnvelope.isError(raw) else { return relabelToolEnvelope(raw, tool: "file_search") }
    var matches = matchLines(raw)
    // The sandbox request always starts at match 0, so empty means no literal
    // match anywhere. `rg` prints nothing for a regex it rejects, which keeps
    // the literal answer.
    var regexRetried = false
    if target != "files", matches.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        FileSearchTool.ContentSearchPattern.regexRetry(pattern) != nil
    {
        var retryArgs = args
        retryArgs["pattern"] = pattern
        let retried = try await search(retryArgs)
        let retriedMatches = ToolEnvelope.isError(retried) ? "" : matchLines(retried)
        if !retriedMatches.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            matches = retriedMatches
            regexRetried = true
        }
    }
    let page = pageSandboxMatches(matches, offset: max(offset, 0), maxResults: max(maxResults, 1))
    let text = page.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? (page.offsetPastEnd
            ? "No matches at offset \(offset): the sandbox search returned \(page.available) match(es) (offsets 0–\(max(page.available - 1, 0))). Re-issue with a smaller `offset`."
            : "No matches found for '\(pattern)'")
        : (regexRetried ? "No literal match for '\(pattern)'; showing regular-expression matches.\n" : "")
            + page.text
    return ToolEnvelope.success(tool: "file_search", text: text, warnings: page.footer.map { [$0] })
}

/// One page of a sandbox `matches` text (one match per line), paged the way
/// the host `file_search` pages: drop the first `offset` lines, keep
/// `maxResults`, and describe the remainder with the host's footer so the
/// model re-issues with `offset: next_offset`. Pure and testable.
internal struct SandboxMatchesPage: Equatable {
    let text: String
    let returned: Int
    let available: Int
    let nextOffset: Int?
    let offsetPastEnd: Bool
    var footer: String? {
        guard let nextOffset else { return nil }
        return "[returned=\(returned), offset=\(nextOffset - returned), next_offset=\(nextOffset) — more matches exist. "
            + "Call file_search again with `offset: \(nextOffset)` (same pattern/path/max_results) to continue, "
            + "or narrow with `path` / `file_pattern`.]"
    }
}

internal func pageSandboxMatches(_ matches: String, offset: Int, maxResults: Int) -> SandboxMatchesPage {
    let lines = matches.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    guard offset < lines.count else {
        return SandboxMatchesPage(text: "", returned: 0, available: lines.count, nextOffset: nil, offsetPastEnd: !lines.isEmpty)
    }
    let end = min(offset + maxResults, lines.count)
    let page = Array(lines[offset..<end])
    let more = lines.count > end
    var text = page.joined(separator: "\n")
    let next = more ? end : nil
    if let next {
        text += "\n\n[returned=\(page.count), offset=\(offset), next_offset=\(next) — more matches exist. "
            + "Call file_search again with `offset: \(next)` (same pattern/path/max_results) to continue, "
            + "or narrow with `path` / `file_pattern`.]"
    }
    return SandboxMatchesPage(text: text, returned: page.count, available: lines.count, nextOffset: next, offsetPastEnd: false)
}

/// Write or edit a sandbox file for a WRITABLE-combined-mode
/// `file_write` / `file_edit` call on a `/workspace/...` path. Forwards
/// the (already-validated) arguments to the sandbox writer — presence of
/// `old_string` selects the in-place edit branch, exactly like the host
/// tools' argument shapes — and re-labels the success envelope with the
/// calling tool's name so each tool has one output shape on both routes.
internal func sandboxBridgeWrite(
    _ bridge: SandboxReadBridge,
    tool: String,
    args: [String: Any]
) async throws -> String {
    let raw = try await SandboxWriteFileTool(agentName: bridge.agentName, home: bridge.home)
        .execute(argumentsJSON: encodeBridgeArgs(args))
    guard !ToolEnvelope.isError(raw) else { return relabelToolEnvelope(raw, tool: tool) }
    // Warnings (relaxed-match notes, dry-run PREVIEW ONLY) are part of the
    // edit contract; keep them when re-labelling.
    let warnings = ToolEnvelope.warnings(raw)
    return ToolEnvelope.success(tool: tool, result: ToolEnvelope.successPayload(raw), warnings: warnings.isEmpty ? nil : warnings)
}

/// Route the public `shell_run` contract to the VM executor.
internal func sandboxBridgeExec(
    _ bridge: SandboxReadBridge,
    argumentsJSON: String
) async throws -> String {
    let raw = try await SandboxExecTool(
        agentId: bridge.agentId,
        agentName: bridge.agentName,
        home: bridge.home,
        maxCommandsPerTurn: bridge.maxCommandsPerTurn,
        backgroundEnabled: bridge.backgroundEnabled
    ).execute(argumentsJSON: argumentsJSON)
    return relabelToolEnvelope(raw, tool: "shell_run")
}

/// Re-shape a sandbox read/search success envelope into the host-style
/// text envelope the unified `file_*` tools return, so a given tool has
/// one output shape regardless of route. Sandbox failure envelopes (which
/// already carry the directory / host-path recovery hints) are forwarded
/// unchanged.
private func normalizedFileEnvelope(
    _ raw: String,
    tool: String,
    payloadKey: String,
    emptyText: String
) -> String {
    guard !ToolEnvelope.isError(raw) else { return relabelToolEnvelope(raw, tool: tool) }
    let value = (ToolEnvelope.successPayload(raw) as? [String: Any])?[payloadKey] as? String ?? ""
    let isEmpty = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    return ToolEnvelope.success(tool: tool, text: isEmpty ? emptyText : value)
}

private func relabelToolEnvelope(_ raw: String, tool: String) -> String {
    guard let data = raw.data(using: .utf8),
        var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else { return raw }
    object["tool"] = tool
    guard let encoded = try? JSONSerialization.data(withJSONObject: object),
        let result = String(data: encoded, encoding: .utf8)
    else { return raw }
    return result
}

/// Sandbox-tool success envelope (thin wrapper around `ToolEnvelope.success`).
private func sandboxSuccess(
    tool: String,
    result: Any? = nil,
    warnings: [String]? = nil
) -> String {
    ToolEnvelope.success(tool: tool, result: result, warnings: warnings)
}

/// Sandbox-tool failure envelope with `kind: execution_error`. Use this
/// for runtime failures (process exited non-zero, etc.); use
/// `ToolEnvelope.failure(kind: .invalidArgs, ...)` directly for argument
/// validation so the `field` / `expected` fields are populated.
private func sandboxExecutionFailure(
    tool: String,
    message: String,
    retryable: Bool = true
) -> String {
    ToolEnvelope.failure(
        kind: .executionError,
        message: message,
        tool: tool,
        retryable: retryable
    )
}

/// Compute the per-call warning list for a foreground shell execution.
/// Two cases the model wants flagged:
///   - `exit 0 + empty stdout + empty stderr + pipeline / 2>/dev/null` →
///     loud "no output" warning. Pre-pipefail this was the silent
///     `head` masking pattern; with pipefail on we still surface the
///     warning because suppressed stderr (`2>/dev/null`) means any
///     genuine error is invisible to the model.
///   - `exit 141` → soft SIGPIPE note. Common and benign for
///     `cmd | head -n N` patterns where the upstream had more output;
///     captured stdout is still trustworthy.
///
/// Internal — shared by `SandboxExecTool` and `ShellRunTool` so both
/// tools speak the same vocabulary.
internal func diagnosticWarnings(
    command: String,
    exitCode: Int32,
    stdout: String,
    stderr: String,
    workingDirectory: String? = nil,
    sandboxInstallAvailable: Bool? = nil
) -> [String] {
    var warnings: [String] = []
    let suspiciousEmpty =
        exitCode == 0
        && stdout.isEmpty
        && stderr.isEmpty
        && (command.contains("|") || command.contains("2>/dev/null"))
    if suspiciousEmpty {
        warnings.append(
            "Command exited 0 but produced no output. If you used `2>/dev/null` "
                + "in a pipeline, the upstream error was suppressed — re-run without "
                + "it to see what failed. (Pipefail is on, so a real upstream failure "
                + "would have set a non-zero exit; this looks like genuine empty "
                + "output OR redirected stderr.)"
        )
    }
    if exitCode == 141 {
        warnings.append(
            "A pipeline stage was terminated by SIGPIPE (exit 141). Usually safe "
                + "when piping into `head -n N` and the upstream had more data; the "
                + "captured stdout is still trustworthy."
        )
    }
    let canInstall =
        sandboxInstallAvailable
        ?? ChatExecutionContext.toolExecutionScope?.authorizedNames.contains("sandbox_install")
        ?? false
    if let hint = shellCommandFailureHint(
        command: command,
        exitCode: exitCode,
        stderr: stderr,
        sandboxInstallAvailable: canInstall
    ) {
        warnings.append(hint)
    }
    if let hint = sandboxExecHostPathHint(command: command, exitCode: exitCode, stderr: stderr) {
        warnings.append(hint)
    }
    if let hint = nestedSandboxToolchainHint(
        command: command,
        exitCode: exitCode,
        stdout: stdout,
        stderr: stderr
    ) {
        warnings.append(hint)
    }
    if let workingDirectory,
        let hint = shellWorkingDirectoryHint(
            command: command,
            workingDirectory: workingDirectory
        )
    {
        warnings.append(hint)
    }
    return warnings
}

/// Trusted-folder shell commands already start at the selected workspace.
/// Catch the common model failure where it copies a truncated absolute path
/// into a leading `cd`, then runs verification in the wrong directory.
internal func shellWorkingDirectoryHint(
    command: String,
    workingDirectory: String
) -> String? {
    let pattern = #"^\s*cd\s+(?:\"([^\"]+)\"|'([^']+)'|([^\s;&|]+))\s*(?:&&|;)"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
        let match = regex.firstMatch(
            in: command,
            range: NSRange(command.startIndex..., in: command)
        )
    else { return nil }

    let target = (1 ... 3).compactMap { index -> String? in
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: command) else {
            return nil
        }
        return String(command[swiftRange])
    }.first
    guard let target, target.hasPrefix("/") else { return nil }

    let cwd = URL(fileURLWithPath: workingDirectory).standardizedFileURL.path
    let destination = URL(fileURLWithPath: target).standardizedFileURL.path
    if destination == cwd {
        return
            "`shell_run` already starts in the working directory `\(cwd)`. "
            + "Omit the leading `cd` and run the command directly."
    }
    guard !destination.hasPrefix(cwd + "/") else { return nil }
    let temporaryRoots = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"]
    if temporaryRoots.contains(where: {
        destination == $0 || destination.hasPrefix($0 + "/")
    }) {
        return nil
    }
    return
        "`shell_run` started in `\(cwd)`, but the command changed to `\(destination)`. "
        + "That leaves the selected workspace and can make builds or tests inspect the wrong files. "
        + "Omit the leading `cd` unless an out-of-workspace read is intentional."
}

/// A shell command that named a `/Users/...`-style path ran inside the Linux
/// sandbox, which has no copy of the Mac's files, so it failed or came back
/// empty. Gated on a macOS host path in the command plus a missing-file or
/// empty signal so legitimate sandbox commands are never nagged.
internal func sandboxExecHostPathHint(
    command: String,
    exitCode: Int32,
    stderr: String
) -> String? {
    guard let path = macHostPath(in: command) else { return nil }
    let lowered = stderr.lowercased()
    let looksMissing =
        exitCode != 0
        && (lowered.contains("no such file")
            || lowered.contains("not found")
            || lowered.contains("cannot access")
            || lowered.isEmpty)
    guard looksMissing else { return nil }
    return hostPathOutsideSandboxMessage(path: path)
}

/// Detects macOS nested-Seatbelt failures when running `swift`, `swiftc`, or
/// `xcodebuild` inside `shell_run`'s host Seatbelt confinement. macOS rejects
/// nested `sandbox_apply` calls with EPERM, which breaks `swift-plugin-server`
/// (SwiftUI / Observation / Testing macro expansion) and SwiftPM manifest loading
/// unless the nested toolchain sandbox is disabled.
internal func nestedSandboxToolchainHint(
    command: String,
    exitCode: Int32,
    stdout: String,
    stderr: String
) -> String? {
    guard exitCode != 0 else { return nil }
    let combined = (stdout + "\n" + stderr).lowercased()
    let hasNestedSandboxFailure =
        combined.contains("sandbox_apply: operation not permitted")
        || combined.contains("swift-plugin-server")
        || (combined.contains("external macro implementation type") && combined.contains("malformed response"))
    let hasDerivedDataPermissionFailure =
        combined.contains("deriveddata")
        && (combined.contains("operation not permitted") || combined.contains("don’t have permission")
            || combined.contains("don't have permission"))
    guard hasNestedSandboxFailure || hasDerivedDataPermissionFailure else { return nil }

    let loweredCommand = command.lowercased()
    if hasDerivedDataPermissionFailure && !hasNestedSandboxFailure {
        return
            "`shell_run` confines writes to the working folder and `$TMPDIR`, so Xcode cannot write to "
            + "`~/Library/Developer/Xcode/DerivedData`. Pass `-derivedDataPath \"$TMPDIR/DerivedData\"` "
            + "to `xcodebuild`."
    }
    if loweredCommand.contains("xcodebuild") {
        return
            "`shell_run` already runs inside a macOS Seatbelt sandbox, and macOS forbids nested `sandbox-exec` "
            + "(which kills `swift-plugin-server` during Swift/SwiftUI macro expansion). "
            + "Retry `xcodebuild` with `OTHER_SWIFT_FLAGS='$(inherited) -disable-sandbox' "
            + "ENABLE_USER_SCRIPT_SANDBOXING=NO -derivedDataPath \"$TMPDIR/DerivedData\"` "
            + "(or for Swift packages, use `swift build --disable-sandbox -Xswiftc -disable-sandbox`)."
    }
    return
        "`shell_run` already runs inside a macOS Seatbelt sandbox, and macOS forbids nested `sandbox-exec` "
        + "(which breaks `swift-plugin-server` macro expansion and SwiftPM manifest sandboxing). "
        + "Pass `--disable-sandbox -Xswiftc -disable-sandbox` to `swift build`/`swift test`, "
        + "or `-disable-sandbox` to `swiftc`."
}

/// The first whitespace-delimited token in `command` that starts with a
/// macOS-distinctive root, quotes stripped.
private func macHostPath(in command: String) -> String? {
    for token in command.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
        let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`;|&()<>"))
        if macHostPathPrefixes.contains(where: { trimmed.hasPrefix($0) }) { return trimmed }
    }
    return nil
}

/// Lowercased stderr fragments that mark a shell-parse failure (as
/// opposed to an in-script runtime error). Matched case-insensitively.
private let shellParseSignatures = [
    "syntax error", "unexpected token", "unexpected eof", "unexpected end of file",
]

/// An interpreter followed by an inline-code flag — `python3 -c`,
/// `node -e`, `bash -c`, `sh -c`, `perl -e`, `ruby -e` — with flexible
/// whitespace. The signal that a command tried to inline a script.
private let interpreterInlineCodePattern = #"\b(python3?|node|bash|sh|perl|ruby)\s+-[ce]\b"#

/// Map a failed `sandbox_exec` to an actionable recovery hint for the
/// most common ways a local model mangles the `command` string. Returns
/// the single most-specific hint (branches are checked in priority order
/// so hints never stack or contradict), or nil when the failure isn't a
/// recognized shape — a raw runtime error or a syntax error the model
/// should just fix itself gets no hint.
///
/// Shapes, most-specific first:
///   1. Multi-line code mis-escaped into an interpreter `-c`/`-e` string.
///   2. Unterminated heredoc (`<<EOF` never closed).
///   3. Unbalanced / stray quote (the shell never found a closing quote).
public func shellCommandFailureHint(
    command: String,
    exitCode: Int32,
    stderr: String,
    sandboxInstallAvailable: Bool = false
) -> String? {
    guard exitCode != 0 else { return nil }
    let loweredStderr = stderr.lowercased()

    // Checked first: failed package-manager commands have a mode-aware
    // recovery path. In VM mode the dedicated installer is safer; in trusted
    // folder mode that tool is not callable, so only correct self-truncated
    // diagnostics instead of naming an unavailable function.
    if let hint = installFailureHint(
        command: command,
        sandboxInstallAvailable: sandboxInstallAvailable
    ) {
        return hint
    }
    if let hint = inlineCodeHint(command: command, stderr: loweredStderr) {
        return hint
    }
    if let hint = heredocHint(stderr: loweredStderr) {
        return hint
    }
    if let hint = unbalancedQuoteHint(stderr: loweredStderr) {
        return hint
    }
    return nil
}

/// Multi-line script embedded in a shell `-c` / `-e` string (e.g.
/// `python3 -c "…"`) whose escaping broke, so the shell mis-parsed the
/// code body. Requires BOTH a shell-parse signature AND an interpreter
/// inline-code flag, so a clean one-liner (`python3 -c 'print(1)'`) and
/// an in-script runtime error (`Traceback`) both stay silent.
private func inlineCodeHint(command: String, stderr loweredStderr: String) -> String? {
    guard shellParseSignatures.contains(where: { loweredStderr.contains($0) }) else { return nil }
    guard
        let regex = try? NSRegularExpression(pattern: interpreterInlineCodePattern, options: [.caseInsensitive]),
        regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil
    else { return nil }

    return
        "This looks like multi-line code embedded in a shell `-c` / `-e` "
        + "string whose escaping broke — the shell tried to parse your code "
        + "as commands (hence the syntax error). Don't re-escape it. "
        + "Use `file_write` to save the script (no shell escaping), "
        + "then `shell_run` to run that file (e.g. `python3 script.py`)."
}

/// Unterminated heredoc: the `<<DELIM` body was never closed, so the
/// shell read to end-of-input. bash surfaces this as a `here-document …
/// delimited by end-of-file` warning.
private func heredocHint(stderr loweredStderr: String) -> String? {
    guard
        loweredStderr.contains("here-document"),
        loweredStderr.contains("delimited by end-of-file") || loweredStderr.contains("unexpected eof")
    else { return nil }

    return
        "This looks like an unterminated heredoc — the `<<` delimiter was "
        + "never closed, so the shell read to end-of-input. For multi-line "
        + "file content, prefer `file_write` to create the file "
        + "directly instead of a shell heredoc."
}

/// Unbalanced / stray quote: the shell hit end-of-input still looking for
/// a closing quote (`bash: unexpected EOF while looking for matching `'`).
/// The common slip is wrapping the whole command in a quote.
private func unbalancedQuoteHint(stderr loweredStderr: String) -> String? {
    guard loweredStderr.contains("unexpected eof while looking for matching") else { return nil }

    // bash echoes the quote it wanted as the trailing token, e.g.
    // ``matching `"'`` (double) vs ``matching `''`` (single). Default to
    // single when we can't tell — it's the more common slip.
    let quote = loweredStderr.contains("matching `\"") ? "\"" : "'"
    return
        "Your command has an unbalanced \(quote) quote — the shell reached "
        + "end-of-input still looking for the closing \(quote). Check for a "
        + "stray or unclosed quote (a common slip is wrapping the WHOLE "
        + "command in quotes; pass it verbatim and quote only the arguments "
        + "that need it). For code or data with awkward quoting, "
        + "`file_write` avoids shell quoting entirely."
}

/// A bare package-manager install run directly through `sandbox_exec`
/// (e.g. `apk add curl`, `pip install numpy`, `npm install express`) that
/// failed. These skip the dedicated `sandbox_install` tool's index
/// refresh, venv/workspace bootstrap, retry harness, and per-agent
/// serialization — `apk` always fails unprivileged, and bare pip/npm are
/// exactly what produced the historical venv/`idealTree` breakages. Redirect
/// the model to `sandbox_install` with the matching `manager`.
///
/// Matched at a statement boundary (start, or after `&&` / `||` / `;` / `|`)
/// so an install string buried in an argument doesn't false-fire, and only
/// on failure (`shellCommandFailureHint` already gates on a non-zero exit)
/// so a working install is never nagged.
private func installFailureHint(
    command: String,
    sandboxInstallAvailable: Bool
) -> String? {
    func matches(_ pattern: String) -> Bool {
        guard
            let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return false }
        return regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)) != nil
    }

    let manager: String
    if matches(apkInstallPattern) {
        manager = "apk"
    } else if matches(pipInstallPattern) {
        manager = "pip"
    } else if matches(npmInstallPattern) {
        manager = "npm"
    } else {
        return nil
    }

    if sandboxInstallAvailable {
        return
            "This is a bare `\(manager)` install run through `shell_run`, which skips the "
            + "index refresh / venv / workspace bootstrap, retry harness, and per-agent "
            + "serialization (and `apk` needs root). Use `sandbox_install` with "
            + "`manager: \"\(manager)\"` and a `packages` array instead — e.g. "
            + "`{\"manager\": \"\(manager)\", \"packages\": [\"…\"]}`."
    }

    let truncated =
        matches(#"\|\s*(?:head|tail)\b"#)
        || matches(#"\|\s*sed\s+-n\b"#)
    guard truncated else { return nil }
    return
        "This failed `\(manager)` install truncated its own output with `head`, `tail`, or "
        + "`sed -n`, hiding the root error. Re-run the same host/project install without "
        + "that truncation and inspect the complete stdout/stderr. `sandbox_install` is not "
        + "callable in this request."
}

/// Statement-boundary prefix shared by the install detectors: start of
/// string or immediately after a shell separator, with optional `sudo`.
private let installStatementBoundary = #"(?:^|&&|\|\||;|\|)\s*(?:sudo\s+)?"#
private let apkInstallPattern = installStatementBoundary + #"apk\s+add\b"#
private let pipInstallPattern =
    installStatementBoundary + #"(?:pip3?|python3?\s+-m\s+pip)\s+install\b"#
private let npmInstallPattern =
    installStatementBoundary + #"(?:npm\s+(?:install|i|add)|yarn\s+add|pnpm\s+(?:add|install))\b"#

private let sandboxDefaultPATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

private func agentVenvPath(home: String) -> String {
    "\(home)/.venv"
}

/// Per-agent npm project workspace. `sandbox_npm_install` bootstraps a
/// `package.json` here and installs into `<workdir>/node_modules/`.
/// Isolating npm state under our namespace prevents leftover artefacts
/// from cross-contaminating the agent home and stops the well-known
/// "Tracker idealTree already exists" error that fires when `npm install`
/// runs over a stale `node_modules/.package-lock.json`.
private func agentNodeWorkdir(home: String) -> String {
    "\(home)/.osaurus/node_workspace"
}

/// The agent's secret values (key → value), for post-exec output
/// scrubbing. Same source `agentShellEnvironment` injects, minus variables
/// and the non-secret additions (PATH / VIRTUAL_ENV).
private func agentSecretValues(agentId: String) -> [String: String] {
    let step = SandboxStepScope.secrets
    guard let fallback = UUID(uuidString: agentId) else { return step }
    let agent = CredentialResolver.credentialAgent(fallback: fallback)
    return CredentialResolver.scrubValues(from: CredentialResolver.sandboxEnvironment(agentId: agent), agentId: agent)
        .merging(step) { agentValue, _ in agentValue }
}

private func agentShellEnvironment(agentId: String, home: String, cwd: String? = nil) -> [String: String] {
    var env = SandboxStepScope.environment
    if let fallback = UUID(uuidString: agentId) {
        env.merge(CredentialResolver.sandboxEnvironment(agentId: CredentialResolver.credentialAgent(fallback: fallback))) {
            step, _ in step
        }
    }
    let venvPath = agentVenvPath(home: home)
    let nodeWorkdir = agentNodeWorkdir(home: home)
    var pathEntries: [String] = []
    if let cwd, !cwd.isEmpty {
        pathEntries.append("\(cwd)/node_modules/.bin")
    }
    // The npm workdir's `node_modules/.bin` is always on PATH so installed
    // CLIs are reachable from any `sandbox_exec` cwd, mirroring how the
    // venv's `bin/` is unconditionally included below.
    pathEntries.append("\(nodeWorkdir)/node_modules/.bin")
    pathEntries.append("\(venvPath)/bin")
    pathEntries.append(sandboxDefaultPATH)
    env["VIRTUAL_ENV"] = venvPath
    env["PATH"] = pathEntries.joined(separator: ":")
    // npm libraries live in the per-agent workspace rather than each
    // caller's cwd. NODE_PATH makes `require("pkg")` / dynamic imports from
    // agent-authored files resolve the same packages whose CLIs are on PATH.
    env["NODE_PATH"] = "\(nodeWorkdir)/node_modules"
    return env
}

private func jsonResult(_ dict: [String: Any]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: dict, options: .osaurusCanonical),
        let json = String(data: data, encoding: .utf8)
    else { return "{}" }
    return json
}

/// Cap a stream's worth of text before it lands in the model's context.
/// Keeps the first 40% of the budget and the last 60% — tail bias matters
/// because the final lines of a process (errors, summary prints) are
/// usually the most important.
///
/// Default budget is `ToolOutputCaps.execStdout` (~12.5K tokens). When
/// the input fits under the budget the text is returned untouched.
///
/// Internal — `SandboxPluginTool` shares this so user-created plugin
/// runs cap their stdout/stderr the same way the built-in shell tools do.
internal func truncateForModel(_ text: String, maxChars: Int = ToolOutputCaps.execStdout) -> String {
    HeadTailTruncation.apply(text, cap: maxChars, headFraction: 0.4)
}

protocol SandboxToolCommandRunning: Sendable {
    func exec(
        user: String?,
        command: String,
        env: [String: String],
        cwd: String?,
        timeout: TimeInterval?,
        streamToLogs: Bool,
        logSource: String?,
        stdoutTee: (any Writer)?,
        stderrTee: (any Writer)?,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)?
    ) async throws -> ContainerExecResult

    func execAsRoot(
        command: String,
        target: SandboxExecTarget,
        timeout: TimeInterval?,
        streamToLogs: Bool,
        logSource: String?,
        stdoutTee: (any Writer)?,
        stderrTee: (any Writer)?
    ) async throws -> ContainerExecResult

    func execAsAgent(
        _ agentName: String,
        command: String,
        pluginName: String?,
        env: [String: String],
        timeout: TimeInterval?,
        streamToLogs: Bool,
        logSource: String?,
        stdoutTee: (any Writer)?,
        stderrTee: (any Writer)?,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)?
    ) async throws -> ContainerExecResult
}

private struct LiveSandboxToolCommandRunner: SandboxToolCommandRunning {
    func exec(
        user: String?,
        command: String,
        env: [String: String] = [:],
        cwd: String? = nil,
        timeout: TimeInterval? = 30,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)? = nil
    ) async throws -> ContainerExecResult {
        try await SandboxManager.shared.exec(
            user: user,
            command: command,
            env: env,
            cwd: cwd,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee,
            onProcessStarted: onProcessStarted
        )
    }

    func execAsRoot(
        command: String,
        target: SandboxExecTarget,
        timeout: TimeInterval? = 60,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil
    ) async throws -> ContainerExecResult {
        try await SandboxManager.shared.execAsRoot(
            command: command,
            target: target,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee
        )
    }

    func execAsAgent(
        _ agentName: String,
        command: String,
        pluginName: String? = nil,
        env: [String: String] = [:],
        timeout: TimeInterval? = 30,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)? = nil
    ) async throws -> ContainerExecResult {
        try await SandboxManager.shared.execAsAgent(
            agentName,
            command: command,
            pluginName: pluginName,
            env: env,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee,
            onProcessStarted: onProcessStarted
        )
    }
}

actor SandboxToolCommandRunnerRegistry {
    static let shared = SandboxToolCommandRunnerRegistry()

    private var runner: any SandboxToolCommandRunning = LiveSandboxToolCommandRunner()

    func setRunner(_ runner: any SandboxToolCommandRunning) {
        self.runner = runner
    }

    func reset() {
        runner = LiveSandboxToolCommandRunner()
    }

    func exec(
        user: String? = nil,
        command: String,
        env: [String: String] = [:],
        cwd: String? = nil,
        timeout: TimeInterval? = 30,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)? = nil
    ) async throws -> ContainerExecResult {
        try await runner.exec(
            user: user,
            command: command,
            env: env,
            cwd: cwd,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee,
            onProcessStarted: onProcessStarted
        )
    }

    func execAsRoot(
        command: String,
        target: SandboxExecTarget,
        timeout: TimeInterval? = 60,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil
    ) async throws -> ContainerExecResult {
        try await runner.execAsRoot(
            command: command,
            target: target,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee
        )
    }

    func execAsAgent(
        _ agentName: String,
        command: String,
        pluginName: String? = nil,
        env: [String: String] = [:],
        timeout: TimeInterval? = 30,
        streamToLogs: Bool = false,
        logSource: String? = nil,
        stdoutTee: (any Writer)? = nil,
        stderrTee: (any Writer)? = nil,
        onProcessStarted: (@Sendable (ProcessHandle) -> Void)? = nil
    ) async throws -> ContainerExecResult {
        try await runner.execAsAgent(
            agentName,
            command: command,
            pluginName: pluginName,
            env: env,
            timeout: timeout,
            streamToLogs: streamToLogs,
            logSource: logSource,
            stdoutTee: stdoutTee,
            stderrTee: stderrTee,
            onProcessStarted: onProcessStarted
        )
    }
}

/// Build the standard envelope for an install-style tool. Success carries the
/// installed names without verbose logs; failure carries requested names,
/// classification, correction guidance, and truncated combined output.
/// `retried` is `true` when the recovery harness ran a cleanup + second
/// attempt; surfaced on BOTH the success and failure paths so the model
/// (or downstream tooling) can branch on retry status without parsing
/// prose. On the failure path it also rides the `metadata` bag.
private func installResultEnvelope(
    tool: String,
    manager: String,
    packages: [String],
    result: ContainerExecResult,
    retried: Bool = false
) -> String {
    if result.succeeded {
        // Drop the verbose installer log on success — it's pure noise in
        // the model's context (resolved-dependency trees, progress bars).
        // The `installed` list + a one-line summary is all the model needs;
        // failures below still carry full output for debugging.
        var payload: [String: Any] = [
            "installed": packages,
            "manager": manager,
            "exit_code": Int(result.exitCode),
            "summary": "Installed \(packages.count) package(s): \(packages.joined(separator: ", ")).",
        ]
        if retried { payload["retried"] = true }
        return ToolEnvelope.success(tool: tool, result: payload)
    }
    let combined = truncateForModel(
        installCombinedOutput(result),
        maxChars: ToolOutputCaps.execRetryCombined
    )
    let classification = InstallFailureClassifier.classify(manager: manager, result: result)
    let stage = retried ? "after retry" : ""
    let header =
        stage.isEmpty
        ? "Install failed (exit \(result.exitCode))"
        : "Install failed \(stage) (exit \(result.exitCode))"
    return ToolEnvelope.failure(
        kind: .executionError,
        message:
            "\(header). Combined output: "
            + combined.trimmingCharacters(in: .whitespacesAndNewlines)
            + " Recovery: \(classification.hint)",
        tool: tool,
        retryable: classification.retryable,
        metadata: [
            "manager": manager,
            "requested": packages,
            "retried": retried,
            "failure_class": classification.kind,
            "exit_code": Int(result.exitCode),
        ]
    )
}

/// Build a failure envelope for the rare case where the recovery
/// harness's own cleanup step threw. Carries both the original
/// install output and the cleanup error so the model has the full
/// "first attempt failed AND recovery couldn't even run" picture
/// instead of a generic `execution_error` from `ToolEnvelope.fromError`.
private func installCleanupFailureEnvelope(
    tool: String,
    manager: String,
    packages: [String],
    firstAttempt: ContainerExecResult,
    cleanupError: Error
) -> String {
    let firstCombined = truncateForModel(
        installCombinedOutput(firstAttempt),
        maxChars: ToolOutputCaps.execFirstAttemptCombined
    )
    return ToolEnvelope.failure(
        kind: .executionError,
        message:
            "Install failed (exit \(firstAttempt.exitCode)) and recovery cleanup also "
            + "failed: \(cleanupError.localizedDescription). First attempt output: "
            + firstCombined.trimmingCharacters(in: .whitespacesAndNewlines),
        tool: tool,
        retryable: true,
        metadata: [
            "manager": manager,
            "requested": packages,
            "retried": false,
            "cleanup_failed": true,
            "failure_class": "cleanup_failed",
            "exit_code": Int(firstAttempt.exitCode),
        ]
    )
}

/// Run an install operation; if its first failure matches a known
/// stale-state signature, run a tool-specific cleanup and retry once.
///
/// Centralised here so npm / pip / apk all get the same retry semantics
/// and the same `retried`-flag surface in their result envelope. The
/// caller supplies the signature predicate AND the cleanup body — both
/// run in the same exec context as the install (agent for npm/pip,
/// root for apk) so the cleanup can drop lockfiles or refresh caches
/// without escalating privilege.
///
/// If the cleanup body itself throws (rare — our cleanups all `|| true`
/// or run defensively), we wrap that as a structured failure envelope
/// rather than letting the throw propagate to a generic
/// `ToolEnvelope.fromError(...)`. That keeps the install context
/// (packages list, first-attempt output) reachable for the model.
///
/// Closure parameters are `@Sendable` so the helper can be invoked
/// from within a `@Sendable` context (which is what the install tools
/// do when wrapping themselves in `SandboxInstallLock.serialize`).
private func runInstallWithRecovery(
    tool: String,
    manager: String,
    packages: [String],
    attempt: @Sendable () async throws -> ContainerExecResult,
    isRecoverable: @Sendable (ContainerExecResult) -> Bool,
    cleanup: @Sendable () async throws -> Void,
    onSuccess: (@Sendable ([String]) -> Void)? = nil
) async throws -> String {
    let first = try await attempt()
    if first.succeeded || !isRecoverable(first) {
        if first.succeeded { onSuccess?(packages) }
        return installResultEnvelope(
            tool: tool,
            manager: manager,
            packages: packages,
            result: first,
            retried: false
        )
    }
    do {
        try await cleanup()
    } catch {
        return installCleanupFailureEnvelope(
            tool: tool,
            manager: manager,
            packages: packages,
            firstAttempt: first,
            cleanupError: error
        )
    }
    let second = try await attempt()
    if second.succeeded { onSuccess?(packages) }
    return installResultEnvelope(
        tool: tool,
        manager: manager,
        packages: packages,
        result: second,
        retried: true
    )
}

/// Substring matchers for each installer's well-known stale-state errors.
/// Substrings (not regex) so the test surface stays readable; if a model
/// hits a third variant we widen the array rather than adding a new branch.
private enum InstallRecoverableErrors {
    static let npm: [String] = [
        // npm 9+ arborist tracker bug — fires when a previous install
        // left `node_modules/.package-lock.json` half-written.
        "Tracker \"idealTree\" already exists",
        "Tracker \"idealTree\" doesn't exist",
        // Filesystem layer signs of a previous interrupted install.
        "EEXIST: file already exists",
        "ENOTEMPTY",
        "ELOCKED",
    ]

    static let pip: [String] = [
        "ReadTimeoutError",
        "Temporary failure in name resolution",
        "Network is unreachable",
        "RemoteDisconnected",
        // distutils-shaped legacy installs that pip refuses to remove
        // without `--ignore-installed`. Cleanup just clears cache so a
        // fresh download retries. Pinned to the full distutils marker
        // (not the looser `"Cannot uninstall"` prefix) so unrelated
        // pip errors that mention "Cannot uninstall" don't trigger an
        // unnecessary cache purge + retry.
        "distutils installed project",
    ]

    static let apk: [String] = [
        "temporary error (try again later)",
        "unable to lock database",
    ]

    /// True when `result`'s combined stdout+stderr contains any of the
    /// supplied known-recoverable signatures.
    static func contains(_ result: ContainerExecResult, anyOf needles: [String]) -> Bool {
        let haystack = result.stdout + result.stderr
        return needles.contains { haystack.contains($0) }
    }
}

private func installCombinedOutput(_ result: ContainerExecResult) -> String {
    guard !result.stdout.isEmpty else { return result.stderr }
    guard !result.stderr.isEmpty else { return result.stdout }
    return result.stdout + (result.stdout.hasSuffix("\n") ? "" : "\n") + result.stderr
}

/// Classifies the final package-manager output, after the bounded internal
/// recovery attempt. `retryable` means an unchanged call may succeed later;
/// deterministic package/specifier errors therefore fail closed.
private enum InstallFailureClassifier {
    struct Classification {
        let kind: String
        let retryable: Bool
        let hint: String
    }

    private static let pipResolutionErrors = [
        "no matching distribution found for",
        "could not find a version that satisfies the requirement",
        "invalid requirement:",
        "is not a valid wheel filename",
        "not a valid editable requirement",
    ]
    private static let npmResolutionErrors = [
        "e404",
        "etarget",
        "einvalidpackagename",
        "no matching version found for",
        "invalid package name",
        "is not in this registry",
    ]
    private static let apkResolutionErrors = [
        "no such package",
        "unable to select packages",
        "breaks: world[",
    ]
    private static let transientErrors = [
        "timed out",
        "timeout",
        "temporary failure",
        "temporary error",
        "network is unreachable",
        "connection reset",
        "connection refused",
        "eai_again",
        "enetwork",
        "econnreset",
        "too many requests",
        "service unavailable",
        "unable to lock database",
        "readtimeouterror",
    ]

    static func classify(manager: String, result: ContainerExecResult) -> Classification {
        let output = installCombinedOutput(result).lowercased()
        let resolutionErrors: [String]
        switch manager {
        case "pip": resolutionErrors = pipResolutionErrors
        case "npm": resolutionErrors = npmResolutionErrors
        case "apk": resolutionErrors = apkResolutionErrors
        default: resolutionErrors = []
        }

        if resolutionErrors.contains(where: output.contains) {
            return Classification(
                kind: "package_resolution",
                retryable: false,
                hint:
                    "At least one requested package or version does not exist. "
                    + "Do not retry this request unchanged; correct or remove the invalid "
                    + "specifier, and try guessed alternatives separately."
            )
        }
        let managerRecoveryErrors: [String]
        switch manager {
        case "pip": managerRecoveryErrors = InstallRecoverableErrors.pip
        case "npm": managerRecoveryErrors = InstallRecoverableErrors.npm
        case "apk": managerRecoveryErrors = InstallRecoverableErrors.apk
        default: managerRecoveryErrors = []
        }
        if transientErrors.contains(where: output.contains)
            || managerRecoveryErrors.map({ $0.lowercased() }).contains(where: output.contains)
        {
            return Classification(
                kind: "transient",
                retryable: true,
                hint:
                    "The package manager reported a transient network or lock failure. "
                    + "Retry later if the sandbox network and package index are healthy."
            )
        }
        return Classification(
            kind: "execution",
            retryable: false,
            hint:
                "Inspect the output and change the package request or sandbox environment "
                + "before retrying; repeating the same call is not expected to help."
        )
    }
}

// MARK: - sandbox_read_file

private struct SandboxReadFileTool: OsaurusTool, @unchecked Sendable {
    let name = "sandbox_read_file"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.readFile }
    let description =
        "Read a file's contents from the sandbox. **Use this instead of `cat`/`head`/`tail` in `sandbox_exec`.** "
        + "Text is returned raw; PDF, Word, and PowerPoint documents are extracted to text, XLSX returns a cell "
        + "preview, and images are shown to vision models (OCR text otherwise) — call it on the document itself, "
        + "never `pdftotext`/`unzip` first. "
        + "Supports line ranges (`start_line` + `line_count`), log-style tails (`tail_lines`), and a per-call "
        + "character cap (`max_chars`). Pass either a path under the agent home (e.g. `notes.txt`) or an "
        + "absolute path inside the sandbox (e.g. `/workspace/shared/data.csv`). Surfaces stderr on failure."
    let agentName: String
    let home: String

    var parameters: JSONValue? {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "path": .object([
                    "type": .string("string"),
                    "description": .string(
                        "File path, relative to agent home or absolute under `\(home)` / `/workspace/shared`."
                    ),
                ]),
                "start_line": .object([
                    "type": .string("integer"),
                    "description": .string("1-based starting line to read"),
                ]),
                "line_count": .object([
                    "type": .string("integer"),
                    "description": .string("Number of lines to read from start_line"),
                ]),
                "tail_lines": .object([
                    "type": .string("integer"),
                    "description": .string("Read the last N lines, useful for logs"),
                ]),
                "max_chars": .object([
                    "type": .string("integer"),
                    "description": .string(
                        "Cap returned characters after line selection (default \(ToolOutputCaps.fileRead))"
                    ),
                ]),
            ]),
            "required": .array([.string("path")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let pathReq = requireString(
            args,
            "path",
            expected: "file path under the agent home or absolute under `\(home)` / `/workspace/shared`",
            tool: name
        )
        guard case .value(let path) = pathReq else { return pathReq.failureEnvelope ?? "" }

        let resolvedReq = requirePath(path, home: home, tool: name)
        guard case .value(let resolved) = resolvedReq else { return resolvedReq.failureEnvelope ?? "" }

        // Documents and images under the VirtioFS share are served by the
        // host extractors (PDF/Word/PowerPoint text, XLSX preview, image
        // attach/OCR) — the same coverage as a trusted-folder `file_read`.
        // Translate the sandbox `start_line`+`line_count` range to the host
        // `start_line`/`end_line` convention first.
        var hostArgs = args
        hostArgs.removeValue(forKey: "line_count")
        if let start = coerceInt(args["start_line"]), start > 0,
            let count = coerceInt(args["line_count"]), count > 0
        {
            hostArgs["end_line"] = start + count - 1
        }
        if let served = try await FileReadTool.readFromWorkspaceShare(
            path: resolved,
            home: home,
            args: hostArgs
        ) {
            return relabelToolEnvelope(served, tool: name)
        }

        // The sandbox read is a raw `head`/`sed`/`tail` over the bytes; a
        // PDF / Office package outside the share (or in a format with no
        // adapter) comes back as compressed streams that fail the UTF-8
        // decode and collapse to an empty or garbage read. The model then
        // saw an opaque failure and abandoned the document (osaurus#2680).
        // Refuse up front and name the working paths instead.
        if let refusal = sandboxBinaryDocumentRefusal(path: resolved, tool: name) {
            return refusal
        }

        let startLine = max(coerceInt(args["start_line"]) ?? 0, 0)
        let lineCount = max(coerceInt(args["line_count"]) ?? 0, 0)
        let tailLines = max(coerceInt(args["tail_lines"]) ?? 0, 0)
        // Default cap when the model omits `max_chars`: same budget as the
        // host `file_read`, so an unbounded `cat` of a generated artifact
        // can't blow the context in one call. An explicit `max_chars`
        // still overrides (already capped by the universal registry cap).
        let maxChars = coerceInt(args["max_chars"]).map { max($0, 0) } ?? ToolOutputCaps.fileRead

        let command: String
        if tailLines > 0 {
            command =
                maxChars > 0
                ? "tail -n \(tailLines) '\(resolved)' | head -c \(maxChars)"
                : "tail -n \(tailLines) '\(resolved)'"
        } else if startLine > 0 {
            let count = max(lineCount, 1)
            let endLine = startLine + count - 1
            command =
                maxChars > 0
                ? "sed -n '\(startLine),\(endLine)p' '\(resolved)' | head -c \(maxChars)"
                : "sed -n '\(startLine),\(endLine)p' '\(resolved)'"
        } else {
            command = maxChars > 0 ? "head -c \(maxChars) '\(resolved)'" : "cat '\(resolved)'"
        }

        let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
            agentName,
            command: command
        )
        guard result.succeeded else {
            // The model used to see this as `{path, content:"", size:0}` —
            // indistinguishable from an empty file. Surface the actual
            // stderr so it can react (file missing, permission denied, ...).
            let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = stderr.isEmpty ? "exit code \(result.exitCode)" : stderr
            var message = "Failed to read `\(resolved)`: \(detail)"
            if let hint = sandboxDirectoryReadHint(stderr: stderr) {
                message += " " + hint
            }
            return sandboxExecutionFailure(
                tool: name,
                message: message,
                retryable: false
            )
        }
        var payload: [String: Any] = [
            // `kind: "file"` so `AgentTaskState.classify` sees this as a
            // file read in plain-sandbox mode (progress signal + dedupe),
            // exactly like the folder `file_read` envelope.
            "kind": "file",
            "path": resolved,
            "content": result.stdout,
            "size": result.stdout.count,
        ]
        if startLine > 0 {
            payload["start_line"] = startLine
            payload["line_count"] = max(lineCount, 1)
        }
        if tailLines > 0 {
            payload["tail_lines"] = tailLines
        }
        if maxChars > 0 {
            payload["max_chars"] = maxChars
        }
        // Hitting the cap exactly almost always means the file continues —
        // flag it with a recovery path instead of a silent cut.
        if maxChars > 0, result.stdout.count >= maxChars {
            payload["truncated"] = true
            return sandboxSuccess(
                tool: name,
                result: payload,
                warnings: [
                    "Content truncated at \(maxChars) chars. Read the rest with `start_line`/`line_count`, `tail_lines`, or a larger `max_chars`."
                ]
            )
        }
        return sandboxSuccess(tool: name, result: payload)
    }
}

// MARK: - sandbox_search_files
//
// One tool, two targets: content (ripgrep) and filenames (find). Folded
// from the previously-separate `sandbox_search_files` + `sandbox_find_files`
// + `sandbox_list_directory` so the model has fewer tool names to pick
// between — less chance of "I called search_files when I wanted find_files".

private struct SandboxSearchFilesTool: OsaurusTool, @unchecked Sendable {
    let name = "sandbox_search_files"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.searchFiles }
    let description =
        "Search file contents OR find files by name. **Use this instead of `grep`/`rg`/`find`/`ls` "
        + "in `sandbox_exec`.** Pass `target=\"content\"` (default) for a regex search inside file "
        + "bodies, or `target=\"files\"` to find files by name (case-insensitive substring, e.g. `q4`; "
        + "use `*`/`?` for a glob like `*.py`, `test_*`). Cap output "
        + "with `max_results` (default 100, max 500). Returns `{matches: \"...\"}` for both targets."
    let agentName: String
    let home: String

    var parameters: JSONValue? {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "pattern": .object([
                    "type": .string("string"),
                    "description": .string(
                        "When `target=\"content\"`: ripgrep regex (e.g. `TODO|FIXME`). "
                            + "When `target=\"files\"`: filename to find (case-insensitive substring, "
                            + "e.g. `q4`; use `*`/`?` for a glob like `*.py`, `test_*`)."
                    ),
                ]),
                "target": .object([
                    "type": .string("string"),
                    "enum": .array([.string("content"), .string("files")]),
                    "description": .string(
                        "`content` searches inside file bodies (rg); `files` finds files by "
                            + "name (find). Default: `content`."
                    ),
                    "default": .string("content"),
                ]),
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Directory to search (default: agent home)"),
                    "default": .string("."),
                ]),
                "include": .object([
                    "type": .string("string"),
                    "description": .string(
                        "File glob filter for content searches (e.g. `*.py`). Ignored when "
                            + "`target=\"files\"` — use `pattern` directly."
                    ),
                ]),
                "context_lines": .object([
                    "type": .string("integer"),
                    "description": .string(
                        "Lines of context before/after each match (max 10). Content target only."
                    ),
                ]),
                "case_insensitive": .object([
                    "type": .string("boolean"),
                    "description": .string("Enable case-insensitive search. Content target only."),
                    "default": .bool(false),
                ]),
                "max_results": .object([
                    "type": .string("integer"),
                    "description": .string("Maximum lines of output (default 100, max 500)."),
                    "default": .number(100),
                ]),
            ]),
            "required": .array([.string("pattern")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let target = (args["target"] as? String)?.lowercased() ?? "content"
        let expectedPattern =
            target == "files"
            ? "filename glob (e.g. `*.py`, `test_*`)"
            : "ripgrep regex (e.g. `TODO|FIXME`)"

        let patternReq = requireString(args, "pattern", expected: expectedPattern, tool: name)
        guard case .value(let pattern) = patternReq else { return patternReq.failureEnvelope ?? "" }

        let path = args["path"] as? String ?? "."
        let resolvedReq = requirePath(path, home: home, tool: name)
        guard case .value(let resolved) = resolvedReq else { return resolvedReq.failureEnvelope ?? "" }

        let maxResults = coerceInt(args["max_results"]) ?? 100
        let cappedMax = max(1, min(maxResults, ToolOutputCaps.searchMaxResults))

        switch target {
        case "files":
            // A bare word becomes a case-insensitive substring (`*word*`); a
            // pattern with `*`/`?` is passed through as a case-insensitive
            // glob. Mirrors the host `findFilesByName` matching rule. A
            // pattern carrying `/` can never match a basename, so it matches
            // the path instead (`-ipath`) — same rule as the host route.
            let namePattern =
                FolderToolHelpers.patternHasGlobMetacharacters(pattern) ? pattern : "*\(pattern)*"
            let escapedPattern = shellEscapeSingleQuoted(namePattern)
            let findPredicate = pattern.contains("/") ? "-ipath" : "-iname"
            let cmd =
                "find '\(resolved)' -type f \(findPredicate) '\(escapedPattern)' 2>/dev/null | head -\(cappedMax)"
            let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: cmd
            )
            return searchSuccess(
                pattern: pattern,
                target: "files",
                resolved: resolved,
                matches: result.stdout,
                cappedMax: cappedMax
            )

        case "content":
            var cmd = "rg -n --no-heading"
            if coerceBool(args["case_insensitive"]) == true {
                cmd += " -i"
            }
            if let contextLines = coerceInt(args["context_lines"]), contextLines > 0 {
                cmd += " -C \(min(contextLines, 10))"
            }
            if let include = args["include"] as? String {
                cmd += " --glob '\(shellEscapeSingleQuoted(include))'"
            }
            // Single-quote-escape the pattern before shell interpolation.
            // Without this the model could pass `'; rm -rf $HOME; '` and
            // break out of the quotes (the path sanitizer doesn't apply
            // to free-form regex).
            cmd +=
                " '\(shellEscapeSingleQuoted(pattern))' '\(resolved)'"
                + " 2>/dev/null | head -\(cappedMax)"

            let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: cmd
            )
            return searchSuccess(
                pattern: pattern,
                target: "content",
                resolved: resolved,
                matches: result.stdout,
                cappedMax: cappedMax
            )

        default:
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Unsupported `target`: `\(target)`. Use `content` (search file bodies with rg) "
                    + "or `files` (find files by name).",
                field: "target",
                expected: "one of `content`, `files`",
                tool: name
            )
        }
    }

    /// Shared success shaping for both search targets: flags a result set
    /// that hit the `head -N` cut with `truncated: true` plus a narrowing
    /// hint, so the model knows the match list is incomplete instead of
    /// treating the cap as the full universe.
    private func searchSuccess(
        pattern: String,
        target: String,
        resolved: String,
        matches: String,
        cappedMax: Int
    ) -> String {
        let lineCount = matches.split(separator: "\n", omittingEmptySubsequences: true).count
        let truncated = lineCount >= cappedMax
        var payload: [String: Any] = [
            "pattern": pattern,
            "target": target,
            "path": resolved,
            "matches": matches,
        ]
        var warnings: [String] = []
        if truncated {
            payload["truncated"] = true
            warnings.append(
                "Results truncated at \(cappedMax) lines — more matches exist. Narrow with a more specific `pattern`, a deeper `path`, or "
                    + (target == "content" ? "an `include` glob." : "a tighter glob.")
            )
        }
        return sandboxSuccess(
            tool: name,
            result: payload,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }
}

/// Escape a string for safe interpolation inside a single-quoted shell
/// argument. Replaces every `'` with the standard `'\''` end-then-begin
/// trick. Used for free-form arguments (regex, glob) that the path
/// sanitizer does NOT cover.
private func shellEscapeSingleQuoted(_ s: String) -> String {
    s.replacingOccurrences(of: "'", with: "'\\''")
}

// MARK: - sandbox_write_file

// Internal (not private): writable combined mode routes host
// `file_write` / `file_edit` calls with `/workspace/...` paths through
// this tool via `sandboxBridgeWrite`.
internal struct SandboxWriteFileTool: OsaurusTool, @unchecked Sendable {
    let name = "sandbox_write_file"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.writeFile }
    let description =
        "Write a file, or edit it in place — always pass `path` (that exact key) as the FIRST argument. "
        + "Provide `content` to write/replace the whole file; use `mode: \"append\"` for additive changes. "
        + "For a large file, write a bounded first "
        + "chunk and use `mode: \"append\"` for later chunks; "
        + "provide `old_string` (+`new_string`) to replace one match, or `edits` (array of {old_string, new_string}) "
        + "to apply several replacements atomically in one call. **Use this instead of "
        + "`echo`/`cat` heredoc / `sed` / `awk` in `sandbox_exec`.** Creates parent directories as "
        + "needed. For an edit, `old_string` must match one location — include surrounding "
        + "context lines if needed; it fails if `old_string` is missing or matches multiple locations "
        + "(pass `replace_all: true` to change every occurrence). Small drift is tolerated when the match stays "
        + "unique (indentation, tabs vs spaces, blank-line count, curly vs straight quotes) and the result "
        + "reports `match_strategy`. `dry_run: true` previews the diff without writing. "
        + "Text of any extension is written as UTF-8; `.xlsx` is generated from CSV/TSV or JSON rows and "
        + "`.docx`/`.pdf` from Markdown or HTML, `.pptx` from Markdown (one slide per heading) — `content` only; "
        + "to change part of an existing .docx/.xlsx/.pptx/.pdf, pass `operations` instead of `content` (edited in place, "
        + "keeping formatting, styles and layout; e.g. .xlsx {\"op\": \"set_cells\", \"sheet\": \"Sheet1\", \"cells\": {\"B2\": 42}}; "
        + "`sandbox_read_file` previews the cells). Replacing an existing formatted .xlsx with `content` is refused. "
        + "For runnable code, verify the result before claiming it works; a truncated diff is only a shortened review preview, not a partial mutation."
    let agentName: String
    let home: String

    var mutatesSandboxWorkspace: Bool { true }
    /// `content: ""` truncates the file and `new_string: ""` deletes the match.
    var preservedEmptyStringArguments: Set<String> { ["content", "new_string"] }

    func declaredMutationTargets(argumentsJSON: String) -> [String]? {
        FileChangeCapture.declaredPaths(argumentsJSON, keys: ["path"])
    }

    var parameters: JSONValue? {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "path": .object([
                    "type": .string("string"),
                    "description": .string(
                        "File path, relative to agent home or absolute under `\(home)` / `/workspace/shared`."
                    ),
                ]),
                "content": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Whole-file contents (any length). Pass `\"\"` for an empty file. Omit when editing via `old_string`. Binary / NUL bytes are not safe — they ride a `printf` shell pipeline."
                    ),
                ]),
                "mode": .object([
                    "type": .string("string"),
                    "enum": .array([.string("overwrite"), .string("append")]),
                    "description": .string(
                        "Whole-file write mode (default: overwrite). Use append for additive changes or later chunks."
                    ),
                ]),
                "old_string": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Exact text to find and replace (must match exactly one location in the file). Present ⇒ in-place edit instead of whole-file write."
                    ),
                ]),
                "new_string": .object([
                    "type": .string("string"),
                    "description": .string(
                        "Replacement text for the `old_string` edit. Use `\"\"` to delete the match."
                    ),
                ]),
                "edits": .object([
                    "type": .string("array"),
                    "description": .string(
                        "Batch of {old_string, new_string} edits applied in order, atomically (all or none; max \(FileEditTool.maxBatchEdits)). Present ⇒ in-place edit; omit `old_string`/`new_string`."
                    ),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "old_string": .object(["type": .string("string")]),
                            "new_string": .object(["type": .string("string")]),
                        ]),
                        "required": .array([.string("old_string"), .string("new_string")]),
                    ]),
                ]),
                "operations": .object([
                    "type": .string("array"),
                    "description": .string(
                        "Documents only (.docx/.xlsx/.pptx/.pdf): in-place edit operations, the same as `file_edit` `operations` "
                            + "(e.g. .xlsx set_cells, insert_rows, delete_rows, add_sheet). Omit `content`."
                    ),
                    "items": .object(["type": .string("object")]),
                ]),
                "replace_all": .object([
                    "type": .string("boolean"),
                    "description": .string("Edit only: replace every occurrence instead of requiring a unique match (default false)."),
                ]),
                "dry_run": .object([
                    "type": .string("boolean"),
                    "description": .string("Edit only: preview the diff without writing (default false)."),
                ]),
            ]),
            "required": .array([.string("path")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let rawArgs) = argsReq else { return argsReq.failureEnvelope ?? "" }
        // Same filler tolerance as host `file_edit`: an empty `edits` array
        // next to `content` (whole-file write) or `old_string` is a
        // constrained-decoder artifact, not a batch request.
        var args = FileEditTool.droppingEditFormFillers(rawArgs)
        if args["content"] != nil, let edits = args["edits"],
            edits is NSNull || (edits as? [Any])?.isEmpty == true
        {
            args.removeValue(forKey: "edits")
        }

        let pathReq = requireString(
            args,
            "path",
            expected: "file path under the agent home or absolute under `\(home)` / `/workspace/shared`",
            tool: name
        )
        guard case .value(let path) = pathReq else { return pathReq.failureEnvelope ?? "" }

        let resolvedReq = requirePath(path, home: home, tool: name)
        guard case .value(let resolved) = resolvedReq else { return resolvedReq.failureEnvelope ?? "" }
        let ext = URL(fileURLWithPath: resolved).pathExtension.lowercased()

        // Generated documents (.xlsx/.docx/.pdf/.pptx) are rendered host-side into
        // the VirtioFS share — the shell pipeline below only carries text.
        // An in-place edit of a document is refused with the
        // read-then-regenerate pivot, like host `file_edit`.
        let isEdit = args["old_string"] != nil || args["edits"] != nil
        if WorkspaceShareRoute.servesWrite(extension: ext) {
            // Same in-place editor as host `file_edit` (`old_string` maps to run-aware text replacement on
            // .docx/.pptx), run on the share copy so formatting and layout survive.
            if args["operations"] != nil || isEdit, DocumentEditService.isEditable(ext) {
                return try await FileEditTool.editDocumentInWorkspaceShare(
                    path: resolved,
                    home: home,
                    args: args,
                    ext: ext,
                    dryRun: (args["dry_run"] as? Bool) ?? false,
                    replaceAll: (args["replace_all"] as? Bool) ?? false,
                    tool: name
                )
            }
            if isEdit,
                let rejection = WorkspaceWriteSafety.documentEditRejection(
                    path: path,
                    fileExtension: ext,
                    toolName: name,
                    regenerateHint: "call `\(name)` with `content` holding the complete new document."
                )
            {
                return rejection
            }
            if let content = args["content"] as? String {
                let mode = (args["mode"] as? String) ?? "overwrite"
                if let served = try await FileWriteTool.writeDocumentToWorkspaceShare(
                    path: resolved,
                    home: home,
                    content: content,
                    mode: mode,
                    dryRun: false,
                    tool: name
                ) {
                    return served
                }
            }
        }
        if let rejected = WorkspaceWriteSafety.structuredTextWriteRejection(
            path: path,
            fileExtension: ext,
            toolName: name
        ) {
            return rejected
        }

        // The presence of `old_string` / `edits` decides edit vs whole-file
        // write — the model picks the behavior from an argument it already
        // holds, not a separate tool name. (Decision-elimination test.)
        if isEdit {
            return try await editInPlace(args: args, resolved: resolved)
        }

        // Neither `content` nor `old_string`: nothing to write. Point the
        // model at the two valid shapes rather than failing opaquely.
        guard args["content"] != nil else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Provide `content` to write the whole file, or `old_string` (+`new_string`) / `edits` to "
                    + "edit matching text in place.",
                field: "content",
                expected: "`content` (whole-file write) or `old_string` + `new_string` / `edits` (in-place edit)",
                tool: name
            )
        }

        return try await writeWhole(args: args, resolved: resolved)
    }

    /// Largest quoted `printf` payload (UTF-8 bytes after single-quote
    /// escaping) sent in one shell command. The whole command is one `sh -c`
    /// argv string, and the Linux kernel refuses a single argv string above
    /// 128 KiB (`MAX_ARG_STRLEN`) with "Argument list too long" — so a
    /// larger `content` is written as a sequence of appends. This bounds one
    /// shell command, not the content.
    static let shellWritePartBytes = 96 * 1024

    /// `content` split into consecutive parts whose escaped form each fit in
    /// one `printf` command; splits fall on character boundaries so UTF-8
    /// sequences are never cut. Empty content is one empty part.
    static func shellWriteParts(_ content: String) -> [String] {
        guard !content.isEmpty else { return [""] }
        var parts: [String] = []
        var current = ""
        var currentBytes = 0
        for character in content {
            // `'` becomes `'\''` under `shellEscapeSingleQuoted`.
            let bytes = character == "'" ? 4 : character.utf8.count
            if currentBytes + bytes > shellWritePartBytes, !current.isEmpty {
                parts.append(current)
                current = ""
                currentBytes = 0
            }
            current.append(character)
            currentBytes += bytes
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// Whole-file write branch. Empty content is legitimate (truncate-to-zero).
    private func writeWhole(args: [String: Any], resolved: String) async throws -> String {
        let contentReq = requireString(
            args,
            "content",
            expected: "string of file contents (use `\"\"` for an empty file)",
            tool: name,
            allowEmpty: true
        )
        guard case .value(let content) = contentReq else { return contentReq.failureEnvelope ?? "" }
        var mode = "overwrite"
        if args["mode"] != nil {
            let modeReq = requireString(
                args,
                "mode",
                expected: "`overwrite` or `append`",
                tool: name
            )
            guard case .value(let requestedMode) = modeReq else {
                return modeReq.failureEnvelope ?? ""
            }
            guard requestedMode == "overwrite" || requestedMode == "append" else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`mode` must be `overwrite` or `append`.",
                    field: "mode",
                    expected: "`overwrite` or `append`",
                    tool: name
                )
            }
            mode = requestedMode
        }

        // Capture the pre-write content so the chat can render a diff card.
        let before = await readForDiff(resolved: resolved)
        let afterForDiff: String? =
            mode == "append"
            ? before.map { $0.content + content }
            : content

        // The parent directory is created by the first write's command, so
        // a write costs one exec into the VM per part.
        let dir = (resolved as NSString).deletingLastPathComponent
        let makeParent = "mkdir -p '\(shellEscapeSingleQuoted(dir))' && "

        // Append must not depend on the best-effort diff pre-read. A transient
        // read failure used to turn `before` into an empty string and then
        // overwrite the existing file with only the new chunk.
        // The content rides the command line, which the VM kernel caps per
        // argv string; a large write is issued as consecutive appends so the
        // size of `content` never decides whether the write succeeds.
        let parts = Self.shellWriteParts(content)
        for (index, part) in parts.enumerated() {
            let escaped = shellEscapeSingleQuoted(part)
            let redirect = (index == 0 && mode != "append") ? ">" : ">>"
            let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: (index == 0 ? makeParent : "") + "printf '%s' '\(escaped)' \(redirect) '\(resolved)'"
            )
            guard result.succeeded else {
                let position = parts.count > 1 ? " (part \(index + 1) of \(parts.count))" : ""
                return sandboxExecutionFailure(
                    tool: name,
                    message:
                        "Failed to write `\(resolved)`\(position): "
                        + result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
        return sandboxSuccess(
            tool: name,
            result: writeResult(
                resolved: resolved,
                before: before,
                after: afterForDiff,
                extra: [
                    "size": afterForDiff?.utf8.count ?? content.utf8.count,
                    "mode": mode,
                ]
            )
        )
    }

    /// In-place edit branch: the file is read back through the sandbox,
    /// the edits are applied host-side with the same matcher as `file_edit`
    /// (`FileEditTool.applyEdits`: tolerance cascade, atomic `edits`
    /// batches, `replace_all`, `dry_run`), and the whole result is written
    /// back in one shot. Nothing touches the file until every edit has
    /// resolved, so a failing edit leaves it untouched.
    private func editInPlace(args: [String: Any], resolved: String) async throws -> String {
        let requestedEdits: [(old: String, new: String)]
        switch FileEditTool().parseRequestedEdits(args, tool: name) {
        case .success(let edits): requestedEdits = edits
        case .failureEnvelope(let envelope): return envelope
        }
        let isBatch = args["edits"] != nil
        let replaceAll = coerceBool(args["replace_all"]) ?? false
        let dryRun = coerceBool(args["dry_run"]) ?? false

        guard let current = await readForDiff(resolved: resolved) else {
            return sandboxExecutionFailure(
                tool: name,
                message: "Could not read `\(resolved)` from the sandbox to apply the edit; nothing was changed."
            )
        }
        guard current.existed else {
            return ToolEnvelope.failure(
                kind: .notFound,
                message: "`\(resolved)` does not exist, so there is nothing to edit. Use `content` to create it.",
                field: "path",
                expected: "an existing file (pass `content` to create a new one)",
                tool: name,
                retryable: false
            )
        }

        let applied: FileEditTool.AppliedEdits
        switch FileEditTool.applyEdits(
            requestedEdits, to: current.content, replaceAll: replaceAll, isBatch: isBatch,
            relativePath: resolved, tool: name
        ) {
        case .success(let result): applied = result
        case .failureEnvelope(let envelope): return envelope
        }

        var extra: [String: Any] = [
            "replacements": applied.perEditReplacements.reduce(0, +),
            "match_strategy": applied.overallStrategy.rawValue,
            "matched_lines": applied.matchedLineLabels,
            "summary": Self.editSummary(before: current.content, after: applied.content, edits: requestedEdits.count),
        ]
        if isBatch {
            extra["edits_applied"] = applied.perEditReplacements
            extra["edit_strategies"] = applied.perEditStrategies.map(\.rawValue)
        }
        var warnings = applied.warnings

        if dryRun {
            warnings.append(
                "PREVIEW ONLY - nothing was written. The file is unchanged. "
                    + "Repeat the same call WITHOUT dry_run to apply the edit.")
            return sandboxSuccess(
                tool: name,
                result: writeResult(resolved: resolved, before: current, after: applied.content, extra: extra, dryRun: true),
                warnings: warnings
            )
        }

        if let failure = try await writeEditedContent(applied.content, to: resolved) {
            return failure
        }
        return sandboxSuccess(
            tool: name,
            result: writeResult(resolved: resolved, before: current, after: applied.content, extra: extra),
            warnings: warnings.isEmpty ? nil : warnings
        )
    }

    /// Largest single `printf` argument we hand the sandbox shell. Linux
    /// caps one argv string at 128 KiB (MAX_ARG_STRLEN); staying well under
    /// it keeps edits to big files working.
    private static let writeChunkBytes = 96 * 1024

    /// Write the fully-edited text back: chunks into a sibling temp file,
    /// then one `cat` into the target (keeps the target's inode, mode and
    /// owner — a plain `mv` would reset an executable script's `+x`). A
    /// failed chunk never reaches the target; the temp file is removed on
    /// every path. Returns a failure envelope, or nil on success.
    private func writeEditedContent(_ content: String, to resolved: String) async throws -> String? {
        let tmp = "\(resolved).osaurus-edit-\(UUID().uuidString.prefix(8)).tmp"
        var chunks: [String] = []
        var current = ""
        var currentBytes = 0
        for scalar in content.unicodeScalars {
            let width = String(scalar).utf8.count
            if currentBytes + width > Self.writeChunkBytes, !current.isEmpty {
                chunks.append(current)
                current = ""
                currentBytes = 0
            }
            current.unicodeScalars.append(scalar)
            currentBytes += width
        }
        chunks.append(current)

        for (index, chunk) in chunks.enumerated() {
            let redirect = index == 0 ? ">" : ">>"
            let result = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: "printf '%s' '\(shellEscapeSingleQuoted(chunk))' \(redirect) '\(tmp)'"
            )
            guard result.succeeded else {
                _ = try? await SandboxToolCommandRunnerRegistry.shared.execAsAgent(agentName, command: "rm -f '\(tmp)'")
                return sandboxExecutionFailure(
                    tool: name,
                    message:
                        "Failed to stage the edited `\(resolved)` (the file is unchanged): "
                        + result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            }
        }
        let splice = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
            agentName,
            command: "cat '\(tmp)' > '\(resolved)'; EC=$?; rm -f '\(tmp)'; exit $EC"
        )
        guard splice.succeeded else {
            return sandboxExecutionFailure(
                tool: name,
                message:
                    "Failed to write the edited `\(resolved)`: "
                    + splice.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return nil
    }

    /// One-line human summary in the shape the old in-place edit printed
    /// (`replaced N line(s) with M line(s)`), computed from the line-count
    /// delta so it is honest for batches and `replace_all` too.
    private static func editSummary(before: String, after: String, edits: Int) -> String {
        let beforeLines = before.split(separator: "\n", omittingEmptySubsequences: false).count
        let afterLines = after.split(separator: "\n", omittingEmptySubsequences: false).count
        let delta = afterLines - beforeLines
        let change = delta == 0 ? "same line count" : (delta > 0 ? "+\(delta) line\(delta == 1 ? "" : "s")" : "\(delta) line\(delta == -1 ? "" : "s")")
        return "applied \(edits) edit\(edits == 1 ? "" : "s") (\(change))"
    }

    /// Best-effort read of the current file for diffing. Returns nil on any exec
    /// failure — the diff is non-essential and must never block a write. The
    /// command prints a `1`/`0` existence marker line, then the raw contents.
    private func readForDiff(resolved: String) async -> (existed: Bool, content: String)? {
        let command = "if [ -f '\(resolved)' ]; then echo 1; cat '\(resolved)'; else echo 0; fi"
        guard
            let result = try? await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: command
            ),
            result.succeeded, !result.outputTruncated,
            let newline = result.stdout.firstIndex(of: "\n")
        else { return nil }
        let existed = String(result.stdout[..<newline]) == "1"
        let content = String(result.stdout[result.stdout.index(after: newline)...])
        return (existed, content)
    }

    /// Assembles the success-result dict, attaching a unified diff when both the
    /// before and after contents were captured. Keeps the existing model-facing
    /// fields (`size` / `summary`) via `extra`.
    private func writeResult(
        resolved: String,
        before: (existed: Bool, content: String)?,
        after: String?,
        extra: [String: Any],
        dryRun: Bool = false
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "path": resolved,
            "file_reference": [
                "kind": "workspace_file",
                "path": resolved,
                "exportable": true,
            ],
        ]
        dict.merge(extra) { _, new in new }
        if let setId = ChatExecutionContext.currentChangeSetId {
            dict["operation_id"] = setId.uuidString
        }
        var diffTruncated = false
        if let before, let after {
            let diff = WorkspaceWriteSafety.unifiedDiffText(
                old: before.content,
                new: after,
                path: resolved,
                existed: before.existed
            )
            dict["diff"] = diff.text
            dict["diff_truncated"] = diff.truncated
            diffTruncated = diff.truncated
            dict["dry_run"] = dryRun
            dict["action"] = before.existed ? "update" : "create"
            dict["content_sha256"] = WorkspaceWriteSafety.contentSHA256(after)
            if before.existed {
                dict["before_content_sha256"] =
                    WorkspaceWriteSafety.contentSHA256(before.content)
            }
        }
        WorkspaceWriteSafety.annotateMutationResult(
            &dict,
            path: resolved,
            dryRun: dryRun,
            diffTruncated: diffTruncated
        )
        return dict
    }
}

// MARK: - sandbox_exec
//
// One shell tool, foreground OR background via the `background` flag.
// Folded the previously-separate `sandbox_exec_background` in here so
// the model picks "run a command" and toggles a flag, rather than
// picking between two near-identical tool names.

internal struct SandboxExecTool: OsaurusTool, @unchecked Sendable {
    /// A background job's log stops growing here; the job keeps running and
    /// its later output is drained and discarded, so a chatty server can't
    /// fill the shared disk.
    static let backgroundLogCapBytes = 64 << 20

    /// The detached job's spawn command. The user's command is single-quoted
    /// inside a nested `bash -c` with `pipefail`, so a real upstream failure
    /// surfaces as the rightmost non-zero exit instead of being masked by the
    /// log cap. The command sits on its own line inside the group so a
    /// trailing `# comment` can't swallow the closing brace. `setsid` makes
    /// the wrapper a process-group leader so `kill -- -<pid>` takes down the
    /// whole job tree rather than orphaning the workload.
    static func backgroundCommand(_ command: String, cwd: String, logFile: String) -> String {
        let escaped = command.replacingOccurrences(of: "'", with: "'\\''")
        let cap = backgroundLogCapBytes
        let capFilter =
            "{ head -c \(cap); if IFS= read -r -n 1 _; then "
            + "printf \"\\n[osaurus: log capped at \(cap >> 20) MB; later output discarded]\\n\"; "
            + "cat > /dev/null; fi; }"
        return "cd '\(cwd)' && nohup setsid bash -c 'set -o pipefail; {\n\(escaped)\n} 2>&1 | \(capFilter)' "
            + "> \(logFile) 2>&1 & echo $!"
    }

    let name = "sandbox_exec"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.exec }
    let agentId: String
    let agentName: String
    let home: String
    let maxCommandsPerTurn: Int
    /// When false, the `background` flag is hidden from the schema, the
    /// background paragraph is dropped from the description, and a
    /// `background:true` call is rejected at runtime.
    let backgroundEnabled: Bool

    /// Built conditionally: the "Background (`background:true`)" paragraph
    /// only appears when the agent has opted into background jobs, so a
    /// background-off agent never sees an affordance it can't use.
    var description: String {
        let backgroundParagraph =
            backgroundEnabled
            ? """


            Background (`background:true`): returns a `pid` + `log_file` \
            immediately; the user can also tail and terminate via the chat card. \
            Use for servers, watchers, daemons that should outlive your call. \
            Then call `sandbox_process` to poll/wait/kill. Do NOT shell-background \
            yourself with `&` / `nohup` / `disown` — pass `background:true` so \
            the runtime can track it.
            """
            : ""
        return """
            Run a shell command (bash) in the agent's sandbox. **Reserve this for \
            builds, installs, git, processes, network calls, package managers, \
            and anything else that needs a shell.** For file IO, search, edit, \
            and write, prefer the dedicated `sandbox_*` tools (see the sandbox \
            tool dispatch in your instructions).

            Foreground (default): runs to completion; output streams live to the \
            chat and the user can press [Terminate] (surfaces `killed_by: "user"`). \
            Prefer ONE rich invocation (chained with `&&` / `;` / pipes) over many \
            round-trips.\(backgroundParagraph)

            Takes a single command LINE, passed verbatim — quote individual \
            arguments only, never the whole command. Multi-line scripts: \
            `sandbox_write_file` the script, then run the file. No built-in \
            timeout; pass `timeout: <seconds>` ONLY for a hard idle ceiling \
            (killed after N silent seconds). Output truncated at ~50KB \
            (head + tail kept). Per-turn command count is capped — chain inside \
            one call. Avoid `2>/dev/null` — pipefail is on and suppressed stderr \
            triggers an empty-output warning.
            """
    }

    /// Streaming exec opts out of the registry's wall-clock cap. Long
    /// commands rely on the user's [Terminate] button + the optional
    /// `timeout` (idle ceiling) as the safety net.
    var bypassRegistryTimeout: Bool { true }

    /// Arbitrary shell (mv/rm/redirects/build output) mutates the workspace.
    var mutatesSandboxWorkspace: Bool { true }

    var parameters: JSONValue? {
        // The "Ignored when `background:true`" caveat only makes sense when
        // the background flag is actually advertised.
        let timeoutDescription =
            "Optional idle-timeout in seconds. When set, the command is killed if it "
            + "produces no stdout/stderr output for this many seconds (resets on every "
            + "byte). When omitted, the command runs to completion — the user terminates "
            + "from the chat card if needed."
            + (backgroundEnabled ? " Ignored when `background:true`." : "")
        var properties: [String: JSONValue] = [
            "command": .object([
                "type": .string("string"),
                "description": .string("Shell command to run (single string, e.g. `wc -l src/*.swift`)."),
            ]),
            "cwd": .object([
                "type": .string("string"),
                "description": .string(
                    "Working directory. Defaults to your home (`\(home)`) — OMIT unless you "
                        + "need a different directory. Use a path relative to home (e.g. `src`) "
                        + "or absolute under your home; system paths like `/root` are rejected."
                ),
            ]),
            "timeout": .object([
                "type": .string("integer"),
                "description": .string(timeoutDescription),
            ]),
        ]
        // Background is opt-in: only advertise the flag when the agent has
        // `backgroundProcessEnabled`. Otherwise it never enters the schema.
        if backgroundEnabled {
            properties["background"] = .object([
                "type": .string("boolean"),
                "description": .string(
                    "When true, the command runs detached with stdout+stderr redirected to "
                        + "a per-job log under the agent home; the tool returns the pid + log "
                        + "path immediately. Use for long-lived processes (servers, watchers). "
                        + "Pair with `sandbox_process`."
                ),
                "default": .bool(false),
            ])
            properties["notify_on_exit"] = .object([
                "type": .string("boolean"),
                "description": .string(
                    "With `background`: when the process ends, its last log lines come back to you "
                        + "as a follow-up message in this conversation, even if the user has left it. "
                        + "Use for jobs that finish (builds, test runs), not servers. Do not poll as well."
                ),
                "default": .bool(false),
            ])
        }
        return .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object(properties),
            "required": .array([.string("command")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        // The process-wide instance was built for whichever agent registered
        // last. A request for another agent runs as that agent (Linux user,
        // home, keys and output scrubbing all follow the request).
        let context = await SandboxToolRequestContext.resolve(fallbackAgentId: agentId, fallbackAgentName: agentName)
        if context.isRequestBound, context.agentId != agentId {
            if let rejection = context.rejection(for: .autonomous, tool: name) { return rejection }
            return try await SandboxExecTool(
                agentId: context.agentId,
                agentName: context.agentName,
                home: context.home,
                maxCommandsPerTurn: context.config?.maxCommandsPerTurn ?? maxCommandsPerTurn,
                backgroundEnabled: context.config?.backgroundProcessEnabled == true
            ).execute(argumentsJSON: argumentsJSON)
        }
        return try await SandboxLogScrubbing.$secrets.withValue(agentSecretValues(agentId: agentId)) {
            try await run(argumentsJSON: argumentsJSON)
        }
    }

    private func run(argumentsJSON: String) async throws -> String {
        guard
            SandboxExecLimiter.shared.checkAndIncrement(
                agentName: agentName,
                limit: maxCommandsPerTurn
            )
        else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message:
                    "Per-turn command limit reached (\(maxCommandsPerTurn) commands). "
                    + "Wait until the next turn or chain steps inside one `shell_run` call.",
                tool: name,
                retryable: false
            )
        }

        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let cmdReq = requireString(
            args,
            "command",
            expected: "shell command string (e.g. `ls -la`)",
            tool: name
        )
        guard case .value(let command) = cmdReq else { return cmdReq.failureEnvelope ?? "" }

        // Resolve `cwd` strictly: if the model passed something, the path
        // sanitizer must accept it. Silent fallback to home (the previous
        // behaviour) ran the command in the wrong directory without telling
        // the model — caused subtle bugs that looked like missing files.
        let cwd: String
        if let cwdArg = args["cwd"] as? String, !cwdArg.isEmpty {
            let cwdReq = requirePath(cwdArg, home: home, field: "cwd", tool: name)
            guard case .value(let resolvedCwd) = cwdReq else { return cwdReq.failureEnvelope ?? "" }
            cwd = resolvedCwd
        } else {
            cwd = home
        }

        let background = coerceBool(args["background"]) ?? false
        let notifyOnExit = background && (coerceBool(args["notify_on_exit"]) ?? false)

        // Defense in depth: the schema strip is advisory, so a model that
        // passes `background:true` anyway when the agent hasn't opted in
        // gets a clear refusal instead of a silently-detached job.
        if background, !backgroundEnabled {
            return ToolEnvelope.failure(
                kind: .rejected,
                message:
                    "Background execution is disabled for this agent. Run the command in the "
                    + "foreground (omit `background`), or enable Background Processes in the "
                    + "agent's sandbox settings.",
                tool: name,
                retryable: false
            )
        }

        if background {
            // Detached job: start it, return pid + log path right away. The
            // 10s timeout here is just for the spawn shim — the spawned
            // process itself can run as long as it likes.
            let logFile = "\(home)/bg-\(UUID().uuidString.prefix(8)).log"
            let fullCmd = Self.backgroundCommand(command, cwd: cwd, logFile: logFile)

            let result = try await SandboxToolCommandRunnerRegistry.shared.exec(
                user: "agent-\(agentName)",
                command: fullCmd,
                env: agentShellEnvironment(agentId: agentId, home: home, cwd: cwd),
                cwd: cwd,
                timeout: 10,
                streamToLogs: true,
                logSource: agentName
            )
            let pid = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pid.isEmpty {
                await SandboxBackgroundJobs.shared.register(
                    agentName: agentName,
                    pid: pid,
                    logFile: logFile,
                    command: command
                )
                if SandboxBackend.current == .virtualMachine {
                    await SandboxManager.shared.backgroundJobStarted(agentName: agentName)
                }
                // The job's file mutations land after this tool call
                // returns, so the foreground capture can't see them.
                // Open a write-ahead capture now; the journal finalizes
                // it when the job exits/is killed (or after relaunch for
                // jobs that died with the previous run).
                if let sessionId = ChatExecutionContext.currentSessionId, !sessionId.isEmpty {
                    await FileChangeJournal.shared.beginBackgroundJob(
                        sessionId: sessionId,
                        agentName: agentName,
                        pid: pid,
                        toolName: name
                    )
                }
                // Tee the log file into the chat UI so background jobs
                // get the same Cursor-style live tail as foreground
                // ones. Terminate maps to `kill -<sig> <pid>` via
                // execAsRoot so the user can stop a runaway server
                // without leaving the chat.
                let toolCallId = ChatExecutionContext.currentToolCallId ?? UUID().uuidString
                // Asked to hear back: the end goes to the launching chat
                // through the inbox, which continues it even once released.
                let exitSession = notifyOnExit
                    ? ChatExecutionContext.currentSessionId.flatMap(UUID.init(uuidString:)) : nil
                let exitAgent = UUID(uuidString: agentId)
                var onExit: (@Sendable (Bool, String) async -> Void)?
                if let sessionId = exitSession {
                    // Taken now, while this call's secret scope is bound.
                    let secrets = agentSecretValues(agentId: agentId)
                    onExit = { killedByUser, tail in
                        let scrubbed = BackgroundExecLogTail.trimmed(SecretScrubber.scrub(tail, secrets: secrets))
                        let text = HostContinuationInbox.processEndedMessage(
                            command: command, pid: pid, killedByUser: killedByUser, logTail: scrubbed)
                        await MainActor.run {
                            HostContinuationInbox.shared.add(text: text, sessionId: sessionId, agentId: exitAgent)
                        }
                    }
                }
                await registerBackgroundLiveExec(
                    toolCallId: toolCallId,
                    pid: pid,
                    command: command,
                    inContainerLogPath: logFile,
                    agentName: agentName,
                    onExit: onExit
                )
            }
            return sandboxSuccess(
                tool: name,
                result: [
                    "pid": pid,
                    "log_file": logFile,
                    "cwd": cwd,
                    "background": true,
                ]
            )
        }

        // Foreground timeout: optional inactivity ceiling. When the
        // model omits `timeout`, we pass nil all the way down so
        // `waitWithInactivityTimeout` falls back to `process.wait()`
        // with no idle check. The user's [Terminate] button is the
        // primary control for runaway commands.
        let idleTimeout: TimeInterval? = coerceInt(args["timeout"]).map(TimeInterval.init)

        // Live streaming wiring: register a LiveExecRegistry entry
        // BEFORE the runner blocks. The chat layer observes the
        // registry, attaches the handle to the matching tool-call
        // item, and the row mounts a TerminalDisplayView that subscribes
        // to the sink's publishers. The user's [Terminate] button
        // calls back through the entry's `terminate` closure, which
        // signals SIGTERM via the captured ProcessHandle.
        let toolCallId = ChatExecutionContext.currentToolCallId ?? UUID().uuidString
        let sink = LiveExecSink()
        let processBox = ProcessHandleBox()

        let terminate: @Sendable (Int) async -> Void = { graceSeconds in
            sink.requestTerminate()
            await processBox.terminateWithGrace(graceSeconds: graceSeconds)
        }

        await LiveExecRegistry.shared.register(
            LiveExecRegistry.Entry(
                toolCallId: toolCallId,
                pid: "",
                command: command,
                startedAt: Date(),
                outputPublisher: sink.outputPublisher,
                statusPublisher: sink.statusPublisher,
                currentStatus: { sink.currentStatus },
                seed: { await sink.bufferedSnapshot() },
                terminate: terminate
            )
        )

        // `set -o pipefail` so a real upstream pipeline failure
        // surfaces as the rightmost non-zero exit rather than being
        // masked by `head` / `tee` / `cat`. The downstream
        // `set -o pipefail` only affects the shell that runs the
        // model's command, NOT the various built-in sandbox helpers
        // (which compose their own pipelines and call SandboxManager
        // directly without going through this entry point).
        let prefixedCommand = "set -o pipefail; \(command)"

        let result: ContainerExecResult
        do {
            result = try await SandboxToolCommandRunnerRegistry.shared.exec(
                user: "agent-\(agentName)",
                command: prefixedCommand,
                env: agentShellEnvironment(agentId: agentId, home: home, cwd: cwd),
                cwd: cwd,
                timeout: idleTimeout,
                streamToLogs: true,
                logSource: agentName,
                stdoutTee: sink,
                stderrTee: sink,
                onProcessStarted: { handle in
                    Task { await processBox.set(handle) }
                }
            )
        } catch {
            // Synthetic exit code surfaces the underlying error to live
            // subscribers (the chat row's status pill flips to "exited
            // (-1)") before we re-throw for the model.
            sink.markExited(code: -1)
            await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)
            throw error
        }
        sink.markExited(code: result.exitCode)
        await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)

        // Secrets ride into the exec env, so `echo $KEY` would exfiltrate
        // them into model context — scrub known values before anything
        // lands in the envelope.
        let secrets = agentSecretValues(agentId: agentId)
        let stdout = SecretScrubber.scrub(result.stdout, secrets: secrets)
        let stderr = SecretScrubber.scrub(result.stderr, secrets: secrets)

        var payload: [String: Any] = [
            "stdout": truncateForModel(stdout),
            "stderr": truncateForModel(stderr, maxChars: ToolOutputCaps.execStderr),
            "exit_code": Int(result.exitCode),
            "cwd": cwd,
        ]
        if sink.terminationReason == .user {
            payload["killed_by"] = "user"
        }
        let warnings = diagnosticWarnings(
            command: command,
            exitCode: result.exitCode,
            stdout: stdout,
            stderr: stderr
        )
        return sandboxSuccess(
            tool: name,
            result: payload,
            warnings: warnings.isEmpty ? nil : warnings
        )
    }
}

/// Holds the `ProcessHandle` once the underlying foreground exec
/// process is up. Used so the LiveExecRegistry entry's `terminate`
/// closure (registered BEFORE the process exists) can later signal
/// the running process.
private actor ProcessHandleBox {
    private var handle: ProcessHandle?

    func set(_ handle: ProcessHandle) {
        self.handle = handle
    }

    /// SIGTERM → grace → SIGKILL. Idempotent against a process that's
    /// already exited (signal failures are swallowed by `try?`). The
    /// grace lets a well-behaved program flush stdout / clean up.
    func terminateWithGrace(graceSeconds: Int) async {
        guard let handle else { return }
        try? await handle.kill(15)
        if graceSeconds > 0 {
            try? await Task.sleep(nanoseconds: UInt64(graceSeconds) * 1_000_000_000)
        }
        try? await handle.kill(9)
    }
}

/// Register a `LiveExecRegistry.Entry` for a background sandbox job.
/// The output publisher is backed by a `LogFileTailer` reading the
/// host-side bind-mount of the agent's workspace; terminate maps to
/// `kill -<sig> <pid>` issued as root inside the container.
///
/// The entry's status moves to `.exited(0)` when `kill -0` reports the
/// process is gone — a detached task polls once a second and unwinds
/// when the pid dies. On `terminate`, we send SIGTERM, wait
/// `graceSeconds`, then SIGKILL via execAsRoot.
private func registerBackgroundLiveExec(
    toolCallId: String,
    pid: String,
    command: String,
    inContainerLogPath: String,
    agentName: String,
    onExit: (@Sendable (_ killedByUser: Bool, _ logTail: String) async -> Void)? = nil
) async {
    // /workspace/agents/<name>/bg-XXX.log → host bind-mount path.
    let prefix = OsaurusPaths.inContainerAgentHome(agentName) + "/"
    guard inContainerLogPath.hasPrefix(prefix) else { return }
    let relative = String(inContainerLogPath.dropFirst(prefix.count))
    let agentDir = OsaurusPaths.containerAgentDir(agentName)
    let hostLogURL = agentDir.appendingPathComponent(relative)

    let tailer = LogFileTailer(path: hostLogURL.path, confinedTo: agentDir)
    tailer.start()

    let statusBox = StatusSubjectBox()
    let userTerminated = UserTerminatedFlag()

    // Poll the in-VM pid every second; flip to .exited when it's gone.
    // We hold the Task handle so the registry's `onDrop` can cancel it if
    // the entry is evicted while still polling (e.g. a long background job
    // whose row was torn down), and so the loop can't outlive the entry.
    let pollTask = Task.detached { @Sendable in
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
            let alive = await BackgroundExecLiveness.isPidAlive(pid: pid, agentName: agentName)
            if !alive {
                let killedByUser = await userTerminated.value
                statusBox.send(killedByUser ? .killed(reason: "user") : .exited(0))
                tailer.stop()
                // Fold the finished job's workspace mutations into the
                // owning chat's file history.
                await FileChangeJournal.shared.finalizeBackgroundJob(
                    agentName: agentName,
                    pid: pid
                )
                if let onExit {
                    await onExit(killedByUser, BackgroundExecLogTail.read(hostLogURL))
                }
                // Pid is gone — release the registry entry (after its grace
                // tail) so it doesn't leak for the lifetime of the process.
                // The grace window keeps the terminal status observable for a
                // late-mounting UI row.
                await LiveExecRegistry.shared.unregister(toolCallId: toolCallId)
                return
            }
        }
    }

    let terminate: @Sendable (Int) async -> Void = { graceSeconds in
        await userTerminated.set(true)
        await BackgroundExecLiveness.kill(pid: pid, signal: "TERM", agentName: agentName)
        if graceSeconds > 0 {
            try? await Task.sleep(nanoseconds: UInt64(graceSeconds) * 1_000_000_000)
        }
        await BackgroundExecLiveness.kill(pid: pid, signal: "KILL", agentName: agentName)
    }

    await LiveExecRegistry.shared.register(
        LiveExecRegistry.Entry(
            toolCallId: toolCallId,
            pid: pid,
            command: command,
            startedAt: Date(),
            outputPublisher: tailer.publisher,
            statusPublisher: statusBox.publisher,
            currentStatus: { statusBox.current },
            seed: { tailer.snapshot() },
            terminate: terminate,
            onDrop: {
                pollTask.cancel()
                tailer.stop()
            }
        )
    )
}

/// The end of a background job's log, for `notify_on_exit`.
enum BackgroundExecLogTail {
    /// What reaches the chat, at most.
    static let maxBytes = 2048
    /// What's read: twice that, so secrets are scrubbed before the cut. Cut first, a secret across the
    /// cut was left as a part that no longer matched it, and reached the chat.
    static let readBytes = 4096

    static func read(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > UInt64(readBytes) ? size - UInt64(readBytes) : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The last `maxBytes` of an already scrubbed tail, from the start of a line when it was cut.
    static func trimmed(_ text: String) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var tail = Substring(text)
        while tail.utf8.count > maxBytes { tail = tail.dropFirst() }
        if let newline = tail.firstIndex(of: "\n") { tail = tail[tail.index(after: newline)...] }
        return String(tail)
    }
}

private actor UserTerminatedFlag {
    private var _value = false
    var value: Bool { _value }
    func set(_ v: Bool) { _value = v }
}

/// Sendable wrapper around `CurrentValueSubject` for cross-task use.
/// `CurrentValueSubject` is thread-safe internally but doesn't have a
/// formal Sendable conformance; this thin wrapper closes the gap.
private final class StatusSubjectBox: @unchecked Sendable {
    private let subject = CurrentValueSubject<LiveExecRegistry.LiveExecStatus, Never>(.running)

    var publisher: AnyPublisher<LiveExecRegistry.LiveExecStatus, Never> {
        subject.eraseToAnyPublisher()
    }

    var current: LiveExecRegistry.LiveExecStatus { subject.value }

    func send(_ status: LiveExecRegistry.LiveExecStatus) {
        subject.send(status)
    }
}

/// Container-side process lifecycle helpers for background jobs. Keep
/// the in-VM `kill` invocations in one place so the polling watcher,
/// `sandbox_process`, and the user-terminate path can't drift in their
/// command shape.
///
/// Liveness must be zombie-aware: the background wrapper is reparented
/// to the container's init when its launching shell exits, and if it
/// dies before being reaped it lingers as a zombie. `kill -0` succeeds
/// on zombies, so a bare probe reports a killed job as alive forever —
/// the exact loop frontier models got stuck in during sandbox evals.
internal enum BackgroundExecLiveness {
    /// Shell snippet that exits 0 iff `pid` exists and is NOT a zombie.
    static func aliveCondition(pid: String) -> String {
        "kill -0 \(pid) 2>/dev/null && ! grep -q '^State:[[:space:]]*Z' /proc/\(pid)/status 2>/dev/null"
    }

    static func isPidAlive(pid: String, agentName: String) async -> Bool {
        guard
            let result = try? await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: "{ \(aliveCondition(pid: pid)); } && echo a || echo d"
            )
        else { return false }
        return result.stdout.contains("a")
    }

    /// Signal the job's whole process group (the launch wraps jobs in
    /// `setsid`, making the wrapper a group leader) so children — the
    /// actual workload — die with it. Falls back to the bare pid for
    /// jobs that predate the `setsid` launch shape. Fire-and-forget:
    /// `|| true` so an already-exited process doesn't surface as a
    /// runner error.
    static func killCommand(pid: String, signal: String) -> String {
        "kill -\(signal) -- -\(pid) 2>/dev/null || kill -\(signal) \(pid) 2>/dev/null || true"
    }

    /// Used to signal background jobs when the user presses [Terminate].
    /// Runs in the job's own container: each agent has its own PID
    /// namespace, so the pid means nothing anywhere else.
    static func kill(pid: String, signal: String, agentName: String) async {
        _ = try? await SandboxToolCommandRunnerRegistry.shared.execAsRoot(
            command: killCommand(pid: pid, signal: signal),
            target: .agent(agentName),
            timeout: 5
        )
    }
}

// MARK: - sandbox_process
//
// Manage background jobs spawned via `sandbox_exec(background:true)`.
// `poll` returns whether the process is still alive plus a tail of the
// log; `wait` blocks until exit (capped at the supplied timeout); `kill`
// sends SIGTERM (and SIGKILL on `force:true`).

private struct SandboxProcessTool: OsaurusTool, @unchecked Sendable {
    let name = "sandbox_process"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.process }
    let description =
        "Manage background jobs started by `shell_run(background:true)`. `action=\"poll\"` "
        + "returns whether the pid is still alive plus a tail of the log; `\"wait\"` blocks "
        + "until exit (or `timeout` seconds); `\"kill\"` sends SIGTERM (`force:true` for SIGKILL). "
        + "Pass the `pid` returned by the launching `shell_run` call."
    let agentId: String
    let agentName: String
    let home: String

    /// `kill` can stop a job mid-write; wrapping in a checkpoint keeps the
    /// change list honest about whatever state the files were left in.
    var mutatesSandboxWorkspace: Bool { true }

    var parameters: JSONValue? {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "action": .object([
                    "type": .string("string"),
                    "enum": .array([.string("poll"), .string("wait"), .string("kill")]),
                    "description": .string("`poll`, `wait`, or `kill`."),
                ]),
                "pid": .object([
                    "type": .string("string"),
                    "description": .string("Process id returned by `shell_run(background:true)`."),
                ]),
                "timeout": .object([
                    "type": .string("integer"),
                    "description": .string("Seconds to block on `wait` (default 60, max 300)."),
                    "default": .number(60),
                ]),
                "tail_lines": .object([
                    "type": .string("integer"),
                    "description": .string("Lines of the job log to include in the result (default 40, max 200)."),
                    "default": .number(40),
                ]),
                "force": .object([
                    "type": .string("boolean"),
                    "description": .string("Send SIGKILL instead of SIGTERM on `kill`."),
                    "default": .bool(false),
                ]),
            ]),
            "required": .array([.string("action"), .string("pid")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let context = await SandboxToolRequestContext.resolve(
            fallbackAgentId: agentId,
            fallbackAgentName: agentName
        )
        if let rejection = context.rejection(for: .backgroundProcess, tool: name) {
            return rejection
        }
        let agentName = context.agentName
        let home = context.home
        let agentId = context.agentId

        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let actionReq = requireString(
            args,
            "action",
            expected: "one of `poll`, `wait`, `kill`",
            tool: name
        )
        guard case .value(let action) = actionReq else { return actionReq.failureEnvelope ?? "" }

        let pidReq = requireString(
            args,
            "pid",
            expected: "process id returned by `shell_run(background:true)`",
            tool: name
        )
        guard case .value(let pid) = pidReq else { return pidReq.failureEnvelope ?? "" }

        // Reject non-numeric pids early — agents have been observed passing
        // job names ("server") or descriptions when a numeric pid was wanted.
        guard Int(pid) != nil else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`pid` must be the numeric pid string returned by `shell_run(background:true)`. Got `\(pid)`.",
                field: "pid",
                expected: "numeric pid string",
                tool: name
            )
        }

        let job = await SandboxBackgroundJobs.shared.lookup(agentName: agentName, pid: pid)
        let tailLines = min(max(coerceInt(args["tail_lines"]) ?? 40, 0), 200)

        switch action {
        case "poll":
            let aliveResult = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command:
                    "{ \(BackgroundExecLiveness.aliveCondition(pid: pid)); } && echo alive || echo dead"
            )
            let alive = aliveResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "alive"
            let tail = await tailIfTracked(job: job, lines: tailLines)
            if !alive {
                await SandboxBackgroundJobs.shared.unregister(agentName: agentName, pid: pid)
                await FileChangeJournal.shared.finalizeBackgroundJob(
                    agentName: agentName,
                    pid: pid
                )
            }
            return sandboxSuccess(
                tool: name,
                result: [
                    "pid": pid,
                    "alive": alive,
                    "log_file": job?.logFile ?? "",
                    "log_tail": tail,
                ]
            )

        case "wait":
            let timeoutSec = min(max(coerceInt(args["timeout"]) ?? 60, 1), 300)
            // Tight poll loop inside the container — cheaper than rebuilding
            // an ssh round-trip every second.
            let cmd =
                "for i in $(seq 1 \(timeoutSec)); do "
                + "{ \(BackgroundExecLiveness.aliveCondition(pid: pid)); } || { echo exited; exit 0; }; "
                + "sleep 1; "
                + "done; echo timeout"
            let waitResult = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: cmd,
                pluginName: nil,
                env: agentShellEnvironment(agentId: agentId, home: home),
                timeout: TimeInterval(timeoutSec + 5)
            )
            let exited = waitResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "exited"
            let tail = await tailIfTracked(job: job, lines: tailLines)
            if exited {
                await SandboxBackgroundJobs.shared.unregister(agentName: agentName, pid: pid)
                await FileChangeJournal.shared.finalizeBackgroundJob(
                    agentName: agentName,
                    pid: pid
                )
            }
            return sandboxSuccess(
                tool: name,
                result: [
                    "pid": pid,
                    "exited": exited,
                    "timed_out": !exited,
                    "log_file": job?.logFile ?? "",
                    "log_tail": tail,
                ]
            )

        case "kill":
            let force = coerceBool(args["force"]) ?? false
            let signal = force ? "9" : "15"
            let killResult = try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                agentName,
                command: "\(BackgroundExecLiveness.killCommand(pid: pid, signal: signal)); sleep 0.2; "
                    + "{ \(BackgroundExecLiveness.aliveCondition(pid: pid)); } && echo alive || echo dead"
            )
            let dead = killResult.stdout.contains("dead")
            if dead {
                await SandboxBackgroundJobs.shared.unregister(agentName: agentName, pid: pid)
                await FileChangeJournal.shared.finalizeBackgroundJob(
                    agentName: agentName,
                    pid: pid
                )
            }
            return sandboxSuccess(
                tool: name,
                result: [
                    "pid": pid,
                    "killed": dead,
                    "signal": force ? "SIGKILL" : "SIGTERM",
                ]
            )

        default:
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: "Unsupported `action`: `\(action)`. Use `poll`, `wait`, or `kill`.",
                field: "action",
                expected: "one of `poll`, `wait`, `kill`",
                tool: name
            )
        }
    }

    /// Read up to `lines` from the job's log file. Returns `""` when
    /// either we don't have a tracked job (host restarted between the
    /// launch and this poll, or `pid` was never registered) or the
    /// caller asked for zero lines. Errors are swallowed — a missing
    /// log file is not worth bubbling up to the model.
    private func tailIfTracked(
        job: SandboxBackgroundJobs.Job?,
        lines: Int
    ) async -> String {
        guard let job, lines > 0 else { return "" }
        let result = try? await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
            agentName,
            command: "tail -n \(lines) '\(job.logFile)' 2>/dev/null"
        )
        // Background jobs run with the same secret-bearing env as
        // foreground execs, so their logs need the same scrubbing.
        return SecretScrubber.scrub(
            result?.stdout ?? "",
            secrets: agentSecretValues(agentId: agentId)
        )
    }
}

/// Tracks pid → log-file mappings for background jobs spawned by
/// `sandbox_exec(background:true)`, keyed by agent name. Pure in-memory;
/// agents that lose this mapping (e.g. across an app restart) can still
/// poll using the log path the launching call returned. Cleared
/// automatically when `sandbox_process` confirms a job has exited.
actor SandboxBackgroundJobs {
    static let shared = SandboxBackgroundJobs()

    struct Job: Sendable {
        let pid: String
        let logFile: String
        let command: String
        let startedAt: Date
    }

    private var jobs: [String: [String: Job]] = [:]  // agentName -> pid -> Job

    func register(agentName: String, pid: String, logFile: String, command: String) {
        var perAgent = jobs[agentName] ?? [:]
        perAgent[pid] = Job(pid: pid, logFile: logFile, command: command, startedAt: Date())
        jobs[agentName] = perAgent
    }

    func lookup(agentName: String, pid: String) -> Job? {
        jobs[agentName]?[pid]
    }

    func unregister(agentName: String, pid: String) {
        jobs[agentName]?.removeValue(forKey: pid)
        if jobs[agentName]?.isEmpty == true {
            jobs.removeValue(forKey: agentName)
        }
    }

    func clear(agentName: String) {
        jobs.removeValue(forKey: agentName)
    }

    /// Tracked pids per agent. Entries can outlive their process until
    /// something polls them, so callers must check liveness.
    func allJobs() -> [String: [String]] {
        jobs.mapValues { Array($0.keys) }
    }
}

/// Per-agent serialization for install operations (`sandbox_npm_install`,
/// `sandbox_pip_install`, `sandbox_install`). Two concurrent installs on
/// the same agent collide on the same `node_modules/` / venv / apk db,
/// which is exactly the kind of race that produces npm's "Tracker
/// idealTree already exists" error. This actor queues each new call
/// behind the previous one for the same `agentName`; calls on different
/// agents still run concurrently.
///
/// Each agent's container has its own apk database, so `sandbox_install`
/// calls serialize per agent on a synthetic key (`apkSerializationKey`).
actor SandboxInstallLock {
    static let shared = SandboxInstallLock()

    /// Synthetic key for one agent's `sandbox_install` (apk) calls, kept
    /// apart from its pip/npm queue.
    static func apkSerializationKey(agentName: String) -> String {
        "__sandbox_apk__\(agentName)"
    }

    /// The tail of each agent's queue. New callers chain themselves
    /// after this Task and replace it as the new tail before running.
    private var tail: [String: Task<Void, Never>] = [:]

    /// Run `body` such that any other `serialize(agentName:)` call with
    /// the same key has finished first. Concurrent calls on different
    /// keys do not block each other.
    ///
    /// The new task waits on `tail[agentName]` (if any) before running
    /// `body`, then publishes a Void-shaped view of itself as the new
    /// tail — that's how heterogeneous `T`'s compose into a single
    /// `Task<Void, Never>` queue. Errors and successes both release the
    /// lock so a thrown body can't wedge subsequent callers.
    func serialize<T: Sendable>(
        agentName: String,
        _ body: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let previous = tail[agentName]
        let task = Task<T, Error> {
            await previous?.value
            return try await body()
        }
        tail[agentName] = Task { _ = try? await task.value }
        return try await task.value
    }

    /// Drop the queue tail for `agentName` so a re-provisioned agent
    /// starts with a clean slate. Mirrors `SandboxBackgroundJobs.clear`
    /// — called from `SandboxAgentProvisioner.unprovision` so the
    /// in-memory map can't grow unbounded across long-lived sessions.
    /// Calling on an unknown key is a no-op.
    func clear(agentName: String) {
        tail.removeValue(forKey: agentName)
    }
}

// MARK: - sandbox_install

/// Single install entry point. One tool, one `manager` switch — replaces
/// the former `sandbox_install` / `sandbox_pip_install` / `sandbox_npm_install`
/// trio so the model has one obvious dependency tool instead of three
/// near-identical ones to disambiguate. Each manager keeps its original
/// command body, exec context (root for apk, agent for pip/npm), recovery
/// signatures, and serialization key — the consolidation is purely at the
/// dispatch layer.
/// Package installs for a sandbox identity that is not a chat agent: the
/// workflow setup wizard installs a workflow's declared dependencies into
/// the workflow's own environment through the same apk/pip/npm bodies,
/// lock, normalizer, and recovery harness as `sandbox_install`.
enum SandboxPackageInstaller {
    /// The `sandbox_install` result envelope for one manager.
    static func install(
        manager: WorkflowDependency.Manager, packages: [String], agentId: String, agentName: String, home: String
    ) async throws -> String {
        let tool = SandboxInstallTool(agentId: agentId, agentName: agentName, home: home)
        let request: SandboxPackageRequest
        do {
            request = try SandboxPackageRequest.normalize(packages)
        } catch {
            return ToolEnvelope.failure(
                kind: .invalidArgs, message: error.localizedDescription, field: "packages", tool: tool.name,
                retryable: false)
        }
        switch manager {
        case .apk:
            guard SandboxBackend.current == .virtualMachine else {
                return ToolEnvelope.failure(
                    kind: .invalidArgs,
                    message: "`apk` is only available in the Linux VM sandbox (macOS 26+).",
                    tool: tool.name, retryable: false)
            }
            return try await tool.installApk(request: request)
        case .pip: return try await tool.installPip(request: request)
        case .npm: return try await tool.installNpm(request: request)
        }
    }

    /// The shell environment an identity's commands run with: its venv and
    /// npm workspace on PATH, so installed CLIs resolve from any cwd.
    static func shellEnvironment(agentId: String, home: String, cwd: String? = nil) -> [String: String] {
        agentShellEnvironment(agentId: agentId, home: home, cwd: cwd)
    }
}

struct SandboxInstallTool: OsaurusTool, @unchecked Sendable {
    let name = "sandbox_install"
    var outputSchema: JSONValue? { SandboxToolOutputSchemas.install }
    /// `apk` only exists in the Linux VM backend — on Seatbelt the schema
    /// and description omit it entirely so the model is never offered a
    /// manager that can only fail.
    private static var hasApk: Bool { SandboxBackend.current == .virtualMachine }
    var description: String {
        Self.hasApk
            ? "Install exact package specifiers into the sandbox; try guessed alternative names separately instead of batching aliases. Pass `manager`: `apk` for system packages "
                + "(runs as root, e.g. `ffmpeg`), `pip` for Python packages (into the agent venv at "
                + "`~/.venv/`), or `npm` for Node packages (into a per-agent workspace). "
                + "**Use this instead of `shell_run` with `apk add …` / `pip install …` / `npm install …`** "
                + "so the index refresh, venv/workspace bootstrap, retry harness, and per-agent "
                + "serialization apply. Installed Python/Node libraries and CLI binaries are usable "
                + "from any `shell_run` cwd. Example: `{\"manager\": \"pip\", \"packages\": [\"numpy\", \"flask\"]}`."
            : "Install exact package specifiers into the sandbox; try guessed alternative names separately instead of batching aliases. Pass `manager`: `pip` for Python packages "
                + "(into the agent venv at `~/.venv/`) or `npm` for Node packages (into a per-agent "
                + "workspace). **Use this instead of `shell_run` with `pip install …` / `npm install …`** "
                + "so the venv/workspace bootstrap, retry harness, and per-agent serialization apply. "
                + "Installed Python/Node libraries and CLI binaries are usable from any "
                + "`shell_run` cwd. Example: `{\"manager\": \"pip\", \"packages\": [\"numpy\", \"flask\"]}`."
    }
    let agentId: String
    let agentName: String
    let home: String

    /// pip/npm write lockfiles + manifests into the agent workspace
    /// (dependency dirs themselves are excluded from tracking).
    var mutatesSandboxWorkspace: Bool { true }

    var parameters: JSONValue? {
        .object([
            "type": .string("object"),
            "additionalProperties": .bool(false),
            "properties": .object([
                "manager": .object([
                    "type": .string("string"),
                    "enum": .array(
                        Self.hasApk
                            ? [.string("apk"), .string("pip"), .string("npm")]
                            : [.string("pip"), .string("npm")]
                    ),
                    "description": .string(
                        Self.hasApk
                            ? "Package manager: `apk` (system, root-wide), `pip` (Python venv), `npm` (Node workspace)."
                            : "Package manager: `pip` (Python venv), `npm` (Node workspace)."
                    ),
                ]),
                "packages": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string(
                        Self.hasApk
                            ? "Package names, e.g. `[\"ffmpeg\"]` (apk), `[\"numpy\"]` (pip), `[\"express\"]` (npm)."
                            : "Package names, e.g. `[\"numpy\"]` (pip), `[\"express\"]` (npm)."
                    ),
                ]),
            ]),
            "required": .array([.string("manager"), .string("packages")]),
        ])
    }

    func execute(argumentsJSON: String) async throws -> String {
        let context = await SandboxToolRequestContext.resolve(
            fallbackAgentId: agentId,
            fallbackAgentName: agentName
        )
        if let rejection = context.rejection(for: .autonomous, tool: name) {
            return rejection
        }

        let argsReq = requireArgumentsDictionary(argumentsJSON, tool: name)
        guard case .value(let args) = argsReq else { return argsReq.failureEnvelope ?? "" }

        let managerReq = requireString(
            args,
            "manager",
            expected: Self.hasApk ? "one of `apk`, `pip`, `npm`" : "one of `pip`, `npm`",
            tool: name
        )
        guard case .value(let managerRaw) = managerReq else { return managerReq.failureEnvelope ?? "" }

        let pkgsReq = requireStringArray(
            args,
            "packages",
            expected: "non-empty array of package names",
            tool: name
        )
        guard case .value(let packages) = pkgsReq else { return pkgsReq.failureEnvelope ?? "" }

        let manager = managerRaw.lowercased()
        guard ["apk", "pip", "npm"].contains(manager) else {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "Unknown `manager` \"\(managerRaw)\". Use one of "
                    + (Self.hasApk ? "`apk`, `pip`, `npm`." : "`pip`, `npm`."),
                tool: name,
                retryable: false,
                metadata: [
                    "manager": manager,
                    "requested": packages,
                    "retried": false,
                    "failure_class": "invalid_manager",
                ]
            )
        }
        if manager == "apk", !Self.hasApk {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message:
                    "`apk` is only available in the Linux VM sandbox (macOS 26+). "
                    + "This sandbox runs directly on macOS — use `pip` or `npm` instead.",
                tool: name,
                retryable: false,
                metadata: [
                    "manager": manager,
                    "requested": packages,
                    "retried": false,
                    "failure_class": "unsupported_manager",
                ]
            )
        }

        let packageRequest: SandboxPackageRequest
        do {
            packageRequest = try SandboxPackageRequest.normalize(packages)
        } catch {
            return ToolEnvelope.failure(
                kind: .invalidArgs,
                message: error.localizedDescription,
                field: "packages",
                expected:
                    "1-\(SandboxPackageRequest.maximumPackageCount) package specifiers, each "
                    + "at most \(SandboxPackageRequest.maximumSpecifierLength) characters and "
                    + "not beginning with a package-manager option",
                tool: name,
                retryable: false,
                metadata: [
                    "manager": manager,
                    "requested": packages,
                    "retried": false,
                    "failure_class": "invalid_specifier",
                ]
            )
        }

        guard context.config?.sandboxNetworkEnabled != false else {
            return ToolEnvelope.failure(
                kind: .rejected,
                message:
                    "Package installation requires sandbox network access, but network access "
                    + "is disabled for the current agent. Enable Sandbox Network and restart "
                    + "the sandbox before retrying.",
                tool: name,
                retryable: false,
                metadata: [
                    "manager": manager,
                    "requested": packageRequest.packages,
                    "retried": false,
                    "failure_class": "network_disabled",
                ]
            )
        }
        if context.config != nil,
            SandboxBackend.current == .virtualMachine,
            !(await SandboxManager.shared.awaitNetworkReady())
        {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message:
                    "Sandbox network egress is configured but unavailable. Check the sandbox "
                    + "network/allowlist settings and restart the sandbox before retrying.",
                tool: name,
                retryable: true,
                metadata: [
                    "manager": manager,
                    "requested": packageRequest.packages,
                    "retried": false,
                    "failure_class": "network_unavailable",
                ]
            )
        }

        let requestTool = SandboxInstallTool(
            agentId: context.agentId,
            agentName: context.agentName,
            home: context.home
        )
        do {
            switch manager {
            case "apk":
                return try await requestTool.installApk(request: packageRequest)
            case "pip":
                return try await requestTool.installPip(request: packageRequest)
            case "npm":
                return try await requestTool.installNpm(request: packageRequest)
            default:
                preconditionFailure("validated sandbox package manager")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ToolEnvelope.failure(
                kind: .executionError,
                message:
                    "Package installation could not start or complete: \(error.localizedDescription). "
                    + "Check sandbox readiness and retry once; if it repeats, change the environment "
                    + "rather than the package aliases.",
                tool: name,
                retryable: true,
                metadata: [
                    "manager": manager,
                    "requested": packageRequest.packages,
                    "retried": false,
                    "failure_class": "runtime_error",
                ]
            )
        }
    }

    // MARK: apk (system, root-wide)

    fileprivate func installApk(request: SandboxPackageRequest) async throws -> String {
        let packages = request.packages
        let pkgList = request.shellArguments
        // `apk update` first refreshes the package index — cheap when the
        // cache is fresh, and eliminates "no such package" errors caused
        // by a stale index. `|| true` so a transient network blip on the
        // index refresh doesn't poison the install. Recovery harness
        // catches the rest.
        let installCmd = "apk update --quiet || true; apk add --no-cache \(pkgList)"

        let toolName = self.name
        let id = agentId
        let target = SandboxExecTarget.agent(agentName)
        // apk runs as root in this agent's own container, against its own
        // package database; serialize this agent's installs so two calls
        // don't race apk's lockfile.
        return try await SandboxInstallLock.shared.serialize(
            agentName: SandboxInstallLock.apkSerializationKey(agentName: agentName)
        ) {
            @Sendable func runAsRoot(_ cmd: String, timeout: TimeInterval) async throws
                -> ContainerExecResult
            {
                try await SandboxToolCommandRunnerRegistry.shared.execAsRoot(
                    command: cmd,
                    target: target,
                    timeout: timeout,
                    streamToLogs: true,
                    logSource: "apk"
                )
            }

            return try await runInstallWithRecovery(
                tool: toolName,
                manager: "apk",
                packages: packages,
                attempt: { try await runAsRoot(installCmd, timeout: 120) },
                isRecoverable: { result in
                    InstallRecoverableErrors.contains(result, anyOf: InstallRecoverableErrors.apk)
                },
                cleanup: {
                    // Force-refresh the index — the most common apk recovery
                    // signal is a stale cache or transient lock.
                    _ = try await runAsRoot("apk update", timeout: 60)
                },
                onSuccess: { installed in
                    SandboxPackageManifest.shared.record(
                        agentId: id,
                        manager: .apk,
                        packages: installed
                    )
                }
            )
        }
    }

    // MARK: pip (Python venv)

    fileprivate func installPip(request: SandboxPackageRequest) async throws -> String {
        let packages = request.packages
        let venvPath = agentVenvPath(home: home)
        let checkResult = try await SandboxToolCommandRunnerRegistry.shared.execAsRoot(
            command: "test -x /usr/bin/python3",
            target: .agent(agentName),
            timeout: 10
        )
        guard checkResult.succeeded else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "python3 is not installed in the sandbox image",
                tool: name,
                retryable: false,
                metadata: [
                    "manager": "pip",
                    "requested": request.packages,
                    "retried": false,
                    "failure_class": "runtime_unavailable",
                ]
            )
        }

        let pkgList = request.shellArguments
        // `--disable-pip-version-check` cuts a stdout warning that
        // confuses small models; `--no-input` prevents pip from blocking
        // on a credential prompt for private indexes.
        let installCmd =
            "test -x '\(venvPath)/bin/python3'"
            + " || /usr/bin/python3 -m venv '\(venvPath)'"
            + " && '\(venvPath)/bin/python3' -m pip install"
            + " --disable-pip-version-check --no-input \(pkgList)"

        // Local snapshots so the @Sendable closures don't capture `self`.
        let id = agentId, name = self.name, agent = agentName, root = home
        return try await SandboxInstallLock.shared.serialize(agentName: agentName) {
            @Sendable func runAsAgent(_ cmd: String, timeout: TimeInterval) async throws
                -> ContainerExecResult
            {
                try await SandboxLogScrubbing.$secrets.withValue(agentSecretValues(agentId: id)) {
                    try await SandboxToolCommandRunnerRegistry.shared.execAsAgent(
                        agent,
                        command: cmd,
                        env: agentShellEnvironment(agentId: id, home: root),
                        timeout: timeout,
                        streamToLogs: true,
                        logSource: "pip"
                    )
                }
            }

            return try await runInstallWithRecovery(
                tool: name,
                manager: "pip",
                packages: packages,
                // 240s covers cold-cache installs of large packages (torch,
                // pandas, transformers) that routinely cross 60s on first install.
                attempt: { try await runAsAgent(installCmd, timeout: 240) },
                isRecoverable: { result in
                    InstallRecoverableErrors.contains(result, anyOf: InstallRecoverableErrors.pip)
                },
                cleanup: {
                    // Guard the purge on the venv actually existing — a
                    // first-attempt failure that died before `python3 -m venv`
                    // finished would leave us with no `pip` binary to invoke.
                    // The `[ -x ]` test makes the cleanup a no-op in that
                    // case so the retry can re-create the venv from scratch.
                    let cleanupCmd =
                        "[ -x '\(venvPath)/bin/pip' ]"
                        + " && '\(venvPath)/bin/pip' cache purge >/dev/null 2>&1"
                        + " || true"
                    _ = try await runAsAgent(cleanupCmd, timeout: 30)
                },
                onSuccess: { installed in
                    SandboxPackageManifest.shared.record(
                        agentId: id,
                        manager: .pip,
                        packages: installed
                    )
                }
            )
        }
    }

    // MARK: npm (Node workspace)

    fileprivate func installNpm(request: SandboxPackageRequest) async throws -> String {
        let packages = request.packages
        let checkResult = try await SandboxToolCommandRunnerRegistry.shared.execAsRoot(
            command: "test -x /usr/bin/node && test -x /usr/bin/npm",
            target: .agent(agentName),
            timeout: 10
        )
        guard checkResult.succeeded else {
            return ToolEnvelope.failure(
                kind: .unavailable,
                message: "node/npm is not installed in the sandbox image",
                tool: name,
                retryable: false,
                metadata: [
                    "manager": "npm",
                    "requested": request.packages,
                    "retried": false,
                    "failure_class": "runtime_unavailable",
                ]
            )
        }

        let nodeWorkdir = agentNodeWorkdir(home: home)
        let pkgList = request.shellArguments
        // Bootstrap an isolated npm workspace under our namespace and
        // ensure a `package.json` exists before running install. The
        // `[ -f package.json ] || npm init -y` step is idempotent — once
        // a manifest exists it short-circuits — and gives npm a stable
        // anchor so `npm install <pkg>` doesn't synth a new manifest on
        // every call (which is what produced the "Tracker idealTree
        // already exists" error when a previous synth was interrupted).
        // `--no-audit --no-fund --no-update-notifier` keeps the install
        // narrow on network use and stdout noise.
        let installCmd =
            "mkdir -p '\(nodeWorkdir)'"
            + " && cd '\(nodeWorkdir)'"
            + " && { [ -f package.json ] || npm init -y --silent; }"
            + " && { [ -e '\(home)/node_modules' ] || [ -L '\(home)/node_modules' ]"
            + " || ln -s '\(nodeWorkdir)/node_modules' '\(home)/node_modules'; }"
            + " && npm install --no-audit --no-fund --no-update-notifier \(pkgList)"

        // Local snapshots so the @Sendable closures don't capture `self`.
        let id = agentId, name = self.name, agent = agentName, root = home

        // `cwd: nil` is deliberate — `SandboxManager.exec` prepends
        // `cd '<cwd>' && …` when its `cwd` arg is non-nil, which would
        // run before our own `mkdir -p` and fail on a first-install
        // case. The command itself owns its `mkdir -p && cd` sequence.
        // (Pinned by `sandboxNpmInstall_bootstrapsPackageJsonAndUsesWorkdir`.)
        return try await SandboxInstallLock.shared.serialize(agentName: agentName) {
            @Sendable func runAsAgent(_ cmd: String, timeout: TimeInterval) async throws
                -> ContainerExecResult
            {
                try await SandboxLogScrubbing.$secrets.withValue(agentSecretValues(agentId: id)) {
                    try await SandboxToolCommandRunnerRegistry.shared.exec(
                        user: "agent-\(agent)",
                        command: cmd,
                        env: agentShellEnvironment(agentId: id, home: root, cwd: nodeWorkdir),
                        cwd: nil,
                        timeout: timeout,
                        streamToLogs: true,
                        logSource: "npm"
                    )
                }
            }

            return try await runInstallWithRecovery(
                tool: name,
                manager: "npm",
                packages: packages,
                attempt: { try await runAsAgent(installCmd, timeout: 240) },
                isRecoverable: { result in
                    InstallRecoverableErrors.contains(result, anyOf: InstallRecoverableErrors.npm)
                },
                cleanup: {
                    // Drop the half-written lockfile + clear the npm cache.
                    // `mkdir -p` first so a first-attempt failure that died
                    // before `mkdir` succeeded doesn't trip up `cd`.
                    let cleanupCmd =
                        "mkdir -p '\(nodeWorkdir)'"
                        + " && cd '\(nodeWorkdir)'"
                        + " && rm -rf node_modules/.package-lock.json .package-lock.json"
                        + " && npm cache clean --force >/dev/null 2>&1 || true"
                    _ = try await runAsAgent(cleanupCmd, timeout: 60)
                },
                onSuccess: { installed in
                    SandboxPackageManifest.shared.record(
                        agentId: id,
                        manager: .npm,
                        packages: installed
                    )
                }
            )
        }
    }
}
