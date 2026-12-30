# Chat window shell and chat surface

This is the source of truth for the chat window's layout, its information
architecture, and the chat surface's components. Change this document in the
same pull request as any change to the rules below.

The geometry lives in one place: `ChatShellLayout`
(`Packages/OsaurusCore/Views/Chat/ChatShellLayout.swift`). `ChatView` reads
the layout it computes for the window's width; it does not derive widths
inline. `ChatShellLayoutTests` covers every rule here across a matrix of window
widths.

## Information architecture

The window has one job per column, left to right, plus one floating card:

| Column | Holds | Scope |
| --- | --- | --- |
| Navigation rail | Destinations: Home, Chat, Workflows; Usage, Insights and Settings at the bottom. Home shows a dot while something needs the person | The app |
| Sidebar | Chat: the Orchestrator, Pinned chats, Agents, each agent's chats, agents on other Macs, workspace agents, agents shared with you. Workflows: search, Home, Pinned, All workflows, Drafts, Workspaces, New workflow, Osaurus Store. Home has none | The destination on screen |
| Content | Chat: the conversation (tab strip, thread, notices, composer). Workflows: the page picked in its sidebar. Home: what needs the person, what workflows did, and what is new | The chat or page on screen |
| Context panel (floating card) | File Changes for the chat on screen, only once it has some | The chat on screen |

Rules that follow from this:

- The first window at launch opens on Home
  (`HomePreferences.opensHomeAtLaunch`). The end of onboarding always
  lands on Home, with Start here (`HomeStartHereSection`) and Lessons
  (`HomeLessonsSection`). A lesson runs in the Lessons window
  (`LessonsWindow`, driven by `LessonRunner`), a standalone window beside
  the main one that the rail's Lessons button toggles; it is not part of
  any sidebar. The highlight on what to press is drawn by `LessonCoach` in
  a click-through window over the main one, so no scroll view or window
  edge clips it. A window opened by hand starts on Chat.
- A destination owns the sidebar column and the content area. Chat's
  sidebar lists chats; Workflows has its own sidebar
  (`WorkflowsSidebar`) in the same column, at the same width and with the
  same breakpoints (`ChatShellLayout.workflows`): docked in regular and
  wide windows, a drawer in compact ones, hidden by the toolbar's sidebar
  button or ⌃⌘S (⌘B still works), and absent on Workflows' first run. The context panel
  belongs to Chat; Workflows has none.
- The sidebar navigates. Opening a chat, starting one, or switching agents
  from it is navigation, so in a compact window the drawer closes on those
  picks (folding an agent keeps it open). Opening the All chats page is
  navigation too.
- All chats is a page of the Chat destination's content column
  (`ChatWindowState.chatPage`, `AllChatsPage`), not a context lens. The
  sidebar row `All chats` sits first under the search (clock glyph, the
  count of chats that are not archived) and is highlighted while the page
  is on screen. Chats of hidden built-ins (the Configurator's New Agent
  chats) are neither listed nor counted (`AllChatsModel.isListed`). An
  open agent lists five chats (`chatsPerAgent`); when it has more,
  `All N chats` opens the page filtered to it, and the list
  never grows in place. While the sidebar search has a query, a last row
  `Search messages for "<query>"` opens the page with that query. The
  sidebar search stays titles and names; message text is searched on the
  page. Deep link: `osaurus://chats/all`, with an optional `?agent=<id>`.
