# Stage 1 report: STOPPED, isolation check failed on the first cloud arm run

**Status: STOPPED, gate not evaluated.** Stage 1 is built and unit-tested on the local branch `agent-mode/stage-1` (a2261a926, on top of `agent-mode/stage-0`). Nothing is pushed, and no PR is open, per the owner's answer after the ninth stop. The first cloud arm run, on the small catalog, failed its isolation check, so nothing from it counts and the medium and large catalogs didn't run. All scores are dev-set scores. No held-out set exists, so no gate can be evaluated. Since the run went cloud-first, every result reads PARTIAL until the local lane confirms it.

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

**Uncounted observation, for the owner's decision only.** The rows from this run don't count. One pattern in the traces, though, affects how the next run should be set up. The gateway arm spends an iteration on `describe` before it can `invoke`: 145 describes and 141 invokes across 207 rows. With the 3-iteration budget, which was set for native-all in Stage 0, the gateway arm hit the cap far more often than native-all did. Most of its missed uses were rows that hit the cap. The budget is provisional, and changing it per arm is a scoring decision, so it is listed as a question below. It hasn't been changed.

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
- `baselines.armMaxIterations`: 3. It was set for native-all in Stage 0 and is used unchanged for the gateway arm (see the question below).

## Questions for the owner

1. **Shared eval-named paths.** How should runs handle eval-named files that other processes create or remove in shared locations? Two stops have now come from this.
2. **Iteration budget for the gateway arm.** Keep one budget for both arms, or give the gateway arm room for its `describe` step? Either way, the value goes in the config and stays provisional.
3. **Pushing.** When should `agent-mode/stage-0` and `agent-mode/stage-1` be pushed and opened as stacked draft PRs?
