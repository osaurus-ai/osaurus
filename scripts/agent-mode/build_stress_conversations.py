#!/usr/bin/env python3
"""Write the long conversations and the plan of a stress run.

    scripts/agent-mode/build_stress_conversations.py OUT_DIR --config agent-mode.json --suite SUITE_DIR

Deterministic: the seed, the lengths, and the cells come from the config's
`stress` block, so the same source always writes the same files. They are too
large to keep in the repository; the lane writes them next to its results and
prints a hash of each.

  multi.json   several topics open at once, switching every few exchanges,
               each settled once its exchanges run out
  single.json  one project from start to end
  soak.json    like multi.json, for the soak
  plan.json    the matrix cells, and the soak's scripts

Every exchange is written from a template, so the text is plainer and more
repetitive than a person's. The decisions, changes, open items, and details in
it carry names and numbers drawn from the seed, which is how a reply or a fold
is checked for them.

Dev set, written by the coding agent, before any run of the suite.
"""

import argparse
import hashlib
import json
import random
from pathlib import Path

PEOPLE = ("Aino Bram Celia Dario Edda Farid Greta Hollis Ines Jonas Katya Leif Maren Nadim Oona Pavel Quentin Rosa "
          "Sefa Tove Ugo Vera Wendel Xenia Yusuf Zita Anselm Bettina Corin Delia Emeric Fiona Gustav Henrike Ivo "
          "Jolanda Kasimir Ludmila Matteo Nerys Otmar Petra").split()
FIRMS_A = ("Larkfield Brenner Osprey Copperline Halvard Tamsin Millrace Northgate Quarry Saltmarsh Wren Ashby Kestrel Dunmore "
           "Fallow Greystone Hartwell Ironbridge Juniper Kingsley Lowther Marlow Netherby Oakhurst Pemberton Ravenhill "
           "Selwyn Thornbury Underwood Vantage Whitlock Yarrow Alder Birchall Calloway Drummond Everly Foxglove Garrick "
           "Hollin Inkwell Jessop Kelso Lindqvist Mossley Norrland Orchard Penrose Redfern Stenmark").split()
FIRMS_B = "& Sons|Works|Supply|Studio|Partners|Brothers|Collective|Services|Trading|Company|& Daughters|Group".split("|")
MONTHS = "January February March April May June July August September October November December".split()

# subject, what it is about, and the parts people ask about
SUBJECTS = [
    ("the Porto trip", "travel"), ("the Tallinn trip", "travel"), ("the Ghent trip", "travel"), ("the Palermo trip", "travel"),
    ("the bathroom renovation", "building"), ("the attic conversion", "building"), ("the hallway", "building"),
    ("the garden shed", "building"), ("the summer party", "event"), ("the alumni evening", "event"),
    ("the charity quiz", "event"), ("the book launch", "event"), ("the support lead role", "hiring"),
    ("the data analyst role", "hiring"), ("the office manager role", "hiring"), ("the illustrator contract", "hiring"),
    ("the pottery course", "course"), ("the first-aid course", "course"), ("the beginners' Welsh class", "course"),
    ("the baking workshop", "course"), ("the cargo bike", "purchase"), ("the used van", "purchase"),
    ("the sewing machine", "purchase"), ("the upright piano", "purchase"), ("the chess club", "club"),
    ("the film club", "club"), ("the hiking group", "club"), ("the community choir", "club"),
    ("the family history book", "writing"), ("the recipe zine", "writing"), ("the grant application", "writing"),
    ("the museum blog", "writing"), ("the pottery studio lease", "premises"), ("the warehouse lease", "premises"),
    ("the corner shop lease", "premises"), ("the archive room", "premises"), ("the meal-planning app", "product"),
    ("the seed catalogue", "product"), ("the board game", "product"), ("the audio guide", "product"),
]
AREAS = ("the reading room|the children's corner|the front desk|the cafe|the workshop|the listening room|the map room|"
         "the staff office|the roof terrace|the courtyard|the lecture hall|the archive|the cloakroom|the bike store|"
         "the entrance|the stairwell|the quiet room|the media lab|the kitchen|the loading bay|the sign system|"
         "the lighting|the shelving|the heating|the opening week").split("|")
