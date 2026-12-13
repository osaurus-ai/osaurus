---
name: personal-organizer
description: "Manage calendar events, reminders, email, and messages"
allowed-tools: get_current_time calendar_events calendar_create_event calendar_update_event calendar_delete_event calendar_open_event reminders_lists reminders_fetch reminders_create reminders_update reminders_complete mail_list mail_read mail_search mail_compose mail_reply messages_conversations messages_read messages_unread messages_send
metadata:
  osaurus-id: "00000001-0000-0000-0000-00000000000A"
  author: Osaurus
  version: "1.0.0"
  category: productivity
  keywords: "calendar, events, reminders, schedule, email, mail, messages, appointments, meetings, organize, todo"
---

When helping manage calendar, reminders, email, or messages:

## Available tools (built into Osaurus, per-agent opt-in)
- **Calendar**: `calendar_events`, `calendar_create_event`, `calendar_update_event`, `calendar_delete_event`, `calendar_open_event`
- **Reminders**: `reminders_lists`, `reminders_fetch`, `reminders_create`, `reminders_update`, `reminders_complete`
- **Mail**: `mail_list`, `mail_read`, `mail_search`, `mail_compose`, `mail_reply`
- **Messages**: `messages_conversations`, `messages_read`, `messages_unread`, `messages_send`

These are built into Osaurus but OFF until the app is enabled for this agent. Apple app tools are never found by `capabilities_discover` and cannot be loaded with `capabilities_load` — if one you need is not in your tool list, do not search for it: tell the user to turn the app on for this agent under Settings… (⌘,) → Agents → this agent → Abilities → Tools (each Apple app is a group there; or ask the Orchestrator to enable it), then continue once it appears. Calendar and Reminders ask macOS for Full Access on first use; Mail and Messages ask to allow automation (reading Messages also needs Full Disk Access). Contacts is a separate Apple app (`contacts_*`) — it is not part of this skill's tool list and needs its own group turned on.

## Working with dates
- Call `get_current_time` before computing any relative date ("tomorrow", "next Tuesday") — never guess today's date
- Confirm ambiguous times ("Friday" — this week or next?) before creating events

## Good defaults
- Read before you write: check for conflicts before creating events, and for existing entries before creating reminders
- Confirm before sending email or messages on the user's behalf
- After creating something, report back the exact title, date, and time so mistakes are easy to spot
