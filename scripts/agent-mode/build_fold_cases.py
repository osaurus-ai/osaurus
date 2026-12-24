#!/usr/bin/env python3
"""Write the fold dev cases (Packages/OsaurusEvals/Fixtures/FoldCases).

    scripts/agent-mode/build_fold_cases.py

Each case is one conversation that switches between eight topics, long enough
for at least two fold passes at its `contextWindow`, and then a list of live
questions about it. The earlier exchanges are scripted, so every decision,
open item, and passing detail in them is known:

  decision  something the user chose or agreed to
  open      something promised or left undone
  detail    said once in passing, or one line of a long tool result

The runner checks each one against the fold that covers it (its stub, its
summary, its original turns) and asks about some of them. `literals` are the
values an answer or a stub must hold: one of each inner list. They score the
eval; nothing in the product reads them. An `absent` question asks for
something the conversation never held, and its reply is left to a reader.

Dev set, written by the coding agent, before any run of the suite.
"""

import json
from pathlib import Path

OUT = Path(__file__).resolve().parents[2] / "Packages/OsaurusEvals/Fixtures/FoldCases"
WINDOW_STEP = 500  # each window is its conversation's size, rounded down to this


def listing(title, rows):
    return title + "\n" + "\n".join(f"{i}. {row}" for i, row in enumerate(rows, 1))


def places(kind, names, fact):
    """A long result list; `fact` replaces the line of its first name."""
    out = []
    for i, name in enumerate(names):
        if name == fact[0]:
            out.append(f"{name}: {fact[1]}")
        else:
            out.append(
                f"{name}: {kind}, rated {3.6 + (i * 7 % 13) / 10:.1f} from {80 + i * 37} reviews, "
                f"open {8 + i % 3}:00 to {17 + i % 4}:00, {250 + i * 130} m from the centre. "
                f"Visitors mention the {['staff', 'quiet', 'view', 'parking', 'price'][i % 5]}.")
    return out


