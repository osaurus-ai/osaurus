# Stage 5 report: PARTIAL. Agent mode is built behind a beta flag that is off by default

**Status: PARTIAL, no gate evaluated.** This covers the owner's note of Dec 28, 9:09 PM, in four parts. The work stops here.

- **Conflicts with `main`: cleared.** `main` (a7a95ebcb) is merged into all seven stack branches. The router byte tests pass on each.
- **Folds: a topic now has exactly one.** Before, it had about 1.9. The longest wait in the soak was 0.31 seconds.
- **Late recall is better, but still drops:** 34/40 in the last quarter, against 30/40 in the soak before and 34/34 in the first quarter. The drop is still past the provisional tolerance.
- **Beta limits: in, with tests.** No Mail, Messages, or Shortcuts tools, and a card for every configuration change.
- **The UI works in a real build** on a throwaway root with the cloud model. With the flag off, the same chat sent the same requests as `main`.

PARTIAL because all scores are dev-set scores on agent-written cases from one cloud model, every label is the coding agent's own with no second reader, the hostile-input cases are skipped, and nothing was checked with a local model.

## Source and setup

| Run | Source | Size | Isolation check |
| --- | --- | --- | --- |
| Soak | abdb97832 | 4 runs, 154 recall and 268 capability rows | clean |
| Live app | 3c37b844e, 1680d4889, 083036d6b, and 065362a14 | 50 model requests | throwaway root |
| `main` for comparison | a7a95ebcb | included above | throwaway root |
| Full suite | 35e473b3d | see Tests | fresh test folder |

- **Pins and models:** vmlx-swift c570dba8c7dc1e3f3c9f2b01f7f0089b8886b0ff, which came with `main`. Chat model `nearai/Qwen/Qwen3.8-27B` with the provider's defaults, which also writes the folds. Embedding model `minishlab/potion-base-4M`, unfitted.
- **Spend:** $46.47 of the $75 cap, $1.85 of it on this note. $60 has not been passed.
- **After the soak,** the code changed only in what the user sees and in which lists show the Orchestrator's own three tools, and one unneeded cloud call per turn was removed. Folding did not change.

## Part 1: `main` merged up the stack

- **`OsaurusConfigTool+History.swift`:** `main`'s way of crediting a revert is kept. In agent mode the revert is credited to the Orchestrator.
- **`OsaurusConfigTool.swift`:** `main`'s apply call is kept, and the stack's "asked by" field is added to it.
- Nothing had to be left unresolved. All pushes were fast-forward.
- No PR was merged while I worked, so there was nothing further to bring forward.

## Part 2: one fold per topic

When a background pass is applied, the pieces of one topic are joined into one fold with one stub. Background calls stay at 1,000 tokens. The reminder stays removed.

**One soak, 4 runs of about 945 exchanges:**

| | Soak before | This soak |
| --- | --- | --- |
| **Folds per topic** | about 1.9 | **1.00**, never more than 1 |
| Folds at the end, per run | 489, 598, 568, 676 | 175, 148, 181, 255 |
| Folds that mention one real subject, mean and most | 12.7, 22 | 4.1, 13 |
| Passes, and how many ran during use | 72, 11 | 74, 11, all prepared ahead |
| **Longest wait, and total for all runs** | 0.59 s, 3.5 s | **0.31 s, 1.9 s** |
| Byte check | 736/736 | **707/707** |
| Folded facts lost | 0 of 760 | 0 of 752 |
| Calls stopped by a message | 339 | 163 |

**Recall:**

| | Soak before | This soak |
| --- | --- | --- |
| First quarter | 34/34 | 34/34 |
| Second | 38/40 | 37/40 |
| Third | 30/39 | 37/40 |
| **Last** | **30/40** | **34/40** |
| Answer only inside a fold | 57/77 | 59/71 |

- **The drop from first to last quarter is 15.0 points,** with a limit of 12.2. Before, it was 25.0. For the second and third quarters: no detectable change at this sample size.
- **The two soaks differ in two ways,** the joining and the merge of `main`, so the gain can't be credited to the joining alone.

