---
title: Computer Use, Browser, and Sandbox
summary: Desktop control, an isolated in-app browser agent, and a Linux VM for safe code execution.
order: 160
---

# Computer Use, Browser, and Sandbox

This topic is about desktop and browser control. For schedules, folder changes, webhooks, feeds, failed runs and channel messages that start work on their own, read the `automations` topic.

Three ways agents can act beyond chat — each isolated, gated, and off by default where it matters. All three (like image generation) are custom-agent abilities: the built-in Orchestrator has none of them itself. It reaches them by delegating to an agent that has them (Settings → Agents → Delegation → Allowed subagents), or to the matching built-in helper: **Browser** for Browser Use (on its own browser profile, listed as "Browser (built-in)"), **Code** for the sandbox (or the chat's working folder when it has one), and **Computer** for Computer Use (Settings → Agents → Orchestrator → Built-in Helpers). The Computer helper is off by default, uses the same Accessibility permission, Computer Use model, and Autonomy as an agent's Computer Use, and runs only from a chat open on this Mac, never from an automation, a channel, or the API.

## Computer Use (experimental)

- An agent drives real macOS apps through accessibility APIs. Custom agents only (never the default agent); off by default.
- Enable per agent: Settings → Computer Use → **Agents**, or Agents → the agent → Abilities → Subagents → Computer Use (the same switch). Global policy in Settings → Computer Use → Autonomy: autonomy preset (default balanced), **Agent Ceilings** (hold one agent below it), per-app overrides, app allowlist.
- Model: the agent's own Computer Use model (Abilities → Subagents → Computer Use → Model), else Models → Model Defaults → **Computer Use Model**, else the agent's chat model. A chosen model that isn't installed or connected stops the run with an error naming it; Osaurus never switches to another model. Recommended on-device models are in Local Models → **Computer Use** (also Settings → Computer Use → **Computer Use Models**); today that is **Qwen3-VL 8B**. A different local model than the chat model needs **Swap Local Models for Subagents**.
- Needs Accessibility permission (and Screen Recording for visual grounding). Dangerous apps — Terminal, System Settings, Keychain, password managers — always require per-action confirmation.
- When the task names an app, the agent opens that app in the background and works there; your app stays in front. When it doesn't, Osaurus asks "Take over <app>?" for the app you were using before it starts; choose no and nothing is touched.
- Live steps stream into chat; consequential actions show a confirm overlay; Stop cancels at any point. Limits: Computer Use → Autonomy → **Max Steps per Run** (default 50, up to 300) steps per goal, with about 20 seconds of wall clock per step. A run that reaches the limit returns what it completed and where it stopped, so the agent can continue with only the remaining work instead of starting over.
- While a run is active, the window being driven gets a glowing tint and a status pill ("Osaurus is using …") with **Stop** appears at the top of the screen. With **Lock App While Working** on (Settings → Computer Use → Autonomy → Staying in Control; on by default), your clicks and keystrokes to that app are blocked until the run ends; press Esc while it is frontmost, or Stop on the pill, to take back control. Other apps stay usable. When an action waits for approval, the tint shows "Waiting for your approval" and clicking it brings Osaurus forward. The overlay is hidden from screenshots, so the model never sees it.
- Models that read images see a screenshot with each element's mark number drawn on it from the first step, when Screen Recording is on and the model is on-device (or cloud vision is allowed). The first time a local vision model runs, Osaurus checks how it points at screenshots on a few test screens (shown in the run's steps; it doesn't count toward the time limit). A model that can't point reliably addresses elements by mark only.
- Cloud vision is off by default; if enabled, screenshots are scrubbed (text masked) before any cloud model sees them.

## Browser Use

- A persistent, isolated in-app browser per agent (WebKit) — sign-ins and cookies persist across chats but are never shared with other agents or Safari.
- Two ways in: a custom agent with Browser Use turned on (Settings → Browser Use → **Agents**, or Agents → the agent → Abilities → Subagents → Browser Use), or the Default agent, which hands browsing tasks to its built-in **Browser** worker. The worker has its own browser profile, listed as "Browser (built-in)".
- The run's card in chat shows a picture of the page, the site, and the current step in plain words ("Typing … into Name"), then the pages visited as links. The step log is saved with the chat. After the run, **Open Browser** on the card shows the agent's browser on the page it was on.
- **Watch Live** on the card opens a small floating window with the live page. A run inside a task also has **Watch Live** on its row in Tasks and in the task's details. Your clicks don't reach the page while the agent works. **Take Over** pauses the agent and gives you the page at full size; **Resume** hands it back and the window returns to its size.
- The window stays open after the run, and you can browse in it until the agent's next run. Only you close it. If you leave it open, that agent's next run (also after a relaunch) opens it again; close it to stop that. It follows you to the current Space.
- The agent never types credentials or chooses files. For a sign-in (including a site's username and password prompt), a file to upload, a CAPTCHA, or a choice only you can make, the same window grows with the reason and **Done** / **Decline**, and a "Browser needs you" item appears in the Inbox. You work on the page the agent was already on. For background or scheduled runs the window doesn't jump forward; open it from the Inbox.
- Popups such as "Sign in with …" or payment windows open on top of their page and return to it when they close. Downloads save to your Downloads folder (an agent's download asks first, like typing). Only http/https.
- A second task for the same agent's browser waits until the first one finishes ("Waiting for another browser run to finish").
- Sessions are managed in Settings → Browser Use: **Open** shows the agent's browser (read-only while it is working), **Close**, **Reset**; sessions close after 15 minutes idle.
- Typing and consequential actions (submit, buy, send, delete, sign in) confirm first; ~15 minute budget per goal, not counting time spent waiting on you; Stop on the card or in the window always works.

## Sandbox

- An isolated Linux VM (Apple Containerization) for shell and code work — keeps execution off your Mac. Needs macOS 26+ on Apple Silicon; older macOS falls back to Seatbelt process isolation (weaker).
- Settings… (⌘,) → Developer Tools → Sandbox → **Set Up Sandbox** (~1 minute). Resources: CPUs (default 2), memory (default 2 GB). **Network** is read-only and shows **Open**, **Filtered per agent**, **Off**, or **Per agent**; each agent's own **Sandbox Network** and **Allowed Domains** decide it.
- There is no sandbox toggle on the chat input bar: the sandbox is per agent (Agents → the agent → Sandbox → Execution → **Autonomous Execution**).
- Live tool cards stream output with Terminate/Copy. Keys from General → Vault marked **Agents Can Use This When Running Code** (and the agent's own keys) are injected into the sandbox as environment variables via a secure overlay — values never enter chat. Workspace: `~/.osaurus/container/workspace/`.
- Workflows that declare dependencies (pip, npm, or apk packages) get a sandbox environment of their own under `~/.osaurus/container/workspace/agents/wf-<id>/`; their shell steps run there instead of on your Mac, and the setup wizard's **Dependencies** step installs the packages. **Reset Sandbox** clears apk packages but keeps every agent's home folder (with its pip and npm packages) and the shared folder; **Remove Sandbox** also deletes the downloaded runtime. After either, each such workflow asks to install its dependencies again. See Workflows → Dependencies.
