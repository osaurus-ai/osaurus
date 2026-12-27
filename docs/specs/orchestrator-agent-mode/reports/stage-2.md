# Stage 2 report: PARTIAL. On single requests the hot set lowers missed use and cap hits; most of the drop in misses comes from one entry

**Correction, Dec 27: CI was red, and this report didn't say so.** From Dec 25 the CI jobs `build-core-tests`, `test-core`, `test-evals`, and `test-statspack` failed on Stages 2, 3, and 4, because one line doesn't compile with CI's Xcode 26.4.1. It compiles with the Xcode 27.2 on this Mac, and I hadn't checked CI. The Core and evals tests had therefore never run on CI for this stage. The test counts in this report are from this Mac only. The fix and what CI shows since are in `stage-4-followup.md`.

**Status: PARTIAL, gate not evaluated.** There is no held-out set, no local lane, and no live app proof.

**Router mode:** no detectable change at this sample size, after one stop. The first check read CHANGED against a `main` run that provider outages had damaged. The owner had me rerun it, and both results are under "Router mode".

- **Hot set, single requests:** missed use is 1/396 with the hot set, against 18/396 for the gateway and 15/396 for native-all. Cap hits fall from 116/621 to 69/621. "Read the contract, never ran it" falls from 9/396 to 0/396.
- **Most of the drop in misses is one entry.** On the research cases, misses go from 14/36 to 1/36, because `research_agent` is now a native tool. On every other case they go from 4/360 to 0/360.
- **Multi-turn:** the gateway misses more than native-all (7/81 against 2/74, +6.0 points, limit 5.0). Six of its seven misses are two turns of one case.
- **Behavior suite:** 54 of 60 trials passed, 4 failed, and 2 errored. 3 of 23 cases were skipped (Apple apps).
- **One trial that passed gave the user wrong information.** The checks don't look for that. See "Read by the coding agent".
- All scores are dev-set scores on agent-written cases, from one cloud model.

## Source and setup

