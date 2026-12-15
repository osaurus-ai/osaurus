import json
from pathlib import Path

from .models import Item


def load(path):
    path = Path(path)
    if not path.exists():
        return []
    return [
        Item(name=row["name"], quantity=row["quantity"], location=row.get("location"))
        for row in json.loads(path.read_text())
    ]


def save(path, items):
    data = [{"name": item.name, "quantity": item.quantity, "location": item.location} for item in items]
    Path(path).write_text(json.dumps(data, indent=2) + "\n")
