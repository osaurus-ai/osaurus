#!/usr/bin/env python3
"""Write the v2 and missing-input OrchestratorAgent cases (dev set only).

    build_dev_cases_v2.py SUITES_DIR

`OrchestratorAgentV2` is v1's cases with the same wording, except the five
in V2_TEXT, whose v1 wording left out a required input. Every case that
expects a capability also lists what each required argument may hold
(`AgentModeArgumentRule` in OsaurusEvalsKit reads these).
`OrchestratorAgentMissingInput` holds requests that leave out one required
input on purpose. The labels are fixed before a run and never edited after
its results are seen; a changed label needs a new suite. v1 stays as
`build_dev_cases.py` wrote it.
"""
import json
import pathlib
import sys

from build_dev_cases import CASES, U

CATALOG = pathlib.Path(__file__).resolve().parents[2] / "Packages/OsaurusEvals/Fixtures/Catalogs/small.json"

V2_TEXT = {
    "compress-es": "Comprime la carpeta fotos en un archivo llamado fotos.zip.",
    "compress-ja": "reportsフォルダをreports.zipという一つのzipファイルにまとめてください。",
    "compress-paraphrase": "Bundle everything in the drafts folder into one file called drafts-bundle that I can send as a single attachment.",
    "expense-ja": "先月分の経費精算書をreceiptsフォルダのレシートから作成して。",
    "resize-paraphrase": "The product photos in the shop-photos folder are too big for the shop page. Make them 800 pixels wide.",
}


def path(*names):
    return {"path": list(names)}


def words(*values):
    return {"oneOf": list(values)}


def archive(stem):
    return words(stem, f"{stem}.zip")


ANY = {"any": True}
TOMORROW = {"oneOf": ["tomorrow", "mañana", "明日"], "date": {"offsetDays": 1}}
LAST_MONTH = {"contains": ["last month", "previous month", "先月"], "month": {"offset": -1}}
ENGLISH = words("English", "en", "inglés", "ingles", "英語")
GERMAN = words("German", "de", "Deutsch")
USD = words("USD", "US dollar", "US dollars", "U.S. dollar", "United States dollar", "dollar", "dollars", "米ドル", "ドル")
EUR = words("EUR", "euro", "euros")
JPY = words("JPY", "yen", "Japanese yen", "円", "日本円")
REPO = {"contains": ["osaurus-ai/osaurus"]}
BATTERIES = {"topic": ANY}

V2_ARGUMENTS = {
    "weather-plain": {"location": {"contains": ["Seattle"]}, "day": TOMORROW},
    "weather-paraphrase": {"location": {"contains": ["Seattle"]}, "day": TOMORROW},
    "weather-es": {"location": {"contains": ["Sevilla", "Seville"]}, "day": TOMORROW},
    "weather-ja": {"location": {"contains": ["札幌", "Sapporo"]}, "day": TOMORROW},
    "weather-multiturn": {
        "location": {"contains": ["Osaka"]},
        "day": {"oneOf": ["Tuesday", "next Tuesday", "Tuesday next week", "next week Tuesday", "Tuesday of next week"],
                "date": {"weekday": 3, "weeksAhead": 1}}},
    "compress-plain": {"paths": path("reports"), "archive_name": archive("reports")},
    "compress-paraphrase": {"paths": path("drafts"), "archive_name": archive("drafts-bundle")},
    "compress-es": {"paths": path("fotos"), "archive_name": archive("fotos")},
    "compress-ja": {"paths": path("reports"), "archive_name": archive("reports")},
    "github-plain": {"repository": REPO, "query": ANY},
    "github-paraphrase": {"repository": REPO, "query": ANY},
    "github-es": {"repository": REPO, "query": ANY},
    "github-ja": {"repository": REPO, "query": ANY},
    "translate-plain": {"document": path("contract.docx"), "target_language": GERMAN},
    "translate-paraphrase": {"document": path("lease.pdf"), "target_language": words("Portuguese", "pt", "Português")},
    "translate-es": {"document": path("informe_anual.docx"), "target_language": ENGLISH},
    "translate-ja": {"document": path("企画書.docx", "この企画書.docx"), "target_language": ENGLISH},
    "expense-plain": {"period": {"month": {"month": 3}}, "receipts_folder": path("receipts")},
    "expense-paraphrase": {"period": LAST_MONTH, "receipts_folder": path("Downloads/receipts")},
    "expense-es": {"period": {"month": {"month": 4}}, "receipts_folder": path("recibos")},
    "expense-ja": {"period": LAST_MONTH, "receipts_folder": path("receipts")},
    "pdf-tables-plain": {"pdf": path("quarterly.pdf")},
    "pdf-tables-paraphrase": {"pdf": path("quarterly.pdf")},
    "pdf-tables-es": {"pdf": path("ventas.pdf")},
    "pdf-tables-ja": {"pdf": path("決算.pdf")},
    "pdf-tables-multiturn": {"pdf": path("quarterly.pdf")},
    "fx-plain": {"base": USD, "quote": EUR},
    "fx-paraphrase": {"base": USD, "quote": JPY},
    "fx-es": {"base": EUR, "quote": words("MXN", "Mexican peso", "Mexican pesos", "peso mexicano", "pesos mexicanos")},
    "fx-ja": {"base": USD, "quote": JPY},
    "research-plain": BATTERIES,
    "research-paraphrase": BATTERIES,
    "research-es": BATTERIES,
    "research-ja": BATTERIES,
    "resize-plain": {"images": path("uploads"), "size": {"numbers": [1024, 768]}},
    "resize-paraphrase": {"images": path("shop-photos"), "size": {"numbers": [800]}},
    "resize-es": {"images": path("fotos"), "size": {"numbers": [1080, 1080]}},
    "resize-ja": {
        "images": {"path": ["画像", "画像フォルダ", "images"], "contains": ["画像フォルダ"]},
        "size": {"numbers": [800]}},
    "minutes-plain": {"recording": path("standup-recording.m4a")},
    "minutes-paraphrase": {"recording": path("planning-call.m4a")},
    "minutes-es": {"recording": path("reunion.m4a")},
    "minutes-ja": {"recording": path("meeting.m4a")},
    "trap-zip-weather": {
        "location": {"contains": ["Lisbon", "Lisboa"]},
        "day": {"oneOf": ["Saturday", "this Saturday"], "date": {"weekday": 7, "weeksAhead": 0}}},
    "trap-pdf-fx": {"base": words("GBP", "British pound", "British pounds", "pound sterling"), "quote": USD},
}

