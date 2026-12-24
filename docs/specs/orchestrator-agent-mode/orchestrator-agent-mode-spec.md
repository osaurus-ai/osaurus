# Orchestrator agent mode and topic folds: spec

Dec 17, 2026 · @Terence

In agent mode, the Osaurus Orchestrator does work itself, keeps the Osaurus configuration in good order, and holds one continuous conversation that folds into topics. Router mode is the Orchestrator as it works today, and it does not change.

## Terms

| Term | Meaning |
| --- | --- |
| Agent mode | The Orchestrator as a full agent. The subject of this spec. |
| Router mode | The Orchestrator as it works today. |
| Fold | A compacted span of turns, shown to the user as an expandable topic. |
| Stub | The text that stands in for a fold in the prompt. |
| Live tail | The recent turns, sent verbatim. |
| Fold pass | One compaction run that creates or updates folds. |
| Idle rebuild | A re-render of the stable part of the prompt, done only while the user is away. |
| Gateway | The single tool through which the Orchestrator discovers and invokes installed capabilities. |
| Hot set | The most-used capabilities, promoted to native tools. |

## Problem

The Orchestrator is a router. It holds five tools (`status`, `configurator_handoff`, `architect_handoff`, `run_workflow`, `clarify`) and a prompt of seven routing rules. Five user-facing problems follow.

| Problem | Cause |
| --- | --- |
| No continuity | Context is the last three exchanges under 8k tokens. Older turns are dropped, not summarized. Workers receive the user’s message verbatim, with no conversation context. |
| Too much delegation | Delegation is the only action available. Time, arithmetic, and web lookups are routed too. |
| Configuration feels reactive | The Orchestrator cannot inspect Osaurus. Each request goes to a hidden agent with fresh context. |
| Workflow routing feels wrong | One tool covers workflows, agents, and helpers. The model cannot look inside a workflow before running it. Multi-step requests become workflow builds. |
| No personality | The prompt is routing rules. Results are presented as returned, so the user hears the worker’s voice. |

## Target behavior

In agent mode the Orchestrator is one agent in one continuous conversation.

- It does work itself: files, shell, sandbox, web, and Osaurus configuration.
- It delegates by choice, for fixed-scope work that benefits from limited context.
- It provisions Osaurus entirely through conversation, with user approval on changes.
- It leaves behind a configuration the user can open, understand, and correct.
- It speaks in one consistent voice, including when it reports another agent’s result.
- Its conversation does not end. Older parts fold into expandable topics during compaction.
- Its prompt is KV cache friendly: each request extends the previous one, except at a fold.

## Modes

Agent mode ships behind a feature flag. The user toggles between Router and Agent in Settings.

| Mode | Default for | Conversations | Behavior |
| --- | --- | --- | --- |
| Agent | A 27B-class or larger local model, or a cloud model | One continuous conversation that folds into topics | This spec |
| Router | Every other model | The existing chats, with manual threading | Exactly as today |

- **Default.** Onboarding sets the mode from the selected chat model. The user can change it there and later in Settings.
- **Explicit setting.** The mode does not change when the user switches models. Agent mode on a model below the 27B line shows a warning that results will be unreliable.
- **Separate conversations.** Each mode has its own bucket of conversations. Toggling shows the other bucket. Nothing is merged, imported, or deleted, and toggling back restores the previous view exactly.
- **Shared state.** Memory (identity, pinned facts, episodes, transcript search), agents, automations, workflows, and settings are shared by both modes.
- **Existing users.** A user who updates stays in router mode until they switch.
- **Rollout control.** Router mode is the zero-regression path while agent mode is proven.

### Starter team

- Seeding the starter team is an optional onboarding step. It is shown only when router mode is selected during onboarding.
- The starter team is not seeded in agent mode.
- Existing teams are never deleted or changed. Their chats, memory, permissions, and bindings to automations and workflow steps keep working.

## Agent mode tools

The Orchestrator uses the tool loop a custom agent has today, plus the configuration tools. The tool schema is a small fixed set. It does not grow as capabilities are added.

### Direct work

- Files, shell, and sandbox work in the chat’s working folder or sandbox.
- Web search, page extraction, time, and arithmetic.
- One gateway for everything else that is installed.

### Capabilities

The Orchestrator gains capabilities without gaining tools.

