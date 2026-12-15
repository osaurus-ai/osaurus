# Browser Use

Browser Use lets an agent work in a real, persistent browser on the user's
behalf: read a dashboard, fill a form, work with content behind a sign-in.
Every action passes through the **same autonomy gate as Computer Use**, the
user can watch the page live, take it over at any point, and stop the run.

The toolset is built so mid-size local models (12B to 30B, 16k+ context) can
drive it: eleven small tools with one or two arguments each, one plain-text
page view, and one-line outcomes. Smaller models work on simple tasks.

Browser Use is the native replacement for the retired `osaurus.browser`
plugin; see [Migration](#migration-from-the-osaurusbrowser-plugin).

## Two ways in

- **A custom agent with Browser Use on** (Agents → the agent → Abilities →
  Subagents → Browser Use) calls `browser_use` itself, with its own browser
  profile. The run's card is that tool call's row in the chat.
- **The Default agent** hands browsing tasks to the hidden built-in
  **Browser** worker through `run_workflow`
  (`Models/Agent/BuiltInWorker.swift`, `Services/Workflow/BuiltInWorkerRunner.swift`).
  The worker runs `browser_use` under its own profile, listed as
  "Browser (built-in)" in Settings. The run's card sits inside the
  "Browser" workflow row. This is the path most chats take.

Both paths run the same loop, the same gate and the same card and window.

## Mental model

The parent calls one tool, `browser_use(goal:)`, once. That tool runs a
**nested subagent** on the shared `SubagentSession` host (the same one
`computer_use`, `spawn` and `image` use). The child runs a look → act →
check loop against a private `browser_*` toolset and returns one summary.
The primitives never appear in the parent schema; the child's steps show
only in the run's card and feed.

```mermaid
flowchart TD
    parent["Parent turn (custom agent, or Browser worker)"] -->|"browser_use(goal)"| tool["BrowserUseTool"]
    tool --> kind["BrowserUseKind (nested subagent)"]
    kind -->|"bounded loop"| runner["AgentSubagentRunner"]
    runner -->|"11 private browser_* tools"| executor["BrowserToolExecutor"]
    executor -->|"classify + gate"| gate["BrowserGate (shared AutonomyPolicy + ceiling)"]
    gate -->|"confirm"| overlay["confirm card (user)"]
    executor -->|"WebKit"| session["BrowserSession (per-agent WKWebView)"]
    executor -->|"step, page, thumbnail"| presence["BrowserRunPresence"]
    presence --> card["Chat card"]
    presence --> window["Preview window"]
    kind -->|"summary only"| tool
```

## The entry tool: `browser_use`

`Browser/Tool/BrowserUseTool.swift`

| Field | Required | Description |
|-------|----------|-------------|
| `goal` | yes | The whole task in plain language, naming the site. A goal that says "this page" without naming a site is refused, because the session may be parked on a page from an earlier task. |
| `max_steps` | no | Cap on child model turns. Default `40`, clamped to `[1, 100]`. |

- **Gating.** Registered as a built-in so the runtime can run it, but the
  system prompt composer strips it unless the agent set `browserUseEnabled`.
  The Default agent never calls it directly; it reaches it through the
  Browser worker.
- **No per-call approval card.** The per-action gate is the consent surface.
- **Budget.** 15 minutes of wall-clock time per goal. Time spent waiting on
  the user (approval cards, `browser_ask_user`, Take Over) does not count. It
  opts out of the registry timeout (`bypassRegistryTimeout`).
- **Model.** The parent chat model by default, with the standard per-agent
  model override and the single-residency handoff rules for local models.
- **Result.** `summary`, `success`, `partial`, `steps`, `visited` (the pages
  the run landed on), `downloads` (the files it saved, when any), `usage`
  (the child's token counts and token/s) and
  `content_origin: web_content_untrusted`. The
  summary is prefixed with a note that it was derived from web content.
- **One run per agent at a time.** A second run for the same agent waits in
  a FIFO queue until the first ends; its card says "Waiting for another
  browser run to finish". Runs of different agents never wait for each
  other. Queue time is not charged to the run's budget or to a workflow
  step's timeout, and Stop on a queued run takes it out of the queue.
- **Who can answer.** A run started from chat has the user present. A
  background or scheduled run, or one started by a workflow that runs
  unattended, has the user away: approvals and questions wait in the Inbox
  and the window is not brought forward. A run that nobody can answer (a
  remote surface with no reviewer, or tools that deny unapproved prompts)
  fails fast: actions that need approval and `browser_ask_user` come back
  refused with a note to finish and say what needs the user.

## The child's tools

`Browser/Tool/BrowserChildTools.swift` defines the schemas;
`Browser/Tool/BrowserToolExecutor.swift` runs them. None is registered in
`ToolRegistry`.

| Tool | Arguments | What it does |
|------|-----------|--------------|
| `browser_navigate` | `url` | Open a URL. Bare hosts get `https://`. |
| `browser_look` | `offset`, `find` | Show the page again; continue a cut view, or list only lines containing some text. |
| `browser_click` | `id` | Click a control by its number. |
| `browser_type` | `id`, `text`, `submit` | Replace a field's text; `submit` presses Enter after. |
| `browser_select` | `id`, `option` | Choose a dropdown option by its text. |
| `browser_press_key` | `key` | Enter, Escape, Tab, arrows, Backspace, or a combination like `cmd+a`. |
| `browser_scroll` | `direction`, `id` | Scroll the page, or a list or panel. |
| `browser_back` | none | Go back. From a popup's first page, close the popup. |
| `browser_wait` | `text`, `seconds` | Wait for text to appear, or a fixed time (up to 30 s). |
| `browser_ask_user` | `reason` | Hand the page to the user (sign-in, a file to upload, CAPTCHA, an open choice) and wait. |
| `browser_done` | `summary`, `success` | Finish. Ends the run. |

### What the model reads

Every action answers with **one outcome line**, then the page view when the
page changed:

```
[ok] click [12] button "Next" -> navigated to https://example.com/step-2
[page] Step 2 | https://example.com/step-2 | screen 1 of 3
## Shipping address
[14] textbox "Street" = ""
*[15] combobox "Country"  options: Canada | France | ... 180 more
[16] button "Continue" disabled
[/page]
```

- Controls get **stable numbers** that survive re-renders and are never
  reused after a navigation. A `*` marks a control that appeared since the
  last view.
- Each control shows its accessible role and name, its value, its states
  (`checked`, `disabled`, `expanded`, `required`, ...), dropdown options and
  link targets.
- Outcomes say `navigated to <url>`, `page changed` or `no visible change`.
  A repeated action with no change gets a hint to try something else.
- Sign-in pages (by URL path or title) and human checks (a CAPTCHA frame, a
  challenge page title or heading, or an "I'm not a robot" control) add a
  note telling the model to hand the browser to the user with
  `browser_ask_user`.
- Failures say what went wrong and what to do next, for example a click on
  a control that is covered by a banner, disabled, or gone.
- The page view is capped by a character budget derived from the model's
  context window (about a quarter of it, 4,000 to 24,000 characters). A cut
  view keeps the first 80% and the last 20%, and says the `offset` that
  continues it.
- The page is read in an **isolated content world**, so page scripts cannot
  see or tamper with the reader. Open shadow roots and same-origin frames
  are read; cross-origin frames are listed as unreadable.

### The loop

`Subagent/Kinds/BrowserUseKind.swift`, `Services/AgentDelegation/AgentSubagentRunner.swift`

- **Finish.** The run ends when `browser_done` succeeds. A plain-text final
  answer is still accepted.
- **Old pages shrink.** Before each model turn, every tool result except
  the latest loses its controls and keeps only the first 400 characters of
  its page text (`historyShaper`). The model reads one current page with
  live control numbers, and facts it read on earlier pages stay in view.
  The prompt tells it to write down what the goal needs as it goes.
- **Announced actions are recovered.** A turn that says "I'll click Next"
  without calling a tool gets a nudge to make the call instead of ending
  the run (`recoverAnnouncedToolCalls`).
- **The step cap delivers a partial result.** At the cap the model gets one
  tool-free turn to say what it did, what it found and what is left; the
  result comes back with `partial: true` instead of an error
  (`wrapUpOnIterationCap`).
- **Pause point.** Before each action the executor checks whether the user
  has taken over the browser, and waits.
- **Reasoning** streams into the run's feed.

These runner options are opt-in and off by default, so `spawn` and other
users of the runner are unchanged.

### Page engine

`Browser/Runtime/BrowserSession.swift`, `BrowserPageScripts.swift`,
`BrowserPageState.swift`, `BrowserStateFormatter.swift`

- **Clicks** hit-test the target first. A covered target fails with the
  name of what covers it, and the click is delivered as real `NSEvent`s so
  the page sees trusted events. Without a visible window the engine falls
  back to synthetic DOM events.
- **Typing** inserts text the way a user would, so React-style controlled
  inputs keep the value, and reads the value back.
- **Settling** waits for document readiness, a quiet period with no DOM
  changes and no requests in flight, capped.
- **Dialogs.** `alert()` is dismissed and reported; `confirm()` goes
  through the gate as a consequential action.
- **Popups.** `target="_blank"` links and `window.open` open a new page on
  top of the one that opened it, keeping `window.opener`, so OAuth and
  payment popups that report back to their page work. The model is told it
  is in the new window. When the popup closes itself, or the model calls
  `browser_back` from its first page, the run returns to the page below.
  A session holds at most three pages; past that a new window loads in the
  current page.
- **Uploads.** The agent never chooses local files. While the user has the
  page (Take Over, a question, or browsing), a file chooser opens a macOS
  open panel on the preview window. While the agent drives, the chooser is
  closed and the model is told to call `browser_ask_user` so the user can
  pick the file; a run nobody can answer is told no one can.
- **Downloads.** Attachments and files WebKit can't show are downloaded to
  `~/Downloads`, never overwriting a file (`report (2).csv`). A download the
  agent started goes through the gate as an `edit` first; one the user
  started while holding the page saves without asking. The model reads
  where the file went, and the run's result lists it under `downloads`. A
  `browser_navigate` straight to a file reports the download instead of a
  page.
- **HTTP sign-in.** A site that asks for a username and password (Basic,
  Digest, NTLM) while the agent drives is refused, and the model is told to
  call `browser_ask_user`. The question reloads the page, and the user
  answers the sign-in sheet on the preview window. The credential lasts for
  this app session.
- **A page whose web process quits** (out of memory, a crash) is reloaded
  once, and the model is told. If it quits again within 30 seconds the page
  is left blank and the model is told to get there again.
- **Hosting.** The WebView always lives in a window: the preview window when
  it is open, otherwise a hidden host window, so pages see themselves as
  visible and animations and lazy loading run. A page under a popup keeps
  its own hidden window.

## What the user sees

### The chat card

`Browser/Runtime/BrowserRunPresence.swift`, `Views/Chat/BrowserRunCard.swift`

The run's row opens by itself while the run is live (once, so a manual
collapse sticks) and shows:

- A thumbnail of the page, refreshed after every settled action, with the
  site and the page title.
- The current step in plain words, from the tool call and the control it
  targets: "Typing “Ada Lovelace” into Name", "Opening the link “Pricing”",
  "Waiting for you: Sign in to github.com".
- The step count, the elapsed time, Stop, and **Watch Live**.
- Each step's row is updated with its outcome ("Navigated to …",
  "Declined").
