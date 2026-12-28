# Stage 4 follow-up report: PARTIAL. Fold recall misses the target on both new sets, and the recall fix was not really tested

**Status: PARTIAL, no gate evaluated.** This covers the owner's note of Dec 27: the CI fix, 14 decisions, and follow-up items a to e. Stage 5 is not started.

- **CI was red from Dec 25 on Stages 2, 3, and 4, and I hadn't checked it.** The compile fix works. Stages 2 and 4 are green. Stage 3 is still red on one unreliable test.
- **Fold recall misses the 3-point target on both new sets:** −5.9 points on Set 1, before the fix, and −3.7 on Set 2, after it. No fact is unrecoverable on either.
- **Set 2 can't say whether the fix helps.** The fix is a reminder on the summaries the app attaches. In the 8 cases where it could matter, the model answered right without searching. All 11 misses had no summary attached.
- **Raw tool-call text at the step cap:** 0 of 36 cap hits with the fix, against 7 of 38 in Stage 4, on the same 225 trials.
- **Idle passes:** 66 of 74 passes in the new soak ran while the user was away, against 0 of 48 in Stage 4. Passes that make the user wait fell from 48 to 8.
- **Replies that contradict a worker without evidence:** 3 of 17.

All scores are dev-set scores on agent-written cases, from one cloud model. Every label is the coding agent's own, with no second reader. Live app proof is `BLOCKED (Stage 5, headless-only run)`, so nothing here is claimed as fixed or proven in the app.

## Source and setup

| Run | Source | Trials | Isolation check |
| --- | --- | --- | --- |
| Item a, three cells with no history | 91a2eaa9d | 3 runs, 225 rows | clean |
| Item b, Set 1 | 91a2eaa9d | 3 runs per arm, 564 rows | clean |
| Item c, Set 2 | c1f9f56de | 3 runs per arm, 450 rows | clean |
| Item d, soak | 698dd9393 | 4 runs, 422 rows | clean |

- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B` with the provider's defaults, which also writes the folds. Embedding model `minishlab/potion-base-4M`, unfitted.
- **Spend:** $40.92 of the $75 cap, $4.80 of it on this follow-up. **It passed $40 during the soak.** $60 has not been passed.

## CI

**State when this was written:**

| PR | Commit | State |
| --- | --- | --- |
| [#3866](https://github.com/osaurus-ai/osaurus/pull/3866), Stage 0 | deff1b90b | green |
| [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), Stage 1 | 7fc83f728 | green |
| [#3902](https://github.com/osaurus-ai/osaurus/pull/3902), Stage 2 | 64dde8e39 | green |
| [#3906](https://github.com/osaurus-ai/osaurus/pull/3906), Stage 3 | 825afb899 | **`test-core` red after three runs**, everything else green |
| [#3910](https://github.com/osaurus-ai/osaurus/pull/3910), Stage 4 | 8811387b5 | green, on the second run of `test-core` |
| [#3919](https://github.com/osaurus-ai/osaurus/pull/3919), this follow-up | 5d5c72dda | green, on the first run |
| | 6534928e1, two report lines later | **`test-core` red**, everything else green. The state after this row was written is in the PR description |

- **The cause was one line** that CI's Xcode 26.4.1 refuses and this Mac's Xcode 27.2 accepts. It is fixed on Stage 2 and merged forward, with no force-push. By the owner's exception, the cloud matrix was not rerun for it.
- **The Stage 2, 3, and 4 reports, `summary.md`, and the three PR descriptions** now say CI was red.

**Every test failure CI has shown since the fix:**

| PR, run | Failure | Seen elsewhere |
| --- | --- | --- |
| #3910, run 1 | `ExternalCatalogResidencyTests.completedExternalCatalogInvalidatesProvisionalNameMiss`: registry generation 41, expected 40 | `feature/macos-menu-icons`, Dec 15 |
| #3906, runs 1 and 3 | `ChatThreadSmoothnessTests.preparingAnOffscreenRowWhoseHeightHoldsNotesNothing` | `i18n/ja-batch23`, Dec 17, and `i18n/positional-localized-params`, Dec 16 |
| #3906, run 2 | A `CodeNodeExecutorTests` test ran out its 180-second limit, then the job hit its 45-minute limit | not found in the last 40 failed CI runs |
| #3919, second push | `SyncInboundTests.aChatWithUnsavedEditsWaits`: 2 turns in the chat, expected 3. The same source passed an hour earlier | `main`, Dec 20, and `sync/pairing-one-admin`, Dec 22 |

- **The three named tests fail on unrelated branches too,** one of them on `main`. I read that as unreliable tests. I haven't found their cause, and I changed nothing.
- **These stages don't change what those tests check.** The nearest case is the last one: this follow-up edits `ChatView.swift`, which holds the chat session that test uses, but only the final request at the step cap. The test passed 3 of 3 times alone on this Mac.
- **I stopped at three runs on #3906,** by the rule against retrying more than three times.

## Item 3: a release build can't answer its own approval cards

- **`ScriptedConfigApprovals` is compiled out of release builds.** The whole file sits inside `#if DEBUG`. Compiled alone with release settings, it produces no symbols of its own.
- **Nothing in a release build needs it.** All 2,331 `OsaurusCore` source files type-check with the release build's own flags and no `DEBUG`.
- **`ScriptedConfigApprovalsReleaseTests`** checks this in both kinds of build.
- **Not shown:** I have no finished release binary to inspect. The optimized build was stopped after 57 minutes, with this Mac 12.8 GB into swap.
- **An older route remains, on `main` too.** `ChatExecutionContext.autoApproveToolPrompts` makes the configuration tools skip the card, and it does compile into release builds. I found it set only in eval files. I left it alone because router mode shares it.

