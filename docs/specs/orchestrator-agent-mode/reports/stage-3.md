# Stage 3 report: PARTIAL. Nothing folded is lost, but the model fails to recall it 7% of the time

**Correction, Dec 27: CI was red, and this report didn't say so.** From Dec 25 the CI jobs `build-core-tests`, `test-core`, `test-evals`, and `test-statspack` failed on Stages 2, 3, and 4, because one line doesn't compile with CI's Xcode 26.4.1. It compiles with the Xcode 27.2 on this Mac, and I hadn't checked CI. The Core and evals tests had therefore never run on CI for this stage. The test counts in this report are from this Mac only. The fix and what CI shows since are in `stage-4-followup.md`.

**Status: PARTIAL, gate not evaluated.** The spec gives no recall target, there is no held-out set and no local lane, and folds are not in the app yet.

**Added after Stage 4:** the fold code measured here did not work at realistic history sizes. A pass asked for everything in one call and never finished. The small windows below hid that. Stage 4 fixed it (4312b8f52), and `stage-4.md` has the results.

**Router mode: no detectable change at this sample size, after a rerun.** The first check read CHANGED on Dec 25 and stopped work: Orchestrator passed 57/57 here against 51/57 on `main`. The owner had both sides rerun back to back, and that pair is 50/57 against 51/57. The byte checks show no change. See "Router mode".

- **Recall after folding:** 403/432 (93.3%) with folds against 432/432 with the whole conversation in the prompt. The gap is −6.7 points, against a detection limit of 2.0.
- **Answers that sit only inside a fold:** 352/381 (92.4%). Everything the prompt still showed was answered, 51/51.
- **Silent loss:** none. All 639 folded facts are still in what `read_fold` returns. One of the 414 decisions and open items is missing from its fold's summary.
- **Byte check:** the deterministic test passes, with no model. In the live run 488 of 490 requests extended the one before. The other two are a counting error in the harness, explained below.
- **The counted run is not independent.** I changed the fold search after reading two smokes on these same cases. See "What changed after the smokes".
- All scores are dev-set scores on agent-written conversations, from one cloud model.

## Source and setup