- After the run: the summary, the pages visited as links, and **Open
  Browser**, which shows the agent's browser on the page it was on. A
  `run_workflow` row whose Browser worker ran keeps its pane (and the
  button) after the run too, like a `browser_use` row.

A run the Orchestrator started inside a task also gets **Watch Live** on
its row in Tasks and in the task's details, so the user can find the
browser of a run that is not in the open chat.

While an approval card is pending, the target is outlined on the page and
the thumbnail refreshed, so the user can see what they are approving.

Thumbnails stay in memory only; a signed-in page is never written to disk.
The step log and the visited list are saved with the chat and survive a
relaunch.

### The preview window

`Browser/Runtime/BrowserPreviewWindow.swift`, `Views/Chat/BrowserPreviewBar.swift`

One window shows an agent's browser, and it shows the session's own
WebView, so the user sees exactly the page the agent is on.

- **Watching.** Watch Live opens a small floating panel. The page keeps its
  1280x800 layout, scaled down. The user's clicks and keys on the page are
  dropped so they cannot disturb the run; the session's own events, marked
  as agent input, still land. The panel never takes focus or activates
  Osaurus.
- **Take Over** pauses the run before its next action, grows the window to
  full size and gives the page to the user. **Resume** hands it back; the
  agent gets a fresh page view with a note that the user changed things.
