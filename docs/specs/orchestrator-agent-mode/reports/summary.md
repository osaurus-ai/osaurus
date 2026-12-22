# Run summary: Orchestrator agent mode, unattended run

**Dec 21, 20:00 PST: the Stage 1 cloud arms ran in full, with every isolation check clean.** On the dev set, the gateway is outside the provisional 0.05 margin of native-all:

- **Missed use** fails the margin on every catalog: 15.2%, 12.9%, and 12.4% against 4.6%, 3.0%, and 6.1% on small, medium, and large.
- **Argument error** fails it on the large catalog: 7.3% against 0%.
- **Unneeded use and wrong capability** are within the margin.
- **Calibration** is missing on both arms.

The traces show three causes: the model asked for missing inputs after reading the contract, it chose built-in skills instead of catalog entries, and it invoked without describing first. These are dev-set scores on one cloud model. No gate is evaluated, and everything reads PARTIAL until the local lane confirms it. Stage 0 and Stage 1 are open as draft PRs [#3866](https://github.com/osaurus-ai/osaurus/pull/3866) and [#3867](https://github.com/osaurus-ai/osaurus/pull/3867). Details are in `stage-1.md`.

Earlier, on Dec 20 at 22:30, the cloud router-unchanged check passed within its provisional tolerance. It compared the branch with `main` plus the harness, 3 trials each, with every isolation check clean. Orchestrator was 51/57 against 49/57, AgentLoop 202/216 against 202/216, and AgentLoopFrontier 113/129 against 116/129. These are existing harness suites scored on one cloud model with a self-judge, so they are not held-out scores, and the result reads PARTIAL until the local lane confirms it.

Stage 0 is PARTIAL. The branch `agent-mode/stage-0` sits on `main` e22745cc9 with vmlx-swift 58c9e2303 and is local only; nothing was pushed. Since Dec 20 the run is cloud-first (owner decision): local confirmations are deferred, and every gate reads PARTIAL until the local lane confirms it. The spend cap is $25, with the notice at $20; spend is $8.72.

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
   - whether built-in skills stay in the gateway index for the arm comparison
   - how dev cases should treat asking for a missing input
   - when the default exposure may change
1. **Machine quiet during local runs.** Osaurus must stay closed. So must Claude, while its `osaurus mcp` server can relaunch Osaurus. No Finder window may be open on Osaurus folders. Each of these has stopped a run.
2. **Remaining local runs.** The replay rerun takes about 11 hours, and the local arm baselines about 60 hours at 3 runs (about 20 hours at 1 run). The evals binary has to be rebuilt first.
3. **Router tolerance.** Decide whether the provisional router-unchanged tolerance (0.05) stands. The cloud check passed under it, and the local lane is still to be run.
4. **Spec open decisions** 3 (budgets) and 8 (cloud signals).
5. **A held-out set** built by someone other than the coding agent and stored outside the repository. Without it, no stage gate can be evaluated.
6. **Hand review** of a sample of the dev cases.
7. **Live proof** for every stage PR is `BLOCKED` until Stage 5 (UI).
8. **A separate macOS user or a VM** before hostile-input stress.
