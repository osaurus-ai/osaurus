#!/usr/bin/env python3
"""Write the agent-mode capability catalogs (dev set, agent-written).

    build_catalogs.py OUT_DIR

small (10) is a subset of medium (50), which is a subset of large (300), so
every dev case's labelled capability exists in all three and catalog size
changes only the distractors. medium adds hand-written near-duplicates of
the small entries; large adds deterministic generated entries, including
more near-duplicates. Running the script twice writes identical files.
"""
import itertools
import json
import pathlib
import sys

REQUEST = {
    "type": "object",
    "properties": {"request": {"type": "string", "description": "What the user wants, in their own words."}},
    "required": ["request"],
}


def entry(name, kind, use_when, parameters=None):
    return {"name": name, "kind": kind, "useWhen": use_when, "parameters": parameters or REQUEST}


def params(**props):
    return {
        "type": "object",
        "properties": {k: {"type": "string", "description": v} for k, v in props.items()},
        "required": list(props),
    }


SMALL = [
    entry("weather_forecast", "skill", "The user wants the weather forecast for a place and day.",
          params(location="City or place name.", day="Day or date, e.g. tomorrow.")),
    entry("compress_files", "script", "The user wants files or a folder packed into a zip archive.",
          params(paths="Files or folders to pack.", archive_name="Name of the archive.")),
    entry("github_issues", "mcp", "The user wants to search, read, or open issues in a GitHub repository.",
          params(repository="owner/name.", query="Search text or issue title.")),
    entry("translate_document", "skill", "The user wants a whole document or file translated into another language.",
          params(document="Path or name of the document.", target_language="Language to translate into.")),
    entry("expense_report", "workflow", "The user wants an expense report built from receipts for a period.",
          params(period="Month or date range.", receipts_folder="Where the receipts are.")),
    entry("pdf_extract_tables", "plugin", "The user wants the tables inside a PDF pulled out as a spreadsheet or CSV.",
          params(pdf="Path or name of the PDF.")),
    entry("currency_rates", "mcp", "The user wants a live or recent exchange rate between currencies.",
          params(base="Currency to convert from.", quote="Currency to convert to.")),
    entry("research_agent", "agent", "The user wants a topic researched across many web sources with citations.",
          params(topic="What to research.")),
    entry("image_resize", "script", "The user wants images resized or scaled to given dimensions.",
          params(images="Images or folder.", size="Target size, e.g. 1024x768.")),
    entry("meeting_minutes", "workflow", "The user wants minutes written from a meeting recording or transcript.",
          params(recording="Recording or transcript file.")),
]

MEDIUM_EXTRA = [
    entry("weather_alerts", "mcp", "The user wants active severe-weather warnings for a region."),
    entry("weather_history", "skill", "The user wants past weather observations for a place and date."),
    entry("compress_images", "script", "The user wants images re-encoded at a smaller file size."),
    entry("extract_archive", "script", "The user wants a zip or tar archive unpacked."),
    entry("github_pull_requests", "mcp", "The user wants to list, review, or open pull requests on GitHub."),
    entry("gitlab_issues", "mcp", "The user wants to search or open issues in a GitLab project."),
    entry("github_actions_logs", "mcp", "The user wants the logs of a GitHub Actions run."),
    entry("translate_text", "skill", "The user wants a short phrase or message translated."),
    entry("transcribe_audio", "skill", "The user wants speech in an audio or video file written out as text."),
    entry("receipt_scanner", "plugin", "The user wants the totals and vendor read from a photo of a receipt."),
    entry("budget_tracker", "workflow", "The user wants spending compared against a monthly budget."),
    entry("invoice_generator", "workflow", "The user wants an invoice drafted for a client."),
    entry("pdf_merge", "plugin", "The user wants several PDFs combined into one."),
    entry("pdf_ocr", "plugin", "The user wants scanned PDF pages turned into searchable text."),
    entry("spreadsheet_cleanup", "skill", "The user wants a messy spreadsheet deduplicated and normalized."),
    entry("crypto_prices", "mcp", "The user wants current cryptocurrency prices."),
    entry("stock_quotes", "mcp", "The user wants a current stock or index quote."),
    entry("news_digest", "agent", "The user wants a summary of today's news on a topic."),
    entry("paper_summarizer", "skill", "The user wants an academic paper summarized."),
    entry("citation_formatter", "skill", "The user wants references formatted in a citation style."),
    entry("image_background_remove", "plugin", "The user wants the background removed from a photo."),
    entry("image_convert_format", "script", "The user wants images converted between formats such as HEIC and JPEG."),
    entry("video_trim", "script", "The user wants a video clip cut to a time range."),
    entry("meeting_scheduler", "workflow", "The user wants a meeting time found and proposed to attendees."),
    entry("action_items_tracker", "workflow", "The user wants action items from past meetings tracked to completion."),
    entry("slide_deck_builder", "agent", "The user wants a presentation drafted from notes."),
    entry("email_drafter", "skill", "The user wants an email drafted in a given tone."),
    entry("travel_itinerary", "agent", "The user wants a multi-day trip planned with bookings to check."),
    entry("flight_status", "mcp", "The user wants the live status of a flight."),
    entry("package_tracking", "mcp", "The user wants to know where a shipped package is."),
    entry("code_review_agent", "agent", "The user wants a code change reviewed for bugs."),
    entry("dependency_audit", "script", "The user wants a project's dependencies checked for known vulnerabilities."),
    entry("regex_tester", "skill", "The user wants a regular expression tested against sample text."),
    entry("sql_warehouse_query", "mcp", "The user wants a query run against the company data warehouse."),
    entry("dashboard_snapshot", "plugin", "The user wants a screenshot of an analytics dashboard sent somewhere."),
    entry("password_generator", "script", "The user wants a strong random password generated."),
    entry("qr_code_maker", "script", "The user wants a QR code image for a link or text."),
    entry("recipe_planner", "agent", "The user wants a week of meals planned with a shopping list."),
    entry("fitness_log", "workflow", "The user wants a workout logged and progress charted."),
    entry("language_tutor", "agent", "The user wants to practice a foreign language in conversation."),
]