**What the fold model read,** in estimated tokens:

| | Tokens | Share |
| --- | --- | --- |
| Repeated topic list, in finished calls | 2,589,283 | 52.5% |
| Stopped calls | 1,097,436 | 22.2% |
| Everything else | 1,246,271 | 25.3% |
| **Total** | **4,932,990** | against 7,336,565 before |

**Reading.** I read all 12 misses, all really wrong, and a random 20 passing replies, all right. They are in [stage-5-recall-labels.json](stage-5-recall-labels.json).

- Five misses are quote references that no fold summary kept. They are still in the original turns.
- Three give an old budget, three leave out an open item, and one misses a vendor choice.
- One subject still gets several topic names from the fold model, so its facts can sit in several folds.
- In at least one case a wrong answer was itself folded in as a decision.

**Capability choice:** no detectable change at this sample size in any quarter. Missed use was 2/42, 3/42, 3/42, and 3/42. Unneeded use and wrong capability were 0. No row errored.

As the note asked, there was no second attempt.

## Part 3: beta limits

- **No Mail, Messages, or Shortcuts tools in agent mode.** All Apple app tools are also kept out of the capability index.
- **Every configuration change shows the card,** which has only Cancel and Apply Changes. Nothing can turn it off. Of the tools agent mode has, two can change configuration, `osaurus_config` and `osaurus_import`, and both show it.
- **The hostile-input cases stay skipped:** 11 of 23.

## Part 4: the UI

**What was built:**

| Asked for | Built |
| --- | --- |
| Beta flag | Settings → Orchestrator → Mode → **Agent Mode**, off by default. Its line reads "The Orchestrator does the work itself in one continuous conversation. Each mode keeps its own conversations." |
| Two buckets | Each mode shows only its own conversations. Turning the flag off and on again brings back the earlier view |
| Sidebar | The conversation, its topics, and agents once they exist. No New chat button, no roster |
| One conversation | A folded topic is one row in the "Worked for" style. Opening it shows the original turns |
| Approval card | The existing one |
| Step cap | The existing wrap-up: the model says what it finished and what it didn't. If it writes nothing, the standard text appears |

**Checked in the running app:**

- Three topics folded one after another. The first pass took the conversation from 31,681 to 11,515 tokens with no wait.
- A question about two folded topics was answered correctly.
- The conversation, its topics, the created agent, and the flag survived a restart.
- Cancel on the card applied nothing. Apply created the agent, and only then did it appear in the sidebar.
- At a step cap of 2, the reply said it had hit the limit and listed what was left. No raw tool-call text.
- The model wrote at a median of 40 tokens a second (31 replies of over 100 tokens).

**Found and fixed during that check:**

- A second window kept showing router chats while agent mode was on.
- Turning the flag on or off threw the user out of Settings.
- The conversation got a generated title after its first subject.
- A topic row counted the model's steps as messages: 12 for one question and one answer.
- One cloud call per turn was wasted on state that only router mode uses.

**Not exercised in the running app:** stopping a reply, delegation to a worker, undoing a change from history, a paired phone, and any local model. Unit tests or earlier headless runs cover the first three.

**Screenshots.** The images are not in the repository, because `AGENTS.md` says never to post images there. They are on this Mac in `build/agent-mode/finish/shots/` and shown in the chat with this report. The topic and approval card images are from the final build, 065362a14. The two settings images are from 3c37b844e and 1680d4889, and the rest from 083036d6b. The later builds don't change those pages.

| Shows | File | SHA-256 starts |
| --- | --- | --- |
| The flag, off and on | `settings-flag-off.png`, `settings-flag-on.png` | 2067632987be5780, 2b67dbf3c8db25d0 |
| Agent mode sidebar | `agent-sidebar.png` | 00bf3c7fd5bb2f8f |
| A folded topic, closed and open | `topic-closed.png`, `topic-open.png` | ef1d0c3f0e9bfb85, fbcc42118f20ee64 |
| Approval card | `approval-card.png` | 70ef4d5ccf1a8b1f |
| Out of steps | `step-cap.png` | 5dd4107c00ccd50c |
| Router mode, empty: this branch and `main` | `router-stage5-empty.png`, `router-main-empty.png` | 43dcb0599d021eb1, 1b28dc5473583c74 |
| Router mode, one reply: this branch and `main` | `router-stage5-chat.png`, `router-main-chat.png` | 33301fa5d1d62de6, 309a5f01d7f8d98f |

