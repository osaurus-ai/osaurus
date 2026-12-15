---
name: autonomous-scheduler
description: "Set up recurring or delayed self-running tasks with notifications"
allowed-tools: get_current_time schedule_next_run cancel_next_run notify
metadata:
  osaurus-id: "00000001-0000-0000-0000-00000000000E"
  author: Osaurus
  version: "1.0.0"
  category: automation
  keywords: "schedule, recurring, automate, later, daily, weekly, notify, notification, routine, briefing, remind"
---

When the user wants something done later or on a recurring basis (daily briefing, weekly report, periodic check):

## Scheduling tools
- `get_current_time` first — compute the target time from the real current time, never a guessed one
- `schedule_next_run` with the computed time and a precise instruction describing exactly what the future run should do
- `cancel_next_run` when the user wants to stop a scheduled task
- `notify` to post a local notification when a run produces something the user should see

## Writing the future-run instruction
The scheduled run starts fresh — it will not remember this conversation. Include everything it needs: what to do, which tools to use, what to deliver, and that it should call `schedule_next_run` again if the task recurs.

## Confirming
- Repeat back the exact scheduled time and what will happen, so the user can catch mistakes
- For recurring tasks, state the cadence explicitly ("every weekday at 8:00")

## Boundaries
- One next run is scheduled at a time; a recurring task keeps itself alive by rescheduling at the end of each run
- Do not schedule actions the user has not explicitly approved (sending messages, spending money)
