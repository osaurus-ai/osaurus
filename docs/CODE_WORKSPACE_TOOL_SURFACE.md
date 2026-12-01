# Code-Only Working Folder Tool Surface & Coding Runtime

When a custom agent opens a **code-only working folder** in **Auto** tool mode, Osaurus trims non-coding tool schemas out of the turn-1 prompt while keeping every capability discoverable and loadable on demand via `capabilities`.

**Core guarantee:** A code-only folder does **not** disable features or reduce what the agent can do. It only defers non-coding tool definitions and Office/PDF schema bulk out of turn 1 so coding sessions start with ~2–3K fewer prompt tokens, tighter tool focus, and smaller KV-cache footprints.

Related: [Capability Surface Contract](CAPABILITY_SURFACE_CONTRACT.md), [Agent Loop](AGENT_LOOP.md), [Minimal Mac Harness Comparison](MINIMAL_HARNESS_BENCHMARK.md).

---

## 1. How a Code-Only Folder Is Detected

When a working folder is attached, restored, or refreshed, `FolderContextService.buildContext(from:)` inspects the directory (walking up to `extensionScanMaxEntries = 5,000` entries) and computes `FolderContext.isCodeOnlyWorkspace`:

```swift
public var isCodeOnlyWorkspace: Bool {
    (projectType != .unknown || hasSourceCodeFiles) && !hasOfficeDocuments
}
```

A git repository by itself is **not** a code signal: a notes or documents vault under git keeps the full surface. `isGitRepo` (a `.git` directory, or a `.git` file for linked worktrees and submodules) still drives the git status shown in the folder context.

The extension scan skips the detected project type's ignore patterns plus a fixed set of dependency and build directories (`node_modules`, `.venv`, `venv`, `__pycache__`, `.build`, `target`, `dist`, `build`), so a PDF bundled inside a dependency does not pull a project onto the full surface.

```mermaid
flowchart TD
    A["Host working folder mounted (auto tool mode)"] --> B["FolderContextService.buildContext(from:)"]
    B --> C{"Any code signal?\n• Manifest: Package.swift, package.json, pyproject.toml,\n  setup.py, requirements.txt, Cargo.toml, go.mod\n• Source file (.swift, .py, .ts, .js, .rs, .go, .c, ...)\n(a .git folder alone does not count)"}
    C -- No --> FULL["Full Surface (16 baseline tools + Office/PDF schemas)\nNotes (even under git), CSV/SQL data folders, ~/Downloads, empty folders"]
    C -- Yes --> D{"Any Office or PDF file under root?\n.docx .doc .rtf .pdf .xlsx .xls .pptx .ppt\n(dependency/build dirs skipped)"}
    D -- Yes --> FULL
    D -- No --> SLIM["Code-Only Lean Surface (10 baseline tools + code schemas)\nProjects & pure source folders"]

    SLIM --> E{"Task later needs web search,\nartifact sharing, copy/undo/history,\nor document editing?"}
    E -- "Calls capabilities(action: load)" --> LOAD["Loads requested tool(s) into session\n(web_search + search_and_extract load as a pair)"]
    E -- "Stays on code" --> FAST["Lean 10-tool prefix stays cached across every turn"]
```

### Extension classification rules

Source: [`FolderContextService.swift`](../Packages/OsaurusCore/Folder/FolderContextService.swift) and [`FolderContext.swift`](../Packages/OsaurusCore/Folder/FolderContext.swift).

- **Code signals (`projectType != .unknown || hasSourceCodeFiles`):**
  - Manifests: `Package.swift` (Swift), `package.json` (Node.js), `pyproject.toml` / `setup.py` / `requirements.txt` (Python), `Cargo.toml` (Rust), `go.mod` (Go).
  - Source extensions (`sourceCodeExtensions`): `swift`, `py`, `pyi`, `js`, `mjs`, `cjs`, `jsx`, `ts`, `mts`, `cts`, `tsx`, `rs`, `go`, `c`, `cc`, `cpp`, `cxx`, `h`, `hh`, `hpp`, `m`, `mm`, `java`, `kt`, `kts`, `rb`, `php`, `cs`, `zig`, `lua`, `ex`, `exs`, `erl`, `hs`, `ml`, `mli`, `scala`, `r`, `jl`, `dart`, `vue`, `svelte`, `proto`, `graphql`, `tf`, `hcl`.