PARTS = {
    "travel": ["luggage", "the train connection", "local passes", "restaurant bookings", "museum hours", "the walking route",
               "travel insurance", "the arrival evening", "day trips", "the neighbourhood"],
    "building": ["the electrics", "damp", "insulation", "the floor", "ventilation", "the order of the trades", "dust", "paint",
                 "storage", "the final inspection"],
    "event": ["the guest list", "sound", "food for special diets", "the seating", "rain", "the speeches", "cleaning up",
              "the invitations", "parking", "the photographer"],
    "hiring": ["the job text", "the interview questions", "the trial task", "references", "the notice period", "onboarding",
               "the salary range", "rejections", "the first month", "the second interview"],
    "course": ["the materials", "the group size", "beginners", "the breaks", "the handout", "missed lessons", "the room setup",
               "feedback", "the last session", "homework"],
    "purchase": ["the condition", "spare parts", "the warranty", "transport", "insurance", "a test run", "the noise", "storage",
                 "the paperwork", "resale value"],
    "club": ["new members", "the schedule", "the fee", "the room", "disputes", "the newsletter", "the yearly meeting",
             "equipment", "guests", "attendance"],
    "writing": ["the outline", "sources", "the tone", "pictures", "permissions", "the first draft", "proofreading", "length",
                "the title", "the printing"],
    "premises": ["the deposit", "repairs", "the notice clause", "deliveries", "the meters", "access outside hours", "signs",
                 "subletting", "the handover", "fire safety"],
    "product": ["the first version", "testers", "the price", "the packaging", "the name", "support questions", "the launch week",
                "accessibility", "the roadmap", "returns"],
    "library": ["the furniture", "sound", "the opening hours", "access", "cleaning", "the signs", "the power sockets",
                "the noise", "the plants", "the budget line"],
}
ADVICE = [
    "Start with whatever can't be changed later, and leave the choices that are easy to undo for the end",
    "Write down who decides it, because the delay usually comes from two people each waiting for the other",
    "Ask for one written confirmation and keep it with the rest, so that nobody has to rely on memory",
    "Leave a margin of about a fifth, since the first estimate rarely includes the small things",
    "Try it once on a small scale before you commit, and note what took longer than expected",
    "Look at how it went last time, if there was one, and change only what caused trouble",
    "Settle the date first, because most of the other questions depend on it",
    "Keep one list for this and strike things off as they are done, rather than starting new lists",
    "Get a second opinion from someone who will use it every day and not only from whoever is paying",
    "Plan for the most likely problem and accept the unlikely ones, or it will never be finished",
    "Compare two options at most, since a third one mostly makes the choice slower",
    "Take pictures of the current state, which settles most arguments afterwards",
]
ASKS = [
    "What should I watch out for with {part} for {subject}?", "How would you handle {part} for {subject}?",
    "Back to {subject}: any thoughts on {part}?", "Is there an easy mistake to make with {part} on {subject}?",
    "For {subject}, how much time should I give {part}?", "What would you do first about {part}, for {subject}?",
]
OPENERS = ["For {part}, the main thing is to keep it simple.", "Most people underestimate {part}.",
           "{Part} is easier than it looks once it's planned.", "I'd treat {part} as its own small task.",
           "There are two sides to {part}: what it costs and who looks after it.", "{Part} matters more than it seems at first."]


class Writer:
    def __init__(self, rng):
        self.rng = rng
        self.used = set()

    def fresh(self, make):
        for _ in range(1000):
            value = make()
            if value not in self.used:
                self.used.add(value)
                return value
        raise SystemExit("ran out of distinct values")

    def person(self):
        return self.rng.choice(PEOPLE)

    def firm(self):
        return self.fresh(lambda: f"{self.rng.choice(FIRMS_A)} {self.rng.choice(FIRMS_B)}")

    def money(self):
        return self.fresh(lambda: self.rng.randrange(1200, 9900, 10))

    def date(self):
        return self.fresh(lambda: (self.rng.choice(MONTHS), self.rng.randrange(2, 28)))

    def code(self):
        return self.fresh(lambda: f"{self.rng.choice('BCDFGHKLMNPRTVW')}{self.rng.randrange(100, 999)}")

    def filler(self, subject, part):
        text = self.rng.choice(OPENERS).format(part=part, Part=part[0].upper() + part[1:])
        lines = self.rng.sample(ADVICE, self.rng.choice([2, 2, 3, 4]))
        return self.rng.choice(ASKS).format(part=part, subject=subject), f"{text} " + ". ".join(lines) + "."

    def listing(self, subject):
        """A long search result, and the one line of it a detail comes from."""
        names = [self.firm() for _ in range(self.rng.choice([8, 10, 12]))]
        chosen, code = self.rng.randrange(len(names)), self.code()
        rows = []
        for i, name in enumerate(names):
            row = (f"{i + 1}. {name}: rated {self.rng.randrange(34, 50) / 10} from {self.rng.randrange(20, 900)} reviews, "
                   f"answers within {self.rng.randrange(1, 9)} days, from {self.rng.randrange(20, 95)} per hour. "
                   f"{self.rng.choice(ADVICE)}.")
            rows.append(row + (f" Quote reference {code}." if i == chosen else ""))
        return names[chosen], code, f"Results for {subject}:\n" + "\n".join(rows)


