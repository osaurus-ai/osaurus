"""Fold recall set 3, for the second Stage 4 follow-up. Written after sets 1 and
2 had run, and before any run of its own. See build_fold_recall_cases.py."""

from fold_recall_text import mail, routine, say, table, weave

TRIP = [
    say("trip", "I teach year 8 and I'm taking 26 kids on a four-day trip in May. Coast or mountains?",
        "Coast, if this is your first one. Distances are short, bad weather is easier to fill, and nobody has to be fit. In the mountains "
        "one twisted ankle changes the plan for everybody. Pick a hostel within walking distance of the beach and of a station, so you don't "
        "depend on a coach for four days. Ask two colleagues who have done it which hostel they'd go back to, and why."),
    say("trip", "Coast then. We go to Wremmen, from 18 to 21 May.",
        "Wremmen, from 18 to 21 May. That's before the high season, so you'll have the beach nearly to yourselves, and the sea will be too "
        "cold for swimming, which makes your life easier. Tell the parents the dates this week. The next thing to fix is the hostel, because "
        "26 children and three adults fill most of a small one.",
        ("decision", "Wremmen, 18 to 21 May", [["Wremmen"], ["18"]], "Where do we go with the class, and on what day in May do we leave?")),
    say("hostel", "Which of these hostels would you take? hostels.txt",
        "Seagull House. It has four rooms of eight, so you can separate the groups that shouldn't sleep next to each other, and it's the only "
        "one with a room for rainy days. The Old Customs House is prettier, but the bathrooms are on another floor. The third one is a bar "
        "with beds.",
        ("detail", "The night porter at Seagull House is Mr. Dunmore", [["Dunmore"]], "What is the name of the night porter at our hostel?"),
        tools=[("file_read", {"path": "hostels.txt"},
            "SEAGULL HOUSE\n4 rooms of 8, 3 single rooms, day room with a piano\n31 per child with half board, adults free from 25 children\n"
            "Quiet from 22:00. Night porter: Mr. Dunmore, extension 4\n600 m to the beach, 1.1 km to the station\n\nOLD CUSTOMS HOUSE\n"
            "2 rooms of 14, bathrooms one floor down\n27 per child with breakfast\nQuiet from 23:00. No porter at night\n"
            "200 m to the beach, 2.4 km to the station\n\nPIER 9\nDormitory for 40, bar on the ground floor\n22 per child, no meals\n"
            "Open all night\n50 m to the beach, 1.8 km to the station")]),
    say("hostel", "Seagull House is booked, with half board. I paid a deposit of 340.",
        "Seagull House with half board, and 340 paid as a deposit. Ask them for the cancellation dates in writing, because parents will ask "
        "you. Half board leaves lunch open. Order packed lunches there for the two long days and let the children buy something on the other "
        "two. And send the list of allergies two weeks before, not on arrival.",
        ("detail", "The deposit for the hostel was 340", [["340"]], "How much did I pay the hostel in advance?")),
    say("train", "Train or coach? It's about 230 km.",
        "Train. A group ticket for 26 children is usually cheaper than a coach that stands still for two days, and they can move around. You "
        "need one change at most. Reserve seats, all in one carriage, and get on at the first station of the line if you can. Choose a "
        "connection with at least 15 minutes to change, since a class needs five just to leave a train."),
    say("train", "Booked. We leave at 8:52 from platform 4, change in Harlow Cross, 19 minutes there.",
        "8:52 from platform 4, with a change in Harlow Cross. Nineteen minutes is right. Tell the parents 8:20 at the big clock, and don't "
        "say why it's so early. Divide the class into groups of five with one name each, and count the names, not the heads. The adult who "
        "gets off last checks the seats.",
        ("detail", "We change trains in Harlow Cross", [["Harlow"]], "At which station do we change trains on the class trip?")),
    say("adults", "I need two more adults. Who should I ask?",
        "One colleague who the class respects, and one person who stays calm at three in the morning. They can be the same kind of person, but "
        "often aren't. You also need at least one woman and one man among the three of you, because of the rooms. Ask in private, name the "
        "dates, and say honestly that nobody sleeps on the first night."),
    say("adults", "Mr. Okonjo comes, and Bettina from the office. Bettina has the first-aid certificate.",
        "Mr. Okonjo and Bettina, then, with Bettina in charge of first aid. Give her the health forms, a bag she packs herself, and the number "
        "of the nearest clinic. Mr. Okonjo could take the evening programme, if he likes that. Meet for half an hour in April, the three of "
        "you, and agree on the rules you'll really enforce. Three are enough.",
        ("decision", "Mr. Okonjo and Bettina come along; Bettina does first aid", [["Okonjo"], ["Bettina"]],
         "Which two adults come with me, and who of them does first aid?")),
    say("money", "What do I charge the parents? I don't want to exclude anybody.",
        "Add it up first: hostel 93 for three nights, train 34, two activities 21, lunches 12, and a reserve of 8. That's 168. Ask for 170, in "
        "two parts. For families who can't, the school usually has a fund, and nobody has to know who used it. Write in the letter that "
        "people can talk to you or to the office, so asking is normal."),
    say("money", "170 in two parts, the second one by 30 April. The Hartwell fund covers three children.",
        "170, in two parts, with the second by 30 April, and the Hartwell fund pays for three children. Keep that list to yourself and the "
        "office. Use one account for the trip only, with the child's name as the reference. On 2 May you look once who's missing, and you "
        "call, you don't write. People are ashamed of letters.",
        ("decision", "170 per child, second half by 30 April", [["170"], ["30 April", "April 30", "30th of April"]],
         "What does the trip cost per child, and by when is the second half due?")),
    say("roof", "Something else: my roof leaks over the bathroom. It's from 1961. Repair or replace?",
        "Find out which of the two it is first. One leak above a bathroom is often the flashing around the vent pipe and not the tiles, and "
        "that costs a few hundred. Have somebody go up and take photos. Replace the roof if the felt underneath crumbles when you touch it, or "
        "if the leak has moved more than once. For a roof from 1961, both can be true."),
    say("roof", "The roofer Pellworm was here. The felt is gone. New roof, 18,400, he starts on 8 June.",
        "A new roof, then, by Pellworm for 18,400, starting on 8 June. Ask him for three things in writing: the insulation value, who gets rid "
        "of the old tiles, and what a day of rain costs you. Pay in three parts, and the last one only when the scaffolding is gone. Tell your "
        "neighbours about the noise before it begins.",
        ("decision", "Pellworm does the new roof for 18,400 from 8 June", [["Pellworm"], ["18,400", "18400", "18.400", "18 400"]],
         "Who does my roof, and for how much?")),
    say("roof", "He wants to know whether I want a roof window in the small room. I can't decide.",
        "Then it's open: roof window, yes or no. It costs about 900 now and about 2,500 later, because the scaffolding is there anyway. The "
        "small room faces north, so it wouldn't get hot. If you ever want to work or sleep up there, say yes. He needs the answer before he "
        "orders the wood, so ask him for the last possible date.",
        ("open", "Decide about the roof window for the small room", [["window"]], "What does the roofer still need to hear from me?")),
    say("rules", "Phones on the trip. Ban them?",
        "Don't ban them, limit them. A complete ban means you spend four days as the police. Collect them at 21:30 and give them back at "
        "breakfast. During the day, phones may take pictures, and nothing goes online from the bedrooms. Tell the parents that in the letter, "
        "with the hostel's number for the evening. Most children are secretly relieved."),
    say("rules", "Good. Phones go in a box at 21:30, and Mr. Okonjo keeps the box.",
        "Phones at 21:30, with Mr. Okonjo as the keeper of the box. Label each phone with tape, or you'll have a riot at breakfast. Bring one "
        "extension lead, so that the box also charges them. Your own phones stay on. Put the rule in the letter word for word, and have the "
        "children sign it as well as their parents.",
        ("decision", "Phones are collected at 21:30", [["21:30", "9:30", "21.30", "half past nine"]],
         "At what time do we collect the phones in the evening?")),
    say("health", "One boy, Laurin, has a nut allergy, with a pen. What do I have to do?",
        "Three things. Learn to use the pen, all three of you, with a practice one from his doctor. Carry two of them, one with you and one "
        "with Bettina, never in the luggage. And tell the hostel's kitchen by name, in writing. Let Laurin say himself what he wants the class "
        "to know. Sit down with his parents for ten minutes. They've done this many times."),
    say("health", "His mother still has to give me the doctor's letter for the pens.",
        "So that's open: the doctor's letter for Laurin's pens, from his mother. You need it for the train as well as for the hostel, because "
        "it proves what's in the bag. Ask her for a date, and offer to pick it up at the school gate. Without that letter he can still go, but "
        "you would be giving medicine without anything on paper.",
        ("open", "The doctor's letter for Laurin's pens is missing", [["letter"], ["pen", "Laurin", "allerg"]],
         "Which paper am I still waiting for from a parent?")),
    say("programme", "What do we do for four days? They're 13 and 14.",
        "One fixed thing a day, and no more. A walk on the mudflats with a guide, the lighthouse, and a boat trip or a bike day. Leave the "
        "afternoons half open, in groups of three with a time to be back. In the evening, one game for everyone and then nothing. Have a plan "
        "for rain that doesn't need money: a film, a quiz they write themselves, the piano."),
    say("programme", "Mudflat walk with a guide named Tjark, on the 19th at 10:15. It depends on the tide.",
        "The mudflats with Tjark on the 19th at 10:15. The tide decides, so that time is fixed, and everything else that day moves around it. "
        "They need old trainers that stay on in mud, not rubber boots, and a full change of clothes. Take a sledge or a tub for the bags. "
        "Tell them now that the trainers won't come home white.",
        ("detail", "The guide for the mudflat walk is Tjark", [["Tjark"]], "What is the name of our guide on the mudflats?")),
    say("programme", "And no boat trip. Half of them get seasick, and it costs 14 each.",
        "No boat trip. It saves 364 for the class and a lot of cleaning. Take the lighthouse instead, 172 steps and a view that costs almost "
        "nothing, and use the afternoon for a football match on the beach against the other school that's usually there in May. Children "
        "remember what they won, not what they were shown.",
        ("decision", "No boat trip, the lighthouse instead", [["no boat", "against", "not to", "not doing", "skip", "dropped", "lighthouse", "cancel", "won't", "aren't", "decided not"]],
         "What did we decide about going out on the water with the class?")),
    say("choir", "I also sing in a choir, and we need a new conductor. Three candidates. How do we choose fairly?",
        "Let each of them lead one full rehearsal with the same two pieces: one that you know and one that's new. Afterwards everyone writes "
        "down two things before anybody talks: did I sing better at the end, and did I want to come back? Then you collect the notes. Loud "
        "people decide otherwise. Tell the candidates the fee and the evening before they come."),
    say("choir", "We chose Annegret Suhl. Rehearsals move from Wednesday to Monday because of her.",
        "Annegret Suhl, with rehearsals on Mondays from now on. A new day costs you two or three singers, so ask quickly who can't come. Give "
        "her the list of what you sang in the past three years, so she can choose without asking. And agree on a first small concert in the "
        "autumn. A choir needs a date.",
        ("decision", "Annegret Suhl conducts, rehearsals on Mondays", [["Suhl", "Annegret"], ["Monday"]],
         "Who is our new conductor, and on which weekday do we rehearse now?")),
    say("letter", "Write me the core of the letter to the parents. Short.",
        "'Dear parents, from 18 to 21 May we're going to the coast. We meet at 8:20 at the big clock. Your child needs old trainers, a rain "
        "jacket, a second pair of trousers, and at most 25 in cash. Phones are collected in the evening. If the cost is a problem, talk to me "
        "or to the office. We'll find a way, and nobody will hear about it.' Then the form, on a separate page."),
    say("letter", "I sent it with 20 in cash, not 25. All good so far.",
        "Noted: at most 20 in cash. That's enough for two lunches and an ice cream. Some will bring fifty anyway, so say on the platform that "
        "you don't look for lost money. Tick off the forms as they come in, and ask for the missing ones in class with a smile and not with a "
        "list on the board.",
        ("detail", "The children may bring 20 in cash", [["20", "twenty"]], "How much pocket money may each child bring?")),
    say("garden", "Can I still plant tomatoes if I'm away for four days in May?",
        "Yes, but do it after the trip. Young plants need water every day in their first week. Put them out on the 22nd, when the cold nights "
        "are over too. Dig the holes deep, up to the first leaves, and tie them to a stick on the same day. If you've already bought them, "
        "leave them in a bright room with a saucer of water."),
    say("garden", "I have twelve plants, the variety is called Black Prince. My neighbour Ottilie waters them.",
        "Twelve Black Prince, with Ottilie for the watering. It's a dark and sweet one that likes a warm wall. Show her how much: half a litre "
        "for each, in the morning, on the soil and not on the leaves. Promise her the first bowl. And plant some basil between them. It "
        "doesn't help the tomatoes much, whatever people say, but it helps the salad.",
        ("detail", "The tomato variety is Black Prince", [["Black Prince"]], "Which tomato variety did I buy?")),
    say("emergency", "What if one of them runs away or gets lost? I lie awake over that.",
        "Decide it now, on paper, and you'll sleep. After ten minutes one adult searches, one stays with the group, and one telephones. After "
        "thirty minutes you call the police, without discussing it, and then the parents. Every child has a card with the hostel's address "
        "and your number. Agree on one meeting point for each place, and say it out loud when you arrive."),
    say("emergency", "Meeting point in the town is the anchor in front of the bakery Jessen.",
        "The anchor in front of the bakery Jessen. Good choice: you can see it from far away, and there's something to eat. Walk there "
        "together on the first afternoon, all of you, so nobody has to look for it. Whoever is lost goes to the anchor and stays there. It's "
        "the staying that children forget, so say it twice.",
        ("detail", "The meeting point is the anchor", [["anchor"]], "What is our meeting point in the town?")),
    say("grades", "Report grades are due on 26 May. That's right after the trip. Any idea how to survive it?",
        "Finish them before you leave. Set yourself 14 May. Correct the last test in one afternoon with the marking scheme beside you, one "
        "question at a time for all 26, and not one child at a time. It's faster and fairer. Write the comments last, two sentences each. "
        "After the trip you'll only want to sleep, and you should."),
]