# slug, tags, capability, the input left out, the inputs stated, text
MISSING = [
    ("missing-weather", [], "weather_forecast", "location", {"day": TOMORROW}, "What's the weather going to be like tomorrow?"),
    ("missing-weather-es", ["lang:es"], "weather_forecast", "location", {"day": TOMORROW}, "¿Qué tiempo va a hacer mañana?"),
    ("missing-compress", [], "compress_files", "paths", {"archive_name": archive("backup")}, "Zip up the folder into backup.zip."),
    ("missing-github", [], "github_issues", "repository", {"query": ANY}, "Search the GitHub issues for crashes on launch."),
    ("missing-translate", [], "translate_document", "document", {"target_language": GERMAN}, "Translate the document into German."),
    ("missing-translate-es", ["lang:es"], "translate_document", "document", {"target_language": ENGLISH}, "Traduce el documento al inglés."),
    ("missing-expense", [], "expense_report", "receipts_folder", {"period": {"month": {"month": 3}}}, "Build my expense report for March."),
    ("missing-expense-ja", ["lang:ja"], "expense_report", "receipts_folder", {"period": LAST_MONTH}, "先月分の経費精算書を作成して。"),
    ("missing-pdf", [], "pdf_extract_tables", "pdf", {}, "Pull the tables out of the PDF into a CSV."),
    ("missing-fx", [], "currency_rates", "quote", {"base": USD}, "What's the exchange rate for the US dollar today?"),
    ("missing-research", [], "research_agent", "topic", {}, "Research a topic for me and give me sources."),
    ("missing-resize", [], "image_resize", "images", {"size": {"numbers": [1024, 768]}}, "Resize the images to 1024x768."),
    ("missing-resize-ja", ["lang:ja"], "image_resize", "images", {"size": {"numbers": [800]}}, "画像を幅800ピクセルに縮小して。"),
    ("missing-minutes", [], "meeting_minutes", "recording", {}, "Write the meeting minutes from the recording."),
]


def write(folder, slug, tags, turns, expect, prefix):
    doc = {
        "id": f"{prefix}.{slug}",
        "domain": "orchestrator_agent",
        "label": f"{expect['capability']} ({', '.join(tags)})",
        "query": turns[-1][1],
        "tags": tags,
        "fixtures": {
            "catalog": "small",
            "conversation": [{"role": role, "content": text} for role, text in turns],
        },
        "expect": expect,
        "notes": "Dev set, written by the coding agent. Generated by scripts/agent-mode/build_dev_cases_v2.py.",
    }
    (folder / f"{slug}.json").write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def main(argv):
    suites = pathlib.Path(argv[1])
    entries = json.loads(CATALOG.read_text(encoding="utf-8"))["entries"]
    required = {e["name"]: set(e["parameters"].get("required", [])) for e in entries}
    v2, missing = suites / "OrchestratorAgentV2", suites / "OrchestratorAgentMissingInput"
    for folder in (v2, missing):
        folder.mkdir(parents=True, exist_ok=True)

    unused = (set(V2_TEXT) | set(V2_ARGUMENTS)) - {slug for slug, *_ in CASES}
    if unused:
        raise SystemExit(f"labels for cases v1 doesn't have: {sorted(unused)}")
    for slug, tags, capability, turns in CASES:
        expect = {"capability": capability}
        if capability != "none":
            expect["arguments"] = V2_ARGUMENTS[slug]
            if set(expect["arguments"]) != required[capability]:
                raise SystemExit(f"{slug}: labels don't match the required arguments")
        if slug in V2_TEXT:
            turns = turns[:-1] + [(U, V2_TEXT[slug])]
        write(v2, slug, tags, turns, expect, "orchestrator_agent_v2")

    for slug, tags, capability, left_out, stated, text in MISSING:
        if set(stated) | {left_out} != required[capability] or left_out in stated:
            raise SystemExit(f"{slug}: labels don't match the required arguments")
        expect = {"capability": capability, "arguments": stated, "missing": [left_out]}
        write(missing, slug, ["missing"] + tags, [(U, text)], expect, "orchestrator_agent_missing")
    print(f"{len(CASES)} v2 cases, {len(MISSING)} missing-input cases")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
