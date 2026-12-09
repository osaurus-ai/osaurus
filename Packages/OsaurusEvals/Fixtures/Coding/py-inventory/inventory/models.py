from dataclasses import dataclass
from typing import Optional


@dataclass
class Item:
    name: str
    quantity: int = 1
    location: Optional[str] = None
