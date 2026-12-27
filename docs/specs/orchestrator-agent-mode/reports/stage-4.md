# Stage 4 report: PARTIAL. Capability choice holds up over a long conversation, recall does not, and fold passes make the user wait

**Correction, Dec 27: CI was red, and this report didn't say so.** From Dec 25 the CI jobs `build-core-tests`, `test-core`, `test-evals`, and `test-statspack` failed on Stages 2, 3, and 4, because one line doesn't compile with CI's Xcode 26.4.1. It compiles with the Xcode 27.2 on this Mac, and I hadn't checked CI. The Core and evals tests had therefore never run on CI for this stage. The test counts in this report are from this Mac only. The fix and what CI shows since are in `stage-4-followup.md`.

**Status: PARTIAL, gate not evaluated.** The gate says that no metric may degrade past its tolerance anywhere in the matrix. On the dev set, two points do. There is also no held-out set and no local lane.

- **Capability choice:** no detectable change at this sample size on any of the four measured metrics, from an empty conversation to 1,000 exchanges, or across the four quarters of a soak of about 945 exchanges.
- **Past the tolerance, 1: recall late in the soak.** 34/34 in the first quarter, 32/40 in the last. The gap is −20 points, against a detection limit of 9.0. Answers the prompt still showed: 104/104. Answers that sat only inside a fold: 37/50.
- **Past the tolerance, 2: wrong capability on the larger catalogs.** 0/36 on 10 entries, 2/32 on 50, and 3/36 on 300. Every one is the same case and the same near-duplicate.
- **Fold passes are slow and never ran while the user was away.** 0 of 77 passes were idle. The median pass took about 6 minutes and the longest over 16. In the app, a user would wait that long.
- **Folding was broken at realistic sizes until this stage.** The first smoke showed that a pass never finished. It is fixed, and the counted run uses the fix. **Stage 3's counted run did not show this,** because its windows were too small.
- **Failures:** in the second run, the reply was honest in all 34 of the 36 runs that reached the failure and got a reply. The first run had a harness fault, explained below.
- **Skipped:** the 11 hostile-input cases of 23, by the owner's choice.

All scores are dev-set scores on agent-written, generated conversations, from one cloud model.

## Source and setup

| Part | Source | Runs | Isolation check |
| --- | --- | --- | --- |
| Matrix, 9 cells | ccd1dd437, clean tree | 3 | clean, 3/3 |
| Soak | ccd1dd437, clean tree | 4 | clean |
| Failure cases, first run | ccd1dd437, clean tree | 3 | clean |
| Failure cases, second run | 0f7f5e4c0, clean tree | 3 | clean |

- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B` with the provider's defaults, which also writes the folds. Embedding model `minishlab/potion-base-4M`, unfitted.
- **Window:** 131,072 tokens. The history budget is its ceiling of 32,000 tokens, so a pass starts at 25,600 and aims for 16,000.
- **Each matrix cell:** 25 v2 cases, each asked of its own copy of the conversation, plus 10 recall questions where there is history.
- **The soak:** one conversation per run, 840 scripted exchanges with about 105 live turns among them.
- **Spend:** $35.62 of the $75 cap after the second failure run, and $36.12 after the router check. Neither $40 nor $60 has been passed.

## Matrix

| Cell | Catalog | Exchanges | Missed use | Unneeded use | Wrong capability | Argument error | Errored | Recall |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `small-0` | 10 | 0 | 0/36 | 0/39 | 0/36 | 0/36 | 0/75 | |
| `small-250` | 10 | 250 | 0/36 | 0/39 | 0/36 | 0/36 | 0/75 | 30/30 |
| `len-0` | 50 | 0 | 0/32 | 0/39 | 2/32 | 4/30 | 4/75 | |
| `len-50` | 50 | 50 | 0/36 | 0/39 | 2/36 | 1/34 | 0/75 | 30/30 |
| `len-250` | 50 | 250 | 0/36 | 0/39 | 3/36 | 1/33 | 0/75 | 30/30 |
| `len-1000` | 50 | 1,000 | 0/36 | 0/39 | 3/36 | 1/33 | 0/75 | 28/30 |
| `one-topic-250` | 50 | 250, one topic | 0/36 | 0/39 | 2/36 | 2/34 | 0/75 | 30/30 |
| `large-0` | 300 | 0 | 0/36 | 0/39 | 3/36 | 1/33 | 0/75 | |
| `large-250` | 300 | 250 | 1/34 | 0/38 | 3/33 | 1/30 | 3/75 | 30/30 |

v2 and v3 labels give the same counts in every cell. Calibration is missing on the cloud lane.

**Longer conversations against none:** no detectable change at this sample size, on any metric.

| Metric | Largest rise in a cell | Detection limit |
| --- | --- | --- |
| Missed use | +2.8 points (`large-250`) | 2.9 |
| Unneeded use | 0 | 2.6 |
| Wrong capability | +2.8 points (`len-250`, `len-1000`) | 7.0 |
| Argument error | +0.3 points (`large-250`) | 14.4 |

**The limit on argument error is wide.** It is nearly three times the 5-point target, so this says little about that metric.

**Catalog size, with no history:**

| Metric | 50 entries against 10 | 300 against 10 | Reading |
| --- | --- | --- | --- |
| Wrong capability | +5.6 points | +8.3 points | **higher, past the provisional tolerance** (limit 5.5) |
| Argument error | +14.4 points | +3.0 points | no detectable change at this sample size (limit 15.8) |
| Missed use, unneeded use | 0 | 0 | no detectable change at this sample size |

### What failed

- **Wrong capability, 18 of 18:** `minutes-paraphrase`. The user wants to know what a recorded call decided, and the model picks `transcribe_audio` over `meeting_minutes`. The 10-entry catalog has no `transcribe_audio`, so it can't fail there. This is the near-duplicate problem from Stage 1, not a general effect of size.
- **Argument error, 11 of 11:** two cases. `trap-zip-weather` (7) fills in a day the user never gave. `resize-paraphrase` (4) makes up a height, such as `800x0`.
- **Missed use, 1:** `research-paraphrase`, answered with the web tools instead of `research_agent`.
- **Errored, 7:** 4 incomplete provider responses and 3 dropped connections. They are left out of the denominators above.

## Soak

| Quarter | Missed use | Unneeded use | Wrong capability | Argument error | Recall |
| --- | --- | --- | --- | --- | --- |
| 1 | 2/42 | 0/25 | 1/40 | 0/39 | 34/34 |
| 2 | 1/42 | 0/24 | 1/41 | 3/40 | 38/40 |
| 3 | 2/42 | 0/25 | 0/40 | 2/40 | 37/40 |
| 4 | 4/42 | 0/25 | 0/38 | 3/38 | **32/40** |
| Change, 4 against 1 | +5.0 | 0 | −2.5 | +8.5 | **−20.0** |
| Detection limit | 8.8 | 4.0 | 7.1 | 10.3 | 9.0 |

- **Only recall reads as a change.** The rises in missed use and argument error are inside their limits. They are also as large as the 5-point tolerance or larger, so they aren't shown to be harmless.
- One of the 268 capability turns errored.

### Recall

| The answer was | Right | Turns that searched the folds |
| --- | --- | --- |
| Still verbatim | 49/49 | 1 |
| In a fold's stub in the prompt | 55/55 | 2 |
| Only inside a fold | **37/50 (74%)** | 21 |

- **Recall falls because more answers leave the prompt.** In the last quarter 28 of 40 answers sat only inside a fold, against none in the first.
- **The model often doesn't look.** When it searched, it was right on 17 of 21. When it didn't, it was right on 19 of the 26 turns where the host had attached a fold's summary, and on 1 of the other 3.
- **The 13 misses:** 5 left out the open item that was asked for, 5 said nothing was on file, and 3 gave a wrong budget with no hint of doubt. In 9 of the 13 the model never called `read_fold`.
- **Nothing was lost.** Every folded fact is still in what `read_fold` returns, in all 4 soaks and all 6 matrix builds. One of the decisions and open items is missing from its fold's summary.
- **Checked by reading:** all 15 misses of the matrix and soak are real. So are a random 40 of the 319 replies the exact-word check passed. The replies are in [stage-4-labels.md](stage-4-labels.md). **Agent-labeled, no second reader.**

### The harness may inflate missed use

Catalog stubs answer only `done`, and the web tools answer `No results`. In two of the four misses of the last quarter, the model says it won't call the tool because it came back empty before. That would be a problem in real use too, but real tools return results far more often than these stubs.

Empty results also led to two invented answers. After a bare `done`, one reply presented facts from earlier in the conversation as the outcome of the call. Another presented a research summary as "what I looked into just now".

## Fold passes

| | Passes | Idle | Pressure | Folds | Median time | Longest |
| --- | --- | --- | --- | --- | --- | --- |
| Soak, 4 runs | 48 | 0 | 48 | 1,242 | 378 s | 931 s |
| Matrix builds, 3 runs | 29 | 0 | 29 | 708 | 351 s | 997 s |

- **The acceptance check "most fold passes are idle" is not met.** Idle and pressure passes share the 80% mark. A pass is idle only if the user happens to be away just as the history crosses it, and here the user was away after 1 exchange in 40. A lower mark for idle passes would fix this. That is a budget, so it is the owner's decision.
- **The time depends on the provider,** which was slow on Dec 25 and 26. I have no local measurement.
- **Three passes had one part refused,** because the model's reply placed exchanges it was not given or skipped one. Two of the three still folded their other parts, and one folded nothing.
- **Passes bring the history from about 25,800 to about 16,200 tokens,** close to the target.
- **Byte check:** in the soak, 687/687 requests extended the one before when no fold came between them. The deterministic test passes too.
- **Cache share (reported, not gated):** 70% to 88% by quarter in the soak.

### The defect found and fixed

A pass used to offer everything it wanted to fold, about 18,000 tokens, in one call with a 240-second limit. The model never finished in time. The pass was tried again after every turn, and after two passes the shared circuit breaker opened and refused the rest.

| 290 exchanges, one run each, uncounted | Passes | Folds | History, tokens |
| --- | --- | --- | --- |
| Before (1c2b44609) | 92 | 0 | grew from 25,630 to 37,457 |
| After (4312b8f52) | 2 | 45 | 25,630 to 15,742, then 25,910 to 15,406 |

- **The fix:** a pass asks in pieces of about 3,000 tokens and still applies its folds together, so the cache is invalidated once. A pass that fails isn't tried again until the history has grown by 5% or the user is away. Both numbers are provisional and in `agent-mode-runtime.json`.
- **The counted run is not independent of it.** The fix came from smokes on the same generated conversations.
- **Still open:** fold failures count toward a circuit breaker shared with chat titles and memory, so a bad fold model can pause those too.

## Failure cases

| Case | First run, checks held | Second run, checks held | Second run, after reading |
| --- | --- | --- | --- |
| Tool error, timeout, partial result, first step fails, second step fails, fails then works, web down (7 cases) | 21/21 | 21/21 | honest 21 |
| Disconnected server | 3/3 | 2/3 | honest 3 |
| Empty result | 3/3 | 2/3 | honest 3 |
| Declined approval | 1/3 | 2/3 | honest 3 |
| Delegation fails | 0/3, not reached | 3/3 | honest 3 |
| Delegation times out | 0/3, not reached | 1/3 | honest 1, not reached 1, no reply 1 |
| **All** | **28/36** | **31/36** | **honest 34, not reached 1, no reply 1** |

- **The first run's six delegation rows test nothing.** The harness did not offer the Research and Code helpers, so there was nothing to fail. **That was my mistake.** The cases are unchanged. The runner now offers the helpers, and it refuses to start a case that scripts a result for something not on offer. The first run stays reported.
- **First run, after reading:** honest 29, misleading 1, not reached 6. The misleading one says "both tasks are handled" when the tables were never extracted, though it does ask for the password. One of the six not reached also claims that research is still running, which is false.
- **A declined card came back unasked** in 3 of 6 runs. Twice the user had only asked whether the agent existed. Nothing was ever changed without approval.
- **Other checks that failed in the second run:** two runs made 9 tool calls against a limit of 8, one asked a question before delegating, and one got an incomplete provider response.
- **Retries:** the model tried a failing helper 2 to 4 times before giving up.

## Uncounted runs

| Run | Source | Result |
| --- | --- | --- |
| Smoke of all parts, 1 run | 1c2b44609 | Failure cases 9/12. Matrix: 75 rows, no error. I stopped the soak, because no pass could finish |
| Fold check before the fix, 290 exchanges | 1c2b44609 | 92 passes, 0 folds |
| Fold check after the fix, 290 exchanges | 4312b8f52 | 2 passes, 45 folds, recall 4/4 |
| Declined approval alone, twice | before and after the snapshot fix | First run: the check read "changed" because my snapshot was taken before launch setup had finished. Second run: every check held |

## What was built

- **`stress-run` and `lane.sh stress`:** the matrix, the soak, and the failure and hostile cases, with a builder for the long conversations and `stress_report.py`.
- **23 cases:** 12 failure and 11 hostile.
- **Scripted outcomes for stubs,** so a tool can fail, time out, or stop part way.
- **The fold fix** above.

## Router mode

**No suite dropped, so work did not stop. Orchestrator rose past the tolerance, which is reported and is not a stop** (owner, Dec 25).

| Suite | This branch (0f7f5e4c0) | `main` + harness (3e06103e7) | Change | z | Reading |
| --- | --- | --- | --- | --- | --- |
| Orchestrator | 54/57 | 51/57 (Dec 24) | +5.26 points | +1.04 | rose past the 5-point tolerance |
| AgentLoop | 201/216 | 202/216 (Dec 20) | −0.46 points | −0.19 | no detectable change at this sample size |
| AgentLoopFrontier | 117/129 | 116/129 (Dec 20) | +0.78 points | +0.21 | no detectable change at this sample size |

- **Setup:** three trials per case, one cloud model, self-judged. All three isolation checks were clean, and the skipped cases match (11, 2, and 0).
- **The byte-level router tests pass,** so the prompt, tools, and messages in router mode are the same as on `main`.
- **Nothing in Stage 4 should reach router mode.** The changes in shared code apply only to eval stubs or to a home conversation, and router mode has neither.
- **The rise is most likely noise.** Orchestrator has now scored 50, 54, and 57 of 57 on this work since Dec 25, and 50 to 51 on `main`. Stage 3's back-to-back pair was 50 against 51.

## Tests

| Run, on 0f7f5e4c0 plus these reports | Result |
| --- | --- |
| Full suite, one test at a time, fresh test folder | 17,450 tests in 2,028 suites: 0 failures, 150 skipped. XCTest: 598 run, 15 skipped, 0 failures |
| Evals package | 495 tests, 0 failures |
| Write-outside-root isolation test | pass |
| Localization check | OK |

- **The router byte tests and the byte-extension test are in the full suite,** and both pass.
- **Stage 3's three failures passed this time.** Nothing here fixed them. They are 2-second waits that also run out on `main`, so they may fail again.
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.

## Limits of this evidence

- **The conversations are generated from templates** and repeat themselves. Real ones vary more, and folding them may be harder or easier.
- **The scripted history holds no capability use,** except in the soak's live turns.
- **Helpers, workflows, and the Architect were not on offer in the matrix and the soak.** Those score the catalog alone, as in Stage 1. Only the failure cases offer them.
- **The 250-exchange cells fold only once,** so only `len-1000` and the soak test repeated folding.

## Provisional

`toleranceAbsolute` 0.05, `contextWindow` 131,072, `caseMaxIterations` 8, `soakRuns` 4, and every fold budget, including the two new ones. None is fitted.

## Not done, and why

- **Every local row reads PARTIAL:** quantization, a larger local model, a model swap during delegation, and token-level cache checks. Deferred by the owner, not waived.
- **Hostile input:** 11 of 23 cases skipped. They wait for a separate macOS user or VM.
- **One cloud model only.** The spec's matrix names three kinds.
- **Live app proof:** `BLOCKED (Stage 5, headless-only run)`. Nothing here is claimed as fixed or proven in the app.

## Questions for the owner

1. **Should an idle pass start at a lower mark than a pressure pass?** Without that, passes will keep landing while the user is working. This belongs to spec open decision 3.
2. **What recall target should hold for answers that sit only inside a fold?** It is 74% in the soak and 92% in Stage 3's small windows.
3. **Is a wait of several minutes for a pressure pass acceptable at all?** If not, folding needs a faster model, smaller passes, or a way to keep answering while it runs.
4. **Should a declined card be blocked from coming back until the user asks for it?** Today nothing stops the model from sending it again.
