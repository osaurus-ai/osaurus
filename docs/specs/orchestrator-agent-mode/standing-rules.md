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