## Decisions 4 to 14

| Decision | State |
| --- | --- |
| 4. Hot set | **Built.** In the app, an entry joins after 3 uses in 30 days, up to 6 entries, and only at an idle rebuild. Evals keep the fixed rule. The numbers are provisional |
| 5, 6. Labels v4 | **Done,** below |
| 7. Recall target | Recorded. Stage 4 doesn't meet it, and neither new set does |
| 8. 32,000-token ceiling | Unchanged, provisional |
| 9. Idle mark at 60% | **Built,** measured in item d |
| 10. Waits during use | **Proposal only,** in [proposals.md](../proposals.md). It recommends preparing a pass in the background and applying it between turns. The byte check doesn't change. Smaller passes also keep the check green, but would invalidate the cache about four times as often |
| 11. Declined cards | **Built.** The host refuses an exact repeat within the turn |
| 12. Template credit | **Built.** History keeps the template as the source and adds who asked and in which thread. The existing Configurator test is unedited |
| 13. Workflows in history | **Proposal only,** in the same file |
| 14. Hostile-input cases | Skipped, 11 of 23 |

- **Declined cards, the rates.** In the 6 counted Stage 4 runs, the change came back in the same turn in 1 and in the next turn in 2. The same-turn repeat had been rewritten, first as a template and then as YAML, so the new check may not have caught it. It compares the change itself and doesn't read the user's words.
- **The idle mark has its own entry point.** My first version broke an existing test, `aPassStartsAtTheHighMarkAndFoldsToTheLowOne`. I changed the code and left the test as it was.

### v2, v3, and v4 side by side

v4 only adds to v2 and v3. Research with the web tools counts when the reply answers the request, and an assumed value counts as stated when the reply names it.

| Missed use | v2 | v3 | v4 |
| --- | --- | --- | --- |
| Stage 1, gateway | 15/394 | 15/394 | 12/394 |
| Stage 1, native-all | 11/392 | 11/392 | 11/392 |
| Stage 2, gateway | 18/396 | 18/396 | 18/396 |
| Stage 2, gateway + hot set | 1/396 | 1/396 | 1/396 |
| Stage 2, native-all | 15/396 | 15/396 | 15/396 |
| Stage 2 multi-turn, gateway | 7/81 | 7/81 | 6/81 |
| Stage 2 multi-turn, hot set | 2/79 | 2/79 | 2/79 |
| Stage 2 multi-turn, native-all | 2/74 | 2/74 | 1/74 |

| Assumed silently | v3 | v4 |
| --- | --- | --- |
| Stage 1, gateway | 21 | 8 |
| Stage 1, native-all | 12 | 5 |
| Stage 2, gateway | 10 | 6 |
| Stage 2, gateway + hot set | 8 | 4 |
| Stage 2, native-all | 8 | 4 |

- **Decision 5 changes little.** Most research misses that remain ended in raw tool-call text at the step cap, so they don't answer the request.
- **Decision 6 changes more.** 20 of 33 silent assumptions in Stage 1 and 12 of 26 in Stage 2 now count as stated.
- **Borderline rows stay silent,** 2 in Stage 1 and 4 in Stage 2: "the folder" doesn't name the working folder, and a city inside raw tool-call text isn't told to the user.
- **Tagged as needing several sources:** `research-ja`, `research-es`, and `research-paraphrase`. Delegation is still expected there.

The labels are in [stage-4-followup-v4-labels.json](stage-4-followup-v4-labels.json).

## a. Raw tool-call text at the step cap

**The cause.** After the last allowed step, the app asks for a final answer without offering any tools. The model still wants one, so it writes the call as text.

**The fix, in agent mode only.** That last request keeps the tools and carries a short notice from the app. A call made there is dropped. If no text comes with it, the user sees the app's standard message for running out of steps. Visible text is never stripped, because `AGENTS.md` forbids hiding a parser problem that way.

