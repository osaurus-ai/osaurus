# Stage 4 follow-up 2 report: PARTIAL. The waits are gone, but recall late in a long conversation got worse

**Status: PARTIAL, no gate evaluated.** This covers the owner's note of Dec 28, seven items. Stage 5 is not started.

- **Waits during use: solved in the soak.** All 11 passes that ran while the user stayed had been prepared ahead. The longest wait was 0.59 seconds, against 434 seconds before.
- **Recall in the same soak fell:** 30/40 in the last quarter, against 36/40 in the soak before. No fact is lost. The likely cause is the smaller background calls, which cut the history into many small folds. This is not proven, because three things changed between the two soaks.
- **The reminder showed no gain by the rule fixed before the run, so it is removed.** It came close: +3.0 points, against a limit of 3.4.
- **Without the reminder, the recall target is missed:** −4.3 points on the new set, and the target is 3. With it, the gap was −1.3.
- **The auto-approve switch** is out of release builds in its own draft PR, [#3923](https://github.com/osaurus-ai/osaurus/pull/3923). Its CI is green.

All scores are dev-set scores on agent-written cases, from one cloud model. Every label is the coding agent's own, with no second reader. Live app proof is `BLOCKED (Stage 5, headless-only run)`, so nothing here is claimed as fixed or proven in the app.

## The seven items

| Item | State |
| --- | --- |
| 1. Attach summaries more readily | **Done.** The mark went from 0.55 to 0.40. Measured once, on Set 3 |
| 2. Test the reminder | **Done.** No gain by the rule, removed with its test |
| 3. Router raw-text bug | **Written up** as [#3921](https://github.com/osaurus-ai/osaurus/issues/3921). Router mode is unchanged |
| 4. Unreliable tests | **Listed** in [#3922](https://github.com/osaurus-ai/osaurus/issues/3922) |
| 5. Auto-approve switch | **Draft PR** [#3923](https://github.com/osaurus-ai/osaurus/pull/3923) against `main` |
| 6. Background fold pass | **Built,** measured in one soak |
| 7. Workflow switches in the history | **In the proposal,** [proposals.md](../proposals.md). Nothing is built |

## Source and setup

| Run | Source | Trials | Isolation check |
| --- | --- | --- | --- |
| Set 3 | b3ef00ec7 | 3 arms, 3 runs each, 729 rows | clean |
| Soak | f9912b8f5 | 4 runs, 422 rows | clean |

- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B` with the provider's defaults, which also writes the folds. Embedding model `minishlab/potion-base-4M`, unfitted.
- **Spend:** $44.62 of the $75 cap, $3.70 of it on this note. $60 has not been passed.
- **Sleep:** every lane now keeps the Mac awake and refuses to start on battery. Neither run was interrupted. Nothing from Set 1 was rerun.

## Items 1 and 2: Set 3

Three new conversations, one mixing German and English, of 54 to 97 exchanges and about 18,000 to 36,000 tokens. The rules were written in [proposals.md](../proposals.md) before the run, and the set was run once.

| After reading | Right | Gap to unfolded | Detection limit |
| --- | --- | --- | --- |
| 0.40 mark, with the reminder | 230/233 (98.7%) | −1.3 | 2.1 |
| **0.40 mark, no reminder (this ships)** | **223/233 (95.7%)** | **−4.3** | 1.5 |
| Unfolded | 233/233 (100%) | | |

One question per arm is left out, because its request failed in one arm.

**The reminder: +3.0 points, limit 3.4.** That reads "no detectable change at this sample size", so by the rule it is removed. The signs still lean its way:

- With it, the model searched in 27 of 243 turns. Without it, in 13.
- When the answer sat only inside a fold, it was right in 28 of 31 turns with the reminder and 25 of 33 without.
- One question was missed in all 3 runs without it and answered in all 3 with it.

**The target is not met** by the version that ships. **No fact is unrecoverable** in either folded arm.

**The new mark has no control arm,** so its effect can't be separated out. It did act: in the arm with the reminder, 75 of 243 turns got a summary, and the old mark would have attached 17 of those.

**Reading.** I read all 15 scored misses. One is right in other words, and one is the failed request. I also read a random 36 passing replies, all right, and all 27 answers about something never said, which all say it isn't there.

## Item 6: the background fold pass

**How it works:**

- **Preparing starts at 70% of the history budget,** after a reply has finished. The folds are written on a copy, so nothing that is sent changes.
- **A message stops the call under way.** No call starts until that turn ends. Finished pieces are kept.
- **A finished pass is applied when the next message arrives,** once the history is at 80%, or while the user is away. If it isn't finished, the turn goes out unfolded.
- **The user waits only at 100% of the budget.** That never happened in the soak.
- **A prepared pass is dropped** if the fold state has changed or something it covers is now on hold.

**One soak, 4 runs of about 945 exchanges:**

| | Last soak | This soak |
| --- | --- | --- |
| Passes | 74 | 72 |
| While the user was away | 66 | 61 |
| During use | 8 | 11, all prepared ahead |
| **Median and longest wait** | **212 s, 434 s** | **0.29 s, 0.59 s** |
| **Total wait, all runs** | **1,881 s** | **3.5 s** |
| Calls stopped by a message | not possible | 339 |
| Tokens the fold model read | 1.6 million | 7.3 million |

- **Byte check:** 736 of 736 requests extended the one before when no pass was applied between them.
- **The waits depend on how long the user takes to reply.** I set 15, 30, 60, and 120 seconds in turn, with no measured basis. A faster user leaves less time to prepare.
- **Not shown for a local model.** Its calls are slower, so a message could stop each one before it finishes, and the user would then wait at 100%.
- **The price is 4.6 times as many tokens read.** Calls are a third of the size, each one carries the topic list again, and stopped calls are lost.

**Recall in the soak:**

| | Last soak | This soak |
| --- | --- | --- |
| First quarter | 34/34 | 34/34 |
| Second | 38/40 | 38/40 |
| Third | 39/40 | 30/39 |
| **Last** | **36/40** | **30/40** |
| Answer only inside a fold | 45/52 | 57/77 |
| Folds per run, mean | 367 | 583 |

- **The drop is past the tolerance:** −25.0 points from the first quarter to the last, with a limit of 11.5.
- **No fact is lost.** All 760 folded facts can still be read back. In all but one of the wrong answers, the fact was in some fold's summary.
- **What the misses look like:** one topic is spread over several folds, and the model gets or finds the wrong piece. A topic is now mentioned in about 14 folds, against about 10 before.
- **Why I suspect the smaller calls:** a background call gets 1,000 tokens of history, against 3,000 before, so it can't join exchanges that are far apart.
- **What speaks against certainty:** the 0.40 mark and the missing reminder also differ from the last soak. Within this soak, right and wrong answers show the same spread.
- **I changed nothing after seeing this,** because the note asked for one soak.

**Capability choice:** no detectable change from the first quarter to any later one, with one exception. Argument errors rose from 0/39 to 2/39 in the last quarter, inside the provisional tolerance. No capability row errored, and one recall request lost its connection.

**Reading.** I read all 21 wrong answers and a random 20 passing replies, all right. The replies for both runs are in [stage-4-followup-2-recall-labels.json](stage-4-followup-2-recall-labels.json).

## Item 5: the auto-approve switch

- **In a release build the switch is a constant `false`.** The new test compiles its file both ways and checks that setting it fails to compile in release.
- **The router byte tests pass** with the patch. They exist only on this stack, so they were run here, and CI on [#3923](https://github.com/osaurus-ai/osaurus/pull/3923) is the first compile on `main` itself.
- **Its full local run had 8 failures of 17,469.** Seven passed when run alone, twice. The eighth is the folder-watcher test from the last report. None of them uses the switch. They are listed in the PR.

## CI

| PR | Commit | State |
| --- | --- | --- |
| [#3866](https://github.com/osaurus-ai/osaurus/pull/3866), Stage 0 | deff1b90b | green |
| [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), Stage 1 | 7fc83f728 | green |
| [#3902](https://github.com/osaurus-ai/osaurus/pull/3902), Stage 2 | 64dde8e39 | green |
| [#3906](https://github.com/osaurus-ai/osaurus/pull/3906), Stage 3 | 825afb899 | **`test-core` red,** accepted by the owner |
| [#3910](https://github.com/osaurus-ai/osaurus/pull/3910), Stage 4 | 8811387b5 | green |
| [#3919](https://github.com/osaurus-ai/osaurus/pull/3919), first follow-up | 7e7f7a6b0 | green |
| [#3923](https://github.com/osaurus-ai/osaurus/pull/3923), auto-approve switch | 67cb54890 | green |

This follow-up's own CI state is in its PR description.

**A correction to the last report:** the smoothness test that fails on #3906 also failed on `agent-mode/stage-1`. I had left that out. It is in #3922.

## Tests

| Run, on f9912b8f5 | Result |
| --- | --- |
| Full suite, one test at a time, fresh test folder | 17,475 tests in 2,034 suites: **3 failures**. XCTest: 598 run, 15 skipped, 0 failures |
| Evals package | 498 tests, 0 failures |
| Write-outside-root isolation test | pass |
| Localization check | OK |

**The three failures:**

- **`FolderEventSourceTests.aFileDroppedIntoAFolderBehindASymlinkFiresTheEvent` and `LocalModelsFolderWatcherTests.removingABundleOnDiskReportsAChange`** wait for macOS to report a file change. Run alone 4 more times, the first failed 3 times and the second all 4. This Mac isn't delivering those reports at the moment: a small test program outside the project got none in 60 seconds, 4 times out of 4, and the system service behind them was at 99% CPU. A restart should clear it.
- **`ModelManagerTests.discoverLocalModels_timeoutDoesNotCacheEmptyResult`** passed 3 of 3 times alone.
- **None of the three tests code this work changes.** The full suite was not run again. CI runs the same tests on a clean machine.

**Other notes:**

- **The router byte tests and the byte-extension tests** are in the full suite, and all pass. So do the 11 new tests of the background pass.
- **Only documents changed after f9912b8f5.**
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.
- **The disk nearly filled up** during the soak and the suite, from other work on this Mac. I deleted only build output of my own in this checkout. No run was interrupted.

**This Mac builds again.** Xcode 27.3 had no Metal toolchain, and I had left installing it to the owner. This note needed new builds, so I installed Apple's component (839 MB) with `xcodebuild -downloadComponent MetalToolchain`.

## Provisional

The 0.40 mark, the 70% preparation mark, the 1,000-token background call, the soak's pauses, the recall target, and every other fold budget. None is fitted.

## Not done, and why

- **Local rows** are deferred by the owner and read PARTIAL.
- **Hostile input:** 11 of 23 cases skipped, by the owner's choice.
- **The live router suites were not run again.** The byte-level router tests are in the full suite.

## Questions for the owner

1. **How should the late recall drop be fixed?** I suggest larger background calls first, back to 3,000 tokens, with one new soak. The risk is that more calls are stopped before they finish. The alternative is to join small folds of one topic when a pass is applied.
2. **Should the reminder come back?** By the rule it goes. But on Set 3 the version with it was within 3 points and the version without it was not. Deciding on this result would bend a rule set in advance, so a new set would be the clean way.
3. **Is 4.6 times the fold reading acceptable** for having no wait? Larger calls would lower it too.
