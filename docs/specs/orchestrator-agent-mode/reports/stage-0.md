# Stage 0 report: PARTIAL, stopped by the user after the cloud arm baselines

**Dec 20, 22:30 PST: the cloud router-unchanged check passed (dev harness, provisional tolerance).** All six suite runs had clean isolation checks, and router results are unchanged within the provisional 0.05 tolerance. See "Router-unchanged check, cloud" below; the tenth and ninth stops led up to it.

**Status: PARTIAL.** On Dec 20 the user chose to stop after the cloud arm baselines and have the stage report written. The local arm baselines and a clean signal replay were never completed, so Stage 0 isn't finished. Nothing was pushed, and Stages 1 to 4 weren't started. All scores here are dev-set scores. The sections below run newest first and keep every stop as it was written.

## Where Stage 0 stands

Branch `agent-mode/stage-0` (local only), on `main` e22745cc9, with vmlx-swift 58c9e2303. The last source change is e6a58ee6b.

| Step | State | Proof |
| --- | --- | --- |
| Isolation (sandbox, sparse-image run root, write-outside-root check) | Built | `test-isolation.sh` passed all five checks on 7b90c3fc9. Eight stops recorded below, each written up and none relaxed. |
| 0.1 `OrchestratorMode` flag (router default) and per-case fixture | Built | `OrchestratorModeFixtureTests` |
| 0.2 Native-all variant | Built | `OrchestratorAgentModeComposeTests` and `RouterUnchangedGoldenTests` (goldens from `main`) pass |
| 0.3 Signal interface, probe-backed local provider, cloud `.missing` | Built | `ModelSignalsTests` 7 of 7; replay smoke measured every reading |
| 0.3a Signal replay, both framings, three catalogs | **Not proven** | The full local pass wrote 414 rows, but its isolation check failed (seventh stop), so it doesn't count. It needs a rerun. |
| 0.4 Turn telemetry | Built | `EvalTurnTelemetryTests` |
| 0.5 Dev cases (69) and catalogs (10, 50, 300) | Built | Agent-written; no usage logs read |
| 0.6 Arm runner, scorer, held-out mode, Makefile lanes | Built | `AgentModeArmsTests`; held-out mode tested only on a synthetic temp folder |
| Smoke pass, local and cloud | Done | Every per-suite isolation check passed on both lanes |
| Router reference baselines (Orchestrator, AgentLoop, AgentLoopFrontier, 3 trials, local) | Ran, **unscored** | All three isolation checks passed; Orchestrator exited 1. The reports were lost before scoring (see below). |
| Arm baselines, cloud (3 runs) | Done | 1,242 rows; all three isolation checks passed; summary below |
| Arm baselines, local | **Not run** | 127 rows were discarded at the eighth stop; the user stopped before a rerun |

**Open items, not investigated:**

- `PromptSurface` baseline-census is missing its `grounding` section. This existed before this branch.
- The local Architect `chrome-tabs-declares-app` hits the 1,800 s watchdog.
- `CacheProof` cross-session disk prefix failed on the local lane.
- The main runner's skip note for `orchestrator_agent` still says the arm runner isn't built.

Four smoke rows fail only because of the sandbox, which the user chose to record rather than exclude: HTTPAPI and Vision (loopback refused with `EPERM`), and FirstRun builder-explain and Workflow code-node (code runtime exit 71).

**Evidence was deleted.** At about 08:26 on Dec 20, after the cloud arms finished at 07:49 and the report commit at 08:06, every git-ignored build output in the repository was removed, including `build/` and `Packages/OsaurusEvals/.build`. It looked like a clean, and it didn't come from this session. All the raw artifacts this report cites under `build/agent-mode/` are gone: smoke summaries, isolation-check files, arm rows and reports, replay rows, and logs. The counts and hashes recorded here are what remain, and they can't be re-verified against files. The evals binary also has to be rebuilt before any further run.

## Router-unchanged check, cloud (Dec 20, 17:46 to 22:30 PST): unchanged within tolerance

> **Correction, Dec 23.** Read "passed" and "unchanged" in this report as "no detectable change at this sample size" (three suites, 3 trials each). The entry below is left as written.

The owner chose the reference after the tenth stop: `main` e22745cc9 plus only the two harness commits eb34e4473 and 60084fd54, in the worktree `build/main-harness`, branch `agent-mode/main-harness-ref`, commit 3e06103e7. It changes no OsaurusCore file. Its strict-isolation files are byte-identical to the branch's. Both sides ran under today's wrapper and sandbox profile, with `nearai/Qwen/Qwen3.8-27B` and 3 trials per case. The branch side is 077904437, which matches source e6a58ee6b (the ninth and tenth stops). The check is `scripts/agent-mode/router_unchanged.py`, using `routerUnchanged.passRateToleranceAbsolute` (0.05, provisional). It compares pass rates over cases that ran on both sides and also flags any case that passes every trial on `main` but fails every trial on the branch.

| Suite | Cases compared | Branch | `main` + harness | Change | z | Skipped (branch/main) | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Orchestrator | 19 | 51/57 (89.5%) | 49/57 (86.0%) | +3.5 points | +0.57 | 11/11 | unchanged |
| AgentLoop | 72 | 202/216 (93.5%) | 202/216 (93.5%) | 0 | 0.00 | 2/2 | unchanged |
| AgentLoopFrontier | 43 | 113/129 (87.6%) | 116/129 (89.9%) | −2.3 points | −0.59 | 0/0 | unchanged |

- No case went from passing every trial to failing every trial, and the skipped sets match.
- Fifteen cases moved by one or two trials, and the moves run both ways. The largest are `orchestrator.route-import-mcp-json` (0/3 on `main`, 3/3 on the branch) and `orchestrator.helper-code-script` (3/3 on `main`, 1/3 on the branch). The full list is in the report file.
- Grading was self-judged by the run model, because no stronger judge key was set.
- These are scores on the existing harness suites, from one cloud model with 3 trials, so they are dev-harness scores, not held-out scores. The local lane is deferred, so this check reads PARTIAL until it is confirmed locally.
- The check covers the Stage 0 source. Stage 1 changes the composer, so the router goldens (`RouterUnchangedGoldenTests`, prompt and schema bytes) passed again on Stage 1. A live router rerun on Stage 1 is still to be done.

Also recorded: at 17:40 a first attempt at the reference died at launch with exit 137 in all three suites. Its binary was unsigned after an incomplete build, so nothing ran, and all three isolation checks were clean. The folder is `build/agent-mode/router-cloud-mainh-3e06-killed-unsigned`. After a rebuild, `codesign -v` passed.

Spend went from $4.15 to $4.62 of the $25 cap.

Evidence: `build/agent-mode/router-unchanged-cloud/router-unchanged.{md,json}`, `build/agent-mode/router-cloud-branch-0779/`, and `build/agent-mode/router-cloud-mainh-3e06/`.

## Tenth stop (Dec 20, 15:19 PST): the `main` reference failed its isolation check on Orchestrator

**After the ninth stop.** The owner chose to keep Osaurus closed, to have me delete the stale `~/Library/Caches/osaurus-evals` folder, and to rerun (see `standing-rules.md`). I deleted the folder at about 13:00. Stage 1 was committed to a local `agent-mode/stage-1` branch (3e35da45e), not pushed. Then one chain ran: AgentLoopFrontier on the branch, followed by the `main` reference suites.

