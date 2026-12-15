import json
from pathlib import Path

from .models import Item


def load(path):
    path = Path(path)
    if not path.exists():
        return []
    return [Item(name=row["name"], quantity=row["quantity"]) for row in json.loads(path.read_text())]


def save(path, items):
    data = [{"name": item.name, "quantity": item.quantity} for item in items]
    Path(path).write_text(json.dumps(data, indent=2) + "\n")
