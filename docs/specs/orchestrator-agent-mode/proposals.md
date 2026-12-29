# Proposals after Stage 4

Two proposals the owner asked for on Dec 27, 2026 (items 10 and 13). On Dec 28 he said yes to the first, with the preparation mark at 70%, and extended the second. **The first is being built in the second follow-up. The second is still only a proposal.**

## 1. Fold passes that nobody waits for

**The problem.** In the Stage 4 soak, a pass took 378 seconds at the median and 931 at the longest (48 passes, cloud lane). All of them ran between turns while the user was there. In the app, the next message would wait that long.

**Where the time goes.** All of it is the model writing the folds, about 39 seconds for each 1,000 tokens the pass takes out of the history. Choosing what to fold and applying it are instant.

### Recommended: prepare in the background, apply at a turn boundary

1. **Start early.** When the history reaches a preparation mark, a pass starts writing folds while the conversation goes on. The mark could be the 60% idle mark. It works only on exchanges outside the live tail, from a copy of the fold state.
2. **Keep the result aside.** Finished folds wait in a prepared pass. The prompt doesn't change.
3. **Apply at a turn boundary.** After a reply has finished and every tool result is in, the host applies the prepared pass in one step, if the history has reached the 80% mark or the user is away.
4. **Check before applying.** The pass is dropped if the fold state changed since it started, or if one of its exchanges is now on hold. Turns added since then don't matter, because a fold points at the turns it covers.
5. **If it isn't ready at 80%, don't wait.** The turn goes out unfolded. The history budget is at most half the window, so there is room.
6. **A hard limit stays.** At 100% of the history budget, the bulky tool results fold first, which needs no model. Only if that isn't enough does the user wait, and the app says why.

**Byte check: no change to the rule.** Every request between two applications extends the one before, including those sent while a pass is being prepared. There is still one invalidation per pass. Two deterministic tests are needed: a request sent during preparation extends the previous one, and an outdated prepared pass is never applied.

**What it costs:**

- **Cloud:** one more request in parallel. Work is wasted when a prepared pass is dropped.
- **Local:** the fold calls and the chat share one GPU. Preparation should run only while the engine is free, and stop between two pieces when the user sends a message. How much that slows a local chat is unknown, because no local model has been run.

**What has to change:** `FoldPass.run` already works on a copy and applies once at the end. It would be split into a prepare step and an apply step, and `apply` would check that the state is the one it started from. Today nothing checks that, because nothing else runs at the same time.

### Alternative: smaller passes

Each pass would fold about 3,000 tokens and be applied on its own.

| | One pass, as today | Four smaller passes |
| --- | --- | --- |
| Wait at a time | about 6 minutes | about 1.5 minutes, four times (estimate) |
| Times the cache is invalidated | 1 | 4 |
| Tokens evaluated again | about 15,000 (measured median) | about 60,000 (estimate: four times that) |

**Byte check: it still passes, but it means less.** Each small pass is a permitted change, so no rule fails. The cache is invalidated four times as often, though, which is what the spec's high and low marks are there to prevent. The wait is still over a minute.

### Recommendation

Build the first. Take only the smaller *pieces* from the second, which already exist: a prepared pass is written piece by piece and applied together. Smaller *passes* are not worth it.

**Decided on Dec 28:** build it. Preparation starts at 70% (provisional), a pass is applied only between turns, and it pauses when the user sends a message.

**Built and measured:** see [stage-4-followup-2.md](reports/stage-4-followup-2.md). As built, a message stops the call under way, not only the next piece.

## 2. Workflows in the configuration history

**The gap.** An installed workflow isn't in the configuration document, only its name in an agent's `workflows` list. So the history can't show who created a workflow, from which thread, or why, and it can't undo one. Spec stewardship rules 3 and 4 don't hold for workflows.

**What exists.** Workflow templates already have numbered versions with a changelog (`TemplateStore`). `InstalledWorkflowStore` holds what is installed: the pinned version, the name, the bindings, the grants, and the switches. Every write goes through its `save` or `delete`.

### Proposal

1. **A `workflows` section in the document that holds references, not steps.** One entry per installed workflow: its name, template id, version, tags, and its switches. The steps stay in the template store, which already keeps every version.
2. **Leave out what must not travel.** Secret values never appear. Folder grants and run state belong to one Mac, so they stay out too.
3. **Record the caller.** Saving from the Architect's card records the Architect as the source, and the Orchestrator and its thread under `asked_by`, the field added for templates in this follow-up. A change in Settings is recorded as the user's.
4. **Every switch is in the history** (owner, Dec 28). Turning something on or off is the change a user most needs to see. That covers the four a user can set: visible to the Orchestrator, teammates can run it, agent steps allowed, and self-heal.
   - Each flip is its own row, in plain words: "Turned on self-heal for Weekly report", with who did it, when, and from which thread.
   - Undoing the row sets the switch back and touches nothing else. If the switch has changed again since, the undo says so and changes nothing.
   - Undoing a flip that gave the workflow more freedom needs no card, because it takes freedom away. Undoing one that took freedom away turns it back on, so it shows the approval card.
   - Several switches saved together make one row that names each of them.
