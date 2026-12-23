# Stage 1 report: PARTIAL. The cloud dev-set arms ran, and the gateway is outside the provisional margin on missed use

**Status: PARTIAL, gate not evaluated.**

- Stage 1 is built, unit-tested, and pushed as draft PR [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), stacked on Stage 0 ([#3866](https://github.com/osaurus-ai/osaurus/pull/3866)).
- The cloud arm comparison ran in full: native-all against gateway, 3 runs, every catalog, with every isolation check clean.
- On this dev set, the gateway is **not** within the provisional 0.05 margin of native-all:
  - missed use fails the margin on every catalog
  - argument error fails it on the large catalog
- All scores are dev-set scores on agent-written cases, from one cloud model. No held-out set exists, so the gate can't be evaluated, and the local lane is deferred.

## Cloud arm comparison (dev set only, Dec 21, 08:41 to 19:58 PST)

The run is `build/agent-mode/arms-cloud-stage1-88ad`.

- **Source:** 88ad8c825. Its Swift sources are identical to a2261a926, from which the evals binary was built.
- **Pins and model:** vmlx-swift 58c9e2303 and `nearai/Qwen/Qwen3.8-27B`.
- **Arms:** native-all and gateway, 3 runs each, `armMaxIterations` 4 for both arms (owner, provisional), and an empty hot set.
- **Isolation:** one isolated process per catalog, and every isolation check passed. The new pre-check found no leftovers before any of the three runs.
- **Size and spend:** 1,242 rows (207 per arm and catalog). Spend went from $5.41 to $8.72 of the $25 cap.
- **Report:** `report/arm-report.md` and `arm-report.json`.

| Catalog | Metric | Gateway | Native-all | Gateway minus native-all | Within 0.05? |
| --- | --- | --- | --- | --- | --- |
| small (10) | missed use | 20/132 (15.2%) | 6/131 (4.6%) | +10.6 points | **no** |
| | unneeded use | 0/75 | 0/75 | 0 | yes |
| | wrong capability | 0/112 | 0/125 | 0 | yes |
| | argument error | 5/112 (4.5%) | 0/125 | +4.5 points | yes |
| medium (50) | missed use | 17/132 (12.9%) | 4/132 (3.0%) | +9.9 points | **no** |
| | unneeded use | 0/75 | 0/75 | 0 | yes |
| | wrong capability | 2/115 (1.7%) | 4/128 (3.1%) | −1.4 points | yes |
| | argument error | 5/113 (4.4%) | 0/124 | +4.4 points | yes |
| large (300) | missed use | 16/129 (12.4%) | 8/132 (6.1%) | +6.3 points | **no** |
| | unneeded use | 0/75 | 1/75 (1.3%) | −1.3 points | yes |
| | wrong capability | 4/113 (3.5%) | 1/124 (0.8%) | +2.7 points | yes |
| | argument error | 8/109 (7.3%) | 0/123 | +7.3 points | **no** |

Calibration is missing on every row, because no name distribution is measured on either arm's prompt.

**Reproducibility.** Several spreads across the three runs exceed the provisional 0.05 tolerance, so single-run numbers here are noisy:

- gateway argument error: 8.1%, 10.5%, and 6.6% on small, medium, and large
- gateway missed use, large: 6.8%
- gateway wrong capability, large: 5.6%
- native-all missed use, medium: 6.8%

**Cost per case.**

| Measure | Gateway | Native-all |
| --- | --- | --- |
| Mean iterations (small, medium, large) | 1.99, 1.98, 2.07 | 1.34, 1.30, 1.33 |
| Rows that hit the 4-iteration cap, of 207 | 45, 41, 57 | 12, 12, 15 |
| Cache share | 75.0%, 81.4%, 81.8% | 85.5%, 78.8%, 84.3% |
| Request-prefix extension breaks | 273/619, 271/616, 292/634 turns | 143/485, 133/476, 138/483 turns |
| Errored rows | 0, 0, 3 (two incomplete responses and one stream cut mid-argument) | 1, 0, 0 |

Median step latency was 5.8 to 7.0 s for the gateway and 5.9 to 7.8 s for native-all.

**Where the gateway's missed uses come from (53 rows).** I read the traces; nothing was changed.

- **21: described the expected entry and never invoked it.** 17 of these stopped before the cap. After reading the contract, the model asked the user for a required input, such as the receipts folder or the photos' location. On 12 of those 17 rows, native-all called the tool with invented values (`receipts_folder: "receipts"`) and was scored correct.
- **13: invoked only built-in skills**, "Workspace Assistant" 18 times and "Web Researcher" 9 times, instead of the catalog entry. The gateway index includes the agent's allowed built-in skills, because the spec puts skills behind the gateway. The native-all arm can't reach them.
- **19: used native web tools only** (`web_search`, `search_and_extract`, `todo`), sometimes after describing the "Web Researcher" skill.

**Where the argument errors come from (18 rows).** 17 come from invoking without a `describe`, so the model guessed the contract. Examples are `date` for `day`, `from`/`to` for `base`/`quote`, and `path` for `paths`. When the model described first, 1 row out of 316 had an argument error. Constrained arguments (vmlx-swift Part 3) would close this gap; the gateway's typed `invalidArgs` error only measures it.

None of this was used to change behavior or scoring. No heuristic was added, and no case was edited.

## Thirteenth stop (Dec 22, 23:15 PST): CleanMyMac wrote its own WebKit data during the large-catalog redo

The run is `build/agent-mode/partb/v2-large-attempt2-uncounted`: source bbb2e5517 (docs-only change since 8fcc665fc, from which the evals binary was built), same pins, model, suites, and arms as the first attempt. It ran from 19:24 to 23:15 and wrote all 498 rows. The wrapper exited 90, and the rerun driver stopped.

**What the check found.** One group failed, `~/Library/WebKit`: 10 entries created and 3 removed, all under `com.macpaw.CleanMyMac4`. Nothing changed in the real `~/.osaurus`, the instance roots, the models folder, or the eval-named paths, and nothing was created or removed in `~/Library/HTTPStorages`.

**Cause: another app, not the eval.** The folder belongs to CleanMyMac. The sandbox denies the eval every write outside its run root. No Osaurus app ran: the 9 entries in `app-watch.log` are all the `grep` command of a side watcher I had started, whose search text matched the wrapper's process pattern.

**What was done.** The rows don't count, and they are kept as uncounted. The check was not relaxed. No run is in progress, and how to continue is the owner's decision. Spend went from $12.55 to $14.30 of the $25 cap.

## Twelfth stop (Dec 22, 17:28 PST): Osaurus test builds ran during the Part B large-catalog step

The run is `build/agent-mode/partb/v2-large-attempt1-uncounted`: source 8fcc665fc, vmlx-swift 58c9e2303, `nearai/Qwen/Qwen3.8-27B`, v2 plus missing-input, native-all and gateway, 3 runs, large catalog. It ran from 11:56 to 17:28 and wrote all 498 rows. The wrapper exited 90, and the rerun driver stopped.

**What the check found.** One group failed, `~/Library/HTTPStorages`, on two created folders: `com.dinoki.osaurus.synctest-earlier` and `com.dinoki.osaurus.synctest-new`, with three SQLite files in each. Nothing changed in the real `~/.osaurus`, the instance roots, the models folder, `~/Library/WebKit`, or the eval-named paths.

**Cause: other work on this Mac, not the eval.** The in-run watcher logged Osaurus builds from `~/dev/sync-v2-apps/manual-test/apps` at 14:01 to 14:02 and 15:51 to 15:53. The two folders carry those builds' names. The sandbox denies the eval every write outside its run root.

**What was done.** The rows don't count, and they are kept and reported as uncounted. The check was not relaxed, and the two folders were not deleted. The owner chose to redo the large catalog from the start with every Osaurus build closed. The small and medium steps had already finished with clean checks. Spend went from $10.84 to $12.55 of the $25 cap.

## Eleventh stop (Dec 21, 02:16 PST): an eval-named file in the shared `/tmp` was removed during the run

The run is `build/agent-mode/arms-cloud-stage1-a2261/small`: source a2261a926, vmlx-swift 58c9e2303, `nearai/Qwen/Qwen3.8-27B`, arms native-all and gateway, 3 runs, `armMaxIterations` 3, small catalog. It ran from about 22:45 on Dec 20 to 02:16 on Dec 21 and wrote 414 rows. The wrapper exited 90.

**What the check found.**

- **Eval-named paths (the strict group): one entry removed,** `/private/tmp/osaurus-evals-prep.log`. Nothing was created or changed.
  - Another chat session created this file on Dec 16 or 17 for unrelated eval preparation, so it was more than 3 days old.
  - The eval process can't have removed it. The sandbox profile denies every file write outside the run root, and that includes deletes.
  - I couldn't attribute the removal. The unified log shows no daily-maintenance (`periodic`) activity in the run window.
- **`~/Library/HTTPStorages`.** Five changes from other apps (Contacts sync, the App Store accounts service, Google Updater), recorded only.
- No Osaurus app ran. The in-run watcher logged nothing.

**What this has in common with the ninth stop.** Both times, something outside the eval changed an old eval-named file in a shared location (`~/Library/Caches/osaurus-evals`, then `/tmp`), and the strict group failed even though the sandbox kept the eval itself out. The check was not relaxed. Whether to change anything is the owner's decision: stale eval-named leftovers could be cleared before each run, or other sessions could be kept from using eval-named paths during runs.

Evidence: `build/agent-mode/arms-cloud-stage1-a2261/small/` (`ISOLATION-FAILURE.json`, `isolation-check.json`, `arms.jsonl`, which doesn't count).

**Uncounted observation (superseded by the rerun above).** The rows from this run don't count. One pattern in the traces, though, affects how the next run should be set up. The gateway arm spends an iteration on `describe` before it can `invoke`: 145 describes and 141 invokes across 207 rows. With the 3-iteration budget, which was set for native-all in Stage 0, the gateway arm hit the cap far more often than native-all did. Most of its missed uses were rows that hit the cap. The budget is provisional, and changing it per arm is a scoring decision, so it is listed as a question below. It hasn't been changed.

Spend went from $4.62 to $5.41 of the $25 cap.

## What was built

| Piece | Where | Proof |
| --- | --- | --- |
| Capability index: one line per entry (`- name (kind): use-when`), sorted and deduplicated, over the agent's granted dynamic tools and allowed skills. Rebuilt only at `idleRebuild()`. | `Services/Gateway/CapabilityIndex.swift` | `CapabilityGatewayTests` |
| `capability` tool with `discover` (optional kind filter), `describe` (the argument contract as a tool result), and `invoke` (runs by name). The schema doesn't grow with the catalog. An unknown name returns "not found" with no suggestions. | `Tools/CapabilityGatewayTool.swift` | `CapabilityGatewayTests` (describe, invoke, invalid, unknown, kind filter) |
| Argument validation after generation (spec conflict 6). A mismatch returns a typed `invalidArgs` error with the expected schema. This measures argument errors; it isn't constrained decoding. | `CapabilityArgumentValidator` | `CapabilityGatewayTests`; `BuiltinToolResilienceTests` |
| Invoke runs the inner tool under a child `ToolExecutionScope` that exposes only that tool, so the registry's exposure check still holds. | `CapabilityGatewayTool.invoke` | `CapabilityGatewayTests` |
| Hot set: `DefaultAgentConfiguration.capabilityHotSet`, empty by default. It applies only at an idle rebuild, and hot entries are exposed as native tools. | `DefaultAgentConfiguration`, `CapabilityIndexStore` | "hot set applies only after `idleRebuild`" test |
| Signal hooks: decoding bias, result order, and disagreement retry. All report missing with a reason, and `discover` keeps catalog order. No heuristic stands in for them. | `Services/Gateway/CapabilityGatewayHooks.swift` | "inert hooks" test |
| Agent-mode composition: when the gateway is exposed, catalog tools leave the schema, and the index and one rule line enter the prompt. Native-all is the reverse. | `SystemPromptComposer`, `OrchestratorAgentPromptBuilder` | `CapabilityGatewayTests`; `OrchestratorAgentModeComposeTests`; `RouterUnchangedGoldenTests` (fresh test root) |
| Eval gateway arm. A capability use is the first `capability` invoke naming a catalog entry, or a native call to a hot entry. Argument errors are read from that invoke. There are also `--hot-set`, `AGENT_MODE_ARMS`, and `scripts/agent-mode/router_unchanged.py`. | `AgentModeArms.swift`, `ArmRunCLI.swift`, `lane.sh` | `AgentModeArmsTests` and `AgentModeGatewayArmTests`, 10 of 10 |

A one-row-per-case isolated cloud smoke (`build/agent-mode/gateway-smoke-cloud`, compress cases, small catalog, 1 run) passed its isolation check. Both arms chose `compress_files` on all four cases.

## Decisions taken during the build (owner to confirm)

1. **The default exposure stays native-all.** The gateway is exposed only when `OrchestratorCapabilityExposure` is bound to `.gateway`, as the eval arm does. Making it the default would break the existing Stage 0 test `stubCatalogToolsAreNativeInAgentModeOnly`, and editing tests is forbidden. The default can switch once the Stage 1 gate passes.
2. **Built-in skills are in the gateway index.** The spec puts skills behind the gateway. So the gateway arm can load a built-in skill, such as "Workspace Assistant", before invoking a catalog entry. The native-all arm has no such path. The scorer counts only eval-catalog names, so the metrics aren't affected, but the two arms don't expose exactly the same surface.
3. **Scope moved to Stage 2.** Workflows, agents, and scripts aren't in the index yet. Reaching them through `run_workflow` would put agent names into the schema, so they move to Stage 2 along with delegation and direct work.

## Missing, and why

- **Constrained arguments** wait for vmlx-swift hook Part 3. **The decoding bias** waits for Part 4. Neither is pinned.
- **Fitted weights.** There is no usage data to fit them on, and usage logs may not be read.
- **Live signals on the cloud lane.** NEAR AI returns top-5 log-probabilities, but no cloud provider is built. The owner hasn't decided whether to build one (open decision 8).
- **An idle-rebuild caller.** Only the API exists; the caller arrives with Stage 3. The eval calls it directly.
- **A live router rerun on the Stage 1 source.** The router goldens pass on Stage 1, and the cloud router check covered the Stage 0 source.
- **Live UI proof.** BLOCKED until Stage 5.

## Provisional values (`Packages/OsaurusEvals/Config/agent-mode.json`)

- `gateway.hotSet`: `[]`.
- `gateway.marginAbsolute`: 0.05. The spec gives no number, so it equals the reproducibility tolerance.
- `baselines.armMaxIterations`: 4 for both arms, raised from 3 by the owner on Dec 21.

## Questions for the owner

1. **Built-in skills in the gateway index.** Keep them, as the spec says, or leave them out when comparing against native-all? 13 of the gateway's 53 missed uses went to a built-in skill.
2. **Asking for missing inputs.** On 17 rows the model read the contract and asked for a required input instead of invoking. Native-all guessed the values and was scored correct. Should the dev cases state their inputs, or should asking count as correct? This is a labeling decision; no case was edited.
3. **The default exposure.** It stays native-all until a gate passes. Changing it would break an existing Stage 0 test.
4. **Answered:** shared eval-named leftovers (pre-check), the iteration budget (4 for both arms), and pushing (done). See `standing-rules.md`.
