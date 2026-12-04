# Home widgets

A workflow can declare up to five Home widgets. Each draws the workflow's latest result on Home ▸ Widgets. The format is `osaurus.home/1`, a small subset of [A2UI](https://a2ui.org) components: a flat list of components with ids, with data bound by JSON Pointer into the run's output. A widget never runs code, fetches anything, or chooses colors, fonts, or sizes. The theme draws every component.

The format lives in `Packages/OsaurusCore/Models/Workflow/Widget/`. The renderer is in `Views/Home/Widgets/`.

## Stored shape

`WorkflowDefinition.widgets` is an array of:

| Field | Type | Notes |
| --- | --- | --- |
| `id` | string | Unique within the workflow: a letter or `_`, then letters, digits, `_` and `-`, at most 64. Component ids follow the same rule. Board entries are keyed by workflow and widget id. |
| `title` | string | The frame's title. |
| `summary` | string? | Shown in Add widget and the import review. |
| `icon` | string? | An SF Symbol from `WidgetCatalog.icons`. This is an Osaurus addition. |
| `size` | `half` \| `full` | The size it joins the board at. The person can change it. |
| `catalog` | `"osaurus.home/1"` | A widget with another catalog draws as the Last result card. |
| `components` | array | Flat, at most 150, nesting at most 8 deep, with one component whose id is `root`. |
| `sample` | object? | Made-up output in the shape of `output_schema`. It is shown only in previews, tagged Sample, and never on the board. |
| `run_input` | object? | For a workflow that takes input: the widget shows only runs whose input contains these values, and Run passes them. |

A widget is at most 64 KB encoded. A template that has widgets needs `format_version` 7. The old `widget` key is ignored. Nothing is migrated.

## Values

Any `value` property is one of:

- a literal: `"Unread"`, `3`, `true`;
- a path: `{"@path": "/unread"}`. A path is a JSON Pointer into the output. Inside a repeat, a path without a leading `/` reads the current row, for example `{"@path": "subject"}`;
- a call: `{"@call": "formatNumber", "value": {"@path": "/price"}, "style": "compact"}`. Arguments sit beside `@call`.

| Function | Arguments |
| --- | --- |
| `formatString` | `value`, a text with `${path}` placeholders |
| `formatNumber` | `value`, `style` (`decimal`, `compact`, `percent`), `digits` |
| `formatCurrency` | `value`, `currency` (ISO code) |
| `formatDate` | `value`, `style` (`date`, `time`, `datetime`, `weekday`, `long`, `relative`) |
| `pluralize` | `count`, `zero`, `one`, `other` (`{count}` is replaced) |
| `and`, `or` | `values` |
| `not` | `value` |

Every component takes `visible`, a value that hides it when it is false.

## Components

| Component | Properties |
| --- | --- |
| `Column`, `Row` | `children` (ids or a repeat), `gap`, `align`; `Row` also takes `justify` |
| `Grid` | `children`, `columns` (2 to 4), `gap` |
| `Section` | `heading`, `children` |
| `Divider` | (none) |
| `List` | `children` (a repeat only), `limit`, `empty_text` |
| `Text` | `text`, `style` (`title`, `body`, `caption`, `mono`), `tone`, `max_lines` |
| `Markdown` | `text`, `max_lines`; headings, lists, emphasis and `https` links |
| `Stat` | `value`, `label`, `change`, `direction`, `detail`, `tone`, `format` (`number`, `compact`, `percent`, `currency`), `currency` |
| `KeyValue` | `items`: `[{label, value}]` |
| `Table` | `rows` (a path), `columns`: `[{title, value, align?}]`, `limit`, `empty_text`, `action` |
| `Chart` | `kind` (`line`, `bar`, `donut`, `area`, `sparkline`, `stacked_bar`), `data` (a path) or `"over": "runs"`, `x`, `series`: `[{value, label?}]`, `limit` |
| `Progress` | `value`, `total`, `label`, `style` (`bar`, `steps`) |
| `Timeline` | `items` (a path), `time`, `title`, `detail`, `limit`, `empty_text` |
| `Item` | `leading` (a value or `{icon}`), `title`, `detail`, `meta`, `tag` (`{text, tone?}`), `action` |
| `Tag` | `text`, `tone` |
| `Icon` | `name`, `tone` |
| `Avatar` | `agent`, `name` |
| `Image` | `file`, `aspect`, `fit` |
| `FileChip` | `file`, `label` |
| `Button` | `label`, `style` (`primary`, `secondary`, `plain`), `action` |
| `Link` | `label`, `action` |

A repeat is `{"path": "/needs_reply", "componentId": "row"}`: one `row` for each item of the array. `tone` is `neutral`, `good`, `caution`, `bad`, or `info`, and it always comes with words or an icon, never color alone.