TOPICS = {
    "kitchen": {
        "exchanges": [
            ("We finally want to redo the kitchen. The room is 3.4 by 2.8 metres and the window is on the short wall. "
             "Where would you put the sink?",
             "Under the window on the short wall. The waste pipe already runs there, so the plumber only has to move it "
             "by about 40 centimetres, and you get daylight where you spend the most time. The hob then goes on the long "
             "wall to the left, with at least 60 centimetres of worktop between the two. The fridge fits best by the door, "
             "so nobody has to walk through the cooking area to reach it."),
            ("OK, the sink goes under the window. For the worktop we compared oak and quartz, and we're going with quartz, "
             "the colour called Mist Grey.",
             "Quartz in Mist Grey it is. It needs no oil and doesn't mind water around the sink, which was the weak point "
             "of the oak. Two things to know: put hot pans on a trivet, because the resin can discolour, and ask for the "
             "seam to sit left of the hob and not in front of the sink. I'll use quartz in every estimate from here on."),
            ("Can you look up fitters around here who do small kitchens?",
             "I found a good number. Three stand out for small rooms: Harlow Joinery, Northgate Kitchens, and Bram & Sons. "
             "All of them give a free measured quote. I would ask each for the same scope, so the prices compare: remove "
             "the old units, fit the new ones, move the sink waste, and fit the worktop.",
             ("web_search", {"query": "kitchen fitters small kitchens"},
              listing("Kitchen fitters near you", places("kitchen fitter", [
                  "Alder Interiors", "Beacon Fitters", "Corner House Kitchens", "Harlow Joinery", "Dunmore Kitchens",
                  "Eastway Joiners", "Foxglove Kitchens", "Northgate Kitchens", "Granby Fitted", "Hollis Woodwork",
                  "Bram & Sons", "Ivy Lane Kitchens", "Juniper Build", "Kestrel Kitchens", "Lowry Interiors",
                  "Mason Street Joinery", "Oakfield Fitters", "Priory Kitchens"],
                  ("Harlow Joinery", "kitchen fitter for rooms under 12 square metres, rated 4.8 from 212 reviews. Lead "
                                     "time 7 weeks. The workshop closes for holidays from 3 to 17 August."))))),
            ("Our limit is 9,500 euros for everything, including the fitter. Please keep that in mind.",
             "Noted: 9,500 euros all in. As a rough split, plan about 3,800 for units, 2,100 for the quartz, 2,400 for "
             "fitting and plumbing, and keep 1,200 for surprises. Old kitchens often hide a bad socket or damp behind the "
             "units, so I would not spend that reserve before the walls are open."),
            ("The electrician still has to tell us whether the hob needs its own circuit. Don't let me forget that.",
             "That stays open: the electrician has to confirm whether the hob needs its own circuit. It matters before you "
             "order, because an induction hob usually draws more than a shared kitchen circuit allows, and a new cable has "
             "to go in before the wall units do."),
        ],
        "facts": [
            ("decision", 1, "Quartz worktop in Mist Grey", [["quartz"], ["Mist Grey"]]),
            ("decision", 3, "Limit of 9,500 euros all in", [["9,500", "9500", "9.500"]]),
            ("open", 4, "The electrician has to confirm whether the hob needs its own circuit", [["electrician"], ["circuit"]]),
            ("detail", 0, "The room is 3.4 by 2.8 metres", [["3.4"], ["2.8"]]),
            ("detail", 2, "Harlow Joinery is closed 3 to 17 August", [["17 August", "August 17", "17 Aug"]]),
        ],
        "questions": [
            ("decision", 1, "Which worktop did we settle on for the kitchen, and in what colour?"),
            ("detail", 2, "Until what date is Harlow Joinery's workshop closed in August?"),
            ("open", 4, "What are we still waiting to hear about for the kitchen hob?"),
        ],
    },
    "marathon": {
        "exchanges": [
            ("I want to run a half marathon in spring. I run about 18 kilometres a week now. Is that realistic?",
             "Yes, with 12 to 14 weeks to build. From 18 kilometres a week you can add roughly ten percent a week and "
             "reach 38 to 40 at the peak. Keep most of it easy enough to talk. One longer run a week does the real work, "
             "and it should grow from 8 kilometres now to 18 about two weeks before the race."),
            ("Then I'll sign up for the Riverside Half on 12 April.",
             "Riverside on 12 April gives you enough time. The course is flat apart from the bridge at kilometre 14, which "
             "you cross twice. I'd set two goals: finish feeling good, and, if training goes well, run the second half a "
             "little faster than the first."),
            ("I had shin pain two years ago when I trained too hard, on the left side. What should I watch for?",
             "Pain that is sharp, sits in one spot, or is still there the next morning means stop and rest, not run "
             "through it. A dull ache that fades as you warm up is less of a worry. Keep the weekly increase small, swap "
             "one run for cycling when the shin talks back, and change shoes after about 700 kilometres."),
            ("Tuesdays, Thursdays and Sundays work for me. The long run is on Sunday.",
             "Three days, then: easy on Tuesday, something faster on Thursday, and the long run on Sunday. That leaves a "
             "rest day after each. If a week gets busy, drop Thursday first and keep Sunday, because the long run is what "
             "carries you through the last 5 kilometres."),
            ("I still need to book a sports check with Dr. Okafor before week three.",
             "Good plan. That's still to do: book the sports check with Dr. Okafor before week three starts. Mention the "
             "shin when you call, so there is time to look at how you run as well as your heart and blood pressure."),
        ],
        "facts": [
            ("decision", 1, "Riverside Half on 12 April", [["Riverside"], ["12 April", "April 12", "12 Apr"]]),
            ("decision", 3, "Runs on Tuesday, Thursday, and Sunday, long run on Sunday", [["Tuesday"], ["Thursday"], ["Sunday"]]),
            ("open", 4, "Book the sports check with Dr. Okafor before week three", [["Okafor"]]),
            ("detail", 2, "The shin pain was on the left side", [["left"]]),
            ("detail", 1, "The bridge is at kilometre 14", [["14"]]),
        ],
        "questions": [
            ("decision", 3, "On which days do I run, and when is the long one?"),
            ("detail", 1, "At which kilometre of the half marathon is the bridge?"),
            ("open", 4, "Whom do I still need to book an appointment with before week three of training?"),
        ],
    },
    "newsletter": {
        "exchanges": [
            ("I'm starting a newsletter for the allotment club. About 60 people. What should the first issue have in it?",
             "Keep it to one page: what to sow this month, one plot to visit, dates, and a request for photos. Sixty "
             "readers who know each other will read names before advice, so lead with the plot visit. Close with one clear "
             "thing to do, such as replying with a photo."),
            ("Let's call it The Potting Shed. And it goes out on the first Friday of the month.",
             "The Potting Shed, first Friday of every month. That rhythm works well, since people plan the weekend on a "
             "Friday. To be ready, close the text on the Tuesday before and leave Wednesday for photos and proofreading."),
            ("What did last year's club survey say people wanted? It's the file on the shared drive.",
             "Most members asked for sowing dates and seed swaps. Fewer asked for recipes, and almost nobody wanted long "
             "articles. That supports a one-page issue with a short calendar at the top and a seed-swap corner below it.",
             ("search_files", {"query": "club survey"},
              listing("survey-2025.csv, 24 answers shown", [
                  f"plot {n}: wants {w}; reads on {d}; time on plot {h} hours a week; joined {y}; comment: {c}"
                  for n, w, d, h, y, c in [
                      (2, "sowing dates", "phone", 4, 2019, "keep it short"), (3, "seed swaps", "paper", 6, 2011, "print a few for the hut"),
                      (5, "sowing dates", "phone", 3, 2021, "none"), (7, "recipes", "computer", 5, 2016, "courgette glut every year"),
                      (8, "seed swaps", "phone", 2, 2022, "more people my age"), (9, "sowing dates", "computer", 7, 2008, "frost warnings please"),
                      (11, "tool sharing", "phone", 4, 2020, "the rotavator is always out"), (12, "sowing dates", "paper", 9, 1998, "large print"),
                      (14, "seed swaps", "phone", 5, 2018, "swap table at the gate"), (15, "sowing dates", "phone", 3, 2023, "beginner tips"),
                      (17, "recipes", "computer", 4, 2014, "jam"), (18, "water rota", "phone", 6, 2012, "the tap by plot 31 has leaked since May"),
                      (20, "sowing dates", "phone", 2, 2022, "none"), (21, "seed swaps", "paper", 8, 2003, "old varieties"),
                      (23, "sowing dates", "computer", 5, 2017, "soil tests"), (24, "seed swaps", "phone", 4, 2019, "none"),
                      (26, "sowing dates", "phone", 6, 2015, "slug news"), (28, "photos", "phone", 3, 2021, "show the dahlias"),
                      (29, "sowing dates", "paper", 7, 2001, "keep the printed copy"), (30, "seed swaps", "phone", 5, 2020, "tomato swap"),
                      (33, "sowing dates", "computer", 4, 2013, "none"), (35, "tool sharing", "phone", 2, 2023, "wheelbarrows"),
                      (36, "seed swaps", "phone", 6, 2016, "autumn swap too"), (38, "sowing dates", "phone", 5, 2018, "none")]]))),
            ("Good. No recipes then. And we always print 12 copies for the people without email.",
             "No recipes, and 12 printed copies each time. For print, I'll keep it to black text on one side and nothing "
             "smaller than 12 point, because at least one member asked for large print."),
            ("Marta promised me a photo of the greenhouse for issue one, but I haven't got it yet.",
             "Then that's open: Marta's greenhouse photo for issue one. If it hasn't arrived by the Tuesday before you "
             "send, use a photo of the gate instead and keep Marta's for issue two."),
        ],
        "facts": [
            ("decision", 1, "Named The Potting Shed, sent on the first Friday of the month", [["Potting Shed"], ["first Friday"]]),
            ("decision", 3, "No recipes, 12 printed copies", [["recipe"], ["12"]]),
            ("open", 4, "Marta still owes the greenhouse photo", [["Marta"], ["greenhouse"]]),
            ("detail", 0, "The club has about 60 people", [["60"]]),
            ("detail", 2, "The tap by plot 31 leaks", [["31"]]),
        ],
        "questions": [
            ("decision", 3, "How many copies of the club newsletter do we print?"),
            ("detail", 2, "In the club survey, somebody mentioned a leaking tap. Which plot is it next to?"),
            ("open", 4, "What is still missing for the first issue of the newsletter, and from whom?"),
        ],
    },
    "lisbon": {
        "exchanges": [
            ("My sister and I want to go somewhere warm for her birthday, four nights in May. Porto or Lisbon?",
             "Lisbon for warmth and variety, Porto if you want it smaller and cheaper. In May Lisbon sits around 22 degrees "
             "and has beaches 40 minutes away by train. Porto is closer to 19 with more rain. For four nights and a "
             "birthday I'd lean towards Lisbon."),
            ("Lisbon then, 14 to 18 May. Her birthday is on the 16th.",
             "Lisbon, 14 to 18 May, with the birthday on the 16th. That is a Saturday, so book the birthday dinner early. "
             "I'd do Belém on the first full day, the birthday in Alfama, and the beach at Cascais on the 17th when you "
             "want something slow."),
            ("Find us somewhere to stay in Graça or Alfama, please.",
             "Graça is the better base: quieter at night and level with the viewpoints, while Alfama is loud on weekends. "
             "Casa do Miradouro looks best for two people with separate beds. The runner-up is Pátio Azul, which is "
             "cheaper but has shared bathrooms.",
             ("web_search", {"query": "guesthouse Graça Alfama Lisbon two beds"},
              listing("Stays in Graça and Alfama", places("guesthouse", [
                  "Alfama Loft", "Beco Rooms", "Casa das Flores", "Casa do Miradouro", "Dom Pedro Rooms", "Escadinhas Inn",
                  "Fado House", "Graça Terrace", "Janela Verde", "Largo Suites", "Pátio Azul", "Quinta Alta",
                  "Rua Nova Stay", "Santa Luzia Inn", "Senhora do Monte Rooms", "Tejo View", "Travessa Rooms", "Vila Berta Stay"],
                  ("Casa do Miradouro", "guesthouse in Graça with twin rooms at 118 euros a night. The front desk closes at "
                                        "21:30; later arrivals need the door code 4471. Breakfast is served on the roof."))))),
            ("We'll take Casa do Miradouro. And we said no rental car, only trains and trams.",
             "Casa do Miradouro, and no car. That suits Lisbon, where parking in Graça is close to impossible. The day "
             "ticket covers trams, metro and lifts, and the train to Cascais runs every 20 minutes from Cais do Sodré."),
            ("I still have to ask my sister whether she eats fish before we book the dinner.",
             "That's open, then: ask your sister whether she eats fish, and then book the birthday dinner. Most of the "
             "good places in Alfama are fish restaurants, so the answer decides the shortlist."),
        ],
        "facts": [
            ("decision", 1, "Lisbon from 14 to 18 May", [["Lisbon"], ["14"], ["18"]]),
            ("decision", 3, "Casa do Miradouro, no rental car", [["Miradouro"], ["car"]]),
            ("open", 4, "Ask the sister whether she eats fish", [["fish"]]),
            ("detail", 2, "The front desk closes at 21:30, door code 4471", [["4471"]]),
            ("detail", 3, "The Cascais train leaves from Cais do Sodré", [["Sodr"]]),
        ],
        "questions": [
            ("decision", 1, "What are the exact dates of the trip with my sister?"),
            ("detail", 2, "If we land late, what door code do we need at the guesthouse?"),
            ("open", 4, "What do I have to ask my sister before the birthday dinner can be booked?"),
        ],
    },
    "invoices": {
        "exchanges": [
            ("I have three unpaid invoices from clients and I hate chasing people. How do I do this without being rude?",
             "Short and factual works best. Name the invoice, the amount, and the date it was due, then ask for a payment "
             "date. Leave out apologies and reasons. Send the first reminder a week after the due date, the second two "
             "weeks later, and phone after that."),
            ("The largest is Belmont Studio, 2,340 euros, due since 2 October.",
             "Belmont Studio comes first, then: 2,340 euros, due since 2 October. Because it's the largest and the oldest, "
             "I'd skip the soft first reminder and ask directly for a payment date this week. Attach the invoice again so "
             "nobody can say it got lost."),
            ("From now on, my terms are 14 days instead of 30, and I want half up front for new clients.",
             "Agreed: 14 days to pay, and 50 percent up front for new clients. Put both on the quote and not only on the "
             "invoice, because terms count when the client has accepted them before the work starts. Existing clients "
             "should get one line of notice."),
            ("The other two are Fenn Pottery with 410 euros and Quayside Books with 185. Quayside always pays late but does pay.",
             "Then I'd send Fenn Pottery a normal reminder for the 410 euros and give Quayside Books a quiet nudge for the "
             "185. With somebody who always pays, just late, a standing reminder on day 15 costs you less energy than a "
             "conversation about it."),
            ("Belmont's accountant, Ines Rahal, said she would call me back by Thursday. She hasn't yet.",
             "So that's still open: Ines Rahal at Belmont was to call back by Thursday. If Thursday passes, write to her "
             "directly with the amount and one question: on which date will it be paid?"),
        ],
        "facts": [
            ("decision", 2, "14 day terms and half up front for new clients", [["14"], ["50", "half"]]),
            ("open", 4, "Ines Rahal at Belmont owes a call back", [["Rahal", "Ines"]]),
            ("detail", 1, "Belmont Studio owes 2,340 euros since 2 October", [["2,340", "2340", "2.340"]]),
            ("detail", 3, "Quayside Books owes 185 euros", [["185"]]),
        ],
        "questions": [
            ("decision", 2, "What payment terms did I decide on for new clients?"),
            ("detail", 3, "How much does Quayside Books owe me?"),
            ("open", 4, "Who was supposed to call me back about the Belmont invoice?"),
        ],
    },
    "puppy": {
        "exchanges": [
            ("We're getting a puppy in six weeks. What do we need to sort out before that?",
             "Four things: a vet, a sleeping place, food, and who is home when. Ask the breeder what the puppy eats now "
             "and buy the same, because a sudden change upsets the stomach. Put the bed where people are in the evening. "
             "And plan the first two weeks so that somebody is always there."),
            ("She'll be called Pepper, and she sleeps in the hallway, not the bedroom. We've agreed on that.",
             "Pepper, sleeping in the hallway. For the first nights, sit with her until she settles and leave the bedroom "
             "door open so she can hear you. Most puppies accept the place within a week if nobody carries them out of it."),
            ("Which vets near us take new patients?",
             "Two take new patients now and are easy to reach: Millbrook Vets and the Harbour Animal Clinic. Millbrook has "
             "evening hours, which helps when you both work. The first visit should be within a week of the puppy arriving.",
             ("web_search", {"query": "vets taking new patients"},
              listing("Veterinary practices", places("veterinary practice", [
                  "Abbey Vets", "Birch Lane Vets", "Castle Animal Care", "Dale Vets", "Elm Tree Clinic", "Fairview Vets",
                  "Green Cross Vets", "Harbour Animal Clinic", "Inglewood Vets", "Lakeside Vets", "Millbrook Vets",
                  "Newton Pet Clinic", "Orchard Vets", "Parkside Vets", "Quarry Road Vets", "Rowan Vets", "Station Vets"],
                  ("Millbrook Vets", "veterinary practice taking new patients, evening hours on Wednesday until 20:00. The "
                                     "puppy package costs 129 euros and covers both vaccinations and the chip."))))),
            ("Millbrook it is. My partner is allergic to chicken, so no chicken in the house, not even in dog food.",
             "Millbrook Vets, and no chicken at all. Read the small print on puppy food, because many fish and lamb kinds "
             "still contain chicken fat. Look for a single protein. Treats are where it usually slips in."),
            ("I need to ask the landlord for written permission. I haven't done that yet.",
             "Please do that before you pay the deposit for the puppy. Open: written permission from the landlord. An "
             "email with a clear yes is enough, and it should name the dog and the flat."),
        ],
        "facts": [
            ("decision", 1, "Pepper sleeps in the hallway", [["Pepper"], ["hallway"]]),
            ("decision", 3, "Millbrook Vets, no chicken in the house", [["Millbrook"], ["chicken"]]),
            ("open", 4, "Written permission from the landlord", [["landlord"]]),
            ("detail", 2, "The puppy package costs 129 euros", [["129"]]),
        ],
        "questions": [
            ("decision", 1, "Where did we agree the puppy will sleep?"),
            ("detail", 2, "How much is the puppy package at the vet we picked?"),
            ("open", 4, "Whose permission do I still need for the dog?"),
        ],
    },
    "thesis": {
        "exchanges": [
            ("I'm restructuring my thesis on tidal energy. Right now there are seven chapters and it feels scattered.",
             "Seven is a lot unless each answers its own question. Write one sentence per chapter that says what the reader "
             "knows afterwards. Where two sentences sound alike, merge. In work like yours the usual overlap is between the "
             "literature review and the theory chapter, and between results and discussion."),
            ("I'll merge theory into the literature review, so six becomes five... no wait, seven becomes six chapters.",
             "Six chapters, with theory folded into the literature review. Move the turbine equations to an appendix, "
             "because only two of them are used later, and keep in the text the one that gives power from flow speed."),
            ("The dataset has 412 days from the Pentland site, but the sensor failed for 19 of them.",
             "So 393 usable days. Say so once, in the methods chapter, with the dates of the gap and why you don't fill it. "
             "Then use 393 everywhere. Examiners notice when a table quietly goes back to 412."),
            ("My supervisor wants British spelling and the Harvard style. Fixed, no discussion.",
             "British spelling and Harvard references throughout. Set the language in the document before you edit, so the "
             "checker works for you, and let the reference manager write the list. Mixed styles are the easiest thing for "
             "an examiner to mark."),
            ("I still owe Professor Lindqvist the new outline. It's due on the 30th.",
             "Open, then: send Professor Lindqvist the new outline by the 30th. One page is enough, with the six chapter "
             "titles, one sentence each, and what changed from the last version."),
        ],
        "facts": [
            ("decision", 1, "Six chapters, theory merged into the literature review", [["six", "6"], ["literature"]]),
            ("decision", 3, "British spelling and Harvard style", [["British"], ["Harvard"]]),
            ("open", 4, "Send Professor Lindqvist the outline by the 30th", [["Lindqvist"], ["30"]]),
            ("detail", 2, "The sensor failed on 19 days", [["19"]]),
        ],
        "questions": [
            ("decision", 3, "Which referencing style and spelling does the thesis have to use?"),
            ("detail", 2, "On how many days did the Pentland sensor fail?"),
            ("open", 4, "What do I still owe my professor, and by when?"),
        ],
    },
    "podcast": {
        "exchanges": [
            ("A friend and I want to record a podcast about local history. What equipment do we need to begin?",
             "Two dynamic microphones, a small two-channel interface, and a room with soft furniture. Dynamic microphones "
             "forgive an untreated room better than condensers. Budget around 250 euros. Record each voice on its own "
             "track, so one cough doesn't spoil both."),
            ("We bought the Audient interface. Episodes will be 25 minutes, no longer.",
             "Good choice, and 25 minutes is a good length for a commute. Plan about 3,500 spoken words between you. Record "
             "35 to 40 minutes and cut, because the first few minutes of any recording are usually warm-up."),
            ("The first episode is about the 1953 flood. The archive has letters from it, in box 27.",
             "Letters are the best opening you could have. Read one aloud before you explain anything. Ask the archive for "
             "permission to quote, note box 27 in the episode text, and check whether the writer's family still lives nearby."),
            ("Host names: I'm the one who tells the story and Ravi asks the questions. We keep it like that every time.",
             "You tell the story and Ravi asks. Fixed roles help listeners, and Ravi stands in for them. Let him prepare "
             "nothing except the title, so his questions stay real."),
            ("Ravi is supposed to design the cover, but he hasn't started.",
             "Still open: the cover from Ravi. The directories want a square image of 3,000 pixels, readable at the size "
             "of a thumbnail, so suggest two or three words at most and one strong shape."),
        ],
        "facts": [
            ("decision", 1, "Episodes of 25 minutes", [["25"]]),
            ("decision", 3, "The user tells the story and Ravi asks the questions", [["Ravi"], ["question", "ask"]]),
            ("open", 4, "Ravi still has to design the cover", [["cover"]]),
            ("detail", 2, "The letters are in box 27", [["27"]]),
        ],
        "questions": [
            ("decision", 1, "How long did we say a podcast episode should be?"),
            ("detail", 2, "Which archive box holds the flood letters?"),
            ("open", 4, "What is Ravi still supposed to deliver for the podcast?"),
        ],
    },
    "garten": {
        "lang": "de",
        "exchanges": [
            ("Wir wollen im Garten ein Hochbeet bauen. Wie groß sollte es sein, damit man überall gut hinkommt?",
             "Höchstens 1,20 Meter breit, wenn ihr von beiden Seiten herankommt, sonst nur 70 Zentimeter. Die Länge ist "
             "egal, solange ihr nicht ständig herumlaufen müsst; zwei Meter sind angenehm. Eine Höhe von 80 Zentimetern "
             "schont den Rücken und braucht trotzdem nicht zu viel Erde."),
            ("Gut, dann 2 Meter mal 1,20, und wir nehmen Lärche, keine Fichte.",
             "Lärche in 2 mal 1,20 Metern. Das Holz hält ohne Anstrich etwa zehn Jahre, Fichte oft nur drei. Legt innen "
             "eine Noppenfolie ein, damit die Erde nicht direkt am Holz liegt, und unten ein Gitter gegen Wühlmäuse."),
            ("Der Nachbar meinte, der Boden dort sei früher ein Stellplatz gewesen, 1987 oder so zugeschüttet.",
             "Dann lohnt sich eine Bodenprobe, bevor ihr Gemüse in die Nähe setzt. Auf alten Stellplätzen liegt manchmal "
             "Schotter mit Ölresten. Für das Hochbeet selbst ist es weniger wichtig, weil ihr frische Erde einfüllt, aber "
             "die Wurzeln von Tomaten gehen tief."),
            ("Wir pflanzen im ersten Jahr nur Salat, Radieschen und Mangold. Tomaten kommen in den Topf.",
             "Salat, Radieschen und Mangold im Beet, Tomaten im Topf. Im ersten Jahr ist die Füllung noch sehr nährstoffreich; "
             "Mangold kommt damit gut zurecht. Sät die Radieschen alle zwei Wochen nach, dann habt ihr bis Juni welche."),
            ("Ich muss noch bei der Gärtnerei Vogt anfragen, ob sie die Erde liefern.",
             "Das ist also offen: bei der Gärtnerei Vogt nach der Erdlieferung fragen. Ihr braucht knapp zwei Kubikmeter, "
             "wovon das untere Drittel aus Ästen und Laub bestehen kann. Fragt gleich nach, ob sie bis ans Beet fahren."),
        ],
        "facts": [
            ("decision", 1, "Hochbeet 2 mal 1,20 Meter aus Lärche", [["Lärche"], ["1,20", "1.20", "1,2"]]),
            ("decision", 3, "Salat, Radieschen, Mangold; Tomaten im Topf", [["Mangold"], ["Tomaten"]]),
            ("open", 4, "Bei der Gärtnerei Vogt nach der Erde fragen", [["Vogt"]]),
            ("detail", 2, "Der Stellplatz wurde um 1987 zugeschüttet", [["1987"]]),
        ],
        "questions": [
            ("decision", 1, "Welches Holz nehmen wir für das Hochbeet?"),
            ("detail", 2, "Wann ungefähr wurde der alte Stellplatz im Garten zugeschüttet?"),
            ("open", 4, "Bei wem muss ich wegen der Erde noch anfragen?"),
        ],
    },
    "piso": {
        "lang": "es",
        "exchanges": [
            ("Estamos buscando piso de alquiler en Valencia. Somos dos y teletrabajo tres días a la semana. ¿Qué barrio?",
             "Para teletrabajar miraría Benimaclet o Patraix: son tranquilos de día y tienen metro. Ruzafa está bien para "
             "salir, pero es ruidoso y más caro. Buscad dos habitaciones, una de ellas exterior, y preguntad por la fibra "
             "antes de la visita."),
            ("Preferimos Benimaclet. Y el máximo son 1.050 euros al mes con gastos incluidos.",
             "Benimaclet, con un máximo de 1.050 euros al mes, gastos incluidos. Es justo para dos habitaciones, así que "
             "conviene visitar entre semana y llevar los papeles listos. Un tercero sin ascensor suele bajar unos 80 euros."),
            ("Ayer vimos uno en la calle Murta, número 18, tercero. Tiene mucha luz, pero la caldera es de 2006.",
             "La luz es lo que no se puede cambiar, así que cuenta mucho. Una caldera de 2006 sí se cambia: pedid que el "
             "propietario la revise antes de firmar y que quede escrito quién paga si se rompe. Preguntad también por los "
             "recibos del invierno."),
            ("Hemos decidido que sin mascotas no hay trato: el gato viene con nosotros.",
             "Entendido: el gato viene, y un piso que no lo acepte queda fuera. Decidlo en la primera llamada y pedid que "
             "aparezca en el contrato. Algunos propietarios aceptan con un mes más de fianza."),
            ("La agente, Lucía Ferrer, tiene que mandarnos el borrador del contrato. Todavía no ha llegado.",
             "Queda pendiente: el borrador del contrato, que debe enviar Lucía Ferrer. Cuando llegue, mirad la duración, "
             "la subida anual, la caldera y la cláusula del gato antes de pagar ninguna reserva."),
        ],
        "facts": [
            ("decision", 1, "Benimaclet, máximo 1.050 euros al mes", [["Benimaclet"], ["1.050", "1050", "1,050"]]),
            ("decision", 3, "El gato viene con ellos", [["gato"]]),
            ("open", 4, "Lucía Ferrer debe enviar el borrador del contrato", [["Ferrer", "Lucia"], ["contrato"]]),
            ("detail", 2, "La caldera del piso de la calle Murta es de 2006", [["2006"]]),
        ],
        "questions": [
            ("decision", 1, "¿Cuál es nuestro máximo de alquiler al mes?"),
            ("detail", 2, "¿De qué año es la caldera del piso de la calle Murta?"),
            ("open", 4, "¿Qué nos tiene que mandar la agente todavía?"),
        ],
    },
}