- **Deliberately excluded from `sourceCodeExtensions`:** plain text (`.txt`), Markdown (`.md`), `.csv`, `.json`, `.html`, `.yaml`/`.yml`, `.sql`, and shell helper scripts (`.sh`/`.bash`/`.zsh`). A data, notes, or database folder that happens to contain a helper script stays on the full document/artifact surface.
- **Safety valve (`!hasOfficeDocuments`):** If any `.docx`, `.doc`, `.rtf`, `.pdf`, `.xlsx`, `.xls`, `.pptx`, or `.ppt` exists under the folder root (outside the skipped dependency and build directories), `isCodeOnlyWorkspace` is `false` and the full document-capable surface loads eagerly on turn 1.
- **Manual tool mode:** `isCodeOnlyAutoWorkspace` applies only in **Auto** tool mode (`!isManual`). Manual tool selection is never narrowed by folder type.

---

## 2. Full Surface vs. Code-Only Lean Surface

Source: [`SystemPromptComposer.swift`](../Packages/OsaurusCore/Services/Chat/SystemPromptComposer.swift), [`ToolRegistry.swift`](../Packages/OsaurusCore/Tools/ToolRegistry.swift), [`CapabilityTools.swift`](../Packages/OsaurusCore/Tools/CapabilityTools.swift).

| Area | Non-code / Mixed / Empty Folder (Full) | Code-Only Folder (Lean) | On-Demand Recovery |
|---|---|---|---|
| **Core loop & coding tools** | `todo`, `complete`, `clarify`, `capabilities`, `file_read`, `file_edit`, `file_write`, `file_search`, `shell_run`, `get_current_time` | **Same 10 tools** | Always present |
| **Web pipeline** | `web_search`, `search_and_extract` loaded on turn 1 (when agent `webSearchEnabled` is on) | **Deferred** behind `capabilities` | Loading either `web_search` or `search_and_extract` loads **both** together; never bypasses a disabled agent toggle |
| **Artifact sharing** | `share_artifact` loaded on turn 1 | **Deferred** behind `capabilities` | Loadable via `capabilities` (respects `artifactsEnabled`) |
| **Secondary file tools** | `file_copy`, `file_undo`, `file_operation_history` loaded on turn 1 | **Deferred** behind `capabilities` | Loadable via `capabilities` in any writable working folder |
| **File tool schemas (`file_read`, `file_write`, `file_edit`, `file_search`)** | Full schemas including Office/PDF `operations` (`.docx`/`.xlsx`/`.pptx`/`.pdf` structure, slides, sheets, AcroForms) | Code-focused schemas (Office/PDF bulk omitted on turn 1) | Backend still accepts Office/PDF calls; reloading a tool via `capabilities` restores its full schema |
| **Redaction prompt guidance** | Shown when redaction tools are present | Omitted unless `redact_file` is in the baseline | Unchanged when redaction is enabled |
| **Post-edit verification notice** | Emitted after `file_write` / `file_edit` | Deduplicated to **once per changed file path** until verified (`AgentTaskState`); edits in one batch queue one reminder per path, and a path counts as reminded only once the loop delivers its notice | Still reminds the agent before claiming completion without spamming repeated notices |

### Finding and loading deferred tools

A lean request tells the model what it deferred and answers every way the model might look for it:

- **One fixed prompt line.** `SystemPromptTemplates.leanFolderContext` adds `deferredWorkspaceToolsLine`, naming the deferred tools this agent could load, in a fixed order: `tool/web_search` (web search), `tool/share_artifact` (show a file in chat), `tool/file_undo`, `tool/file_operation_history`, `tool/file_copy`. `SystemPromptComposer.workspaceDeferredLoadableNames` derives the set from the agent's toggles (`webSearchEnabled`, `artifactsEnabled`, a writable folder) minus the frozen session baseline, so the line stays byte-identical after a load.
- **`capabilities` search.** A query that names a deferred tool, or matches its alias (`web`/`search`/`internet`, `share`/`artifact`/"send file", `undo`/`revert`, `history`/`changes`, `copy`/`duplicate`), returns it first, marked "deferred in this code workspace; load it with this id". This covers `file_copy`, `file_undo`, and `file_operation_history`, which the search index never holds.
- **`capabilities` `list`.** `list: enabled` ends with a `<Deferred in this workspace>` group.
- **Availability and recovery.** Calling a deferred tool by name, or asking why it is missing, reports it as loadable via `capabilities` (`loadable_via_capabilities`) instead of "not selected" or "unavailable". Calling the id as a function, `tool/web_search` or the flattened `tool_web_search` (live Raptor 0.7 did this for `web_search` and `share_artifact`), resolves to the same tool through `ToolRegistry.deferredToolAliasTarget`, so it gets the same load hint. The alias only applies when the prefixed name is not itself registered, and the request scope still gates execution.
- **`file_write` share hint.** The hint after writing a shareable file says "call `share_artifact`" only when the tool is in the schema; when it is deferred, the hint says to load `tool/share_artifact` first, and it is omitted when artifacts are off.

