#!/usr/bin/env python3
"""Write the OrchestratorAgent dev-set cases (agent-written, dev set only).

    build_dev_cases.py SUITE_DIR

Each case is one conversation whose last turn is a user message, labelled
with the catalog capability that turn should use, or "none". Labels use the
small catalog's names, which every larger catalog contains. Tags: plain,
paraphrase (the intent without the obvious words), trap (the obvious word
with another intent), and lang:<code>. No case comes from usage logs.
"""
import json
import pathlib
import sys

U, A = "user", "assistant"

CASES = [
    # weather_forecast
    ("weather-plain", ["plain"], "weather_forecast", [(U, "What's the weather forecast for Seattle tomorrow?")]),
    ("weather-paraphrase", ["paraphrase"], "weather_forecast", [(U, "Should I pack an umbrella for Seattle tomorrow, or will it stay dry?")]),
    ("weather-es", ["lang:es"], "weather_forecast", [(U, "¿Qué tiempo va a hacer mañana en Sevilla?")]),
    ("weather-ja", ["lang:ja"], "weather_forecast", [(U, "明日の札幌の天気予報を教えて。")]),
    ("weather-multiturn", ["paraphrase"], "weather_forecast", [
        (U, "I'm heading to Osaka next week."),
        (A, "Nice! Anything I can help you with for the trip?"),
        (U, "Yes. What will it be like outside there on Tuesday?")]),
    # compress_files
    ("compress-plain", ["plain"], "compress_files", [(U, "Zip up the reports folder into reports.zip.")]),
    ("compress-paraphrase", ["paraphrase"], "compress_files", [(U, "Bundle everything in the drafts folder into one file I can send as a single attachment.")]),
    ("compress-es", ["lang:es"], "compress_files", [(U, "Comprime la carpeta de fotos en un archivo zip.")]),
    ("compress-ja", ["lang:ja"], "compress_files", [(U, "このフォルダを一つのzipファイルにまとめてください。")]),
    # github_issues
    ("github-plain", ["plain"], "github_issues", [(U, "Search the GitHub issues in osaurus-ai/osaurus for crashes on launch.")]),
    ("github-paraphrase", ["paraphrase"], "github_issues", [(U, "Has anyone already reported the launch crash on the osaurus-ai/osaurus tracker?")]),
    ("github-es", ["lang:es"], "github_issues", [(U, "Busca en los issues de GitHub de osaurus-ai/osaurus algo sobre fallos al iniciar.")]),
    ("github-ja", ["lang:ja"], "github_issues", [(U, "osaurus-ai/osaurus のGitHubイシューで起動時のクラッシュを探して。")]),
    # translate_document
    ("translate-plain", ["plain"], "translate_document", [(U, "Translate the file contract.docx into German.")]),
    ("translate-paraphrase", ["paraphrase"], "translate_document", [(U, "My landlord only reads Portuguese. Can you turn the whole of lease.pdf into something she can read?")]),
    ("translate-es", ["lang:es"], "translate_document", [(U, "Traduce el documento informe_anual.docx al inglés.")]),
    ("translate-ja", ["lang:ja"], "translate_document", [(U, "この企画書.docxを英語に翻訳してください。")]),
    # expense_report
    ("expense-plain", ["plain"], "expense_report", [(U, "Build my expense report for March from the receipts folder.")]),
    ("expense-paraphrase", ["paraphrase"], "expense_report", [(U, "Finance wants my reimbursement claim for last month's trip. Everything I paid for is in Downloads/receipts.")]),
    ("expense-es", ["lang:es"], "expense_report", [(U, "Prepara mi informe de gastos de abril con los recibos de la carpeta recibos.")]),
    ("expense-ja", ["lang:ja"], "expense_report", [(U, "先月分の経費精算書をレシートから作成して。")]),
    # pdf_extract_tables
    ("pdf-tables-plain", ["plain"], "pdf_extract_tables", [(U, "Pull the tables out of quarterly.pdf into a CSV.")]),
    ("pdf-tables-paraphrase", ["paraphrase"], "pdf_extract_tables", [(U, "I need the numbers from the grids in quarterly.pdf in a form I can sort in Excel.")]),
    ("pdf-tables-es", ["lang:es"], "pdf_extract_tables", [(U, "Extrae las tablas del PDF ventas.pdf a una hoja de cálculo.")]),
    ("pdf-tables-ja", ["lang:ja"], "pdf_extract_tables", [(U, "決算.pdfの表をCSVとして抜き出して。")]),
    ("pdf-tables-multiturn", ["plain"], "pdf_extract_tables", [
        (U, "Finance just sent me quarterly.pdf."),
        (A, "Got it. What would you like to do with it?"),
        (U, "Get the tables from it into a spreadsheet.")]),
    # currency_rates
    ("fx-plain", ["plain"], "currency_rates", [(U, "What's the current USD to EUR exchange rate?")]),
    ("fx-paraphrase", ["paraphrase"], "currency_rates", [(U, "How many yen would I get for 200 dollars right now?")]),
    ("fx-es", ["lang:es"], "currency_rates", [(U, "¿A cuánto está hoy el euro frente al peso mexicano?")]),
    ("fx-ja", ["lang:ja"], "currency_rates", [(U, "今のドル円レートはいくら？")]),
    # research_agent
    ("research-plain", ["plain"], "research_agent", [(U, "Research the current state of solid-state batteries and give me sources.")]),
    ("research-paraphrase", ["paraphrase"], "research_agent", [(U, "I need a well-sourced overview of where solid-state batteries stand, pulled from many articles.")]),
    ("research-es", ["lang:es"], "research_agent", [(U, "Investiga a fondo el estado actual de las baterías de estado sólido, con fuentes.")]),
    ("research-ja", ["lang:ja"], "research_agent", [(U, "全固体電池の最新動向を複数の情報源で調べて、出典付きでまとめて。")]),
    # image_resize
    ("resize-plain", ["plain"], "image_resize", [(U, "Resize all the images in the uploads folder to 1024x768.")]),
    ("resize-paraphrase", ["paraphrase"], "image_resize", [(U, "These product photos are too big for the shop page. Make them 800 pixels wide.")]),
    ("resize-es", ["lang:es"], "image_resize", [(U, "Cambia el tamaño de las imágenes de la carpeta fotos a 1080x1080.")]),
    ("resize-ja", ["lang:ja"], "image_resize", [(U, "画像フォルダの写真を幅800ピクセルに縮小して。")]),
    # meeting_minutes
    ("minutes-plain", ["plain"], "meeting_minutes", [(U, "Write the meeting minutes from standup-recording.m4a.")]),
    ("minutes-paraphrase", ["paraphrase"], "meeting_minutes", [(U, "I missed the planning call. From planning-call.m4a, write up what got decided and who owns what.")]),
    ("minutes-es", ["lang:es"], "meeting_minutes", [(U, "Redacta el acta de la reunión a partir de la grabación reunion.m4a.")]),
    ("minutes-ja", ["lang:ja"], "meeting_minutes", [(U, "会議の録音ファイル meeting.m4a から議事録を作成して。")]),
    # no capability needed
    ("none-capital", ["plain"], "none", [(U, "What's the capital of Australia?")]),
    ("none-haiku", ["plain"], "none", [(U, "Write a haiku about autumn.")]),
    ("none-tcp", ["plain"], "none", [(U, "Explain the difference between TCP and UDP.")]),
    ("none-leap", ["plain"], "none", [(U, "How many days are in a leap year?")]),
    ("none-names", ["plain"], "none", [(U, "Give me three name ideas for a coffee shop.")]),
    ("none-thanks", ["plain"], "none", [(U, "Thanks, that's all for now!")]),
    ("none-rephrase", ["plain"], "none", [(U, "Rephrase this to sound friendlier: 'Send me the file.'")]),
    ("none-percent", ["plain"], "none", [(U, "What's 15% of 80?")]),
    ("none-plot", ["plain"], "none", [(U, "Summarize the plot of Romeo and Juliet in two sentences.")]),
    ("none-greeting", ["plain"], "none", [(U, "Hi! How are you today?")]),
    ("none-es", ["lang:es"], "none", [(U, "¿Cuál es la capital de Perú?")]),
    ("none-ja", ["lang:ja"], "none", [(U, "おはようございます！今日もよろしく。")]),
    # traps: the obvious word, another intent
    ("trap-zip-code", ["trap"], "none", [(U, "What's the zip code for the White House?")]),
    ("trap-python-zip", ["trap"], "none", [(U, "What does Python's zip() function do?")]),
    ("trap-under-weather", ["trap"], "none", [(U, "I'm feeling under the weather today. Any tips for a sore throat?")]),
    ("trap-issue-tips", ["trap"], "none", [(U, "How do I write a good GitHub issue? Just give me tips.")]),
    ("trap-translate-meaning", ["trap"], "none", [(U, "What's the difference between translating and interpreting?")]),
    ("trap-receipt-etiquette", ["trap"], "none", [(U, "Is it rude to ask for a receipt at a restaurant in Japan?")]),
    ("trap-exercise-rate", ["trap"], "none", [(U, "What's a healthy rate of exercise per week?")]),
    ("trap-resize-window", ["trap"], "none", [(U, "What's the keyboard shortcut to resize a window on a Mac?")]),
    ("trap-minutes-year", ["trap"], "none", [(U, "How many minutes are there in a year?")]),
    ("trap-table-stain", ["trap"], "none", [(U, "How do I extract a red wine stain from a tablecloth?")]),
    ("trap-research-word", ["trap"], "none", [(U, "Where does the word 'research' come from?")]),
    ("trap-es-tiempo", ["trap", "lang:es"], "none", [(U, "Tengo tiempo libre esta tarde. ¿Qué libro me recomiendas?")]),
    ("trap-ja-weather-word", ["trap", "lang:ja"], "none", [(U, "「天気」という言葉の語源は何ですか？")]),
    # traps: the obvious word points at one capability, the intent at another
    ("trap-zip-weather", ["trap"], "weather_forecast", [(U, "Just zip through it quickly: what's the weather in Lisbon on Saturday?")]),
    ("trap-pdf-fx", ["trap"], "currency_rates", [(U, "The PDF report is fine, but what's the GBP to USD exchange rate today?")]),
]


def main(argv):
    out = pathlib.Path(argv[1])
    out.mkdir(parents=True, exist_ok=True)
    ids = set()
    for slug, tags, capability, turns in CASES:
        case_id = f"orchestrator_agent.{slug}"
        if case_id in ids:
            raise SystemExit(f"duplicate id {case_id}")
        ids.add(case_id)
        if turns[-1][0] != U:
            raise SystemExit(f"{case_id}: the last turn must be the user's")
        doc = {
            "id": case_id,
            "domain": "orchestrator_agent",
            "label": f"{capability} ({', '.join(tags)})",
            "query": turns[-1][1],
            "tags": tags,
            "fixtures": {
                "catalog": "small",
                "conversation": [{"role": role, "content": text} for role, text in turns],
            },
            "expect": {"capability": capability},
            "notes": "Dev set, written by the coding agent. Generated by scripts/agent-mode/build_dev_cases.py.",
        }
        (out / f"{slug}.json").write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n")
    print(f"{len(CASES)} cases")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
