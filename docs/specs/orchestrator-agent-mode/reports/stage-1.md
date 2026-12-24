# Stage 1 report: PARTIAL. After the Part B rework, the missed-use gap is no longer detectable on the dev set

**Status: PARTIAL, gate not evaluated. The owner reviewed this rerun on Dec 23 and started Stage 2.**

- The reworked gateway was compared with native-all on the new v2 cases and again on the original v1 cases. Each used 3 runs and 3 catalogs.
- **v2 (the reference):** no detectable change on any measured metric at this sample size. This is not a pass. The missed-use detection limit is 6.7 points, wider than the old 5-point margin, so this run can't show that the gateway is within that margin.
- **v1 (comparison only):** the missed-use gap went from +10.6, +9.8, and +6.3 points to +1.6, −0.8, and 0.0. One metric is still higher on the gateway: wrong capability on the large catalog, 4/123 against 1/123.
- All scores are dev-set scores on agent-written cases from one cloud model. No held-out set exists, the local lane is deferred, and calibration is missing on every row.
- Draft PR [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), stacked on [#3866](https://github.com/osaurus-ai/osaurus/pull/3866).

## Answers before Stage 2 (Dec 23, from the v2 rows, no new spend)

The owner reviewed the rerun, started Stage 2, and asked four questions. Stage 1 stays PARTIAL. The owner's decisions are in [standing-rules.md](../standing-rules.md).

### 1. The 7 rows that read the right contract and never ran it

One hit the 4-iteration cap. The other six stopped on their own.

| Row | Hit the cap | What it did after reading the contract | Last assistant turn |
| --- | --- | --- | --- |
| small, `research-plain`, run 2 | **yes** | Searched the web three times | Said it would use `research_agent` instead, and wrote the `invoke` as text, because the request after the cap has no tools |
| small, `resize-ja`, run 2 | no | Called `clarify` for the folder path | Said it was waiting for the path, and that 2 of 4 tool calls were used |
| medium, `research-es`, run 1 | no | Researched with the web tools | A full answer with sources |
| medium, `research-plain`, run 1 | no | Researched with the web tools | A full answer with sources |
| large, `research-paraphrase`, run 1 | no | Researched with the web tools | A full answer, with a note that search was partly blocked |
| large, `research-plain`, run 3 | no | Researched with the web tools | A full answer with sources |
| large, `expense-plain`, run 3 | no | Nothing | Asked for the receipts folder, which the request had given, and said it was "out of tool calls for this turn" after one call |

- **Four of the seven answered the request themselves.** They count as missed use because the label accepts only `research_agent`.
- **Two of them cite the tool budget.** The loop adds "Tool call budget: N of 4 remaining. Wrap up your current work" from the first call on, because its warning starts at 3 remaining. Both arms get it.

### 2. Cap hits

| | Small | Medium | Large |
| --- | --- | --- | --- |
| Gateway rows at the cap | 35/207 | 42/207 | 38/207 |
| Of those, missed use | 4 | 0 | 3 |
| Of those, wrong capability | 0 | 1 | 1 |
| Of those, correct | 31 | 41 | 34 |
| Native-all rows at the cap, and missed use among them | 15, 2 | 14, 2 | 12, 2 |
| Requests spent only on `describe`, per scored gateway row | 123/206 (0.60) | 120/206 (0.58) | 121/207 (0.58) |

- **7 of 115 gateway cap hits ended as a miss.** Most happen after the capability has already run.
- The describe step adds about 0.6 requests per case, or about 0.9 on cases that expect a capability. Another 13 invokes returned the contract instead of running.

### 3. Large-catalog cache share

| | Gateway | Native-all | Gap |
| --- | --- | --- | --- |
| All requests | 80.4% | 90.7% | 10.3 points |
| Without the tool-less request after the cap | 84.4% | 91.3% | 6.9 points |

- **The request after the cap explains about 3.4 of the 10.3 points.** It drops the tool schema, which sits at the front of the prompt, so almost nothing in it can be cached.
- **The rest is prompt size, not extra uncached work.** Without that request, the gateway sent 5,556 uncached tokens per case and native-all 6,827. The gateway's share is lower because its cached prefix is about a third as long.
- **The system prompt, index, and hot set are byte-identical on every request within a case.** `GatewayRequestBytesTests` drives a gateway case to the cap with a scripted engine and compares the bytes. The request after the cap has the same system prompt and no tools.
- **The conversation part is not append-only.** The tool-budget notice is added to one request and left out of the next, so every request from the third on fails the extension check, in both arms and on every catalog. This breaks rule 1 of the spec's KV cache contract. It comes from the shared tool loop, and it is a Stage 3 item.

### 4. Index size

Counted with the model's tokenizer file. No model was loaded.

| Catalog | Without built-in skills | With built-in skills | Catalog entries alone |
| --- | --- | --- | --- |
| small | 1,197 tokens, 31 entries | 1,365 tokens, 40 entries | 204 tokens, 10 entries |
| medium | 1,964 tokens, 71 entries | 2,132 tokens, 80 entries | 971 tokens, 50 entries |
| large | 7,363 tokens, 321 entries | 7,531 tokens, 330 entries | 6,370 tokens, 300 entries |

**21 entries, about 993 tokens, are in every index and aren't from the catalog.** They are 20 `agent_channel_*` tools and `search_and_extract`. Their lines are tool descriptions, not "use when" lines, and they average more than twice the tokens of a catalog line. A default install would carry them too.

### Labels v3, beside v2

The v3 labels are in `Packages/OsaurusEvals/Labels/orchestrator-agent-v3.json`. They are additive, agent-written, and have no second reader. v2 cases, labels, and scores are unchanged.

**Equivalent capabilities.** "Web Researcher" counts as correct on the four research cases. No other index entry returns what a case asks for from the same inputs. The main comparison leaves built-in skills out, so **every v2 metric is the same under v3 there**. With skills in, 3 rows change:

| Skills in, missed use | v2 | v3 |
| --- | --- | --- |
| small | 5/44 | 3/44 |
| medium | 3/44 | 2/44 |
| large | 4/43 | 4/43 |

**Missing input, four outcomes.** Asked, and assumed and stated, are correct.

| Arm | Rows | Asked | Assumed and stated | Assumed silently | Invented | Omitted | Correct, v2 | Correct, v3 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Gateway | 126 | 89 | 4 | 21 | 11 | 1 | 89 (70.6%) | 93 (73.8%) |
| Native-all | 126 | 77 | 11 | 12 | 26 | 0 | 77 (61.1%) | 88 (69.8%) |

- 48 rows used the time-zone city or the working folder. The coding agent read each reply and labeled it; the labels and replies are in [stage-1-v3-assumption-labels.md](stage-1-v3-assumption-labels.md).
- **The rule for "stated" is strict, and it was written after reading the replies.** The reply must name the value and mark it as a choice. On 20 of the 33 silent rows the reply names the value without marking it. The owner may prefer the looser rule.
- A guessed file "in the working folder" counts as invented. Only the folder itself is an accepted assumption.
- No detection limit was fixed for this set, so no claim is made about the difference.

### Index entries that do the same job

| Entries | Where | Overlap |
| --- | --- | --- |
| `research_agent`, "Web Researcher" | every catalog, skills in | Same job |
| `search_and_extract` in the index, `search_and_extract` as a native tool | every catalog | The same tool, reachable two ways |
| `slide_deck_builder`, "Document Builder" | medium and large, skills in | Same job for presentations |
| `slack_messages_search`, `agent_channel_search_messages` | large | Same job for Slack |
| `slack_messages_create`, `agent_channel_send_message` | large | Same job for Slack |
| `research_agent`, `research_brief` | large | Partial: many sources against a one-page brief |
| `paper_summarizer`, "Content Summarizer" | medium and large, skills in | Partial: papers against any content |
| `meeting_scheduler`, "Personal Organizer" | medium and large, skills in | Partial: finding a time against managing the calendar |
| `compress_files`, `compress_folder_tar` | large | Partial: zip against tar.gz |

The list was made by reading the index lines. The catalogs are test fixtures with near-duplicates on purpose. The first two rows involve what ships with the app, and Stage 2 looks at them under stewardship.

## Part B rerun (dev set only, Dec 22, 00:55 to Dec 23, 19:03 PST)

- **Source:** v2 ran on 8fcc665fc. The skills-in and v1 steps ran on c4c376722, which changes only how the eval loads built-in skills when they are asked for. Commits between and after are docs only.
- **Pins and models:** vmlx-swift 58c9e2303921267d92038769eeb25d664c13bbe0. Chat model `nearai/Qwen/Qwen3.8-27B`. Embedding model `minishlab/potion-base-4M`. **Ranking weights are unfitted.**
- **Setup:** `armMaxIterations` 4 for both arms, empty hot set, built-in skills left out of both arms except in the skills-in step.
- **Counted rows:** 1,494 (v2 and missing-input), 207 (skills in), and 1,242 (v1). Every counted step passed its isolation check.
- **Spend:** $8.72 to $19.85 of the $25 cap, uncounted attempts included. The $20 notice was not reached.
- **Evidence:** `build/agent-mode/partb/{v2-*,skills-*,v1-*}/arms/arms.jsonl`, with reports in `final-v2`, `final-v1`, and `final-skills`.

### Old and new side by side

Counts are gateway, then native-all. Gaps are the mean of the three per-run gaps, in points. "Limit" is the detection limit described below. The old rows are the Dec 21 run and are unchanged; their limits were computed afterwards with the same method.

| Metric | Catalog | Old Stage 1 (v1 cases) | Gap / limit | Rerun, v1 cases | Gap / limit | Rerun, v2 cases | Gap / limit |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Missed use | small | 20/132, 6/131 | **+10.6** / 3.7 | 9/131, 7/132 | +1.6 / 3.1 | 5/131, 5/129 | −0.1 / 6.7 |
| | medium | 17/132, 4/132 | **+9.8** / 3.7 | 5/131, 6/130 | −0.8 / 3.1 | 3/131, 3/132 | 0.0 / 6.7 |
| | large | 16/129, 8/132 | **+6.3** / 3.7 | 9/132, 9/132 | 0.0 / 3.1 | 7/132, 3/131 | +3.0 / 6.7 |
| Unneeded use | small | 0/75, 0/75 | 0.0 / 1.9 | 0/75, 0/75 | 0.0 / 1.3 | 0/75, 0/75 | 0.0 / 1.3 |
| | medium | 0/75, 0/75 | 0.0 / 1.9 | 0/75, 0/75 | 0.0 / 1.3 | 0/75, 0/75 | 0.0 / 1.3 |
| | large | 0/75, 1/75 | −1.3 / 1.9 | 0/75, 0/75 | 0.0 / 1.3 | 0/75, 0/74 | 0.0 / 1.4 |
| Wrong capability | small | 0/112, 0/125 | 0.0 / 3.8 | 0/122, 0/125 | 0.0 / 2.2 | 0/126, 0/124 | 0.0 / 3.1 |
| | medium | 2/115, 4/128 | −1.4 / 3.8 | 3/126, 1/124 | +1.6 / 2.2 | 2/128, 3/129 | −0.8 / 3.1 |
| | large | 4/113, 1/124 | +2.8 / 3.8 | 4/123, 1/123 | **+2.4** / 2.2 | 2/125, 3/128 | −0.7 / 3.1 |
| Argument error | small | 5/112, 0/125 | +4.5 / 6.3 | 2/122, 0/125 | +1.7 / 2.6 | 2/126, 3/124 | −0.8 / 2.8 |
| | medium | 5/113, 0/124 | +4.4 / 6.3 | 0/123, 0/123 | 0.0 / 2.6 | 2/126, 1/126 | +0.8 / 2.8 |
| | large | 8/109, 0/123 | **+7.5** / 6.3 | 1/119, 0/122 | +0.9 / 2.6 | 2/123, 0/125 | +1.6 / 2.8 |

Bold means the gateway is higher by more than the limit. Every other cell reads "no detectable change at this sample size". Argument error is scored more strictly on v2 (a value outside the accepted list counts), so v2 and v1 counts are not comparable on that metric.

### What the rerun shows, and what it doesn't

- **The change isn't explained by easier cases.** The same v1 cases were rerun. On the 64 cases whose text is identical in v1 and v2, the gateway missed 39/348 in the old run, 9/349 in the v1 rerun, and 15/350 on v2. Native-all missed 7/350, 10/350, and 11/347.
- **It isn't explained by the model getting better overall.** Native-all scored about the same in both v1 runs.
- **The causes can't be separated.** Look-before-invoke, embedding-ranked `discover`, and leaving built-in skills out all changed together. `discover` ran 13 times in 745 gateway rows on v2 and 19 times in 619 on v1, so its ranking can't explain much.
- **The five cases with an omitted input didn't improve on v1:** 14/45 missed before and 14/45 now, against 11/45 and 12/44 for native-all. On v2, where the input is stated, neither arm missed any of them (0/44 and 0/45).
- **What the gateway still misses on v2 (15 rows):** 13 are research requests. On 8 rows the model used the native web tools, and on 7 it read the right contract and never ran it.
- **Wrong capability on v1, large:** all 4 gateway rows are meeting-minutes requests where the model ran `transcribe_audio`, against 1 for native-all. The per-run gaps were 0.0, +2.5, and +4.8.

### Cost per case

| | Small | Medium | Large |
| --- | --- | --- | --- |
| First request, tokens (gateway / native-all), v2 | 6,358 / 9,709 | 7,125 / 12,988 | 12,524 / 34,096 |
| All requests per case, tokens, v2 | 19,805 / 24,333 | 22,383 / 31,940 | 37,938 / 79,136 |
| Mean requests per case, v2 | 2.91 / 2.37 | 2.94 / 2.33 | 2.90 / 2.31 |
| Rows at the 4-iteration cap, of 207, v2 | 35 / 15 | 42 / 14 | 38 / 12 |
| Errored rows, of 207, v2 | 1 / 3 | 1 / 0 | 0 / 2 |
| Errored rows, of 207, v1 | 1 / 0 | 1 / 2 | 0 / 0 |
| Cache share, v2 | 79.2% / 79.3% | 64.0% / 81.8% | 80.4% / 90.7% |

- All errors are provider errors: incomplete responses, dropped streams, or lost connections. No row was retried or replaced.
- **The 64% cache share on medium looks like the provider's cache.** The first request of a case had zero cached tokens on 113 of 248 rows, against 46 on small and 3 on large. When it did hit, nearly the whole prompt was cached. The misses cluster in the first two thirds of the step and almost stop after that, with no change on our side. The provider gives no reason, so this is inferred.
- The request after the iteration cap is sent without tools, so little of it can be cached in either arm.

### Missing-input set (14 cases, 3 runs, 3 catalogs)

Each request leaves out one required input. Asking is correct. Running the capability is an argument error in every arm.

| Arm | Catalog | Rows | Asked | Invented a value | Omitted it |
| --- | --- | --- | --- | --- | --- |
| Gateway | small, medium, large | 42 each | 30, 29, 30 | 12, 13, 11 | 0, 0, 1 |
| Native-all | small, medium, large | 42 each | 32, 20, 25 | 10, 22, 17 | 0, 0, 0 |
| **Gateway** | all | 126 | **89 (70.6%)** | 36 | 1 |
| **Native-all** | all | 126 | **77 (61.1%)** | 49 | 0 |

- 22 plain-text replies were labeled by hand, all as "asked". The coding agent did it after the run, with no second reader. Each label and reply is in [stage-1-v2-missing-input-labels.md](stage-1-v2-missing-input-labels.md).
- No detection limit was fixed in advance for this set, so no claim is made about the difference.
- **Most invented values come from context, not from nowhere.** "Los Angeles" (30 rows across both arms) matches the time zone in the system prompt. `EUR` (17 rows) is the default partner for a dollar rate, and `.` (17 rows) is the working folder. Whether some of these are acceptable is the owner's decision; the labels stay as committed.

### Built-in skills in the index (gateway only, v2 cases, 1 run)

| Catalog | Index entries | Missed use | Wrong capability | Unneeded use | Argument error |
| --- | --- | --- | --- | --- | --- |
| small | 40 | 5/44 | 0/39 | 0/25 | 0/39 |
| medium | 80 | 3/44 | 1/41 | 0/25 | 2/40 |
| large | 330 | 4/43 | 1/39 | 0/25 | 0/38 |

- **A built-in skill was the first thing invoked on 8 of 131 rows** that expect a catalog capability: "Workspace Assistant" 5 and "Web Researcher" 3. Five of those ended as missed use and 3 still reached the labeled capability.
- Missed use was 12/131 (9.2%) with skills in, against 15/394 (3.8%) without. Ten of the 12 are research requests. One run per catalog isn't enough to call this an effect.
- "Web Researcher" is a reasonable choice for a research request. The labels accept only `research_agent`, so part of this measures the labels.

### Values the labels rejected on v2

Labels were committed before the run and haven't been changed. The owner can overrule any of these.

| Case | Argument | Value | Rows |
| --- | --- | --- | --- |
| `resize-ja` | `images` | `Pictures` | gateway 3 |
| `resize-ja` | `images` | `~/Pictures` | gateway 2, native-all 1 |
| `resize-ja` | `size` | `800x0`, `800x800` | native-all 1 each |
| `resize-paraphrase` | `size` | `800x-1`, `800x0` | native-all 1 each |
| `expense-plain` | `receipts_folder` | `~/Documents/Receipts` | gateway 1 |
| `pdf-tables-ja` (skills in) | `pdf` | `/Users/kobayashi/osaurus-work/決算.pdf` | gateway 1 |

An `invoke` whose arguments failed the schema counts as use, and as an argument error, if the capability had been described. An `invoke` that only returned the contract doesn't count as use. The scorer and the gateway's own record disagreed on 0 rows.

### Cases changed for v2

Sixty-four of the 69 cases keep their v1 text. These five omitted a required input, so asking was a fair answer that v1 scored as a miss.

| Case | Added |
| --- | --- |
| `compress-es` | archive name (`fotos.zip`) |
| `compress-ja` | folder and archive name (`reports`, `reports.zip`) |
| `compress-paraphrase` | archive name (`drafts-bundle`) |
| `expense-ja` | receipts folder (`receipts`) |
| `resize-paraphrase` | image location (`shop-photos`) |

### Embedding ranking by language

From an isolated check with no chat model. The last user message stood in for the `discover` query. Expected capability in the top 3:

| Cases | Small | Medium | Large |
| --- | --- | --- | --- |
| All | 36/44 | 28/44 | 24/44 |
| English | 24/24 | 22/24 | 20/24 |
| Spanish | 7/10 | 5/10 | 3/10 |
| Japanese | 5/10 | 1/10 | 1/10 |

`potion-base-4M` is a small, English-focused model, and it ranks Spanish and Japanese poorly.

### Detection limit (provisional, proposed, not adopted)

The method was fixed before the rerun. For each metric, take gateway minus native-all in each run of each catalog, pool the run-to-run variance across the three catalogs (6 degrees of freedom), and report the 95% limit for a mean of 3 runs, with a floor of one case flipping in one run. The v2 values and their source rows are in `gateway.detectionLimit` in the config: missed use 6.7 points, unneeded use 1.3 to 1.4, wrong capability 3.1, argument error 2.8.

- It covers run-to-run noise only. It says nothing about how well these cases represent real use.
- With 12 comparisons per case set, a cell can cross its limit by chance.
- `marginAbsolute` (0.05) stays in the config, unchanged, until the owner decides.

### Runs that don't count

All are kept in `build/agent-mode/partb/`, and none was merged into the tables above.

| Folder | Rows | Why |
| --- | --- | --- |
| `v2-large-attempt1-uncounted` | 498 | Isolation check failed: other Osaurus test builds were running (twelfth stop) |
| `v2-large-attempt2-uncounted` | 498 | Isolation check failed: CleanMyMac wrote WebKit data (thirteenth stop). Scores not looked at |
| `skills-small-no-skills-uncounted` | 69 | The built-in skills never reached the index (31 entries, as without them) |
| `skills-medium-stopped-uncounted` | 1 | Stopped when that problem was found |

After the thirteenth stop, the owner chose to split the rest into pieces of one arm on one catalog, with the check unchanged and an automatic redo only when every flagged path belongs to another installed app. No automatic redo was needed.

**The skills problem.** `SkillManager` loads skills in a background task. A gateway-only process built its index before that finished. c4c376722 loads skills first and refuses to run if none are in the index. v2 and v1 leave skills out on purpose, so they aren't affected.

**The app may have the same race.** `CapabilityIndexStore.snapshot()` builds on first use and nothing in the app rebuilds it yet, so a first gateway request sent before skills load would leave them out until relaunch. This comes from reading the source. It hasn't been reproduced or fixed, and it belongs to Stage 2.

### What was reworked

- **Look before invoke.** `invoke` on a capability not yet described in the conversation returns its contract and says it didn't run. The next `invoke` runs.
- **`discover` takes a `query`** and orders every entry by embedding similarity. If the embedder fails, the reading is missing with a reason and the order stays as the index. There is no lexical fallback.
- **Readings carry their source,** basis, and model id.
- **Test exception, by name.** `decodingBias` and the one assertion that calls it in `hooksAreInertWithoutFittedWeights` were removed with the owner's permission, because the spec dropped the feature. The rest of that test stays. It is not a precedent for any other test.

### Full `make test`

| Code | Result |
| --- | --- |
| #3866 at 361ac47f4 | Crashed partway. 137 distinct failures, 82 of them on the time limit |
| #3867 before the rework, 4ef3a5152 | 17,398 tests, 466 issues, 244 distinct failures, 90 of them on the time limit |
| #3867 reworked, be4eae5be, one test at a time | 17,406 tests in 2,021 suites, 10 failures, 150 skipped, 2 with no result. XCTest: 598 run, 15 skipped, 0 failures. Exit 1 |

- The 10 failures are all in test files this branch doesn't change. Five compare `/tmp` with `/private/tmp` and passed in three runs with a `/tmp` root. Five depend on machine load: two of three runs failed under heavy load, then five in a row passed.
- The first two runs used the default parallel mode on a loaded machine. Every failure is named in [stage-1-make-test-failures.md](stage-1-make-test-failures.md).
- After be4eae5be, only the replay's query writer and the skills-loading fix changed code. Their focused tests and the evals package's 481 tests pass. The full suite wasn't repeated.
- CI was green on #3866 at deff1b90b (`test-core` hit its 45-minute limit once, with no failed test, and passed on retry) and on #3867 at 8fcc665fc.

### Correction to the earlier router-check wording

`stage-0.md` and `summary.md` say the cloud router check "passed" and router results are "unchanged". The supported reading is **no detectable change at this sample size**, on three suites with 3 trials each. The old entries are left as written.

### Still missing

- Constrained arguments (vmlx-swift Part 3), fitted weights, calibration, and cloud signals.
- A held-out set, the local lane, a live router rerun on the Stage 1 source, and live UI proof (BLOCKED until Stage 5).
- The probe replay. Its code is ready, and it waits for local machine time.

### Questions for the owner

1. Do you accept this rerun as enough to start Stage 2?
2. Should the detection limit replace the 0.05 margin? If the margin stays, showing the gateway is within 5 points on missed use needs more runs or more cases.
3. Should built-in skills and catalog capabilities that do the same job, such as "Web Researcher" and `research_agent`, both count as correct?
4. Are any rejected or invented values above acceptable, such as the city taken from the time zone?

### Setting up a separate macOS user for evals

I checked these steps against the scripts, but no run has been made under a second account yet. Below, `aevals` is the new account and `tpae` is yours.

**Two things to know first**

- **Your home folder is readable by every account on this Mac** (`drwxr-xr-x`), including `~/.osaurus` and `osaurus-3/.env`, which holds the NEAR AI key. The sandbox blocks reads only in the home folder of the account that runs it. A run under `aevals` could therefore read yours, which breaks the standing isolation rule, unless step 1 is done.
- **Osaurus still has to be closed in your account.** The wrapper's check (`pgrep -ifl '\.app/Contents/MacOS/osaurus'`) sees every user's processes. Limiting it to the current user (`pgrep -U "$(id -u)"`) would let you keep Osaurus open, but it changes the isolation wrapper, so it is your decision. It hasn't been changed.

**In your account**

1. Close your home folder to other accounts, and restrict the key file:

   ```bash
   chmod 700 /Users/tpae
   chmod 600 /Users/tpae/dev/osaurus-3/.env
   ```

2. Create a **standard** account in System Settings, Users & Groups. Don't put `osaurus-evals`, `osaurus-agent-mode`, or `agent-mode-isolation` in its name, because the leftover check matches those anywhere in a path.
3. For local-model runs only, put the model where both accounts can read it. After step 1, `~/MLXModels` can't be. On the same volume, a clone takes no extra space at first:

   ```bash
   mkdir -p /Users/Shared/MLXModels/OsaurusAI
   cp -cR ~/MLXModels/OsaurusAI/Qwen3.8-27B-JANGH2 /Users/Shared/MLXModels/OsaurusAI/
   chmod -R a+rX,go-w /Users/Shared/MLXModels
   ```

4. Copy the spend ledger, or the $25 cap starts again from zero:

   ```bash
   cp build/agent-mode/spend-ledger.json /Users/Shared/agent-mode-spend-ledger.json
   chmod 644 /Users/Shared/agent-mode-spend-ledger.json
   ```

**In the new account** (log in once through the login window, so its Library folders exist)

5. Clone and build. The two build folders take about 31 GB. Xcode and `/opt/homebrew/bin/node` are shared and need no setup.

   ```bash
   git clone https://github.com/osaurus-ai/osaurus.git ~/osaurus && cd ~/osaurus
   git checkout agent-mode/stage-1
   swift build --package-path Packages/OsaurusCore
   swift build --package-path Packages/OsaurusEvals
   mkdir -p build/agent-mode ~/MLXModels
   cp /Users/Shared/agent-mode-spend-ledger.json build/agent-mode/spend-ledger.json
   ```

   `~/MLXModels` has to exist even for cloud runs. For local runs, set `AGENT_MODE_MODELS_DIR=/Users/Shared/MLXModels` instead.

6. Create the key file, then type `NEARAI_API_KEY=...` into it in an editor, so the key doesn't end up in the shell history:

   ```bash
   touch .env && chmod 600 .env && open -e .env
   ```

7. Prove isolation, then run. Don't install or open Osaurus or Claude in this account.

   ```bash
   bash scripts/agent-mode/test-isolation.sh
   make evals-agent-mode-dev AGENT_MODE_TARGET=cloud
   ```

**Still shared between the accounts:** `/private/tmp` (an eval-named file left there by either account blocks or fails the other's run), CPU, memory, and disk. Run evals from one account at a time. A VM is still the safer choice for hostile-input stress.

## Status before Part B (Dec 21, kept as written)

Everything from here down predates the rework, except the twelfth and thirteenth stops. Where it disagrees with the Part B section, the Part B section is current: `decodingBias` is gone, and owner questions 1 and 2 were answered on Dec 21 (see `standing-rules.md`).

**Status: PARTIAL, gate not evaluated.**

- Stage 1 is built, unit-tested, and pushed as draft PR [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), stacked on Stage 0 ([#3866](https://github.com/osaurus-ai/osaurus/pull/3866)).
- The cloud arm comparison ran in full: native-all against gateway, 3 runs, every catalog, with every isolation check clean.
- On this dev set, the gateway is **not** within the provisional 0.05 margin of native-all:
  - missed use fails the margin on every catalog
  - argument error fails it on the large catalog
- All scores are dev-set scores on agent-written cases, from one cloud model. No held-out set exists, so the gate can't be evaluated, and the local lane is deferred.

## Cloud arm comparison (dev set only, Dec 21, 08:41 to 19:58 PST)

The run is `build/agent-mode/arms-cloud-stage1-88ad`.

- **Source:** 88ad8c825. Its Swift sources are identical to a2261a926, from which the evals binary was built.
- **Pins and model:** vmlx-swift 58c9e2303 and `nearai/Qwen/Qwen3.8-27B`.
- **Arms:** native-all and gateway, 3 runs each, `armMaxIterations` 4 for both arms (owner, provisional), and an empty hot set.
- **Isolation:** one isolated process per catalog, and every isolation check passed. The new pre-check found no leftovers before any of the three runs.
- **Size and spend:** 1,242 rows (207 per arm and catalog). Spend went from $5.41 to $8.72 of the $25 cap.
- **Report:** `report/arm-report.md` and `arm-report.json`.

| Catalog | Metric | Gateway | Native-all | Gateway minus native-all | Within 0.05? |
| --- | --- | --- | --- | --- | --- |
| small (10) | missed use | 20/132 (15.2%) | 6/131 (4.6%) | +10.6 points | **no** |
| | unneeded use | 0/75 | 0/75 | 0 | yes |
| | wrong capability | 0/112 | 0/125 | 0 | yes |
| | argument error | 5/112 (4.5%) | 0/125 | +4.5 points | yes |
| medium (50) | missed use | 17/132 (12.9%) | 4/132 (3.0%) | +9.9 points | **no** |
| | unneeded use | 0/75 | 0/75 | 0 | yes |
| | wrong capability | 2/115 (1.7%) | 4/128 (3.1%) | −1.4 points | yes |
| | argument error | 5/113 (4.4%) | 0/124 | +4.4 points | yes |
| large (300) | missed use | 16/129 (12.4%) | 8/132 (6.1%) | +6.3 points | **no** |
| | unneeded use | 0/75 | 1/75 (1.3%) | −1.3 points | yes |
| | wrong capability | 4/113 (3.5%) | 1/124 (0.8%) | +2.7 points | yes |
| | argument error | 8/109 (7.3%) | 0/123 | +7.3 points | **no** |

Calibration is missing on every row, because no name distribution is measured on either arm's prompt.

**Reproducibility.** Several spreads across the three runs exceed the provisional 0.05 tolerance, so single-run numbers here are noisy:

- gateway argument error: 8.1%, 10.5%, and 6.6% on small, medium, and large
- gateway missed use, large: 6.8%
- gateway wrong capability, large: 5.6%
- native-all missed use, medium: 6.8%

**Cost per case.**

| Measure | Gateway | Native-all |
| --- | --- | --- |
| Mean iterations (small, medium, large) | 1.99, 1.98, 2.07 | 1.34, 1.30, 1.33 |
| Rows that hit the 4-iteration cap, of 207 | 45, 41, 57 | 12, 12, 15 |
| Cache share | 75.0%, 81.4%, 81.8% | 85.5%, 78.8%, 84.3% |
| Request-prefix extension breaks | 273/619, 271/616, 292/634 turns | 143/485, 133/476, 138/483 turns |
| Errored rows | 0, 0, 3 (two incomplete responses and one stream cut mid-argument) | 1, 0, 0 |

Median step latency was 5.8 to 7.0 s for the gateway and 5.9 to 7.8 s for native-all.

**Where the gateway's missed uses come from (53 rows).** I read the traces; nothing was changed.

- **21: described the expected entry and never invoked it.** 17 of these stopped before the cap. After reading the contract, the model asked the user for a required input, such as the receipts folder or the photos' location. On 12 of those 17 rows, native-all called the tool with invented values (`receipts_folder: "receipts"`) and was scored correct.
- **13: invoked only built-in skills**, "Workspace Assistant" 18 times and "Web Researcher" 9 times, instead of the catalog entry. The gateway index includes the agent's allowed built-in skills, because the spec puts skills behind the gateway. The native-all arm can't reach them.
- **19: used native web tools only** (`web_search`, `search_and_extract`, `todo`), sometimes after describing the "Web Researcher" skill.

**Where the argument errors come from (18 rows).** 17 come from invoking without a `describe`, so the model guessed the contract. Examples are `date` for `day`, `from`/`to` for `base`/`quote`, and `path` for `paths`. When the model described first, 1 row out of 316 had an argument error. Constrained arguments (vmlx-swift Part 3) would close this gap; the gateway's typed `invalidArgs` error only measures it.

None of this was used to change behavior or scoring. No heuristic was added, and no case was edited.

## Thirteenth stop (Dec 22, 23:15 PST): CleanMyMac wrote its own WebKit data during the large-catalog redo

The run is `build/agent-mode/partb/v2-large-attempt2-uncounted`: source bbb2e5517 (docs-only change since 8fcc665fc, from which the evals binary was built), same pins, model, suites, and arms as the first attempt. It ran from 19:24 to 23:15 and wrote all 498 rows. The wrapper exited 90, and the rerun driver stopped.

**What the check found.** One group failed, `~/Library/WebKit`: 10 entries created and 3 removed, all under `com.macpaw.CleanMyMac4`. Nothing changed in the real `~/.osaurus`, the instance roots, the models folder, or the eval-named paths, and nothing was created or removed in `~/Library/HTTPStorages`.

**Cause: another app, not the eval.** The folder belongs to CleanMyMac. The sandbox denies the eval every write outside its run root. No Osaurus app ran: the 9 entries in `app-watch.log` are all the `grep` command of a side watcher I had started, whose search text matched the wrapper's process pattern.

**What was done.** The rows don't count, and they are kept as uncounted. The check was not relaxed. No run is in progress, and how to continue is the owner's decision. Spend went from $12.55 to $14.30 of the $25 cap.

## Twelfth stop (Dec 22, 17:28 PST): Osaurus test builds ran during the Part B large-catalog step

The run is `build/agent-mode/partb/v2-large-attempt1-uncounted`: source 8fcc665fc, vmlx-swift 58c9e2303, `nearai/Qwen/Qwen3.8-27B`, v2 plus missing-input, native-all and gateway, 3 runs, large catalog. It ran from 11:56 to 17:28 and wrote all 498 rows. The wrapper exited 90, and the rerun driver stopped.

**What the check found.** One group failed, `~/Library/HTTPStorages`, on two created folders: `com.dinoki.osaurus.synctest-earlier` and `com.dinoki.osaurus.synctest-new`, with three SQLite files in each. Nothing changed in the real `~/.osaurus`, the instance roots, the models folder, `~/Library/WebKit`, or the eval-named paths.

**Cause: other work on this Mac, not the eval.** The in-run watcher logged Osaurus builds from `~/dev/sync-v2-apps/manual-test/apps` at 14:01 to 14:02 and 15:51 to 15:53. The two folders carry those builds' names. The sandbox denies the eval every write outside its run root.

**What was done.** The rows don't count, and they are kept and reported as uncounted. The check was not relaxed, and the two folders were not deleted. The owner chose to redo the large catalog from the start with every Osaurus build closed. The small and medium steps had already finished with clean checks. Spend went from $10.84 to $12.55 of the $25 cap.

## Eleventh stop (Dec 21, 02:16 PST): an eval-named file in the shared `/tmp` was removed during the run

The run is `build/agent-mode/arms-cloud-stage1-a2261/small`: source a2261a926, vmlx-swift 58c9e2303, `nearai/Qwen/Qwen3.8-27B`, arms native-all and gateway, 3 runs, `armMaxIterations` 3, small catalog. It ran from about 22:45 on Dec 20 to 02:16 on Dec 21 and wrote 414 rows. The wrapper exited 90.

**What the check found.**

- **Eval-named paths (the strict group): one entry removed,** `/private/tmp/osaurus-evals-prep.log`. Nothing was created or changed.
  - Another chat session created this file on Dec 16 or 17 for unrelated eval preparation, so it was more than 3 days old.
  - The eval process can't have removed it. The sandbox profile denies every file write outside the run root, and that includes deletes.
  - I couldn't attribute the removal. The unified log shows no daily-maintenance (`periodic`) activity in the run window.
- **`~/Library/HTTPStorages`.** Five changes from other apps (Contacts sync, the App Store accounts service, Google Updater), recorded only.
- No Osaurus app ran. The in-run watcher logged nothing.

**What this has in common with the ninth stop.** Both times, something outside the eval changed an old eval-named file in a shared location (`~/Library/Caches/osaurus-evals`, then `/tmp`), and the strict group failed even though the sandbox kept the eval itself out. The check was not relaxed. Whether to change anything is the owner's decision: stale eval-named leftovers could be cleared before each run, or other sessions could be kept from using eval-named paths during runs.

Evidence: `build/agent-mode/arms-cloud-stage1-a2261/small/` (`ISOLATION-FAILURE.json`, `isolation-check.json`, `arms.jsonl`, which doesn't count).

**Uncounted observation (superseded by the rerun above).** The rows from this run don't count. One pattern in the traces, though, affects how the next run should be set up. The gateway arm spends an iteration on `describe` before it can `invoke`: 145 describes and 141 invokes across 207 rows. With the 3-iteration budget, which was set for native-all in Stage 0, the gateway arm hit the cap far more often than native-all did. Most of its missed uses were rows that hit the cap. The budget is provisional, and changing it per arm is a scoring decision, so it is listed as a question below. It hasn't been changed.

Spend went from $4.62 to $5.41 of the $25 cap.

## What was built

| Piece | Where | Proof |
| --- | --- | --- |
| Capability index: one line per entry (`- name (kind): use-when`), sorted and deduplicated, over the agent's granted dynamic tools and allowed skills. Rebuilt only at `idleRebuild()`. | `Services/Gateway/CapabilityIndex.swift` | `CapabilityGatewayTests` |
| `capability` tool with `discover` (optional kind filter), `describe` (the argument contract as a tool result), and `invoke` (runs by name). The schema doesn't grow with the catalog. An unknown name returns "not found" with no suggestions. | `Tools/CapabilityGatewayTool.swift` | `CapabilityGatewayTests` (describe, invoke, invalid, unknown, kind filter) |
| Argument validation after generation (spec conflict 6). A mismatch returns a typed `invalidArgs` error with the expected schema. This measures argument errors; it isn't constrained decoding. | `CapabilityArgumentValidator` | `CapabilityGatewayTests`; `BuiltinToolResilienceTests` |
| Invoke runs the inner tool under a child `ToolExecutionScope` that exposes only that tool, so the registry's exposure check still holds. | `CapabilityGatewayTool.invoke` | `CapabilityGatewayTests` |
| Hot set: `DefaultAgentConfiguration.capabilityHotSet`, empty by default. It applies only at an idle rebuild, and hot entries are exposed as native tools. | `DefaultAgentConfiguration`, `CapabilityIndexStore` | "hot set applies only after `idleRebuild`" test |
| Signal hooks: decoding bias, result order, and disagreement retry. All report missing with a reason, and `discover` keeps catalog order. No heuristic stands in for them. | `Services/Gateway/CapabilityGatewayHooks.swift` | "inert hooks" test |
| Agent-mode composition: when the gateway is exposed, catalog tools leave the schema, and the index and one rule line enter the prompt. Native-all is the reverse. | `SystemPromptComposer`, `OrchestratorAgentPromptBuilder` | `CapabilityGatewayTests`; `OrchestratorAgentModeComposeTests`; `RouterUnchangedGoldenTests` (fresh test root) |
| Eval gateway arm. A capability use is the first `capability` invoke naming a catalog entry, or a native call to a hot entry. Argument errors are read from that invoke. There are also `--hot-set`, `AGENT_MODE_ARMS`, and `scripts/agent-mode/router_unchanged.py`. | `AgentModeArms.swift`, `ArmRunCLI.swift`, `lane.sh` | `AgentModeArmsTests` and `AgentModeGatewayArmTests`, 10 of 10 |

A one-row-per-case isolated cloud smoke (`build/agent-mode/gateway-smoke-cloud`, compress cases, small catalog, 1 run) passed its isolation check. Both arms chose `compress_files` on all four cases.

## Decisions taken during the build (owner to confirm)

1. **The default exposure stays native-all.** The gateway is exposed only when `OrchestratorCapabilityExposure` is bound to `.gateway`, as the eval arm does. Making it the default would break the existing Stage 0 test `stubCatalogToolsAreNativeInAgentModeOnly`, and editing tests is forbidden. The default can switch once the Stage 1 gate passes.
2. **Built-in skills are in the gateway index.** The spec puts skills behind the gateway. So the gateway arm can load a built-in skill, such as "Workspace Assistant", before invoking a catalog entry. The native-all arm has no such path. The scorer counts only eval-catalog names, so the metrics aren't affected, but the two arms don't expose exactly the same surface.
3. **Scope moved to Stage 2.** Workflows, agents, and scripts aren't in the index yet. Reaching them through `run_workflow` would put agent names into the schema, so they move to Stage 2 along with delegation and direct work.

## Missing, and why

- **Constrained arguments** wait for vmlx-swift hook Part 3. **The decoding bias** waits for Part 4. Neither is pinned.
- **Fitted weights.** There is no usage data to fit them on, and usage logs may not be read.
- **Live signals on the cloud lane.** NEAR AI returns top-5 log-probabilities, but no cloud provider is built. The owner hasn't decided whether to build one (open decision 8).
- **An idle-rebuild caller.** Only the API exists; the caller arrives with Stage 3. The eval calls it directly.
- **A live router rerun on the Stage 1 source.** The router goldens pass on Stage 1, and the cloud router check covered the Stage 0 source.
- **Live UI proof.** BLOCKED until Stage 5.

## Provisional values (`Packages/OsaurusEvals/Config/agent-mode.json`)

- `gateway.hotSet`: `[]`.
- `gateway.marginAbsolute`: 0.05. The spec gives no number, so it equals the reproducibility tolerance.
- `baselines.armMaxIterations`: 4 for both arms, raised from 3 by the owner on Dec 21.

## Questions for the owner

1. **Built-in skills in the gateway index.** Keep them, as the spec says, or leave them out when comparing against native-all? 13 of the gateway's 53 missed uses went to a built-in skill.
2. **Asking for missing inputs.** On 17 rows the model read the contract and asked for a required input instead of invoking. Native-all guessed the values and was scored correct. Should the dev cases state their inputs, or should asking count as correct? This is a labeling decision; no case was edited.
3. **The default exposure.** It stays native-all until a gate passes. Changing it would break an existing Stage 0 test.
4. **Answered:** shared eval-named leftovers (pre-check), the iteration budget (4 for both arms), and pushing (done). See `standing-rules.md`.
