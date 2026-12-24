# Run summary: Orchestrator agent mode, unattended run

**Dec 24, 15:31 PST: STOPPED in Stage 2. The live router check reads CHANGED.** The Orchestrator suite scored 52/57 on this branch against 49/57 on `main`, +5.26 points against the provisional 5-point tolerance. AgentLoop (202/216 on both) and AgentLoopFrontier (117/129 against 116/129) are inside it. Isolation was clean.

Five of `main`'s eight misses are NEAR AI outages (HTTP 503) from the Dec 20 reference run, not model behavior. Without errored trials the gap is +0.3 points, but that reading came after the result, so the verdict stands. Details are in `stage-2.md`, "Router mode".

**Where the stages stand:**

- **Stage 2:** counted runs done, report written, PARTIAL. The full test suite hasn't run, and nothing is pushed.
- **Stages 3 and 4:** code and harness are committed locally. No cloud run has started.
- **Spend** is $27.60 of the $75 cap. Neither $40 nor $60 has been passed.

**What you must decide, in order:**

1. **How to clear the router stop.** The reference needs a clean Orchestrator run, or you accept the evidence as it is.
2. Whether the first version ships with a hot set. On single requests it cut missed use from 18/396 to 1/396, mostly through one entry, `research_agent`.
3. How history should credit a change made from a template. Today the template gets the credit, and the Orchestrator and the thread are lost.
4. Whether workflows join the configuration document and its history.

The two questions in the next entry are still open. The second one now decides most of the hot set's gain.

**Dec 23, 22:40 PST: the owner reviewed Stage 1 and started Stages 2 to 4.** Stage 1 stays PARTIAL and no gate is evaluated. The four questions asked before Stage 2 are answered at the top of `stage-1.md`, from existing rows and with no new spend. Spend is $19.85 of the new $75 cap. The run stops after the Stage 4 report.

**What you must decide, new since the review:**

1. Whether a reply that names an assumed value without marking it as an assumption counts as "stated". v3 says no. It affects 20 of the 252 missing-input rows (see `stage-1.md`).
2. Whether research done with the native web tools counts as correct on the research cases. It doesn't under v2 or v3, and it is behind most of the remaining missed use.

**Dec 23, 19:03 PST: the Part B rerun is complete. Stage 1 reads PARTIAL, no gate is evaluated, and Stage 2 waits for the owner's review.** Dev-set scores, one cloud model, 3 runs, 3 catalogs:

- **v2 cases (the reference): no detectable change** between the gateway and native-all on any measured metric at this sample size. Missed use is 5/131, 3/131, and 7/132 against 5/129, 3/132, and 3/131 on small, medium, and large. This is not a pass: the missed-use detection limit is 6.7 points, wider than the old 5-point margin.
- **v1 cases (comparison only):** the missed-use gap went from +10.6, +9.8, and +6.3 points to +1.6, −0.8, and 0.0. Wrong capability on the large catalog is still higher on the gateway, 4/123 against 1/123.
- **Missing input:** the gateway asked on 89/126 rows and native-all on 77/126. The rest invented a value, except one that omitted it.
- **Built-in skills in the index:** a skill was invoked first on 8/131 rows, and research requests suffer most.
- **Weights are unfitted.** The embedding model is `minishlab/potion-base-4M`. Calibration is missing.
- **Spend** is $19.85 of the $25 cap.

**Correction.** The router check below is described as "passed". The supported reading is "no detectable change at this sample size".

**Decide next, in order** (details in `stage-1.md`):

1. Whether this rerun is enough to start Stage 2.
2. Whether the detection limit replaces the 0.05 margin.
3. Whether a built-in skill that does the same job as a catalog capability counts as correct.
4. Whether any rejected or invented argument values are acceptable.
5. When the Mac is free for the probe replay, and whether to set up a separate macOS user.

Item 0 in the older list further down is answered. The entries from here on are kept as written.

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