5. **Undo by version.** Reverting a change pins the earlier version again. Reverting a creation removes the workflow, after the approval card. Undoing a deletion installs the same version and marks it as needing setup, because its secrets are gone.
6. **Read-only at first.** `osaurus_config` can show and revert the section but not create workflows through it. Building one stays with the Architect, whose test gate must not be bypassed.

**Risks:**

- **Deleted templates.** Undo fails if the template version is gone, so the history must keep versions it refers to.
- **Automatic changes.** Self-heal and grants save the workflow too. Only changes to the fields in the section may create a history row, or the history fills with noise. If Osaurus itself ever flips a switch, that is a row too, with Osaurus as the source.
- **Exported documents** would list workflows that another Mac doesn't have. An import has to say so and carry on.

**Decided on Dec 28:** switches belong in the history. Nothing is built.

## Item c: fold recall, the fix

Chosen on Dec 27 from the Stage 4 soak, before either new recall set was run. It is applied after Set 1 has run and measured once, on Set 2.

**What the soak shows.** Of the 13 wrong answers that sat only inside a fold, 9 came with no `read_fold` call. In 7 of those 9 the host had attached the topic's summary to the question. The prompt already says to search before answering, but that rule is far from the question. The attached block sits right beside it and reads as if it were complete.

**The fix.** The attached block ends by saying what it is:

```text
[End of earlier topic. This is a summary and leaves details out. If it doesn't state the answer, search the original messages with `read_fold` and a `query` before you answer or say it isn't there.]
```

- It is the same text every time, so nothing branches on what the user wrote.
- The block is still frozen with its turn, so the byte check is unchanged.
- It still attaches a summary only, as the spec says.
- It costs about 45 tokens on a turn that has a block.

**What it can't fix.** 2 of the 9 had no attached block, and in 4 of the 13 the model searched and still answered wrong.

**Not chosen.** Attaching original turns: the spec rules it out. Attaching more summaries: more tokens on every turn, and a summary still leaves details out. Running the search for the model on every turn: it would put original turns in the context without the Orchestrator asking.

## Second follow-up, item 1: attach summaries more readily

Chosen on Dec 28, before Set 3 was run.

**The change.** `unpackMinSimilarity` goes from 0.55 to **0.40**. It's still one summary per turn, and still only when that summary isn't in the prompt already. Nothing else about the fold search changes.

**Basis.** The saved scores of Sets 1 and 2, so those two sets can't be used to measure it. These are the questions whose answer sat only inside a fold and whose fold wasn't already in the prompt in full, and how often the right fold would have been attached:

| Mark | 0.55 | 0.50 | 0.45 | 0.40 | 0.35 | 0.30 | None |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Set 1, of 79 | 18 | 30 | 34 | 40 | 42 | 46 | 51 |
| Set 2, of 29 | 8 | 12 | 14 | 19 | 20 | 20 | 23 |

Below 0.40 the gain flattens, while more turns get a summary they don't need.

**What it can't fix.** Of the 15 wrong answers given without a search in the two sets, 5 had the right summary in the prompt already. A summary also leaves details out, so attaching one helps only if it holds the answer or makes the model search.

**Not chosen.** Two summaries per turn: more tokens on every turn, and the right fold already ranked first in 48 of the 77 cases below the mark.

## Second follow-up, item 2: does the reminder help?

**The run.** Set 3 (`Fixtures/FoldRecallSet3`), three new conversations, three runs, run once, with three arms:

- `folded`: the 0.40 mark, with the reminder
- `foldedPlain`: the same, without the reminder
- `unfolded`

**The rules, fixed before the run:**

1. **The reminder** stays only if `folded` beats `foldedPlain` by more than the detection limit, counted after reading the replies. Otherwise it showed no gain and is removed, with its test.
2. **The recall target** is read from the arm that ships: `folded` if the reminder stays, `foldedPlain` if not. It must be within 3 points of `unfolded`, with no unrecoverable fact.
3. **The new mark has no control arm on Set 3**, because the owner asked for one change and two comparisons. So a better result than on Set 2 can't be credited to it for certain. The report counts how many of the attached summaries the old mark would have attached.
4. Number words count as right in Set 3's reading, as they did in the other sets.

**Result:** `folded` 230/233, `foldedPlain` 223/233, `unfolded` 233/233. The reminder's +3.0 points are inside the limit of 3.4, so it is removed. The recall target is missed by the arm that ships. Details are in [stage-4-followup-2.md](reports/stage-4-followup-2.md).
