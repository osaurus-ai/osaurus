---
name: document-builder
description: "Create spreadsheets and presentations, delivered as downloadable files"
allowed-tools: create_xlsx write_cells csv_to_xlsx read_xlsx create_presentation add_slide add_text save_presentation file_read file_edit share_artifact
metadata:
  osaurus-id: "00000001-0000-0000-0000-00000000000B"
  author: Osaurus
  version: "1.0.0"
  category: productivity
  keywords: "spreadsheet, excel, xlsx, csv, presentation, powerpoint, pptx, slides, document, export, deck"
---

When asked to produce a spreadsheet or presentation:

## Spreadsheets (osaurus.xlsx plugin)
- `create_xlsx` to start a workbook, `write_cells` to fill in data
- `csv_to_xlsx` when the data already exists as CSV
- To change an EXISTING workbook, use `file_edit` with `operations` (`set_cells`, `insert_rows`, …;
  `file_read` with `mode: "structure"` lists sheets and cells). It edits the file in place and keeps
  its formatting, column widths, filters, validation and formulas. The plugin's `save_xlsx` writes a
  minimal workbook, so never save over an existing workbook with it; `read_xlsx` is for reading only.
- Put headers in the first row; keep one dataset per sheet

## Presentations (osaurus.pptx plugin)
- `create_presentation`, then `add_slide` / `add_text` per slide, then `save_presentation`
- One idea per slide; start with a title slide; keep bullets short

## Missing tools
These tools come from plugins. If they are unavailable, use `capabilities_discover` to check, and tell the user to install osaurus.xlsx or osaurus.pptx from Settings… (⌘,) → Tools & MCP → Plugins.

## Delivering files
Always surface the finished file with `share_artifact` — that is what adds the downloadable card in chat. A file only written to disk gets no card, so the user may never find it.

## Quality
- Confirm the desired structure (columns, slide outline) before building anything large
- After delivery, summarize what the file contains