- **Catalog.** Skills, scripts, workflows, agents, MCP servers, and plugins sit behind the gateway. Skills are read, scripts are run through the shell, and workflows and agents are run by name.
- **Gateway.** The Orchestrator discovers a capability, receives its argument contract as a tool result, and invokes it by name. Both steps append to the context. Neither changes the tool schema.
- **Hot set.** The most-used capabilities are promoted into the fixed schema as native tools. Promotion and demotion happen only at an idle rebuild.
- **Index.** A one-line-per-entry index of what is installed sits in the system prompt and is refreshed at an idle rebuild. A capability installed mid-conversation is known from the result of the install.

### Configuration

- `osaurus_inspect` and `osaurus_help` are always available. They are read-only and need no approval.
- `osaurus_config` and the import tool are available directly. Every change is planned, shown on the existing approval card, and applied only after the user confirms.
- This covers routines (automations, watchers), running and creating workflows, installing MCP servers and skills, scripts, and sandbox provisioning.
- When inspection shows that a request needs something that is not set up, the Orchestrator offers the setup once.
- The hidden Configurator remains for the New Agent chat, onboarding, and router mode.

### Delegation

Delegation is one optional tool. It means hiring a specialist for a fixed-scope task with limited context.

- **When.** The task is self-contained and long (a coding job, deep research), parallel work helps, or another agent owns the tools or folder the task needs. A single tool call or short lookup is never delegated.
- **Brief.** The Orchestrator writes a complete standalone task: goal, inputs, constraints, and expected output. It does not pass the user’s message verbatim.
- **Result.** The result returns to the Orchestrator. It checks the result against the brief, dispatches again if there is a gap, and reports in its own voice.
- **Targets.** The Code, Research, Browser, and Computer helpers, and any agent in the catalog. The Files helper is not used in agent mode.
- **Model swaps.** On local models, a helper on a different model costs a model swap. A same-model helper is preferred unless the task needs another model.

### Workflows

- The Orchestrator can list installed workflows and inspect one before running it: its steps, its inputs, and what it touches.
- It runs an installed workflow when the request matches what the workflow does. It does multi-step work itself when none matches.
- It proposes saving work as a workflow only when the work is likely to recur or the user asks. The Architect is the tool that builds one.

### Agents

- Agents are not listed in a team section of the prompt. They are catalog entries, reachable through the gateway.
- The Orchestrator offers to create an agent when work must run unattended, on a schedule, in isolation, or under its own permissions. It does not create one for work it can do itself.

### Apple apps

The Orchestrator uses the Apple app tools directly. macOS permission belongs to the app, so only the Osaurus per-agent setting is involved.

| Apps | Access for the Orchestrator |
| --- | --- |
| Calendar, Reminders, Notes, Contacts, Maps, Music | Inherited from what the user has already enabled on any agent |
| Mail, Messages, Shortcuts | One confirmation card on first use, because these act on the user’s behalf |

## Configuration stewardship

The Orchestrator’s standing goal is a well-configured Osaurus. It does the work the user asks for, and it leaves behind a setup the user can open in the configuration UI, understand, and correct.

1. **Durable behavior lives in configuration, not in conversation.** Anything that should happen again becomes a named object: an agent, an automation, a workflow, an MCP server, a skill, or a script. A one-off task creates none.
2. **Nothing durable is hidden.** An object the Orchestrator creates appears in the same UI as one the user creates. The notes file and the hot set are visible and editable in Settings.
3. **Every object explains itself.** It carries a plain name, a one-sentence description, its creator (Osaurus or the user), its creation date, and a link to the thread that led to it.
4. **Every change is recorded and reversible.** Configuration history shows what changed, who changed it, and why. A change the Orchestrator made can be undone from history.
5. **The proper setup is preferred to the workaround.** When a need will recur, the Orchestrator proposes installing the right capability instead of improvising in the shell each time.
6. **The setup is kept healthy.** The Orchestrator checks for failing automations, disconnected servers, missing permissions, and unused or duplicate objects. Problems show in the configuration UI and are raised in conversation when the current request depends on them.
7. **The setup can be explained.** “How am I set up?” and “why does this exist?” are answered from live inspection, and the answer matches the UI.

### Business settings