These differ from A2UI: `area`, `sparkline` and `stacked_bar` charts; `"over": "runs"`, which charts earlier results (each row is `{ran_at, output}`, oldest first, up to 90); `icon` on the widget; and `run` fields in place of input components.

## Actions

| Action | What it does |
| --- | --- |
| `{"open": target}` | An `https` link (asks first), an `osaurus://` route (`home`, `workflows`, `chats`, `settings`), or a file the run wrote or one of the workflow's declared folders. |
| `{"run": {"input"?, "fields"?}}` | Runs the workflow. `fields` names inputs, or `{name, label?, kind?, options?, placeholder?}` objects, that the person fills in first: one short text field (a string with no `format`) draws inline as an ask field; anything else opens a popover under the button with only those fields, filled from the last run. Labels and options come from `input_schema`. |
| `{"ask": {"agent", "message"?}}` | Opens a chat with the agent and puts the message in the composer. |

## House style

The seven default widgets follow one pattern, and the Architect's presets aim for it too:

- **A headline first.** A row of one to three `Stat`s, or a `Text` title with a caption under it. Counts come from the workflow's own code steps, never from a model's guess.
- **One body.** At most one `List`, `Timeline` or `Table`, limited to 3 to 5 rows, with its own `empty_text` written for that widget ("Nothing needs a reply."). A capped `Markdown` summary is the only free text.
- **One caption.** A single `Text` caption at the foot, at most two lines.
- **Icons from one family.** Outline SF Symbols from the catalog, one per widget, matching the workflow's subject.
- **Half unless it needs the room.** A table with three columns is `full`; everything else is `half`.
- **A capture field for one short input.** A `run` `Button` whose `fields` are a single short text input draws as a field with a send button inside the widget (`WidgetAskField`). More fields, or a choice or switch, open the run form in a popover anchored to the button.

## Validation

`WidgetValidator` checks shape (components, properties, ids, limits) and bindings against `output_schema`: paths that point at nothing, values of the wrong type for their component, `run` inputs the workflow does not take, and a `sample` that does not match the schema. Any of these blocks saving the workflow (`WorkflowValidator.saveIssues`), but never a run, a test, or an import. Lints only warn: a missing sample, a widget that reads nothing, a literal that looks like a path or matches an output field name, `${}` outside `formatString` or `pluralize`, and dotted paths.

## Which run a widget shows

A widget shows the newest finished run. It leaves out Architect tests, runs made as a step of another workflow, and, when `run_input` is set, runs made with other input. A cancelled run changes nothing. When no path the widget reads resolves against the run's output, for example a result from before the output changed shape, it draws as the Last result card.

On the board, an `Image` or `FileChip` draws only a file the run wrote or one in the workflow's declared folders. Previews (the Architect, Add widget, and the import review) draw sample data no run made, so they show a file's name and an image placeholder instead.

## Spaces

Home's board is one of several. Main window → Spaces lists Home, the default Space, then the Spaces the person makes, each a named board of widgets (`SpaceBoardStore`). Home's entries stay under `home.board.widgets`; Spaces are an ordered list under `spaces.boards`, each `{ id, name, entries }`, in the same per-Instance preferences. Every board call names its board (`.home` or `.space(id)`). The same widget can sit on Home and on several Spaces, once per board. Starter widgets and offers (the Architect, the save dialog, setup) only ever add to Home. A workflow that is uninstalled, or a widget it no longer has, leaves every board. `osaurus://spaces/<id>` opens one Space; a Space that is gone shows Home.

## The Architect

The Architect writes widgets with `set_widget` (by id; a `preset`, `parts`, or a full `widget`) and `remove_widget`, and only after the person asks. Presets (`WidgetPreset`) are `stat`, `list`, `grouped_list`, `table`, `chart`, `digest`, `agenda`, `progress`, `media`, `quick_action`, and `capture`. `parts` stacks 2 to 4 presets in one widget. The draft's `widget_preview` gives one line per component, resolved against the last test or the sample, so the model can check what the widget will show. A patch whose `sample` equals the last test's output is refused, because a sample is made up and must not carry real results.

## Tests and evals

Unit tests are in `Packages/OsaurusCore/Tests/Home/Widgets/` and `Tests/Workflow/ArchitectWidgetTests.swift`. `WidgetFixtures/` holds one example workflow per common shape (a stock ticker, a mail list, a table, meeting prep, a capture form, and more); `WidgetRenderFixtureTests` draws every preset and every example at both sizes over full, sparse and empty data, and writes the pictures to `WIDGET_RENDER_DIR` when it is set. The Architect's widget evals are the `widget-*` cases in `Packages/OsaurusEvals/Suites/Architect/`.
