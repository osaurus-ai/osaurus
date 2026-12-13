# Skills

Find, add, and manage reusable AI capabilities following the open [Agent Skills](https://agentskills.io/) specification.

Skills are packages of instructions, context, and resources that give your AI specialized expertise. A **pack** is a group of skills added together from one publisher (a Claude plugin), which can also bring chat commands, agents, scheduled tasks, and connections.

---

## Quick Start

Osaurus comes with 9 built-in skills ready to use. Each one teaches the AI a concrete workflow built on real Osaurus tools:

| Skill | Description |
|-------|-------------|
| **Web Researcher** | Live web research with source retrieval, cross-checking, and cited reports |
| **Content Summarizer** | Extract key points and create structured summaries |
| **Mac Automator** | Control Mac apps on screen with Computer Use |
| **Personal Organizer** | Manage calendar events, reminders, email, and messages |
| **Document Builder** | Create spreadsheets and presentations, delivered as downloadable files |
| **Workspace Assistant** | Work on files in the mounted folder: read, edit, search, run commands, commit |
| **Data Keeper** | Keep structured records across chats in the agent's private database |
| **Autonomous Scheduler** | Set up recurring or delayed self-running tasks with notifications |
| **Data Visualizer** | Render charts and graphs from attached, retrieved, or computed data |

**To get started:**

1. Open **Skills** in the sidebar.
2. **Installed** shows what is on this Mac; **Browse** searches the skill catalog.
3. Start a chat. Agents load relevant skills on demand, or type `/skill-name` to use one for a single message.
4. Optional: turn on **Skills** for an agent (Agents → the agent → Abilities → Overview → Task Tools) to list its skills in its prompt and let it suggest skills from the catalog.

An installed skill is in the library for every custom agent: it finds skills by searching its capabilities and loads them on demand, and removing a skill takes it out. Each custom agent also has a **Skills** ability, off by default (`agents[].capabilities.skills_enabled` in the declarative document): on, its prompt lists a short set of its skills and it can offer catalog skills with `add_skill`. The built-in Default agent never has it. A custom agent can narrow the library with **Limit to selected skills** (Agents → the agent → Abilities → Tools → **Tool Settings**; `agents[].skills` in the declarative document). The built-in Osaurus configuration agent does not use skills.

---

## The Skills Page

One page holds everything, with one search box across two tabs.

- **Installed** lists your skills, skills you added, packs (one row each), and built-ins. Filter chips appear when more than one kind is present: **All**, **Created by Me**, **Added**, **Built-in**. A row shows the name, a one-line description, where it came from, and **Update** when a newer version exists. **Update All** appears in the header when anything has one.
- **Browse** is the catalog. Search runs on this Mac over the collections you have on; a search on Installed also says how many more matches Browse has. An entry's page says what it does, who publishes it, whether it **Runs code**, what tools it **Needs**, and has **Add**. Source, license, and files are under **Details**.

### Adding

**Add Skill** in the header has three ways in:

- **Create Skill** — write your own (see [Creating Custom Skills](#creating-custom-skills)).
- **Add from Link…** — a GitHub link to one skill, a repository of skills, or a pack collection (`.claude-plugin/marketplace.json`). Pick what to add; tick **Keep this collection in Browse** to list the rest of it there.
- **Add from File…** — a `SKILL.md` file or a `.zip` of a skill folder.

Everything added from GitHub records the exact version (commit) it came from, so **Update** shows only when the source has really changed and re-adds at the new version.

File imports are checked before they are saved:

- ZIP archives are bounded by archive size, file count, per-file size, and path depth.
- Archive entries must stay inside the archive root. Symlinks and non-regular files are refused.
- If a ZIP contains more than one `SKILL.md`, Osaurus imports the shallowest path, then the lexicographically first path, and reports the ignored candidates.
- Importing a file over an existing skill stops first and asks for an explicit replace confirmation.

### Packs

A pack is one row on Installed; open it to see its skills, chat commands, scheduled tasks, and connections. Its agents appear on the Agents page. **Remove Pack** removes all of it, agents included, in one step. A pack that declares settings shows **Needs setup**; **Configure** on its page opens **Set Up Pack**. Hooks are not run and connections stay off until you sign in. A scheduled task whose schedule Osaurus can read runs on it; turn it off in Automations. See [Claude Plugins](CLAUDE_PLUGINS.md) for what maps where.

### Catalog Settings

The gear in the Skills header opens **Catalog Settings**:

- **Let Agents Suggest Skills** (on by default) — see [Agents suggest skills](#agents-suggest-skills).
- **Collections** — the GitHub repositories Browse searches. Turn bundled ones on or off, remove ones you added, or **Add a Collection** from a link. Collections are listed in `Packages/OsaurusCore/Resources/SkillCatalog/skill-catalog-collections.json`; each collection's index is cached on disk by commit and re-read only when the repository moves.
- When GitHub limits requests (60 an hour without an account), a sign-in row appears here.

### Edit, export, remove

Open a skill you created to **Edit** (name, description, category, keywords, instructions), **Export** (`SKILL.md`, or a ZIP with all its files), or **Delete**. Added skills have **Remove**; you can add them again from Browse. Built-ins are view-only.

---

## Creating Custom Skills

1. Click **Add Skill** → **Create Skill**
2. Fill in the details:
   - **Name** — A clear, descriptive name
   - **Description** — Brief summary (shown in the skill list)
   - **Category** — Optional grouping (e.g., "Development", "Writing")
   - **Keywords** — Comma-separated discovery terms (see below)
   - **Instructions** — Detailed guidance for the AI (Markdown supported)
3. Click **Save**

**Tips for writing effective instructions:**

- Be specific about the skill's purpose and approach
- Include examples of expected behavior
- Define any frameworks or methodologies to follow
- Specify output formats when relevant

**Keywords are how the AI finds your skill.** The capability search indexes the skill's name, keywords, and description — not its instructions. Add the words a user would actually say when they need the skill ("summarize, tldr, key points" rather than "text processing").

---

## Skill Format

Osaurus follows the [Agent Skills specification](https://agentskills.io/), using `SKILL.md` files with YAML frontmatter:

```markdown
---
name: web-researcher
description: Live web research with source retrieval and cited reports
license: MIT
allowed-tools: web_search search_and_extract
metadata:
  category: research
  version: "1.0.0"
  author: Your Name
---

# Web Researcher

## Methodology

1. Understand the research question
2. Search the web for candidate sources
3. Retrieve and evaluate each source
4. Synthesize findings with citations
```

Osaurus keeps every field as written: `license`, `compatibility`, `allowed-tools`, block lists, and frontmatter or `metadata` keys it does not use all survive an edit and an export. Skills added from GitHub also record `osaurus-source`, `osaurus-source-path`, and `osaurus-source-commit` under `metadata`.

### Directory Structure

Each skill is a folder; everything in it is kept:

```
~/.osaurus/skills/
└── web-researcher/
    ├── SKILL.md           # Main skill file
    ├── references/        # Text the AI may read
    │   └── guidelines.md
    ├── scripts/           # Code the agent can run in its sandbox
    └── assets/            # Templates and other supporting files
```

Two skills may share a display name. The second gets its own exact name, `<origin>/<folder>` (for example `user/pdf` and `document-skills/pdf`), which is what agents and allow-lists use when names collide. Built-ins are `builtin/<slug>`.

---

## How Agents Use Skills

### The skills list

Each custom agent with Skills on carries, in its system prompt, a short list of the skills it may use, ordered by that agent's own recent use (usage is kept per agent in `~/.osaurus/skills/usage.json`). The list is capped (12 on the lean prompt path) and ends with a line telling the agent to search for more. The list is frozen at session start so the prompt prefix stays stable for KV-cache reuse. With Skills off the prompt is unchanged from earlier releases: an agent with assigned plugin or MCP tools sees related and standalone skills in its enabled-capabilities list (alphabetical, up to 30), and other agents find skills only by search.

### Search and load

- `capabilities` search (`capabilities_discover`) ranks skills, tools, and methods with hybrid BM25 + vector matching. It only returns skills the agent may use, and each skill hit says where it came from and whether it has files.
- Loading a skill (`capabilities_load` with `skill/<name>`) returns its instructions. Small text files under `references/` are inlined; everything else is listed as `file/<skill>/<path>` ids with their size, and the agent loads one only when it needs it. File loads are limited to the agent's skills and to paths inside the skill folder.
- A load ends with **What this skill needs** when the skill declares tools (in `allowed-tools`) that are off for this agent, or ships scripts the agent has no way to run.
- `/skill-name` in chat follows the same rule: instructions, small references inline, other files listed by id.

### Limiting an agent

**Limit to selected skills** (Agents → the agent → Abilities → Tools → **Tool Settings**) restricts the list, search, load, file loads, and slash commands to the ticked skills. **Choose Skills…** has search and groups skills by pack and by collection; ticking a group covers skills added to it later. In the declarative document, `agents[].skills` takes display names, exact names (`user/pdf`), `pack:<plugin id>`, or `collection:owner/repo`; `null` means every skill.

### Agents suggest skills

With **Let Agents Suggest Skills** on, when a custom agent with its **Skills** ability on, in a chat you are in, searches its capabilities and nothing installed matches well, the search can also show up to two catalog skills marked **not installed**, and the agent can call `add_skill` with one. `add_skill` always asks: the approval card shows the skill's name, publisher, description, whether it runs code, and a details link. Once you approve, the skill is added at the version the catalog recorded, put on the agent's list if the agent is limited to selected skills, and returned loaded so the agent can follow it in the same turn. Deny adds nothing and ends that reply, like any denied tool call.

Suggestions use only the catalog already cached on this Mac (no network during a chat). Background, scheduled, and delegated runs, external surfaces, the Orchestrator, and the Configurator never see suggestions or `add_skill`.

---

## Built-in Skills (for contributors)

Built-ins ship as Agent Skills packages in `Packages/OsaurusCore/BuiltInSkills/<slug>/SKILL.md`, copied into the app bundle as a folder. Each one has a fixed `metadata.osaurus-id`, declares the Osaurus tools it teaches in `allowed-tools` (checked against registered tool names by `BuiltInSkillPackageTests`), and may name gated tools it cannot work without in `metadata.osaurus-loads-tools` (Data Visualizer loads `render_chart` with itself). Names, descriptions, and categories are localized at runtime; the folder name is the stable slug agents and allow-lists use in every language.

---

## Troubleshooting

### Skills not appearing in chat

- Verify the skill is on the **Installed** tab
- Add **keywords** to the skill: the capability search indexes name + keywords + description, and keywords carry the most weight
- Start a new chat session — the skills list is frozen when a chat starts, so skills added mid-conversation aren't listed until the next chat (they remain reachable through search)
- Type `/skill-name` to use the skill explicitly for one message — this doesn't depend on search at all
- If you expect the skill in the agent's prompt list, check the agent's **Skills** card is on (Abilities → Overview → Task Tools); it is off by default, and without it skills are found only by search
- Skills require **Auto** tool mode with tools enabled; **Custom** tool mode and the built-in Osaurus configuration agent don't use the skill library
- If the agent has **Limit to selected skills** on, check the skill (or its pack or collection) is ticked under **Choose Skills…**

### Browse is empty or out of date

- Open **Catalog Settings** and check at least one collection is on
- Click refresh in the Skills header
- If GitHub is limiting requests, sign in from the row in **Catalog Settings**, or wait for the reset time shown

### An agent never suggests skills

- **Let Agents Suggest Skills** must be on, and the agent must be a custom agent with Skills on, in a chat you are in
- Open **Browse** once so the catalog is cached on this Mac; suggestions never fetch from the network mid-chat
- Suggestions only appear when no installed skill matches well

### Import format errors

- For `.md` files: Ensure valid YAML frontmatter between `---` markers
- For `.zip` files: Ensure `SKILL.md` is at the root or in a named folder

---

## Related Documentation

- [Claude Plugins](CLAUDE_PLUGINS.md) — Packs: what a Claude plugin brings and how it maps into Osaurus
- [Agents](../Packages/OsaurusCore/Resources/Guide/guide-agents.md) — Custom AI assistants
- [Agent Skills Specification](https://agentskills.io/) — Open format documentation
- [Features: Methods](FEATURES.md#methods) — Reusable learned workflows
- [Features: Context Management](FEATURES.md#context-management) — Automated capability selection