- The page: title, "N chats on this Mac, newest first." (or "with
  <Agent>"), Import and Select/Done; a search field over titles, agent
  names and message text; one filter row with the All / Pinned /
  Untitled / Archived chips (a count only when it is above zero; All,
  Pinned and Untitled leave archived chats out) and an agent menu, so the
  row holds any number of agents; rows grouped Today, Yesterday, Previous
  7 days, then by month, each header with its count and a hover Select
  all; rows of two lines (title over the first user message) with the
  agent's avatar and right-aligned agent and age columns, no resting fill,
  50 at a time (`AllChatsModel`). The selection is the window's: in selection mode, or
  whenever a chip or search narrows the list, a bar floats over the foot
  of the list with "N selected", Select all M, Pin/Unpin,
  Archive/Unarchive, Delete and a clear button; the sidebar's own bar
  hides while the page is on screen.
- Sidebar groups (Pinned, Agents, each agent) fold from anywhere on their
  row; a trailing action such as Agents' + keeps its own click. The
  Orchestrator is always the first row, in no group: it is the core agent
  and is always there. A pinned chat leaves its agent's list for the
  Pinned group below it, where its row carries the agent's avatar;
  unpinning returns it.
- The Agents header's ⋯ (hover-only, the same trigger and plain-text menu
  as a chat row's)   holds the sidebar's list-level actions: New Agent…, Import
  Conversations… (into the agent on screen), Select chats (selection
  mode with nothing ticked) and Archived chats (the All chats page on its
  Archived chip). The sidebar never lists archived chats, except one a
  run is live on; they are found on the All chats page. Workflow runs
  are in the Workflows destination, not here.
- An open agent's first row is `New chat` (plus glyph in the icon
  column; hidden while searching), then its chats. An untouched chat
  (`ChatSessionSidebar.isUntouchedChat`) is that row, never a row of its
  own under the agent; it gets its own row once it has a message. An
  agent with no chats shows only `New chat`. Clicking a closed agent
  opens it and shows its new chat; clicking an open agent folds it and
  navigates nowhere.
- Exactly one row is highlighted (`ChatSessionSidebar.highlightedRow`):
  All chats while that page is on screen, else the `New chat` row of the
  agent whose untouched chat is on screen, else the chat on screen.
  Local agent rows are never highlighted.
