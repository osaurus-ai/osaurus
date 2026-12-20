# Run summary: Orchestrator agent mode, unattended run

**Stopped on Dec 20 at 15:19 PST (tenth stop): the `main` reference for the router-unchanged check failed its isolation check.** `main`'s evals binary doesn't have the branch's strict-isolation exclusions. It ran the browser case, and WebKit's system helpers wrote eval-named folders outside the root. The sandbox still denied every read of your home folder and every Apple-app service. The branch side is complete with clean checks (cloud, 3 trials, existing suites): Orchestrator 51/57, AgentLoop 202/216, AgentLoopFrontier 113/129. Whether router results changed is still unknown. Stage 1 is built, unit-tested, and committed locally on `agent-mode/stage-1`, but not run. Details are in `stage-0.md` (tenth and ninth stops).

Stage 0 is PARTIAL. The branch `agent-mode/stage-0` sits on `main` e22745cc9 with vmlx-swift 58c9e2303 and is local only; nothing was pushed. Since Dec 20 the run is cloud-first (owner decision): local confirmations are deferred, and every gate reads PARTIAL until the local lane confirms it. The spend cap is $25, with the notice at $20; spend is $4.15.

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

0. **The router reference.** Choose what `main` reference to compare against. My recommendation is `main` e22745cc9 plus the two harness-only isolation commits (eb34e4473, 60084fd54), which skips the same cases the branch skips. Unchanged `main` can't run under strict isolation.
1. **Machine quiet during local runs.** Osaurus must stay closed. So must Claude, while its `osaurus mcp` server can relaunch Osaurus. No Finder window may be open on Osaurus folders. Each of these has stopped a run.
2. **Remaining local runs.** The replay rerun takes about 11 hours, and the local arm baselines about 60 hours at 3 runs (about 20 hours at 1 run). The evals binary has to be rebuilt first.
3. **Router reference.** Rerun and score `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier`. Then decide whether the provisional router-unchanged tolerance (0.05) stands.
4. **Spec open decisions** 3 (budgets) and 8 (cloud signals).
5. **A held-out set** built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated.
6. **Hand review** of a sample of the dev cases.
7. **Live proof** for every stage PR is `BLOCKED` until Stage 5 (UI).
8. **A separate macOS user or a VM** before hostile-input stress.