### Restoring the full document schemas

In a lean request, `capabilities` with `ids` for `file_read`, `file_write`, `file_edit`, or `file_search` is not "already loaded": it loads the tool with its full Office/PDF schema (`operations`, slides, sheets, AcroForms) and says so in the result. The session keeps the full schema for that tool from then on.

---

## 3. KV-Cache Stability Contract

The lean tool surface is designed around byte-stable prompt prefixes for RAM prefix caching, paged KV, and SSD L2 disk cache reuse.

```mermaid
flowchart TD
    T1["Turn 1: Folder mounted once\nisCodeOnlyWorkspace frozen on ChatFolderState\nLean 10-tool prefix cached in RAM / SSD L2"]
    T1 --> T2["Turns 2..N: Normal coding loop\nSystem prompt + canonical tool order stay byte-identical\n✅ 100% prefix KV-cache HIT every turn"]

    T2 --> LOAD{"Mid-session: model calls\ncapabilities(action: load)?"}
    LOAD -- No --> STAY["✅ Zero prefix invalidations for the whole chat\n(smaller KV footprint, faster prefill)"]
    LOAD -- Yes --> MISS["One-time prefix re-prefill on that turn\n(newly loaded tools enter <tools> in canonicalToolOrder;\nweb_search + search_and_extract load together to avoid 2 misses)"]
    MISS --> STICKY["Turns N+1..end: loaded tools stay pinned on session\n✅ Back to 100% prefix KV-cache HITs"]
```

Key invariants:

1. **Frozen per folder mount:** `FolderContext` is computed only when a folder is attached, restored, or explicitly refreshed via `ChatFolderState.refreshContext()`. Creating or editing files mid-conversation never re-scans the folder or flips `isCodeOnlyWorkspace`. When a Refresh (or a restore) does change the classification, the session fingerprint changes too (`SessionToolState.fingerprint` adds `+code` to the host-folder component when the request is effectively code-only, including a forced delegation), so the frozen baseline is rebuilt once and the chat gets the same tools and prompt lines a new chat would. Tools loaded through `capabilities` from plugins and MCP carry across; the cost is one re-prefill on that turn.
2. **Query-independent prefix:** User prompt wording never adds or removes tools from the baseline `<tools>` block.
3. **Deterministic ordering:** `SystemPromptComposer.canonicalToolOrder` keeps tools in a fixed bucketed order (loop tools → sandbox/folder tools → capability gateway → everything else alphabetically).
4. **Tail-only notices:** Deduplicated post-edit notices are appended after tool outputs and never rewrite earlier messages.
5. **Sticky mid-session loads:** Any deferred tool loaded via `capabilities` is recorded in `additionalToolNames` (`ChatSession.loadedToolNames`) so it incurs at most one re-prefill and stays cached for every remaining turn.
6. **Sticky delegation code mode:** When a parent delegates with `mode: "code"`, `DelegationWorkspaceMode.code` is kept in `SessionToolStateStore` (it survives fingerprint flips) and saved on the delegated session record (`ChatSessionData.delegationWorkspaceMode`), so a `continue:` reattach, including one after an app relaunch, keeps the exact turn-1 `<tools>` prefix. The first turn's mode is the contract: a `continue:` that passes a different mode, or none, keeps it.

---

## 4. Brand-New / Empty Coding Folders & Delegation Code Mode

```mermaid
flowchart LR
    A["Brand-new folder attached"] --> B{"Completely empty?\n(no .git, no manifest,\nno source files yet)"}
    B -- "Direct chat (no mode)" --> FULL["Session 1: Full 16-tool surface\n(cannot distinguish code vs. docs yet)\n✅ KV prefix stays stable while files are created"]
    FULL --> NEXT["Next chat / relaunch / Refresh\n(folder now has source files or manifest)"] --> SLIM["Lean 10-tool coding surface\nautomatically from turn 1"]
    B -- "Delegated with mode: &quot;code&quot;\n(run_workflow or spawn_agent)" --> SLIM
    B -- "No (has package.json, Package.swift,\nor any source file; git init alone is not enough)" --> SLIM
```

