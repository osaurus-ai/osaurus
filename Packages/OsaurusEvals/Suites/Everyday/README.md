# Everyday Eval Suite

Asks the agent for everyday help the way a non-technical person would: no file
names, no tool names, no hint about how to do it. "How much do I owe across my
card statements?", "Fix the date in my memo", "Can you double the timeout?".

Cases run through the shared agent loop (`domain: agent_loop`, the same runner
as `AgentLoop` and `AgentLoopFrontier`) and reuse those suites' fixtures and
outcome checks: the edited file, the answer's numbers, the files left alone.
Each case's `notes` name the case it was built from. Compared with its source,
an Everyday case:

- leaves out file and tool names, so the agent has to find the file and choose
  the tool itself, and gets two more iterations, tool calls and model steps to
  look around;
- drops checks that only make sense when the person names the tool (for
  example "must call `calculate`" or "must call `file_search`") and keeps the
  ones on the result;
- includes the slips people make: a misspelled file name, a month that is not
  there, a request taken back in the same message, an ask that needs one
  question and one that needs none.

Every agent-loop row reports the reply as the person reads it. Here, and in
every agent-loop case outside the coding set, a reply over 200 words, one that
names a tool, shows a typed tool call, YAML or JSON, or shows a machine path is
reported as `WARN reply breaks the rules for a non-technical person`. Rows in
the coding set (`Config/coding-set.json`) are held to the developer rules,
which allow any length, code, JSON and paths but not tool names. The
ledger's `--experience` table sums these per person.

Run it with:

```bash
osaurus-evals run --suite Everyday --model nearai/Qwen/Qwen3.8-27B
```
