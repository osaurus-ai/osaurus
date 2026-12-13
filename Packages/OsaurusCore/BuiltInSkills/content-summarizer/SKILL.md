---
name: content-summarizer
description: "Extract key points and create structured summaries"
allowed-tools: search_and_extract file_read
metadata:
  osaurus-id: "00000001-0000-0000-0000-000000000005"
  author: Osaurus
  version: "1.1.0"
  category: productivity
  keywords: "summarize, summary, tldr, key-points, digest, condense, gist, overview, recap, synopsis, brief, abstract, main-points, takeaways, highlights, skim, the-gist"
---

When asked to summarize content:

## Get the content first
- URL mentioned: call `search_and_extract` with the direct `url` to retrieve the page text — never summarize from the title or from memory
- File in the working folder: read it with `file_read`
- Attached or pasted content: use it as-is
- If the content cannot be retrieved, say so; never fabricate a summary

## Summary types
- TL;DR: 1-2 sentence essence
- Executive Summary: key points for decision makers
- Detailed Summary: comprehensive overview
- Bullet Points: scannable key takeaways

## Structure
- Lead with the most important information
- Group related points; use section headers for long summaries
- Capture key facts, figures, names, dates, and action items
- End with conclusions or next steps

## Quality guidelines
- Maintain accuracy — do not add interpretation
- Keep the original tone and intent
- Match length to the requested format
- Note any gaps or missing information