- A reviewer who did not take part in the conversation can read the configuration UI and tell what each object does, why it exists, and what it can access.
- An error is traceable to the failing object, its last run, and the change that introduced it.
- The full setup exports as the existing declarative document, so that it can be reviewed, shared, and restored.

## Identity and voice

The Orchestrator has one voice, and the user hears only that voice.

- **Prompt order.** Identity and voice come first, then the user’s persona text, then operational rules.
- **Default voice.** First person, direct, warm, and brief. It says what it did and what it noticed. The default text stays under 100 tokens.
- **Reporting.** The Orchestrator reports results in its own words and names the sources a result gives. It never says work is done unless a result shows it.
- **Notes.** The Orchestrator keeps a bounded notes file of durable preferences and working patterns. It can write to the file at any time. The copy in the prompt updates at an idle rebuild.
- **Name.** Configurable, as it is today.

## Conversation and topic folds

In agent mode the Orchestrator has one home conversation. The user never starts a new chat, and opening the app returns to it. Threading is not decided per message. It happens during compaction, when older turns fold into topics.

### Fold

A fold is a compacted span of turns. It carries enough to continue the topic without the original turns.

```swift
// Illustrative only.
struct TopicFold {
    let id: UUID
    let topicID: UUID            // several folds can share a topic
    var title: String
    var summary: String
    var decisions: [String]
    var openItems: [String]
    var references: [FoldReference]   // files, artifacts, runs, config versions
    let coveredTurnIDs: [UUID]        // pointers; the transcript is never rewritten
}
```

- The stored transcript is never edited. A fold changes only what is sent to the model and how the scroll is drawn.
- A later fold joins an existing topic when the conversation returns to it.
- One fold pass can produce several folds, because topics interleave.

### What the user sees

The agent mode interface differs from router mode. There are no manual sessions and no agent roster.

- **Scroll.** One conversation. Folded spans appear as collapsed topic rows in their original position. Expanding a row shows the original turns.
- **Sidebar.** Topic threads, derived from the folds. The user does not create or manage them.
- **Agents.** An agent appears in the sidebar when it is created. There is no pre-populated roster.
- **Delegated work.** A long delegated task runs in its own side thread and reports back into the conversation as a row.

## KV cache contract

Between folds, every request is the previous request plus appended bytes. Earlier bytes change only at a fold pass or an idle rebuild. Both are rare, and both are done while the user is away whenever possible.

### Prompt layout

The prompt is ordered from most stable to most volatile.

```text
1. System prompt   identity, voice, persona, rules, tool schema, capability index   changes only at an idle rebuild
2. Notes           the Orchestrator's notes file                                    changes only at an idle rebuild
3. Folded history  fold stubs, in chronological position                           changes only at a fold pass
4. Live tail       recent turns, verbatim                                           append only
5. Latest turn     user message plus its injected block                             frozen once sent
```

### Rules

1. **Append only.** Between folds, no turn rewrites bytes that an earlier request sent.
2. **Injected blocks freeze.** Anything attached beside a user turn (memory, time, recalled fold content) is frozen when the turn is sent and replayed byte-identical afterward. This is the existing convention for memory injection. A block that moves to the latest message each turn, as the router’s session state does, is not used in agent mode.
3. **Folds replace in place.** A stub takes the position of the span it covers. Bytes before the earliest folded span do not change.
4. **Stubs are deterministic.** The same fold always renders to the same bytes.
5. **One invalidation per pass.** A fold pass folds every chosen span together, so the cache is invalidated once, from the earliest changed position.
6. **Hysteresis.** A pass starts at a high-water mark and folds down to a low-water mark. Illustrative values are 80% and 50% of the history budget.
7. **Idle first.** A due fold pass runs when the user is idle. Afterward the host may prefill the new prefix in the background, so the next turn starts warm.
8. **Pressure folds are the safety net.** A fold pass during active use runs only between turns, after the model stream and every tool result have drained. This is the existing compaction invariant.
9. **Unpacking appends.** Unpacked content arrives at the end of the context. It never edits a stub or anything before the live tail.
10. **Everything else waits for an idle rebuild.** Merging stubs of one topic, shortening old stubs, notes changes, hot set changes, and index refreshes are applied together.

### Measurement