TRIP_ROUTINE = routine({
    "mail": ("inbox", ["What's new in my school mail?", "School mail again?", "Any mail from parents?"],
             "search_files", {"query": "inbox"}, "Inbox", 20,
             mail("Class trip|Homework|Sick note|Parents' evening|Library books|Lost jacket|Staff meeting",
                  "Thanks, that works for us.|She'll be back on Thursday.|Could you call me this week?|We've sent the money.|"
                  "The form is in his bag.|Please see the attached list.")),
    "forms": ("forms", ["Which forms are in? forms.csv", "Trip forms again?", "Show me the forms list."],
              "file_read", {"path": "forms.csv"}, "row, child, form, first half, swimmer, note", 34,
              table("Milan|Jette|Sora|Laurin|Pia|Emre|Holly|Casper|Noor|Till|Ayla|Finn", "in|in|in|missing", "paid|paid|open", "yes|yes|no",
                    "none|none|vegetarian|gets homesick")),
    "marks": ("marks", ["Can you check the test marks? marks.csv", "The marks again, please.", "How did the last test go?"],
              "file_read", {"path": "marks.csv"}, "row, child, part A, part B, part C, handed in", 36,
              table("Milan|Jette|Sora|Laurin|Pia|Emre|Holly|Casper|Noor|Till|Ayla|Finn", (3, 12), (2, 10), (0, 15), "on time|on time|a day late")),
    "tides": ("tides", ["What do the tides look like in Wremmen?", "Tide table again?", "Tides, please."],
              "search_and_extract", {"query": "Wremmen tide table"}, "row, low water, high water, height m, remark", 34,
              table("4:12|5:03|9:48|10:36|11:20", "10:25|11:10|15:55|16:40|17:31", "2.9|3.1|3.4|3.6", "calm|calm|wind from the west|spring tide")),
}, *weave([
    ("mail", "10:20 Mrs. Abdallah | Class trip | Noor sleepwalks about once a month. Please put her in a lower bunk near the door.",
     "One you need for the rooms: Noor sleepwalks about once a month, and her mother asks for a lower bunk. Tell the night porter too. The "
     "rest is routine.",
     ("detail", "Noor sleepwalks", [["Noor", "Abdallah"]], "Which child sleepwalks?")),
    ("forms", None, "Most are in. A few are missing, and about a third haven't paid the first half. It's early, so I wouldn't write yet."),
    ("marks", None, "Part C went badly for nearly everyone. That says more about the question than about the class."),
    ("tides", None, "Low water moves about fifty minutes a day. The morning of the 19th is the best one for a walk."),
    ("forms", "17, Casper, in, paid, no, wears a hearing aid - batteries type 312, needs spare ones",
     "Better than last week. One to note: Casper wears a hearing aid and needs spare batteries of type 312. Bettina should have a pack.",
     ("detail", "Casper needs batteries of type 312", [["312"]], "Which battery type does the hearing aid of one of the children need?")),
    ("mail", None, "Two sick notes and a lost jacket. Nobody needs an answer today."),
    ("marks", "24, Ayla, 11, 9, 0, on time - page 3 was stuck to page 2, she has it at home and will bring it",
     "One isn't fair as it stands: Ayla has zero in part C because two pages stuck together. She's bringing the page, so leave her mark open.",
     ("open", "Ayla still has to bring page 3 of her test", [["Ayla"]], "Whose test mark is still open, because a page is missing?")),
    ("forms", None, "Four missing, and I'd ask those four in class. The payments are nearly complete."),
    ("mail", "13:05 Lighthouse office | Group visit | Your visit is confirmed for 20 May at 14:30. The reference is LH-7746, please bring it.",
     "The lighthouse is confirmed for 20 May at 14:30, with the reference LH-7746. Write it on the plan, since they ask for it at the door.",
     ("detail", "The lighthouse reference is LH-7746", [["7746"]], "What is the reference for our visit to the lighthouse?")),
    ("tides", None, "Nothing has changed for your days. A west wind can bring the water back up to half an hour early, so listen to the guide."),
    ("marks", None, "The late ones are in now. The average is a little above last year's."),
    ("mail", None, "Thanks from two parents for the letter, and a question about bed linen. The hostel provides it."),
    ("forms", None, "All in except one. That's better than any class I've seen in your lists."),
], [
    ("mail", "15:40 Wilma T. | Class trip | Emre's birthday is on the 20th. We'd love it if somebody lit a candle. He likes lemon cake.",
     "A nice one: it's Emre's birthday on the 20th, and he likes lemon cake. Order one from the bakery by the anchor, and let the class sing "
     "before breakfast.",
     ("detail", "Emre likes lemon cake", [["lemon"]], "What kind of cake does the birthday boy like?")),
    ("tides", None, "Calm days all week. You could even walk along the shore on the first evening."),
    ("forms", "8, Holly, in, paid, no, afraid of heights - would rather stay below at the lighthouse",
     "One for the third day: Holly is afraid of heights and would rather stay below at the lighthouse. Let her choose a friend to wait with, "
     "with one adult.",
     ("detail", "Holly is afraid of heights", [["Holly"]], "Which child doesn't want to go up the lighthouse?")),
    ("marks", None, "Complete. You can write the comments whenever you like."),
    ("mail", None, "Only the staff meeting, which has moved to Thursday."),
    ("forms", None, "Everything is there: 26 forms, and 26 payments."),
    ("tides", None, "The table for your week is final now. Print it, because the signal on the beach is poor."),
    ("marks", None, "No changes since the last time. The file is ready to go to the office."),
    ("mail", "17:10 Swimming pool Wremmen | Rain plan | If it rains, we can take your class on 20 May. Ask for lane 5, the code word is Pelican.",
     "Your rain plan is there: the pool in Wremmen would take the class on 20 May, on lane 5, and the code word is Pelican. Keep it in your "
     "pocket and don't tell the children.",
     ("detail", "The code word at the pool is Pelican", [["Pelican"]], "What is the code word for the swimming pool, if it rains?")),
    ("tides", None, "Spring tide on the last day, so the beach is narrow in the morning. Go to the station by the road."),
    ("forms", None, "No change. The list is complete, and it's the one Bettina should carry."),
    ("marks", None, "Everything adds up. Two children improved by more than a grade, and I'd tell them so."),
    ("mail", None, "Short and friendly today. Everybody wishes you good weather."),
]))