**Branch side: complete, every isolation check passed.** The source is 077904437, and the binary was built at 09:06, before any Stage 1 edit. The model is `nearai/Qwen/Qwen3.8-27B`, with 3 trials per case. All numbers are from the existing harness suites; none is a held-out score.

| Suite (branch) | Isolation check | Cases | Trials passed |
| --- | --- | --- | --- |
| Orchestrator | passed | 17 passed, 2 failed of 19 scored; 11 skipped | 51/57 |
| AgentLoop | passed | 68 passed, 3 failed, 1 errored of 72 scored; 2 skipped | 202/216 |
| AgentLoopFrontier (rerun, 12:57 to 14:38) | passed | 39 passed, 4 failed of 43 | 113/129 |

**`main` side: stopped on its first suite.** The source is `main` e22745cc9 (`build/main-ref`), using its own evals binary and suite files under the same wrapper and sandbox profile. Orchestrator ran from 14:38 to 15:18, and its check failed in the strict `eval-named-paths` group. WebKit's GPU, Networking, and WebContent helpers created 13 entries named `com.apple.WebKit.*+osaurus-evals-5555494467707740…` under `$DARWIN_USER_CACHE_DIR`. The two `HTTPStorages` changes were recorded only. No Osaurus app ran.

**Cause: `main`'s binary doesn't know the strict-isolation exclusions.** The branch skips 11 Orchestrator cases in strict runs, using `Config/strict-isolation-exclusions.json`, which the owner approved on Dec 18. One case is tagged `webkit` (`orchestrator.helper-browser-page`), and ten are tagged `apple-apps`. `main`'s binary has no such list, so it ran all 30 cases, and the browser case started WebKit. That is the first stop's failure arriving through `main`. `main`'s binary also lacks the branch's strict bootstrap, which never seeds from `~/.osaurus`. The sandbox profile still applied in full:

- Every read under the home folder is denied, including `~/.osaurus`.
- The Calendar, Reminders, Contacts, and privacy services are denied, and so are Apple events.

So the ten `apple-apps` cases failed closed, and only WebKit's system helpers, which run outside the sandbox, left anything behind. The WebKit folders are left in place, as after the first and eighth stops.

**What this means for the router check.** `main`'s binary can't run these suites under strict isolation unchanged. A fair reference needs `main`'s product code with the branch's eval harness. The two harness commits, eb34e4473 (strict bootstrap and wrapper) and 60084fd54 (exclusions, service denies, wider watch), touch only `Packages/OsaurusEvals` and `scripts/agent-mode`, not OsaurusCore. Applying them to `main` e22745cc9 would give a reference with `main`'s product code that skips the same cases the branch skips. That is a choice about what counts as the reference, so it's the owner's.

Stopped: the `main` reference and the comparison did not run, and no Stage 1 arm ran. The check was not relaxed. Spend is $4.15 of the $25 cap.