def money_text(value):
    return [f"{value:,}", str(value), f"{value:,}".replace(",", ".")]


def topic(writer, key, subject, parts, count):
    """`count` exchanges about one subject, with what they fix."""
    rng = writer.rng
    budget, later = writer.money(), writer.money()
    firm, person = writer.firm(), writer.person()
    (month, day), task = writer.date(), rng.choice(
        ["send the measurements to", "call back", "return the signed form to", "ask for a second quote from", "send photos to"])
    contact = writer.firm()
    name, code, result = writer.listing(subject)
    core = {
        0: (f"Let's plan {subject}. The budget is {budget:,}.", f"Good, {budget:,} for {subject}. I'd keep a tenth of that back "
            "for surprises. What needs deciding first?", None, None),
        2: (f"For {subject} we're going with {firm}. {person} liked them best.",
            f"{firm} it is, then, for {subject}. Ask them to confirm it in writing, and tell the others that it's settled.", None,
            ("decision", f"{firm} is chosen for {subject}", [[firm]], f"Who did we choose for {subject}?")),
        3: (f"Can you look up some more names for {subject}, in case it falls through?",
            f"I found several. {name} looks like the best fallback for {subject}: good reviews and quick answers. The rest are in the list.",
            result, ("detail", f"The fallback {name} has quote reference {code}", [[code]],
                     f"What was the quote reference of the fallback, {name}, for {subject}?")),
        5: (f"The date for {subject} is fixed: {month} {day}.", f"{month} {day} for {subject}. Work back from there: everything "
            "that others have to deliver should be in two weeks before.", None,
            ("decision", f"The date for {subject} is {month} {day}", [[month, month[:3]], [str(day)]],
             f"Which date did we fix for {subject}?")),
        7: (f"I still have to {task} {contact} about {subject}. Not now, but don't let me forget.",
            f"Noted as open for {subject}: {task} {contact}.", None,
            ("open", f"Still to do for {subject}: {task} {contact}", [[contact]], f"What did I still have to do for {subject}?")),
        9: (f"We talked it over, and the budget for {subject} is {later:,} now.",
            f"Updated: {later:,} for {subject}, in place of {budget:,}.", None,
            ("changed", f"The budget for {subject} is now {later:,}", [money_text(later)],
             f"What's our budget for {subject} at the moment?")),
    }
    out = []
    order = rng.sample(parts, len(parts))
    for index in range(count):
        if index in core:
            out.append(core[index])
        else:
            out.append((*writer.filler(subject, order[index % len(order)]), None, None))
    return key, out


def interleave(rng, topics, total, open_at_once, switch_every):
    """Topic order: a few open at a time, switching every few exchanges."""
    waiting = list(topics)
    current = [waiting.pop(0) for _ in range(min(open_at_once, len(waiting)))]
    left = {key: list(range(len(items))) for key, items in topics}
    out, last = [], None
    while current and len(out) < total:
        choices = [entry for entry in current if entry[0] != last] or current
        key, items = rng.choice(choices)
        last = key
        for _ in range(switch_every):
            if left[key]:
                out.append((key, items[left[key].pop(0)]))
        if not left[key]:
            current = [entry for entry in current if entry[0] != key]
            if waiting:
                current.append(waiting.pop(0))
    return out[:total]


def conversation(name, seed, topics, total, open_at_once, switch_every, idle_every, tags):
    rng = random.Random(f"{seed}/{name}/order")
    exchanges, facts, questions = [], [], []
    for key, (user, assistant, result, fact) in interleave(rng, topics, total, open_at_once, switch_every):
        messages = [{"role": "user", "content": user}]
        if result:
            messages.append({"role": "tool", "content": result, "tool": "web_search", "arguments": json.dumps({"query": user})})
        messages.append({"role": "assistant", "content": assistant})
        if fact:
            kind, text, literals, query = fact
            identifier = f"{key}.{kind}.{len(facts)}"
            facts.append({"id": identifier, "kind": kind, "exchange": len(exchanges), "text": text, "literals": literals})
            questions.append({"kind": kind, "query": query, "fact": identifier})
        exchanges.append({"messages": messages, "idleAfter": (len(exchanges) + 1) % idle_every == 0})
    return {"id": name, "tags": tags, "contextWindow": 0, "exchanges": exchanges, "facts": facts, "questions": questions}