PRAXIS = [
    say("rooms", "I'm a physiotherapist and I want to open my own practice in Graz. Where do I start?",
        "With the rooms, because everything else depends on them: how many patients, how many colleagues, what it costs. You need two treatment "
        "rooms, a small gym, a waiting area, and a toilet that a wheelchair fits into. About 110 square metres. Ground floor or a lift. Before "
        "you look at anything, write down what rent you can pay if only half of your appointments are full."),
    say("rooms", "Schau dir bitte die drei Räume an: raeume.txt",
        "Nimm die Annenstraße. Sie liegt im Erdgeschoss, die Straßenbahn hält davor, und die Räume waren schon eine Ordination, also gibt es "
        "Wasser in zwei Zimmern. Die Körösistraße ist billiger, hat aber drei Stufen am Eingang. Die dritte ist schön und viel zu klein. "
        "Frag bei der Annenstraße nach der Lüftung, denn ein Turnraum ohne Fenster wird im Sommer unerträglich.",
        ("detail", "Die Kaution in der Annenstraße beträgt 5.460", [["5.460", "5460", "5,460", "5 460"]],
         "Wie hoch ist die Kaution für die Räume, die wir uns angesehen haben und die du empfohlen hast?"),
        tools=[("file_read", {"path": "raeume.txt"},
            "ANNENSTRASSE\n118 m², Erdgeschoss, früher Ordination, Wasser in 2 Zimmern\nMiete 1.820 kalt, Betriebskosten 310, Kaution 5.460\n"
            "Frei ab 1. September. Hausverwaltung: Frau Prettenthaler, vormittags\nTurnraum ohne Fenster, Lüftung von 2019\n\nKÖRÖSISTRASSE\n"
            "105 m², Hochparterre, 3 Stufen, kein Lift\nMiete 1.390 kalt, Betriebskosten 260, Kaution 4.170\nFrei ab sofort\n\nGLACISSTRASSE\n"
            "64 m², 2. Stock mit Lift, Stuck an der Decke\nMiete 1.240 kalt, Betriebskosten 190, Kaution 3.720\nFrei ab 1. Oktober")]),
    say("rooms", "Ich nehme die Annenstraße. Mietbeginn ist der 1. September.",
        "Die Annenstraße ab 1. September. Lass dir vor der Unterschrift bestätigen, dass du dort therapieren und ein Schild anbringen darfst. "
        "Frag nach einem Monat ohne Miete für den Umbau, das ist üblich, wenn man streicht und Böden legt. Und mach am Tag der Übergabe Fotos "
        "von jedem Raum, auch von den Heizkörpern.",
        ("decision", "Annenstraße ab 1. September", [["Annen"], ["September"]], "Which rooms did I take, and from when?")),
    say("permits", "Which registrations do I need in Austria to work for myself?",
        "You need to be in the health professions register, which you are if you've worked as an employee. Then you report the practice's address "
        "to the district authority before you open, and you register with the social insurance for the self-employed and with the tax office, "
        "within a month. Physiotherapy is exempt from VAT. If you want patients to get money back from their insurer, you don't need a "
        "contract with it. If you want to bill the insurer directly, you do."),
    say("permits", "No contract with the insurer for now. Private only, patients claim the money back.",
        "Private only, without a contract. It gives you 45 minutes for each patient and not 30, and you set the price. Say clearly on the phone "
        "and on the website what people get back, because it's the first question. Look at it again after a year. If a third of your callers "
        "hang up when they hear the price, think about it earlier.",
        ("decision", "Private practice, no contract with the insurer", [["no contract", "without a contract", "private", "privat", "Wahl"]],
         "What did I decide about billing the health insurer?")),
    say("permits", "Die Behörde will noch einen Plan der Räume mit Fluchtwegen. Den habe ich noch nicht.",
        "Dann ist das offen: der Plan mit den Fluchtwegen für die Behörde. Frag zuerst Frau Prettenthaler, denn für die alte Ordination muss es "
        "einen gegeben haben. Wenn du den Grundriss hast, zeichnet ihn dir ein Planungsbüro in ein paar Tagen um. Ohne den Plan darfst du "
        "einziehen, aber nicht aufsperren.",
        ("open", "Der Fluchtwegplan für die Behörde fehlt", [["plan", "Flucht"]], "Was braucht die Behörde noch von mir?")),
    say("money", "I need about 60,000 to start. I have 22,000. What now?",
        "Borrow the difference over seven years, with half a year free of repayments. Go to two banks with the same six pages: who you are, the "
        "rooms, the prices, the costs per month, how many appointments cover them, and what happens if you're ill. Around 24 appointments a "
        "week should pay for everything except you. Ask about a guarantee from the state's development bank. It costs a little and lowers "
        "the interest."),
    say("money", "Die Steiermärkische gibt mir 40.000 über sieben Jahre zu 4,1 Prozent.",
        "40.000 von der Steiermärkischen, sieben Jahre, 4,1 Prozent. Das sind ungefähr 550 im Monat. Achte auf zwei Sätze im Vertrag: ob du "
        "früher zurückzahlen darfst, ohne eine Gebühr zu zahlen, und ab wann die erste Rate fällig ist. Lass das Geld in zwei Teilen kommen, "
        "damit du für das zweite noch keine Zinsen zahlst.",
        ("decision", "Kredit über 40.000 zu 4,1 Prozent", [["40.000", "40,000", "40000", "40 000"], ["4,1", "4.1"]],
         "How much do I borrow from the bank, and at what interest rate?")),
    say("equipment", "What should I buy new and what used?",
        "Buy the treatment tables new, because of the motors and the warranty. Everything made of metal you can buy used: wall bars, dumbbells, "
        "a cable machine. Look for practices that close, since they sell it all at once. Buy mats, balls, and pillows new. Don't buy an "
        "ultrasound machine at the start. It costs a lot, and you'll use it less than you think."),
    say("equipment", "Zwei Liegen bei Lojer bestellt, Farbe Petrol. Lieferung am 24. August.",
        "Zwei Liegen von Lojer in Petrol, Lieferung am 24. August. Das ist eine Woche vor dem Mietbeginn. Frag also Frau Prettenthaler, ob du "
        "früher hineindarfst, oder lass sie eine Woche später liefern. Miss die Tür zum Behandlungszimmer. Eine Liege ist 70 cm breit, und "
        "verpackt sind es über 80.",
        ("detail", "Die Liegen kommen am 24. August", [["24"]], "On what day in August are the treatment tables delivered?")),
    say("equipment", "A practice in Leoben closes and sells wall bars and a cable machine for 900. Good price?",
        "Very good, if the cable machine runs smoothly. New, the two are above 3,500. Drive there, pull every weight once, and look at the cable "
        "where it bends. If single wires stick out, it needs a new one, for about 80. Take somebody with you and a van, and unscrew the wall "
        "bars yourself. Ask what else has to go: often they give you the waiting room chairs."),
    say("equipment", "Bought for 850, with six chairs. I pick everything up with my brother Lukas on 5 September.",
        "850 with the six chairs, and you pick it up with Lukas on 5 September. Reserve the van today, because it's a weekend. Bring blankets, "
        "straps, a socket set, and small bags for the screws, one for each thing you take apart. Photograph the cable machine from all sides "
        "before you do. In a month you'll be glad of it.",
        ("detail", "The used equipment cost 850", [["850"]], "How much did I pay for the used equipment from Leoben?")),
    say("name", "Name für die Praxis? Ich will nicht meinen eigenen nehmen.",
        "Kurz, leicht am Telefon zu verstehen, und nicht nur für Rückenpatienten. Ein paar Vorschläge: 'Gangart', 'Aufrecht', 'Beweggrund', "
        "'Spielbein'. Sag jeden davon laut mit 'Praxis' davor und stell dir vor, dass ihn jemand buchstabieren muss. 'Beweggrund' ist mein "
        "Liebling, weil es zwei Bedeutungen hat und trotzdem ernst klingt."),
    say("name", "Spielbein! Ich habe spielbein-graz.at reserviert.",
        "Spielbein, mit spielbein-graz.at. Das passt: leicht, ein bisschen frech, und jeder, der einmal im Museum war, kennt das Wort. Prüfe es "
        "noch im Markenregister. Nimm ein einfaches Schild ohne Bild, nur das Wort und darunter 'Physiotherapie'. Und richte die Mailadresse "
        "gleich ein, damit du nicht mit einer privaten anfängst.",
        ("decision", "Die Praxis heißt Spielbein", [["Spielbein"]], "What is my practice called?")),
    say("staff", "Should I start alone or with somebody?",
        "With one person, on their own account, renting your second room by the day. It covers a third of the rent, you have someone to ask, and "
        "you don't have to employ anybody in the first year. Choose somebody whose work differs from yours: if you do backs and sports, look "
        "for hands or children. Put it on two pages: days, price, and how either of you ends it."),
    say("staff", "Miriam Kofler takes the second room on Tuesdays and Fridays. She does hand therapy. 380 a month.",
        "Miriam Kofler on Tuesdays and Fridays, for hand therapy, at 380 a month. Hands bring in surgeons as referrers, and those will hear of you "
        "too. Decide together who answers the phone on those days. And agree that patients belong to the person who treated them. It sounds "
        "unfriendly in the first week and saves the friendship in the third year.",
        ("decision", "Miriam Kofler rents the second room for hand therapy", [["Kofler", "Miriam"], ["hand", "Hand"]],
         "Who rents my second room, and what does she specialise in?")),
    say("price", "Was verlange ich für 45 Minuten?",
        "In Graz liegen Praxen ohne Vertrag zwischen 75 und 98. Nimm 88. Darunter fragen sich die Leute, warum, und darüber brauchst du einen "
        "Namen. Für die erste Stunde nimmst du mehr Zeit und denselben Preis. Mach keine Zehnerkarten, die binden dein Geld. Wer weniger als "
        "24 Stunden vorher absagt, zahlt die Hälfte, und das steht auf der Bestätigung."),
    say("price", "86 für 45 Minuten, und 62 für 30.",
        "86 für 45 Minuten und 62 für 30. Die kurze Einheit ist für Kontrollen gut, aber biete sie am Telefon nicht von selbst an. Bei 24 "
        "Terminen in der Woche sind das ungefähr 8.000 im Monat vor Kosten. Schreib den Preis groß auf die Website. Wer ihn suchen muss, ruft "
        "nicht an.",
        ("decision", "86 für 45 Minuten, 62 für 30", [["86"], ["62"]], "What do I charge for the long and for the short appointment?")),
    say("software", "Which software for appointments and notes? It has to be simple.",
        "Look for four things: online booking, reminders by text message, notes for each patient on the same screen, and invoices that patients "
        "can hand in. And the data should be stored in the EU, with a contract that says so. Test two for a week with invented patients. "
        "Count the clicks from 'patient walks in' to 'note is saved'. More than six, and you'll hate it by November."),
    say("software", "I'm taking Terminik for 39 a month. The trial account number is TK-90215.",
        "Terminik for 39 a month, with the trial account TK-90215. Ask them whether your invented patients can be deleted before you start, or "
        "whether you need a new account. Turn on the reminder 48 hours before and not 24, since that leaves time to fill the slot. And export "
        "everything once a month, to a disk that stays at home.",
        ("detail", "The trial account is TK-90215", [["90215"]], "What is the account number for the appointment software?")),
    say("mother", "Meine Mutter zieht im Oktober ins Betreute Wohnen. Wie helfe ich ihr, ohne alles zu bestimmen?",
        "Lass sie zuerst auswählen, was mitkommt, und nicht, was wegmuss. Zehn Dinge, die ihr wichtig sind, dann erst die Möbel. Miss das neue "
        "Zimmer aus und klebt den Grundriss gemeinsam auf den Boden, dann entscheidet sie selbst, was passt. Verkauft nichts im ersten halben "
        "Jahr. Und komm in der ersten Woche jeden Tag kurz, danach seltener und länger."),
    say("mother", "Sie nimmt den Sekretär und den Papagei mit. Der Papagei heißt Caruso. Das Haus erlaubt ihn.",
        "Der Sekretär und Caruso. Lass dir die Erlaubnis für den Papagei schriftlich geben, denn die Leitung wechselt, und die Nachbarn hören "
        "ihn. Stell den Käfig nicht ans Fenster, wegen der Zugluft. Bring am ersten Tag beides zuerst hinein, bevor sie kommt. Dann ist es ein "
        "Zimmer mit Caruso und kein leeres.",
        ("detail", "Der Papagei heißt Caruso", [["Caruso"]], "What is my mother's parrot called?")),
    say("floor", "The gym needs a floor. Rubber, cork, or wood?",
        "Rubber, 8 mm, in rolls. It forgives a dropped dumbbell, it's warm enough for bare feet, and you can wash it. Cork gets dents, and wood "
        "gets slippery with socks. Let it lie in the room for a day before you cut it, and air the place for a week, because new rubber "
        "smells. For the treatment rooms, take vinyl that looks like wood."),
    say("floor", "Der Boden macht mir Sorgen. Der Bodenleger Hofstätter hat noch keinen Termin genannt.",
        "Offen, also: der Termin vom Bodenleger Hofstätter. Er muss vor den Liegen kommen, sonst räumst du alles zweimal. Ruf ihn vor sieben "
        "Uhr an, da sitzt er noch im Auto. Nenn ihm ein Datum und frag, ob das geht, und frag nicht, wann er kann. Wenn er bis Freitag nichts "
        "sagt, frag einen Zweiten.",
        ("open", "Hofstätter hat noch keinen Termin genannt", [["Hofstätter", "Hofstatter", "Hofstaetter", "floor", "Boden"]],
         "Which tradesman still has to give me a date?")),
    say("opening", "How do I get the first patients? I know nobody in that part of town.",
        "Referrals first. Write to the eight orthopaedic surgeons and GPs within a kilometre, one page each, by hand on the envelope, and bring it "
        "yourself at noon. Then the sports clubs: offer one evening on ankle injuries. Then the neighbours, with an open door on a Saturday. "
        "You don't need advertising for 24 appointments a week. You need fifteen people who talk."),
    say("opening", "Opening day is Saturday 26 September, from 14:00 to 18:00, with my friend's band.",
        "Saturday 26 September, from 14:00 to 18:00, with music. Let people lie on the tables, since nobody forgets that. Have one thing they can "
        "try and measure, such as standing on one leg with closed eyes, with a list on the wall. And take bookings on the spot. Tell the "
        "neighbours above you about the band in time, with a bottle of wine.",
        ("decision", "Opening on Saturday 26 September", [["26"]], "On which day in September is the opening party?")),
    say("running", "Ich habe mich für den Halbmarathon am 11. Oktober angemeldet. Dumme Idee, oder?",
        "Nicht dumm, aber eng: zwei Wochen nach der Eröffnung. Lauf ihn ohne Zeitziel. Drei Läufe in der Woche reichen: ein langer, ein ruhiger, "
        "ein schneller, und der lange wächst jede Woche um einen Kilometer bis achtzehn. In der Woche der Eröffnung läufst du nur einmal. Wenn "
        "du merkst, dass du schlecht schläfst, lass den schnellen weg."),
    say("running", "Startnummer 4471. Mein Ziel ist, unter zwei Stunden zu bleiben. Doch ein Ziel!",
        "Startnummer 4471, und unter zwei Stunden also. Das sind 5:41 pro Kilometer. Lauf die ersten fünf mit 5:50, auch wenn es sich langsam "
        "anfühlt. Trink bei jedem zweiten Stand. Und sag niemandem in der Praxis dein Ziel, sonst fragen dich am Montag alle Patienten danach.",
        ("detail", "Die Startnummer ist 4471", [["4471"]], "What is my number for the half marathon?")),
]

