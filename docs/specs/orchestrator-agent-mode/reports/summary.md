# Run summary: Orchestrator agent mode, unattended run

**Dec 29, later: your seven answers are in, and nothing is waiting for a decision.** Details are at the end of `stage-5.md`.

- **Fold passes now wait** while the chosen model's provider isn't connected, and never run on a model that stands in for it. It has tests and was not checked in the running app.
- **CI's test limit** goes to 60 minutes in its own draft PR, #3946.
- **Two known limits are recorded for the beta:** late recall of 34/40, and that a wrong answer can be folded in as a decision.
- **Before the Beta label comes off,** the hostile-input cases must run. The beta limits stay until then.

**Dec 29: Stage 5 is done and reads PARTIAL. The run stops here, as you asked.** Agent mode is built behind a Beta flag that is off by default. Details are in `stage-5.md`. All scores are dev-set scores from one cloud model, and no gate is evaluated.

- **`main` is merged into every branch of the stack.** CI is green on all eight PRs that were open. Two needed a second run, one of them because CI's 45-minute limit cut it off.
- **A topic now has exactly one fold,** against about 1.9 before.
- **Recall late in a long conversation:** 34/40 in the last quarter, against 30/40 in the soak before. It still drops past the provisional tolerance. No fact is lost.
- **Waits during use:** 0.31 seconds at most.
- **Beta limits:** no Mail, Messages, or Shortcuts tools, and a card for every configuration change. The hostile-input cases stay skipped.
- **The UI was checked in a real build** on a throwaway root. Five faults were found that way and fixed.
- **With the flag off,** the same chat sent the same requests and wrote the same files as `main`. The capability index does not run.
- **Tests:** 17,598 run one at a time, 2 failures, both waiting for file-change reports that this Mac isn't delivering. One more test, from `main`, can wait forever on a busy Mac. It was run alone and passed.
- **Spend** is $46.47 of the $75 cap. $60 has not been passed.

**What you had to decide, all answered above:**

1. Whether CI's 45-minute test limit goes up.
2. Whether the screenshots may go into the repository or the PR.
3. Whether memory stays shared between the two modes.
4. Whether late recall of 34/40 is good enough for a beta.
5. What fold passes do when the chosen provider isn't connected.
6. When the hostile-input cases run.

A held-out set and the local lane are still needed before any gate can count.

**Dec 28, evening: the second Stage 4 follow-up is done and reads PARTIAL. The run stops here, as you asked. Stage 5 is not started.** Details are in `stage-4-followup-2.md`. All scores are dev-set scores from one cloud model, and no gate is evaluated.

- **Waits during use are gone in the soak.** The background pass is built. The longest wait was 0.59 seconds, against 434 before.
- **Recall late in the same soak got worse:** 30/40 in the last quarter, against 36/40. No fact is lost. I suspect the smaller background calls, but three things changed between the soaks.
- **The reminder is removed.** It gained 3.0 points against a limit of 3.4, so by the rule set before the run it showed no gain.
- **The recall target is still missed:** −4.3 points on the new set without the reminder. With it, the gap was −1.3.
- **The auto-approve switch** is out of release builds in its own draft PR, #3923, with CI green.
- **Two issues are filed:** #3921 for the router raw-text bug, and #3922 for the unreliable tests.
- **Tests:** 17,475 run one at a time, 3 failures. Two wait for file-change reports that this Mac isn't delivering at the moment, and the third passes alone.
- **Spend** is $44.62 of the $75 cap. $60 has not been passed.

**What you must decide, new in this follow-up, in order:**

1. How to fix the late recall drop. I suggest larger background calls and one new soak.
2. Whether the reminder gets another test on a new set.
3. Whether reading 4.6 times as many tokens for folds is acceptable for having no wait.

A held-out set and the local lane are still needed before any gate can count.

**Correction, Dec 27: CI was red on Stages 2, 3, and 4 from Dec 25, and none of the entries below say so.** One line doesn't compile with CI's Xcode, so the Core and evals tests never ran there for those stages. Every test count below is from this Mac. Details are in `stage-4-followup.md`.

