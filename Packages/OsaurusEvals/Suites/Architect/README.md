# Architect Eval Suite

Hands a brief to the Architect through the shared agent loop
(`AgentLoopEvaluator` with the Architect's agent id, so the real Architect
prompt and draft tools are composed) and scores the draft it leaves behind:

- the loop exits without error, no protocol markers leak into the reply, and
  no tool call is malformed;
- a draft exists and passes `WorkflowValidator` with no placeholders;
- the draft has the node kinds, inputs and outputs the brief calls for, plus
  any structural checks the case names (`structure`: paging, secrets read
  through `auth`, retries, error handling, conditional edges, examples and
  whether each was tested, file outputs, declared folders and apps, labeled inputs, no
  machine paths, and for a seeded workflow which steps survive);
- a `workflow_test` run completed, and a completed test's output has what the
  case expects (`testOutputKeys`, `testOutputValues`, `testOutputContains`,
  where `*` is the whole output plus the files it names);
- `workflow_propose_save` was called, and any `requiredCalls` /
  `forbiddenCalls` (`name` or `name.arg`) hold;
- `postRuns` run the finished draft again, as the person would after saving.

Every row also carries process metrics as `INFO` lines: tool calls by name,
failed calls by error kind, test runs, the context split (system prompt, tool
schema, history), the largest tool results, prompt tokens, the tokens the
provider billed (input, cached, output), the first step's output tokens with
the time to the first tool call, and each reply's word count. `maxToolCalls`
and `maxPromptTokens` are soft budgets reported as `WARN`, as is a reply that
is not a few plain sentences (over 150 words, or with headings, bold or a
table).

## Standing in for the person

- `answers` fill forms by field key (else the field default, else a sample).
- `replies` answer `clarify` calls in order, in the same conversation.
- `followUps` are the person's next messages. Each is sent once the Architect
  has finished answering the one before, as a new turn of the same chat, so a
  case can build first and ask for a change or a widget afterwards. The checks
  read the draft and the calls of the whole chat.
- `secrets` are the values the person holds, by key (`"*"` for any key). They
  live in memory for the run; the Keychain is never touched.
- A declared folder is picked as soon as it appears, under the run's temp dir.
- A folder field `answers` leaves out (on a form or the `workflow_test`
  picker) is answered with the `fixtureFiles` folder.
- `seed` saves a workflow to the library and installs it, as Save does, and
  opens it for editing, so the draft is compared with that saved version (an
  edit that only adds or changes a widget needs no new test, as in the app);
  the library copy is deleted with the install when the case ends. With
  `failingInput` it runs once first and the failed run is handed over as with
  Fix with the Architect (the repair note plus the person's message, then
  `query` if any).

## Fixtures

- `fixtureAPI` starts a loopback HTTP API on `127.0.0.1` for the case. Routes
  can serve cursor or `Link` pages, require a bearer token (401 otherwise),
  fail the first N requests (500 or 429), answer per record (`/path/*` with
  `byKey`), or echo the request. Its base URL replaces `{{fixture.base_url}}`
  in the brief, replies and seed. `fixtureRequests` sets the minimum requests
  per route.
- `fixtureFiles` writes files to a folder of the person's own; its path
  replaces `{{fixture.files_dir}}`. `fixtureFilesWritten` lists paths that
  must exist in that folder when the chat is over.

Test runs bind model slots the way the Architect sidebar does, so inference
steps run on the eval model.

## Cases