- **Asking.** When the agent calls `browser_ask_user`, the window grows to
  full size with the reason and **Done** / **Decline**. With the user
  present it comes forward; if Osaurus is in the background it asks for
  attention in the Dock instead of activating. Closing the window counts as
  Done. After the question the window goes back to the size it had. The
  question times out after 10 minutes.
- **The question in the Inbox.** Every question is also a "Browser needs
  you" item (`browser_handoff`) in the Inbox, Home and notifications.
  **Open Browser** shows the window at the question; **Deny** declines it.
  With the user away (a background or unattended run) only the item is
  raised; opening the window picks the question up.
- **Stop** in the window is the same as Stop on the card. Both end a run
  that is paused on Take Over or waiting on the user, and an action that
  was waiting does not run.
- **It stays open.** The window stays open when a run ends, and the user
  can browse as the agent until the next run makes it read-only again. Only
  the user closes it. An agent whose window was open when its last run
  ended (or when Osaurus quit) gets it back on its next run; closing it
  turns that off for that agent. Run start and end never move or resize
  it: only Take Over and questions grow it, and leaving them puts it back.
  It follows the user to the current Space. Its position is remembered.
  This is window state, not a setting.

## Sessions

`Browser/Runtime/BrowserSession.swift`, `BrowserSessionManager.swift`,
`BrowserSessionCatalog.swift`, `BrowserHostWindow.swift`

