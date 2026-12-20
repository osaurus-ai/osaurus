# Run summary: Orchestrator agent mode, unattended run

**Stopped on Dec 20 at 12:48 PST (ninth stop): the cloud router-unchanged check failed an isolation check.** On its third branch suite, AgentLoopFrontier, one file was removed from the eval-named cache folder `~/Library/Caches/osaurus-evals` (most likely macOS's cache cleanup on a 99%-full disk, but not proven). The real Osaurus app was also running from 11:10. The `main` reference never ran, so whether router results changed is still unknown. Stage 1 is built and unit-tested but not committed or run. All scores are dev-set scores. Details are in `stage-0.md`.

Stage 0 is PARTIAL. The branch `agent-mode/stage-0` sits on `main` e22745cc9 with vmlx-swift 58c9e2303 and is local only; nothing was pushed. Since Dec 20 the run is cloud-first (owner decision): local confirmations are deferred, and every gate reads PARTIAL until the local lane confirms it. The spend cap is $25, with the notice at $20; spend is $3.91.

**Done:**

- Steps 0.1 to 0.6 are built and unit-tested:
  - the mode flag and per-case fixture
  - the native-all variant (router-unchanged goldens pass)
  - the signal interface with a probe-backed local provider (cloud stays `.missing`)
  - turn telemetry
  - 69 agent-written dev cases with catalogs of 10, 50, and 300 entries
  - the arm runner and scorer
  - held-out mode, tested on a synthetic folder only
  - the three Makefile lanes
- The smoke pass ran on both lanes, and every per-suite isolation check passed.
- Cloud arm baselines: 1,242 rows, 3 runs. Native-all missed use goes 2.3%, then 4.5%, then 6.8% as the catalog grows, with no unneeded use. The router arm misses about 55% and never names a catalog entry. Run-to-run spread is at most 4.9%, inside the provisional 5% tolerance. Spend was $3.40 at that point.

**Not done:**

- The signal replay doesn't count. The full pass failed its isolation check on a Finder `.DS_Store` in the real instance.
- The local arm baselines weren't run.
- The local router reference baselines ran with clean isolation checks but were never scored.
- Every git-ignored build output, including `build/` and `Packages/OsaurusEvals/.build`, was deleted at about 08:26 on Dec 20, outside this session. The raw artifacts the reports cite are gone.

## What you must decide or supply, in order

0. **The ninth stop.** Decide how to resume the router check:
   - Keep Osaurus closed during runs.
   - Either free disk space, or let me delete the stale `~/Library/Caches/osaurus-evals` folder (an old URL cache from earlier unsandboxed runs) so macOS cleanup can't touch an eval-named path mid-run. The check stays strict either way.
   - Then AgentLoopFrontier on the branch reruns, followed by the `main` reference and the comparison.
1. **Machine quiet during local runs.** Osaurus must stay closed. So must Claude, while its `osaurus mcp` server can relaunch Osaurus. No Finder window may be open on Osaurus folders. Each of these has stopped a run.
2. **Remaining local runs.** The replay rerun takes about 11 hours, and the local arm baselines about 60 hours at 3 runs (about 20 hours at 1 run). The evals binary has to be rebuilt first.
3. **Router reference.** Rerun and score `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier`. Then decide whether the provisional router-unchanged tolerance (0.05) stands.
4. **Spec open decisions** 3 (budgets) and 8 (cloud signals).
5. **A held-out set** built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated.
6. **Hand review** of a sample of the dev cases.
7. **Live proof** for every stage PR is `BLOCKED` until Stage 5 (UI).
8. **A separate macOS user or a VM** before hostile-input stress.
