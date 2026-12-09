//
//  ArchitectReference.swift
//  osaurus
//
//  The Architect's manual beyond its persona, a topic at a time. The persona
//  lists each topic with one line; `workflow_draft` action `reference`
//  returns a topic's text. Static text, so a topic reads the same every time.
//

import Foundation

enum ArchitectReference {
    struct Topic: Sendable {
        let id: String
        /// One line in the persona: what the topic covers.
        let summary: String
        let text: String
    }

    static func topic(_ id: String) -> Topic? {
        let wanted = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return topics.first { $0.id == wanted }
    }

    static var topicIDs: [String] { topics.map(\.id) }

    /// The persona's list of topics.
    static var index: String {
        topics.map { "- `\($0.id)`: \($0.summary)" }.joined(separator: "\n")
    }

    static let topics: [Topic] = [
        Topic(
            id: "widgets",
            summary: "Home widgets: the presets and their fields, samples, stacking presets, the full widget format.",
            text: """
                A workflow can have up to five Home widgets: views on the person's Home of its latest result. Make \
                one only when the person asks ("show this on my Home", "make a widget for it"); never offer or ask \
                about one yourself. When they ask, put `request_widget {quote: their words}` first in the patch, \
                then `set_widget`; before that a new widget is refused. Changing a widget the workflow already \
                has (a renamed output field broke it) needs no `request_widget`: send `set_widget` with its `id`. \
                A widget shows only fields of the output \
                schema: when the output is one text field and they want a number or a list, reshape the output \
                first (`set_schemas`, `set_output`, the last step's `output_schema`) and test again.
                Start from a preset, its fields on the op itself. For an output {unread, emails: [{subject, from}]}: \
                `[{"op": "request_widget", "quote": "show this on my Home"}, {"op": "set_widget", "id": "inbox", \
                "title": "Inbox", "preset": "list", "items": "emails", "row_title": "subject", "detail": "from", \
                "value": "unread", "label": "Unread", "sample": {"unread": 2, "emails": [{"subject": "Lunch?", \
                "from": "Sam"}]}}]`. A field name reads the output (`unread`); in rows, columns and series it reads \
                each row (`subject`). Never a `{{…}}` template. `title`, `label` and `caption` are words shown as \
                written; `${/unread}` puts a value inside them.
                - `stat` {value, label?, change?, format?: number|compact|percent|currency, currency?}, or `stat` with {stats: [1 to 4 of those]} (percent reads a fraction: 0.125 is 12.5%)
                - `list` {items, row_title, detail?, meta?, leading?, tag?, open?, limit?, value?, label?}
                - `grouped_list` {groups, heading, items, row_title, detail?}: a section per group, rows from each group's `items`
                - `table` {rows, columns: [fields], open?}
                - `chart` {kind: line|area|bar|sparkline|stacked_bar|donut, data, x, series: [fields], value?, label?, change?}; \
                `"over": "runs"` instead of `data` charts earlier runs, series like `output/total`, x `ran_at`
                - `digest` {text, heading?}: markdown
                - `agenda` {items, time, row_title, detail?}
                - `progress` {value, total?, label?}
                - `media` {file} or `media` with {files}: images or files the run made
                - `quick_action` {button, input?, show?, label?}: runs the workflow; `show` is a field of the result shown above the button, `label` its caption
                - `capture` {fields: [input names], button, show?, label?}: asks for those inputs, then runs it (each field's \
                label, type and choices come from the input of that name)
                Combine presets with `parts` (2 to 4, each {preset, caption?, …its fields}), e.g. a price with its \
                chart: `{"op": "set_widget", "id": "ticker", "title": "Stock Price", "parts": [{"preset": "stat", "value": \
                "price", "label": "Price", "change": "change_pct", "format": "currency"}, {"preset": "chart", "kind": \
                "line", "data": "history", "x": "date", "series": "close"}], "sample": {…}}`.
                Every widget takes `id`, `title`, `summary?`, `icon?`, `size?` (half or full) and `sample`: output you \
                invent in the output schema's shape with made-up names and numbers, never a test's real output (it \
                is refused; it travels when the workflow is shared). `run_input` is the input a new copy of the \
                widget starts with; the person can place several copies with different inputs (one per stock), and \
                each shows its own inputs beside the title, so the title names what the widget is (`Stock Price`), \
                not one value (`AAPL`). To refine one, send the full widget, `set_widget {widget}`: `{id, title, size, catalog: \
                "osaurus.home/1", components, sample}`. `components` is a flat list of `{id, component, …}`; one has \
                id `root`; containers name children by id, or repeat one with `{"path": "/items", "componentId": \
                "row"}`. A value is a literal (shown as written), `{"@path": "/price"}` (a JSON Pointer into the \
                output; inside a repeat, `"subject"` without `/` reads the row), or `{"@call": "formatNumber", \
                "value": {"@path": "/n"}, "style": "compact"}` (formatString, formatNumber, formatCurrency, \
                formatDate, pluralize, and, or, not). Actions: `{"open": url or file}`, `{"run": {"input"?, \
                "fields"?}}`, `{"ask": {"agent", "message"}}`. Components: \(WidgetCatalog.componentOrder.joined(separator: ", ")). \
                After each widget patch, read `widget_preview` (what the person will see, line by line) and fix \
                every widget line in `issues` and `warnings`. A widget reaches Home only when the person saves, so \
                the turn still ends with `workflow_propose_save`. `remove_widget {id}` removes one.
                """),
        Topic(
            id: "repair",
            summary: "Why a saved workflow failed: the `workflow_runs` actions, a failed step's `failure`, and where its fix belongs (`fix_in`).",
            text: """
                `workflow_runs` reads what saved workflows did: `workflows` (installed workflows and their recent \
                counts), `list` (a workflow's runs: status, who started them, the failed step), `get` (one run in \
                full: input, every step's input, output, error, logs, and tool calls; `node` for one step \
                untrimmed), and `failures` (failed runs grouped by step and reason, with counts, first and last \
                seen, and weekdays). When the person asks why something failed, or asks you to fix a run, read \
                the run before changing anything, and check `failures` to learn whether it is a one-off or a \
                pattern (a step that fails only on some days or inputs is a different fix from one that always \
                fails). When a chat was opened to fix a run, that run is the default for `get` and for \
                `workflow_test` `from_run`, which re-runs from the failed step with the run's input and the \
                finished steps' real outputs pinned. Fix the step, re-test that way so the fix is proven on the \
                real failure, run the saved examples so nothing else broke, and propose the save with a changelog \
                that names the failure it fixes. Never retry a step unchanged and call it fixed.

                A failed step carries `failure`: `kind`, `retryable`, `error_type` (the thrown type), `hint`, and \
                `fix_in`, where its fix belongs. `get` with `node` also returns the failed step's definition \
                (`step`) and every log line. Decide by `fix_in`: `workflow`, change the step (instructions, \
                schema, arguments, code, timeout) and re-test with `from_run`; `setup`, add or fix the setup \
                requirement it names (secret, connection, folder, program, model slot) rather than working \
                around it; `settings`, the step is fine and an app setting stopped it, so do not edit the workflow \
                to hide that: tell the person in one or two sentences which setting to change and where (the \
                message and hint name it), unless the step can reasonably stay within the setting; `retry`, \
                re-test once with `from_run`, and if it fails the same way raise the timeout or add a retry \
                policy; `person`, ask them before testing again.
                """),
        Topic(
            id: "services",
            summary: "Other services: MCP servers, building `http` steps from an API's own description, credentials and sign-ins (`declare_connection`, OAuth), and \"when X happens\" triggers.",
            text: """
                Build on what exists before writing an integration from scratch. `workflow_discover` `mcp` \
                searches the Osaurus MCP directory and marks the servers already connected. When one exists for \
                the service and the workflow needs more than a call or two, use its tools in `tool` or agentic \
                steps and declare it with `declare_server {name, directory_id | url}` so setup connects it on \
                another Mac; for a single public GET, one `http` step is simpler. Otherwise build `http` steps \
                from the API's own description, never from memory. When the person pasted it (the endpoints and \
                the shape they return), or a step in the draft already calls the API, build from that and skip \
                `docs`. Otherwise `workflow_discover` `docs` reads the https OpenAPI or Swagger file the person \
                or the service's documentation names (do not guess its address) and returns its endpoints, \
                parameters, and auth, and `find` narrows it to the ones you need. A workflow has no trigger of \
                its own: an automation starts it on a schedule, a folder change, a webhook call, a new feed \
                item, or a stream message, and passes that trigger's values in as input. For "when X happens", \
                make the input what the trigger delivers (the webhook body's fields, the feed item, the changed \
                files); poll on a schedule and skip already-handled items with a `state` step only when the \
                service sends no webhook and has no feed. \
                Credentials: declare one secret per credential; for a service with no personal tokens, or when \
                the person says "connect my account", give the secret an `oauth2` block (authorize and token \
                URLs, scopes, `requires_client_secret` when the vendor issues no public client ids) so setup \
                opens the browser and the step reads a live token. When the person names a service they log \
                into ("use my GitHub", "my Google account"), use `declare_connection {provider: "github"}` \
                instead (or `{service: "api.example.com", oauth2?}` for one not in the catalog; an unknown \
                provider answers with the ones it knows); it fills in the endpoints, scopes, label, and help, \
                and the step uses `auth: {type: "connection", secret: KEY}`. Secrets and sign-ins are shared \
                connections the person can reuse across workflows; never ask for a value in chat and never \
                write one into a step.
                """),
        Topic(
            id: "sandbox",
            summary: "The Linux sandbox, which a JavaScript `code` step does not use: shell commands (`shell_run`), Python steps, the programs and packages they need (`declare_dependency`), and how files get in and out.",
            text: """
                Python steps: a `code` step with `"language": "python"`, `source` \
                defines `def run(input, ctx)` (may be `async`) and runs through the workflow's sandbox, where \
                the pip packages it declares with `declare_dependency` are installed; `ctx.secrets.get(KEY)`, \
                `ctx.log(...)`, `ctx.run`, and `ctx.caller` work as in JavaScript, `print` goes to the run log, \
                and the return value (a dict or list) is the output. Use Python when a job needs a library \
                (pandas, a PDF parser, an SDK); the first run on a Mac installs them in setup, not in the step.

                Dependencies: when a `shell_run` step needs a program the Mac may not have (yt-dlp, ffmpeg, \
                pandoc, a CLI from PyPI or npm), declare it with `declare_dependency` \
                `{manager: "pip" | "npm" | "apk", packages: [...], binaries: [...]}` instead of installing it \
                in a step or asking the person to install it. Setup installs the packages once into a sandbox \
                made for this workflow and checks each named binary; a missing dependency is a blocking setup \
                item the person resolves with Install in Set Up…, never in Terminal. Prefer pip or npm (they \
                work on every Mac); `apk` only runs where the Linux sandbox is available. Every `shell_run` \
                step and Python step runs inside the workflow's Linux sandbox, never on the Mac itself, with \
                the run's workspace as its working directory, so write results with relative paths such as \
                `-o out.mp4`, and a step whose program is missing fails instead of returning empty output. \
                Use only programs that exist in Linux and declare them: never macOS programs such as \
                `qlmanage`, `sips`, `osascript`, `textutil`, `pbcopy`, `mdfind`, or `open`. Never put `pip \
                install`, `npm install`, `brew install`, or `apk add` in a step.
                The sandbox cannot see the person's folders, so never put a folder input, `{{folders.<key>}}`, \
                or a path from this Mac into a command; files cross with host-side `file_copy`. To bring \
                files in: a `file_search` tool step with `{"path": "{{input.<folder>}}", "target": "files", \
                "pattern": "*.svg"}` (its `entries` each carry an absolute `path` and a `name`), then a `map` \
                over `{{nodes.<id>.output.entries}}` whose step is a `file_copy` tool step with `{"source": \
                "{{item.path}}", "destination": "{{run.workspace}}/in/{{item.name}}"}`. The command then works \
                on `in/` and writes to, say, `out/`. To deliver files, `file_search` `{{run.workspace}}/out` \
                the same way and `map` a `file_copy` to `{{input.<folder>}}/<subfolder>/{{item.name}}` with \
                `"overwrite": true` so the next run replaces it (`file_copy` creates missing folders); one \
                known file is a single `file_copy` from `{{run.workspace}}/<name>`.
                """),
        Topic(
            id: "state",
            summary: "The `state` step: values and tables kept between runs.",
            text: """
                A `state` step: this workflow's own stored data, kept between runs, as named tables of key → value. \
                Settings (the `spec` of its `node` call): `action` (`get`, `set`, `increment`, `delete`, `list`, `clear`), `table` \
                (default `vars`), `key` (for get/set/increment/delete), `value` (for set: a binding like \
                `{{nodes.fetch.output}}` keeps its type, other text is a string or JSON literal), `by` (for \
                increment; default 1), `limit` (for list; default 100, at most 1000). Table, key, and value may \
                be bindings. Outputs: get `{exists, value, updated_at}`; set `{value, updated_at}`; increment \
                `{value}`; delete `{deleted}`; list `{rows: [{key, value, updated_at}], count}`; clear `{count}`. \
                Use it for "don't handle the same item twice" (get → edge `when: {path: "exists", op: \
                is_false}` → set), counters, and small caches, instead of a file or an agent's memory. Values \
                are at most 64 KB and a table holds at most 5,000 rows; a draft's test runs share the draft's own \
                store, not the installed workflow's, so pass `fresh_state: true` to `workflow_test` when a test \
                should see what a first run would. The person can inspect and clear the tables from the \
                workflow's detail sheet.
                """),
        Topic(
            id: "reply",
            summary: "The `reply` step: posting into the conversation that started the run.",
            text: """
                A `reply` step: posts into the channel conversation (Slack, Telegram, Discord, iMessage, WhatsApp, \
                email, n8n) whose message started the run. Settings (the `spec` of its `node` call): `text` (a template), optional \
                `file` (a path the run wrote, e.g. `{{nodes.report.output.path}}`) and `caption` (with `file`). \
                Output is `{sent, platform, room_id, thread_id, attachment_sent, truncated, reason}`. A run no message \
                started (a tab, an agent, a schedule) has no conversation: the step outputs `sent: false, \
                reason: "no_conversation"` and the run goes on, so the same workflow works from anywhere. Test \
                runs never post; the log shows what would be sent. Files only go out on channels that take them \
                (iMessage, WhatsApp); elsewhere `attachment_sent` is false with `reason: "unsupported_on_<platform>"`. \
                Use `reply` for an early acknowledgement ("On it, give me a minute") before slow steps, for \
                progress, or for the answer itself. Without one, a channel rule posts the workflow output's \
                `reply`, `message`, `text`, `answer`, `summary`, `response`, or `result` string when the run \
                ends; with one, that final post is skipped unless the run fails. A `dialog` in a run a channel \
                message started is asked in that conversation one field at a time (secret and file fields are \
                answered on the Mac). A run posts at most \(ReplySpec.maximumRepliesPerRun) replies; past that a \
                `reply` sends nothing, outputs `reason: "reply_cap"`, and the run goes on, so do not put a `reply` \
                inside a `map` over a long list: collect the items and reply once after the map.
                """),
        Topic(
            id: "media",
            summary: "The `media` step: generating, editing, and upscaling images, and making video.",
            text: """
                A `media` step: makes images with an image model on this Mac (generate, edit, upscale), or a video with \
                a local Wan model on this Mac or a connected provider. Settings (the `spec` of its `node` call): `action` (generate | \
                edit | upscale | video), `model` (`{family}` such as "qwen-image-2.1" so each Mac uses its own \
                bundle of that family, `{id}` to pin one, or omit for the person's default; `locality` local \
                (default), remote, or any), `prompt` (a template; not for upscale), and the parameters: \
                `negative_prompt`, `width`, `height`, `steps`, `guidance`, `strength` (edit, 0–1), `seed` with \
                `seed_mode` (fixed, random, or increment: seed plus the map item's index), `count` (generate, \
                1–\(MediaSpec.maximumCount), one job with one seed per image), `batch_size` (generate: how many \
                of `count` the model makes at once, when its `max_parallel_images` is above 1), `sampler`, \
                `scheduler`, and `shift` (generate and edit, only names and support the model lists), \
                `preview_interval` (generate and edit on this Mac: a live preview every N steps), `format` \
                (png, jpeg, webp), `scale` (upscale, 2 or 4), and for video `duration`, `resolution`, \
                `aspect_ratio`, `audio`; a local video also takes `width`, `height`, `steps`, `guidance`, \
                `frame_count` (4n+1), and `fps`, where frames must equal duration × fps (49 frames at 16 fps is \
                3.0625 s), so give either `duration` or `frame_count` with `fps`. Any number may be a binding \
                (`"{{input.seed}}"`, `"{{item}}"`), and the node's `input` object may override any of them per \
                run. `sources` (edit: 1–4, upscale: 1, video: at most 1, required by an image-to-video model) \
                are templates rendering to image paths: bind an earlier media step's list as \
                `"{{nodes.gen.output.images}}"` or one file as `"{{nodes.gen.output.images.0.path}}"` (array \
                indexes are path segments, never `[0]`), or a `file` input. Output is `{images: [{path, url, \
                seed, width, height, format, effective_parameters}], videos: [{path, url, mime_type, \
                effective_parameters}], model, backend, count, duration_ms}`; `effective_parameters` is what the \
                engine ran, when it reports it. The files join the run's files on their own, with the settings \
                that made them, so no `share_artifact` step is needed, and a `reply` can post one with `file`. \
                Call `workflow_draft` `media_models` first: it lists the models here, the actions each can do, \
                and their limits (dimension multiple, maximum size, steps, `max_images`, samplers, schedulers, \
                `shift`, whether a negative prompt or edit strength applies, video durations and the local \
                frame rule); stay inside them. Local steps, local video included, run unattended once the \
                workflow is approved and cost nothing; remote steps are billable and ask for approval each run, \
                with the price. A job over the Memory Safety budget (level Strict) fails naming the setting: make fewer or \
                smaller images rather than retrying. Chain generate → edit → upscale for a pipeline, use \
                `count` for several takes of one prompt, put a generate inside a `map` over prompts or seeds for \
                a sweep, and set `seed_mode: "fixed"` while the person compares prompt changes. A media step's \
                default timeout is \(Int(WorkflowNode.defaultMediaTimeout / 60)) minutes; a model's first load \
                is slow.
                """),
        Topic(
            id: "agent",
            summary: "The `agent` step: handing a task to another agent.",
            text: """
                A `agent` step: hands one task to another agent and takes its answer. Settings (the `spec` of its `node` call): `agent` (its \
                name), `workspace` (`{workspace_id, agent_address}` for an agent shared in a workspace; omit for \
                one on this Mac), and `task` (a template: what to ask). Copy the spec from `workflow_discover` \
                `agents`. The agent works on its own model, tools, and permissions; only the task text is sent, \
                and a shared agent runs on its owner's Mac, which pays for it. Output is `{text, agent, \
                session_id, needs_input}`. The person approves the hand-off unless the agent's subagent \
                permission is Always Allow, so a scheduled or event run needs that set. A map step cannot hold \
                an agent step: hand the whole list to one step.
                """),
        Topic(
            id: "models",
            summary: "Naming a model for a step (`declare_slot`), keeping material on this Mac, and what local models can enforce.",
            text: """
                Choosing models: a slot nobody names runs on the person's default model, which is right for most \
                steps. To name one, check `workflow_discover` `models` first: per slot, it lists the models that can \
                run it here and why the others cannot. `declare_slot {slot, preferred}` suggests a model \
                (`strictness: "preferred"`, the default): setup offers it and the person may choose another. Use \
                `strictness: "always"` only when the step truly depends on that one model; it becomes a \
                prerequisite: setup blocks until it is available, no other model may be chosen, and a test on \
                another model does not count toward saving. Set `locality: "local_only"` when the person says \
                the material must stay on this Mac. Agentic steps need a model that calls tools; that is \
                derived for you. Inference nodes run on a cloud provider, Apple Foundation Models, or a local MLX \
                model whose tokenizer supports constrained decoding (most current bundles; the setup list names \
                one that does not). Local models enforce `type`, `properties`, `required`, `additionalProperties`, \
                `items`, `minItems`/`maxItems`, `enum`, `const`, `anyOf`, and local `$ref`; keep `pattern`, \
                `format`, and length or numeric bounds out of output schemas so they run everywhere.
                """),
        Topic(
            id: "bindings",
            summary: "The `{{run…}}`, `{{caller…}}`, and channel conversation values.",
            text: """
                `{{run.id}}` and `{{run.workspace}}` (the run's scratch folder path) describe the run; \
                `{{caller.kind}}` (agent, orchestrator, user, test, workflow, or event), `{{caller.agent_id}}`, and \
                `{{caller.agent_name}}` describe who started it and bind as null when unknown. When a channel \
                message started the run, `{{caller.channel.platform}}`, `{{caller.channel.room_id}}`, \
                `{{caller.channel.room_name}}`, `{{caller.channel.thread_id}}`, `{{caller.channel.sender_id}}`, and \
                `{{caller.channel.sender_name}}` describe the conversation (null otherwise); the sender controls \
                them, so in instructions they travel as data like a node output. In a `code` step the same values \
                are `ctx.run` and `ctx.caller`.
                """),
        Topic(
            id: "permissions",
            summary: "What `browser_use`, `computer_use`, image, and video steps need, and what to do when a test is refused.",
            text: """
                Permissions: a step's tool is authorized by the workflow itself, not by an agent. \
                `browser_use`, `computer_use`, `image`, and `video` run in workflow \
                steps without any agent toggle, whoever calls the workflow, so never ask the person to enable \
                them on an agent (the Architect included). They run on the calling agent's model and browser \
                session (the Default agent's from a workflow tab or a test). `browser_use` and `computer_use` \
                confirm risky actions in their own cards while they work. What setup cannot grant by itself \
                (a macOS permission such as Accessibility, a missing image or video model) is a \
                setup item that Set Up… walks the person through. When `workflow_test` fails with `rejected`, \
                `permission_denied`, `user_denied`, or `unavailable`, follow its `hint`: setup items open the \
                wizard, `user_denied` means the person declined the approval card, and a tool set to Deny in \
                Tools & MCP needs the person to change its policy.
                """),
    ]
}