- **Counted run:** 20e1ad903, clean tree, Dec 25. Isolation check clean. Later commits on the branch fix the harness count and add this report.
- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B`, which also writes the folds. Embedding model `minishlab/potion-base-4M`, unfitted.
- **Cases:** 6 conversations of many topics, 25 questions each, 3 runs, two arms, 900 rows. Two conversations mix English questions with German or Spanish history.
- **The windows are very small on purpose.** The folded arm gets 4,000 to 5,500 tokens, so passes are forced. Every conversation had at least 4 passes before its first question, and at least 15 in all. The unfolded arm has room for everything and never folded. Recall at a realistic budget is Stage 4's matrix.
- **Stand-ins:** the web tools, `search_memory`, `remember`, and `working_notes` return fixed text, so a fact can only come from the conversation.
- **Spend:** $30.01 of the $75 cap after the counted run, $30.53 after the first live router check, and $30.94 after the rerun. Neither $40 nor $60 has been passed.

## Recall

| Question about | Folded, by exact words | Folded, after reading | Unfolded, by exact words | Unfolded, after reading |
| --- | --- | --- | --- | --- |
| A decision | 100/144 | 138/144 (95.8%) | 106/144 | 144/144 |
| A detail | 141/144 | 141/144 (97.9%) | 144/144 | 144/144 |
| An open item | 121/144 | 124/144 (86.1%) | 140/144 | 144/144 |
| All | 362/432 | **403/432 (93.3%)** | 390/432 | **432/432** |

- **Why two scores:** the exact-word check wants every value of a fact, so "14 to 18 May" without "Lisbon" fails it. I read all 112 replies that failed it. The labels and replies are in [stage-3-recall-labels.md](stage-3-recall-labels.md). **Agent-labeled, no second reader.**
- **Replies that passed the exact-word check were not all read.** I read a random 45 of the 362 folded ones, and all 45 are right.
- **Per run:** 135, 135, and 133 of 144 folded, and 144 of 144 unfolded each time. The limit uses the method Stage 1 fixed. It covers run-to-run noise only, not how well six conversations stand for real use.
- **Questions with no answer in the conversation:** 18/18 in both arms said so. None was invented.

### The 29 misses

| What happened | Count |
| --- | --- |
| Said it could not find the answer | 12 |
| Gave a wrong or incomplete answer | 12 |
| Hit the iteration cap and replied with raw tool-call text | 2 |
| The connection dropped, so there was no reply | 3 |

- **The fact was in a fold every time.** In 21 of the 26 misses that got a reply, the model searched and did not get to it. In the other 5 it answered without searching.
- **One question makes up 8 of the 29:** what is still missing for the newsletter's first issue. The search finds the newsletter's other folds, and the model answers from those.
- **Conversations that mix languages do worse:** 126/144 (87.5%) for the German and Spanish mixes, against 277/288 (96.2%) for the other four. The folds are written in the conversation's language and the questions are in English. The embedding model is small and mainly English, which is the likely cause. I have not tested another one.
- **Raw tool-call text at the cap** is the same shared-loop problem as in Stage 2.

### Where the answer was

| Answer was | Right | Turns that called `read_fold` |
| --- | --- | --- |
| Still verbatim | 11/11 | 0 |
| In the fold's stub in the prompt | 40/40 | 11 |
| Only inside the fold | 352/381 (92.4%) | 277 |

The host attached a summary on 130 of those 381 turns.

## Silent loss

| Fact | Folded | In the stub at the end | In the summary, exact words | In the summary, after reading | In `read_fold`'s turns |
| --- | --- | --- | --- | --- | --- |
| Decisions | 270 | 2 | 173 | 269 | 270 |
| Open items | 144 | 7 | 104 | 144 | 144 |
| Details | 225 | 0 | 153 | not read | 225 |

- **Nothing is unrecoverable.** `read_fold` returns the original turns, and every fact is in them.
- **One decision is missing from its summary:** in `home-and-run`, run 2, the summary kept the chicken allergy and dropped the choice of Millbrook Vets.
- **The other 136 that the exact-word check flagged are there,** mostly in German or Spanish ("Flur" for "hallway"). I read each summary. Agent-labeled, no second reader.
- **Almost no fact is in the prompt by the end,** 9 of 639. That follows from the tiny windows: old stubs are shortened or dropped to make room, and the model has to search.

## The KV contract

**Deterministic check, no model:** `everyRequestBetweenFoldsExtendsTheOneBefore` runs real turns through the tool loop and compares the bytes of each request. It passes. Related tests cover unpacked content, notices, and folds reloaded from disk.

**Live run:**

| | Folded | Unfolded |
| --- | --- | --- |
| Requests that extended the one before | 488/490 | 438/438 |
| Cache share (reported, not gated) | 80.2% | 97.3% |
| Prompt tokens per request | 10,487 | 16,147 |

- **The two that didn't are not contract breaks.** Each follows a turn whose connection dropped. A fold pass had run just before that turn. The harness excuses the first request after a pass, but it used the excuse on the turn that sent nothing. The next prompt is over 700 tokens shorter than the last one, which only a pass can cause. 778457b17 fixes the count. The counted rows are unchanged.
- **This is checked on the request, not on tokens.** A chat template that strips earlier reasoning could still move tokens. That needs the local lane, which is deferred.

## Fold passes

| Passes | Idle | Pressure | Folds made | Tokens before and after, mean | Tokens evaluated again, mean | Seconds, mean |
| --- | --- | --- | --- | --- | --- | --- |
| 534 | 10 | 524 | 877 | 3,032 to 2,075 | 1,305 | 9.2 |

- **The acceptance check "most passes are idle" is not met here.** These cases force pressure passes. Stage 4's soak is the test for it.
- **50 passes got an unusable reply from the model,** nearly always one that placed none of the exchanges it was given. The pass is refused, nothing folds, and it is tried again later.
- **360 passes ended with nothing left to fold** and the history still over the low mark. That is also the tiny windows.

## What was built

- **Fold storage and passes:** `TopicFold` holds pointers to turns, and the transcript is never edited. A pass starts at 80% of the history budget and aims for 50%. Long tool results fold first, then settled topics, then the oldest turns. Recent turns, pending approvals, and running work never fold.
- **`read_fold`:** returns a fold's summary or its original turns, in bounded parts, or searches folds by a query.
- **Host unpacking:** attaches a fold's summary when a message points back at it, by embedding similarity alone. No rule looks at the wording.
- **One memory episode per fold,** from the same model call.
- **An append-only home conversation** for evals, with simulated idle time, `fold-run`, six conversations, and `fold_report.py`.
- **A bug fixed on the way:** a capability's contract that had folded away still counted as read. It is now read again before use.

### What changed after the smokes

One run each, uncounted, scored by exact words. All three had clean isolation checks and no errors.

| | Smoke 1 | Smoke 2 | Smoke 3 | Counted run |
| --- | --- | --- | --- | --- |
| Folded | 63/144 (43.8%) | 59/144 (41.0%) | 117/144 (81.3%) | 362/432 (83.8%) |
| Unfolded | 127/144 | 129/144 | not run | 390/432 (90.3%) |

- **After smoke 1:** I let `read_fold` search with only a query, and told the model to search. It made no difference, because the model always named a fold it could see.
- **After smoke 2:** a query now looks past the fold it names, and the history says how many topics it no longer shows. Smoke 3 showed the gain.
- **These changes came from the dev cases the counted run uses.** They are general and mention no case, but only new cases can show that the gain holds.

## Where this departs from the spec

1. `read_fold` doesn't require a fold id. The spec's sketch does.
2. The line "Older folded topics not shown: N" is new.
3. A pressure pass may shorten old stubs when nothing else is left to fold. Cache rule 10 leaves that to an idle rebuild.
4. At an idle rebuild, an older fold of a topic shrinks to its title line. The spec speaks of merging stubs.

## Router mode

### The back-to-back pair, Dec 25 to 26: inside the tolerance

The owner chose this rerun to clear the stop: "Rerun Orchestrator on main and on Stage 3, back to back. Continue if that pair is inside the tolerance, stop if not".

| Suite | This branch (0236400bd) | `main` + harness (3e06103e7) | Change | z | Verdict |
| --- | --- | --- | --- | --- | --- |
| Orchestrator | 50/57 | 51/57 | −1.75 points | −0.29 | no detectable change at this sample size |

- **Setup:** `main` ran from 21:21 to 23:40 and the branch from 23:40 to 01:37, with the same wrapper, model, and suite files. Both isolation checks are clean and no trial errored. 0236400bd differs from 778457b17, the source of the first check, only in docs.
- **What it says about the 57/57:** the rise did not repeat. Every Orchestrator result is listed here, and none replaces another:

| Run | Source | Passed | Counted |
| --- | --- | --- | --- |
| Dec 24 | `main` + harness | 51/57 | yes |
| Dec 25, first check | this branch | 57/57 | yes |
| Dec 25, 19:03 | `main` + harness | 50/57 | no: the host process running the job restarted before the closing isolation check |
| Dec 25, 21:21 | `main` + harness | 51/57 | yes |
| Dec 25, 23:40 | this branch | 50/57 | yes |

- **The rule from here on** (owner, Dec 25): stop if the byte-level tests fail or a live suite drops by more than the tolerance; report a rise without stopping. `router_unchanged.py` now does this.

### The first check, Dec 25: CHANGED under the rule at the time, and work stopped

| Suite | This branch (778457b17) | `main` + harness (3e06103e7) | Change | z | Verdict |
| --- | --- | --- | --- | --- | --- |
| Orchestrator | 57/57 | 51/57 (Dec 24 rerun) | +10.53 points | +2.52 | **CHANGED** |
| AgentLoop | 202/216 | 202/216 (Dec 20) | 0 | 0.00 | no detectable change at this sample size |
| AgentLoopFrontier | 117/129 | 116/129 (Dec 20) | +0.78 points | +0.21 | no detectable change at this sample size |

All three isolation checks were clean, and the skipped cases match. Three trials per case, one cloud model, self-judged, dev-harness scores. This time `main` had no provider errors to explain the gap: its six misses are real failures.

**Evidence that router mode's input did not change:**

- **The router goldens pass on this source.** The composed prompt, the tool schema, and the messages are byte-identical to `main`.
- **Prompt sizes match** on the cases that take one request, within one estimated token. The estimate is bytes divided by 4, and the clock line is a few characters shorter on a Friday at 2 AM.
- **The diff:** in the shared code that router mode reaches, every Stage 3 change applies only when a home conversation is bound, and router mode never binds one.

**Evidence that it is not plain luck:** if each case kept its pass rate from the four earlier runs, a perfect 57/57 would come up about 1 time in 300. That was worked out after seeing the result. A change on the provider's side between Dec 24 and Dec 25 would also explain it, and I can't see that from here. **The cause is not known.**

**The check itself is noisy.** With pass rates like these and nothing changed, two Orchestrator runs of 57 trials differ by more than 5 points about 28% of the time (simulated from five runs). It has now fired in two stages running, both times because the branch scored higher.

## Tests

| Run, on 605a95319 | Result |
| --- | --- |
| Full suite, one test at a time, fresh test folder | 17,446 tests in 2,028 suites: 3 failures, 150 skipped. XCTest: 598 run, 15 skipped, 0 failures |
| Evals package | 489 tests, 0 failures |
| Focused: folds and the router goldens (on 778457b17) | 452 tests, 0 failures |
| Localization check | OK |

- **The three failures also happen on `main`.** They are `privacyCancelOnExistingSessionKeepsPersistedHistory`, `privacyCancelDuringRegenerationRestoresHistoricalTurns`, and `abortedRegenerationDoesNotPoisonLaterPrivacyCancel`, each on a 2-second wait that ran out. I ran their suite (28 tests) alone, 3 times here and 4 times on plain `main` (e22745cc9). It failed 5, 2, and 0 tests here and 4, 5, 4, and 4 on `main`, and all three names failed on `main` at least twice.
- **This answers an open point from Stages 1 and 2:** their two failures, `privacyCancelDuringEditRegenerationRestoresEditedHistory` and `abortedRegenerationDoesNotPoisonLaterPrivacyCancel`, failed in all four `main` runs too.
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.

## Provisional

Every fold budget in `agent-mode-runtime.json`, including the 80% and 50% marks, the 32,000-token history ceiling, the live tail, `searchMaxFolds` 3, and the 0.55 similarity for host unpacking. None is fitted.

## Not done, and why

- **Local lane:** deferred by the owner. The token-level cache check and every local confirmation read PARTIAL.
- **Folds in the app:** not wired. `ChatView` still sends one-off notices and a tool-free wrap-up, which break the append-only rule. That is Stage 5. Until then, the app's compaction could drop a contract without the gateway noticing.
- **Live app proof:** `BLOCKED (Stage 5, headless-only run)`. Nothing here is claimed as fixed or proven in the app.
- **Prefilling the new prefix after an idle pass:** not built. It needs a local model.

## Questions for the owner

1. **What is the recall target?** The gate says "recall after folding meets its target", and no document gives one.
2. **What are the history budgets per window size?** This is spec open decision 3.
3. **May I try a multilingual embedding model for fold search?** It would mean a download, which the rules forbid today.
