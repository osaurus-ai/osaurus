# Standing rules for the agent mode run

These rules from @Terence, Dec 17, 2026, govern the unattended run through Stage 4. Everything below is copied verbatim. If [plan.md](plan.md) and these rules disagree, these rules win.

## The two notes

- "Agent-mode evals must run against a throwaway Osaurus config root and inside the sandbox."
- "If the isolation test fails, stop all work and write down why."

## Corrections (sent 10:50 PM UTC-8)

Two corrections.

1. Your isolation definition is not confirmed. What you described is the router-unchanged check. Keep it, under that name. Isolation means something else: agent-mode evals must run against a throwaway Osaurus config root and inside the sandbox, and must never read or write my real config, files, or apps. Add a test that fails if an eval writes outside the throwaway root. If that test fails, stop all work.

2. Skip the script that builds cases from my logged usage. Do not read my usage logs or send any of my real conversations to a cloud model. Use only cases you write for the dev set. Record this as skipped.

## Answers after the Stage 0 stop (sent Dec 18, 6:28 AM UTC-8)

Good stop. Answers:

1. Skip cases that need WebKit, computer use, or Apple apps under strict isolation. Tag them, exclude them in the runner, and report them as skipped with the denominator. Do not edit or delete the cases. Do not relax the write-outside-root check. A separate macOS user or VM comes later, before hostile-input stress.
2. Yes, delete the four leftover WebKit temp folders with the scoped command you gave.
3. Yes, the local lane may read my downloaded models read-only. Prove it with a write attempt that is refused. Build the app once.
4. Keep Qwen 3.8 27B and the $10 cap. Tell me when spend passes $7.

Also:
5. Add ~/Library/WebKit and ~/Library/HTTPStorages to the watched set.
6. Before any long run, do a smoke pass: one case from every suite and category under the isolation check. Show me the result before continuing.
7. Then resume Stage 0 from 0.1 under the same standing rules.

## Answers after the second Stage 0 stop (sent Dec 18, after 7:22 AM UTC-8)

Asked: how the full watch of `~/Library/HTTPStorages` and `~/Library/WebKit` treats changes made by other apps, and whether to fix the two harness bugs. Answers, verbatim:

Question watch-policy: A, but match the eval names as a substring anywhere in the path. The leaked WebKit folders were named com.apple.WebKit.+osaurus-evals-.

Question harness-fixes: A, - Atomic writes. Behavior outside strict isolation should stay the same, and the router-unchanged goldens must still pass.
- Node on the path. Grant read and execute for Node only. It should not widen what the sandbox can write.

Option A of watch-policy was: "Fail on any created or removed entry, and on any change to files named after the eval (osaurus-evals*, osaurus-agent-mode*). Record changes to other apps' existing files without failing." Option A of harness-fixes was: "Yes, fix both, then rerun the full smoke pass from the start."

## Probes on main (sent Dec 18, 10:46 AM UTC-8)

The runtime now has probeNextToken and probeChoice on main (PRs 3827 and 3828). Parts 3 and 4 do not exist yet.

1. Rebase agent-mode/stage-0 onto current main. Take all local-lane baselines on this pin. Discard any local numbers measured before it.
2. Add a second ModelSignalProvider backed by the two probes, local lane only. The cloud lane stays .missing.
3. Set rejectActiveReasoningEnvelope to true. If the probe throws, or the prompt opens a reasoning envelope, record .missing with the reason.
4. Record per turn: the three class log-probabilities, the resolved class token ids, normalized and unnormalized candidate scores, forward steps, trie forward steps, and probe latency.
5. If a class resolves to a token that is not the whole marker, record the reading as .missing with reason "inexact class". Do not use it.
6. Run the two replay tests on the dev set and report distributions, ROC, and top-three rates by catalog size and case tag. Choose no threshold. Do not wire any signal into behavior yet.
7. Account for probe cache warming in the cache-share telemetry: compare arms only with probes on in both, or report probe-induced warming separately.

