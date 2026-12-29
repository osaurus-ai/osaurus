# Orchestrator agent mode: implementation plan

This plan builds agent mode for the Orchestrator behind a flag and proves it headless in OsaurusEvals, one stage at a time, through Stage 4. Router mode stays byte-for-byte unchanged. Probability signals plug into an interface shaped after the vmlx-swift hook spec, and every reading is recorded as missing until that hook lands.

## Documents in this folder

- [orchestrator-agent-mode-spec.md](orchestrator-agent-mode-spec.md) is the product spec. The owner replaced it on Dec 21 and again on Dec 23 (see "Spec changes, Dec 21" and "Spec changes, Dec 23"). It is kept unchanged. Where this plan disagrees with it, the disagreement is recorded under "Conflicts with the spec" below.
- [vmlx-swift-probability-hook-spec.md](vmlx-swift-probability-hook-spec.md) is the runtime hook a teammate is building. The owner replaced it on Dec 21. It is kept unchanged. The Osaurus-side signal interface mirrors its Parts 1 and 2.
- [standing-rules.md](standing-rules.md) holds the user's two notes and the run and document instructions, all verbatim. **If this plan and the standing rules disagree, the standing rules win.**
- `reports/` holds one report per stage, plus the final summary.

At the start of every stage, and after any context compaction, re-read the spec, this plan, and the standing rules before continuing.

## Spec changes, Dec 21

The owner replaced both specs. What changed:

- **The Gateway method is provider-agnostic.** Product behavior never depends on a signal that only some providers expose. Most of the reliability comes from structure: a clean index, look before invoke, constrained arguments, and the hot set. The only ranking source the product requires is local embeddings with fitted weights, and it orders `discover` results.
- **Local probes are an instrument only.** They measure calibration, and how well each cheaper source agrees with the chat model's own distribution. No product behavior waits on them.
- **Decoding-time bias (vmlx Part 4) is dropped.** Part 3 (constrained tool arguments) is still wanted.
- **New evaluation rules.** Compared arms expose the same capabilities. Labeled cases state their required inputs, and a separate set covers a missing input. An invented required value is an argument error in every arm. Reruns never replace results, and each ranking source is scored separately.

How this plan applies it:

- **Test exception, by name.** The owner allowed `decodingBias` and the one assertion that calls it in `hooksAreInertWithoutFittedWeights` to be removed, because the spec dropped the feature. The rest of that test stays. This is not a precedent for any other test.
- **Weights are unfitted.** No fitting set is written. `discover` ranks with local embeddings only. The config marks the weights `unfitted`, every report says so, and every reading names the embedding model. Weights get fitted later, on real outcome logs.
- **Case sets.** `Suites/OrchestratorAgent` is v1 and stays untouched. `Suites/OrchestratorAgentV2` is the reference from now on, with `Suites/OrchestratorAgentMissingInput` beside it. v1 is reported for comparison only.
- **Leftover in the new spec, not edited.** Resolved decision 17 still says "model probabilities as the primary signal", which contradicts decision 20. The plan follows decision 20.

## Spec changes, Dec 23

The owner replaced the product spec again and sent instructions for Stages 2 to 4 (verbatim in [standing-rules.md](standing-rules.md)). What changed in the spec:

- **The first version ships without ranking sources.** There is no selection call, no provider log-probabilities, no fitted weights, and no disagreement retry. `discover` stays as built, ordered by plain embedding similarity. Selection comes from the index, look before invoke, and the hot set.
- **Resolved decision 17** no longer says "model probabilities as the primary signal". That was the leftover recorded on Dec 21.
- **New resolved decision 21** records the first point.

How this plan applies it, and the decisions that came with it. Where an older section of this plan disagrees, this section is current:

- **Signals.** No weights are fitted, no cloud signal provider is built, and no signal is wired into behavior. `ModelSignalProvider` and the readings stay as they are.
- **No local chat model runs on this Mac, in any stage.** The local lane, the probe replay, the local arm baselines, and the local router reference are deferred until the owner says otherwise, and every gate that needs them reads PARTIAL. No model is downloaded. The one exception is the small embedding model `discover` uses.
- **Stage 2 starts with Stage 1 at PARTIAL.** Stages 2, 3, and 4 run in order without a review between them. Work stops after the Stage 4 report.
- **Margin.** `marginAbsolute` stays at 0.05 as the target. The detection limit is reported beside every gap and does not replace it.
- **Labels v3.** Additive to v2. They accept equivalent capabilities per case, and they accept two assumptions (the city from the system time zone, and the working folder) only when the reply states them. v2 and v3 are reported side by side. Missing-input rows get four outcomes: asked, assumed and stated, assumed silently, invented.
- **Spend.** The cap is $75 and the notice $60. `summary.md` says when spend passes $40 and $60. Runs are cut from 3 to 2 before any case is cut.
- **Router mode.** Changed Dec 25: work stops if the byte-level tests fail, or if a live suite drops by more than the tolerance. A rise is reported and does not stop work.

## Decisions, Dec 27

The owner's note after the Stage 4 report is verbatim in [standing-rules.md](standing-rules.md). Where an older section of this plan disagrees, this section is current:

- **CI.** Its state is checked after every push and goes into every report. The compile fix on Stage 2 is a named exception to rerunning the cloud matrix.
- **Hot set.** The first version ships with one. Evals keep the fixed rule. In the product, entries are promoted by use, and only at an idle rebuild. The numbers are provisional.
- **Labels v4.** Additive to v2 and v3, and all three are reported side by side. Research done with native web tools counts when the reply answers the request. Cases that need several sources are tagged, and delegation is still expected there. An assumed value named in the reply counts as stated.
- **Recall target, provisional.** No unrecoverable fact, as a hard requirement, and recall within 3 points of the unfolded arm at realistic window sizes. Stage 4 does not meet it.
- **History budgets.** The 32,000-token ceiling stays provisional. Only one window size had been run, so there was nothing to choose from.
- **Idle passes** start at a lower mark, provisionally 60% of the budget.
- **Waits during use.** A wait of minutes is not acceptable. The fix is a proposal only ([proposals.md](proposals.md)), and nothing is built.
- **Declined cards.** The host refuses the same change again within a turn. Across turns the rate is reported and nothing changes.
- **Template credit.** History keeps the template as the source and also records who asked and in which thread.
- **Workflows in the configuration history:** yes in principle, as a proposal only ([proposals.md](proposals.md)).
- **The hostile-input cases stay skipped.**
- **Stage 5 is not started.** The run stops after `reports/stage-4-followup.md`.

## Decisions, Dec 28

The owner's note after the first follow-up is verbatim in [standing-rules.md](standing-rules.md). Where an older section of this plan disagrees, this section is current:

