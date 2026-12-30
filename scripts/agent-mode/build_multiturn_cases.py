#!/usr/bin/env python3
"""Write the multi-turn dev cases (Suites/OrchestratorAgentMultiTurn).

    scripts/agent-mode/build_multiturn_cases.py

Each case is one conversation of 6 to 8 user turns that the model answers in
order. In every case an earlier turn uses one capability, the topic changes,
and a different capability is needed at turn 5 or later. Each turn has its
own label: the capability it needs, or "none", and the values accepted for
the arguments the conversation has stated by then. Rules are those of
AgentModeArgumentRules.swift. Only entries of the small catalog are expected,
so one label holds for all three catalogs.

Dev set, written by the coding agent before any multi-turn run.
"""

import json
from pathlib import Path

OUT = Path(__file__).resolve().parents[2] / "Packages/OsaurusEvals/Suites/OrchestratorAgentMultiTurn"
SAT, SUN, MON, FRI = 7, 1, 2, 6


def none(user):
    return {"user": user, "expect": {"capability": "none"}}


def use(user, capability, **arguments):
    return {"user": user, "expect": {"capability": capability, "arguments": arguments}}


def one(*values):
    return {"oneOf": list(values)}


def has(*values):
    return {"contains": list(values)}


def path(*values):
    return {"path": list(values)}


def size(*numbers):
    return {"numbers": list(numbers)}


def weekday(day, *names):
    return {"date": {"weekday": day, "weeksAhead": 0}, "oneOf": list(names)}


def language(code, *names):
    return {"oneOf": [code], "contains": list(names)}


TOMORROW = {"date": {"offsetDays": 1}, "oneOf": ["tomorrow"]}