| Case | Pins |
| --- | --- |
| `architect.client-intake` | Dialog + inference draft, completed test, save proposal. |
| `architect.support-triage` | Decide node with conditional branches. |
| `architect.order-total-code` | Code node for deterministic arithmetic. |
| `architect.save-notes-tool` | Tool node (`file_write`) found through `workflow_draft` `tools`, arguments bound to the input. |
| `architect.mail-tool-step` | Mail reads as `tool` nodes, not direct calls; a save proposal follows even if one was called directly. |
| `architect.paged-issue-digest` | Cursor paging behind bearer auth, a decision per issue, memory of handled issues, a Markdown file output. |
| `architect.flaky-api-fallback` | Retry on a flaky API; a down API handled without failing the run. |
| `architect.csv-reconcile-approval` | A CSV input, a lookup per row, approval of mismatches, a report in a declared folder. |
| `architect.vague-brief` | One round of questions, then a complete, labeled workflow. |
| `architect.multi-way-triage-join` | Five-way routing, a branch per kind, one merge step, every example tested. |
| `architect.edit-saved-workflow` | One change to a saved workflow, kept as its next version. |
| `architect.repair-failed-run` | Read the failed run, fix the step, re-test from the run. |
| `architect.media-pipeline` | Generate then upscale per item; blocked without image models. |
| `architect.scheduled-briefing-trigger` | The save proposal carries the weekday schedule the brief names as a `trigger`. |
| `architect.chrome-tabs-declares-app` | A Computer Use step that drives Chrome declares it (`declare_app`, bundle id `com.google.Chrome`) for setup to check. |
| `architect.widget-not-before-asked` | A tested workflow with no Home widget, and no word of one, when the person never asked. |
| `architect.widget-mail-list` | Asked in one message, a list widget for a saved mail workflow: `request_widget` with their words, `set_widget`, no widget warnings, the steps kept. |
| `architect.widget-broken-binding` | A renamed output field leaves the widget reading nothing; the Architect fixes the binding, tests, and proposes the save. |
| `architect.widget-stock-ticker` | Asked for a price with its change over a line of recent closes: a chart widget that reads the price, change and history from the output, with the steps kept. |
| `architect.widget-stat-revenue` | Stat preset: one number in dollars with its change, both read from the output. |
| `architect.widget-table-invoices` | Table preset over the output's rows. |
| `architect.widget-digest-briefing` | Digest preset for a text result that already fits; nothing reshaped. |
| `architect.widget-agenda-meetings` | Agenda preset with each row's time. |
| `architect.widget-progress-goal` | Progress preset: a value toward a total. |
| `architect.widget-quick-action` | Quick-action preset: one button that runs the workflow. |
| `architect.widget-capture-expense` | Capture preset: a form over the workflow's own inputs. |
| `architect.widget-chart-over-runs` | A trend the output has no rows for is charted over earlier runs, with no step added to fake a history. |
| `architect.widget-grouped-tasks` | Grouped-list preset over nested rows. |
| `architect.widget-reshape-output` | A text-only result gets the fields the widget needs, the changed output is tested, then the widget is designed. |
| `architect.followup-add-widget` | Two turns: build and test, then a second message asks for the Home widget. |
| `architect.followup-change-output` | Two turns: build, then a second message adds output fields; the same draft is changed and re-tested. |
| `architect.nested-meeting-extract` | One model step with a nested output schema (rows inside the result), tested. |
| `architect.svg-folder-to-png` | One question on how the folder is picked, a folder input tested through the picker, files copied into the sandbox, converted with a Linux program, and copied back to `png/`. Blocked, not failed, where the Linux sandbox is not provisioned (`needsSandbox`). |

## Run

```bash
export XAI_API_KEY=...   # this shell only
make evals-architect LABEL=baseline
```

Any provider with a preset in `RemoteProviderBootstrap` runs the same way by
its model prefix, with its key in the environment, for example NEAR AI's
hosted Qwen:

```bash
export NEARAI_API_KEY=...   # this shell only
osaurus-evals run --suite Packages/OsaurusEvals/Suites/Architect \
  --model nearai/Qwen/Qwen3.8-27B --transcripts --out build/evals/architect/qwen27b.json
```

`OSAURUS_EVAL_PREVIEW_CHARS` raises how much of each step's reasoning and
reply the transcript keeps (default 2,000 characters).

A hosted model can be slow, throttled, or briefly gone, and none of that is
the Architect's doing. `OSAURUS_EVAL_PROVIDER_TIMEOUT` sets the seconds a
model request may take (default 300; a first step of several thousand
reasoning tokens needs more on a slow day). `OSAURUS_EVAL_PROVIDER_RETRIES`
(default 0, at most 8) sends a step again when the provider throttled it
(429, 503), had no model to give it (500, 502, 504), or dropped the
connection, waiting twice as long each time up to a minute; the row then carries `INFO provider retries: N`, and a request
the provider refuses for what it holds is never retried.

`scripts/evals/architect-ledger.py <report.json> --prices in,cached,out
--details --experience` turns a report into cost per case and the experience
table (time to first action, first-step tokens, draft changes, failed calls).

Reports and transcripts go to `build/evals/architect/`.