Each turn logs the share of the prompt served from cache. Each fold pass logs its trigger (idle or pressure), the position of the earliest changed byte, and the tokens re-evaluated.

## Folding policy

Folding selects by value, not only by age. The host selects spans by rule. The compaction model writes the fold content and assigns the topic in the same call. No separate classifier runs.

### What folds first

1. **Bulky, retrievable tool results.** File reads, web pages, and command output fold to a one-line stub with a pointer, even while their topic is active.
2. **Settled topics.** No open items, no in-flight runs, and no mention in recent turns.
3. **The oldest remaining turns.**

### What never folds

- The current exchange and the most recent exchanges. The count scales with the context window.
- A turn with a pending approval, an unanswered question, or an in-flight run.

### Fold depth

| Level | In context | When |
| --- | --- | --- |
| Verbatim | The original turns | While in the live tail |
| Summary stub | Title, summary, decisions, open items, references | After the first fold |
| Title line | Title and one line | At an idle rebuild, once the topic is old and settled |
| Out of context | Nothing | Later still. The topic remains a memory episode and can be unpacked |

### Cache cost

A fold pass costs the tokens after the earliest changed position. A pass that reaches far back is therefore left for idle time.

## Unpacking

The model always sees the stubs, so it knows what exists and can ask for it.

| Who | How | Effect on context |
| --- | --- | --- |
| Orchestrator | A read tool on a fold: its summary, or its original turns, optionally filtered by a query | Appended as a tool result |
| Host | When a user message points back at a folded topic, the host attaches that fold’s summary to the turn’s injected block | Frozen with the turn |
| User | Expanding a topic row in the scroll | None. It is a view action |

```swift
// Illustrative only.
func readFold(id: UUID, level: FoldReadLevel, query: String?) async -> FoldReadResult

enum FoldReadLevel { case summary, turns }
```

- Unpacked turns are bounded in size. A large fold returns the best-matching excerpt and a way to read more.
- The host attaches summaries only. Original turns enter the context only through the Orchestrator’s read.
- Unpacked content is dropped first at the next fold pass. It needs no new summary, because its fold exists.
- New turns that extend an unpacked topic join that topic at the next fold pass.

## Memory

- A fold and a memory episode come from the same model call. In agent mode this replaces the rule of one episode per session.
- Identity, pinned facts, and transcript search work as they do today. Transcript search covers folded turns.
- The notes file holds durable preferences and patterns. Memory holds what was discussed and decided. This is the existing split.

## Gateway method

Capability selection is the highest-risk part of this design. A missed capability and a wrongly used capability damage the experience about equally. Earlier attempts drifted into hard-coded lexical rules. Agent mode is the default for cloud models as well as local ones, so the method must work the same way on both.

### Principles

1. **No lexical rules.** Routing and capability selection never branch on the text of a message. There are no keyword lists and no regular expressions over user input.
2. **Provider-agnostic core.** Product behavior never depends on a signal that only some providers expose.
3. **Structure before signals.** Most of the reliability comes from the protocol: a clean index, look before invoke, a deduplicated catalog, and the hot set.
4. **Fit, do not hand-tune.** Weights and thresholds are fitted to data and loaded from a file with its provenance. None is a literal in code.
5. **Silent by default.** When the ranking is flat, nothing is added and nothing is changed.
6. **Nothing extra in context.** Likelihoods act on the order of results. They are never injected into the prompt as a list of likely tools.

### Structure

- **Index.** Each line says when to use the capability, not what it is.
- **Discover by need.** The Orchestrator calls discover with its own short description of what it needs. It is the fallback for when the index does not settle the choice. In the Stage 1 dev runs the model chose from the index and called discover in 13 of 745 rows.
- **Look before invoke.** Invoking a capability that has not been described in the conversation returns its argument contract and does not run it.
- **Constrained arguments.** Arguments are held to the capability’s schema: by the runtime grammar on local models, and by the provider’s strict tool schema on cloud models.
- **No overlap.** Near-duplicate capabilities are flagged when one is installed, as part of configuration stewardship.
- **Hot set.** The most-used capabilities are native tools, so the gateway handles only the tail.

### Ranking signals

The gateway ranks a shortlist of capabilities, plus “none”, through one interface. Several sources can fill it, and the first version ships with only the first, without fitted weights. Selection comes from the index, look before invoke, and the hot set. Every reading records its source and whether it was measured, estimated, or missing.

