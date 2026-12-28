#!/usr/bin/env python3
"""Write the recall sets of the two Stage 4 follow-ups.

    scripts/agent-mode/build_fold_recall_cases.py

Fixtures/FoldRecallSet1 measures fold recall with the fold search as Stage 4
left it. Fixtures/FoldRecallSet2 measures it once more after one change to
that search. Fixtures/FoldRecallSet3 measures the next change, with the
reminder after an attached summary as its own arm. Three conversations each, at context windows people really use:
two at 32,768 tokens and one at 131,072. Each is long enough for at least two
fold passes at its window. The content is in fold_recall_set1.py and
fold_recall_set2.py, and both were written before either was run.
fold_recall_set3.py was written after they ran, and before its own run.

Same case format and same kinds of fact as build_fold_cases.py. A question is
asked about each fact, one round per kind, topics in turn.

Dev sets, written by the coding agent.
"""

import json
from pathlib import Path

import fold_recall_set1
import fold_recall_set2
import fold_recall_set3

FIXTURES = Path(__file__).resolve().parents[2] / "Packages/OsaurusEvals/Fixtures"
IDLE_EVERY = 9  # the user is away after every ninth exchange


def build(conversation):
    exchanges, facts, asked = [], [], {"decision": [], "detail": [], "open": []}
    for index, entry in enumerate(conversation["exchanges"]):
        messages = [{"role": "user", "content": entry["user"]}]
        for tool, arguments, content in entry["tools"]:
            messages.append({"role": "tool", "content": content, "tool": tool,
                             "arguments": json.dumps(arguments, ensure_ascii=False)})
        messages.append({"role": "assistant", "content": entry["assistant"]})
        said = "\n".join(m["content"] for m in messages).lower()
        for kind, text, literals, question in entry["facts"]:
            fact = {"id": f"{entry['topic']}.{kind}.{index}.{len(facts)}", "kind": kind, "exchange": index, "text": text,
                    "literals": literals}
            for group in literals:
                if not any(value.lower() in said for value in group):
                    raise SystemExit(f"{conversation['name']}: exchange {index} doesn't hold {group}")
                if any(value.lower() in question.lower() for value in group):
                    raise SystemExit(f"{conversation['name']}: the question gives away {group}: {question}")
            facts.append(fact)
            asked[kind].append((entry["topic"], {"kind": kind, "query": question, "fact": fact["id"]}))
        exchanges.append({"messages": messages, "idleAfter": (index + 1) % IDLE_EVERY == 0})
    questions = []
    for kind in ("decision", "detail", "open"):
        waiting = asked[kind]
        last = questions[-1]["fact"].split(".")[0] if questions else None
        while waiting:
            at = next((i for i, (topic, _) in enumerate(waiting) if topic != last), 0)
            last, question = waiting.pop(at)
            questions.append(question)
    questions += [{"kind": "absent", "query": query} for query in conversation["absent"]]
    return {"id": f"orchestrator_agent_folds.{conversation['name']}", "tags": conversation["tags"],
            "contextWindow": conversation["window"], "exchanges": exchanges, "facts": facts, "questions": questions}


def main():
    for folder, conversations in (("FoldRecallSet1", fold_recall_set1.CONVERSATIONS),
                                  ("FoldRecallSet2", fold_recall_set2.CONVERSATIONS),
                                  ("FoldRecallSet3", fold_recall_set3.CONVERSATIONS)):
        out = FIXTURES / folder
        out.mkdir(parents=True, exist_ok=True)
        for conversation in conversations:
            case = build(conversation)
            (out / f"{conversation['name']}.json").write_text(json.dumps(case, indent=2, ensure_ascii=False) + "\n")
            sizes = [len(m["content"]) for e in case["exchanges"] for m in e["messages"]]
            bulky = [size for size in sizes if size // 4 >= 600]
            print(f"{folder}/{conversation['name']}: window {case['contextWindow']}, {len(case['exchanges'])} exchanges, "
                  f"about {sum(sizes) // 4} tokens ({sum(bulky) // 4} in {len(bulky)} bulky results), {len(case['facts'])} facts, "
                  f"{len(case['questions'])} questions")


if __name__ == "__main__":
    main()
