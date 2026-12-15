import argparse

from . import storage
from .models import Item

DEFAULT_FILE = "inventory.json"


def main(argv=None):
    parser = argparse.ArgumentParser(prog="inventory")
    parser.add_argument("--file", default=DEFAULT_FILE)
    commands = parser.add_subparsers(dest="command", required=True)
    add = commands.add_parser("add")
    add.add_argument("name")
    add.add_argument("quantity", type=int, nargs="?", default=1)
    add.add_argument("--location")
    commands.add_parser("list")
    args = parser.parse_args(argv)

    items = storage.load(args.file)
    if args.command == "add":
        for item in items:
            if item.name == args.name:
                item.quantity += args.quantity
                if args.location:
                    item.location = args.location
                break
        else:
            items.append(Item(args.name, args.quantity, args.location))
        storage.save(args.file, items)
        print(f"added {args.quantity} {args.name}")
    else:
        for item in sorted(items, key=lambda i: i.name):
            print(f"{item.name}\t{item.quantity}\t{item.location or '-'}")
    return 0
