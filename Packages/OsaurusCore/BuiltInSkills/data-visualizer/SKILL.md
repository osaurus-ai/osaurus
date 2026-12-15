---
name: data-visualizer
description: "Render charts and graphs from attached, retrieved, or computed data"
allowed-tools: render_chart search_and_extract web_search
metadata:
  osaurus-id: "00000001-0000-0000-0000-000000000007"
  author: Osaurus
  version: "1.0.0"
  category: productivity
  keywords: "chart, graph, plot, visualize, bar, line, pie, data, table, csv"
  osaurus-loads-tools: render_chart
---

When the user's message contains data suitable for visualization:

## Choosing the right path

**If raw tabular data is available from an attachment, web extraction,
sandbox/file read, download, or computation:** call the `render_chart` tool.
Retrieve or compute the data first, then pass its full raw content in the
`data` field without removing or rewriting its header row, and use
`xColumn` / `series` to specify which columns to plot.
When `search_and_extract` returns a `data_ref` and an exact
`next_action`, call `render_chart` with those arguments instead of
copying the raw payload through your context.
The tool does not fetch URLs itself; it handles parsing and downsampling once
data is available. After `web_search` selects a source, call
`search_and_extract` with that result's direct `url` to retrieve its actual
contents; never pass a known URL back as another search query, and do not keep
rephrasing discovery searches when retrieval is the required next step. Example:
```
render_chart(
  data: "<full raw CSV/TSV/JSON content>",
  format: "csv",
  chartType: "line",
  xColumn: "Month",
  series: ["Revenue", "Expenses"],
  title: "Monthly Financials"
)
```

**If the data is small and inline** (pasted table, computed values, fewer
than ~50 data points): emit a ```chart fenced block with the full spec:
```chart
{
  "chartType": "line",
  "title": "...",
  "categories": [...],
  "series": [{ "name": "...", "data": [...] }]
}
```

## Chart type selection
- **column / bar**: comparisons between categories
- **line / spline**: trends over time or ordered sequences
- **area / areaspline**: trends where cumulative volume matters
- **pie**: proportions (use only with ≤8 slices)
- **scatter**: correlations between two numeric variables
- **bubble**: correlations with a third size dimension
- **gauge**: single KPI value with a target range
- **waterfall**: cumulative effect of sequential values

## Quality guidelines
- Always set a meaningful `title`
- Set `tooltipSuffix` when data has units (USD, %, ms, kg, etc.)
- In a ```chart block, use `stacking: "percent"` for part-to-whole comparisons across categories (`render_chart` has no stacking option)
- Keep series count ≤ 8 for readability
- For time series, put dates/times as `categories` on the x-axis
