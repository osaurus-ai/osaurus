"""Helpers for the text of the fold recall sets: one exchange, and tool
results with many similar lines, one or two of which matter."""

import random

ROUTINE_CHARACTERS = 2200  # a result of 600 tokens, about 2,400, counts as bulky


def say(topic, user, assistant, *facts, tools=()):
    """facts: (kind, text, literals, question). tools: (name, arguments, result)."""
    return {"topic": topic, "user": user, "assistant": assistant, "facts": list(facts), "tools": list(tools)}


def rows(title, count, make, seed, special=None):
    """`make(rng, i)` writes line i; `special` replaces lines by index."""
    rng = random.Random(seed)
    special = special or {}
    lines = [special.get(i) or make(rng, i) for i in range(count)]
    return title + "\n" + "\n".join(lines)


def pick(rng, words):
    return rng.choice(words.split("|"))


def pages(rng, i, subject, traits):
    """One web search hit."""
    return (f"{i + 1}. {pick(rng, subject)} {pick(rng, 'guide|review|forum thread|comparison|checklist|FAQ|price list')} "
            f"({rng.randint(2022, 2026)}): {pick(rng, traits)}; {pick(rng, traits)}. Updated {rng.randint(1, 28)} "
            f"{pick(rng, 'January|March|April|June|September|November')}.")


PEOPLE = ("Aino|Bram|Celia|Dario|Edda|Farid|Greta|Ines|Jonas|Katya|Leif|Maren|Nadim|Oona|Pavel|Rosa|Sefa|Tove|Ugo|Vera|"
          "Wendel|Yusuf|Zita|Anselm|Corin|Delia|Fiona|Gustav|Ivo|Ludmila|Matteo|Nerys|Otmar|Petra")


def routine(kinds, *visits, start=0):
    """The lookups that come back every few days. A kind is (topic, what the
    user says each time, tool, arguments, title, fewest rows, line maker); a visit is
    (kind, the line that matters or None, reply, facts...). Results stay just
    under the size that folds as a bulky result."""
    seen, out = {}, []
    for number, (kind, special, reply, *facts) in enumerate(visits, start):
        topic, asks, tool, arguments, title, count, make = kinds[kind]
        nth = seen[kind] = seen.get(kind, -1) + 1
        at = {(number * 7 + 4) % (count - 2): special} if special else None
        text = ""
        while len(text) < ROUTINE_CHARACTERS:
            text = rows(title, count, make, 1000 + number * 17 + len(kind), at)
            count += 1
        out.append(say(topic, asks[nth % len(asks)], reply, *facts, tools=[(tool, arguments, text)]))
    return out


def weave(main, extra):
    """`extra` spread evenly through `main`, each list in its own order."""
    out, taken = [], 0
    for index, entry in enumerate(main):
        out.append(entry)
        due = round((index + 1) * len(extra) / len(main))
        out += extra[taken:due]
        taken = due
    return out


def mail(subjects, lines):
    def make(rng, i):
        return (f"{7 + i // 3:02d}:{rng.randint(10, 59)} {pick(rng, PEOPLE)} {rng.choice('ABCDEFGHKLMNPRSTVW')}. | "
                f"{pick(rng, subjects)} | {pick(rng, lines)}")
    return make


def table(*columns):
    """Each column is a|b|c, or (low, high) for a number."""
    def make(rng, i):
        return f"{i + 1}, " + ", ".join(str(rng.randint(*c)) if isinstance(c, tuple) else pick(rng, c) for c in columns)
    return make
