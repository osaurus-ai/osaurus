---
title: Skills
summary: Reusable instructions that teach agents specialized workflows; browse the catalog, add packs, or write your own.
order: 60
---

# Skills

Skills are reusable packages of instructions (plus optional reference files and scripts) that teach the model a specialized workflow — like a playbook it loads when a task calls for it. A **pack** is a group added together from one publisher (a Claude plugin): its skills plus any chat commands, agents, scheduled tasks and connections it brings. Its agents appear on the Agents page.

## Built-in skills

Osaurus ships nine: Web Researcher, Content Summarizer, Mac Automator, Personal Organizer, Document Builder, Workspace Assistant, Data Keeper, Autonomous Scheduler, Data Visualizer. Each names the Osaurus tools it uses; when one of those is off for the agent, loading the skill says so.

## The Skills page

Skills in the sidebar has two tabs and one search box:

- **Installed**: your skills, skills you added, packs (one row each; open it for its skills, commands, scheduled tasks and connections) and built-ins. Filter chips appear when more than one kind is present: All, Created by Me, Added, Built-in. **Update All** appears in the header when something has a newer version.
- **Browse**: the skill catalog, searched on this Mac across the GitHub collections you have on. Open an entry to see what it does, who publishes it, whether it runs code and what it needs, then **Add**. Searching Installed also says how many more matches are in Browse.

**Add Skill** in the header: **Create Skill** (Name, Description, Category, Keywords, Instructions — keywords matter, search reads name, keywords and description, not the instructions), **Add from Link…** (a GitHub link to a skill, a repository of skills, or a pack collection; tick **Keep this collection in Browse** to list the rest of it), and **Add from File…** (a `SKILL.md` file or a `.zip` of a skill folder).

Added skills and packs record the exact version they came from. **Update** brings in a newer one; **Remove** (or **Remove Pack**, which also removes every command, agent, scheduled task and connection the pack added) takes it off this Mac. A pack with settings shows **Needs setup**; **Configure** on its page opens **Set Up Pack**, and sensitive values go to the Keychain. Hooks are not run and connections stay off until you sign in. A scheduled task whose schedule Osaurus can read runs on it; turn it off in Settings → Automations.

## Catalog Settings

The gear in the Skills header opens **Catalog Settings**:

- **Let Agents Suggest Skills** (on by default): when a custom agent with its **Skills** ability on, in a chat you are in, finds nothing installed for a task, its capabilities search can also show up to two catalog skills that are not installed, and the agent can ask to add one. Every add shows an approval card with the skill's name, publisher, description, whether it runs code and a details link; once you approve, it is added, put on that agent's skill list if the agent is limited to selected skills, and loaded for the agent to use right away. Deny adds nothing and ends that reply. Background, scheduled and delegated runs, the Orchestrator and the Configurator never get the offer.
- **Collections**: the GitHub lists Browse searches. Turn the bundled ones on or off, remove ones you added, or **Add a Collection** from a link.
- When GitHub limits requests, a sign-in row appears here; signing in raises the limit.

## How agents use skills

- Every custom agent finds installed skills when it searches its capabilities and loads them on demand.
- Turning on **Skills** for a custom agent (Agents → the agent → Abilities → Overview → Task Tools; `capabilities.skills_enabled` in config; off by default) also lists a short set of its skills in its prompt, the ones it used most recently first, and lets it offer catalog skills with `add_skill`. The Default agent never has it.
- A loaded skill returns its instructions; its other files are listed as ids (`file/<skill>/<path>`) the agent loads only when it needs them, and small reference files come inline.
- A custom agent can be limited with **Limit to selected skills** (Agents → the agent → Abilities → Tools → **Tool Settings**). **Choose Skills…** has search and groups skills by pack and collection; ticking a group also covers skills added to it later.
- Type `/skill-name` in chat to use one for a single message.
- The built-in Osaurus configuration agent does not use skills (it answers from its built-in guide instead).

## From chat

Paste a `SKILL.md` link, a GitHub link, or the skill's text and ask Osaurus to set it up. A review card lists what was found before anything installs; see the Importing from Chat topic. In a New Agent chat, the skill installs when you click Create Agent.

## On disk and caveats

- Stored at `~/.osaurus/skills/<skill-name>/SKILL.md` with the rest of the skill folder beside it. Unknown frontmatter, `license`, `compatibility` and `allowed-tools` are kept as written.
- Two skills can share a name; the second one gets its own exact name (such as `user/pdf` or `document-skills/pdf`), which is what an agent's list and the agent itself use.
- Skills auto-load when the agent's Tools are on in **Auto** tool mode; **Custom** tool mode won't auto-load them.
- A brand-new skill may need a new chat to enter the session list — or use it now with `/skill-name`.