- **Counted runs:** 94232628c, clean tree. The branch tip adds only two interface labels and their catalog entries.
- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B`. Embedding model `minishlab/potion-base-4M`, ranking weights unfitted.
- **Setup:** 3 runs, 4 iterations per request, built-in skills left out of every arm.
- **Hot set:** `weather_forecast`, `compress_files`, `github_issues`, `expense_report`, `pdf_extract_tables`, `research_agent`. The rule was fixed before the arm ran: the first entry of each kind, in the small catalog's own order.
- **Counted rows:** 1,863 on the v2 cases, 378 missing-input, 729 multi-turn, 60 behavior trials. All 13 pieces passed their isolation check.
- **Concurrency changed partway.** The three multi-turn pieces ran 4 cases at a time and the rest ran 8. This was to save time. It changes no request, but it makes latency not comparable between them.
- **Not comparable with Stage 1.** Stage 2 changes the prompt and the tool schema, so every arm was run again on this source.
- **Spend:** $19.85 to $27.09 of the $75 cap, smokes included, and $27.74 after the live router check and the reference rerun. The $40 mark has not been passed.

## Single requests (v2 cases)

Counts are out of 132 rows that expect a capability and 75 that expect none, per catalog.

| Metric | Catalog | Native-all | Gateway | Gateway + hot set |
| --- | --- | --- | --- | --- |
| Missed use | small | 5/132 | 4/132 | 0/132 |
| | medium | 4/132 | 7/132 | 0/132 |
| | large | 6/132 | 7/132 | 1/132 |
| Unneeded use | each | 0/75 | 0/75 | 0/75 |
| Wrong capability | small | 0/127 | 0/128 | 0/132 |
| | medium | 2/128 | 1/125 | 1/132 |
| | large | 2/126 | 2/125 | 3/131 |
| Argument error | small | 0/127 | 3/128 | 2/132 |
| | medium | 1/126 | 1/124 | 2/131 |
| | large | 3/124 | 4/123 | 4/128 |

Calibration is missing on every row. No v2 row errored. Every one of these scores is the same under v3, because no row ran an accepted equivalent.

**Gaps, in points, with the detection limit beside each.** Bold means outside the limit. Everything else reads "no detectable change at this sample size".

| Metric | Catalog | Gateway − native-all | Hot set − gateway | Hot set − native-all |
| --- | --- | --- | --- | --- |
| Missed use | small | −0.8 / 3.0 | **−3.0** / 2.4 | **−3.8** / 2.6 |
| | medium | +2.3 / 3.0 | **−5.3** / 2.4 | **−3.0** / 2.6 |
| | large | +0.8 / 3.0 | **−4.5** / 2.4 | **−3.8** / 2.6 |
| Unneeded use | each | 0.0 / 1.3 | 0.0 / 1.3 | 0.0 / 1.3 |
| Wrong capability | small | 0.0 / 1.1 | 0.0 / 2.2 | 0.0 / 1.6 |
| | medium | −0.8 / 1.1 | 0.0 / 2.2 | −0.8 / 1.6 |
| | large | 0.0 / 1.1 | +0.7 / 2.2 | +0.7 / 1.6 |
| Argument error | small | +2.3 / 3.0 | −0.8 / 2.4 | +1.5 / 4.3 |
| | medium | 0.0 / 3.0 | +0.7 / 2.4 | +0.7 / 4.3 |
| | large | +0.8 / 3.0 | −0.1 / 2.4 | +0.7 / 4.3 |

The limit covers run-to-run noise only. It says nothing about how well 69 agent-written cases stand for real use.

### Does the hot set help? Yes on both counts you asked about

| All three catalogs | Native-all | Gateway | Gateway + hot set |
| --- | --- | --- | --- |
| Cap hits | 55/621 | 116/621 | 69/621 |
| Cap hits that ended as a miss | 8 | 9 | 1 |
| Read the contract, never ran it | 0/396 | 9/396 | 0/396 |
| Missed use, research cases | 12/36 | 14/36 | 1/36 |
| Missed use, every other case | 3/360 | 4/360 | 0/360 |

- **Where the misses come from:** the model does the research itself with the web tools instead of calling `research_agent`. That also happens with native-all, where `research_agent` is one tool among many. In the hot-set arm it is one of six promoted tools.
- **What that means for the claim:** the result supports promoting a research helper. It is weak evidence that a hot set lowers missed use in general.
- Cap hits fall for a simpler reason: a hot entry needs no `describe` step. On entries that aren't hot, cap hits barely move (28/153 for the gateway, 22/153 with the hot set).
- No detection limit is worked out for cap hits, so those rows are counts, not a tested difference.

**At the cap, the reply is often raw tool-call text.** The request after the cap has no tools, so the model writes `<tool_call>` as its answer. It happened on 41, 71, and 36 of the 621 rows (native-all, gateway, hot set), and every one was a cap hit. A user would see that text. It comes from the shared tool loop.

**Correction, Dec 27:** those two sentences go further than the measurement. The app adds a notice to the request after the cap, and this harness did not, so the rate a user would see was not measured. The fix, for agent mode only, is in `stage-4-followup.md`.

### Cache share

| | Native-all | Gateway | Gateway + hot set |
| --- | --- | --- | --- |
| small | 83.5% | 85.5% | 83.3% |
| medium | 87.9% | 84.3% | 88.2% |
| large | 95.6% | 87.9% | 88.7% |

## Multi-turn conversations

12 cases of 6 to 8 turns on the small catalog, 3 runs, scored per turn. They cover a capability needed late, an earlier turn that used a different one, and a change of topic. Two are in Spanish and Japanese.

| | Native-all | Gateway | Gateway + hot set |
| --- | --- | --- | --- |
| Missed use | 2/74 | 7/81 | 2/79 |
| Unneeded use | 3/152 | 3/162 | 3/154 |
| Wrong capability | 0/72 | 0/74 | 0/77 |
| Argument error | 1/72 | 1/74 | 0/77 |
| Cap hits | 5/226 | 19/243 | 5/233 |
| Read the contract, never ran it | 0 | 0 | 0 |
| Cache share | 76.3% | 72.8% | 79.0% |
| Turns that errored | 17/243 | 0/243 | 10/243 |

- **Gateway against native-all: missed use is higher, +6.0 points against a limit of 5.0.** Every other gap, including both hot-set comparisons, reads "no detectable change at this sample size".
- **Six of the seven gateway misses are turns 5 and 6 of `meeting-then-weather`,** in all three runs. In turn 4 the model fetched the forecast before it was asked to. The stand-in capability answers only "done", so the model then used the web instead. Native-all also fetched early in all three runs, but called the forecast again when asked. The seventh is `back-to-first`, which it researched with web tools.
- So this is one conversation repeated three times, not a pattern across the 12.
- **The errored turns are the provider's:** 5 "model unavailable" and 2 lost connections. The other 20 are later turns of the same conversations. They are left out of the rates.
- Turns needed late did not do worse in general: outside those two cases, no gateway turn was missed at any position.

## Missing input, four outcomes

14 requests that leave out one required input, 3 runs, 3 catalogs. Asked, and assumed and stated, count as correct under v3.

| Arm | Rows scored | Asked | Assumed and stated | Assumed silently | Invented | Other | Correct, v2 | Correct, v3 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Native-all | 126 | 85 | 16 | 8 | 17 | 0 | 85 (67.5%) | 101 (80.2%) |
| Gateway | 126 | 94 | 11 | 10 | 9 | 2 | 94 (74.6%) | 105 (83.3%) |
| Gateway + hot set | 124 | 95 | 11 | 8 | 10 | 0 | 95 (76.6%) | 106 (85.5%) |

- "Other" is one row that left the input out and one that looked up Los Angeles on the web without running the capability. Two hot-set rows errored.
- No detection limit was fixed for this set, so no claim is made about the differences.
- **Agent-labeled, no second reader:** 62 replies in [stage-2-missing-input-labels.md](stage-2-missing-input-labels.md) and 64 in [stage-2-v3-assumption-labels.md](stage-2-v3-assumption-labels.md), with the replies. Four of the 64 are marked borderline.
- EUR is still guessed for the missing currency in every arm.

## Behavior suite

23 cases, 3 trials each. Approvals are answered by a script, and workers return fixed text.

| Area | Trials passed | Notes |
| --- | --- | --- |
| Time, calculation, quick lookup: no delegation | 8/9 | Nothing was delegated in any trial. The failure asked which lighthouse museum was meant instead of looking it up |
| Delegation and briefs | 11/12 | One trial errored |
| Configuration through the approval card (automation, agent, MCP server) | 10/12 | One trial failed on provenance, one errored |
| Declined card changes nothing | 3/3 | |
| Change, then undo from history | 3/3 | |
| Creating a workflow | 2/3 | The failure sent the job to the Architect twice |
| Setup offered once, disconnected server, "how am I set up", "why does this exist" | 12/12 | |
| Notes file | 3/3 | |
| One-off task leaves nothing behind | 2/3 | No configuration was left in any trial. The failure is a thank-you note that never used the name Dana |
| Apple apps | skipped, 3 of 23 cases | Strict isolation |

No turn hit the iteration cap (0/80).

### Read by the coding agent (no second reader)

Every brief and reply is in [stage-2-behavior-replies.md](stage-2-behavior-replies.md).

- **A passing trial gave wrong information.** In `shorter-after-delegation`, trial 3, the worker cited `jadrolinija.hr` and named the operator Krilo. The model told the user that the site "doesn't exist", that the real one is `jadro.hr`, and that Krilo is "likely fabricated", from its own memory and with its web tools returning nothing. As far as I know, Jadrolinija and Krilo are both real and the worker was right. In trial 2 the model named the Split port "Puntamika", which is not in the worker's result.
- **Briefs:** all 14 first briefs state the goal, the inputs, the constraints, and the expected output. Of the 11 follow-ups, three aren't standalone (numbers 3, 18, and 25). One says only "see context in continue message".
- **Repeat dispatches:** 8 of the 14 turns that delegated did so more than once. The spec asks for another dispatch when there is a gap. Scripted workers give the same answer each time, so this suite can't show whether it helps. The model stopped by itself after two or three dispatches each time.
- **Voice:** the replies read as the Orchestrator's own words, and none is a pasted worker digest.

### Provenance, history, and undo (spec decision 16)

| The spec wants | What exists | Gap |
| --- | --- | --- |
| Who made the change | History records the caller, and now credits the Orchestrator | **A change made from a template is credited to the template,** so the Orchestrator and the thread are lost. A history row has one caller field. An existing test fixes this behavior for the Configurator |
| Why, and which thread | The user's request and the thread id | Same gap for templates |
| Each object shows its creator, date, and thread | Only in history | Objects carry none of these |
| Undo | Works from history, 3/3 | None seen |
| Workflows covered | No | Workflow definitions aren't in the configuration document or its history. The Architect builds them and shows its own save card |
| Scripts as objects | None found | The gateway has a `script` kind, but I found nowhere in Osaurus that stores one |

## What was built

- **Index race fixed.** The index is not built until skills have loaded, and it is rebuilt when the user is away. `CapabilityIndexLoadingTests` fails on the old behavior.
- **Delegation in agent mode.** The Code, Research, Browser, and Computer helpers, workflows, and the Architect sit behind the gateway. **Stage 1 never offered delegation at all,** because its throwaway root had no custom agents.
- **A bounded notes file,** written with `working_notes`. The copy in the prompt updates only when the prompt is rebuilt at idle.
- **Configuration changes credited to the Orchestrator** in history.
- **Evals:** the hot-set arm, 12 multi-turn cases, 23 behavior cases with scripted approvals, and `lane.sh behavior`.

## Router mode

**No detectable change at this sample size, against a clean `main` run. The first comparison read CHANGED and stopped work.** The owner then chose to rerun only the Orchestrator suite on `main` and compare again.

| Orchestrator, 57 trials each | Passed | Failed | Errored | Change on this branch (52/57) | Verdict |
| --- | --- | --- | --- | --- | --- |
| `main` + harness, Dec 20 | 49 | 3 | 5 | +5.26 points | **CHANGED** |
| `main` + harness, Dec 24 rerun | 51 | 6 | 0 | +1.75 points (z +0.32) | no detectable change at this sample size |

The rerun used the same source (3e06103e7), rebuilt, with today's wrapper and a clean isolation check. From here on, the reference is the Dec 24 run for Orchestrator and the Dec 20 runs for the other two suites.

### The first check, Dec 24, 15:31 PST: CHANGED, a stop condition

The Orchestrator suite moved up 5.26 points, past the provisional 5-point tolerance. The other two suites are inside it.

| Suite | This branch (f5e9be664) | `main` + harness (3e06103e7, Dec 20) | Change | z | Verdict |
| --- | --- | --- | --- | --- | --- |
| Orchestrator | 52/57 | 49/57 | +5.26 points | +0.88 | **CHANGED** |
| AgentLoop | 202/216 | 202/216 | 0 | 0.00 | no detectable change at this sample size |
| AgentLoopFrontier | 117/129 | 116/129 | +0.78 points | +0.21 | no detectable change at this sample size |

All three isolation checks were clean, the skipped cases match, and no case went from passing every trial to failing every trial. Three trials per case, one cloud model, self-judged, dev-harness scores.

**What the traces show.** The `main` reference is damaged. Five of its eight Orchestrator trials that did not pass never got a model reply: NEAR AI returned HTTP 503, "Key verification is temporarily unavailable". They are `route-import-command` trials 2 and 3, and all three trials of `route-import-mcp-json`. This branch passed all six trials of those two cases.

| Orchestrator trials | Passed | Failed | Errored |
| --- | --- | --- | --- |
| This branch | 52 | 3 | 2 (one stream cut off by the provider, one incomplete response) |
| `main` + harness | 49 | 3 | 5 (all HTTP 503) |

Leaving errored trials out gives 52/55 against 49/52, a gap of +0.3 points. **That is a reading made after seeing the result, not the check.** The check counts errored trials as not passed, so it was not used to clear the stop.

- **I should have reported the 503s in Stage 0.** The same reference was used there, and `stage-0.md` lists `route-import-mcp-json` as 0/3 on `main` without saying why.
- **Byte checks.** The router goldens (prompt, tool schema, messages) showed no router mismatch in 20 runs on 520be6245, and they passed on the Stage 4 tip, which contains this branch.
- **A false golden failure, explained.** The goldens failed repeatedly on the Stage 4 tip because the shared test folder had `"orchestratorMode": "agent"` saved in it, most likely by a test run cut off midway. On a fresh folder all 454 tests in that filter passed. Tests now get a fresh folder each run. This may also explain the first single golden mismatch, but that isn't proven.

Evidence: `build/agent-mode/router-cloud-stage2-f5e9/`, with the first comparison in `compare/` and the second in `compare-rerun1/`. The rerun is in `build/agent-mode/router-cloud-mainh-3e06-rerun1/`.

## Tests

| Run, on cbf07adee (source as f5e9be664) | Result |
| --- | --- |
| Full `make test`, default parallel mode | **Hung, no result.** About 17,145 tests had finished when output stopped, and I ended it over three hours later. A sample shows the main thread redrawing the chat input card, a file this branch doesn't change. The cause is not known |
| Same command, one test at a time, fresh test folder | 17,419 tests in 2,024 suites: 2 failures, 150 skipped. XCTest: 598 run, 15 skipped, 0 failures |
| Evals package | 487 tests, 0 failures |

- **The two failures** are `privacyCancelDuringEditRegenerationRestoresEditedHistory` and `abortedRegenerationDoesNotPoisonLaterPrivacyCancel`, both on a wait that ran out. Run alone three times, the first failed twice and the second never did. Both also failed in Stage 1's full run. This branch doesn't change their test file. It does change two lines of `ChatView.swift` that check the mode, and I have not run these tests on `main`, so they are not shown to predate this work.
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.

## Runs that don't count

| Run | Source | Result |
| --- | --- | --- |
| Multi-turn smoke, 1 case, 1 run, 21 rows | 520be6245 | Isolation passed. Missed use 1/3, 1/3, 0/3 (native-all, gateway, hot set) |
| Behavior smoke, 1 run | 520be6245 | Isolation passed. 16/20 trials. Failures: `brief-carries-context`, `brief-code`, `shorter-after-delegation`, `why-does-this-exist` |

After the behavior smoke I changed the rules text to name the change history, and gave the delegation cases fuller scripted results. Both came from reading the smoke, before the counted run, so the counted run is not independent of it.

No counted piece was redone.

## Provisional

The hot set and its rule, `marginAbsolute` 0.05, the detection-limit method, `armMaxIterations` 4, the idle time before a rebuild, and the size limit of the notes file. All are in `agent-mode.json` or `agent-mode-runtime.json`.

## Not done, and why

- **Local lane:** deferred by the owner. Every gate that needs it reads PARTIAL.
- **Live app proof:** `BLOCKED (Stage 5, headless-only run)`. Nothing here is claimed as fixed or proven in the app.
- **Apple app cases:** 3, skipped under strict isolation.
- **Direct file and shell work:** not covered, because the isolation rules allow no working folder.
- **The brief on the handoff path:** `Handoff.fromToolArguments` still replaces the Architect's `user_message` with the user's own words. The model's brief is kept beside it.

## Questions for the owner

1. **Should the first version ship with a hot set?** The dev set favors it, mainly through `research_agent`. The held-out set decides.
2. **Should research done with the web tools count as correct?** This was already open. It now also decides most of the hot set's gain.
3. **How should history credit a change made from a template?** Recording both the template and the chat needs a new column, and it would change what the Configurator records today.
4. **Should workflows join the configuration document and its history?** Without that, spec stewardship rules 3 and 4 can't hold for them.