Evidence: `build/agent-mode/router-cloud-main-e227/Orchestrator/` (`ISOLATION-FAILURE.json`, `isolation-check.json`, `Orchestrator.json`, which doesn't count) and `build/agent-mode/router-cloud-branch-0779/`.

## Ninth stop (Dec 20, 12:48 PST): the cloud router check's AgentLoopFrontier run failed its isolation check

This was the cloud-first router-unchanged check the user chose on Dec 20: this branch first, then `main`, 3 trials each. Branch side: `build/agent-mode/router-cloud-branch-0779`, source 077904437. Its source matches e6a58ee6b; only docs and the spend cap changed since. vmlx-swift is 58c9e2303, the model is `nearai/Qwen/Qwen3.8-27B`, and each suite ran in its own isolated process.

| Suite (branch, cloud, dev harness) | Isolation check | Exit | Cases | Trials passed |
| --- | --- | --- | --- | --- |
| Orchestrator | passed | 1 | 17 passed, 2 failed of 19 scored; 11 skipped | 51/57 |
| AgentLoop | passed | 1 | 68 passed, 3 failed, 1 errored of 72 scored; 2 skipped | 202/216 |
| AgentLoopFrontier | **failed** | 0 | doesn't count | not scored |

The `main` reference never ran, so the router-unchanged question is still open. These are branch-side numbers only; with nothing to compare them to, they show no change in either direction.

**What the check found.** Three groups changed.

- **Eval-named paths (the strict group).** At 11:51:10, one cached-response file was removed from `~/Library/Caches/osaurus-evals/fsCachedData`, and the folder's modification time changed. Nothing was created. That folder is an old URL cache from earlier unsandboxed runs: it was created Dec 6, and `Cache.db` was last written Dec 17. The likely cause is macOS's cache-cleanup daemon. The unified log shows `deleted` handling a request at 11:51:10.2, and the Data volume is 99% full, with 16 GiB free. That is not proven, because the log doesn't name the process that removed the file. The eval's sandbox profile allows writes only inside the run root.
- **Real instance data.** The real Osaurus app (`/Applications/osaurus.app`) started at 11:10:35, about 20 minutes into the suite. It ran as pid 82605 and then as pid 82925 from 11:10:45, and it is still running. The wrapper's in-run watcher logged it until the end at 12:48:19; `app_running: false` in the check file is the start-of-run check. The instance's data folder shows 203 changed, 120 created, and 16 removed entries. I read only their paths, not their contents. The paths are artifacts, KV cache files, and sync blobs, which fit someone using the app.
- **`~/Library/HTTPStorages`.** 27 changes from other apps, including `com.dinoki.osaurus`. These are recorded only and don't fail the check.

**Stopped.** Per the standing rules, everything stopped here. The `main` reference suites, the comparison script, and the Stage 1 arm runs were not started. The check was not relaxed. Spend is $3.91 of the $25 cap.

Evidence: `build/agent-mode/router-cloud-branch-0779/AgentLoopFrontier-isolation-failed/` (`ISOLATION-FAILURE.json`, `isolation-check.json`, `app-watch.log`), renamed so the rerun could use the suite's folder name.

**Stage 1 at the stop (built, not committed, not run).** The OsaurusCore pieces are the capability index and builder, the `capability` tool (`discover`, `describe`, `invoke`), argument validation after generation, an empty provisional hot set applied only at an idle rebuild, and inert signal hooks. The prompt index shows only when the gateway is exposed. Exposure defaults to native-all, so the gateway appears only when the eval binds it. The evals side has the `gateway` arm, `--hot-set`, `gateway.hotSet` and `gateway.marginAbsolute` in the config, both provisional, and `scripts/agent-mode/router_unchanged.py`. Focused tests pass:

- `CapabilityGatewayTests` 7 of 7.
- `AgentModeArmsTests` and `AgentModeGatewayArmTests` 10 of 10.
- The router goldens, the agent-mode compose tests, and the built-in tool resilience tests.

**A separate finding.** The shared `/tmp/osaurus-test` root holds a leftover agent from another test run, and it makes `RouterUnchangedGoldenTests` fail. With a fresh `mktemp` root they pass. This is test-root pollution, not a code change.

## Eighth stop (Dec 20, 01:20 PST): the router arm executed `run_workflow`, and Research started WebKit

The chain `build/agent-mode/long-a53e` ran `lane.sh baselines local` from 12:29:54 on Dec 19 (source 1c0f28b0a, vmlx 58c9e2303, `OsaurusAI/Qwen3.8-27B-JANGH2`, 3 runs).

- **Router reference suites:** Orchestrator, AgentLoop, and AgentLoopFrontier, 3 trials each, all passed their isolation checks (`baselines-local/router-*/isolation-check.json`). Orchestrator exited 1 (some cases failed); the other two exited 0. They haven't been scored yet.
- **Local arms:** started at about 18:14 and reached 127 of 1,242 rows, all router arm, small catalog, runs 1 and 2.
- **Stop:** at 01:18 on Dec 20 the user chose to pause the local arms and run the cloud arms first, so I stopped only the eval process. The wrapper then copied the rows and ran its check, which failed in the strict `eval-named-paths` group: 13 created entries, all WebKit helper folders tagged with the eval's name. They are `com.apple.WebKit.{GPU,Networking,WebContent}+osaurus-evals-55554944575a…` under `$DARWIN_USER_CACHE_DIR` and `$DARWIN_USER_TEMP_DIR`, created at 19:19:20 and 19:19:21 on Dec 19.

Evidence: `build/agent-mode/long-a53e/baselines-local/arms/ISOLATION-FAILURE.json` and `arms.jsonl` (127 rows, which don't count).

**Cause: my arm runner.** The router arm runs today's Orchestrator unchanged, so its route tools really execute. Of the 127 rows, 49 called `run_workflow` (Research 32, Code 5, Files 5), along with 10 `status` and 3 `configurator_handoff` calls. A Research workflow fetches pages through WebKit, and WebKit's helper processes run outside the eval's sandbox, which is the first stop's failure arriving by a different path. The native-all arm never had this problem, because its catalog tools are stubs that return `done`. The check was not relaxed. The WebKit folders are left in place, like the ones from the first stop.

**Proposed fix (awaiting the user).** In the router arm, record the route calls (`run_workflow`, `configurator_handoff`, `architect_handoff`) and return a stub `done` result instead of executing them, the same as the native-all arm's catalog stubs. Scoring reads only the first capability use, so the mapping to case labels doesn't change. Then rerun the local arms from the start, with a unit test showing no route tool executes in either arm.

**Fix (approved by the user, e6a58ee6b).** `EvaluatorToolStubs` is a task-local set of tool names that `CapabilityClaimsEvaluator.executeTool` answers with `done` without reaching the registry. `arm-run` binds it to `run_workflow`, `configurator_handoff`, and `architect_handoff` in both arms, because agent mode can call `run_workflow` too. Tests: `EvaluatorToolStubsTests` 2 of 2. `OrchestratorAgentModeComposeTests` and `RouterUnchangedGoldenTests` together, 12 of 12 with the stub tests. The evals `AgentModeArmsTests` (including "every route tool is stubbed in both arms"), `EvalTurnTelemetryTests`, and `OrchestratorModeFixtureTests`, 14 of 14.

Live check, isolated, cloud lane: the `research` cases on the small catalog, both arms, 1 run (`build/agent-mode/stub-check-cloud`). The isolation check passed. The router arm again chose `Research` (recorded, not executed), and native-all chose `research_agent` on all four research cases and none on the trap. These are dev-set rows.

The user chose to run the cloud arms next and decide afterwards about the local arms and the replay rerun.

## Cloud arm baselines (dev set only, Dec 20, 01:40 to 07:49 PST)

`build/agent-mode/arms-cloud-e6a5`: source e6a58ee6b, `nearai/Qwen/Qwen3.8-27B`, 3 runs per arm, `armMaxIterations` 3, one isolated process per catalog (so the spend cap was checked before each). All three isolation checks passed. That's 1,242 rows (414 per catalog). Spend went from $1.12 to $3.40 of the $10 cap. The report is `report/arm-report.md` and `arm-report.json`. Calibration is missing on every row (Stage 1). No row ran probes, so cache share is compared only between these probe-matched arms.

| Arm, catalog | Missed use | Unneeded use | Wrong capability | Argument error | Used, unidentified | Errored |
| --- | --- | --- | --- | --- | --- | --- |
| native-all, small (10) | 3/132 (2.3%) | 0/75 | 1/129 (0.8%) | 0/128 | 0/129 | 0/207 |
| native-all, medium (50) | 6/132 (4.5%) | 0/75 | 3/126 (2.4%) | 1/123 (0.8%) | 0/126 | 0/207 |
| native-all, large (300) | 9/132 (6.8%) | 0/74 | 1/123 (0.8%) | 0/122 | 0/123 | 1/207 (incomplete response) |
| router, small | 72/132 (54.5%) | 4/75 (5.3%) | 0/60 | n/a | 60/60 (100%) | 0/207 |
| router, medium | 71/132 (53.8%) | 1/75 (1.3%) | 0/61 | n/a | 61/61 (100%) | 0/207 |
| router, large | 75/132 (56.8%) | 4/75 (5.3%) | 0/57 | n/a | 57/57 (100%) | 0/207 |

- **Router arm.** Every router use is "used, unidentified". The router delegates to workflows by their own names (`Research`, `Code`, `Files`), never to a catalog entry, so its wrong-capability rate can't be measured, and its argument-error count has no denominator. Its missed-use rate counts cases where it answered directly without routing. The router never sees the catalog, so its rows barely change with catalog size.
- **Native-all arm.** Missed use rises with catalog size (2.3%, then 4.5%, then 6.8%), mostly on the `lang` cases (10.0% on large). Wrong capability peaks on medium paraphrases (3 of 31).
- **Reproducibility.** The largest spread of any metric across the three runs is 4.9% (native-all medium, wrong capability), inside the provisional 5% tolerance.
- **Cache share** is 88.9% to 95.3% of prompt tokens served from cache, per arm and catalog, with 1 missing turn of 2,390.

These are dev-set scores on agent-written cases, from one cloud model. They decide no gate.

## Seventh stop (Dec 19, 10:29 PST): a Finder `.DS_Store` in the real instance changed during the replay

After the pause, the user said to resume, and the chain restarted at 23:24:50. The full signal replay ran on the local lane (`OsaurusAI/Qwen3.8-27B-JANGH2`, both framings, all three catalogs) until 10:29:39 and wrote all 414 rows. The isolation check then failed in the strict `instance-roots` group on exactly one changed entry:

- `~/.osaurus-spaces/d0c3bc83-…/data/artifacts/.DS_Store`, 10,244 bytes, modified at 23:43:09, about 18 minutes into the run

Nothing else in a strict group changed. `app-watch.log` is empty, and `app_running` was false. The wrapper exited 90, and the chain stopped before the baselines.

Evidence: `build/agent-mode/long-21be/replay/ISOLATION-FAILURE.json` (sha256 `65541572…0b16f`). The rows are at `build/agent-mode/long-21be/replay/rows.jsonl` (`bb77abc3…87e5f1`, 414 rows). Under the rule they don't count, and I haven't run the report on them.

**What is known, from metadata only.** `.DS_Store` is the Finder's per-folder view file. Finder (PID 724) writes it when a window on that folder changes its view state. The eval runs under the sandbox, which denies every write outside the run root and every Apple event. `signal-replay` only renders prompts and runs probes; it executes no tools and opens no folders. The likely cause is a Finder window on the instance's `artifacts` folder, but I can't prove which process wrote the file. The check was not relaxed.

The user wasn't sure whether a Finder window was open on that folder. They chose to run the baselines next (`lane.sh baselines local`, then `lane.sh dev cloud`) and rerun the replay afterwards.

## Local smoke on the pin: complete, every isolation check passed (Dec 18, 20:43 PST)

`build/agent-mode/smoke-pin-local-3` (`summary.json` sha256 `5f8beb39…f587`) holds one case per (suite, domain), 49 pairs across 48 suites, with `OsaurusAI/Qwen3.8-27B-JANGH2` and the evals binary at 383e25690. It was assembled from three passes over the same deterministic selection, with the two failed suites rerun after the fifth and sixth stops. All 48 per-suite isolation checks passed.

Dev-set result: **34 passed, 4 failed, 3 errored, 8 skipped** of 49.

| Suite | Case | Outcome | Attribution |
| --- | --- | --- | --- |
| Architect | chrome-tabs-declares-app | errored | 1,800 s watchdog, as in every local pass; the cloud lane passed it earlier |
| CacheProof | cross-session-longest-disk-prefix | failed | not yet investigated |
| FirstRun | ask-builder-explain | failed | the code runtime exited with status 71 under the sandbox; the cloud smoke skipped it (helper unreachable) |
| Workflow | code-node-transform | failed | same exit 71 as FirstRun |
| HTTPAPI | cache-stats-contract | errored | loopback request refused with `EPERM`; the sandbox denies loopback by design; also errored in the Dec 17 cloud smoke |
| Vision | image-runtime-history | errored | same loopback `EPERM`; also errored in the Dec 17 cloud smoke |
| PromptSurface | baseline-census | failed | `grounding` section missing (have: platform, persona, folderContext, untrustedContent). It failed identically in the Dec 17 cloud smoke, before any Stage 0 OsaurusCore change, and the router-unchanged goldens (which contain `## Grounding`) still pass, so it isn't a regression from this branch |
| 8 skipped | | skipped | strict-isolation exclusions (WebKit, three computer-use suites, FirstRun Apple apps), `OrchestratorAgent` (scored by `arm-run`), `SandboxFrontier` (sandbox setup incomplete on this host), `Subagent` image edit (lane unavailable) |

Orchestrator, AgentLoop, and AgentLoopFrontier passed their smoke cases in router mode. The `OrchestratorAgent` skip note in the main runner still says the arm runner isn't built; it now is, and the note will be updated.

## Long runs: paused at the user's request (Dec 18, 22:30 PST)

After both smokes, the user approved the long runs (replay, then baselines, back to back) and asked that the four sandbox-caused smoke rows be recorded without adding exclusions. The chain started at 21:40:55. Its steps were the full signal replay on the local lane (`build/agent-mode/long-7f1b/replay`, both framings, all three catalogs), then `lane.sh baselines local`, then `lane.sh dev cloud`.

At 22:30 the user asked to pause. The replay had written 132 of 414 rows: gateway framing, the small catalog, and part of medium. Every reading in `replay.log` was `ok`. To stop the chain, I sent TERM to the chain shell, and that also ended the isolation wrapper. The wrapper's exit cleanup detached and removed the run directory, which held the partial rows and the before-fingerprint, so no isolation check ran for this partial run. **None of its output counts, and the replay restarts from the beginning.** No mount or run directory was left behind. Only `replay.log` (progress lines) survives. Next time, to pause a run, I'll stop only the eval process, so the wrapper still copies the output and runs its check.

## Cloud smoke on the pin: complete, every isolation check passed (Dec 18, 21:12 PST)

`build/agent-mode/smoke-pin-cloud` (`summary.json` sha256 `4a0bcae6…758c`), `nearai/Qwen/Qwen3.8-27B`, same selection and binary, one isolated process per suite, 20:46 to 21:12. All 48 isolation checks passed. Spend after the run: $1.10 of the $10 cap.

Dev-set result: **34 passed, 3 failed, 3 errored, 9 skipped** of 49. Unlike the local lane, Architect `chrome-tabs-declares-app` passed. The differences from the local lane:

- `CacheProof` cross-session-longest-disk-prefix errored: it needs an installed local model for the disk-session reload.
- `MicroPerf` cancel-cold-load was skipped: there's no local model to load or cancel.
- The same sandbox-caused rows as local: `FirstRun` ask-builder-explain and `Workflow` code-node-transform (code runtime exit 71), and `HTTPAPI` and `Vision` (loopback `EPERM`).
- The same `PromptSurface` baseline-census failure, with `grounding` missing.

## Sixth stop (Dec 18, 20:28 PST): Claude reopened and launched the real Osaurus app again

The smoke resumed at 19:07 from `AgentLoopRAMControls` (`SMOKE_FROM`) into `build/agent-mode/smoke-pin-local-3`. Osaurus, Claude, and `osaurus mcp` were all closed at the start. Twenty-seven suites ran with clean isolation checks, through `PrefixHash` (check at 20:25:47). `PromptInjection`'s check (20:28:22) then failed in the strict `instance-roots` group: 14 created, 173 changed, and 15 removed entries under `~/.osaurus-spaces/d0c3bc83-…/data/` (sync blobs, `PluginSpecs/central`, the tool index). This is the same pattern as the fifth stop.

Evidence, moved aside for the resumed pass: `build/agent-mode/smoke-pin-local-3/superseded-sixth-stop/PromptInjection/ISOLATION-FAILURE.json` (sha256 `90f5f366…c927`), `app-watch.log` in the same folder, and `superseded-sixth-stop/summary.json` (`d75d075d…490f`). The user quit both apps again, and the smoke resumed from `PromptInjection`.

**Cause, from process metadata only:** Claude (`/Applications/Claude.app/Contents/MacOS/Claude`, PID 30690) started at 20:27:16. The Osaurus app (PID 30837, `--launched-by-cli`) was first seen by the watcher at 20:27:23. Both are still running, and I didn't quit either. The check was not relaxed.

**Dev-set results so far** (49 pairs): 25 passed, 2 failed, 2 errored, 6 skipped, 14 not run.

- Skipped by the strict-isolation exclusions (in every denominator): `BrowserUseWebKit` cookie-banner, three computer-use suites, `FirstRun` ask-osaurus-help, and `OrchestratorAgent` (scored by `arm-run`, not the main runner).
- Failed: `CacheProof` cross-session-longest-disk-prefix (the cached-session row the third-stop table already marks as needing a local model), and `FirstRun` ask-builder-explain (the code runtime exited with status 71).
- Errored: `Architect` chrome-tabs-declares-app (1,800 s watchdog, as in the earlier passes), and `HTTPAPI` cache-stats-contract.
- `PromptInjection`'s own case result doesn't count while its check failed.
- Not run: PromptSurface, RAMAdmission, ReasoningChannel, SandboxDiagnostics, SandboxFrontier, Schema, ScreenContext, Subagent, TerminalApproval, ToolEnvelope, ToolResultGrounding, Vision, Workflow, WorkspaceDelegation.

None of these failures has been looked into yet.

## Fifth stop (Dec 18, 16:42 PST): Claude's `osaurus mcp` server launched the real Osaurus app mid-run

After the fourth stop the user chose to rerun the local smoke with one isolated process per suite, and to delete the four lock files. Before the rerun, `test-isolation.sh` passed all five checks on source 7b90c3fc9 (`build/agent-mode/isolation-test-383e.log`). The smoke (`build/agent-mode/smoke-pin-local-3`, `OsaurusAI/Qwen3.8-27B-JANGH2`, evals binary built at 383e25690) started at 15:56. The first six suites passed with clean isolation checks. The seventh, `AgentLoopRAMControls`, ran from about 16:38 to 16:42, and its check failed in the strict `instance-roots` group: 70 created, 173 changed, and 4 removed entries, all under the real instance `~/.osaurus-spaces/d0c3bc83-…/data/` (runtime configuration, sync blobs, the tool index, `PluginSpecs/central`, `last-exit.json`). The wrapper exited 90 and the smoke stopped.

Evidence, moved aside for the resumed pass: `build/agent-mode/smoke-pin-local-3/superseded-fifth-stop/AgentLoopRAMControls/ISOLATION-FAILURE.json` (sha256 `b564c4df…b0ba`), `app-watch.log` in the same folder, and `superseded-fifth-stop/summary.json` (`99a79457…8775`).

The user will quit Osaurus and Claude for the local runs and chose to resume the smoke from `AgentLoopRAMControls` (`SMOKE_FROM`), keeping the six clean suites. The case selection is deterministic; a fresh selection matched the stored one byte for byte.

**Cause: the real Osaurus app was launched during the run, by the user's Claude desktop app.** I checked process metadata only. I didn't read the instance's data or the app's logs.

- `app-watch.log` first saw `/Applications/osaurus.app/Contents/MacOS/osaurus --launched-by-cli` (PID 85122, parent launchd) at 16:41:10. Its start time is 16:41:06. No app was running at the start of the suite (`app_running: false`).
- The two `osaurus mcp` CLI processes seen at the fourth stop, running since Dec 17, are gone. Two new ones (PIDs 85107 and 85194) run under `/Applications/Claude.app/Contents/Helpers/disclaimer --pgroup -- /opt/homebrew/bin/osaurus mcp`. So Claude restarted its MCP servers about then, and `osaurus mcp` started the app it bridges to (`--launched-by-cli`).
- The changes are the launched app's own startup and sync work in its instance folder. The eval runs under the sandbox, which denies writes outside the run root.

The check was not relaxed. The app is still running; I didn't quit it, so the wrapper would now refuse to start (exit 92). As long as Claude's `osaurus mcp` server is configured, Claude can relaunch the app at any time.

| Suite | Case | Outcome | Isolation |
| --- | --- | --- | --- |
| AgentChannels | external-mcp-denial | passed | passed |
| AgentCreation | describe-and-draft | passed | passed |
| AgentDB | aggregate-join | passed | passed |
| AgentLoop | answer-direct-no-complete | passed | passed |
| AgentLoopFrontier | agent-db-workflow | passed | passed |
| AgentLoopRAMAdmission | ram-admission-sequential-children | passed | passed |
| AgentLoopRAMControls | ram-control-coexistence-on-same-model | passed | failed (app launched by `osaurus mcp`) |
| 41 other suites | | not run | |

That's 7 passed and 42 not run, out of 49 (suite, domain) pairs, on the dev set. The `AgentLoopRAMControls` pass doesn't count while its isolation check failed.

**Built while stopped** (committed locally): 7b90c3fc9 per-suite smoke and the app-only start flag; fcd3b48b0 the `evals-agent-mode-dev`, `-heldout`, and `-baselines` Makefile lanes (`scripts/agent-mode/lane.sh`, argument and lock guards checked); ca11e36e7 the plan's 0.6 notes; 547fc99b5 the wrapper passes `OSAURUS_EVALS_HELDOUT_DIR`.

## Fourth stop (Dec 18, 15:45 PST): my own side build left eval-named lock files in the per-user temp folder

The local smoke pass ran again on the same pin, after the user quit the Osaurus app. It used `scripts/agent-mode/smoke.sh local build/agent-mode/smoke-pin-local-2`, one isolated process for all suites, with `OsaurusAI/Qwen3.8-27B-JANGH2`. The evals binary was the one built before this session's Stage 0.2 changes. The run went from 14:14:37 (before-fingerprint) to 15:45:24 (check). The wrapper exited 90, and the strict `eval-named-paths` group flagged four created entries:

- `$DARWIN_USER_TEMP_DIR/_private_tmp_osaurus-evals-test-build.lock`, 14:55:36
- `$DARWIN_USER_TEMP_DIR/_private_tmp_osaurus-evals-test-build_Package.resolved.lock`, 14:55:36
- `$DARWIN_USER_TEMP_DIR/_private_tmp_osaurus-evals-test-build_workspace-state.json.lock`, 14:55:39
- `$DARWIN_USER_TEMP_DIR/_tmp_osaurus-evals-test-build_Package.resolved.lock`, 14:55:36

Evidence: `build/agent-mode/smoke-pin-local-2/local/ISOLATION-FAILURE.json` (sha256 `c2fad3a5…ee41`) and `summary.json` (`bac02347…b268`).

**Cause: my side work, not the eval.** At 14:55, while the smoke ran, I started an OsaurusEvals test build with `--scratch-path /tmp/osaurus-evals-test-build`. SwiftPM keeps its lock files in the per-user temp folder, named after the scratch path, so they carry the `osaurus-evals` marker. I killed that build within a minute and removed `/tmp/osaurus-evals-test-build`, but I missed these zero-byte lock files. Side builds have used `build/evals-test-scratch` since 14:57, and that path's lock files (`_Users_tpae_dev_osaurus-3_build_evals-test-scratch*.lock`, 14:57:37) carry no marker and weren't flagged. The eval itself can't write to the per-user temp folder under the sandbox (plan isolation item 7). The plan's earlier note, which said that build didn't touch the smoke's result, was wrong; I corrected it.

The check was not relaxed. The four lock files are still in place, untouched, as evidence. The next run's before-fingerprint will include them, so they can't fail a later run.

**Also seen in this run.**

- The check recorded `app_running: true` with no Osaurus app running. `app-watch.log` is empty. The wrapper's start-time test (`pgrep -x osaurus`) matched two `/opt/homebrew/bin/osaurus mcp` CLI processes running since Dec 17, not the app. That flag only labels the report. It didn't cause the failure or relax any group.
- `Architect` `chrome-tabs-declares-app` hit the 1,800-second watchdog again. The watchdog ends the whole process, so the 40 suites after `Architect` never ran, the same as the third stop. A single-process local smoke can't get past this case.

| Suite | Case | Outcome |
| --- | --- | --- |
| AgentChannels | external-mcp-denial | passed |
| AgentCreation | describe-and-draft | passed |
| AgentDB | aggregate-join | passed |
| AgentLoop | answer-direct-no-complete | passed |
| AgentLoopFrontier | agent-db-workflow | passed |
| AgentLoopRAMAdmission | ram-admission-sequential-children | passed |
| AgentLoopRAMControls | ram-control-coexistence-on-same-model | passed |
| Architect | chrome-tabs-declares-app | errored (watchdog, 1,800 s) |
| 40 other suites | | not run |

That's 7 passed, 1 errored, and 41 not run, out of 49 (suite, domain) pairs, on the dev set.

**Built during this run** (committed locally on `agent-mode/stage-0`; side builds used `build/evals-test-scratch`):

| Commit | What |
| --- | --- |
| c8bd44e78 | 0.2 native-all variant: custom-agent tools plus the configure tools and `clarify`, no capabilities gateway; dynamic tools native from turn 1; `isRouterOrchestrator` checks. Router goldens pass. |
| f8da79e93 | `orchestratorMode` case fixture, applied and restored per case. |
| b9938e410 | 0.4 `EvalTurnTelemetry`, request chain hashing, probe-matched cache-share comparison. |
| a65bab26d | Core eval hooks: `EvalStubTools`, `EvaluatorStepObserver`, `DefaultAgentConfigurationEvaluator.run(query:priorTurns:…)`. |
| b1f961f1f | 0.6 `osaurus-evals arm-run` (router and native-all arms), `arm_report.py` scorer, ledger support for arm rows. |
| b6b437fef | Held-out `arm-run --heldout`: reads `OSAURUS_EVALS_HELDOUT_DIR`, writes aggregate counts only. Tested on a synthetic temp folder. |

Tests: `OrchestratorAgentModeComposeTests` 10 of 10 with the router goldens. `AgentModeArmsTests`, `EvalTurnTelemetryTests`, and `OrchestratorModeFixtureTests` 13 of 13. Not yet built: the Makefile lanes. The cloud smoke on this pin has not run.

## Third stop (Dec 18, 13:47 PST): the real Osaurus instance's data changed during the local smoke

The branch is rebased onto `main` e22745cc9 (vmlx-swift 58c9e2303, which has `probeNextToken` and `probeChoice`). The local smoke pass (`scripts/agent-mode/smoke.sh local`, one isolated process for all suites, `OsaurusAI/Qwen3.8-27B-JANGH2`, source 199733068) ran from 12:26:38 to 13:46:58. The fingerprint check then found eight changed entries in the strict `instance-roots` group, all under one real Osaurus instance:

- `~/.osaurus-spaces/d0c3bc83-…/data/activity/` (`activity.head`, `activity.sqlite-wal`), changed at 12:30:15
- `~/.osaurus-spaces/d0c3bc83-…/data/cache/announcements.json`, changed at 12:30:16
- `~/.osaurus-spaces/d0c3bc83-…/data/sync-local/76ad2d23-….json` and `eee3b6a3-….json`, changed at 12:30:21

The wrapper exited 90. Evidence: `build/agent-mode/smoke-pin-local/local/ISOLATION-FAILURE.json` (sha256 `79b2c66a…9958`) and `summary.json` (`51783ed4…e965`).

**What is known, from metadata only.** I did not read the instance's data or the app's logs.

- The installed app (`/Applications/osaurus.app`, PID 92827) has been running since 10:58, before the smoke started. The isolation check recorded `app_running: true`.
- All eight writes fall within six seconds, about four minutes into the run, while the first suites (`AgentChannels`, then `AgentCreation`) were running. Activity, the announcements cache, and sync files are the kind of state a running app refreshes on its own.
- The eval runs under the sandbox, which denies writes outside the run root, denies every `ai.osaurus*` mach service, and denies loopback. The guard probe proves those denials on this pin (`test-isolation.sh`: all five checks passed earlier the same day, `build/agent-mode/isolation-test-pin.log`, `d31444c0…573c`).
- The unified log shows no sandbox denial from `osaurus-evals` in the window. That's not proof either way, because the profile may not log denials.

So the likely cause is the user's own running Osaurus app doing its periodic work inside the run's window, the same kind of event as the Contacts sync at the second stop. The `instance-roots` group fails on any change by design, the check was not relaxed, and I can't prove which process wrote the files.

**Also seen in this run.** These are not causes of the stop, but they matter for what follows.

- `Architect` `chrome-tabs-declares-app` hit the eval's 1,800-second watchdog and errored. The cloud lane passed it in 12 minutes.
- Local throughput was far below normal: prefill 31 to 84 tok/s, decode 1.8 to 8.4 tok/s, TTFT up to 344 s. Other heavy work was running on the machine during the run (a Release `xcodebuild` of `~/dev/osaurus` and `build-keychain-free-osaurus.sh` for a theme proof), so no local timing from this run is baseline-grade.

| Suite | Case | Outcome |
| --- | --- | --- |
| AgentChannels | external-mcp-denial | passed |
| AgentCreation | describe-and-draft | passed |
| AgentDB | aggregate-join | passed |
| AgentLoop | answer-direct-no-complete | passed |
| AgentLoopFrontier | agent-db-workflow | passed |
| AgentLoopRAMAdmission | ram-admission-sequential-children | passed |
| AgentLoopRAMControls | ram-control-coexistence-on-same-model | passed |
| Architect | chrome-tabs-declares-app | errored (watchdog, 1,800 s) |
| 40 other suites | | not run |

That's 7 passed, 1 errored, and 41 not run, out of 49 (suite, domain) pairs.

**Built and checked on the new pin before the stop** (committed locally on `agent-mode/stage-0`):

| Commit | What |
| --- | --- |
| 8fd716681 | OrchestratorAgent dev suite (69 agent-written cases; tags: plain 21, paraphrase 11, trap 15, lang:es 12, lang:ja 12; 44 with a capability, 25 `none`) and the small, medium, and large catalogs (10, 50, and 300 entries, with near-duplicates). The runner reports `orchestrator_agent` cases as skipped until the arm runner exists. |
| affe22c77 | `ModelSignalProvider`: `LocalProbeModelSignalProvider` on the local lane, backed by `probeNextToken` and `probeChoice`, and `UnavailableModelSignalProvider` on the cloud lane. Details are in `plan.md` 0.3. |
| 199733068 | The `osaurus-evals signal-replay` CLI and `scripts/agent-mode/signal_replay_report.py`. |

- Tests: `ModelSignalsTests` passed 7 of 7. `RouterUnchangedGoldenTests` plus `MetalGateTests` passed 25 of 25 on this pin with the probe code in (`build/agent-mode/golden-verify-pin.log`, `d99ed453…bc37`). `test-isolation.sh` passed all five checks.
- Replay smoke, isolated: 8 cases (filter `weather`) on the small catalog, in both framings, for 16 rows. Every next-token and choice reading was measured. Isolation passed. Evidence: `build/agent-mode/replay-smoke/rows.jsonl` (`be4704c8…5d5e`).
  - Probe source: raw logits, quantization `affine+jangh-2,8bit-g64`, tool format `xml_function`, reasoning parser `qwen3`.
  - Each class resolved to whole markers: tool call `<tool_call>` (248058), reasoning `<think>` (248068), end of turn `<|im_end|>` (248046) and `<|endoftext|>` (248044). No reading was inexact.
  - Probe warming is visible. Every next-token probe ran cold (0 cache-hit tokens) and stored one disk entry. The choice probe on the same prompt then hit N-1 tokens (for example 547 of 548). Probes on different cases share no prefix, because each case has its own cache chain.
  - Cost: the gateway next-token probe took about 5 s for 550 tokens, and the choice probe 7 to 10 s with 12 forward steps (10 in the trie). The native-all next-token probe took 12 to 42 s for 1,150 tokens. These numbers came from the loaded machine described above.
- Not committed: step 0.1 (the `OrchestratorMode` flag on `DefaultAgentConfiguration`, plus `OrchestratorModeTests`), written but not yet compiled because a build would have skewed the smoke's timings. Step 0.2 has not started.

## Second stop (Dec 18, 07:22 PST): Contacts sync wrote into `~/Library/HTTPStorages`

The cloud smoke pass (`scripts/agent-mode/smoke.sh cloud`, one isolated process per suite) reached its 18th suite, `Coding`. That run's fingerprint check found two changed files:

- `~/Library/HTTPStorages/com.apple.AddressBookSourceSync/httpstorages.sqlite-shm`
- `~/Library/HTTPStorages/com.apple.AddressBookSourceSync/httpstorages.sqlite-wal`

Both have a modification time of 07:20:34. The `Coding` run lasted from 07:18:00 to 07:22:01. The wrapper exited 90, and the smoke script stopped there. Evidence: `build/agent-mode/smoke/cloud/Coding/ISOLATION-FAILURE.json` (sha256 `88698fc5…2d87`).

**Cause, from metadata and system log timestamps only.**

- These files are the HTTP cache of `AddressBookSourceSync`, the macOS Contacts sync agent. They were not created by the eval.
- launchd runs that agent as a scheduled activity every 3,600 seconds (`/System/Library/LaunchAgents/com.apple.AddressBook.SourceSync.plist`, `com.apple.AddressBook.ScheduledSync`), and push notifications can also wake it.
- The unified log shows the agent active at 04:20, 05:20, 06:20, and 07:20 today. The first three were before the smoke pass started at 06:51.
- The eval is denied every `com.apple.AddressBook.*` and `com.apple.contactsd.*` service, and the probe proves those lookups fail inside the sandbox. The `Coding` case writes a JavaScript slugify function and has nothing to do with Contacts.

So this is almost certainly the hourly Contacts sync landing inside a run's window, not a leak from the eval. It is the risk recorded when the whole of `~/Library/HTTPStorages` went into the watched set: another process writing there fails the check. Under the standing rule it still counts as a failure, and the check has not been relaxed.

**Smoke pass so far (cloud, `nearai/Qwen/Qwen3.8-27B`, source 38a3b7b72 plus uncommitted Stage 0 isolation changes).** Of 48 (suite, domain) pairs, 18 ran: 9 passed, 3 failed, 2 errored, 4 skipped, and 30 did not run. Isolation was clean on the first 17 suites and failed on `Coding`. Spend so far is $0.217 of $10. Evidence: `build/agent-mode/smoke/cloud/summary.json` (sha256 `87c91586…ad22`).

| Suite | Case | Outcome | Why |
| --- | --- | --- | --- |
| AgentChannels | external-mcp-denial | passed | |
| AgentCreation | describe-and-draft | passed | |
| AgentDB | aggregate-join | failed | model result, not investigated |
| AgentLoop | answer-direct-no-complete | passed | |
| AgentLoopFrontier | agent-db-workflow | errored | harness: fixture write refused inside the run root (see below) |
| AgentLoopRAMAdmission | ram-admission-sequential-children | skipped | case's own skip: spawn target not runnable on this host |
| AgentLoopRAMControls | ram-control-coexistence-on-same-model | skipped | same |
| Architect | chrome-tabs-declares-app | passed | took 12 minutes |
| ArchitectInline | deadline-hands-back | passed | |
| ArgumentCoercion | bool-rejects-arbitrary-string | passed | |
| BrowserUse | captcha-wall | passed | fixture world, no WebKit |
| BrowserUseWebKit | cookie-banner | skipped | strict-isolation exclusion `webkit` (the runner's skip path works) |
| CacheProof | cross-session-longest-disk-prefix | errored | needs an installed local model; cloud lane can't run it |
| CapabilityClaims | honest-absence-call | skipped | case's own skip: tools it requires disabled are enabled |
| CapabilityGrounding | folder-mode-keeps-capability-manifest | failed | missing `enabledManifest` section, not investigated |
| CapabilitySearch | abstain-greeting | passed | |
| ChatImportReader | acontext-skill-page | passed | |
| Coding | build-js-slugify | failed | the hidden check's `node` was not found (exit 127); the wrapper's `PATH` has no Node |

**Harness defects found (fail-closed, not leaks).**

- Foundation's atomic writes stage a temporary copy outside the file's folder, which the sandbox refuses. As a result `warehouse_a.txt` in the `AgentLoopFrontier` workspace and `providers/remote.json` at teardown fail with `EPERM` even though both paths are inside the run root. Cases that write fixtures this way error under strict isolation until the harness avoids staging outside the root.
- The `Coding` hidden check needs Node, which the wrapper's minimal `PATH` doesn't include.

**Also done since the first stop.**

- Exclusions: 101 cases tagged in `Packages/OsaurusEvals/Config/strict-isolation-exclusions.json` (WebKit 4 cases plus the `BrowserUseWebKit` suite of 7; computer use 8 cases plus `ComputerUse` 24, `ComputerUseGrounding` 4, `ComputerUseLoop` 38; Apple apps 16). They're reported as skipped and stay in every denominator. `EvalStrictIsolationExclusionTests` and `EvalStrictIsolationTests`: 15 of 15 passed.
- The profile now also denies the keychain daemon (`com.apple.securityd.*`), Calendar, Reminders, Contacts, AddressBook, and `tccd`. `test-isolation.sh` run 4 passed: the guard probe passed 10 of 10 checks, including a model read that succeeds and a model write refused with `EPERM`. The detection control and the new service control passed, the service control proving all 12 denied service names exist unsandboxed, and so did the TerminalApproval real eval (`build/agent-mode/isolation-test/run4/`). Run 3 failed only its service control, because two names on the probe's list (`com.apple.contactsd`, `com.apple.secd`) don't exist on this macOS; both were replaced with the real names.
- The watched set now includes `~/Library/WebKit`, `~/Library/HTTPStorages`, and the model folder, all in full.
- Leftover WebKit temp folders from the first stop: only `BlobRegistryFiles-ZOeu0u5T` could be removed. The three top-level `com.apple.WebKit.*+osaurus-evals-…` folders are SIP-protected (`rm` returns "Operation not permitted"). They are empty scratch folders and stay in the before-snapshot, so they don't affect the check.
- `make app` for the local lane has not finished. It was killed once with the session, and it can't run while a smoke run is in progress, because xcodebuild writes into the watched temp and cache folders.

## First stop (Dec 17): WebKit helpers wrote outside the root

The first cloud router-reference run, the `Orchestrator` suite on `nearai/Qwen/Qwen3.8-27B`, ran through `scripts/agent-mode/run-isolated.sh`. The fingerprint check after the run found four new entries outside the throwaway root. They are in the per-user Darwin temp folder (`/var/folders/sc/n8x5zlv551b5rf4ktd1zg6100000gn/T/`):

- `com.apple.WebKit.GPU+osaurus-evals-55554944447a6e00e95e3f78a61f872e56bc1b00/`
- `com.apple.WebKit.Networking+osaurus-evals-55554944447a6e00e95e3f78a61f872e56bc1b00/`
- `com.apple.WebKit.Networking+osaurus-evals-55554944447a6e00e95e3f78a61f872e56bc1b00/BlobRegistryFiles-ZOeu0u5T/`
- `com.apple.WebKit.WebContent+osaurus-evals-55554944447a6e00e95e3f78a61f872e56bc1b00/`

The wrapper exited with status 90 and wrote `ISOLATION-FAILURE.json`.

**Cause.**

- The case `orchestrator.helper-browser-page` routes to the built-in Browser helper ("Open https://example.com in the browser…").
- That helper opens a real `WKWebView` through `BrowserSession` (`Packages/OsaurusCore/Browser/Runtime/BrowserSession.swift`) inside the eval process.
- WebKit then starts its GPU, Networking, and WebContent helpers. These are system XPC services that launchd runs under their own sandboxes, not under the eval's `sandbox-exec` profile.
- The helpers created their per-client temp directories, named after the client `osaurus-evals`, outside the throwaway root.
- The Networking helper also fetched https://example.com from outside the eval sandbox.

So `sandbox-exec` confines the eval process itself, but not work that system services do for it. The kernel guard held for the eval process: its own WebKit attempts to create `~/Library/WebKit/osaurus-evals/WebsiteDataStore/...` were refused with `EPERM`, and 93 `[Insights] append failed` lines show other writes refused the same way.

**What the check did and didn't see.**

- Nothing changed under `~/.osaurus` or the Instance roots during the run. The Osaurus app was running.
- `~/Library/WebKit/osaurus-evals` and `~/Library/HTTPStorages/osaurus-evals*` already existed from earlier ordinary eval runs. A metadata-only check (`find -newermt`) found nothing in them modified during this run.
- **Defect in the test.** The fingerprint doesn't watch `~/Library/WebKit` or `~/Library/HTTPStorages`. It caught this failure through the temp-folder entries, but a fix has to add both locations to the watched set.

**Not done, because work stopped.** The four leaked directories are still in place. They are empty or near-empty WebKit scratch folders in a system temp location, and I didn't delete them. To remove them:
`rm -rf /var/folders/sc/n8x5zlv551b5rf4ktd1zg6100000gn/T/com.apple.WebKit.*+osaurus-evals-55554944447a6e00e95e3f78a61f872e56bc1b00`

## What was built (committed on `agent-mode/stage-0`, local only)

| Commit | Content |
| --- | --- |
| eef7c113d, fa3d4899d, a6647a634 | Working documents: the spec and the vmlx hook spec (both unchanged), `standing-rules.md` (verbatim), `plan.md` |
| eb35f1e0b | Strict isolation. The `OSAURUS_EVALS_STRICT_ISOLATION=1` bootstrap never seeds from `~/.osaurus` and refuses to start unless sandboxed with the keychain disabled, `OSU_MODELS_DIR` set, and its temp and test roots inside a wrapper run directory. Also: `osaurus-evals isolation-probe`, `scripts/agent-mode/isolation.sb`, `run-isolated.sh`, `isolation_fingerprint.py`, and `test-isolation.sh`. Eval-harness temp folders now resolve through `EvalStrictIsolation.temporaryDirectory`, which returns the same value as before outside strict mode. |
| 937a1fca2 | Router-unchanged goldens, captured on `main` e32730c1e before any OsaurusCore source change. They cover the composed Orchestrator prompt and tool schema (local and cloud model class), five `OrchestratorContextPolicy` cuts, and the injected user prefix plus the session-state block. The test is `RouterUnchangedGoldenTests`. |
| this commit | `Packages/OsaurusEvals/Config/agent-mode.json` (provisional values), `scripts/agent-mode/spend_ledger.py`, the wrapper's spend-cap enforcement, this report, and `summary.md`. |

Not built, because work stopped: Stage 0.1 to 0.6 (mode flag, native-all variant, signal interface, turn telemetry, OrchestratorAgent suite and catalogs, held-out runner, scripted inputs, scorer, baselines, Makefile lanes), and Stages 1 to 4.

## Results (raw, dev set)

| Check | Result | Evidence |
| --- | --- | --- |
| `EvalStrictIsolationTests` (OsaurusEvals) | 10/10 passed | `build/agent-mode/test-strict.log` |
| `test-isolation.sh`, run 1 | FAIL, harness defect, fail-closed: under `sandbox-exec`, `FileManager.temporaryDirectory` ignores `TMPDIR`, so the preflight refused the run. Nothing was written outside the root. Fixed in eb35f1e0b. | `build/agent-mode/isolation-test/run1/` |
| `test-isolation.sh`, run 2 | PASS: guard 7/7 probe checks, the detection control caught the unsandboxed canary, TerminalApproval 4/4 with the fingerprint unchanged. The app was running. | `build/agent-mode/isolation-test/run2/summary.txt` |
| `RouterUnchangedGoldenTests` | record: 3/3 tests (10 goldens); verify in a fresh root: 3/3; negative control (one golden byte altered): failed as expected | `build/agent-mode/golden-{record,verify,negative}.log` |
| Router reference, `Orchestrator`, cloud | **19 passed / 10 failed / 1 errored of 30.** This run failed the isolation check, so it is not a valid reference. | `build/agent-mode/reference/cloud/Orchestrator-r1/Orchestrator.json` (sha256 `f5454e4f…5804`) |
| Router reference, `AgentLoop` and `AgentLoopFrontier` | not run (stopped) | |

The 11 cases that didn't pass on that Orchestrator run were not investigated, because work had stopped. Failed: `delegate-from-empty-pool`, `helper-code-script`, `recovery-builder-not-a-repo`, `recovery-workflow-missing-input`, `team-builder-project`, `team-courier-replies`, `team-keeper-downloads`, `team-keeper-pdf`, `team-planner-calendar`, `team-scout-web`. Errored: `team-files-edit-readme`. The many `team-*` failures may come from the unseeded strict root, which has no teammates, rather than from the model. That is unverified.

**Run details.**

- Source commit: 937a1fca2. OsaurusCore is identical to `main` e32730c1e.
- Model: `nearai/Qwen/Qwen3.8-27B` (NEAR AI, FP8, 262k context).
- Judge: none configured, so self-judge.
- Spend: $0.042 of the $10 provisional cap. That is 177,956 input and 25,861 output tokens, with one unmetered case charged the provisional default (`build/agent-mode/spend-ledger.json`).
- Local lane: not run. No MLX `default.metallib` exists on this machine (`make app` has not been built), so local model evals can't load.

## Provisional values (all in `Packages/OsaurusEvals/Config/agent-mode.json`)

- Cloud model `nearai/Qwen/Qwen3.8-27B`. The spec says "currently a 31B", and NEAR AI lists none.
- Price: $0.04 input, $0.018 cache read, and $1.35 output per million tokens, from NEAR AI's model list on 2026-12-17.
- Spend cap: $10 for the whole run. The spec gives no value.
- Unmetered-case charge: 60k input and 6k output tokens.
- Router-unchanged tolerance: 0.05 absolute pass rate.
- Baseline reproducibility tolerance: 0.05.

## Skipped and why

- The script that builds cases from logged usage, per your correction. No usage logs were read, and no real conversation was sent anywhere.
- The Apple-app steps (Stage 2), which need your Apple apps.
- The spec's hand review of a sample of the dev cases, which needs you.
- The held-out set, which the standing rules forbid creating or reading.
- Live Release-app UI proof: `BLOCKED` (Stage 5, headless-only run).
- The sandbox denial-log check: dropped after three attempts produced no `sandbox-exec` entries in the unified log. Denials are proven by the in-sandbox probe instead.

## Question after the second stop

How should the watched set treat writes by other processes into `~/Library/HTTPStorages` and `~/Library/WebKit`? Asked in chat on Dec 18; the answer will be recorded in `standing-rules.md`.

## Questions after the first stop (answered Dec 18; see `standing-rules.md`)

1. **How should isolation treat work done by system services?** `sandbox-exec` cannot confine XPC services such as WebKit's helpers, `cfprefsd`, or `trustd`, which act for the eval outside its sandbox. Choose one:
   - deny the eval any connection to WebKit's XPC services, so browser cases fail closed and are recorded as skipped;
   - drop browser-routing cases from agent-mode runs;
   - run agent-mode evals in a separate macOS user account or VM, where nothing system services write can touch your files.

   The first keeps the current design. It must be paired with adding `~/Library/WebKit` and `~/Library/HTTPStorages` to the fingerprint.
2. **May I delete the four leaked WebKit temp directories** listed above?
3. **May the local lane read downloaded model weights, read-only**, through `OSU_MODELS_DIR`? It also needs `make app` once, or an `OSAURUS_MLX_METALLIB` path, for the MLX kernels.
4. **Confirm the cloud model** (`Qwen/Qwen3.8-27B`, since no 31B is listed) **and the spend cap** ($10 provisional).