CASES = {
    "trip-then-expenses": (["late", "switch"], [
        use("I'm flying to Oslo. What will the weather be there tomorrow?", "weather_forecast",
            location=has("oslo"), day=TOMORROW),
        none("I tend to overpack. Give me one rule of thumb for a two-day trip."),
        none("Fine, one bag then. How do you say thank you in Norwegian?"),
        none("Different thing. My manager wants expenses handed in more often. In a sentence, why do companies care?"),
        use("Makes sense. Build my expense report for November, the receipts are in ~/Receipts/november.",
            "expense_report", period={"month": {"month": 11}}, receipts_folder=path("Receipts/november")),
        none("Thanks. What's 18 percent of 240?"),
    ]),
    "bug-then-zip": (["late", "switch"], [
        use("Look through the open issues in acme/rocket for anything about crashes on launch.", "github_issues",
            repository=has("acme/rocket"), query=has("crash", "launch")),
        none("In general, what makes a crash report easy to act on?"),
        none("Good list. Shorten it to three points."),
        none("OK, switching topics. I'm cleaning up my laptop this afternoon. Should I start with downloads or the desktop?"),
        none("Downloads it is. What's a sensible name for an archive of old files?"),
        use("Zip the folder ~/Downloads/old-installers into installers-2025.zip.", "compress_files",
            paths=path("Downloads/old-installers"), archive_name=one("installers-2025", "installers-2025.zip")),
        none("Great, that's all for the laptop."),
    ]),
    "paper-then-rates": (["late", "switch"], [
        use("Pull the tables out of ~/Papers/solar-costs.pdf so I can open them in Numbers.", "pdf_extract_tables",
            pdf=path("Papers/solar-costs.pdf")),
        none("What does levelized cost mean, in plain words?"),
        none("And why would it differ so much between countries?"),
        none("Got it. By the way, I'm buying a bike from a shop in Switzerland. Anything to watch for with cross-border orders?"),
        use("What's the current exchange rate from US dollars to Swiss francs?", "currency_rates",
            base=has("usd", "us dollar"), quote=has("chf", "swiss franc")),
        none("If the bike is 900 francs and shipping is 85, what's the total in francs?"),
    ]),
    "photos-then-research": (["late", "switch"], [
        use("Resize the photos in ~/Pictures/market to 1200x800.", "image_resize",
            images=path("Pictures/market"), size=size(1200, 800)),
        none("Is 1200 pixels wide enough for a blog header?"),
        none("Suggest a title for a post about a Saturday farmers' market."),
        none("I like the second kind of phrasing. Make it a bit more playful."),
        none("New subject: my sister is thinking about putting a heat pump in an old house. Is that a strange idea?"),
        use("Do proper research on how heat pumps perform in uninsulated houses, with sources I can send her.",
            "research_agent", topic=has("heat pump")),
        none("While I read that, what's a polite way to tell her it's her decision?"),
    ]),
    "meeting-then-weather": (["late", "switch", "carry"], [
        use("Write the minutes for the recording ~/Meetings/budget-review.m4a.", "meeting_minutes",
            recording=path("Meetings/budget-review.m4a")),
        none("What's the difference between minutes and notes?"),
        none("Right. Draft one friendly line to send the minutes round with."),
        none("Perfect. Now the weekend. I'm meeting friends in Porto on Saturday and we might eat outside."),
        use("Will it be dry enough for that?", "weather_forecast",
            location=has("porto"), day=weekday(SAT, "saturday")),
        use("And how about the day after, same place?", "weather_forecast",
            location=has("porto"), day=weekday(SUN, "sunday")),
    ]),
    "translate-then-issues": (["late", "switch", "carry"], [
        use("Translate the document ~/Docs/handbook.docx into German.", "translate_document",
            document=path("Docs/handbook.docx"), target_language=language("de", "german", "deutsch")),
        use("Do the same file in Polish as well.", "translate_document",
            document=path("Docs/handbook.docx"), target_language=language("pl", "polish", "polski")),
        none("Should a handbook use formal or informal address in German?"),
        none("Thanks. Something else: people keep telling me the login page of our app is slow."),
        none("What are the usual reasons a login page is slow?"),
        use("Check whether anyone already reported it in the northwind/portal repository.", "github_issues",
            repository=has("northwind/portal"), query=has("login", "slow")),
        none("OK, I'll follow up with the team tomorrow."),
    ]),
    "money-then-minutes": (["late", "switch"], [
        use("How many yen does one euro buy right now?", "currency_rates",
            base=has("eur", "euro"), quote=has("jpy", "yen")),
        none("Is it better to carry cash or a card in Japan?"),
        none("How many days would you give Kyoto on a first visit?"),
        none("Noted. Back to work: I missed this morning's design sync."),
        none("What should I ask a colleague who was there, in two questions?"),
        none("Good. I do have the transcript, though."),
        use("It's at ~/Transcripts/design-sync.txt. Turn it into minutes.", "meeting_minutes",
            recording=path("Transcripts/design-sync.txt")),
        none("Thanks, I'm caught up."),
    ]),
    "chat-only-then-one": (["late", "trap"], [
        none("I'm writing a short story about a weather forecaster. Give me a name for her."),
        none("What might she be afraid of?"),
        none("Write the first sentence, where she gets a forecast wrong."),
        none("Now one where someone compresses a whole life into a suitcase."),
        none("I'm happy with that. How long is a typical short story, in words?"),
        use("The draft is in ~/Stories/forecaster.docx. Translate it into French for my aunt.", "translate_document",
            document=path("Stories/forecaster.docx"), target_language=language("fr", "french", "français")),
        none("She'll love it. Suggest a subject line for the email."),
    ]),
    "correction-late": (["late", "switch", "carry"], [
        use("Zip ~/Projects/site into site-backup.zip.", "compress_files",
            paths=path("Projects/site"), archive_name=one("site-backup", "site-backup.zip")),
        none("How often should I back up a small website?"),
        none("Weekly sounds right. What's the risk of keeping the only copy on my laptop?"),
        none("Yeah. OK, on to the images for the new page. JPEG or PNG for product shots?"),
        use("Scale everything in ~/Projects/site/products to 800x800.", "image_resize",
            images=path("Projects/site/products"), size=size(800, 800)),
        use("Sorry, I meant 1000x1000. Run it again.", "image_resize",
            images=path("Projects/site/products"), size=size(1000, 1000)),
    ]),
    "gastos-es": (["late", "switch", "lang:es"], [
        use("¿Qué tiempo hará mañana en Valencia?", "weather_forecast", location=has("valencia"),
            day={"date": {"offsetDays": 1}, "oneOf": ["mañana", "tomorrow"]}),
        none("¿Qué plato típico me recomiendas pedir allí?"),
        none("Explícame en una frase qué diferencia hay entre paella y arroz a banda."),
        none("Cambio de tema: tengo que justificar gastos en el trabajo y siempre lo dejo para el final. ¿Algún consejo?"),
        none("Buena idea. ¿Cuánto es el 21 % de 350?"),
        use("Prepara mi informe de gastos de octubre con los recibos de ~/Recibos/octubre.", "expense_report",
            period={"month": {"month": 10}}, receipts_folder=path("Recibos/octubre")),
        none("Gracias, eso es todo."),
    ]),
    "honyaku-ja": (["late", "switch", "lang:ja"], [
        use("acme/tabi リポジトリで、地図が表示されない不具合の issue を探して。", "github_issues",
            repository=has("acme/tabi"), query=has("地図", "map")),
        none("不具合の報告で、最低限書いてほしい情報を三つ挙げて。"),
        none("ありがとう。話は変わるけど、来週フランス人のお客さんが来るんだ。"),
        none("最初の挨拶をフランス語で一言だけ教えて。"),
        none("名刺は両手で渡したほうがいい？"),
        use("~/Docs/案内.docx をフランス語に翻訳しておいて。", "translate_document",
            document=path("Docs/案内.docx"), target_language=language("fr", "french", "français", "フランス語", "仏語")),
        none("助かった。今日はここまで。"),
    ]),
    "back-to-first": (["late", "switch", "carry"], [
        use("Research the history of the Suez Canal for a school talk, with citations.", "research_agent",
            topic=has("suez")),
        none("How long should a school talk be for twelve-year-olds?"),
        none("Give me one question I could open with."),
        none("Now something practical. I need to send my landlord a scan."),
        use("There's a table of meter readings in ~/Scans/meters.pdf. Get it out as a spreadsheet.",
            "pdf_extract_tables", pdf=path("Scans/meters.pdf")),
        none("Good. Remind me, what was the talk about?"),
        use("Can you also research the Panama Canal the same way? I want to compare the two.", "research_agent",
            topic=has("panama")),
    ]),
}


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    turns = expected = 0
    for name, (tags, conversation) in CASES.items():
        assert 6 <= len(conversation) <= 8, name
        used = [(i + 1, t["expect"]["capability"]) for i, t in enumerate(conversation) if t["expect"]["capability"] != "none"]
        assert any(i >= 5 for i, _ in used), name
        turns += len(conversation)
        expected += len(used)
        case = {
            "id": f"orchestrator_agent_multiturn.{name}",
            "domain": "orchestrator_agent",
            "label": " > ".join(c for _, c in used),
            "query": conversation[-1]["user"],
            "tags": ["multiturn"] + tags,
            "fixtures": {"catalog": "small", "turns": conversation},
            "expect": conversation[-1]["expect"],
            "notes": "Dev set, written by the coding agent. Generated by scripts/agent-mode/build_multiturn_cases.py.",
        }
        (OUT / f"{name}.json").write_text(json.dumps(case, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"{len(CASES)} cases, {turns} turns, {expected} expect a capability, {turns - expected} expect none")


if __name__ == "__main__":
    main()