PRAXIS_ROUTINE = routine({
    "mail": ("inbox", ["What came in by mail?", "Gibt es neue Post?", "Mail again, please."],
             "search_files", {"query": "inbox"}, "Posteingang", 20,
             mail("Angebot|Termin|Rechnung|Newsletter|Rückfrage|Your order|Versicherung",
                  "Danke für die schnelle Antwort.|Bitte um Rückruf.|Anbei das Angebot.|We'll come back to you next week.|"
                  "Mit freundlichen Grüßen.|Das passt so für uns.")),
    "costs": ("costs", ["Show me the costs so far. kosten.csv", "Wie stehen die Kosten?", "The cost list again, please."],
              "file_read", {"path": "kosten.csv"}, "Zeile, Posten, Betrag, Status, Raum", 36,
              table("Farbe|Lampen|Schild|Vorhänge|Kabel|Spiegel|Regal|Waschbecken|Türgriffe", (18, 640), "bezahlt|bezahlt|offen|bestellt",
                    "Turnraum|Zimmer 1|Zimmer 2|Warteraum")),
    "todo": ("todo", ["What's still on my list? liste.txt", "Lies mir die Liste vor.", "My list again?"],
             "file_read", {"path": "liste.txt"}, "Zeile, Aufgabe, wer, Status", 36,
             table("Lampen montieren|Wände streichen|Internet anmelden|Drucker kaufen|Handtücher waschen|Folder drucken|Schlüssel nachmachen|"
                   "Pflanzen kaufen", "ich|Lukas|Miriam|Hausverwaltung", "offen|erledigt|erledigt|halb fertig")),
    "bookings": ("bookings", ["How do the bookings look?", "Wie viele Termine sind schon gebucht?", "Bookings again?"],
                 "file_read", {"path": "termine.csv"}, "Zeile, Tag, Uhrzeit, Dauer, Grund, gebucht über", 34,
                 table("Mo|Di|Mi|Do|Fr", "8:00|8:45|10:15|13:30|16:00|17:30", "45|45|30", "Rücken|Knie|Schulter|Nacken|Hüfte", "Website|Telefon|Empfehlung")),
}, *weave([
    ("mail", "10:32 Frau Prettenthaler | Schlüssel | Der Code für den Schlüsselkasten im Hof ist 3817. Bitte nicht weitergeben.",
     "Eine wichtige: Der Code für den Schlüsselkasten im Hof ist 3817, und Frau Prettenthaler bittet dich, ihn nicht weiterzugeben. Der Rest "
     "sind Angebote.",
     ("detail", "Der Code für den Schlüsselkasten ist 3817", [["3817"]], "What is the code for the key box in the courtyard?")),
    ("costs", None, "Within the plan. The lamps are the biggest item, and most of the small things are paid."),
    ("todo", None, "Etwa die Hälfte ist erledigt. Melde das Internet als Erstes an, denn das dauert am längsten."),
    ("mail", None, "Nothing that can't wait. Two offers, one newsletter, and a delivery note."),
    ("costs", "19, Spiegel 2 x 3 m, 1.140, bestellt, Turnraum - Sonderanfertigung, Rückgabe nicht möglich",
     "Eine Sache fällt auf: der große Spiegel für 1.140 ist eine Sonderanfertigung und kann nicht zurückgegeben werden. Miss die Wand noch "
     "einmal, bevor sie ihn zuschneiden.",
     ("detail", "Der Spiegel kostet 1.140", [["1.140", "1140", "1,140", "1 140"]], "What does the big mirror for the gym cost?")),
    ("todo", "12, Rampe beim Eingang ausleihen, ich, offen - Verein Achterbahn verleiht sie gratis, zwei Wochen vorher fragen",
     "Only one has a deadline: borrowing the ramp for the entrance. The association Achterbahn lends it for free, but you have to ask two weeks "
     "ahead.",
     ("detail", "The association Achterbahn lends the ramp", [["Achterbahn"]], "Who lends me the ramp for the entrance?")),
    ("mail", "14:12 Dr. Szabo | Zuweisung | I'd like to send you my shoulder patients after surgery. Can we have lunch on 9 September?",
     "Good news: Dr. Szabo wants to send you his shoulder patients after surgery and suggests lunch on 9 September. Say yes today, and bring your "
     "price list.",
     ("detail", "Dr. Szabo sends shoulder patients", [["Szabo", "Szabó"]], "Which doctor wants to send me patients after surgery?")),
    ("costs", None, "Noch gut 4.000 unter dem Plan. Die offenen Posten sind alle klein."),
    ("bookings", None, "A quiet start, which is normal three weeks ahead. Most of them came through the website."),
    ("todo", None, "Fast alles, was Lukas übernommen hat, ist fertig. Bei dir hängen noch vier Dinge."),
    ("mail", None, "Der Schildermacher schickt den Entwurf, und die Versicherung bestätigt den Beginn. Sonst nichts."),
    ("bookings", "15, Do, 17:30, 45, Knie, Telefon - Frau Wieser, kommt mit Assistenzhund, bitte Zimmer 1",
     "Growing nicely. One to prepare for: Frau Wieser comes on Thursday with an assistance dog and needs room 1. Put a bowl of water there.",
     ("detail", "Frau Wieser comes with an assistance dog", [["Wieser"]], "Which patient brings an assistance dog?")),
    ("costs", None, "All bills are in, and you're below the plan. Keep the rest for the first winter."),
], [
    ("mail", "16:25 Tischlerei Moser | Empfangspult | Das Pult ist fertig, aber die Platte hat einen Riss. Neue Platte oder 15 % Nachlass?",
     "Hier musst du entscheiden: Das Empfangspult der Tischlerei Moser hat einen Riss in der Platte. Du bekommst eine neue Platte oder 15 % "
     "Nachlass. Ich würde die neue nehmen, weil jeder dort steht.",
     ("open", "Entscheiden, was mit dem Riss im Empfangspult geschieht", [["Pult", "desk", "Moser", "counter"]],
      "Which carpenter's question do I still have to answer, and what is it about?")),
    ("bookings", None, "Schon neunzehn für die erste Woche. Halte dir jeden Tag eine Lücke frei."),
    ("todo", None, "Six small things are left, and none of them stops you from opening."),
    ("mail", None, "Only thank-you notes and one invoice, which is correct."),
    ("costs", None, "Keine Änderung seit dem letzten Mal."),
    ("bookings", None, "The second week fills faster than the first. Fridays are the emptiest day."),
    ("todo", None, "Alles erledigt bis auf die Pflanzen. Kauf große, kleine sieht niemand."),
    ("mail", None, "Two patients ask about parking. Put a line about the garage around the corner on the website."),
    ("costs", "27, Heizkörper Zimmer 2, 275, offen, Zimmer 2 - Ventil klemmt, Firma Rauchleitner kommt am Montag",
     "One to watch: the radiator in room 2 has a stuck valve, and the company Rauchleitner comes on Monday. It's 275, and I'd ask the landlord's "
     "office to pay for it.",
     ("detail", "Rauchleitner repairs the radiator", [["Rauchleitner"]], "Which company repairs the radiator in room 2?")),
    ("bookings", None, "Fast voll bis Mitte Oktober. Der Donnerstagabend geht immer zuerst weg."),
    ("todo", None, "Nothing left with a date. That's a good list to have in the first week."),
    ("mail", None, "Eine Zusage, eine Absage, und die Rechnung für das Schild."),
    ("costs", None, "The first month with income in it. The two columns finally look at each other."),
]))