### With the flag off

**Compared with `main`** on fresh roots, with the same question:

- **The four model requests are the same.** Only the clock and the model's own reply text differ.
- **The same 94 files are written.** Only generated IDs in some names differ. No fold, capability, or notes file appears.
- The two windows look the same.

**What still runs with the flag off.** The capability index does not run. These small pieces do:

- checks of which mode is on, which then do nothing
- one read of the mode setting when memory is written
- three tool objects are created at launch but are in no tool list
- the configuration history database gets two new, empty columns
- the new row in Settings, and its search entry

**One thing about merge order:** the fix that hides those three tools from Settings is only on this branch. If only the lower PRs are merged, Settings lists three extra tools.

## CI

**All eight open PRs are green.**

| PR | Commit | State |
| --- | --- | --- |
| [#3866](https://github.com/osaurus-ai/osaurus/pull/3866), Stage 0 | e798c2d26 | green |
| [#3867](https://github.com/osaurus-ai/osaurus/pull/3867), Stage 1 | 5cb56e6fb | green on the second run |
| [#3902](https://github.com/osaurus-ai/osaurus/pull/3902), Stage 2 | 5ea5c8e21 | green |
| [#3906](https://github.com/osaurus-ai/osaurus/pull/3906), Stage 3 | adca3f2c2 | green |
| [#3910](https://github.com/osaurus-ai/osaurus/pull/3910), Stage 4 | 7a1c161a9 | green |
| [#3919](https://github.com/osaurus-ai/osaurus/pull/3919), first follow-up | eaa833fdc | green on the second run |
| [#3934](https://github.com/osaurus-ai/osaurus/pull/3934), second follow-up | 2264f16dd | green, from the new push and not a rerun |
| [#3923](https://github.com/osaurus-ai/osaurus/pull/3923), auto-approve switch | 67cb54890 | green |

- **Stage 1's first run was cut off at CI's 45-minute limit.** No test had failed. The green runs of that job took 41 to 43 minutes, so this will happen again.
- **The first follow-up's first run had one failure in 18,067 tests:** `CodeNodeExecutorTests.runawayAllocation_isKilledAtTheMemoryLimit` ran past its 3-minute limit. The stack doesn't touch that code.
- I reran each of those two jobs once.

This stage's own CI state is in its PR description.

## Tests

| Run, on 35e473b3d | Result |
| --- | --- |
| Full suite but one test, one at a time, fresh test folder | 17,598 tests in 2,048 suites: **2 failures**. XCTest: 598 run, 15 skipped, 0 failures |
| The one left out, alone | pass |
| Evals package | 498 tests, 0 failures |
| Router byte tests | pass, in the full suite |
| Write-outside-root isolation test | pass |
| Localization check | OK |

**The two failures** are the same file-change tests as in the last report, `FolderEventSourceTests.aFileDroppedIntoAFolderBehindASymlinkFiresTheEvent` and `LocalModelsFolderWatcherTests.removingABundleOnDiskReportsAChange`. This Mac isn't delivering file-change reports. Both pass in CI.

**The suite took three runs, not one:**

1. **On 065362a14 it found a real fault of mine and then stalled.** `RuntimePolicySourceTests` requires the session list to load in a certain way, and I had changed that line. I fixed the code and left the test as it is.
2. **On 35e473b3d it stalled at the same place.** The test is `ToolPermissionPromptQueueTests.cancellingDuringRevalidateReleasesTheSlot`, from `main`. If the Mac is busy for about 120 ms at the wrong moment, the test answers the wrong card and then waits forever. In a small set it stalled about once in 25 runs. This branch changes neither the test nor the code it checks. It belongs in [#3922](https://github.com/osaurus-ai/osaurus/issues/3922).
3. **The counted run** leaves that test out and runs it alone.

**Other notes:**

- **28 new tests,** among them the flag's default, the two buckets, toggling back, the missing Apple tools, and the card. No line of an existing test was removed or changed.
- **The last fix came after the live check.** It changes how the session list is written in code, not what it holds. The app was not rebuilt for it.
- **Keychain access was off,** so keychain-gated tests were skipped or don't count.

## Decisions taken

**Product:**

- The flag can't be changed while a reply is running.
- A chat belongs to the mode that was on when it began. A chat that another Mac runs stays with router mode.
- Agents are shared, so agents made in router mode also show in the agent mode sidebar.
- The sidebar keeps "All chats". It hides pinned chats, projects, other Macs, and workspaces.
- The conversation is named after the agent and never gets a generated title.
- Only one window can show it. Other windows are hidden while agent mode is on and come back with router mode.
- An open topic shows its turns together, even if other topics came in between.
- "New chat" in a project leads to the one conversation, which never joins a project.
- The empty conversation has its own greeting, translated into the four shipped languages.
- The Orchestrator's own three tools are hidden from every tool list, in both modes.

**Behind the scenes:**

- Joining happens only in the background pass, because an existing test fixes how the direct pass behaves.
- A joined stub is at most 2,400 characters. This is provisional and not measured.
- Memory gets an episode per fold. A short conversation that never folds leaves facts but no episode.
- A revert from a paired phone keeps `main`'s credit in the history.
- Parts 2, 3, and 4 are one PR with separate commits.
- Spec decision 22 is recorded in `plan.md` only, because your updated spec isn't on this Mac.
- The notes file and the hot set are not shown in Settings, because the note asks only for the flag.

## Known limits

- **Memory is shared between the modes.** Something said in a router chat can come up in the agent mode conversation.
- **Recall drops late in a very long conversation:** 34/40 in the last quarter of the soak, against 34/34 in the first. Accepted for the beta.
- **A wrong answer can be folded in as a decision.** The fold then states it as settled, and later answers may rely on it. The original turns are kept.
- **If the chosen provider isn't connected,** folds wait, but the app still falls back to another model for replies. A message sent then carries the whole unfolded history, so in a long conversation it may not fit a small model such as Foundation and can fail. This comes from reading the code and was not tested.
- **Provisional:** every fold budget and mark, the joined stub limit, and the recall target. None is fitted.
- **Local rows** are deferred by the owner.
- **The live router suites were not run again.** The byte-level router tests pass.

## The owner's answers, Dec 29

| Question | Answer |
| --- | --- |
| CI's 45-minute test limit | 60 minutes, in its own draft PR: [#3946](https://github.com/osaurus-ai/osaurus/pull/3946) |
| Screenshots | stay out of the repository and the PRs |
| Memory | stays shared between the modes |
| Late recall of 34/40 | accepted for the beta, as a known limit |
| Provider not connected | fold passes wait. Built, see below |
| Hostile-input cases | run before the Beta label comes off. The beta limits stay until then |
| This PR's CI | one more run. If a third unrelated test fails, it is accepted red |

The stalling test is added to [#3922](https://github.com/osaurus-ai/osaurus/issues/3922#issuecomment-8193316173).

### Fold passes wait for the chosen model

- **When they wait:** while the chosen model can't be reached, or while the picker shows another model in its place. Nothing is folded then, not even at the full budget. Folding goes on once the model is back.
- **Which model counts as chosen:** the one picked by hand in this chat, or else the Orchestrator's own model. The model a chat was saved with counts too, but never Foundation, because it may have been saved while Foundation was standing in.
- **Foundation folds only if the user chose it.**
- **A call cut off by a lost connection** is tried again when the provider is back. The history doesn't have to grow first.
- **Tests:** 4 new ones, in `FoldModelChoiceTests`. The fold, agent mode, and router byte tests pass (531 tests). The full suite was not run again on this Mac. CI runs it.
- **Not checked in the running app.** The tests use a fake provider.
