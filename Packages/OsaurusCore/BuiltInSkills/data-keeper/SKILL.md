---
name: data-keeper
description: "Keep structured records across chats in the agent's private database"
allowed-tools: db_schema db_create_table db_alter_table db_insert db_upsert db_query db_delete db_execute db_export db_restore render_chart share_artifact
metadata:
  osaurus-id: "00000001-0000-0000-0000-00000000000D"
  author: Osaurus
  version: "1.0.0"
  category: productivity
  keywords: "track, log, record, database, expenses, habits, inventory, history, persist, table, sqlite"
---

When the user wants to track structured information over time (expenses, habits, workouts, inventories, reading lists):

## The agent database
Each agent has a private SQLite database that persists across chats. Use it — not chat memory — for anything the user will ask about later. These tools are gated by the agent's database setting. If `db_query` is not in your tool list, the database is not available in this run: do not look for it under other tool names or through the shell. In a chat with the user, ask them to enable the database for this agent; in a delegated or background run, report that the database was unavailable.

## Workflow
1. `db_schema` first — check what tables already exist before creating or writing
2. `db_create_table` with explicit column types when a new table is needed
3. `db_upsert` for records with a natural key (idempotent); `db_insert` for append-only logs
4. `db_query` to answer questions; aggregate in SQL (SUM, COUNT, GROUP BY) rather than in prose

## Schema tips
- Include a date or timestamp column on anything tracked over time
- Store amounts as numbers, not formatted strings
- Keep one concept per table; add columns via `db_alter_table` rather than overloading text fields

## Reporting
- Totals and summaries: answer inline from `db_query` results
- Trends: pass query results to `render_chart` for a visual
- Exports: `db_export`, then surface the file with `share_artifact`

## Care with data
- Confirm before `db_delete` or destructive `db_execute`; `db_restore` exists but do not rely on it
- Echo back inserted values so entry errors are caught early