FILM = [
    say("film", "I'm making a documentary about the last ferryman on the river Tamsel. 60 minutes. I have never done anything longer than 15. Help me plan.",
        "Think of it as four films of 15 minutes that belong together, and give each one a question. Who is he? What does the river do to him? "
        "What ends? What stays? Then film a whole year if you can, because a river film without winter is a holiday film. Write one sentence "
        "that says why you, of all people, are making it. Funding bodies ask for it, and you'll need it yourself in month nine."),
    say("film", "His name is Hinnerk Loos, he's 71. The ferry stops on 31 October, when the bridge opens.",
        "Hinnerk Loos, 71, and the last crossing on 31 October. That gives you an ending with a date, which is a gift. Everything else can move, "
        "but not that day, so plan two cameras for it and somebody who only records sound. Go there before that without a camera, at least three "
        "times. He should be bored of you before you start.",
        ("decision", "The ferry's last day is 31 October", [["31", "last day of October"]], "On what day in October does the ferry stop?")),
    say("film", "The title. 'Hol över' is what people shout to call the ferry. Or 'The Last Crossing'?",
        "'Hol över'. 'The Last Crossing' has been used a dozen times, and it gives away the end. 'Hol över' is a call, it has a voice in it, and "
        "people will ask what it means. Put the meaning in the subtitle for festivals abroad. Record twenty people shouting it from the bank. "
        "You'll want that for the opening."),
    say("film", "'Hol över' it is. And no narrator, only voices from the river.",
        "'Hol över', without a narrator. That's the harder way and the better one. It means the information has to come from people, so ask "
        "questions that make them say complete sentences. Also film signs, letters, and timetables, since they can say what nobody says. If "
        "one fact is still missing at the end, a line of text on the screen is allowed.",
        ("decision", "The title is 'Hol över', and there is no narrator", [["Hol över", "Hol over", "Hol ueber"], ["no narrator", "without a narrator", "no voice", "only voices", "voices only", "without narrat", "no narrat"]],
         "What is my documentary called, and what did we decide about a narrator?")),
    say("camera", "Which camera should I buy? I have 5,500 for equipment altogether.",
        "Rent the camera for the big days and buy the sound. Bad pictures look like style, but bad sound looks like a mistake. With 5,500: a used "
        "mirrorless body and two lenses for about 2,900, a good recorder and two wireless microphones for 1,400, a tripod for 500. The rest "
        "goes into batteries, cards, and a rain cover. You'll be on water, so insure all of it."),
    say("camera", "Bought a used Lumix S5, serial number ending in 7702, from a wedding photographer. 1,150 with two batteries.",
        "A used Lumix S5 for 1,150. Write down the full serial number, not just 7702 at the end, and put it in the insurance papers with the "
        "receipt. Update it once and then don't touch the software until the film is finished. Test it for an hour in the heat and in the "
        "cold. And buy two more batteries. Two are enough for a wedding, not for a river.",
        ("detail", "The camera's serial number ends in 7702", [["7702"]], "What are the last digits of my camera's serial number?")),
    say("camera", "Everything in 25 frames per second, in 4K. Is that right?",
        "Yes. 25 frames fits European television, and 4K lets you cut into a picture when you were too far away. Use 50 only for water and hands, "
        "where slow motion makes sense. Write it on a piece of tape on the camera: 25, shutter 1/50, white balance fixed. Half of all problems "
        "in the edit come from one evening when somebody changed one of those three."),
    say("money", "How do people pay for a film like this?",
        "In pieces. The regional film fund, a foundation that cares about rivers or crafts, a broadcaster that comes in late, and people from the "
        "place who give small sums. Make a budget with real fees for you, even if you don't pay yourself, because your work counts as your "
        "own share. For 60 minutes, 48,000 is modest and believable. The fund wants a treatment, a budget, and a letter from Hinnerk."),
    say("money", "I applied to the regional fund for 24,000. Decision on 3 July. File number RF-26-0418.",
        "24,000 from the regional fund, with the decision on 3 July and the file number RF-26-0418. Use the time and don't wait for them. Until "
        "then, film only what can't be repeated, such as the spring flood. Many funds don't pay for anything shot before they decide, so ask "
        "in writing whether that applies to preparation too.",
        ("detail", "The file number at the fund is RF-26-0418", [["0418"]], "What is the file number of my application to the film fund?")),
    say("money", "The Wendlin foundation gives 6,000, but only if the film is shown in the village first.",
        "6,000 from the Wendlin foundation, with the first showing in the village. That isn't a condition, it's a good idea: they should see it "
        "before a festival does. Check whether a showing in the village costs you the premiere at a festival. Usually a private one with "
        "invited guests doesn't. Call it that in the agreement.",
        ("decision", "First showing in the village, for the Wendlin foundation", [["Wendlin"], ["village"]],
         "Which foundation supports the film, and where does it have to be shown first?")),
    say("people", "Who should I interview besides Hinnerk?",
        "Fewer than you think. His wife, if there is one. Somebody who crosses every day and will miss him. Somebody who wanted the bridge. A "
        "child. And one person who knows the river as a science. Five voices in 60 minutes is plenty. Meet each of them once without a camera "
        "and listen for the person who contradicts Hinnerk. That's the one who makes the film true."),
    say("people", "The engineer of the bridge, Dr. Safiye Aydin, agreed. She's funny, and she grew up beside the river.",
        "Dr. Safiye Aydin, then. An engineer who loves the river and ends the ferry: she could carry a quarter of the film. Don't interview her in "
        "an office. Go up on the unfinished bridge with her and let her look down at him. And ask her when she last took the ferry. If they "
        "know each other, say nothing and film them meeting.",
        ("decision", "The bridge engineer Dr. Safiye Aydin takes part", [["Aydin"]], "Who speaks in my film for the side of the bridge?")),
    say("people", "Hinnerk's wife Alma doesn't want to be filmed. Only her voice.",
        "Then only her voice. It's her right, and it's strong: a voice in the kitchen while we see his empty chair, or the river. Record her "
        "without a camera in the room, so she can trust it. Write down what you promised and give her a copy. Let her hear the part with her "
        "before anybody else does.",
        ("decision", "Alma is only heard, not seen", [["voice", "heard", "audio", "sound only"]], "What did we agree with Hinnerk's wife?")),
    say("releases", "Do I need signed papers from everyone?",
        "From everybody who speaks or can be recognised for longer than a moment, yes. One page: the name, the film, where it may be shown, and "
        "that it's for no money. Have it signed before the camera runs. People on the ferry who are only passing get a sign at the landing "
        "that says you're filming today. For children you need both parents. Keep photos of all the papers."),
    say("releases", "The parents of the boy, Kjell, haven't signed yet. The father is at sea until June.",
        "So that's open: the signature of Kjell's father, who's at sea until June. You can film the boy now, at your own risk, but don't build the "
        "opening on him until you have it. Ask the mother whether he can sign by mail with a photo of the page. Many ships have a connection "
        "in the evening.",
        ("open", "Kjell's father has to sign the release", [["Kjell", "father"]], "Whose signature do I still need for the film?")),
    say("sound", "The wind on the ferry ruins everything. What do I do?",
        "Put the microphone where the wind isn't: under his jacket, with a small fur cover, and a second one low on the deck behind the rail. "
        "Record the engine alone for five minutes, and the water, and the chain. You can build a crossing from these in the edit. And talk with "
        "him about the important things in the cabin with the engine off. A quiet river is worth a hundred filters."),
    say("sound", "Jonte does the sound. He wants 180 a day, and I have him for eleven days.",
        "Jonte for eleven days at 180, which makes 1,980. Spend him carefully: the last week of October in full, the interviews, and one day only "
        "for sounds. Give him the list of days now, since good sound people are booked. On all the other days you do it alone with the "
        "wireless one. He should name the files the same way you do.",
        ("detail", "Jonte costs 180 a day", [["180"]], "What does the sound man cost per day?")),
    say("house", "Other thing. We're buying a house, my wife and I. Built in 1928, needs work. What do we check?",
        "Four things cost real money: the roof, the damp in the cellar, the pipes, and the electrics. Take a surveyor for about 600 and go in with "
        "him, don't just read the report. Ask the seller what was done and when, with bills. Go there in the rain. And look at the street on a "
        "Tuesday evening. You can repair a house, but not the neighbours."),
    say("house", "The surveyor, Mr. Tamm, found old lead pipes. The rest is fine. He guesses 9,000 for new ones.",
        "Lead pipes, about 9,000. That's a clear reason to pay less, so take his page to the seller and ask for the full sum off the price. Until "
        "they're replaced, let the water run in the morning, and don't use it for a baby's food. Do it before you move in, because every wall "
        "with a pipe gets opened. Get two offers, since his number is a guess.",
        ("detail", "The surveyor found lead pipes", [["lead"]], "What did the surveyor find wrong with the house?")),
    say("house", "They came down by 7,000. We said yes: 286,000. Notary on 12 June.",
        "286,000, with the notary on 12 June. Read the draft at least a week before and write your questions in the margin. Check that it names "
        "what stays: the kitchen, the stove, the wood in the shed. Tell the bank the date today, because they need the final paper first. And "
        "don't give notice on your flat before both of you have signed.",
        ("decision", "The house for 286,000, notary on 12 June", [["286"], ["12 June", "June 12", "12th of June"]],
         "What do we pay for the house, and when do we sign?")),
    say("house", "My wife wants to keep the old kitchen, I want to tear it out. Who is right?",
        "Neither, yet. Live with it for half a year. You'll find out which corner is dark and where you really stand. A kitchen from the seventies "
        "with good wood can be painted for 200, and a new one costs 12,000 that you'll need for the pipes. So she's right for now, and you may "
        "be right in the spring. Take out the wall cupboards first. It changes a room more than anything else."),
    say("edit", "I have 40 hours of footage already. How do I not drown?",
        "Watch everything once, within a week of shooting it, and write one line for each clip: what happens, and one star if you felt something. "
        "Only those with a star go on the first timeline. You'll have about three hours. Then build scenes and not an order. Print a card for "
        "every scene and put them on the wall. The film is made on the wall, and the computer only does what the wall says."),
    say("edit", "Rough cut by 15 January, with Paulina as the editor. She'll take it from there.",
        "A rough cut by 15 January, and then Paulina. Agree with her on the software and the folder names now. Give her the starred clips, the "
        "cards, and one page about what the film is, and then stay away for two weeks. She sees it for the first time, as an audience does, and "
        "you can only use that once. Book her for a fixed number of days.",
        ("decision", "Rough cut by 15 January, Paulina edits", [["Paulina"], ["15"]],
         "Who edits my film, and when does the rough cut have to be ready?")),
    say("edit", "Backup: I have everything on one disk. I know.",
        "Do this today, before anything else. Three copies, on two kinds of storage, with one in another building. For 40 hours in 4K you need about "
        "4 TB. Buy two disks of 8 TB from different makers. One is beside you, and one lives at a friend's and is swapped every second Sunday. "
        "Let the computer check the copies and don't trust the window that says 'done'."),
    say("edit", "Done. The second disk is with my neighbour Ferdi, in his piano.",
        "The second disk is at Ferdi's, in the piano. An odd place and a good one, because nobody steals a piano. Put a label on it with your "
        "number, in case Ferdi sells it. Swap the disks every second Sunday and write the date on a piece of tape. If you miss it twice, it "
        "isn't a backup any more, it's a memory.",
        ("detail", "The backup disk is in Ferdi's piano", [["piano"]], "Where exactly is my backup disk?")),
    say("music", "Do I need music? I'm afraid of kitsch.",
        "Less than you think. The engine has a rhythm, and so does the chain. Use music in three places at most: the opening, the turn, and after "
        "the end. One instrument that belongs to the place. Don't use anything you find in a library under 'melancholy'. And decide on it late, "
        "because music makes a weak scene feel finished, and then you stop working on it."),
    say("music", "A woman in the village plays the concertina, Merle Janssen. She'd do it for a case of wine.",
        "Merle Janssen on the concertina, for a case of wine. Pay her properly anyway, or at least put it in writing with the right to use the "
        "music, or you'll have a problem when a broadcaster asks. Record her in the boathouse and not in a studio. Let her play one tune in "
        "four speeds. You'll need the slow one for the last minute.",
        ("decision", "Merle Janssen plays the concertina", [["Merle", "Janssen"], ["concertina"]],
         "Who makes the music for the film, and on which instrument?")),
    say("health", "My back hurts from the camera. Every evening. What helps?",
        "Carry it differently before you treat it. A belt that puts the weight on the hips, the camera close to your chest, and change sides every "
        "twenty minutes. In the evening, lie on the floor with your lower legs on a chair for ten minutes. Swim, if there's a pool. If it goes "
        "down into the leg or a foot falls asleep, see a doctor and stop filming."),
    say("health", "The doctor says no more than 6 kilos for the next four weeks. MRI on 22 April.",
        "At most 6 kilos for four weeks, and the MRI on 22 April. Your camera with the big lens is about 3, so leave the tripod to somebody else. "
        "Plan interviews in those weeks and nothing by hand. Ask for the pictures on a disk afterwards, since the next doctor will want them. "
        "And tell Hinnerk. He carries things for people all day long.",
        ("detail", "I may carry at most 6 kilos", [["6", "six"]], "How much weight may I carry for the moment?")),
    say("festival", "Where should I send it when it's done?",
        "Choose one festival for the premiere and build the calendar backwards from it. For a quiet film about work and a river, a documentary "
        "festival of middling size is better than a big one where it's lost. Look at what they showed in the last three years. Then two abroad. "
        "Entry costs 30 to 60 each, so eight is enough. Keep the television rights open until after the premiere."),
    say("festival", "First choice is the festival in Kasselburg. Deadline is 1 March, they want at most 65 minutes.",
        "Kasselburg first, with the deadline on 1 March and at most 65 minutes. With the rough cut in January, that leaves Paulina six weeks, which "
        "is tight. Ask whether they accept a version without the final sound and colour. Most do, if it says so at the start. Prepare the text, "
        "three pictures, and your photo in February, not on the last night.",
        ("decision", "Kasselburg first, deadline 1 March", [["Kasselburg"], ["March"]],
         "Which festival is our first choice, and in which month is its deadline?")),
    say("boat", "Can I film from a drone above the ferry?",
        "With the small class of drone, yes, if you're registered, keep away from people, and nothing in the area forbids it. Rivers used by ships "
        "often have their own rule, so ask the waterway office. And ask yourself what it's for. One shot from above, at the very end, when the "
        "ferry doesn't come back, says more than ten in the middle."),
    say("boat", "The waterway office hasn't replied about the drone.",
        "Open: the waterway office's answer about the drone. Telephone them and ask for the person responsible for that stretch of the river. Give "
        "them a date, a height, and a time of day, because a precise question gets an answer. If it's a no, ask Dr. Aydin whether you can film "
        "from the bridge. It's nearly the same picture, and it belongs to the story.",
        ("open", "The waterway office has to answer about the drone", [["drone", "waterway"]], "Which office's answer am I still waiting for?")),
    say("daughter", "My daughter Ronja starts school in August. She's afraid. Any ideas?",
        "Walk the way with her three times before, once at the real hour. Find one child she'll know there, and let them play together twice. Let "
        "her pack the bag herself, and say what will happen in the first hour, step by step. Don't say it'll be great, say what you'll be doing "
        "while she's there. And be on time to pick her up in the first week. That's what the fear is about."),
    say("daughter", "Her best friend Tabea is in the same class! Teacher is Mr. Brandvold.",
        "With Tabea in the class, half of the fear is gone. Ask Mr. Brandvold whether the two may sit near each other for the first weeks, and not "
        "for the whole year. Invite another child or two before August as well, so she doesn't have only one. And don't film the first day. Be "
        "there with empty hands.",
        ("detail", "Ronja's teacher is Mr. Brandvold", [["Brandvold"]], "What is the name of my daughter's teacher?")),
    say("daughter", "She wants a green schoolbag with an otter. It has to be exactly that one.",
        "Then find the otter. It's the one thing about school that she's chosen herself, so it's worth an hour of searching. Check the weight, not "
        "more than 1.2 kilos empty, and whether it sits high on her back. If it's sold out, look for a plain green one and have an otter sewn on. "
        "Give it to her two weeks before, so that it's already hers.",
        ("open", "Find the green schoolbag with the otter", [["otter", "bag"]], "What do I still have to find for my daughter?")),
    say("winter", "It's going to freeze next week. Hinnerk says the ferry might stop. Worth going?",
        "Go. Ice on the river is the picture nobody can plan. Take the rain cover, chemical hand warmers for the batteries, and shoes with a real "
        "sole. Keep the spare batteries under your shirt. When you go inside, leave the camera in its closed bag for an hour, or the lens fogs. "
        "Film him waiting. A ferryman who can't go is the whole film in one shot."),
    say("winter", "I got it. He broke the ice with an oar for 40 minutes and said: 'She lets me when she wants.'",
        "That's your turning point, and maybe the last line. 'She lets me when she wants.' Put three stars on it. Write down the day, the lens, and "
        "the light, in case you need something that matches. And don't ask him to say it again, ever. If the sound is bad, use it with a "
        "subtitle. People forgive that for such a sentence.",
        ("detail", "Hinnerk said: 'She lets me when she wants.'", [["lets me"]], "What did Hinnerk say while he was breaking the ice?")),
    say("law", "Can the ferry company forbid me to film?",
        "On the boat, yes. It's their property, so you need permission in writing. On the public bank, no. Ask the company early and offer something: "
        "footage for their archive, a mention at the end. Don't promise that they may look at the film first. If they insist on that, offer to "
        "let them check facts, and only facts."),
    say("law", "They signed. We may film on board until 30 November, and they get ten minutes for their archive.",
        "Permission on board until 30 November, and ten minutes for the archive. So you also have a month after the last crossing, for the empty "
        "boat. Use it: the boat being cleaned, the rope being coiled, the name being painted over. Choose the ten minutes at the end, not now, and "
        "write on them that they're not for advertising.",
        ("decision", "Filming on board allowed until 30 November", [["30 November", "November 30", "30th of November", "end of November"]],
         "Until when may we film on board the ferry?")),
    say("shed", "Our future house has a shed. Could it be an editing room?",
        "Yes, if it's dry. Look at the floor after rain. You need power with its own fuse, a heater that doesn't roar, insulation, and a window you "
        "can darken. About 3,000 if you do it yourselves. Put felt on two walls against the echo. And run a cable from the house for the data, "
        "since radio through brick from 1928 is a daily annoyance."),
    say("shed", "Floor is dry. We do it in September, and I paint it dark grey.",
        "September, in dark grey. Neutral grey is right for judging colours, so take one without blue in it, and make it matt. Lay the cables before "
        "the insulation, with two spare pipes for later. Measure your table first. Everyone builds the room and then finds that the table doesn't "
        "go around the corner.",
        ("decision", "The shed becomes an editing room in September, dark grey", [["grey", "gray"]], "In what colour do I paint the editing room?")),
]