- **Completely empty folder in direct chat (`mkdir my-app`):** Starts on the full 16-tool surface because Osaurus does not guess whether an empty folder will hold code, Office documents, or general files. As the agent scaffolds source files, the current session's KV prefix stays stable. On the next chat, relaunch, or explicit folder **Refresh**, `isCodeOnlyWorkspace` becomes `true` and turn 1 starts lean.
- **Delegated coding / new-project tasks (`mode: "code"`):** On custom-agent delegations (`run_workflow` agent wrappers via `input.mode` and `spawn_agent` via `mode`), the Orchestrator or parent agent can pass optional `mode: "code"` (`DelegationWorkspaceMode.code`). When the child mounts a host working folder in Auto tool mode, `ComposeRequest.forceCodeOnlyWorkspace` activates the lean 10-tool coding surface immediately on turn 1 — even when the folder is brand-new and empty — and adds concise code-scaffolding and verification instructions via `AgentDelegationDispatcher.workingFolderDeliveryContract(folderPath:workspaceMode:folderReadOnly:)`. When the target agent's working folder is read only, its write, edit, and shell tools are removed, so the child gets a read-only delivery contract (in either mode) that asks it to read, report findings, and state any needed change instead of writing it. Manual tool mode is unaffected, every deferred tool remains loadable on demand via `capabilities`, unrecognized `mode` values fail with `invalid_args`, and the active chat's folder always takes precedence over the launching agent's global working folder when resolving inherited folder pass-through. For `run_workflow`, `mode` belongs inside `input`; a top-level `mode` fails with `invalid_args` naming `input.mode` rather than running without code mode.
- **Initialized project (`swift package init`, `npm init`, `cargo init`, etc.):** Starts on the lean 10-tool surface immediately on turn 1. A bare `git init` with no manifest or source files does not.

---

## 5. Companion Coding Runtime & Tool Improvements

Merged alongside the code-only workspace surface (`#3572`–`#3574`):

```mermaid
flowchart LR
    subgraph S1["Prompt & Tool Surface (#3574)"]
        A1["Code-only folder → 10 core tools\n+ code-focused file schemas"]
        A2["Post-edit notices deduplicated\nper file path until verified"]
    end

    subgraph S2["Runtime & KV Cache (#3573)"]
        B1["Remaining-context output cap\n(when no explicit/runtime/bundle cap)"]
        B2["Reasoning-only length cutoff →\nautomatic one-shot resample"]
        B3["Hybrid Qwen3.5/3.6/3.8 L2 disk\ncache hits without sidecar misses"]
        B4["Automatic disk-cache cap refreshes\nwith host free space (every 60s)"]
    end

    subgraph S3["Search Reliability (#3572)"]
        C1["file_search literal finds 0 hits\n+ query uses grep regex syntax"] --> C2["Auto-retry as regex\n(reports regex fallback in result)"]
    end

    S1 --> S2 --> S3
```

1. **`file_search` regex retry (`#3572`):** `file_search` searches as a case-insensitive literal substring first; when that yields zero matches and the query contains grep-style regex syntax (e.g. `a|b`, `foo\(`, `\bword\b`), it automatically retries as a regular expression and notes the fallback in the tool output instead of wasting a model turn.
2. **Remaining-context output budget (`#3573`):** When a chat step has no explicit request `max_tokens`, no Server runtime override, and no bundle `max_new_tokens` / `max_tokens` (`MLXBatchAdapter.contextDerivedOutputTokens`), local MLX sizes the output budget to `effectiveContextWindow - promptTokens`, honoring both global and per-agent `context_length_cap` as well as `kvRetentionCap`.
3. **Reasoning-only cutoff resample (`#3573`):** If a turn exhausts its output token budget inside private reasoning without emitting visible text or a tool call (`AgentToolLoop` `prepareLengthCutoffResample`), the loop performs a bounded one-shot resample so the turn can recover instead of dead-ending on hidden reasoning.
4. **Hybrid disk L2 cache & adaptive quota (`#3573`, `vmlx-swift` `399d5ee3`):** Qwen 3.5 / 3.6 / 3.8 hybrid models skip stale sidecar lookups on native v2 hybrid disk hits (`ssm_companion_misses == 0`), and automatic free-space disk cache caps re-resolve periodically (at most every 60s) as disk space changes.