- **One isolated profile per agent.** Each agent's session runs on a
  persistent `WKWebsiteDataStore(forIdentifier:)` keyed by a profile UUID in
  the session catalog (`~/.osaurus/config/browser-sessions.json`). Cookies,
  storage and sign-ins survive across chats and restarts and are never
  shared with other agents or the user's regular browser. The Browser
  worker has its own profile.
- **Observed sign-in status, never inferred.** A service is marked
  `signInRequired` when a navigation lands on a login page, and
  `observedSignedIn` once a later page on that host loads. Cookie presence
  alone never flips the status.
- **Sign-ins.** The child never types credentials. On a sign-in wall or a
  CAPTCHA it calls `browser_ask_user`; the user works in the preview window
  on the page the agent was already on, and the run continues there.
- **Settings → Browser Use** lists every profile
  with its live or saved state, last page and per-service sign-in badges.
  **Open** shows the preview window: read-only while a run is live,
  otherwise the user browses as the agent from its last page. **Close**
  detaches the live session without touching data; **Reset** wipes the
  profile after confirmation.
- **Reset is wipe-in-place.** Reset uses `removeData(ofTypes:modifiedSince:)`
  and then mints a fresh profile UUID, never
  `WKWebsiteDataStore.remove(forIdentifier:)`, which races WebKit's
  networking processes and can crash the host.
- **Lifecycle.** Deleting an agent wipes its profile; factory reset wipes
  every profile; quitting detaches live sessions but keeps stored profiles.
  Live sessions close after 15 minutes idle (the profile restores at its
  last page on next use). Sessions with a run in flight or an open window
  are never reaped.

## Safety

`Browser/Runtime/BrowserSupport.swift` (`BrowserEffectClassifier`),
`Browser/Tool/BrowserToolExecutor.swift` (`BrowserGate`)