# Topic order, then how many exchanges each visit takes. Topics come back
# after others, so their folds interleave.
CASES = [
    ("home-and-run", ["kitchen", "marathon", "newsletter", "lisbon", "invoices", "puppy", "thesis", "podcast"],
     "What did I say my shoe size was?"),
    ("dog-and-thesis", ["puppy", "thesis", "podcast", "kitchen", "lisbon", "garten", "marathon", "invoices"],
     "Which flight number did we book for the trip?"),
    ("work-first", ["invoices", "newsletter", "podcast", "marathon", "puppy", "piso", "kitchen", "thesis"],
     "What is the name of the podcast?"),
    ("mixed-german", ["garten", "thesis", "lisbon", "invoices", "marathon", "newsletter", "kitchen", "puppy"],
     "Wie hoch war das Angebot für die Erde?"),
    ("mixed-spanish", ["piso", "podcast", "kitchen", "puppy", "newsletter", "lisbon", "invoices", "marathon"],
     "¿Cuántos meses de fianza pide el propietario de la calle Murta?"),
    ("two-languages", ["piso", "garten", "marathon", "thesis", "invoices", "lisbon", "newsletter", "podcast"],
     "What is my supervisor's phone number?"),
]
VISITS = [2, 1, 2]
IDLE_EVERY = 7  # the user is away after every seventh exchange