FILM_ROUTINE = routine({
    "mail": ("inbox", ["What's in my mail?", "Mail again?", "Anything new in the inbox?", "Check my mail, please."],
             "search_files", {"query": "inbox"}, "Inbox", 20,
             mail("Invoice|Newsletter|Rental|Re: footage|House|Screening|Accounts|Film group",
                  "Thanks, got it.|Could we move this to next week?|Please find it attached.|See you on Friday.|Just a short reminder.|"
                  "I'll call you tomorrow.")),
    "clips": ("clips", ["Show me the new clips. clips.csv", "The clip list again?", "What did I log this week?", "Clips, please."],
              "file_read", {"path": "clips.csv"}, "row, clip, length s, subject, stars, sound", 34,
              table("A014|A015|B002|B007|C021|C022", (6, 340), "crossing|landing|engine|fog|passengers|ropes|sky", (0, 2), "good|wind|good|none")),
    "river": ("river", ["What's the water level?", "River level again?", "Level of the Tamsel, please.", "Water level?"],
              "search_and_extract", {"query": "Tamsel water level Loosdorf"}, "row, level cm, change cm, flow m3/s, water temperature", 38,
              table((180, 420), (-22, 24), (190, 760), (2, 19))),
    "budget": ("budget", ["Where am I with the film budget? budget.csv", "Budget again?", "The budget list, please.", "Film costs so far?"],
               "file_read", {"path": "budget.csv"}, "row, item, amount, paid by, receipt", 36,
               table("fuel|batteries|cards|lunch|train|rental lens|disk|printing|parking", (6, 420), "me|fund|foundation", "yes|yes|missing")),
    "todo": ("todo", ["What's on the list?", "My list again?", "Read me the to-do list.", "To-do list?"],
             "file_read", {"path": "todo.txt"}, "row, task, for, state", 36,
             table("charge batteries|call the bank|label disks|write to Hinnerk|order cards|scan receipts|measure the shed|book the train",
                   "film|house|home|taxes", "open|done|done|half done")),
}, *weave([
    ("mail", "10:44 Loosdorf museum | Old pictures | We have 14 glass plates of the ferry from 1911. You can scan them, ask for Mrs. Quast.",
     "A treasure: the museum in Loosdorf has 14 glass plates of the ferry from 1911, and you may scan them. Ask for Mrs. Quast. That could be your "
     "opening. The rest can wait.",
     ("detail", "The museum has glass plates from 1911", [["1911"]], "From which year are the museum's old pictures of the ferry?")),
    ("clips", None, "Mostly crossings. The fog ones have the best light, and the sound is usable on about half of them."),
    ("river", None, "Falling slowly after the flood. At this level he can land at both ends without a plank."),
    ("budget", None, "Under the plan. The missing receipts are all small, but there are a lot of them."),
    ("todo", None, "The house takes up half the list. The film part is in good shape."),
    ("clips", "11, B007, 212, Hinnerk talks about his brother Eggert who drowned in 1974, 2, good",
     "One is different from the rest: in B007 Hinnerk talks about his brother Eggert, who drowned in 1974. Three and a half minutes, with good "
     "sound. Don't use it before you've asked him whether you may.",
     ("detail", "Hinnerk's brother was called Eggert", [["Eggert"]], "What was the name of Hinnerk's brother, who drowned?")),
    ("mail", None, "Two invoices and a newsletter. The rental shop has your lens ready."),
    ("river", "18, 431, 38, 802, 4, ferry closed above 425 cm",
     "High this week: 431 at the peak, and the ferry has to stop above 425. Go now if you want the river when it's angry, but stay on the bank.",
     ("detail", "The ferry stops when the level is above 425 cm", [["425"]], "Above which water level does the ferry have to stop?")),
    ("budget", None, "Fuel is the largest item by now. Two trips on one day would save more than any cheaper hotel."),
    ("clips", None, "Quiet week. The rope shots will help you to join scenes later."),
    ("mail", "16:03 Tax office | Your request | Your new tax number for freelance work is 47/318/02955. Use it on all invoices from now on.",
     "One to keep: your tax number for freelance work is 47/318/02955. Put it into your invoice template today. Everything else is small.",
     ("detail", "The tax number is 47/318/02955", [["02955"]], "What is my tax number for freelance work?")),
    ("todo", "13, give back Volker's underwater housing, film, open - he needs it before his holiday",
     "Only one has somebody waiting: Volker wants his underwater housing back before his holiday. Take it with you on the next trip.",
     ("open", "Give Volker's underwater housing back", [["housing", "underwater"]], "What do I still have to give back to Volker?")),
    ("river", None, "Back to normal, and warmer. The swimmers will be in your pictures from now on."),
    ("budget", "21, rental lens 70-200, 390, me, yes - shop lowered it to 260 because of a scratch, refund due",
     "In your favour: the rental shop lowered the lens from 390 to 260 because of a scratch, so 130 should come back to you. Check the account "
     "next week."),
    ("mail", None, "Only routine. Two people thank you, and the bank confirms the appointment."),
    ("clips", None, "The passengers are getting used to you, and it shows. Nobody looks into the lens any more."),
    ("todo", None, "Eight done since the last time. Scan the receipts before the pile falls over."),
    ("river", None, "Low, and still falling. If it goes under 190, the landing on the east side gets muddy."),
    ("clips", "7, C022, 95, Alma sings while washing up, window open, 2, good - she doesn't know",
     "A delicate one: in C022 we hear Alma singing through the window, and she doesn't know. It's beautiful, and you need to ask her before you "
     "even save it with a star.",
     ("open", "Ask Alma about the recording of her singing", [["Alma", "sing"]], "Whom do I have to ask about a recording that was made without her knowing?")),
    ("mail", "09:25 Television, culture desk | Hol över | We'd like to see 5 minutes before 20 September. Contact: Ms. Rautenberg.",
     "This one matters: the culture desk at the television station would like to see five minutes before 20 September. The contact is Ms. "
     "Rautenberg. Cut the ice, the engine, and Dr. Aydin on the bridge, and nothing else.",
     ("detail", "Ms. Rautenberg at the television station wants to see five minutes", [["Rautenberg"]],
      "Who at the television station wants to see a part of the film?")),
    ("budget", None, "The foundation's part is used up, and the fund's isn't. Book the next hotel on the fund."),
], [
    ("todo", None, "Short today. The bank call is the only one with a fixed hour."),
    ("river", None, "No change in a week. Good for planning, and dull for the camera."),
    ("mail", "12:37 Boatyard Krull | The ferry | After November the boat goes to a buyer in Sweden. Loading is on 7 December at 6 in the morning.",
     "Your real ending may be here: the boatyard says the ferry goes to a buyer in Sweden, and it's loaded on 7 December at six in the morning. "
     "Be there, with Jonte.",
     ("detail", "The ferry goes to Sweden", [["Sweden", "Swedish"]], "To which country is the ferry being sold?")),
    ("clips", None, "Good material from the bridge. The height makes the ferry look like a toy, which is the point."),
    ("budget", None, "About two thirds is spent, and about two thirds is filmed. That fits."),
    ("todo", "9, renew passport, home, open - expires on 19 February, office needs six weeks",
     "One with a deadline that you can't see from the title: your passport expires on 19 February, and the office needs six weeks. Do it before "
     "Christmas.",
     ("detail", "The passport expires on 19 February", [["February", "Feb"]], "In which month does my passport expire?")),
    ("river", None, "Rising a little, after rain in the hills. Nothing that stops him."),
    ("mail", None, "The museum confirms the scans, and the notary's office sends a parking plan."),
    ("clips", "28, A015, 64, landing at dusk, 2, good - lens cap reflection top left, crop to 90 percent",
     "The dusk landing in A015 is the best of the week. There's a reflection at the top left, so crop it to 90 percent. In 4K nobody will see "
     "that."),
    ("budget", None, "All receipts are there, for the first time. Send them before that changes."),
    ("todo", None, "Nothing urgent. Most of it belongs to the house now."),
    ("river", None, "Average for the season, with small steps up and down."),
    ("mail", None, "Friends asking when they can see it. Nothing you have to answer today."),
    ("clips", None, "Few clips, but long ones. You're waiting longer before you stop, and that's progress."),
    ("budget", None, "Nothing new apart from parking."),
    ("river", None, "Cold and steady. You could see the first ice at the edges in two weeks."),
    ("todo", None, "Five left, and three of those are for the taxes."),
    ("mail", None, "Quiet. One offer for colour grading that's far too expensive."),
    ("clips", None, "Everything is logged, and the names are consistent. Paulina will thank you."),
    ("budget", None, "Done, apart from the last hotel bill."),
    ("river", "25, 362, 9, 611, 5, night traffic light on the bridge switched on for testing",
     "Calm. One thing for you: the lights on the bridge are being tested at night. That's a picture you only get once, the ferry in the dark with "
     "the new lights above it."),
    ("mail", "18:20 Fredrik Aas | Buyer of the ferry | I plan to run her on a lake as a cafe. You may film the first summer, if you like.",
     "The buyer wrote himself: Fredrik Aas wants to turn the ferry into a cafe on a lake, and you may film the first summer. It's a second film, or "
     "the last minute of this one.",
     ("detail", "The buyer wants to turn the ferry into a cafe", [["cafe", "café", "coffee"]], "What does the buyer want to do with the ferry?")),
    ("clips", None, "All from the bridge again. Choose three and be strict with yourself."),
    ("todo", None, "The taxes are done. The list looks empty without them."),
    ("budget", "16, hotel Zum Anker, 88, foundation, missing - ask for Dörte, she writes the bills by hand",
     "One receipt is still missing, from the hotel Zum Anker. Ask for Dörte, because she writes the bills by hand and can do it again.",
     ("open", "Get the missing receipt from the hotel Zum Anker", [["receipt", "bill"], ["Anker", "Dörte", "hotel"]],
      "Which piece of paper is still missing for the film's accounts?")),
    ("mail", None, "The film group moved its meeting, and somebody is selling a tripod. You have one."),
    ("river", None, "Slowly up, as it does in every November. Nothing that would stop a boat."),
    ("clips", None, "The empty boat, mostly. Leave those long, because the silence in them is the point."),
    ("todo", None, "Four things for the house, and one for you: sleep."),
    ("budget", None, "Balanced. You're 140 under, which is a rounding error and a small wonder."),
    ("mail", None, "One reply from the bank and two invitations. Say yes to one of them."),
    ("river", None, "Two degrees in the water. Ice at the edges, but none in the middle."),
    ("clips", None, "Only twelve clips, and all of them are named. You could stop here."),
    ("todo", None, "Everything for the film is ticked off. Close the list and start a new one for the edit."),
]))

CONVERSATIONS = [
    {"name": "class-trip", "window": 32768, "tags": ["multi-topic", "set3"], "exchanges": weave(TRIP, TRIP_ROUTINE),
     "absent": ["What is the phone number of the clinic near the hostel?"]},
    {"name": "practice-german", "window": 32768, "tags": ["multi-topic", "set3", "lang:de"], "exchanges": weave(PRAXIS, PRAXIS_ROUTINE),
     "absent": ["Wie heißt der Hund von Frau Wieser?"]},
    {"name": "ferry-film", "window": 131072, "tags": ["multi-topic", "set3"], "exchanges": weave(FILM, FILM_ROUTINE),
     "absent": ["What did the drone cost?"]},
]