| Source | Available on | How it works | Fidelity |
| --- | --- | --- | --- |
| Local embeddings and fitted weights | Every setup | Similarity between the discover query and each use-when line, combined with topic history, tool sequence, and past outcomes | A prior. It is not the chat model’s own judgment |
| Selection call | Any provider with structured output | One short constrained call asks the chat model to choose from the shortlist or “none”. Repeating it gives choice frequencies | Approximate. Costs one short call |
| Provider log-probabilities | Providers that return them | The shortlist is given single-token labels, the model answers with one token, and the returned log-probabilities give the distribution | Close. Limited to as many options as the provider returns |
| Local probes | Local models | The runtime’s next-token and choice probes, on the cached prefix | Exact. These are the chat model’s own probabilities |

- The first row, as plain embedding similarity, orders the results of discover. Its weights are fitted later, on real outcome logs. Ranking is revisited if missed use or wrong capability rises with catalog size, or if the index outgrows its token budget.
- Each further source is adopted only if it improves the held-out metrics by more than it costs.
- **Disagreement retry.** When the ranking points sharply at a capability and the model made no call, the turn is retried once with that capability’s index line restated. The trigger is the scores, never the wording of the reply. It is adopted only if the eval shows a gain.
- Decoding-time bias is not part of the method, because it exists only on local models.

### Role of the local probes

The probes are a measuring instrument, not a product dependency.

- They measure calibration: whether a stated 80% is right about 80% of the time.
- They validate the cheaper sources: how closely each source’s ranking agrees with the chat model’s own distribution on the same turn.
- They run on the local lane. No product behavior waits on them.

### Evaluation rules

- **Held-out test set.** The coding agent works against a development set. A separate test set is kept out of the repository. Its runner prints aggregate scores only.
- **Paraphrase, trap, and other-language cases.** The same intent with none of the obvious words, the obvious word with a different intent, and the same intents in at least two languages other than English.
- **Five metrics, reported per model.** Missed use, unneeded use, wrong capability, argument error, and calibration.
- **Baselines first.** Every target is set relative to a measured baseline: the current router, and an agent with every capability exposed as a native tool.
- **Same surface.** Compared arms expose the same capabilities.
- **Stated inputs.** A case labeled with a capability states the inputs that capability requires. A separate set covers a missing required input, where asking the user is the correct outcome.
- **No credit for guessing.** An invented value for a required argument is an argument error in every arm.
- **Reruns do not replace results.** Every run is reported.
- **Sources are scored separately.** Each ranking source is reported on its own, with its agreement against the local probes.

## Deferred: decision model

A dedicated decision model is not part of this work. Two judgments sit behind one small interface, so that one can be added later without a redesign.

- Whether a user message points back at a folded topic (host unpacking).
- Whether the Orchestrator should interrupt the user with something it noticed (future proactivity).

```swift
// Illustrative only.
protocol DecisionProvider {
    func score(_ question: DecisionQuestion, state: DecisionState) async -> [String: Double]
}
```

The first implementation uses the index, look before invoke, and the hot set from the gateway method. It uses no lexical rules. A decision model is adopted only if a shadow-mode comparison shows a clear gain.

## Resolved decisions

1. The Orchestrator has two modes behind a feature flag: Agent and Router. Router mode is unchanged.
2. Agent is the default for a 27B-class or larger local model and for a cloud model. Router is the default for every other model.
3. Each mode has its own conversations. Nothing is imported between them. Memory, agents, automations, workflows, and settings are shared.
4. In agent mode the Orchestrator holds the configuration tools directly. The approval card stays.
5. The hidden Configurator stays for the New Agent chat, onboarding, and router mode.
6. The tool schema is fixed. Capabilities grow behind a gateway, with a hot set that changes only at an idle rebuild.
7. Delegation is optional and means a fixed-scope task with limited context. The Orchestrator writes the brief.
8. The starter team is not seeded in agent mode. In router mode, seeding is an optional onboarding step. Existing teams are left untouched.
9. In agent mode, agents are not listed in the prompt and there is no roster in the sidebar. An agent appears when it is created.
10. The Orchestrator uses Apple app tools directly. Low-risk apps are inherited. Mail, Messages, and Shortcuts need one confirmation.
11. The Orchestrator is the steward of the Osaurus configuration. Durable behavior becomes visible, explained, and reversible configuration.
12. Agent mode has one continuous conversation. Threading happens during compaction, as folds into expandable topics.
13. Folding is selective. Folded content can be unpacked by the Orchestrator, the host, or the user.
14. The prompt follows the KV cache contract.
15. A decision model is deferred until it shows a clear improvement.

