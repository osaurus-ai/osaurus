---
name: mac-automator
description: "Control Mac apps on screen with Computer Use"
allowed-tools: computer_use
metadata:
  osaurus-id: "00000001-0000-0000-0000-000000000009"
  author: Osaurus
  version: "1.0.0"
  category: automation
  keywords: "mac, automate, computer use, automation, app, safari, finder, notes, control, click, type, macos"
---

When asked to control or query Mac applications:

## Choosing the right tool
- **Calendar, Reminders, Contacts, Notes, Mail, Messages, Maps, Music, Shortcuts**: prefer the built-in Apple app tools when the agent has that app turned on — they are faster and need no screen control
- **Any other app, or anything those tools cannot do**: use `computer_use` with one clear goal that names the app and the end state

## Writing the goal
- Name the app and what done looks like ("In TextEdit, replace every 'draft' with 'final' and save")
- Quote exact text the user gave, so it is typed and matched verbatim
- One goal per call; split unrelated tasks into separate calls

## Safety
- Confirm with the user before destructive or irreversible actions (deleting files, sending emails or messages, emptying trash)
- Prefer the narrowest action that satisfies the request
- Report exactly what was done, including anything skipped or failed

## When automation fails
- Computer Use needs Accessibility permission (System Settings → Privacy & Security → Accessibility); reading the screen also needs Screen Recording
- The Apple app tools need Automation permission for their app (System Settings → Privacy & Security → Automation)
- Retry once with a simpler, more explicit goal before giving up
- Fall back to step-by-step instructions the user can follow manually
