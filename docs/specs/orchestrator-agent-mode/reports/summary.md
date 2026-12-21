# Run summary: Orchestrator agent mode, unattended run

**Stopped on Dec 21 at 02:16 PST (eleventh stop): the first Stage 1 cloud arm run failed its isolation check.** An eval-named leftover in the shared `/tmp`, `osaurus-evals-prep.log`, created by another session on Dec 16–17, was removed during the run by something other than the eval. The sandbox denies all eval writes outside the run root, deletes included. Its 414 rows don't count. Stage 1 is built and unit-tested on the local branch `agent-mode/stage-1`; see `stage-1.md`.

Earlier, on Dec 20 at 22:30, the cloud router-unchanged check passed within its provisional tolerance. It compared the branch with `main` plus the harness, 3 trials each, with every isolation check clean. Orchestrator was 51/57 against 49/57, AgentLoop 202/216 against 202/216, and AgentLoopFrontier 113/129 against 116/129. These are existing harness suites scored on one cloud model with a self-judge, so they are not held-out scores, and the result reads PARTIAL until the local lane confirms it.

Stage 0 is PARTIAL. The branch `agent-mode/stage-0` sits on `main` e22745cc9 with vmlx-swift 58c9e2303 and is local only; nothing was pushed. Since Dec 20 the run is cloud-first (owner decision): local confirmations are deferred, and every gate reads PARTIAL until the local lane confirms it. The spend cap is $25, with the notice at $20; spend is $5.41.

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

0. **Stage 1 questions** (`stage-1.md`):
   - how runs handle eval-named files that other processes change in shared locations (two stops so far)
   - whether the gateway arm gets iteration room for its `describe` step
   - when to push the two stage branches as stacked draft PRs
1. **Machine quiet during local runs.** Osaurus must stay closed. So must Claude, while its `osaurus mcp` server can relaunch Osaurus. No Finder window may be open on Osaurus folders. Each of these has stopped a run.
2. **Remaining local runs.** The replay rerun takes about 11 hours, and the local arm baselines about 60 hours at 3 runs (about 20 hours at 1 run). The evals binary has to be rebuilt first.
3. **Router tolerance.** Decide whether the provisional router-unchanged tolerance (0.05) stands. The cloud check passed under it, and the local lane is still to be run.
4. **Spec open decisions** 3 (budgets) and 8 (cloud signals).
5. **A held-out set** built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated.
6. **Hand review** of a sample of the dev cases.
7. **Live proof** for every stage PR is `BLOCKED` until Stage 5 (UI).
8. **A separate macOS user or a VM** before hostile-input stress.