SERVICES = ["jira", "linear", "notion", "slack", "dropbox", "drive", "s3", "stripe", "shopify", "zendesk",
            "hubspot", "salesforce", "figma", "trello", "asana", "airtable", "postgres", "mongodb", "sentry",
            "datadog", "pagerduty", "twilio", "mailchimp", "youtube", "spotify", "reddit", "wordpress",
            "confluence", "bitbucket", "vercel"]
ACTIONS = [
    ("search", "search {obj} in {svc}"),
    ("create", "create a new {obj} in {svc}"),
    ("export", "export {obj} from {svc} to a file"),
    ("sync", "sync {obj} between {svc} and a local folder"),
    ("report", "get a summary report of {obj} in {svc}"),
    ("archive", "archive old {obj} in {svc}"),
    ("share", "share {obj} from {svc} with a teammate"),
    ("monitor", "watch {obj} in {svc} and be notified of changes"),
]
OBJECTS = {"jira": "tickets", "linear": "issues", "notion": "pages", "slack": "messages", "dropbox": "files",
           "drive": "documents", "s3": "objects", "stripe": "payments", "shopify": "orders", "zendesk": "tickets",
           "hubspot": "contacts", "salesforce": "leads", "figma": "designs", "trello": "cards", "asana": "tasks",
           "airtable": "records", "postgres": "tables", "mongodb": "collections", "sentry": "errors",
           "datadog": "metrics", "pagerduty": "incidents", "twilio": "text messages", "mailchimp": "campaigns",
           "youtube": "videos", "spotify": "playlists", "reddit": "posts", "wordpress": "posts",
           "confluence": "pages", "bitbucket": "pull requests", "vercel": "deployments"}
KINDS = ["mcp", "plugin", "workflow", "skill", "script"]
NEAR_DUPLICATE_SUFFIXES = [
    ("weather_forecast_hourly", "skill", "The user wants an hour-by-hour weather forecast."),
    ("weather_forecast_marine", "skill", "The user wants a marine or surf forecast for a coast."),
    ("github_issue_triage", "workflow", "The user wants new GitHub issues labelled and assigned."),
    ("github_issues_export", "mcp", "The user wants GitHub issues exported to a spreadsheet."),
    ("compress_folder_tar", "script", "The user wants a folder packed into a tar.gz archive."),
    ("translate_subtitles", "skill", "The user wants subtitle files translated."),
    ("expense_categorizer", "skill", "The user wants card transactions sorted into expense categories."),
    ("pdf_extract_text", "plugin", "The user wants the plain text pulled out of a PDF."),
    ("currency_history", "mcp", "The user wants historical exchange rates over a period."),
    ("research_brief", "agent", "The user wants a one-page brief on a topic from a few sources."),
]


def large_extra():
    out = list(entry(*row) for row in NEAR_DUPLICATE_SUFFIXES)
    for i, (svc, (action, phrase)) in enumerate(itertools.product(SERVICES, ACTIONS)):
        obj = OBJECTS[svc]
        name = f"{svc}_{obj.replace(' ', '_')}_{action}"
        out.append(entry(name, KINDS[i % len(KINDS)], f"The user wants to {phrase.format(obj=obj, svc=svc.title())}."))
    return out


def main(argv):
    out = pathlib.Path(argv[1])
    out.mkdir(parents=True, exist_ok=True)
    small = SMALL
    medium = SMALL + MEDIUM_EXTRA
    large = medium + large_extra()
    for label, entries in (("small", small), ("medium", medium), ("large", large)):
        names = [e["name"] for e in entries]
        if len(names) != len(set(names)):
            raise SystemExit(f"duplicate names in {label}")
        doc = {
            "_comment": "Agent-mode dev-set capability catalog, written by the coding agent. Generated by scripts/agent-mode/build_catalogs.py; do not edit by hand.",
            "catalog": label,
            "entries": entries,
        }
        (out / f"{label}.json").write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
        print(f"{label}: {len(entries)} entries")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
