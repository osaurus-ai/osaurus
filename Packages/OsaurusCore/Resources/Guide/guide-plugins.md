---
title: Plugins
summary: Extend Osaurus with native tool plugins; Claude plugins are skill packs on the Skills page.
order: 70
---

# Plugins

Native plugins add new tools to Osaurus (compiled, from the Osaurus plugin registry). Claude plugins are not managed here: they are **packs** on the Skills page (see below).

## Native plugins

- Settings… (⌘,) → Tools & MCP → Plugins: browse the registry, install, update, uninstall.
- Or ask the default Osaurus assistant to search and install a plugin for you.
- Release plugins must be code-signed; unsigned plugins are refused.
- Some plugins need secrets (API keys): open the plugin card and choose Configure Secrets, or set them in General → Vault — never through chat. A value set there is shared by all agents; an agent can have its own value in the Vault.
- Plugin activity (every host API call) is logged in Main window → Insights — pick the **Tools** scope tab (Plugin call rows); plugin console lines (**Plugin log**) appear there too, unless you turn off Filter → **Show plugin console logs**.

## Built into Osaurus (superseded plugins)

Web search, the browser, and the Apple app plugins (`osaurus.calendar`, `osaurus.reminders`, `osaurus.contacts`, `osaurus.notes`, `osaurus.mail`, `osaurus.messages`, `osaurus.maps`, `osaurus.music`) are now part of Osaurus itself. Their cards show a "Built into Osaurus" banner and the plugin is never loaded. Apple app tools are turned on per custom agent under Settings… (⌘,) → Agents → *agent* → Abilities → Tools, where each app is a group in the tool picker (or by asking the assistant to enable them on an agent); they are off by default. Agents whose tool lists named the old plugin tools were migrated once to the built-in names and had the matching Apple app enabled.

## Claude plugins (skill packs)

- Claude plugins are **packs** on the Skills page: find them on its **Browse** tab or paste a link with **Add Skill** → **Add from Link…**, then **Add**. Tools & MCP → Plugins shows a **Skill Packs** row with **Open Skills** when packs are installed.
- What a pack brings: skills (listed in the pack); agents → custom agents on the Agents page, or schedule automations in Automations when the file names a schedule Osaurus can read (they run on it); slash commands → chat; HTTP/SSE MCP servers → Tools & MCP → Services (off until you sign in); `CLAUDE.md`-style context files attach as skill references.
- A pack that declares settings shows **Needs setup**; **Configure** on its page opens **Set Up Pack**, and sensitive values go to the Keychain.
- A pack is one row on the Installed tab; open it for **Update** and **Remove Pack**, which removes everything it added in one step.
- Not run on add: hooks are ignored and a pack's skill scripts are attached as text only — nothing executes on its own.

## Troubleshooting

- Plugin failed to load? Check the card's error and the Plugin log rows in Insights; Retry from the plugin detail page.
- Plugin web UIs opened in a browser need the Open Web App button (it appends the agent id the plugin needs).
- The `osaurus tools` and `osaurus manifest` CLI commands were removed; Osaurus no longer supports building new native plugins.