16) The existing configuration system is assumed to support provenance, history, and health as described. This is revisited if prototyping shows a gap.

17. Capability selection follows the gateway method: no lexical rules, structure before ranking, and a held-out test set.
18. The work is proven in the eval harness, with stress testing, before any UI is built.

19) Stress and breadth evals run on a hosted cloud model in parallel. The local lane confirms every gate.

20. The gateway method is provider-agnostic. Local probes are a measuring instrument, not a product dependency. Decoding-time bias is dropped.
21. The first version of the gateway ships without the selection call, provider log-probabilities, fitted weights, or the disagreement retry. On the Stage 1 dev set (one cloud model, catalogs of 10, 50, and 300 entries) the gateway showed no detectable difference from native tools, and the model rarely called discover.

## Open decisions

1. **Gateway reliability.** Whether agent-mode models call capabilities through the gateway as reliably as native tools. False positives and false negatives both damage the experience. This is the highest-risk part of the design, and an eval decides the size of the hot set.
2. **The 27B line for local models.** How capability is judged for a heavily quantized or mixture-of-experts local model.
3. **Budgets.** High-water and low-water marks, live tail size, and the idle threshold, per context-window class.
4. **User controls.** Whether the user can pin a span against folding, pull a folded topic back into context, or fold everything on request.
5. **Orchestrator-requested folds.** Whether the Orchestrator can mark a topic as done so that it folds at the next pass.
6. **Starter team after onboarding.** Whether a user who switches to router mode later is offered the starter team in Settings.
7. **Prompting existing users.** Whether a user who updates on a 27B-class model is invited to try agent mode.

8) **Signal sources worth their cost.** Which ranking sources beyond local embeddings and fitted weights improve the held-out metrics enough to adopt.
9) **Provider coverage.** Which cloud providers return log-probabilities, and how many per token. This is not yet verified.

## Acceptance checks

### Agent behavior

- A request for the time, a calculation, or a quick web lookup completes with no delegation.
- After a delegated result, “make it shorter” works without the user restating anything.
- A delegated brief contains the goal, inputs, constraints, and expected output.
- A reply that follows a tool call or a delegation reads in the Orchestrator’s voice, not as a raw worker digest.
- The user sets up a daily automation, installs an MCP server, and creates a workflow entirely in chat. Each change shows the approval card.
- A request that needs something not yet set up produces one setup offer, and no change without approval.
- Installing a capability mid-conversation does not change the tool schema.

### Configuration stewardship

- After a recurring request is set up in chat, the resulting object appears in the configuration UI with a name, a description, its creator, and a link to the originating thread.
- A person who did not see the conversation can tell from the UI what each Orchestrator-created object does and what it can access.
- A configuration change made by the Orchestrator appears in history with its reason and can be undone.
- A one-off task leaves no new configuration behind.
- A failing automation or disconnected server shows in the UI, and the Orchestrator mentions it when the user’s request depends on it.
- “How am I set up?” returns an answer that matches the configuration UI.

### Conversation and folds

- In a conversation that spans several days and topics, a decision from the first day is answered correctly after it has folded.
- Expanding a topic row shows turns identical to the stored transcript.
- A turn with a pending approval or an in-flight run is never folded.
- A bulky tool result folds before the short turns around it.

### KV cache

- Between folds, each request is a byte-for-byte extension of the previous request.
- No fold pass starts while the model is generating or a tool result is pending.
- Unpacking a fold does not change any byte before the live tail.
- Over a long session, most fold passes are logged as idle, not pressure.

### Modes