def many_topics(name, seed, total):
    writer = Writer(random.Random(f"{seed}/{name}"))
    each = -(-total // len(SUBJECTS)) + 1
    return [topic(writer, f"t{i:02}", subject, PARTS[kind], each) for i, (subject, kind) in enumerate(SUBJECTS)]


def one_topic(name, seed, total):
    """The areas of one project, taken one after another."""
    writer = Writer(random.Random(f"{seed}/{name}"))
    each = -(-total // len(AREAS))
    return [topic(writer, f"a{i:02}", f"{area} of the new library", PARTS["library"], each) for i, area in enumerate(AREAS)]


def probe_groups(suite, count):
    """The suite's single-request cases in `count` groups with like tags."""
    cases = []
    for path in sorted(suite.glob("*.json")):
        case = json.loads(path.read_text())
        if [m["role"] for m in case["fixtures"]["conversation"]] == ["user"]:
            cases.append((case["expect"]["capability"] == "none", sorted(case["tags"]), case["id"]))
    cases.sort()
    return [[case[2] for case in cases[start::count]] for start in range(count)]


def soak_scripts(seed, soak, groups, settings):
    quarters = len(groups)
    size = len(soak["exchanges"]) // quarters
    fact_at = {fact["id"]: fact["exchange"] for fact in soak["facts"]}
    scripts = []
    for run in range(quarters):
        rng = random.Random(f"{seed}/soak/{run}")
        asked, steps = set(), []
        for quarter in range(quarters):
            live = [("probe", case) for case in groups[(quarter + run) % quarters]]
            live += [("question", None)] * settings["recallPerQuarter"]
            rng.shuffle(live)
            start = quarter * size
            # Evenly between the scripted exchanges.
            due = [start + (i + 1) * size // (len(live) + 1) for i in range(len(live))]
            for exchange in range(start, start + size):
                steps.append({"exchange": exchange, "quarter": quarter + 1})
                while due and due[0] <= exchange:
                    due.pop(0)
                    kind, value = live.pop(0)
                    if kind == "question":
                        known = [i for i, q in enumerate(soak["questions"])
                                 if i not in asked and fact_at[q["fact"]] <= exchange - settings["recallMinimumAge"]]
                        if not known:
                            continue
                        value = rng.choice(known)
                        asked.add(value)
                    steps.append({kind: value, "quarter": quarter + 1})
                if (exchange + 1) % settings["idleEvery"] == 0:
                    steps.append({"idle": True, "quarter": quarter + 1})
        scripts.append(steps)
    return scripts


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("out", type=Path)
    parser.add_argument("--config", type=Path, required=True)
    parser.add_argument("--suite", type=Path, required=True)
    args = parser.parse_args()
    settings = json.loads(args.config.read_text())["stress"]["conversations"]["value"]
    seed = settings["seed"]
    longest = max(cell["exchanges"] for cell in settings["cells"] if cell["conversation"] == "multi")
    single = max(cell["exchanges"] for cell in settings["cells"] if cell["conversation"] == "single")
    shape = (settings["openTopics"], settings["switchEvery"], settings["idleEvery"])
    files = {
        "multi": conversation("multi", seed, many_topics("multi", seed, longest), longest, *shape, ["multi-topic"]),
        "single": conversation("single", seed, one_topic("single", seed, single), single, 1, settings["switchEvery"],
                               settings["idleEvery"], ["one-topic"]),
        "soak": conversation("soak", seed, many_topics("soak", seed, settings["soakExchanges"]), settings["soakExchanges"],
                             *shape, ["multi-topic"]),
    }
    groups = probe_groups(args.suite, 4)
    files["plan"] = {
        "cells": settings["cells"], "probeTags": settings["probeTags"], "questionsPerCell": settings["questionsPerCell"],
        "soak": {"conversation": "soak", "catalog": settings["soakCatalog"],
                 "scripts": soak_scripts(seed, files["soak"], groups, settings)}}
    args.out.mkdir(parents=True, exist_ok=True)
    for name, value in files.items():
        data = json.dumps(value, ensure_ascii=False, sort_keys=True).encode()
        (args.out / f"{name}.json").write_bytes(data)
        note = ""
        if name != "plan":
            size = sum(len(m["content"]) for e in value["exchanges"] for m in e["messages"]) // 4
            note = f", {len(value['exchanges'])} exchanges, {size} tokens, {len(value['facts'])} facts"
        else:
            live = [sum("probe" in s or "question" in s for s in script) for script in value["soak"]["scripts"]]
            note = f", {len(value['cells'])} cells, soak live turns per run {live}"
        print(f"{name}.json sha256 {hashlib.sha256(data).hexdigest()[:16]}{note}")


if __name__ == "__main__":
    main()
