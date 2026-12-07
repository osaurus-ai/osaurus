# Lessons

The files here are the Lessons window's content: `lessons-index.json` (Home's
Start here cards, the lesson groups and the milestones), one
`lesson-<id>.json` per lesson, and `lessons-interview.json`. Lessons are read
by people who may never have used an AI app, so every line follows these
rules. `OnboardingEvalHarness.lessonsWording` and `LessonCopyTests` check them.

## Voice

- Talk to the person: "you" and "your". Short sentences.
- One action per step. Say what they'll get from it, not how it works inside.
- Explain each new idea in everyday words the first time it comes up ("A
  workflow is a list of steps Osaurus can follow again and again, like a
  recipe.").
- No exclamation marks, no emoji, no "click here".

## Naming what's on screen

- Put the exact on-screen label in bold: `**Add Automation**`,
  `**Edit Widgets**`. A bold label must match the app's own text, so the
  person can find it. macOS's own dialog buttons go in quotes instead
  (“Allow Full Access”), since Osaurus doesn't draw them.
- Point with landmarks, never "below", "above" or "under the": "the message
  box", "the sidebar on the left", "in **Models**", "in this window".
- Sending is always "click the send arrow (or press Return)".
- Name places the way the app does: Home, Spaces, Chat, Workflows, Agents,
  Models, Tools, Automations.

## Words to avoid

These are names from inside the app that people never see. The tests fail
on them:

- Architect, designer, Workflow Designer (say "Osaurus plans the steps")
- tool server (say "other apps and services")
- working folder in running text (the setting is **Working Folder**; in a
  sentence say "a folder")
- Orchestrator, Configurator, subagent, tool call, run_workflow

## Shapes

- Lesson and group titles, Start here titles: Title Case.
- Step titles: sentence case, at most 48 characters, no period.
- Step bodies: whole sentences, at most 320 characters without the `**`.
- Summaries: one sentence, at most 100 characters.
- `accomplishment`: what the person can do now, one short sentence, shown
  when they finish ("You made your own agent.").
- Milestone titles: past tense, sentence case, no period ("Made a space").
- `learnMore`: an optional `{ "title", "url" }` link at the foot of a step,
  for people who want the longer story. The title is sentence case, at most
  32 characters, no period; the URL is an https page.
- `reveal`: `"modelPicker"` on a step whose highlight sits inside the model
  picker. **Show Me** opens the picker; beginning the step never does.
- `essentials` in the index: the lessons every learning plan starts with,
  in order, before the lessons the interview's answers pick.
- Interview titles end in "?".