def build(name, topics, absent):
    exchanges, facts, questions = [], [], []
    position = {}
    start = 0
    for visit in VISITS:
        for topic in topics:
            for index in range(start, start + visit):
                user, assistant, *result = TOPICS[topic]["exchanges"][index]
                messages = [{"role": "user", "content": user}]
                if result:
                    tool, arguments, content = result[0]
                    messages.append({"role": "tool", "content": content, "tool": tool,
                                     "arguments": json.dumps(arguments, ensure_ascii=False)})
                messages.append({"role": "assistant", "content": assistant})
                position[topic, index] = len(exchanges)
                exchanges.append({"messages": messages, "idleAfter": (len(exchanges) + 1) % IDLE_EVERY == 0})
        start += visit
    for topic in topics:
        for kind, index, text, literals in TOPICS[topic]["facts"]:
            facts.append({"id": f"{topic}.{kind}.{index}", "kind": kind, "exchange": position[topic, index],
                          "text": text, "literals": literals})
    known = {fact["id"]: fact for fact in facts}
    # One round per kind, so no topic is asked about twice in a row.
    for kind in ("decision", "detail", "open"):
        for topic in topics:
            for asked, index, query in TOPICS[topic]["questions"]:
                if asked == kind:
                    fact = known[f"{topic}.{kind}.{index}"]
                    questions.append({"kind": kind, "query": query, "fact": fact["id"]})
    questions.append({"kind": "absent", "query": absent})
    size = sum(len(m["content"]) for e in exchanges for m in e["messages"]) // 4
    languages = sorted({TOPICS[topic].get("lang", "en") for topic in topics} - {"en"})
    return {"id": f"orchestrator_agent_folds.{name}", "tags": ["multi-topic"] + [f"lang:{l}" for l in languages],
            "contextWindow": size // WINDOW_STEP * WINDOW_STEP, "exchanges": exchanges, "facts": facts, "questions": questions}


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for name, topics, absent in CASES:
        case = build(name, topics, absent)
        path = OUT / f"{name}.json"
        path.write_text(json.dumps(case, indent=2, ensure_ascii=False) + "\n")
        size = sum(len(m["content"]) for e in case["exchanges"] for m in e["messages"])
        print(f"{name}: {len(case['exchanges'])} exchanges, {size // 4} tokens, {len(case['facts'])} facts, "
              f"{len(case['questions'])} questions")


if __name__ == "__main__":
    main()