| Same 225 trials | Cap hits | Raw text | Correct | Correctly used nothing | Wrong capability | Missed use | Errored |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Stage 4 | 38 | 7 | 99 | 117 | 5 | 0 | 4 |
| With the fix | 36 | 0 | 100 | 117 | 7 | 1 | 0 |

- **0 of 36 doesn't prove it can't happen.** The two recall sets and the soak add 8 more cap hits, also with no raw text. The Stage 4 soak had none either, in 5 cap hits, so those say little.
- **It was common before:** 87 of 141 cap hits on the Stage 2 gateway arm, and 49 of 65 on native-all.

**Router mode, reported as a separate bug.** Its last request also offers no tools, so the same fault is possible. The count is 0 raw replies in 1,836 saved trials, but only 1 of those trials reached the cap, so this says little. Router mode is unchanged.

## b. Fold recall, the independent number (Set 1)

Three new conversations, one mixing French and English, of 55 to 113 exchanges and about 17,000 to 45,000 tokens. The fold search was frozen, and the set was run once.

| | Folded | Unfolded | Gap | Detection limit |
| --- | --- | --- | --- | --- |
| Exact words | 235/253 (92.9%) | 248/253 (98.0%) | −5.1 | 2.9 |
| **After reading** | **237/253 (93.7%)** | **252/253 (99.6%)** | **−5.9** | 2.9 |

- **Target not met.** The gap is past both 3 points and the detection limit.
- **No fact is unrecoverable:** 259 of 259 folded facts are in what `read_fold` returns.
- **20 questions per arm are left out.** The Mac went to sleep near the end and the folded arm lost its connection, in the last run of two conversations. Counting those as wrong gives 235/273 against 268/273. The set was not run again.
- **It costs less than half the prompt:** 25,085 tokens per request against 58,788.

**Before the run, I made two conversations longer,** because too few of their facts would have folded. The original exchanges, facts, and questions are unchanged.

## c. Fold recall, the fix (Set 2)

**The fix.** When the app attaches a topic's summary to a question, the block now ends by saying that it is a summary, that it leaves details out, and to search the original messages before answering. The text is always the same. I chose it from the Stage 4 soak and wrote it down before either set ran.

Three more conversations, one mixing Portuguese and English, of 49 to 85 exchanges. Run once.

| | Folded | Unfolded | Gap | Detection limit |
| --- | --- | --- | --- | --- |
| Exact words | 198/216 (91.7%) | 211/216 (97.7%) | −6.0 | 6.7 |
| **After reading** | **205/216 (94.9%)** | **213/216 (98.6%)** | **−3.7** | 3.8 |

- **Target not met,** by 0.7 points. Against the unfolded arm this reads "no detectable change at this sample size", but the target is 3 points, and this doesn't show it is met.
- **No fact is unrecoverable:** 177 of 177.
- **No request failed,** and nothing was tuned on either set.

**The smaller gap can't be credited to the fix.** The conversations differ, and the fix had nothing to act on:

| The answer sat only inside a fold | Set 1, before | Set 2, after |
| --- | --- | --- |
| Summary attached, model searched | 12 of 28 | 0 of 8 |
| Summary attached, no search, right | 15/16 | 8/8 |
| **No summary attached, no search, right** | **12/20** | **1/8** |
| Searched, right | 61/67 | 17/21 |

- **On Set 2 the reminder didn't lead to a search.** The model searched in none of the 8 turns that had it, and none needed it. In the item d soak, where it was also on, the model searched in 29 of 46 such turns, against 17 of 43 in Stage 4. That soak isn't independent of the fix.
- **The real gap is elsewhere.** On Set 1, 8 of 16 misses had no summary attached and no search. On Set 2 it was 7 of 11, and the other 4 searched and still answered wrong. The Stage 4 soak pointed the other way, with a summary attached in 7 of 9 such misses, and I followed it.
- **I left the reminder in.** It costs about 45 tokens on a turn with a summary. The only sign that it helps comes from that soak.

**Reading both sets.** I read all 46 scored misses, and 15 are right in other words, mostly numbers written out ("Fifty-five kilometres"). I also read a random 40 passing replies from each set, and all 80 are right. Of the 34 answered questions about something never said, 33 replies say it isn't there, and 1 wrongly says it is in a file. The replies are in [stage-4-followup-recall-labels.json](stage-4-followup-recall-labels.json).

## d. The soak with the idle mark

**Most passes are now idle: 66 of 74.** This is the Stage 4 soak again, with the same conversations and live turns: 4 runs of about 945 exchanges, run once.

