# Stage 0 report: STOPPED, the write-outside-root check failed

**Status: STOPPED.** The standing rule applies: "If the isolation test fails, stop all work and write down why." Stage 0 was not finished, and Stages 1 to 4 were not started. No branch was pushed and no PR was opened. All scores below are dev-set scores.

## Why the run stopped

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

## Questions that need you

1. **How should isolation treat work done by system services?** `sandbox-exec` cannot confine XPC services such as WebKit's helpers, `cfprefsd`, or `trustd`, which act for the eval outside its sandbox. Choose one:
   - deny the eval any connection to WebKit's XPC services, so browser cases fail closed and are recorded as skipped;
   - drop browser-routing cases from agent-mode runs;
   - run agent-mode evals in a separate macOS user account or VM, where nothing system services write can touch your files.

   The first keeps the current design. It must be paired with adding `~/Library/WebKit` and `~/Library/HTTPStorages` to the fingerprint.
2. **May I delete the four leaked WebKit temp directories** listed above?
3. **May the local lane read downloaded model weights, read-only**, through `OSU_MODELS_DIR`? It also needs `make app` once, or an `OSAURUS_MLX_METALLIB` path, for the MLX kernels.
4. **Confirm the cloud model** (`Qwen/Qwen3.8-27B`, since no 31B is listed) **and the spend cap** ($10 provisional).