- **Fold recall.** Summaries attach from a similarity of 0.40, one change only, measured once on three new conversations.
- **The reminder** on attached summaries was tested against an arm without it. It showed no gain by the rule fixed before the run, so it is removed.
- **Router raw-text bug.** Not fixed in this stack. It is [#3921](https://github.com/osaurus-ai/osaurus/issues/3921).
- **The unreliable test on Stage 3** is accepted red. The four are listed in [#3922](https://github.com/osaurus-ai/osaurus/issues/3922).
- **The older auto-approve switch** is compiled out of release builds in a separate draft PR against `main`, [#3923](https://github.com/osaurus-ai/osaurus/pull/3923).
- **Background fold pass.** Built. Preparing starts at 70% (provisional), a pass is applied only between turns, and a message pauses it.
- **Workflow switches** belong in the configuration history. It is still a proposal, and nothing is built.
- **Lanes keep the Mac awake** and refuse to start on battery.
- **Stage 5 is not started.** The run stops after `reports/stage-4-followup-2.md`.

## Spec decision 22 and the finish, Dec 28

The owner's note is verbatim in [standing-rules.md](standing-rules.md). Where an older section of this plan or the spec disagrees, this section is current.

**Spec decision 22: agent mode ships as a beta.**

- One flag in Settings, labeled Beta, off by default for every user and every model.
- No onboarding changes, and no default that depends on the model. This replaces spec decisions 2 and 8, and the onboarding lines under "Modes" and "Starter team", for the first version.
- Router mode stays byte-identical. The router byte tests pass at every push.

The owner updated the spec the same way. That copy is not in the repository yet: the newest one found on this Mac is from Dec 23 and has no decision 22, so the spec file here is unchanged.

**Beta limits.**

- The Orchestrator gets no Mail, Messages, or Shortcuts tools in agent mode. This replaces spec decision 10 for those three.
- Every configuration change shows the approval card, and nothing can turn that off.
- The hostile-input cases stay skipped for now. They run before the Beta label comes off, and the beta limits stay until then (owner, Dec 29).

**Folds.**

- The pieces of one topic are joined into a single fold when a pass is applied, so a topic has one fold and one stub. This moves the merging of stubs from the idle rebuild (KV contract, rule 10) into the pass. The pass still invalidates the cache once, but from the topic's first turn.
- Background calls stay at 1,000 tokens. One soak, reported whatever it shows.
- The reminder stays removed.
- Fold passes wait while the chosen model's provider isn't connected. They never run on a model that only stands in for it (owner, Dec 29).
- Late recall of 34/40 is accepted for the beta as a known limit (owner, Dec 29).

**Also decided Dec 29:** memory stays shared between the modes, as the spec says. Screenshots stay out of the repository and the PRs.

**Stage 5 is built** and reads PARTIAL. See [reports/stage-5.md](reports/stage-5.md). Older lines in this plan that say it is not started are out of date.

## Run rules (summary of standing-rules.md)

The verbatim text is in [standing-rules.md](standing-rules.md). This is how the plan applies it.

- **Build forward.** Gates are recorded, never treated as passed. Stage 5 is not started.
- **Branches.** One branch and one draft PR per stage, stacked:
  - `agent-mode/stage-0` is based on `origin/main`
  - `agent-mode/stage-N` is based on `agent-mode/stage-(N-1)`
  - Each PR targets the previous stage's branch, and Stage 0's PR targets `main`.
  - Branches have no upstream set to `main`, and every push names its branch explicitly (`git push -u origin agent-mode/stage-N`).
  - Never merge, never push to `main` or a release branch, never force-push, never delete a branch.
- **Provisional values.** An undecided threshold, margin, or budget takes the spec's illustrative value, for example the 80% high-water and 50% low-water marks. If the spec gives no value, the value is marked provisional with a written basis. The value lives in a config file with `"provisional": true` and a `source` note, never as a literal in code.
- **Signals.** The local lane measures readings through the vmlx-swift probes; the cloud lane's readings are `.missing`. No reading changes behavior, and no threshold is chosen. The gateway ships only its mechanics: index, discover, describe, invoke, and hot set scaffolding. Nothing heuristic stands in for a signal.
- **Dev set only.** Every score is labeled "dev set". No held-out case is read or created. The held-out runner mode is built, but it's tested only against a synthetic temp directory inside unit tests.
- **Isolation.** Agent-mode evals run against a throwaway Osaurus config root and inside the sandbox. They never read or write the user's real config, files, or apps. The isolation section below enforces this, and its write-outside-root test is a stop condition.
- **No real usage data.** The user's usage logs are never read, and no real conversation is ever sent to a cloud model. The dev set contains only cases written by the coding agent. The script that builds cases from logged usage is skipped, and that skip is recorded.
- **Stop conditions.**
  - The isolation test, or its write-outside-root test, fails: stop all work and write down why.
  - Router-mode results for `Orchestrator`, `AgentLoop`, or `AgentLoopFrontier` drop by more than the tolerance, or a byte-level router test fails: stop and report. Report a rise without stopping (owner, Dec 25).
  - `NEARAI_API_KEY` is missing: skip the cloud lane.
  - The cloud spend cap is reached: stop cloud runs and continue locally.
  - A step needs the user's real config, Apple apps, credentials, or a decision: skip it, record it, and continue.
- **Forbidden.**
  - Any branch on message text.
  - Editing or deleting existing tests, weakening an assertion, or changing an eval case to make it pass.
  - Retrying a failing approach more than three times. After the third failure, record it and move on.
- **Reports.** `reports/stage-N-report.md` goes into each draft PR body and covers:
  - what was built
  - raw dev-set scores with denominators
  - the source commit, the vmlx pin, the model bundle, and its generation defaults
  - what is provisional
  - what was skipped, and why
  - questions for the user

  `reports/summary.md` lists, in order, what the user must decide or supply before any gate can count.

### Isolation

Rule: agent-mode evals run against a throwaway Osaurus config root and inside the sandbox, and they never read or write the user's real config, files, or apps. The isolation code is written in Stage 0, before any agent-mode eval runs. Every agent-mode eval run is wrapped in it, and the write-outside-root test also runs at the end of every stage. If the write-outside-root test fails, all work stops and the reason goes into the current stage report.

Today's eval isolation isn't enough for this rule. `EvalBootstrap` (`Packages/OsaurusEvals/Sources/OsaurusEvalsKit/EvalBootstrap.swift`, around lines 144-410) does create a throwaway `osaurus-evals-<uuid>` root. But `seedHostSnapshots` then reads the real root: it copies real config files into the throwaway root (`chat.json`, `sandbox.json`, and others) and symlinks the real `Tools/`, `cache/`, and sandbox `container/` directories. So agent-mode evals need a stricter mode.

1. **Unseeded throwaway root.**
   - Agent-mode evals use a new strict bootstrap. It creates the throwaway root and skips `seedHostSnapshots` entirely. There are no copies of real config files and no symlinks into `~/.osaurus`.
   - Every setting a case needs (chat model, sandbox, agent config) is written fresh into the root from the case's fixtures.
   - The run refuses to start if `OsaurusPaths.root()` is `~/.osaurus` or any Instance root. It also refuses if `OSAURUS_DISABLE_KEYCHAIN_FOR_TESTS=1` isn't set.
2. **Inside the sandbox: the eval process.**
   - The agent-mode eval process runs under a macOS sandbox profile (`sandbox-exec`).
   - The profile denies all file writes except to the throwaway root. It denies reads of `~/.osaurus`, Instance roots, and the user's home content, such as Documents, Desktop, Downloads, and the Mail and Messages data. It also denies sending Apple events to other apps.
   - Reads are allowed only for system frameworks, the built eval binary, and the model weights directory (see 5).
   - Reports and transcripts are written inside the root. The parent shell copies them out to `build/agent-mode-evals/` after the sandboxed process exits.
3. **Inside the sandbox: the Orchestrator's work.**
   - Direct work goes through the Osaurus sandbox VM tools only. The VM container is provisioned fresh inside the throwaway root, never from the real `container/`.
   - The resolved schema has no host folder tools (`file_*`, `shell_run`), no host working folder, and no Apple app, browser, or computer-use tools.
   - Each case asserts this from the resolved schema.
   - If a fresh container can't be provisioned inside the root, sandbox-dependent cases are skipped and recorded. They don't fall back to the real container.
4. **Write-outside-root test (stop condition).** A test fails if any eval writes outside the throwaway root.
   - **Guard proof.** A canary case deliberately attempts a write outside the root. The test asserts the write is denied, the denial is detected, and the run reports a failure. This shows the guard actually fires.
   - **Per run.** Every agent-mode eval run goes through `scripts/agent-mode/run-isolated.sh`, which takes a metadata fingerprint (path, type, size, and modification time, never contents) before and after the run and compares them. The watched set:
     - `~/.osaurus` (except the top-level `container/`, which the Osaurus VM service writes on its own)
     - Instance roots (`~/.osaurus-instances`, `~/.osaurus-spaces`)
     - all of `~/Library/WebKit` and `~/Library/HTTPStorages` (added after the Stage 0 stop, at the user's request)
     - all of the model weights directory (`OSU_MODELS_DIR`)
     - every entry whose name contains `osaurus-evals`, `osaurus-agent-mode`, or `agent-mode-isolation` in `~/Library/Preferences`, `~/Library/Application Support`, `~/Library/Caches`, `~/Library/Containers`, `~/Library/Group Containers`, `~/Library/Saved Application State`, `~/Library/Cookies`, `~/Library/Logs`, the home folder, and `/private/tmp` (other than the run directory itself), one level deep; and in the per-user Darwin temp and cache folders, two levels deep. This includes the eval binary's own defaults domain, `osaurus-evals.plist`.

     WebKit and HTTPStorages are shared with every other app. After the hourly Contacts sync stopped the first smoke pass, the user set the rule for those two folders: any created or removed entry fails, any change to a path containing an eval name anywhere (`osaurus-evals`, `osaurus-agent-mode`, `agent-mode-isolation`) fails, and changes by other apps to their own existing entries are recorded under `recorded_other_apps` without failing. `isolation_fingerprint.py selftest` pins this, and `test-isolation.sh` runs it.

     The profile also denies the eval any connection to `cfprefsd`, the keychain daemon (`com.apple.securityd.*`, `SecurityServer`, `secd`), Launch Services writes, the pasteboard, every `ai.osaurus*` service, and the Apple-app data services (`CalendarAgent`, `calaccessd`, `remindd`, `contactsd*`, `AddressBook.*`) and `tccd`, because those daemons read or write on the caller's behalf outside the process sandbox. Apple events are denied outright. The probe proves each listed service is unreachable from inside the sandbox, and `test-isolation.sh` proves, unsandboxed, that every name on the probe's list exists, so an unreachable result can't come from a misspelled name.
   - **How a run fails.** Any difference in the watched set fails the test, and all work stops. One exception: a change under `~/.osaurus` while the Osaurus app is running is recorded but does not fail the test, because the app writes there itself and the profile already denies the eval every read and write of that folder. The wrapper records whether the app was running, and every report says so.
   - **No Osaurus app during a run.** A running Osaurus app writes its own Instance data, which the strict Instance-roots group can't tell apart from the eval's (the third Stage 0 stop). The user chose to quit Osaurus during runs: the wrapper refuses to start (exit 92) while any process runs from an Osaurus app bundle, and a watcher logs to `app-watch.log` any that start between the two fingerprints. The check itself is unchanged.
   - **No eval-named paths from side work.** While a run is in flight, nothing else may create a path whose name contains an eval marker (`osaurus-evals`, `osaurus-agent-mode`, `agent-mode-isolation`) under `~` or `/private/tmp`, because the fingerprint would count it against the run. Side builds use a scratch path under the repository's `build/` folder (`build/evals-test-scratch`). One test build was started at `/tmp/osaurus-evals-test-build` during the pin smoke and its folder removed within a minute, but SwiftPM had already left lock files named after the scratch path in the per-user temp folder, and the check failed on them (stage-0 report, fourth stop). A side build's scratch path must not contain a marker anywhere, because SwiftPM copies it into lock-file names outside the repository. The wrapper scripts aren't edited while a run executes them either, because bash reads a running script from its file. One edit to the cloud-only ledger line of `run-isolated.sh` landed during the pin smoke, after the point bash had reached, so the local run read valid script.
   - **Denial log (dropped).** The plan first also required zero write denials in the sandbox denial log. Three attempts (default logging, `with message`, and `(debug deny)`) produced no `sandbox-exec` denial entries in the unified log, so that check was dropped under the three-retry rule. Denials are instead proven directly. The probe (`osaurus-evals isolation-probe`) runs inside the sandbox and asserts that each forbidden operation returns `EPERM` and leaves nothing behind. The operations are a write outside the root, reads of `~/.osaurus` and `~/Documents`, a preferences write, and a loopback connection.
   - **Detection control.** The same canary write is also run unsandboxed, and the fingerprint compare must flag it. This proves the fingerprint can see a write it is meant to catch.
5. **Model weights.** The user allowed the local lane to read downloaded weights, read-only, through `OSU_MODELS_DIR`. The probe proves a read of that folder succeeds and a write into it is refused with `EPERM` and leaves nothing behind, and the fingerprint watches the folder in full.
6. **Cases that reach WebKit, computer use, or Apple apps are skipped.** System services do that work outside the eval's sandbox, so under strict isolation these cases are tagged in `Packages/OsaurusEvals/Config/strict-isolation-exclusions.json` (tags `webkit`, `computer-use`, `apple-apps`), the runner reports them as `skipped` with the tag and reason, and they stay in every denominator. The cases themselves are not edited. `EvalStrictIsolationExclusionTests` scans every suite structurally (lane, enabled tools, workflow routes, Apple-app tool prefixes, seeded teammates) and fails if a case that reaches one of those surfaces is untagged. A strict run without the list refuses to start. A misrouted model in a case that isn't tagged would still trip the write check and stop the run. A separate macOS user or VM comes later, before hostile-input stress.
7. **The run root is its own volume.** Foundation stages every atomic write in an item-replacement folder. For a file on the boot data volume, that folder is the per-user temp folder (`$DARWIN_USER_TEMP_DIR/TemporaryItems`), whatever `TMPDIR` says, so under the sandbox every atomic save failed with `EPERM`, including OsaurusCore's own config saves. The wrapper therefore mounts a sparse APFS image as the run root, and staging lands in the image's own `.TemporaryItems`. No source changes, and nothing outside strict isolation behaves differently. The fingerprints bracket the mount and live outside what the eval can write. The probe proves atomic writes succeed and stage inside the root.
8. **Node only.** `PATH` gains one run-root folder that holds a single `node` symlink (Homebrew's Node, resolved). Reads and execution outside the home folder were already allowed, and nothing about writes changes. The probe proves Node runs and that its write outside the root is refused with `EPERM`. `OSAURUS_JS_HOST_PATH` and `OSAURUS_MLX_METALLIB` pass through to the eval when set.
9. **Smoke pass before any long run.** `scripts/agent-mode/smoke.sh cloud|local` runs one case per (suite, domain) under the isolation check, the cloud lane one isolated process per suite and the local lane one process for all suites. The result goes to the user before any long run starts.

### Router-unchanged check (separate from isolation)

This check enforces the stop condition "If the existing Orchestrator, AgentLoop, or AgentLoopFrontier results change in router mode, stop and report." Since Dec 25 the owner reads that as a failed byte-level test or a drop beyond the tolerance; a rise is reported without stopping.

1. **Router byte identity.** With the mode unset or `.router`, a fixed set of fixtures produces the same bytes as `origin/main` for:
   - the composed system prompt
   - the resolved tool schema
   - the outbound message array

   Golden files are captured on `origin/main` before any source change.
2. **Toggle check.** Switching to `.agent` and back to `.router` leaves router output identical to step 1.
3. **Suite results.** `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier` are run at the end of each stage and compared to the `origin/main` reference.
   - The reference and every later run both use the strict, unseeded bootstrap, so this check never reads the user's real config either.
   - Cases that skip under strict isolation are listed. Because they skip on both sides, the comparison stays like-for-like.

## Starting point (what the code does today)

- The Orchestrator is `Agent.defaultId`. `resolveTools` hard-limits it to five routing tools ([SystemPromptComposer.swift](../../../Packages/OsaurusCore/Services/Chat/SystemPromptComposer.swift), lines 3089-3121). Its prompt comes from [DefaultAgentSystemPromptBuilder.swift](../../../Packages/OsaurusCore/Services/Chat/DefaultAgentSystemPromptBuilder.swift).
- Its context comes from [OrchestratorContextPolicy.swift](../../../Packages/OsaurusCore/Services/Chat/OrchestratorContextPolicy.swift): the last three exchanges, under 8k tokens, never compacted. A session-state block is also frozen onto each user turn.
- Custom agents already run the full `AgentToolLoop`: files, shell, sandbox, web, time, `calculate`, and `ContextCompactionService`.
- The Configurator owns `osaurus_inspect`, `osaurus_help`, `osaurus_config`, `osaurus_import`, and `ConfigApprovalQueue`.
- OsaurusEvals has an `orchestrator` domain with 30 cases, which runs through `DefaultAgentConfigurationEvaluator`, and `agent_loop` suites. Both auto-approve tool prompts. What's missing:
  - a development and held-out split
  - a per-turn share of the prompt served from cache in reports (`AgentLoopTranscript.providerCachedInputTokens` exists, but nothing carries it into the report)
  - scripted clarify answers or declined approvals for the Orchestrator
- No logprobs reach Osaurus today. Local generation goes through the pinned `vmlx-swift` package. `RequestValidator` rejects `logprobs` on the HTTP API.

```mermaid
flowchart LR
  S0["Stage 0: harness, data, baselines"] --> S1["Stage 1: gateway mechanics"]
  S1 --> S2["Stage 2: agent behavior"]
  S2 --> S3["Stage 3: folds and KV contract"]
  S3 --> S4["Stage 4: stress"]
  S4 -.->|"not started in this run"| S5["Stage 5: UI"]
  Hook["vmlx-swift hook, teammate"] -.->|"plugs into ModelSignalProvider"| S1
```

## Conflicts with the existing code (reported, not forced)

1. **Tool restrictions.** The Orchestrator never receives configure tools, folder tools, or Apple apps (`SystemPromptComposer.swift`, lines 3114-3120). Agent mode gets its own branch, and the router branch is left alone.
2. **Brief overwrite.** `Handoff.fromToolArguments` replaces `user_message` with the user's verbatim request ([HandoffContracts.swift](../../../Packages/OsaurusCore/Tools/Handoff/HandoffContracts.swift), lines 178-212). Agent mode delegates through the custom-agent `delegate` path, which keeps the model's brief.
3. **Schema growth.** `capabilities` and `capabilities_load` grow the schema mid-session (`ChatView.swift`, around line 8464). That breaks both the fixed schema and the KV contract. In agent mode the gateway replaces them.
4. **Session-state block.** It's rewritten after every settled turn and ships on the latest message. Agent mode drops it.
5. **Memory episodes.** Memory writes one episode per session flush (`MemoryService.swift`, lines 755-830). The spec wants one per fold, which Stage 3 handles.
6. **Feature flag.** The app has no product feature-flag framework. The flag becomes a stored mode field.
7. **Provenance.** The spec assumes every object records its creator, creation date, the thread that created it, and the reason for each change. `osaurus_config` has history and revert, but those fields haven't been checked. Stage 2 checks them under spec decision 16.
8. **Eval seeding reads real config.** `EvalBootstrap.seedHostSnapshots` copies real config files and symlinks the real `Tools/`, `cache/`, and `container/` directories into every eval root. Agent-mode evals and the router-unchanged runs use a new strict bootstrap that skips seeding. The existing default stays as it is for every other suite.

## Conflicts with the spec (recorded, the spec is not edited)

1. **The Stage 0 gate can't be met in this run.** The spec's Stage 0 builds the held-out set, and its gate requires the held-out runner. The standing rules forbid reading or creating held-out cases, and the standing rules win. So the runner mode is built, but its gate is recorded as not evaluated.
2. **Stage 0 instrumentation.** The spec says Stage 0 exposes model probabilities to the harness. The fields and the interface exist, but every value is `.missing` until the vmlx-swift hook ships.
3. **Stages don't wait for gates.** The spec says a stage starts only after the previous one passes. The standing rules say build forward and record results. Every result from Stage 1 on is therefore provisional, because its predecessor's gate was not met.
4. **Case sources.** The spec wants cases drawn from real logged usage on the developer's machine. The user ruled that out:
   - The script is skipped and recorded as skipped.
   - The usage logs are not read.
   - No real conversation goes to a cloud model.

   The dev set contains only cases written by the coding agent. That model may also be the one under test, which the spec's "a model other than the one under test" rule doesn't allow, so every report notes it. The spec's hand-review sample is left for the user.
5. **Cloud lane.** The spec requires confirming the model and its price before the first run, and it names "currently a 31B". NEAR AI's public model list has no 31B model. The closest published match to the local lane is `nearai/Qwen/Qwen3.8-27B`, the same base as the local `Qwen3.8-27B-JANGH2` bundle, so the cloud lane uses it. That choice is provisional and needs the user's confirmation under spec open decision 2. The price comes from NEAR AI's public listing, and the input-token spend cap is a provisional value in `Packages/OsaurusEvals/Config/agent-mode.json`. No judge API key is present, so judge-graded rows fall back to self-judging, and every report says so.
6. **Constrained arguments in Stage 1.** These need vmlx-swift Part 3. Until it lands, the gateway validates arguments against the capability's contract after generation and returns a typed error. That validation measures argument errors. It isn't constrained decoding, and it isn't reported as such.
7. **Host unpacking in Stage 3.** The spec's first decision provider uses the existing embedding recall plus probability signals. The signals are missing, so it uses embedding recall alone, with its threshold kept as a provisional config value. No lexical rule is used.
8. **Settings visibility.** The spec puts the notes file and the hot set in Settings. That's UI, so Stage 5, and it isn't built here.
9. **AGENTS.md live proof.** The repository requires live Release-app UI proof for agent-loop changes. This run is headless, and the mode is off by default, so every stage PR reports live proof as `BLOCKED (Stage 5, headless-only run)` and never claims fixed or proven.

## Stage 0: harness, data, instrumentation, baselines

### 0.0 Before any source change

- Build the isolation pieces first:
  - the strict unseeded bootstrap
  - the `sandbox-exec` profile and wrapper
  - the fingerprint
  - the write-outside-root test, including the canary that proves the guard fires
- Capture the router-unchanged golden files on `origin/main`.
- Run `Orchestrator`, `AgentLoop`, and `AgentLoopFrontier` on the local model as the router reference. Record the commit, vmlx pin, model bundle, scores, and denominators.

### 0.1 Mode flag (no UI)

- Add `enum OrchestratorMode { router, agent }` to `DefaultAgentConfiguration`. A missing key decodes as `.router`, so existing users stay on router mode.
- Leave it out of the UI and `SettingsSearchIndex` until Stage 5.
- Add an eval fixture, `orchestratorMode`, to pin the mode.

### 0.2 Headless agent mode, "native-all" variant

This variant is both the second baseline and the starting point for Stage 1.

- **Tools.** For `Agent.defaultId` in agent mode, `resolveTools` returns the custom-agent tool set, `osaurus_inspect`, `osaurus_help`, `osaurus_config`, `osaurus_import`, the custom-agent `delegate` branch of `run_workflow`, and `clarify`. It leaves out `status`, the handoff tools, and `capabilities_load`.
  - As built, it also leaves out `capabilities` and `capabilities_discover`, so the schema can't grow mid-conversation. Every dynamic tool the agent is granted is native from turn 1, and later turns keep the turn-1 set (the frozen baseline). That is what "every capability exposed as a native tool" means for this baseline.
  - Role checks in compose read `AgentConfigSnapshot.isRouterOrchestrator` and `isOrchestratorAgent` instead of `agentId == Agent.defaultId`. In router mode the two are identical, and the router goldens prove it. Execution-time gates (`ConfigurationToolBase`, `run_workflow`, `viaHandoff`) read `DefaultAgentConfigurationStore.currentOrchestratorMode`.
  - The eval fixture `orchestratorMode` pins the mode for `default_agent` and `orchestrator` cases and restores it afterwards.
  - The other `ChatView` Orchestrator checks (beyond the context policy and the state block) belong to the UI and wait for Stage 5.
- **Prompt.** A new `OrchestratorAgentPromptBuilder` orders the prompt: identity and voice (under 100 tokens), then persona, then rules. It has no Team section, and it's memoized.
- **Context.** `usesOrchestratorContextPolicy` returns false in agent mode, so custom-agent compaction applies until Stage 3. No session-state block is attached.
- **Router.** The router code path doesn't change. The router-unchanged check guards it.
- **Eval placement.** In agent-mode evals, direct work uses the sandbox VM tools only. There's no host working folder and no Apple app, browser, or computer-use tools, as the isolation section requires.

### 0.3 Signal interface, mirroring vmlx-swift Parts 1 and 2

```swift
enum SignalReading<Value: Sendable & Codable>: Sendable, Codable {
    case measured(Value)
    case missing(reason: String)
}

enum SignalTokenClass: Hashable, Sendable, Codable { case toolCallStart, reasoningStart, endOfTurn }
enum SignalChoiceSlot: Hashable, Sendable, Codable { case continuation, toolArgument(tool: String, argument: String) }

protocol ModelSignalProvider: Sendable {
    func probeNextToken(_ prompt: SignalPrompt, topK: Int, classes: [SignalTokenClass]) async -> SignalReading<NextTokenSignal>
    func probeChoice(_ prompt: SignalPrompt, candidates: [String], slot: SignalChoiceSlot) async -> SignalReading<ChoiceSignal>
}
```

- `SignalPrompt` is the same prepared request an ordinary turn would send: messages, tools, and the cache chain id.
- `NextTokenSignal` and `ChoiceSignal` carry the source fields from the hook spec: model id, quantization, and raw-logit origin.
- Two implementations. The vmlx-swift probes (Parts 1 and 2) are on `main` as of PRs 3827 and 3828; Parts 3 and 4 are not.
  - `LocalProbeModelSignalProvider` (local lane only) runs `probeNextToken` and `probeChoice` on the request the turn would send: the same `prepareInput` rendering, the resident engine, the turn's cache chain id, KV mode, and prefill step. It holds the exclusive decision GPU gate, takes the solo lease when the engine runs solo, and never loads a model. It asks for the model's native non-reasoning mode and sets `rejectActiveReasoningEnvelope`.
  - `UnavailableModelSignalProvider` (cloud lane) always returns `.missing` with the lane's reason.
- Each class log-probability is its own reading. A class is `.missing` when it resolved to no token, when any resolved token is only a piece of a published marker (`"inexact class"`), or when a token is not a marker the model's parsers publish. The published markers are the tool-call parser's `startTag` and aliases and the reasoning parser's `startTag` and aliases; no marker table is copied from the engine.
- Typed engine errors, a prompt that opens a reasoning envelope, and non-finite values map to `.missing` with the reason. Nothing falls back silently, and no signal changes behavior until a later stage wires it in.
- **Probe cache warming.** A probe on a cold prompt stores the prompt's N-1 prefix, which the next probe or turn on that prompt then reuses. Every reading records its prompt tokens, cache-hit tokens, prefill tokens, and the engine's disk-store count across the probe. Arm comparisons of cache share are made only between arms with probes on in both; otherwise probe-induced warming is reported separately.

### 0.3a Signal replay (dev set, local lane)

- `osaurus-evals signal-replay` replays every OrchestratorAgent dev case against each catalog size, in two framings from the provisional `Packages/OsaurusEvals/Fixtures/SignalReplay/framing.json`:
  - `gateway`: the catalog as a one-line-per-entry index in the system prompt behind one `capability` tool. It runs the next-token probe, and the choice probe over every catalog name at the tool's `name` argument.
  - `nativeAll`: every catalog entry as its own native tool. It runs only the next-token probe, because the choice probe scores argument values, not tool names.
- `scripts/agent-mode/signal_replay_report.py` reports:
  - test 1 (call probability): score distributions per label, every ROC point, and the AUC with a bootstrap interval, per framing, catalog, and tag
  - test 2 (name distribution): top-1 and top-3 rates, per catalog and tag
  - probe latency, forward steps, and cache use, with the first probe of each run apart
- No threshold is chosen. A missing reading is counted with its reason, never as zero.
- Stage 1 reruns the replay on the real agent-mode prompt and capability tool.

### 0.4 Instrumentation

`EvalCaseTelemetry` gains `turns: [EvalTurnTelemetry]?`. Each turn records:

- prompt tokens, cached tokens, and the share of the prompt served from cache (local reads `cachedInputTokenCount`; cloud reads `usage.prompt_tokens_details.cached_tokens`)
- completion tokens, time to first token, and latency
- the tool calls made
- `nextToken` and `choice` as `SignalReading` values, and whether probes ran on that turn, so cache share is compared only between arms with matching probe settings
- a SHA-256 of the rendered request, plus `extendsPrevious`

Aggregates count missing signals explicitly, and a missing signal never counts as zero or as a pass.

### 0.5 Cases and catalogs (dev set only)

- **Source.** Every case is written by the coding agent. The usage-log script is skipped and recorded as skipped, and no real conversation is read or sent anywhere.
- **Suite.** `Packages/OsaurusEvals/Suites/OrchestratorAgent/` uses `domain: "orchestrator_agent"`. Each case has:
  - a conversation
  - a `catalog` reference
  - `expect.capability`, either a capability name or `"none"`
  - a tag: `plain`, `paraphrase`, `trap`, or `lang:<code>`, covering at least two languages other than English
- **Catalogs.** Small (about 10), medium (about 50), and large (several hundred) catalogs go under `Packages/OsaurusEvals/Fixtures/Catalogs/`. The larger ones include near-duplicates.
- **Held-out mode.** The `--heldout` flag reads `OSAURUS_EVALS_HELDOUT_DIR` and emits aggregates only. It's tested only on a synthetic temp directory, and no real held-out cases exist in this run.
- **Scripted inputs.** The harness supplies clarify replies, approve and decline decisions, and simulated idle gaps.

### 0.6 Scoring and baselines

- **Scorer.** It reports five metrics per model: missed use, unneeded use, wrong capability, argument error, and calibration. Calibration stays `missing` until the hook is pinned.
- **Arms.** Two arms, each run three times:
  - `router`: today's Orchestrator, with its route tools mapped to the case labels
  - `native-all`: the Stage 0 agent-mode variant
- **Reproducibility tolerance.** The value lives in `Packages/OsaurusEvals/Config/agent-mode.json` and is marked provisional. The spec gives no number.
- **Arm runner (built).** `osaurus-evals arm-run` runs each case's conversation through the headless Orchestrator evaluator, one row per (arm, catalog, run, case), in that order.
  - `router` never sees the catalog. Any route call (`run_workflow`, `configurator_handoff`, `architect_handoff`) counts as use. The capability is identified only when the `run_workflow` workflow argument names a catalog entry; otherwise the row is "used, unidentified" and is reported apart from wrong capability.
  - `native-all` installs the catalog as stub native tools, which return `done`, and switches the stored mode to agent for the arm. The stored configuration is restored and the stubs removed afterwards, including on error. Arguments are checked against the entry's schema: required keys, undeclared keys, and types.
  - The iteration budget per case is `baselines.armMaxIterations` in the config file (provisional).
  - Probes don't run in the arm runner yet, so every turn records `probesRan: false`, and cache share is compared only between probe-matched arms. Time to first token isn't measured on headless steps and stays empty.
  - `--heldout` reads `OSAURUS_EVALS_HELDOUT_DIR`, keeps rows in memory, writes only `AgentModeAggregate` counts, and prints progress lines without case ids.
- **Makefile lanes (built).** `evals-agent-mode-dev`, `evals-agent-mode-heldout`, and `evals-agent-mode-baselines`, all through `scripts/agent-mode/lane.sh` under the isolation wrapper. Only one lane runs at a time: a second refuses to start while `build/agent-mode/lane.lock` exists. The held-out folder must sit under the repository, which the sandbox can read. The baselines lane runs the router reference suites (Orchestrator, AgentLoop, AgentLoopFrontier) with `runsPerArm` repeats, each in its own isolated process, then the dev arms, and writes a manifest with the source and vmlx pins.
- **Smoke.** Both lanes run one isolated process per suite, so a watchdog-terminated case ends only its own suite (stage-0 report, fourth stop).
- **Cloud.** It runs only under the conditions in the run rules, with an input-token spend cap from the same config file and prompt caching left on.

## Stages 1 to 4

- **Stage 1, gateway mechanics.**
  - Build one `capability` tool with three actions, `discover`, `describe`, and `invoke`, over skills, scripts, workflows, agents, MCP servers, and plugins. The schema never grows.
  - Look before invoke: invoking a capability not yet described in this conversation returns its argument contract and does not run it.
  - `discover` takes the Orchestrator's own short description of the need. Local embeddings rank the results; the fitted weights are empty and marked `unfitted`.
  - Put a one-line-per-entry capability index in the system prompt, rebuilt only at an idle rebuild.
  - Give the hot set a config file that is empty and provisional, with the promote and demote paths applied only at an idle rebuild.
  - Record each ranking reading with its source and whether it was measured, estimated, or missing. `ModelSignalProvider` stays, and none of its signals is wired into behavior. The disagreement retry stays inert.
  - Validate arguments after generation, as described in spec conflict 6.
  - Dev-set comparison against `native-all` on the v2 cases, with built-in skills left out of both arms. The margin is provisional, and the gate is not evaluated because there is no held-out set.
  - The tolerance comes from measured run-to-run spread. Until the owner adopts it, a gap inside it reads "no detectable change at this sample size", never "passed".
- **Stage 2, agent behavior.** Added by the owner on Dec 23:
  - Fix the index race: the index is never built before skills load, and the app gets a rebuild path at idle, with a test that fails on the old behavior.
  - A small fixed hot set as a third arm, chosen from the catalog definition and not from which cases failed.
  - Multi-turn dev cases of 6 or more turns, scored per turn on the same five metrics.
  - Missing input as its own metric, with the four outcomes, in every arm.

  As planned before:
  - Direct work versus delegation, and briefs with goal, inputs, constraints, and expected output.
  - `osaurus_config` changes through the approval card, with scripted approve and decline.
  - Checks of provenance, history, and undo (code conflict 7).
  - A bounded notes file.
  - The Apple-app steps are skipped, because they need the user's Apple apps.
  - Run the acceptance checks headless on the dev set.
- **Stage 3, folds and the KV contract.** Added by the owner on Dec 23:
  - The byte-extension check is a deterministic test that needs no model. Cloud cache share is reported, not gated on.
  - Recall after at least two fold passes, including a question whose answer sits only inside a fold.
  - A silent-loss check: every stated decision and open item in the folded turns is recoverable from the stub or from `readFold`.

  As planned before:
  - `TopicFold` storage that holds pointers only.
  - Fold passes with a provisional 80% high-water and 50% low-water mark. The live-tail size and idle threshold are also provisional.
  - Deterministic stubs, `readFold`, host unpacking per spec conflict 7, and one memory episode per fold.
  - Fold-pass logging.
  - Report dev-set recall after folding and the byte-extension check on every turn between folds.
- **Stage 4, stress.**
  - Run the stress matrix on the cloud lane only (owner, Dec 23). The local rows are deferred, not waived, and read PARTIAL.
  - Record the soak and failure rows.
  - Every metric's tolerance is provisional and comes from the config file.

## Cloud-first from Dec 20 (owner decision)

Local resources are scarce, so the cloud lane does most of the work: the router-unchanged check (this branch and `main`, 3 trials each), then Stage 1 development and its arm runs. Local confirmation of every gate is **deferred, not waived**. The spec says a cloud pass is necessary but not sufficient, so until the local lane confirms a gate, it reads `PARTIAL`. The signal replay, the local arm baselines, and the local router reference wait for local time. The spend cap is $25, with the notice at $20.

**Cloud signals (spec open decision 8), checked Dec 20.** Three synthetic requests to NEAR AI's `chat/completions` for `Qwen/Qwen3.8-27B`, with `logprobs: true` and `top_logprobs: 5`, all returned per-token log-probabilities.

- With thinking on, the first token is reasoning text.
- With `chat_template_kwargs.enable_thinking: false` and one tool in the request, the first token was the whole `<tool_call>` marker at log-probability −0.0008, and the rest of the top five were text tokens.

So the next-token class reading is available on the cloud lane, but only as a top-k view. A class outside the top five has no exact value, so it would be `.missing` ("outside top-k"), never a bound or a guess. The choice reading (a normalized distribution over catalog names) needs forced scoring of each candidate, and the chat API doesn't offer that, so it stays `.missing` on the cloud lane. No cloud provider is built yet, and nothing changes until the owner decides whether to add one.

## Inputs still needed

- Whether the local lane may read downloaded model weights, read-only, through `OSU_MODELS_DIR`. If not, the local lane is blocked.
- A sandbox VM that can be provisioned fresh inside the throwaway root. Sandbox-dependent cases are skipped if it can't be.
- vmlx-swift hook Part 3 (constrained tool arguments). Parts 1 and 2 are pinned on `main`, and Part 4 is dropped.
- Spec open decisions 2 (the 27B line), 3 (budgets), and 8 (cloud signals).
- A held-out set built by someone other than the coding agent, stored outside the repository.
- A hand-review of a sample of the dev cases.
- The cloud model and its price.
