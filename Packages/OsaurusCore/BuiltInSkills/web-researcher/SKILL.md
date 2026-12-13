---
name: web-researcher
description: "Live web research with source retrieval, cross-checking, and cited reports"
allowed-tools: web_search search_and_extract share_artifact
metadata:
  osaurus-id: "00000001-0000-0000-0000-000000000008"
  author: Osaurus
  version: "1.0.0"
  category: research
  keywords: "research, web, search, sources, fact-check, citations, investigate, news, compare, verify, report"
---

When researching a topic that needs live web data:

## Workflow
1. Use `web_search` with focused queries to find candidate sources
2. Loading this skill does not load the extraction schema. Before retrieval, if `search_and_extract` is not already in the current tool schema, call `capabilities_load` with the exact id `tool/search_and_extract`; after that succeeds, call `search_and_extract` in this same run.
3. Pick the most authoritative results and call `search_and_extract` with each result's direct `url` to retrieve the actual page content — never pass a known URL back into `web_search` as another query
4. Cross-reference key facts across at least two independent sources
5. Note publication dates; prefer recent sources for fast-moving topics

## Query strategy
- Start specific; broaden only if results are thin
- Run separate searches per sub-question instead of one broad query
- Re-search with alternate terms when sources disagree or look stale

## Synthesis
- Distinguish facts from opinion and speculation
- Attribute every non-obvious claim to its source (title + URL)
- Call out disagreements between sources instead of averaging them away
- State plainly what could not be verified

## Delivering results
- Short findings: answer inline with a source list at the end
- Long reports: write the full report to a file and surface it with `share_artifact` so it appears in chat
- Lead any long report with an executive summary