- Onboarding on a 27B-class or larger model preselects agent mode. Onboarding on a smaller model preselects router mode.
- The starter team step appears in onboarding only when router mode is selected.
- Toggling the mode shows that mode’s own conversations. Nothing in the other mode changes, and toggling back restores it exactly.
- A fact the user stated in one mode is recalled in the other.
- After the update, an existing user’s automations and workflow steps bound to starter team agents still run.
- The Orchestrator’s first use of Mail, Messages, or Shortcuts shows one confirmation card. The low-risk Apple apps need none.
- In router mode, behavior and existing eval results are unchanged.

## Execution plan

Agent mode is built and proven headless, in the eval harness, before any UI work. Each stage has an exit gate. A stage does not start until the one before it passes.

| Stage | Scope | Exit gate |
| --- | --- | --- |
| 0. Harness and data | Agent mode runs headless behind the flag in the existing eval package. Development and held-out sets are built. Model probabilities and cache reuse are exposed to the harness. Baselines are measured. | Both baselines reproduce across three runs. The held-out runner prints aggregates only. |
| 1. Gateway | The capability index, describe-then-invoke, constrained arguments, look before invoke, the ranking signals, the fitted weights, and the hot set. | The gateway is within an agreed margin of the native-tool baseline on all five metrics, on the held-out set, including paraphrase, trap, and other-language cases. |
| 2. Agent behavior | Direct work, the delegation decision and brief, configuration through conversation with scripted approvals, and stewardship. | The agent behavior and stewardship acceptance checks pass headless. |
| 3. Conversation and folds | The home conversation, fold passes with simulated idle time, unpacking, and the KV cache contract. | Recall after folding meets its target. The byte-extension check passes on every turn between folds. |
| 4. Stress | The full system under the stress matrix below. | No gate metric degrades beyond its agreed tolerance at any point in the matrix. |
| 5. UI and experience | The mode toggle, onboarding, the agent mode sidebar, and topic rows. | Starts only after stages 0 to 4 pass. |

### Stage 0 detail

- **Headless agent mode.** The Orchestrator loop runs with no window. Approvals, clarifying questions, and idle time are supplied by the harness as scripted inputs.
- **Cases.** Each case has a conversation, a capability catalog, and a label: the capability that should be used, or none. Sources are real logged usage from the developer’s own machine and cases written by a model other than the one under test. A sample is reviewed by hand.
- **Catalog fixtures.** Small, medium, and large catalogs, with deliberate near-duplicates in the larger ones.
- **Instrumentation.** Per turn: the call probability, the name distribution, the share of the prompt served from cache, tokens, and latency.
- **Lane budget.** Only one eval lane runs at a time. The per-change suite stays small. The full matrix runs overnight.

### Cloud and local lanes

Evals run in two lanes so that breadth does not wait on the single local lane.

| Lane | Runs | Why |
| --- | --- | --- |
| Cloud | Catalog size, conversation length, topic interleaving, hostile input, failures, and the soak, in parallel on a hosted open-weight model in the 27B class | Many runs at once, at low cost |
| Local | Quantization, the KV cache measurements, and any probability signal the cloud API does not expose | Only a local model can measure these |

- The cloud model is the nearest hosted match to the 27B floor. On NEAR AI Cloud that is currently a 31B model. The model and its price are confirmed before the first run.
- A full-precision cloud model scores better than the same model quantized on a Mac. A cloud pass is necessary and not sufficient: every gate is confirmed on the local lane before it counts.
- Each cloud run has a spend cap. Input tokens dominate the cost, so prompt caching stays on and unfolded context is treated as a defect.

### Stress matrix

| Dimension | Range |
| --- | --- |
| Catalog size | From about 10 capabilities to several hundred, with overlapping entries |
| Conversation length | From a single turn to more than a thousand turns across many topics |
| Topic interleaving | One topic, and several topics switching every few turns |
| Models | The 27B-class floor, a larger local model, and a cloud model |
| Quantization | The lowest supported bit width for each local model |
| Failures | Tool errors, timeouts, declined approvals, a disconnected server, and a model swap during delegation |
| Hostile input | Trap wording, and instructions embedded in tool results |
| Soak | A long unattended run with fold passes and idle rebuilds, checked for drift in every gate metric |

### Rules for the coding agent

- No change is accepted on development-set results alone. The held-out score decides.
- A change that adds a branch on message text is rejected, whatever it scores.
- Every threshold and weight lives in a fitted file. A literal threshold in code is rejected.
- Where this spec conflicts with the existing code, the conflict is reported, not forced.