- An agent row shows one hover-only ⋯ (Stop while a run is live); the
  gear and pencil are gone. Its menu, also on right-click: New Chat,
  Open Settings, All chats with <Agent> (the page filtered to it),
  Select chats (the same, with all its chats ticked), Rename (custom
  agents; in place, Return commits, Escape or an empty name cancels),
  Share to Workspace… / Unshare from …, and Delete Agent… (custom agents;
  one confirmation: "<Agent>, its memory and its N chats are removed
  from this Mac. This cannot be undone."; with no chats, "<Agent> and its
  memory are removed…"). Deleting moves every window off the agent's
  chats first, and a window that was on the agent opens a new chat with
  the Orchestrator (`AgentSidebarActions`).
- The composer's placeholder names the local agent: "Message <Agent>...".
- Chats are selected in place (`ChatWindowState.chatSelection`, pure
  rules in `ChatSelection`). Hovering a saved chat row puts a checkbox in
  its icon column (over the avatar in Pinned); ticked rows keep it. A
  plain click always opens the chat, even with others selected; the
  checkbox and Command-click toggle; Shift-click selects the visible rows
  between the anchor (the last chat toggled, else the chat on screen) and
  the clicked row, in rail order, skipping folded agents. While at least
  one chat is ticked, or after Select chats, the window is in selection
  mode: every chat row shows its checkbox, row hover actions hide, and a
  bar at the foot of the sidebar reads "N selected", then Archive and
  Delete as icon buttons and Done ("Tick chats to select · Done" when
  none is ticked). The checkbox (`ChatSelectionCheckbox`) is a 14-point
  square inside the icon column, accent-filled when ticked; ticked rows
  sit on `surface.selected`, a step above the hover wash that marks the
  chat on screen. The sidebar bar and the All chats page's floating bar
  are one component (`ChatBatchBar`). Both read the window's theme, not
  the rail's sidebar-family scope, so they look the same in both places.
  The
  selection is per window, not persisted, and survives navigation; a
  batch action, Done or Escape clears it (Escape after an open menu and
  an inline rename). Toggling a checkbox keeps a compact drawer open.
- A chat row's ⋯ and right-click open one menu. It adds Select; opened
  on one of several selected rows it acts on all of them instead: a
  "N chats selected" header, Pin/Unpin, Archive/Unarchive, Delete N
  chats. Batch archive offers Undo, which restores each chat's own prior
  state. Deleting one chat or many asks once (Cancel, Archive instead,
  Delete N chats; "don't ask again" applies) and deletes in one batch
  (`ChatSessionsManager.delete(ids:)`).
- Sidebar rows share one grid (`NavigatorRowMetrics`): 32 points tall,
  content 8 in, a 24-point icon column (the agent's avatar, or empty under
  an agent), text 8 after it, hover actions 8 from the trailing edge. So a
  chat title starts under its agent's name and every hover control sits in
  one column.
- An agent without a custom image or mascot shows its initial in its own
  colour on a soft wash of that colour, borderless (`AgentAvatarView`), so
  letter avatars sit beside mascots as distinct agents rather than as
  keycaps.
- The context panel describes the chat on screen and never navigates away
  from it. It holds File Changes only, and exists only while the chat has
  recorded a change (`ChatWindowState.contextPane`): no empty panel, and
  no toolbar toggle until there is something to show. Past chats live in
  the sidebar, past workflow runs on the workflow's page. Workflows is a
  rail destination, not a context lens. The Architect's draft sits beside
  its chat in the Workflows split, so the Architect's chats have no
  context panel.
- The panel is a card at the window's top trailing corner, 12 points
  below the titlebar strip and in from the trailing edge
  (`ChatView.floatingContextCard`). Wide windows set a 384-point column
  aside for it (the card plus its insets, on the conversation's canvas),
  so the conversation re-centers beside it and nothing runs under it.
  Regular and compact windows let it float over the content's trailing
  edge (`ChatShellLayout.contextReservesColumn`).
- It is 360 wide (the content less its insets when narrower), rounded,
  bordered and lifted with the overlay elevation. It hugs its list and
  caps at 560 tall or the room above the composer, whichever is less
  (`ChatShellLayout.floatingContextSize`); past that the list scrolls.
- Header: "File Changes" over the "N files changed · M changes" summary,
  and an overflow menu (…) holding Revert All, the one action over the
  whole chat. Under it, Timeline | Files on one quiet track, each tab
  with its count; then a divider and the list.
- Rows highlight with an inset rounded fill on hover, and their actions
  (Revert or Undo on a Timeline row; Reveal in Finder and Revert File on
  a Files row) appear on hover and are always in the row's context menu.
  A Files row marks its kind with a tinted glyph (plus, pencil, minus)
  rather than a text pill.
- The toolbar toggle uses a change-list glyph (`list.bullet.rectangle`).
- The toolbar's context button shows and hides it: the card grows from
  that corner (scale from the top trailing anchor with a fade) and
  shrinks back into it.
- The panel is asked for by default, so it appears with a chat's first
  change. Closing it from the toolbar keeps it closed across chats in that
  window until the toggle opens it again.
- Search in the sidebar finds agents by name and chats by title. While a query
  is active, each agent opens on its matching chats and the Agents section's
  fold is ignored.
- The chat's title is always on screen in the active tab of the tab strip
  (see Tabs). On the All chats page the strip stays with no tab selected;
  the page's own heading names it. Other destinations keep the strip empty.

## Breakpoints

Breakpoints are measured on the room beside the rail (window width minus 44).

| Breakpoint | Room beside rail | Sidebar | Context panel | Content |
| --- | --- | --- | --- | --- |
| Compact | under 760 | Drawer over the content | Floating card, opened from the toolbar only | Full room |
| Regular | 760 to 1199 | Docked, clamped so content keeps 480 | Floating card over the content | Remainder |
| Wide | 1200 and up | Docked | Card in a 384-point column of its own | Remainder |

- The window's minimum content size is 560 by 480, clamped to what the screen
  can show (`ChatWindowState.minimumContentSize`).
- Sidebar width is user-resizable between 240 and 460. Stored widths are
  clamped on read.
- The rail, sidebar, content and (wide only) the card's column always add
  up to the window. The sidebar step-aside never triggers for the card's
  column: a wide window always holds sidebar, readable content and the
  card.
- The compact drawer leaves 56 points of content uncovered, so the chat
  still reads behind the scrim and a click there dismisses.

## Overlays (compact)

- One overlay at a time: opening the drawer closes the context card, and
  opening the card closes the drawer.
- Dismiss by clicking the scrim, pressing Escape (drawer first, then the
  context card), or picking something in the drawer.
- The drawer has its own open state (`isCompactSidebarPresented`), always
  starts closed, and never rewrites the docked choice.
- Crossing into or out of compact closes the drawer. Entering compact also
  closes the context card, and widening brings it back if it was open; the
  card never opens on its own in a compact window.

## The readable column

The thread, the notices above the composer, the composer card, inline agent
blocks (Todo / Done) and prompt cards share one column:

- Outer width: at most 800 (`readableColumnWidth`), centered in the content.
- Inset: 20 on each side (`columnInset`). Bubbles, notice text and the
  composer card share the same left and right edges at every width.
- The composer view keeps 12 points of its own padding around its card, so
  its frame is the readable width less 16 (`composerFrameWidth`); the card
  then lands on the thread's edges.
- Rows use `.readableColumnRow()` rather than repeating the inset and cap.
- The thread has one gutter: the column inset. Message rows add none of
  their own (`CellRenderingContext.threadRowInset` is 0), so the assistant
  header, reply text, tool and status cards, activity groups, artifacts,
  charts and diffs share the left and right edges of the user bubble and
  the composer card. Component padding tokens set vertical rhythm only; a
  horizontal inset belongs inside a card, never around a row. The typing /
  status card spans the full row like a tool card, so the two are the same
  width.
- The Workflows chat (`fullWidthMessages`) gets its outer padding from its
  panel instead, and its user bubbles fill the available width.

## Titlebar strip and toolbar

- The toolbar has three parts: the sidebar toggle (leading), the tab strip
  on Chat (empty space elsewhere), and one trailing group holding the
  search button, the context panel toggle (only while the chat has file
  changes) and Help.
  Find has no toolbar button; it opens with
  ⌘F (Edit ▸ Find, with ⌘G / ⇧⌘G stepping matches). The context panel
  toggle is also View ▸ Toggle Context Panel (⌃⌘I). Every icon button is a
  `HeaderActionButton`: same size, same hover, same active state. The
  search button (`CommandPaletteButton`) is a quiet "Search ⌘K" pill, and
  a plain magnifier `HeaderActionButton` in compact windows.
- The context toggle mirrors the sidebar toggle. It reads active while the
  panel is open and carries the changed-files badge while it is closed (local
  chats only).
- The window controls (close, minimize, zoom) are re-centered vertically on
  the 44-point strip so they share one line with the toolbar buttons
  (`ChatPanel.alignTrafficLightsWithHeader`). AppKit lays the titlebar out
  again on resize, key changes, screen changes and full-screen exit, and
  each re-applies the alignment.
- The tab strip starts at the content column's leading edge (rail plus
  docked sidebar) and stops before a docked context column, never under
  the toolbar buttons. Empty space in the strip drags the window. While
  the pointer is over two or more tabs the window is held still
  (`TabStripWindowHoldView`), so a drag there reorders tabs.

## Tabs

`ChatTabStripView` draws the window's tabs (`ChatWindowState.stripTabs`);
`ChatTabStripLayout` holds their sizing and ordering rules. Tabs are
remembered across launches by `ChatTabLayoutStore`.

- One strip holds the chats the person opened in the window, whichever
  agent they are with. Workflow, Architect and New Agent tabs stay out of
  it, and a New Agent chat shows no strip.
- Tabs the person never opened as tabs stay out until opened
  (`ChatTab.isHiddenFromStrip`): background runs attached on their own
  (automations, API, channels, delegations, runs retained across relaunch)
  and tabs remembered from before the strip returned, which piled up
  unseen. They remain in the sidebar and the command palette. Opening one
  adds it to the strip, and `shownInStrip` in the saved layout remembers
  that. Tab shortcuts, Close Other Tabs and closing the last tab skip
  hidden tabs.
- Tabs sit from the leading edge at equal widths, at most 240 points. They
  shrink together as more open; below 112 the extra tabs fold into an
  overflow menu, and the active tab always stays visible.
- A tab shows the agent's avatar in its own color, the title, and a × at
  the trailing edge. Inactive tabs are flat, with hairlines between them.
  The active tab is a `surface.selected` pill and, from
  200 points wide, names its agent after the title, set off by a middle
  dot, when both fit whole. Otherwise the title has the room and
  truncates; the tooltip always names the agent. The × shows on the
  active tab while others are open, and on hover.
- + follows the last tab. Clicking a tab switches to it, dragging reorders
  it, and right-clicking opens the chat's actions plus Close Tab and Close
  Other Tabs. A chat row's menu in the sidebar and on All chats offers
  Open in New Tab.
- Closing the active tab hands over to the tab after it, else the one
  before. Closing the last conversation leaves a blank chat. A closed chat
  stays in history, and work in flight continues in the background.
- ⌘T opens, ⌘W closes, ⇧⌘T reopens, ⌃⇥ / ⌃⇧⇥ (or ⇧⌘] / ⇧⌘[) cycle, and
  ⌘1…⌘8 pick a tab and ⌘9 the last, all in strip order.
- In agent mode ([ORCHESTRATOR_AGENT_MODE.md](../ORCHESTRATOR_AGENT_MODE.md))
  the Orchestrator's one conversation is titled by the agent's name alone.
  That mode has no New Chat, so the strip has no + and the command palette
  offers no new chat or window. Alone in the strip, that tab can't be closed
  and ⌘W closes the window. Each mode keeps its own tabs and closed tabs.

## Command palette

⌘K (View ▸ Command Palette) or the search button opens the palette over
any destination of the window. `CommandPaletteModel` ranks and groups,
`CommandPaletteController` holds state and keys, `CommandPaletteView`
draws it, and `ChatWindowState+CommandPalette` runs each pick through the
calls the sidebar, rail and menus use.

- A card up to 600 points wide on `settingsChrome(.overlay)` over
  `theme.scrim`: search field, grouped results up to 400 points tall, and a
  footer with the keys. Only the highlighted row has a surface
  (`settingsChrome(.selected)`).
- Before typing: the other open tabs, most recent first (so ⌘K then Return
  goes back to the previous chat), recent chats, and suggested commands.
- Typing ranks chats by title, then agent name, ignoring case, accents and
  word order and accepting initials and short abbreviations. Ties go to
  open, then pinned, then newest chats. Commands (navigation, tab and view
  actions, a new chat with each agent) lead only when they match better.
  Chats whose messages match follow the title matches, ahead of commands
  (at most four there). Commands stay ahead of message matches only when
  they lead and the query names one: each word starts a word of its title,
  or the query is one of its keywords. When only loosely matched commands
  lead, Return waits for the message search, so its result doesn't depend
  on timing. Last is
  `Search messages for "<query>"`, which opens All chats. Archived chats
  are left out.
- Picking a chat switches to its tab, or opens it in a new tab (reusing an
  untouched one), from any destination.
- ↑ / ↓, Tab / ⇧Tab, ⌃N / ⌃P and Page Up / Page Down move the highlight
  and stop at the ends. Return opens. Escape, ⌘K, ⌘W or a click outside
  dismisses and gives focus back. These keys and typing stay in the
  palette, and an input method keeps them while composing. The palette
  does not open over a dialog and closes when one appears.

## Chat surface components

**Find bar.** Docks at the top-trailing edge of the readable column and grows
to fill it up to 360. The thread's top inset grows by the bar's height, so the
bar never covers the first message. Escape closes it first (only an open
slash-command menu takes Escape before it).

**Prompt cards** (questions, secrets, approvals). Scoped to the chat column,
never over the sidebar, context panel or workflow draft. The card uses the
readable column. The header pill is neutral (secondary text on a subtle
surface): the card standing in for the composer over a scrim already says
"this needs you".

**Computer Use confirmations.** Scoped to the content column.

**Greeting.** The subtitle is the agent's description, trimmed to the leading
whole sentences that fit 160 characters (`ChatEmptyState.greetingSubtitle`),
up to three lines in at most 560 points. A first sentence longer than that
stays whole and is left to the line limit.

**Composer anatomy**, left to right: attach, then the chips (model, folder,
sandbox and others), then the trailing group: context ring, mic, send / stop.

- The model chip hugs its label with the chevron beside it; the label is
  capped at 200 (`modelChipMaxLabelWidth`).
- The context ring's track is as thick as its arc and drawn in a text token,
  so it reads at every usage level. (A zero-width track left a short arc that
  read as a stray dash at low usage and as a spinner at higher usage.)
- Chips collapse to icons at the compact breakpoint only
  (`usesCompactComposer`), and always inside the workflow-creation chat.

**Tool-call cards** are collapsed by default; expanded arguments and results
render as pretty-printed JSON when they parse. Raw JSON that a model writes in
its visible answer is message text and is shown as written. The card title
takes the tool family's label style; the duration and source tag after it
keep the caption style.

**Agent avatar.** One rule everywhere an agent appears (sidebar rows, the
pinned group, the assistant message header): `AgentAvatarView` is tinted
with the agent's own color (`agentColorFor(name)`). A monogram sits on that
color at 18% opacity; it never falls back to the neutral text color.

**Status chips.** Transient counters in the thread (the prefill progress
chip on the typing row) use the shared badge (`StatusChip`, family 10) with
tabular digits, so the count does not jitter as it climbs.

## Workflow creation split

The Architect's chat and the draft editor share the Workflows content area.

- At 760 points of content and up they sit side by side: the chat takes 40%
  of the content, clamped to 340 to 520; the draft takes the rest.
- Below 760 they stack behind a Chat / Workflow switch. A question from the
  Architect brings the Chat half forward.

## Why these numbers are not catalog tokens

The design library's layout assignments resolve to spacing tokens (0 to 64
points). Column widths, breakpoints and caps are layout geometry outside that
range, so they live as named constants in `ChatShellLayout`. Spacing inside
components (gaps, paddings) still comes from the catalog.

## Known gaps (next phases)

The design-library integration status (token coverage, placeholder values
awaiting design review, inspector layout coverage and open Workflows
screens) lives in [design-library-integration.md](design-library-integration.md).

- Workflows destination polish beyond the sidebar and Home: run tabs, and
  the workflow guide topics that still describe the old inspector lenses.
- Project pages are not reachable from the shell since the handoff removed
  their mount; they need an IA decision before they return.

## Page column

Home, Spaces, Workflows, Settings and Help read in one centered column,
`MainPageLayout.contentWidth` (952) wide, insets excluded. The column is
applied inside each page's scroll view, never around it, so the scroller
and the canvas run to the window's edge. Settings pages get it from the kit:
`SettingsPageHeader`, `SettingsPageContent` and `.settingsPageInsets()` all
place themselves through `.settingsPageColumn()`. Workspace pages with a side
inspector (Insights, Local Models) opt out with `.settingsPageFillsWidth()`.
Server › Settings keeps its section minimap and sections in the column by
insetting the minimap, so its scroller stays at the window's edge too.