**Dec 27, evening: the Stage 4 follow-up is done and reads PARTIAL. The run stops here, as you asked. Stage 5 is not started.** Details are in `stage-4-followup.md`. All scores are dev-set scores from one cloud model, and no gate is evaluated.

- **Spend passed $40.** It is $40.92 of the $75 cap. $60 has not been passed.
- **CI:** the compile fix works. Stages 0, 1, 2, and 4 are green. The follow-up (#3919) was green on its first run and red on its second, with only report lines changed between them, on a test that also fails on `main`. Stage 3 (#3906) is red after three runs, on a test that also fails on unrelated older branches.
- **Fold recall misses your 3-point target on both new sets:** −5.9 points before the fix and −3.7 after it. No fact is unrecoverable on either.
- **The recall fix was not really tested.** It is a reminder on attached summaries, and all 11 misses on the second set had no summary attached.
- **Idle passes:** 66 of 74, against 0 of 48 in Stage 4. The 8 that ran during use still took about 3.5 minutes at the median.
- **Raw tool-call text at the step cap:** 0 of 36 cap hits with the fix, against 7 of 38. Router mode may have the same fault, and it is unchanged.
- **Replies that contradict a worker without evidence:** 3 of 17.
- **Built:** the hot set promoted by use, the 60% idle mark, the refusal of a repeated declined change, and the asker and thread on template changes. **Proposals only:** background fold passes, and workflows in the history.
- **A release build can't use the eval helper that answers approval cards.** An older auto-approve switch, also on `main`, still compiles in.

**Tests:** 17,465 run one at a time, 1 failure, in a folder-watcher test this work doesn't touch. It passed 3 of 3 times alone.

**What you must decide, new in this follow-up, in order:**

1. What to try next on fold recall. The misses are now mostly turns with no summary attached and no search.
2. Whether the reminder stays, since no independent run shows it helps.
3. Whether the router-mode version of the raw-text bug may be fixed.
4. What to do about the unreliable test on #3906.
5. Whether the older auto-approve switch is also compiled out of release builds.
6. Whether to build the background fold pass, and at what mark it starts preparing.
7. Whether a workflow's switches belong in the configuration history.

A held-out set and the local lane are still needed before any gate can count.

**Dec 26, 23:20 PST: Stage 4 is done and reads PARTIAL. The run stops here, as you asked. Stage 5 is not started.** Details are in `stage-4.md`. All scores are dev-set scores from one cloud model, and no gate is evaluated.

- **Capability choice holds up:** no detectable change at this sample size, from an empty conversation to 1,000 exchanges, or over a soak of about 945.
- **Recall drops late in a long conversation:** 34/34 in the first quarter of the soak and 32/40 in the last. The model gets everything the prompt still shows (104/104) and 37/50 of what sits only inside a fold. Nothing is lost from storage.
- **Fold passes make the user wait.** All 77 ran while the user was active, and the median took about 6 minutes on the cloud model.
- **Folding did not work at realistic sizes before this stage.** A pass never finished. That is fixed. Stage 3's counted run could not show it, because its windows were too small.
- **Larger catalogs pick the wrong capability more often,** 0/36 on 10 entries against 3/36 on 300. It is one case and one near-duplicate, `transcribe_audio` for `meeting_minutes`.
- **Failures are reported honestly** in all 34 of 36 runs that reached the failure and got a reply. An earlier counted run had a harness fault of mine in 6 rows. Both runs are in the report.
- **Skipped:** the 11 hostile-input cases. **Deferred:** every local row.

**Router mode:** no suite dropped. Orchestrator rose from 51/57 to 54/57, past the tolerance, which your Dec 25 rule reports without stopping.

**Tests:** 17,450 run one at a time, 0 failures. Stage 3's three failures passed this time, but they also fail on and off on `main`.

**Spend** is $36.12 of the $75 cap. Neither $40 nor $60 has been passed.

**What you must decide, new in Stage 4, in order:**

1. Whether a pass may start earlier when the user is away (a lower idle mark). This decides whether users see the wait at all.
2. Whether a wait of several minutes is acceptable when a pass does run during use.
3. What the recall target is for answers that sit only inside a fold: 74% here, 92% in Stage 3's small windows.
4. Whether a declined approval card is blocked until the user asks for it again. The model sent it again unasked in 3 of 6 runs.
5. A separate macOS user or VM, before the hostile-input cases can run.

A held-out set and the local lane are still needed before any gate can count. The open questions in the entries below still stand.

**Dec 26, 03:00 PST: Stage 3 is PARTIAL and the router stop is cleared.** You had me rerun Orchestrator on `main` and on Stage 3 back to back. The pair is 50/57 on Stage 3 against 51/57 on `main`: no detectable change at this sample size. The 57/57 that stopped work did not repeat. All results are in `stage-3.md`, including one uncounted `main` run (50/57) that ended before its isolation check because the process hosting it restarted.

**Tests:** 17,446 run one at a time, 3 failures. The same three fail on plain `main`, and so do the two failures reported in Stages 1 and 2.

**The router rule changed** as you chose: work stops on a failed byte-level test or a drop beyond the tolerance, and a rise is only reported.

**Stage 4's 11 hostile-input cases are skipped** as you chose, out of 23.

**Spend** is $30.94 of the $75 cap. Neither $40 nor $60 has been passed.

**What you must decide:** items 4 and 5 of the next entry (the recall target and the history budgets), and the open questions further down. Items 1 to 3 are answered.

**Dec 25, 07:20 PST: stopped. The live router check on Stage 3 read CHANGED.** Orchestrator passed 57/57 on the Stage 3 branch against 51/57 on `main` (+10.5 points, tolerance 5). AgentLoop (202/216 on both) and AgentLoopFrontier (117/129 against 116/129) did not move. The byte-level router tests pass, so the prompt, tools, and messages are the same as on `main`. The cause is not known. Details are in `stage-3.md`.

**Stage 3 so far, PARTIAL:** recall after folding is 403/432 (93.3%), against 432/432 without folds. No folded fact is lost: `read_fold` still returns every one. The counted run is not independent, because I changed the fold search after two smokes on the same cases. The full test suite has not been run, and nothing from Stage 3 is pushed.

**Spend** is $30.53 of the $75 cap. Neither $40 nor $60 has been passed.

**What you must decide, in order:**

1. How to clear the router stop.
2. Whether the live router check should keep its 5-point tolerance. With nothing changed, Orchestrator alone would trip it about 28% of the time.
3. Whether the 11 hostile-input cases in Stage 4 may run. You said on Dec 18 that a separate macOS user or VM comes first, and there is none, so they are off.
4. What the recall target after folding is. The spec names one but gives no number.
5. What the history budgets are per window size (spec open decision 3).

The questions in the entries below are still open.

**Dec 24, 18:15 PST: Stage 2 is PARTIAL and the router stop is cleared.** Work stopped at 15:31 because the live router check read CHANGED: Orchestrator was 52/57 on this branch against 49/57 on `main`. Five of `main`'s eight misses were NEAR AI outages (HTTP 503). You had me rerun that suite on `main`. It scored 51/57 with no errored trial, so the gap is +1.75 points: no detectable change at this sample size. AgentLoop (202/216 on both) and AgentLoopFrontier (117/129 against 116/129) were inside the tolerance both times. Both `main` results are in `stage-2.md`.

**Tests:** 17,419 run one at a time, 2 failures, both also seen in Stage 1. The default parallel run hung and gave no result.

**Spend** is $27.74 of the $75 cap. Neither $40 nor $60 has been passed.

**What you must decide, in order:**

1. Whether the first version ships with a hot set. On single requests it cut missed use from 18/396 to 1/396, mostly through one entry, `research_agent`.
2. How history should credit a change made from a template. Today the template gets the credit, and the Orchestrator and the thread are lost.
3. Whether workflows join the configuration document and its history.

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