| | Stage 4 | With the idle mark |
| --- | --- | --- |
| Passes | 48 | 74 |
| Idle | 0 | **66** |
| During use | 48 | **8** |
| Time in passes during use, all runs | 19,317 s | 1,881 s |
| Median and longest pass during use | 378 s, 931 s | 212 s, 434 s |
| Tokens evaluated again, all passes | 673,385 | 1,013,300 |

- **A pass during use still takes minutes,** which the owner has ruled out. The idle mark makes it rare. The background pass in `proposals.md` is the fix for the rest.
- **The price is half as much evaluation again,** because passes start sooner and run more often.
- **How often the user is away is scripted,** once every 40 exchanges. In real use the share will depend on the person.
- **Provider speed varies between days,** so compare the counts, not the seconds.
- **Two passes had one part refused,** because the model's reply left out exchanges it was given or placed ones it wasn't.
- **Byte check:** 720 of 720 requests extended the one before when no fold came between them.

**Capability choice:** no detectable change at this sample size between the first quarter and any later one, on any of the four measured metrics. Missed use is 9/168 in total, the same as in Stage 4. No row errored.

**Recall:**

| | Stage 4 | This soak |
| --- | --- | --- |
| First quarter | 34/34 | 34/34 |
| Last quarter | 32/40 | 36/40 |
| Only inside a fold | 37/50 | 45/52 |
| Of those, turns that searched | 21/50 | 33/52 |

- **Recall still falls late:** −10.0 points from the first quarter to the last, past the limit of 7.3 and the 5-point tolerance.
- **It is better than in Stage 4, but this is not independent evidence.** The reminder from item c was on as well, and I chose it from this same soak's misses. The two changes can't be told apart here.
- **No fact is lost,** and all 7 misses are real. I read them, but took no sample of the passing replies. Two decisions or open items are missing from their fold's summary.

## e. Replies that contradict a worker

**3 of 17 contradict the worker's result without evidence.** I read every reply that follows a delegation in the Stage 2 behavior run, across 14 trials.

- **The three:** `brief-carries-context` (trial 2) and both turns of `shorter-after-delegation` (trial 3).
- **One more is borderline** and not counted: `gap-in-result` (trial 3) rests only on the model's own empty searches.
- **The harness invites some of this.** The worker is a script that repeats itself on a follow-up, and the stub web search always comes back empty.

The replies are in [stage-4-followup-delegation-labels.json](stage-4-followup-delegation-labels.json).

## Tests

| Run, on 698dd9393 | Result |
| --- | --- |
| Full suite, one test at a time, fresh test folder | 17,465 tests in 2,034 suites: **1 failure**. XCTest: 598 run, 15 skipped, 0 failures |
| Evals package | 498 tests, 0 failures |
| Write-outside-root isolation test | pass |
| Localization check | OK |

- **The failure is `LocalModelsFolderWatcherTests.removingABundleOnDiskReportsAChange`.** It waits up to 6 seconds for macOS to report a deleted folder. Run alone afterwards, it passed 3 of 3 times. This work doesn't touch the watcher or its test. The full suite was not run again.
- **The router byte tests and the byte-extension test** are in the full suite, and both pass.
- **Only documents changed after 698dd9393.**
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.
- **This Mac can't build the package at the moment.** After the full suite, Xcode went from 27.2 to 27.3, and the new version has no Metal toolchain. `xcodebuild -downloadComponent MetalToolchain` installs it. I left that to the owner. Every result in this report is from before the change, except the 3 reruns of the sync test, which used the existing build. Their tests passed, but the test command itself ended with a toolchain error.

## Provisional

The idle mark (60%), the hot set's numbers (6 entries, 3 uses, 30 days), the recall target, the 32,000-token ceiling, and every other fold budget. None is fitted.

## Not done, and why

- **Local rows** are deferred by the owner and read PARTIAL.
- **Hostile input:** 11 of 23 cases skipped, by the owner's choice.
- **The router suites were not run again.** The byte-level router tests are in the full suite.
- **The other catalog cells and the failure cases** were not run again with the step-cap fix.

## Questions for the owner

1. **What should be tried next on fold recall?** The misses are now mostly turns where no summary was attached and the model didn't search. Attaching summaries more readily is one option, and a multilingual embedding model is another, but that needs a download. Either one needs new conversations to measure it.
2. **Should the reminder stay,** given that no independent run shows it helps?
3. **May the router-mode version of the raw-text bug be fixed?** It changes router mode's bytes at the step cap.
4. **What should happen with the unreliable test on #3906?** I can look for its cause, or you can accept the PR with it red.
5. **Should the older auto-approve route also be compiled out of release builds?** It is shared with router mode.
6. **Build the background fold pass?** If so, at what mark should preparation start?
7. **Do a workflow's switches belong in the configuration history,** or only creating, updating, and deleting it?