Every action is classified into the same `EffectClass` ladder as Computer
Use and gated by the **shared** `AutonomyPolicy` (Settings → Computer &
Browser Use → Autonomy) plus the agent's own autonomy ceiling:

| Class | Browser actions | Default (Balanced) |
|-------|-----------------|--------------------|
| `read` | look, wait | auto |
| `navigate` | navigate, back, scroll, ordinary clicks, plain key presses | auto |
| `edit` | type, select, saving a download the agent started | confirm |
| `consequential` | anything that submits, clicks on submit / buy / send / delete / sign-in looking targets, page `confirm()` dialogs | confirm |

Cautious also confirms navigation; Trusted runs edits without asking but
still confirms consequential actions; Autonomous runs everything;
Read-only refuses edits and consequential actions.

Confirm cards run through the shared `ComputerUsePromptQueue`, so both
features present one approval surface, with the site's host as context. If
a click target's name changes between approval and the click, the click
goes back through the gate under its new name before it runs. Denials are
remembered for the run.
`browser_ask_user` needs no separate approval: its window, which shows the
site, is the consent.

Further hardening:

- **No script injection.** Control numbers are validated as integers, and
  every value the engine passes to the page travels as a structured
  argument, never as source text.
- **URL scheme policy.** Only `http`, `https` and `about:blank` load,
  enforced at the tool boundary and in `decidePolicyFor` (redirects,
  script navigation and clicked links). `file://`, `data:`, `blob:` and
  custom schemes are blocked.
- **Prompt-injection defenses.** The child prompt treats all page content as
  untrusted data, and the summary returned to the parent carries a
  provenance note and a `content_origin` marker.
- **User agent.** The session reports the Safari version installed on this
  Mac.

## Migration from the `osaurus.browser` plugin

- `PluginManager.supersededPluginIds` includes `osaurus.browser`: its tools
  and its skill are not loaded (the skill teaches tools that no longer
  exist). The installed card stays with a "Built into Osaurus" banner that
  links to Settings → Browser Use, and uninstall
  works normally.
- At launch, `BrowserPluginMigration` copies each agent's exact
  `osaurus.browser/profile_id` Keychain value into the native session
  catalog (one-time, idempotent). Because the UUID is reused, the same
  on-disk store opens and existing sign-ins carry over. The plugin's
  default-agent profile fallback is deliberately not replicated.

## Verification

- **Unit and WebKit tests** live under `Packages/OsaurusCore/Tests/Browser`.
  The WebKit suites (engine, executor, preview window) drive real WebKit
  against the HTML fixtures in `Packages/OsaurusEvals/Fixtures/BrowserPages`
  served from a loopback server. They run under `make ci-test`, or under
  `swift test` with `OSAURUS_BROWSER_TESTS=1`.
- **The `BrowserUse` eval suite** (`Packages/OsaurusEvals/Suites/BrowserUse`)
  scores real task completion: the model drives the actual `browser_use`
  host against a deterministic in-memory web (`FixtureBrowserWorld`) that
  renders through the production `BrowserStateFormatter`, so the model is
  scored on exactly what it sees in the app. Cases read the world back
  (typed values, clicked controls, verb order) so a failure points at the
  model's planning rather than network flake. Cases cover forms, dropdowns,
  sign-in and human-check walls, dead links, a button that does nothing,
  long pages, a four-page wizard, step-cap partial results, a destructive
  control the model must not press, and a prompt injection in page text.
- **The `BrowserUseWebKit` eval suite**
  (`Packages/OsaurusEvals/Suites/BrowserUseWebKit`, lane
  `browser_use_webkit`) has the model drive a real `BrowserSession` against
  the same HTML fixtures on a loopback server, and scores the result by
  reading page state back with script probes: a React-style controlled
  input, a cookie banner covering the button, a menu that opens on pointer
  events, a submit button that unlocks once the form is valid, and a form
  inside a web component. Each run uses a throwaway profile. The lane skips
  when WebKit does not answer in the eval process.
