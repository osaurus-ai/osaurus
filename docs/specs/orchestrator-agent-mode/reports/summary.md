# Run summary: Orchestrator agent mode, unattended run

**The run stopped in Stage 0 for the third time.** The branch is rebased onto `main` e22745cc9, which has the vmlx-swift probes. The local smoke pass failed the write-outside-root check. Eight files in a real Osaurus instance (`~/.osaurus-spaces/d0c3bc83-…/data`: activity, the announcements cache, and sync files) changed within six seconds, about four minutes into the run. The installed Osaurus app had been running since before the run started. The timing and the sandbox denials point to that app's own periodic work, not the eval, but the strict `instance-roots` group fails on any change, and the check was not relaxed. See `stage-0.md`, "Third stop". Nothing was pushed, and no long run started. All scores are dev-set scores.

**Done on the new pin:**

- The signal interface, with a probe-backed local provider. The cloud lane stays `.missing`.
- The signal-replay CLI and report script.
- The OrchestratorAgent dev suite and catalogs.
- Router-unchanged goldens: pass.
- `test-isolation.sh`: pass.
- An isolated replay smoke of 16 rows: every reading measured, no inexact class.

The two replay tests have not run on the full dev set. No local baseline was taken on this pin, and the smoke run's timings don't count, because other heavy builds were running on the machine.

## What you must decide or supply, in order

1. **The running Osaurus app during strict runs.** The installed app writes its own instance data while it runs, and any such write fails the check. One option is to quit Osaurus for the duration of local runs. The other is for you to decide how `instance-roots` treats writes by the app itself.
2. **Smoke pass.** With 1 settled, rerun the local smoke on a quiet machine (no other builds), then the cloud smoke on this pin, and show you the result.
3. **Replay scope.** Estimated from the replay smoke, the full replay is about 4 hours without the native-all framing on the large catalog. That part alone is about 7 hours more: 300 native tools, about 23,000 prompt tokens per case, paid cold each time. Decide whether to include it.
4. **Router reference.** Rerun `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier` on this pin under strict isolation, then decide whether the provisional router-unchanged tolerance (0.05) stands.
5. **Spec open decisions** 3 (budgets) and 8 (cloud signals).
6. **Held-out set** built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated.
7. **Hand review** of a sample of the dev cases.
8. **Live proof** for every stage PR is `BLOCKED` until Stage 5 (UI).
9. **A separate macOS user or a VM** before hostile-input stress.
