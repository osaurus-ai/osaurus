"""A to-do list kept in todo.json next to this file."""
import json
import sys
from pathlib import Path

STORE = Path(__file__).with_name("todo.json")


def load():
    return json.loads(STORE.read_text()) if STORE.exists() else []


def save(items):
    STORE.write_text(json.dumps(items, indent=2) + "\n")


def main(argv):
    if not argv or argv[0] not in {"add", "list", "done"}:
        print("usage: todo.py add TEXT | list | done NUMBER", file=sys.stderr)
        return 2
    items = load()
    command, rest = argv[0], argv[1:]
    if command == "add":
        text = " ".join(rest).strip()
        if not text:
            print("Nothing to add.", file=sys.stderr)
            return 2
        items.append({"text": text, "done": False})
        save(items)
        print(f"Added {len(items)}. {text}")
    elif command == "list":
        if not items:
            print("Your list is empty.")
        for number, item in enumerate(items, start=1):
            print(f"{number}. [{'x' if item['done'] else ' '}] {item['text']}")
    else:
        if len(rest) != 1 or not rest[0].isdigit() or not 1 <= int(rest[0]) <= len(items):
            print(f"There is no item {' '.join(rest) or '(none given)'}.", file=sys.stderr)
            return 1
        items[int(rest[0]) - 1]["done"] = True
        save(items)
        print(f"Done: {items[int(rest[0]) - 1]['text']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