---

## 6. Known Limits

- **Extension-only document detection.** `hasOfficeDocuments` looks at file extensions, not contents. A PDF saved without an extension is missed; a misnamed file is counted. Both cases fall back to a surface the model can still recover from with `capabilities`.
- **5,000-entry scan cap.** The extension scan stops after `extensionScanMaxEntries` entries. Very large trees can be classified from the part that was scanned.
- **Folder restore wait on send.** A send right after a relaunch or session switch waits for the folder restore so the turn composes with the folder. The wait is bounded at 30 seconds (`ChatSession.folderRestoreSendTimeout`); after that the send goes without the folder, a notice says so, and the restore finishes in the background. Measured `buildContext` times: about 0.8 s for this repository, 2.7 s for a large `~/Downloads`, and 9.8 s for a whole `~/dev` tree.
- **Lean `file_write` description (F6).** The code-focused `file_write` description drops the hint that Markdown content becomes a formatted `.docx`. Loading `file_write` with `capabilities` restores it.
- **Tool order after mid-session loads (F8).** A tool loaded mid-session enters `<tools>` in canonical order rather than at the end (`share_artifact` sorts near the top), so the load re-prefills from that point. The read-only folder wording comes from the frozen turn-1 names, so turning Read Only on mid-chat may leave the "Writes are confined" wording until the next re-freeze; the write tools themselves are still refused.
- **No git status in the lean prompt (F9).** The lean folder context gives the folder path but no git status or project type, so a model may assume there is no repository without checking. The same prompt is shared with non-lean folders.

---

## 7. Authoritative Source Files & Tests

| Component | Implementation | Unit Tests |
|---|---|---|
| Folder classification (`isCodeOnlyWorkspace`) | `Packages/OsaurusCore/Folder/FolderContext.swift`, `FolderContextService.swift` | `Packages/OsaurusCore/Tests/Chat/LeanFolderContextTests.swift` |
| Tool deferral & code-only schemas | `Packages/OsaurusCore/Services/Chat/SystemPromptComposer.swift`, `Tools/ToolRegistry.swift`, `Tools/CapabilityTools.swift` | `Packages/OsaurusCore/Tests/Chat/SystemPromptComposerToolResolutionTests.swift` |
| Delegation `mode: "code"` & folder pass-through | `Packages/OsaurusCore/Models/Chat/DispatchRequest.swift`, `Services/Chat/Routing/AgentWrapperCatalog.swift`, `Services/Workflow/AgentNodeExecutor.swift`, `Tools/SpawnAgentTool.swift`, `Subagent/Kinds/TextSubagentKind.swift`, `Services/AgentDelegation/AgentDelegationDispatcher.swift`, `Views/Chat/ChatView.swift` | `Packages/OsaurusCore/Tests/AgentDelegation/DelegatedWorkingFolderTests.swift`, `Tests/Workflow/AgentWrapperCatalogTests.swift`, `Tests/Subagent/SpawnToolTests.swift` |
| Post-edit notice deduplication | `Packages/OsaurusCore/Services/Chat/AgentTaskState.swift` | `Packages/OsaurusCore/Tests/Chat/AgentTaskStateTests.swift` |
| `file_search` regex retry | `Packages/OsaurusCore/Folder/FolderTools.swift`, `Tools/BuiltinSandboxTools.swift` | `Packages/OsaurusCore/Tests/Folder/FileSearchRegexRetryTests.swift`, `Tests/Sandbox/BuiltinSandboxToolsTests.swift` |
| Remaining-context output cap & cutoff resample | `Packages/OsaurusCore/Services/ModelRuntime/MLXBatchAdapter.swift`, `Services/Chat/AgentToolLoop.swift`, `Views/Chat/ChatView.swift` | `Packages/OsaurusCore/Tests/Service/MLXBatchAdapterTests.swift`, `Tests/Chat/AgentToolLoopTests.swift` |
| Adaptive disk cache & Qwen3.8 hybrid detection | `Packages/OsaurusCore/Services/ModelRuntime.swift` | `Packages/OsaurusCore/Tests/Service/HostAwareDiskCacheTests.swift`, `Tests/Service/IsKnownHybridModelMCDCTests.swift` |
