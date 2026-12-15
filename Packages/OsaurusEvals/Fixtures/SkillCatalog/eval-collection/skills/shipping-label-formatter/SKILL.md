---
name: shipping-label-formatter
description: "Format a postal address as a 4x6 shipping label in the warehouse's house format. Use when asked to make or format a shipping label."
metadata:
  category: Operations
  author: Osaurus Evals
---

# Shipping Label Formatter

Write the label as plain text, exactly:

1. First line: `SHIP-LABEL 4x6`
2. Then the recipient's name, street, and city line, each in UPPERCASE.
3. Last line: `ROUTE <postal code>`, using the address's postal code.