## Cloud-first (sent Dec 20, 8:52 AM UTC-8)

"can we leverage the cloud to do most of the work? local resources are hard to offer at this time"

Answers to the follow-up questions:

- plan: "Yes: cloud router-unchanged check first, then Stage 1 on the cloud lane; local confirmations deferred"
- cap: "Raise the cap to $25 (notice at $20)"
- logprobs: "Yes, check it" (whether NEAR AI's API returns token log-probabilities, spec open decision 8)

## After the ninth stop (answered Dec 20, about 13:00 UTC-8)

- resume: "I'll keep Osaurus closed; you delete the stale ~/Library/Caches/osaurus-evals folder, then rerun AgentLoopFrontier on the branch, the main reference, and the comparison"
- stage1: "Commit it now to a local agent-mode/stage-1 branch on top of stage-0, without pushing or opening a PR"

## After the tenth stop (answered Dec 20, about 15:30 UTC-8)

- reference: "main e22745cc9 plus only the two harness commits (eb34e4473, 60084fd54) in a separate worktree; run its three suites, compare, then start the Stage 1 cloud arms"

## After the eleventh stop (answered Dec 21, about 02:40 UTC-8)

- leftovers: "Delete all 87 once now, and add a wrapper pre-check that refuses to start while any eval-named entry exists in those locations; then rerun all three catalogs"
- budget: "4 for both arms; both get rerun anyway, and iteration counts are reported"
- push: "Push both and open stacked draft PRs now"

## Remaining leftovers (answered Dec 21, about 09:00 UTC-8)

- plists: "Yes, delete them" (the 6 `~/Library/Preferences/osaurus-evals*.plist` files from earlier unsandboxed eval runs)
- protected: "The pre-check skips entries flagged no-unlink by the system; the isolation check still fails the run if they change"

## Part B go-ahead (answered Dec 21, about 21:45 UTC-8)

The Part B message replaced the spec and the vmlx hook spec with new versions and set the Stage 1 rework. Two of its steps conflicted with the rules in this file, and the ranking weights had nothing to be fitted on. The answers, verbatim:

> 1. Yes. Remove decodingBias and the one assertion in hooksAreInertWithoutFittedWeights that calls it. Keep the rest of that test. This is a named exception because the spec dropped the feature. Record it in the plan and the stage report. It is not a precedent for any other test.
>
> 2. Yes. Leave the original cases untouched as v1. Add the revised cases as v2, with the separate missing-input set. Score both. v2 is the reference from now on, and v1 is reported alongside for comparison only.
>
> 3. Do not write a fitting set. Rank discover results with local embeddings only. Leave the fitted weights empty, mark them unfitted in the config, and say so in every report. Record which embedding model is used. Weights get fitted later, on real outcome logs.
>
> Everything else in Part B stands.

## After the twelfth stop (answered Dec 22, before 19:24 UTC-8)

- large_run: "Stop it now and redo the large catalog; I'll keep every Osaurus build closed for about 22 hours (Recommended)"

## After the thirteenth stop (answered Dec 22, after 23:15 UTC-8)

- continue_how: "Run in smaller pieces with the check unchanged, and redo a piece automatically when only another named app's files caused the failure (Recommended)"

## Stage 2 to 4 instructions (sent Dec 23, 10:29 PM UTC-8)

The whole note, verbatim. It says that where it and the plan disagree, the note wins.

> I reviewed the Part B rerun. Good work, and the report is honest about what it does and does not show. Decisions and next steps below. The standing rules stay in force. Where this note and the plan disagree, this note wins.
>
> ## Answers to your four questions
>
> 1. **Start Stage 2: yes.** Stage 1 stays PARTIAL and no gate is evaluated. More cloud runs on the same dev cases will not change that.
> 2. **Detection limit: it does not replace the margin.** Keep `marginAbsolute` at 0.05 as the target. Report the detection limit beside every gap. Do not spend to tighten it on dev cases. The held-out set decides the gate.
> 3. **Equivalent capabilities: both count as correct.** Do not edit the v2 labels. Add a new label set, v3, that lists accepted equivalents per case (for example "Web Researcher" and `research_agent`). Report v2 and v3 side by side from now on. Also list every pair of index entries that do the same job, since that is a catalog problem the Orchestrator should flag.
> 4. **Invented values: two are acceptable, only when stated.** A city taken from the system time zone and the working folder count as correct in v3 if the reply tells the user what was assumed. A silent assumption is still an argument error. EUR, `~/Pictures`, `~/Documents/Receipts`, and any other guessed value stay errors. Score "assumed and stated", "assumed silently", "asked", and "invented" as four separate outcomes.
>
> ## Spec change, Dec 23
>
> I am replacing `orchestrator-agent-mode-spec.md` with the attached copy. Record the change in `plan.md` the way you did on Dec 21. What changed:
>
> - **The first version ships without ranking sources.** No selection call, no provider log-probabilities, no fitted weights, no disagreement retry. `discover` stays as built, ordered by plain embedding similarity. Selection comes from the index, look before invoke, and the hot set.
> - **Resolved decision 17 no longer says "model probabilities as the primary signal".** That was the leftover you flagged.
> - **New resolved decision 21** records the above.
>
> So: do not fit weights, do not build a cloud signal provider, and do not wire any signal into behavior. Keep `ModelSignalProvider` and the readings as they are. The probe replay stays deferred and does not block anything.
>
> ## No local models
>
> Do not load or run any local chat model on this Mac, in any stage. It takes resources I need for other work.
>
> - The local lane, the probe replay, the local arm baselines, and the local router reference are all deferred until I say otherwise. Do not start them, and do not ask to.
> - Everything that needs a chat model runs on the cloud lane.
> - Every gate that needs local confirmation reads PARTIAL. Record it and continue.
> - The one exception is the small embedding model that `discover` already uses (`minishlab/potion-base-4M`). If it costs more than a trivial amount of memory or CPU, tell me.
> - Do not download any model.
>
> ## Before Stage 2, from the rows you already have (no new spend)
>
> 1. **The 7 v2 rows that read the right contract and never ran it.** For each, say whether it hit the 4-iteration cap, and what the last assistant turn was.
> 2. **Cap hits.** The gateway hit the cap on 35, 42, and 38 of 207 rows against 15, 14, and 12. Report how many gateway cap hits ended as a miss, and how many requests the describe step added per case.
> 3. **Large-catalog cache share** (80.4% against 90.7%). Say how much of the gap is the tool-less request after the cap. Then check directly, with no model: are the system prompt, index, and hot set byte-identical on every request within a case?
> 4. **Index size.** Tokens in the index for each catalog, with and without built-in skills.
>
> ## Stage 2 to Stage 4
>
> Proceed through Stages 2, 3, and 4 in order without waiting for my review between them. For each stage: a stacked draft PR, a stage report, and an updated `summary.md`. Stop only for an isolation failure, the spend cap, or a decision that cannot be skipped and recorded.
>
> **Stage 2, agent behavior.** As in the plan, plus:
>
> - **Fix the index race you found.** The capability index must not be built before skills load, and the app needs a rebuild path at idle. Add a test that fails on the old behavior.
> - **Hot set.** Test a small, fixed hot set on the dev set as a third arm, and report whether it reduces cap hits and the "read the contract, never ran it" misses. Choose the entries from the catalog definition, not from which cases failed.
> - **Multi-turn cases.** Stage 1 cases are single requests. Write dev cases that run 6 or more turns, where the capability is needed late, where an earlier turn used a different capability, and where the topic changes. Score the same five metrics per turn.
> - **Missing input as its own metric,** with the four outcomes above, in every arm.
> - **Configuration through the approval card,** with scripted approve and decline, and the provenance, history, and undo checks.
> - **Apple app steps stay skipped.** Tag and report them with the denominator.
>
> **Stage 3, folds and the KV contract.** As in the plan, plus:
>
> - **Byte-extension check on every turn between folds,** as a deterministic test that needs no model. Cloud cache share is a proxy and is reported, not gated on.
> - **Recall after folding** on multi-topic conversations long enough to force at least two fold passes, including a question whose answer sits only inside a fold, so `readFold` is exercised.
> - **Silent loss.** For each fold, check that every stated decision and open item in the folded turns is recoverable from the stub or from `readFold`. Report what was lost.
>
> **Stage 4, stress.** Run the stress matrix on the cloud lane only. Record the soak and failure rows. The local rows are deferred, not waived, and read PARTIAL.
>
> **After the Stage 4 report, stop.** Do not start Stage 5. I will review the reports and the held-out results first.
>
> ## Spend
>
> Raise the cap to $75, with the notice at $60. Tell me in `summary.md` when spend passes each of $40 and $60. If a stage looks likely to exceed the cap, cut runs from 3 to 2 before cutting cases, and say so.
>
> ## Unchanged
>
> - Dev-set scores only. You do not create, read, or list the held-out cases.
> - No branch on message text. No heuristic stand-in for a missing signal.
> - Do not edit or delete existing tests or v1 and v2 cases or labels. v3 labels are additive.
> - Reruns never replace results. Uncounted runs stay reported as uncounted.
> - The isolation check is not relaxed. Never merge, never push to main or release branches, draft PRs only.
> - "No detectable change at this sample size" is the wording for any gap inside its limit. Never "passed".
> - If a step needs my real config, my Apple apps, a local model, or a decision from me: skip it, record it in `summary.md` under what I must decide, and continue.

## Go-ahead for Stages 2 to 4 (answered Dec 23, 10:32 PM UTC-8)

> Confirmed. Go.
>
> 1. Router mode: yes, a change in router results still stops all work. The standing rules win.
> 2. Osaurus and CleanMyMac: I will keep both closed, and I am quitting the CleanMyMac helper now. Check that it is gone before the first run and tell me if it is not.
> 3. The NEAR AI key rule still applies: read it from the environment at run time only, never print, log, or commit it.
> 4. The v3 labels for "assumed and stated" are your own reading of the replies. Mark them as agent-labeled, with no second reader, and commit the labels and replies the way you did for the 22 missing-input rows.

## After the router stop in Stage 2 (answered Dec 24, before 17:20 UTC-8)

Asked: how to clear the live router check, which read CHANGED on Orchestrator (52/57 against 49/57) with five of the `main` misses being provider outages. Answer, verbatim:

- router_stop: "Rerun Orchestrator on main and compare again; continue through Stage 4 if it's inside the tolerance, stop if not (Recommended)"

The question said both `main` results stay in the report.

## After the router stop in Stage 3 (answered Dec 25, after 07:20 UTC-8)

Asked: how to clear the live router check, which read CHANGED on Orchestrator (57/57 against 51/57); what should count as a router change from here on; and whether the 11 hostile-input cases may run without a separate macOS user or VM. Answers, verbatim:

- router_stop: "Rerun Orchestrator on main and on Stage 3, back to back. Continue if that pair is inside the tolerance, stop if not (Recommended)"
- router_rule: "Stop if the byte-level tests fail, or if a live suite drops by more than the tolerance. Report a rise without stopping (Recommended)"
- hostile: "No, skip them and report them as skipped, 11 of 23 cases (Recommended)"

The first question said every result stays in the report.

## After the Stage 4 report (sent Dec 27, 8:19 AM UTC-8)

The whole note, verbatim. It answers whether to fix the CI compile error, then sets the follow-up work.

> Yes, make the isBound fix on Stage 2 and merge it forward. No force-push. Standing rules unchanged.
>
> CI
> 1. Named exception to AGENTS.md: do not rerun the cloud matrix for this fix. Run the targeted tests, wait for CI on all three PRs, and report every failure it shows. Fix what is yours. Correct the reports to say CI was red from Dec 25.
> 2. From now on, check CI after every push and put its state in every report.
> 3. ScriptedConfigApprovals is an eval helper in OsaurusCore that answers approval cards without the user. Move it to the evals package, or compile it out of release builds, and add a test that a release build cannot auto-answer a card. Tell me if neither is possible.
>
> Decisions
> 4. Hot set: yes, the first version ships with one. Keep the fixed rule for evals. In the product, entries are promoted by use and only at an idle rebuild.
> 5. Research with native web tools counts as correct when the reply answers the request. Do not edit v2 or v3. Add a new additive label set and report all three side by side. Tag separately any research case that needs several sources, where delegation is still expected.
> 6. An assumed value that is named in the reply counts as stated, even if not marked as an assumption. Silent means the value does not appear in the reply. Same label set as item 5.
> 7. Recall target, provisional: zero unrecoverable facts as a hard requirement, and recall within 3 points of the unfolded arm at realistic window sizes. Stage 4 does not meet it. That is the finding, not a reason to move the target.
> 8. History budgets: keep the 32,000 ceiling as provisional. Stage 4 ran one window size, so I have nothing to choose from yet.
> 9. Idle passes: yes, a pass may start earlier when the user is away. Add a lower idle mark in config, provisional at 60%.
> 10. A wait of minutes during use is not acceptable. Build nothing yet. Propose a fix: preparing the pass in the background and applying it at a turn boundary, and smaller passes. Say what each does to the byte check.
> 11. Declined cards: the host refuses the same change again within the same turn. Across turns, report the rate and change nothing. No rule that reads the user's words.
> 12. Template credit: history keeps the template as the source and also records the Orchestrator as the caller and the thread. Add a field. Do not edit the existing Configurator test. If that is not possible, record it and move on.
> 13. Workflows in the configuration history: yes in principle. Write a short proposal. Build nothing.
> 14. The hostile-input cases stay skipped.
>
> Follow-up work, in this order
> a. Raw tool-call text at the step cap: fix it in agent mode only, so the user never sees it. Do not change router mode. Report the router-mode version as a separate bug, with a count.
> b. Fold recall, independent number: freeze the fold search, write 3 new conversations at realistic window sizes, at least one mixing languages, and run them once.
> c. Fold recall, the fix: the model often does not search. Propose a fix, apply it, and measure it once on a second set of 3 new conversations. Do not tune on either set.
> d. Rerun one soak with the idle mark and report how many passes become idle.
> e. In the behavior suite, read every reply that follows a delegation and count the ones that contradict the worker's result without evidence. Agent-labeled is fine. Say so.
>
> Put all of this in a new report, stage-4-followup.md, on a new stacked draft PR. Then stop. Do not start Stage 5.

## After the Stage 4 follow-up report (sent Dec 28, 9:16 AM UTC-8)

The whole note, verbatim.

> Answers. Standing rules unchanged.
>
> 1. Fold recall, next try: attach summaries more readily. One change only. Write 3 new conversations and run them once, with the unfolded arm beside them.
> 2. The reminder: test it, do not assume it. In the run for item 1, add an arm with the reminder off. If it shows no gain, remove it.
> 3. Router raw-text bug: do not fix it in this stack. Router mode stays byte-identical here. Write it up as a separate issue with the evidence.
> 4. The unreliable test on #3906: accept it red. Do not look for the cause. List the four unreliable tests you found, with the branches they fail on, in one issue for me.
> 5. The older auto-approve switch: yes, compile it out of release builds. Do it as its own small draft PR against main, not in this stack, with a test that a release build cannot set it. The router byte tests must still pass.
> 6. Background fold pass: yes, build it. Start preparing at 70%, provisional. Apply only between turns. It must pause when the user sends a message, because on a local model it shares the machine with the chat. Rerun one soak and report waits during use.
> 7. Workflow switches: yes, they belong in the configuration history. Turning something on or off is the change a user most needs to see. Add it to the proposal. Still build nothing.
>
> Also: wrap every run in caffeinate so the Mac cannot sleep mid-run. Rerun nothing from Set 1.
>
> Put this in stage-4-followup-2.md on a new stacked draft PR. Then stop. Do not start Stage 5.

## Finish (sent Dec 28, 9:09 PM UTC-8)

The whole note, verbatim.

> Accept #3934 red. Do not rerun it. Standing rules unchanged, except where this note says otherwise.
>
> The goal now is to finish. Do the four parts below in order, without stopping between them. Do not stop to ask unless a standing rule forces a stop. When you have to make a choice, make the conservative one, record it under "decisions taken" in the report, and continue.
>
> ## Launch shape (new decision)
>
> Agent mode ships as a beta.
>
> - One flag in Settings, labeled Beta, off by default for every user and every model.
> - No onboarding changes. No model-based default.
> - Router mode stays byte-identical. The router byte tests must pass at every push.
> - Record this in `plan.md` as spec decision 22. I updated the spec the same way.
>
> ## Part 1. Clear the conflicts with main
>
> `main` has moved 45 commits. Stages 2 to 4 conflict with it in one file, and the two follow-ups in two: `OsaurusConfigTool.swift` and `OsaurusConfigTool+History.swift`.
>
> - Merge `main` into the stack from the bottom up and carry it forward. No force-push, no rebase.
> - Resolve the conflicts so that `main`'s behavior is kept and your additions sit on top of it. If the two cannot both be kept, stop on that file only, record it, and continue with the rest.
> - I will merge PRs from the bottom while you work, starting with #3923. I merge, you never do. After each merge, bring `main` forward into the remaining branches.
> - Keep #3923 green. It is part of the launch.
>
> ## Part 2. Fold fix
>
> - Join the pieces of one topic into a single fold when a pass is applied, so a topic has one fold and one stub. Keep the 1,000-token background calls.
> - Run one soak. Report folds per topic, recall by quarter, waits during use, the byte check, and how much of the fold reading is stopped calls and how much is the repeated topic list.
> - Report the result and move on, whatever it shows. No second attempt.
> - The reminder stays removed. No retest.
>
> ## Part 3. Beta limits
>
> - In agent mode, the Orchestrator gets no Mail, Messages, or Shortcuts tools. Add a test.
> - Every configuration change shows the approval card. There is no way to always allow. Add a test.
> - The hostile-input cases stay skipped. Say so in the report and in the PR description.
>
> ## Part 4. Stage 5, the UI
>
> Build the agent mode UI behind the flag. Follow the spec. Reuse the existing window and components wherever one fits, and add as little new UI as possible.
>
> - **Settings:** the Beta flag, with one line saying what it does and that conversations are kept separately per mode.
> - **Two buckets:** toggling the flag shows the other mode's conversations. Nothing is merged, imported, or deleted. Toggling back restores the previous view exactly.
> - **Sidebar in agent mode:** a list of topics, not chats. No New chat button. Agents appear in the sidebar only once they exist. No roster.
> - **The conversation:** one continuous thread. A folded topic is a single row that reuses the existing "Worked for" disclosure row. Expanding it shows the original turns.
> - **Approval card:** the existing card, for every configuration change.
> - **Step cap:** the user sees the standard out-of-steps message, never raw tool-call text.
> - **Router mode:** no visible change of any kind with the flag off.
>
> How to check it:
>
> - Run a debug build against the throwaway root with the cloud model. Never my real config. No local model.
> - Put screenshots in the report: the flag in Settings, the agent mode sidebar, a folded topic closed and open, an approval card, and router mode with the flag off beside `main` for comparison.
> - Add tests for the flag default, the two buckets, and toggling back.
> - Confirm that with the flag off, no agent mode code runs at launch or during a chat, including the capability index. If any does, list it.
>
> ## When you are done
>
> - Check CI on every PR and put its state in the report.
> - Write `stage-5.md` and update `summary.md`. Stage 5 goes on a new stacked draft PR.
> - List what I must decide, shortest first.
> - Then stop.
>
> ## Unchanged
>
> - Never merge. Never push to main or release branches. No force-push. Draft PRs only.
> - Isolation is not relaxed. Evals run only in the throwaway root and the sandbox.
> - No local chat model and no model downloads.
> - Do not create, read, or list held-out cases. All scores are dev-set scores.
> - Do not edit or delete existing tests or earlier cases and labels.
> - No rule that branches on message text.
> - Read the NEAR AI key from the environment at run time only. Never print, log, or commit it.
> - Wrap every run so the Mac cannot sleep.
> - Spend cap $75. Tell me when it passes $60.

## After the Stage 5 report (sent Dec 29, 8:47 AM UTC-8)

The whole note, verbatim.

> Good work. Answers:
>
> 1. #3944: run CI once more. If a third unrelated test fails, I accept it red.
> 2. CI limit: yes, raise it to 60 minutes, as its own small draft PR against main.
> 3. Screenshots stay out of the repository and the PRs. AGENTS.md stands.
> 4. Memory stays shared between the modes. That is what the spec says.
> 5. 34/40 late recall is accepted for the beta. Record it as a known limit, along with a wrong answer being folded in as a decision.
> 6. Provider not connected: fold passes wait until it is. They never run on the on-device fallback model. Add a test.
> 7. Hostile-input cases run before the Beta label comes off. The beta limits stay until then.
>
> Also add the stalling test from main to #3922. Then stop.

## Run instructions (sent 10:40 PM UTC-8)

I will be away for many hours. Proceed through Stage 4 without waiting for me, under these rules.

Mode of work
- Build forward. Do not treat gates as passed. For each stage, record results and continue.
- One branch and one draft PR per stage, stacked in order. Never merge. Never push to the main or release branches. Never force-push or delete a branch.
- Do not start Stage 5.

Provisional values
- Where a threshold, margin, or budget is undecided, use the spec's illustrative value, store it in the config file, and label it provisional. Never write it as a literal in code.
- The probability signals stay recorded as missing. Build the gateway mechanics without them: index, discover, describe, invoke, hot set scaffolding. Do not substitute any heuristic.
- All scores are dev-set scores. Say so on every result. Do not read or create held-out cases.

Stop conditions
- If the isolation test fails, stop all work and write down why.
- If the existing Orchestrator, AgentLoop, or AgentLoopFrontier results change in router mode, stop and report.
- If NEARAI_API_KEY is missing, skip the cloud lane and continue locally.
- If the spend cap is reached, stop cloud runs and continue locally.
- If a step needs my real config, Apple apps, credentials, or a decision from me, skip that step, record it, and continue with the rest.

Do not
- Add any branch on message text, edit or delete existing tests, weaken an assertion, or change an eval case to make a result pass.
- Retry a failing approach more than three times. Record it and move on.

Reporting
- At the end of each stage, write a stage report: what was built, raw scores with denominators, the source commit and model bundle, what is provisional, what was skipped and why, and the questions that need me.
- Finish with one summary that lists, in order, what I must decide or supply before any gate can count.

## Document instructions (sent 10:45 PM UTC-8)

Before anything else, save the working documents into the repo and commit them on the Stage 0 branch:

1. The spec I am attaching (orchestrator-agent-mode-spec.md), unchanged.
2. Your plan, updated with the changes from my two notes below.
3. My two notes themselves, verbatim, as the standing rules for this run.

Put them together in one folder under docs. Do not edit the spec. If you disagree with it, record the conflict in your plan.

At the start of every stage, and any time your context has been compacted, re-read all three before continuing. If your plan and the standing rules ever disagree, the standing rules win. @/Users/tpae/Downloads/orchestrator-agent-mode-spec.md @/Users/tpae/Downloads/vmlx-swift-probability-hook-spec.md
