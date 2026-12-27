"""Fold recall set 1. Written before any run of it. See build_fold_recall_cases.py."""

from fold_recall_text import mail, pages, pick, routine, rows, say, table, weave

BAKERY = [
    say("oven", "The deck oven at the bakery is dying. Repair it again or lease a new one?",
        "Lease, unless the repair comes with a guarantee. You've described two breakdowns this winter, and every lost morning "
        "costs you more than a month of lease. Before you decide, get three numbers: the monthly rate, who pays for call-outs, "
        "and what happens at the end of the term. A lease that includes service and a loan oven during repairs is worth paying "
        "a little more for. Also measure the back door, because deck ovens often arrive in one piece."),
    say("oven", "Back door is 94 cm wide. The repair man wants 2,180 for a new control board and gives no guarantee.",
        "Then the repair is poor value: 2,180 with no guarantee on an oven that has other old parts. With a 94 cm door you need "
        "a model that splits into modules, or one under about 90 cm deep. Most three-deck ovens come apart, but ask the dealer "
        "to put the largest single piece in writing. I'd stop the repair and compare leases.",
        ("detail", "The back door is 94 cm wide", [["94"]], "How wide is the back door at the bakery?")),
    say("rota", "Different thing. I have four people and I need the counter covered from 6:30 to 18:00, six days. How do I split it?",
        "That's 69 counter hours a week, so with four people it's about 17 hours each before baking and cleaning. Use two shifts "
        "that overlap at the lunch rush: 6:30 to 12:45 and 11:45 to 18:00. Give everyone the same two days each week where you "
        "can, since people forgive an early start more easily than a changing one. Rotate only the Saturday."),
    say("rota", "Ruben can't do mornings on Wednesday and Friday because of his course. Imke wants no Saturdays.",
        "Both fit. Put Ruben on the late shift on Wednesday and Friday. If Imke never works Saturdays, the other three share "
        "them, so each does one in three. I'd say that openly to the team and give Imke the Monday opening in return, because it "
        "is the shift nobody else asks for. That way it looks like a trade and not a favour.",
        ("detail", "Ruben can't do Wednesday and Friday mornings", [["Wednesday"], ["Friday"]],
         "On which mornings is Ruben unavailable?")),
    say("flour", "Our flour price went up again. Can you see what the last deliveries cost? They're in deliveries.csv.",
        "The price per 25 kg sack rose from about 17 to a little over 21 in the period. The jump came in one step in the spring "
        "and it hasn't come back down. One delivery stands out: it was short by six sacks and I don't see a credit for it. That "
        "is worth a phone call before you talk about prices, because it gives you a reason to open the conversation.",
        ("detail", "Delivery note 5583 was short six sacks", [["5583"]],
         "What was the number of the flour delivery that came up short?"),
        tools=[("file_read", {"path": "deliveries.csv"}, rows("note,date,item,sacks,price_per_sack,driver,remark", 46,
            lambda r, i: f"{5560 + i},2026-{1 + i // 6:02d}-{1 + (i * 5) % 28:02d},{pick(r, 'wheat 550|wheat 1050|rye 1150|spelt 630')},"
                         f"{r.randint(12, 30)},{17 + i // 12 + r.randint(0, 9) / 10:.2f},{pick(r, 'Maas|Hovi|Lund|Petit')},"
                         f"{pick(r, 'ok|ok|ok|left at side door|one bag torn|late')}", 11,
            {23: "5583,2026-04-17,wheat 550,24,19.60,Lund,six sacks missing - signed under protest - no credit yet"}))]),
    say("flour", "I talked to them. No discount. The mill in Ostrow offers 18.40 a sack if I take two pallets at a time.",
        "Two pallets is about 80 sacks, so check three things: whether you have a dry place for them, whether you use them within "
        "about ten weeks, and how the flour behaves. 18.40 against 21 saves around 200 per order. Ask Ostrow for four test sacks "
        "first. A different mill means a different water uptake, and your baguette will show it before anything else does."),
    say("flour", "Test sacks were good, just 2% more water. We switch to Ostrow from the first of June.",
        "Good, Ostrow from 1 June, with 2% more water in the doughs. Write the new water figure on the recipe cards now, not in "
        "June, and mark which cards have been changed. Use up the old sacks in the sourdough, where a small difference matters "
        "least. And tell the old supplier in writing, so that no standing order keeps running.",
        ("decision", "Switch to the Ostrow mill from 1 June with 2% more water", [["Ostrow"], ["June"]],
         "Which mill did we decide on for the flour, and from when?")),
    say("wedding", "I have a wedding cake order for 14 June, 110 guests. She wants four tiers with fresh flowers.",
        "For 110 guests, four round tiers of 30, 24, 18, and 12 cm give roughly 120 dessert portions. Fresh flowers need a barrier: "
        "wrap the stems and never push them straight into the cake, and ask the florist for unsprayed ones. In mid June the "
        "weather decides the filling, so I'd avoid whipped cream and choose a buttercream that holds at 25 degrees. Agree on the "
        "delivery time and on who puts the flowers on."),
    say("wedding", "Her name is Philippa Drost. She's allergic to pistachio, so none of that anywhere near it. The venue is the Boathouse.",
        "Noted: Philippa Drost, the Boathouse, and no pistachio anywhere near the cake. Treat that as a production rule and not "
        "only a recipe rule. Bake her tiers first thing on a clean bench, before the pistachio pastries, and use fresh piping bags. "
        "Tell the Boathouse in writing too, because their kitchen may add something to the plate that you never see.",
        ("detail", "Philippa Drost is allergic to pistachio", [["pistachio"]], "What is the bride with the cake order allergic to?")),
    say("inspection", "The food inspector left a report. It's in inspection.txt. What do I have to do?",
        "Most of it is fine. Three points need work: the seal on the cold room door, the gap under the flour store door, and the "
        "missing temperature log for part of March. The seal has the shortest deadline. The log can't be repaired after the fact, "
        "so don't fill it in now. Start a clean one today and say when you started.",
        ("detail", "The cold room door seal must be replaced by 9 May", [["9 May", "May 9", "09 May"]],
         "By what date does the inspector want the cold room door seal replaced?"),
        tools=[("file_read", {"path": "inspection.txt"}, rows("Food hygiene inspection, report 26-1187", 34,
            lambda r, i: f"{i + 1}. {pick(r, 'Counter|Prep bench|Proofing room|Flour store|Sink area|Staff toilet|Display case|Mixer')}: "
                         f"{pick(r, 'surfaces clean and intact|no pests found|labels present and dated|hand wash station stocked')}; "
                         f"{pick(r, 'no action|satisfactory|advice given orally|check again at next visit')}.", 5,
            {17: "18. Cold room: door seal split at the lower hinge, 14 cm. Replace by 9 May and keep the invoice for the re-visit.",
             21: "22. Flour store: gap of about 2 cm under the door. Fit a brush strip before the re-visit.",
             28: "29. Records: cold room temperatures not logged 11 to 19 March."}))]),
    say("inspection", "Who should do the temperature log from now on? People forget.",
        "Give it to whoever opens, and tie it to something that already happens. The log hangs on the cold room door, and the opener "
        "writes the reading before taking out the butter. One reading at opening and one at closing is enough. If a reading is "
        "above 7 degrees, the same person writes what was done about it. A log with honest bad days convinces an inspector more "
        "than a perfect one."),
    say("inspection", "OK, the opener does it, twice a day. I still have to order the brush strip for the flour store door.",
        "Settled: the opener keeps the log, with one reading at opening and one at closing. Still to do: order the brush strip for "
        "the flour store door. Measure the door first and buy one a little longer, since these can be cut with a hacksaw. Choose "
        "nylon bristles and not felt, because felt holds flour and brings back the problem it was meant to solve.",
        ("open", "Order the brush strip for the flour store door", [["brush", "strip"]],
         "What do I still have to order because of the food inspection?")),
    say("oven", "I got two lease offers. Can you compare them? leases.txt",
        "Over five years Varga costs less in total, but Thermet includes call-outs and a loan oven. With your two breakdowns this "
        "winter, one call-out a year already closes the gap. The largest single piece is 88 cm for Thermet and 97 for Varga, so "
        "only Thermet fits through your back door without taking out the frame. That settles it for me.",
        ("detail", "Thermet's end-of-term purchase price is 1,350", [["1,350", "1350", "1.350"]],
         "In the oven lease offers, what would it cost to buy the Thermet oven at the end of the term?"),
        tools=[("file_read", {"path": "leases.txt"},
            "OFFER 1, Varga Baking Systems\nThree-deck electric, 60 months at 389 a month\nCall-outs: 145 each plus parts after year one\n"
            "Loan oven: no\nLargest single piece: 97 cm\nDelivery: 6 weeks\nEnd of term: return, or renew at 70%\nDeposit: two months\n\n"
            "OFFER 2, Thermet\nThree-deck electric with steam, 60 months at 428 a month\nCall-outs: included, within 24 hours\n"
            "Loan oven: yes, from day two\nLargest single piece: 88 cm\nDelivery: 9 weeks\nEnd of term: buy for 1,350 or return\n"
            "Deposit: none\nOld oven: removed at no cost")]),
    say("oven", "Thermet it is. Sign for 60 months.",
        "Thermet, 60 months at 428 a month. Before you sign, have them write in two points they only offered in words: the largest "
        "piece at 88 cm, and removal of the old oven at no cost. Delivery takes 9 weeks, so plan how you bridge that time. If the "
        "old oven fails in between, ask whether the loan oven is available before delivery. Many dealers agree if you ask early.",
        ("decision", "Lease the Thermet oven for 60 months", [["Thermet"], ["60", "five year", "5 year", "5-year"]],
         "Which oven offer did I take, and for how long?")),
    say("school", "Personal one. My daughter Noor has to choose between Latin and Spanish by the end of the month. She's 11.",
        "Ask Noor which one she'd still want to do on a bad day. Spanish gives quick rewards, because she can use it on holiday "
        "within a year. Latin suits children who like puzzles and rules, and it helps later with other languages and with "
        "grammar. The teacher matters more than the subject at 11. If the school lets her sit in on one lesson of each, that will "
        "tell you more than any argument."),
    say("school", "She sat in on both and picked Latin. The form goes to Mr. Aldous, not to the office.",
        "Latin, then, and it's her own choice, which helps on the days it gets hard. The form goes to Mr. Aldous and not to the "
        "office. Take a picture of it before she hands it in. For the first term, ten minutes of vocabulary a day works much better "
        "than an hour on Sunday, and she can do it at the bakery while you close.",
        ("decision", "Noor chose Latin", [["Latin"]], "Which language did my daughter pick at school?"),
        ("detail", "The form goes to Mr. Aldous", [["Aldous"]], "Who gets my daughter's school form?")),
    say("rota", "Show me what the rota looks like for the next weeks. It's in rota.csv.",
        "It holds together, with two gaps. On two days there's nobody on the late shift. Apart from that, the hours are close to "
        "even, and Imke has no Saturdays. I'd fill the gaps before you hang it up, since a rota with holes teaches people that it "
        "will change anyway.",
        ("detail", "Nobody is on the late shift on 21 May and 5 June", [["21 May", "May 21"]],
         "The rota had two days with nobody on the late shift. Which one was in May?"),
        tools=[("file_read", {"path": "rota.csv"}, rows("day,early,late,baking,note", 42,
            lambda r, i: f"{['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'][i % 6]} {[4 + i + i // 6, i + i // 6 - 27][i + i // 6 > 27]} "
                         f"{['May', 'June'][i + i // 6 > 27]},{pick(r, 'Imke|Saskia|Tomasz')},{pick(r, 'Ruben|Saskia|Tomasz')},"
                         f"{pick(r, 'me|Tomasz|me')},{pick(r, 'normal day|market day|large bread order|normal day|deep clean')}", 8,
            {15: "Thu 21 May,Imke,NOBODY,me,late shift open", 28: "Fri 5 June,Saskia,NOBODY,Tomasz,late shift open"}))]),
    say("rota", "Saskia takes both. And from now on the rota goes up four weeks ahead, not two.",
        "Good. Saskia covers both open days, and the rota goes up four weeks ahead from now on. Set one fixed day for it, such as "
        "the first Monday, so that nobody has to ask. After it's up, swaps happen between two people and you only confirm them. "
        "That takes you out of most of the messages you get in the evening now.",
        ("decision", "The rota goes up four weeks ahead", [["four", "4"]], "How far ahead do we put up the rota?")),
    say("wedding", "What should I charge for the wedding cake? Ingredients are around 140, and I think 16 hours of work.",
        "Count it properly: 140 for ingredients, 16 hours at 32 is 512, about 40 for delivery and boxes, and a share for the oven "
        "and the shop. That gives around 780 before profit. For 110 guests that is a little over 7 a portion, which is normal for "
        "a tiered cake with flowers. I'd quote 890 and say what it includes. Don't break out the hours, because people argue "
        "about hours and not about portions."),
    say("wedding", "I quoted 860 and she accepted. She pays 300 up front. Lemon and elderflower for all four tiers.",
        "860 agreed, with 300 up front, and lemon and elderflower in all four tiers. That flavour is good in June, and it's free of "
        "nuts. Send her a one-page confirmation with the date, the Boathouse, the flavour, the allergy, and the balance of 560 due "
        "a week before. If the deposit hasn't arrived by the middle of May, ask once and hold the date for a few days.",
        ("decision", "860 for a lemon and elderflower cake", [["860"], ["elderflower"]],
         "What price and flavour did I agree for the wedding cake?")),
    say("wedding", "The florist hasn't told me yet if the flowers are unsprayed.",
        "Then that's open: the florist has to confirm that the flowers are unsprayed. Ask for the names of the flowers in the same "
        "message, because some common ones, such as lily of the valley, are poisonous whether or not they've been sprayed. If you "
        "don't hear back a week before, plan for sugar flowers on the tiers that people eat and fresh ones only at the base.",
        ("open", "The florist has to confirm the flowers are unsprayed", [["florist"], ["unsprayed", "sprayed"]],
         "What am I still waiting to hear about for the wedding cake?")),
    say("market", "Should we take a stall at the Saturday market? 45 a day.",
        "At 45 a day you need about 30 extra loaves to cover the stall and one person for five hours. The real question is whether "
        "market customers are new ones or your own Saturday customers buying in another place. Try it for four Saturdays and count "
        "the shop's takings on the same days. Bring few things: two breads, one sweet, one savoury, and a card with your address."),
    say("market", "Let's try it, four Saturdays starting 9 May. Tomasz wants to do it.",
        "Four Saturdays from 9 May, with Tomasz on the stall. Let him choose what goes on the table, because he'll sell what he "
        "believes in. Count three things each time: loaves sold, takings, and what came back. Decide after the fourth Saturday and "
        "not after the first, since the first is always either lucky or wet.",
        ("decision", "Four trial Saturdays at the market from 9 May with Tomasz", [["Tomasz"], ["four", "4"]],
         "Who runs the market stall, and for how many Saturdays are we trying it?")),
    say("market", "Which stall place is good? I looked at the market site.",
        "Take one of the places near the fountain entrance. Most people come in there with empty bags. Avoid the end by the fish "
        "van, for the obvious reason, and any place without power if you want to keep the savoury things warm.",
        ("detail", "Stall 27 has power and is next to the fountain", [["27"]], "Which market stall number is next to the fountain and has power?"),
        tools=[("search_and_extract", {"query": "Saturday market stall plan"}, rows("Saturday market, free places", 26,
            lambda r, i: f"Stall {i + 12}: {r.randint(2, 4)} m, {pick(r, 'no power|no power|shared power')}, "
                         f"{pick(r, 'by the fish van|on the north row|by the bus stop|behind the church|middle row')}, "
                         f"{pick(r, 'sun until noon|shade all day|windy corner|sheltered')}.", 3,
            {15: "Stall 27: 3 m, own power socket, next to the fountain entrance, shade from eleven."}))]),
    say("staff", "Tomasz asked me for a raise. He earns 15.20 an hour and has been here three years.",
        "Three years with no trouble, and he now offers to run the market. That is a good moment to say yes to something. Look at "
        "what it would cost to replace him: weeks of training, and mistakes with the dough. One euro an hour costs you about 170 a "
        "month with charges. If you agree, tie it to what he already does and not to the stall, or the raise will hang on the "
        "trial."),
    say("staff", "I'll give him 16.40 from July.",
        "16.40 from July. Tell him yourself, in a quiet moment, and give the reason: three years, and the doughs he runs alone. Put "
        "it in writing the same day. Expect Saskia to hear about it within a week, so decide now what you'd say if she asks. "
        "The honest answer is usually about duties and not about time.",
        ("decision", "Tomasz gets 16.40 an hour from July", [["16.40", "16,40", "16.4"], ["July"]],
         "What did I decide about Tomasz's pay?")),
    say("shop", "The shop sign is faded. A painter wants 640, a printed one costs 290.",
        "Paint it, if the front of the shop is old wood. A painted sign lasts about ten years and can be touched up, and people "
        "photograph it. A printed one looks fine for four or five. The difference is 350 over ten years. Ask the painter for a "
        "sketch at real size on paper, and hang it up for a day before you agree to the lettering."),
    say("shop", "Painted then. Dark green with cream letters. She can start on 26 May.",
        "Painted, dark green with cream letters, starting 26 May. That contrast reads well from across the street. Ask whether she "
        "needs the ladder space on the pavement, since that may need a permit for the day. Keep the shop open. A painter at work "
        "in front of a bakery brings people in.",
        ("decision", "Painted sign, dark green with cream letters", [["green"], ["cream"]],
         "What colours did we choose for the shop sign?")),
    say("shop", "Is there a cheaper card reader than the one we have? We pay 1.9%.",
        "Yes. For a shop your size, 1.2 to 1.5% is normal, and some have no monthly fee. The thing to look at is how fast the money "
        "arrives, since a bakery buys ingredients every week. Two of these pay out the next day.",
        ("detail", "Kassello pays out at 07:00 the next morning at 1.29%", [["Kassello"]],
         "One of the card readers I looked at pays out at seven the next morning. What is it called?"),
        tools=[("web_search", {"query": "card reader small shop fees"}, rows("Card readers for small shops", 22,
            lambda r, i: pages(r, i, "Payleaf|Tillo|Zentpay|Kontor One|Swipely|Marktpay", "1.4% per payment|no monthly fee|29 for the "
                         "device|pays out in three days|1.7% without contract|works offline for an hour|prints receipts|12 month term"), 21,
            {12: "13. Kassello: 1.29% per payment, no monthly fee, device 39. Money is in the account at 07:00 the next morning, "
                 "weekends included. Needs a separate receipt printer."}))]),
    say("shop", "I'll think about the reader after the summer. Remind me when I ask what's left to do.",
        "Fine: the card reader waits until after the summer, and I'll list it when you ask what's left. Nothing is lost by waiting "
        "except about half a percent. Check your present contract for the notice period in the meantime, because some renew for a "
        "year without a word.",
        ("open", "Look at a new card reader after the summer", [["reader", "card"]],
         "Which shop purchase did I put off until after the summer?")),
    say("bread", "I want one new bread for summer. Something with less work than the sourdough.",
        "A potato bread. It keeps for three days, it forgives a warm bakery, and you can make the dough the evening before. Use "
        "about 25% cooked potato on the flour weight and hold back some water, since potatoes vary. It also uses the trimmings "
        "from your savoury pies. A focaccia is even less work, but it's best within hours, so what you don't sell by noon is lost."),
    say("bread", "Potato bread is a good idea. 750 grams, and we sell it at 4.60. First bake on Tuesday 12 May.",
        "Potato bread, 750 grams at 4.60, with the first bake on Tuesday 12 May. A Tuesday is right, since it's quiet enough to fix "
        "something. Cut one open on the counter for people to taste. Bake about fifteen in the first week, and write down when the "
        "last one goes. If it's gone by eleven three days running, raise the number and not the price.",
        ("decision", "Potato bread, 750 g at 4.60", [["potato"], ["4.60", "4,60", "4.6"]],
         "What is the new summer bread, and what does it cost?")),
    say("bread", "The rosemary in the test batch was too strong. I used 9 grams per kilo.",
        "Then halve it to 4 or 5 grams per kilo of flour, and chop it finer. Rosemary keeps growing in a dough that rests "
        "overnight, so what tastes right in the evening is too much in the morning. You can also put it only on the crust with a "
        "little oil and salt. That way the smell is there first, and the crumb stays mild.",
        ("detail", "The test batch had 9 grams of rosemary per kilo", [["9 g", "9g", "nine g"]],
         "How much rosemary per kilo was in the batch that came out too strong?")),
    say("van", "The van needs its inspection before the 30th of June. Can you keep that in mind?",
        "Yes: the van's inspection has to be done before 30 June. Book it for a Monday, when you have no deliveries. Look at the "
        "lights, the tyres, and the wiper blades yourself first, as those are the cheap reasons to fail. Avoid the week of the "
        "wedding cake, because you need the van on the 14th.",
        ("open", "The van's inspection before 30 June", [["inspection", "MOT"], ["30 June", "June 30", "30th"]],
         "What has to happen with the van, and by when?")),
    say("van", "Would an electric van make sense for us? We drive about 40 km a day.",
        "At 40 km a day, nearly any electric van does it on one charge every three or four days. The cost depends on whether you can "
        "charge at the bakery at night. The new oven will take most of your connection, so ask the electrician about both at once. "
        "I wouldn't change the van this year. The oven is already one large change, and the old van still runs."),
    say("rota", "One of the summer weeks we close. Which one is best?",
        "The second week of August. Schools are out, your office customers are away, and flour keeps badly in the heat anyway. "
        "Avoid the week right after the market trial or right before school starts, since both are good weeks. Tell customers three "
        "weeks ahead with a sign at the till, and freeze nothing. Come back with everything fresh."),
    say("rota", "We close from 10 to 16 August then.",
        "Closed from 10 to 16 August. Put it on the rota now, so that nobody books other holidays around it. Tell the Ostrow mill "
        "and your dairy, cancel the bread for the café that week, and plan the deep clean for the last afternoon. Leave one person "
        "with a key who waters the plants and looks at the cold room every other day.",
        ("decision", "Closed 10 to 16 August", [["10 to 16", "10–16", "10-16", "10 August", "August 10", "10th"], ["16"]], "When do we close in the summer?")),
    say("shop", "How do I answer this review? 'Lovely bread but the young man was rude and they were out of rye by ten.'",
        "Short, and without defending yourself: 'Thank you for the kind words about the bread. I'm sorry about how you were served, "
        "and I've talked with the team. Rye sells out early on Fridays, so call us and we'll put one aside.' Then do talk with "
        "Ruben, privately, and ask what happened first. One review isn't a pattern, but the rye may be. Bake five more on Fridays "
        "and see."),
    say("bread", "Good. How do I write the sign for the potato bread?",
        "Keep it to three lines: 'Potato bread. Soft, stays fresh for three days. 750 g.' The words that sell are 'stays fresh', "
        "since people buy it for two days at once. Leave out the percentage of potato, which nobody asks about. If you keep the "
        "rosemary on the crust, say so, because some people avoid it. Put the price on the shelf and not on the sign, so you can "
        "change it."),
    say("staff", "Ruben says the customer was the rude one. What now?",
        "Believe him enough to listen and not enough to argue with the customer. Ask what he'd do differently, and agree on one "
        "sentence he can use when someone is unpleasant, such as 'let me get a colleague'. Leave the answer to the review as it "
        "is. He needs to know that you're on his side, and that the counter still has to be calm. Then let it go."),
    say("market", "What do I need for the first market day? Make me a short list.",
        "Table, cloth, and the canopy with weights. Cash box with 80 in small change. Bread knife, board, and tongs. Paper bags in "
        "two sizes. Price signs you can read from two metres. A box for tastings, with a lid. Hand gel and a bin. Extension lead, if "
        "the place has power. The address cards. A flask of coffee for whoever stands there, since that's the thing everybody "
        "forgets."),
]

LYON = [
    say("flat", "We're moving to Lyon in August, my partner Joris, our son Mael and me. Which areas should we look at with a budget of 1,450 a month?",
        "For three people at 1,450, look at Monplaisir, Villeurbanne near Gratte-Ciel, and the upper part of Croix-Rousse. "
        "Monplaisir is flat, calm, and has a metro. Gratte-Ciel gives you more space for the money. Croix-Rousse has the market and "
        "the views, but also the hill, which matters with shopping and a child. The Presqu'île is beautiful, loud, and too small at "
        "that price. Visit on a weekday morning, because that's when you'll notice schools and traffic."),
    say("flat", "Regarde les annonces que j'ai gardées, s'il te plaît : annonces.txt",
        "Deux annonces sortent du lot. Celle de la rue Feuillat a trois vraies pièces, un balcon et une école à 300 mètres. Celle du "
        "cours Émile-Zola est plus grande, mais au cinquième sans ascenseur. Les autres dépassent le budget une fois les charges "
        "ajoutées, ou n'ont qu'une chambre. Je commencerais par la rue Feuillat et je demanderais le montant du chauffage de l'hiver "
        "dernier.",
        ("detail", "Le code d'entrée de la rue Feuillat est 27B40", [["27B40"]],
         "Quel est le code d'entrée de l'immeuble rue Feuillat ?"),
        tools=[("file_read", {"path": "annonces.txt"}, rows("Annonces gardées", 30,
            lambda r, i: f"{i + 1}. {pick(r, 'Rue Garibaldi|Avenue Lacassagne|Rue Paul-Bert|Grande rue de la Guillotière|Rue Dedieu|Montée Saint-Sébastien')} "
                         f"{r.randint(3, 180)} : {r.randint(38, 74)} m², {pick(r, 'deux pièces|trois pièces|studio et alcôve')}, "
                         f"{r.randint(1180, 1720)} € charges comprises, {pick(r, 'ascenseur|sans ascenseur|parking en option|cave')}, "
                         f"{pick(r, 'libre en août|libre en juillet|libre en septembre')}.", 31,
            {11: "12. Rue Feuillat 64 : 67 m², trois pièces, balcon, 1 395 € charges comprises, troisième étage avec ascenseur, libre "
                 "le 1er août. Visites le jeudi, code d'entrée 27B40, demander Mme Perrachon.",
             19: "20. Cours Émile-Zola 151 : 73 m², trois pièces, 1 310 € charges comprises, cinquième étage sans ascenseur, libre en août."}))]),
    say("flat", "On a visité la rue Feuillat et on la prend. Bail à partir du 1er août, 1 395 par mois.",
        "Parfait : rue Feuillat, 1 395 € charges comprises, bail à partir du 1er août. Demandez l'état des lieux écrit avec des "
        "photos, et regardez les fenêtres et la pression de l'eau ce jour-là. Pour le dossier il faut les trois derniers bulletins "
        "de salaire, le contrat de travail et une pièce d'identité. Pensez aussi à l'assurance habitation, parce que sans "
        "attestation vous n'aurez pas les clés.",
        ("decision", "Appartement rue Feuillat à 1 395 € dès le 1er août", [["Feuillat"], ["1 395", "1395", "1,395", "1.395", "1 395"]],
         "Which flat in Lyon did we take, and what is the rent?")),
    say("work", "My employer says I can keep my job and work from France, but only with a new contract. What should I look out for?",
        "Three things decide it. Social security: if you live and work in France, you normally belong to the French system, so your "
        "employer has to register there or use a payroll provider. Tax follows where you work. And the notice period and holidays "
        "will follow French minimums whatever the contract says. Ask them which of the two routes they mean, since a provider "
        "changes who your employer is on paper. Don't sign a simple amendment."),
    say("work", "They use a payroll provider called Hexaport. My salary stays the same but I get 27 days of holiday instead of 30.",
        "Then Hexaport is your employer on paper, and your company directs the work. 27 days is above the French legal minimum of 25, "
        "but it's three fewer than you have. I'd ask for the 30 back, because the salary is the same and the change is theirs. Also "
        "ask what happens to your years of service: those should be written into the new contract, or your notice protection starts "
        "again at zero."),
    say("work", "They agreed to 30 days, and my start date from 2019 is recognized. I'll sign.",
        "Good result: 30 days of holiday, and your service since 2019 is recognized. Check that both points are in the contract "
        "itself and not only in an email. Then sign, and keep the old contract too. Ask Hexaport for the first payslip as a draft, "
        "because the first one is wrong more often than you'd think.",
        ("decision", "Contract with Hexaport, 30 days of holiday, service since 2019", [["30"], ["2019"]],
         "What did my employer agree to on holidays and years of service?")),
    say("cat", "Le chat vient avec nous. Qu'est-ce qu'il lui faut pour passer la frontière ?",
        "Dans l'Union européenne il lui faut trois choses : une puce électronique, un vaccin contre la rage encore valable, et un "
        "passeport européen pour animaux. Le vaccin compte seulement 21 jours après la première injection, donc n'attendez pas "
        "juillet. Pour le trajet, habituez-le à la caisse dès maintenant : laissez-la ouverte dans le salon avec une couverture. Ne "
        "lui donnez pas de calmant sans l'avis du vétérinaire.",
        ("detail", "Le vaccin compte 21 jours après la première injection", [["21"]],
         "Combien de jours après la première injection le vaccin du chat est-il valable ?")),
    say("cat", "Il s'appelle Biscotte. Le rendez-vous chez le vétérinaire est le 23 juin à 16 h 15.",
        "Noté : Biscotte, chez le vétérinaire le 23 juin à 16 h 15. Demandez le passeport en même temps que le vaccin, car beaucoup "
        "de cabinets doivent le commander. Faites aussi vérifier que la puce se lit bien, et que son numéro est le même sur tous les "
        "papiers. Avec un vaccin le 23 juin, vous êtes tranquilles pour un départ après la mi-juillet.",
        ("detail", "Rendez-vous du chat le 23 juin à 16 h 15", [["23"], ["16 h 15", "16:15", "16h15", "4:15"]],
         "When exactly is the cat's vet appointment in June?")),
    say("movers", "Compare the moving quotes please. They're in movers.csv.",
        "Three are worth a call. Two of the cheap ones charge extra for stairs and for a lift outside the building, so they end up "
        "in the middle. For 28 cubic metres over that distance, 2,300 to 2,900 is a fair range. I'd choose one that packs the "
        "kitchen and carries its own insurance.",
        ("detail", "Transvolt insures up to 45,000", [["45,000", "45000", "45.000", "45 000"]],
         "Up to what amount does Transvolt insure our things?"),
        tools=[("file_read", {"path": "movers.csv"}, rows("firm,volume_m3,price,packing,insurance,external_lift,note", 24,
            lambda r, i: f"{pick(r, 'Boxline|Verhuis Direct|Cargo Nord|Demeco Sud|MoveEasy|Lift & Go|Vandaag')} {i + 1},{r.randint(24, 32)},"
                         f"{r.randint(1750, 3900)},{pick(r, 'no|kitchen only|full')},{pick(r, '10000|15000|20000')},"
                         f"{pick(r, 'extra 180|extra 240|included')},{pick(r, 'no Saturdays|shared truck|deposit 30%|deposit 20%')}", 14,
            {9: "Transvolt,28,2640,kitchen only,45000,included,own truck - free 29 to 31 July - deposit 15%"}))]),
    say("movers", "Transvolt. Loading on 30 July, unloading on 1 August.",
        "Transvolt, loading on 30 July and unloading on 1 August. That fits the start of the lease, with one night between. Book a "
        "parking permit for the truck on both sides. In Lyon you apply for it at the town hall about three weeks ahead. Pack one "
        "box yourselves that travels with you: documents, chargers, bedding, a pan, the cat's things, and Mael's favourite toys.",
        ("decision", "Transvolt moves us, loading 30 July", [["Transvolt"], ["30 July", "July 30", "30 juillet"]],
         "Which movers did we book, and on what day do they load?")),
    say("movers", "I still have to apply for the parking permit in Lyon.",
        "Still open, then: apply for the parking permit in Lyon for 1 August, about three weeks ahead, so by around 10 July. You "
        "need the truck's length and number plate, and Transvolt can give you both. Ask for space for the truck and the outside "
        "lift. A photo of the front of the building helps, because the rue Feuillat has trees on one side.",
        ("open", "Apply for the parking permit in Lyon", [["permit", "autorisation", "permis"]],
         "Que reste-t-il à demander à la mairie pour le camion ?")),
    say("school", "Mael a six ans, il entre au CP. Comment l'inscrire à l'école ?",
        "L'inscription se fait en deux temps. D'abord à la mairie, avec un justificatif de domicile, le livret de famille ou un acte "
        "de naissance, et le carnet de vaccination. La mairie donne un certificat avec le nom de l'école. Ensuite vous prenez "
        "rendez-vous avec la direction de l'école. Comme le bail commence en août, demandez si une attestation du propriétaire "
        "suffit déjà en juin. Les écoles ferment début juillet et rouvrent fin août."),
    say("school", "La mairie accepte le bail signé. L'école s'appelle Jean Macé, et la directrice est Mme Vaucanson.",
        "Très bien : l'école Jean Macé, avec Mme Vaucanson à la direction. Écrivez-lui avant les vacances, avec une phrase sur Mael "
        "et sur les langues qu'il parle. Demandez si l'école propose un soutien en français pour les enfants qui arrivent, et si vous "
        "pouvez voir la classe fin août. Pour un enfant de six ans, connaître la cour et les toilettes avant le premier jour change "
        "tout.",
        ("decision", "Mael va à l'école Jean Macé", [["Jean Mac"]], "Which school is our son going to?"),
        ("detail", "La directrice est Mme Vaucanson", [["Vaucanson"]], "What is the name of the head of our son's new school?")),
    say("school", "He only reads in Dutch so far. How do we get him ready in two months?",
        "Don't teach him to read in French this summer. The first year does that from zero for everyone. What helps is hearing it: "
        "a story every evening, songs in the car, and one afternoon a week with a French-speaking child or sitter. Teach him ten "
        "sentences he needs at school, such as asking for the toilet, saying he doesn't understand, and asking to play. Keep Dutch "
        "at home. It won't hold him back."),
    say("school", "Good idea about the sitter. Her name is Odile and she comes on Wednesdays, 14 euros an hour.",
        "Odile on Wednesdays at 14 an hour is a good start. Ask her to speak only French, and to do things with him and not "
        "lessons: cooking, the park, a board game. Two or three hours is enough for a six-year-old. After four weeks, ask her which "
        "sentences he uses by himself. That's a better measure than any test.",
        ("detail", "Odile costs 14 an hour", [["14"]], "How much does Odile charge per hour?")),
    say("bank", "Do we need a French bank account?",
        "It isn't required, since a European account has to be accepted for rent and salary. In practice it saves trouble: some "
        "landlords, energy suppliers, and the health insurance system handle a French account number with less delay. Look for low "
        "fees and an English or Dutch app.",
        ("detail", "Banque Séquoia waives fees for the first 18 months", [["18"]],
         "How many months are free of fees at Banque Séquoia?"),
        tools=[("web_search", {"query": "compte bancaire nouveaux arrivants Lyon"}, rows("Comptes pour nouveaux arrivants", 20,
            lambda r, i: pages(r, i, "Crédit des Alpes|Banque Colline|NeoCompte|La Fluviale|Caisse Rhodanienne", "carte à 4,90 € par mois|"
                         "ouverture en ligne|justificatif de domicile exigé|agence à Part-Dieu|conseiller anglophone|virement gratuit"), 41,
            {13: "14. Banque Séquoia: joint account opened with a signed lease, no fees for the first 18 months, then 6 a month. English "
                 "and Dutch in the app. Branch on the avenue des Frères-Lumière."}))]),
    say("bank", "Joint account at Séquoia then. Joris books the appointment.",
        "A joint account at Banque Séquoia, and Joris books the appointment. Take both passports, the signed lease, and the last tax "
        "notice each. Open it in July, so that the rent for August can already go out from there. Put a reminder in your calendar "
        "for when the free period ends, and keep the old account for at least six months, since refunds and small contracts turn up "
        "late.",
        ("decision", "Joint account at Banque Séquoia", [["quoia"]], "Which bank did we choose for the joint account?")),
    say("health", "How does health insurance work when we arrive?",
        "Through your work. Hexaport registers you, and you get a temporary number, then a permanent one, then the green card. That "
        "takes from two to six months. Keep every receipt until then, since you'll be paid back later. Joris and Mael can be linked "
        "to your file, or Joris to his own once he works. Most people add a top-up insurance, and your employer has to offer one "
        "and pay at least half."),
    say("health", "Joris has asthma and takes Relvar. Can he get it there?",
        "Yes, it's available in France under the same name with a prescription. Have his doctor write a letter in English or French "
        "with the substance and the dose, and take three months of supply with you. That bridges the time until he has a doctor "
        "there. Look for a family doctor early, as many in Lyon take no new patients. The pharmacy in your street usually knows who "
        "does.",
        ("detail", "Joris takes Relvar", [["Relvar"]], "Which medicine does Joris take for his asthma?")),
    say("house", "We have to end our lease here. Three months' notice. When do I send it?",
        "If the flat should be free at the end of July, the landlord must have the letter before the end of April. Send it by "
        "registered post, and use the date it arrives and not the date you post it. Name the last day in the letter and ask for a "
        "date for the final inspection. Offer to show the flat to new tenants, because that often makes a landlord more relaxed "
        "about small damage."),
    say("house", "Sent. He confirmed the end on 31 July. The deposit is 2,175 and he wants to keep something for the scratched floor.",
        "The lease ends on 31 July, and the deposit is 2,175. For the floor, normal wear is his cost. A deep scratch can be yours, "
        "but only at its present value, and a ten-year-old floor has little left. Take photos now, with a coin beside the scratch. "
        "Ask for his amount in writing, with an estimate. Don't agree to anything at the door.",
        ("detail", "The old flat's deposit is 2,175", [["2,175", "2175", "2.175", "2 175"]], "How high is the deposit on our old flat?")),
    say("house", "He still hasn't sent me the estimate for the floor.",
        "Then that's still open: the landlord owes you a written estimate for the scratched floor. Give him a friendly date, such as "
        "two weeks from now, and say that you'll otherwise expect the full deposit back. Keep it in writing. If he names a sum, ask "
        "for the age of the floor in the same message.",
        ("open", "The landlord owes an estimate for the scratched floor", [["estimate", "devis"], ["floor", "parquet", "sol"]],
         "What is our old landlord still supposed to send us?")),
    say("furniture", "Le canapé ne passe pas dans l'escalier là-bas ? Il fait 2 m 34 de long.",
        "Avec l'ascenseur extérieur, la longueur compte moins que la fenêtre. Mesurez la hauteur du canapé posé debout sur le côté, et "
        "comparez avec l'ouverture de la porte-fenêtre du balcon. En général il faut 5 cm de marge. Demandez à Mme Perrachon les "
        "dimensions exactes, cela évite un voyage. Si ça ne passe pas, vendez-le ici plutôt que là-bas, car vous connaissez déjà le "
        "quartier.",
        ("detail", "Le canapé fait 2 m 34", [["2 m 34", "2,34", "2.34", "2m34", "234"]], "How long is our sofa?")),
    say("furniture", "It fits. We sell the washing machine and the big wardrobe, and take everything else.",
        "Good: the washing machine and the big wardrobe get sold, and the rest comes. That takes about 3 cubic metres off the load, "
        "so tell Transvolt. Put both online in early July with the pickup date in the title, and price them to go. An empty washing "
        "machine needs its transport bolts, so look for them now. If you can't find them, the buyer has to know.",
        ("decision", "Sell the washing machine and the big wardrobe", [["washing machine", "machine à laver", "lave-linge"], ["wardrobe", "armoire"]],
         "What furniture did we decide to sell before the move?")),
    say("trip", "On fait comment pour le trajet, train ou voiture ? Il y a le chat.",
        "En voiture. Avec un chat, un enfant et une nuit entre le chargement et la livraison, vous gardez la main sur les pauses. "
        "Comptez neuf à dix heures avec les arrêts. Coupez le trajet en deux, avec un hôtel qui accepte les animaux près de Dijon ou "
        "de Beaune. En train c'est plus rapide, mais il y a deux changements, et la caisse sur les genoux.",
        ),
    say("trip", "D'accord, la voiture. On dort à Beaune, à l'hôtel Le Cep Doré, il prend le chat pour 12 euros.",
        "La voiture, avec une nuit à Beaune au Cep Doré, et 12 € pour le chat. Arrivez avant 19 heures pour que Mael mange tôt. "
        "Demandez une chambre au rez-de-chaussée ou au calme, et posez la litière dans la salle de bains avant d'ouvrir la caisse. Le "
        "lendemain il reste environ deux heures de route, donc vous êtes là avant le camion.",
        ("decision", "En voiture, avec une nuit à Beaune", [["Beaune"]], "Where do we stop for the night on the way to Lyon?")),
    say("goodbye", "I want a small goodbye party here. 25 people, in the garden. When?",
        "Saturday 11 July. It's far enough from the loading day that you can still enjoy it, and before most people go on holiday. "
        "For 25 people in a garden, ask everyone to bring one dish and provide drinks, bread, and the grill yourselves. Give away "
        "what you're not taking: a table with books, plants, and kitchen things empties fast at a goodbye party."),
    say("goodbye", "11 July is good. Mael wants a treasure hunt with his friends.",
        "Party on 11 July, with a treasure hunt for Mael. Eight clues are enough for six-year-olds. Hide each at a place that means "
        "something: the tree he fell out of, the neighbour's gate, the letterbox. Pictures work better than words at that age. End "
        "with a box of stamped, addressed postcards, one for each child, so they can write to him in Lyon.",
        ("decision", "Goodbye party on 11 July", [["11 July", "July 11", "11 juillet"]], "On what date is our goodbye party?")),
    say("internet", "Quel fournisseur internet pour la rue Feuillat ? Je travaille à la maison.",
        "Prenez la fibre, et vérifiez d'abord que l'immeuble est raccordé. Pour le télétravail, le débit en envoi compte autant que "
        "le reste. Évitez un engagement de 24 mois la première année. Et commandez trois semaines avant, car le technicien est "
        "rarement libre début août.",
        ("detail", "La prise fibre porte le numéro FB-0917-LY", [["FB-0917"]],
         "Quel est le numéro de la prise fibre de l'appartement ?"),
        tools=[("search_and_extract", {"query": "fibre rue Feuillat Lyon éligibilité"}, rows("Éligibilité et offres", 22,
            lambda r, i: f"{pick(r, 'Orbe|Filéo|Réseau Sud|Télécime')} offre {i + 1} : {r.choice([300, 500, 1000, 2000])} Mb/s en réception, "
                         f"{r.choice([100, 300, 500, 900])} en envoi, {r.randint(19, 46)} € par mois, "
                         f"{pick(r, 'sans engagement|12 mois|24 mois')}, {pick(r, 'installation 49 €|installation offerte|box 5 € par mois')}.", 17,
            {8: "Immeuble rue Feuillat 64 : raccordé à la fibre depuis 2021. Logement au troisième, prise existante numéro FB-0917-LY, à "
                "donner à l'opérateur lors de la commande."}))]),
    say("internet", "Filéo, 500 méga, sans engagement. Je le commande le 8 juillet.",
        "Filéo, 500 Mb/s sans engagement, à commander le 8 juillet. Donnez le numéro de la prise, cela évite souvent la visite du "
        "technicien. Demandez une activation le 3 août et non le 1er, puisque le camion arrive ce jour-là. Gardez un forfait mobile "
        "avec beaucoup de données pour la première semaine, au cas où.",
        ("decision", "Internet chez Filéo, sans engagement", [["Fil"]], "Which internet provider did we pick for the new flat?")),
    say("work", "What about my desk? I need a quiet corner with three rooms for three people.",
        "Put it in your bedroom, by the window, with your back to the bed. The living room looks bigger, but you'd clear it every "
        "evening. A desk of 120 by 60 is enough with one screen on an arm. For calls, a curtain behind you does more than you'd "
        "think, both for the picture and for the sound. From September on, Mael is at school until half past four, so your loud "
        "hours are short."),
    say("money", "Fais-moi une liste des dépenses du déménagement.",
        "Voici l'essentiel : Transvolt 2 640 €, dépôt de garantie un mois hors charges, premier loyer 1 395 €, hôtel à Beaune environ "
        "130 € avec le chat, carburant et péages 190 €, vétérinaire et passeport 110 €, assurance habitation 25 € par mois, et une "
        "réserve de 600 €. Gardez l'argent de l'ancien dépôt en dehors du calcul, car il arrive souvent un ou deux mois plus tard."),
    say("money", "On met 7 000 de côté pour tout ça. Pas plus.",
        "7 000 € pour tout le déménagement, et pas plus. Avec la liste, vous êtes à environ 6 300 €, donc il reste une marge pour "
        "deux ou trois achats sur place. Les surprises habituelles sont les luminaires, les rideaux et la machine à laver, puisque "
        "vous vendez la vôtre. Je compterai chaque nouvelle dépense contre ces 7 000 €.",
        ("decision", "Budget de 7 000 € pour le déménagement", [["7 000", "7000", "7,000", "7.000", "7 000"]],
         "What is our total budget for the move?")),
    say("neighbours", "How do people greet new neighbours there? I don't want to get it wrong.",
        "A note in the entrance hall with your names, the floor, and the day of the move is normal and well liked. Say hello to "
        "everybody on the stairs, always, with 'bonjour' first and the question after. In September many buildings have drinks in "
        "the courtyard. If you want to do more, ring at the doors on your floor in the first week and say who you are. Bring nothing, "
        "or something small from home, such as stroopwafels."),
    say("cat", "Biscotte vomit parfois en voiture. Une idée ?",
        "Rien à manger pendant les six heures avant le départ, mais de l'eau. Posez la caisse au sol derrière un siège, là où ça bouge "
        "le moins, et couvrez-la à moitié. Faites trois petits trajets d'essai en juillet, de dix minutes puis vingt. Il existe un "
        "médicament contre le mal des transports pour les chats : parlez-en au rendez-vous de juin. Prenez deux couvertures de "
        "rechange."),
    say("furniture", "Which box do I open first when we arrive?",
        "The one you packed yourselves. After that: beds, then the bathroom, then the kitchen. Everything else can wait for a week. "
        "Put Mael's room together first if you can, even before yours, because a child who has his own corner sleeps on the first "
        "night. Number the boxes and write the room on two sides. Books go in small boxes, and nobody ever regrets that."),
]

RESEARCH = [
    say("pipeline", "I freelance for a wind farm company. They want their sensor pipeline moved from nightly CSV files to something live. Where do I start?",
        "Start with what 'live' is for. If someone looks at a dashboard, a delay of a minute is live. If something has to stop a "
        "turbine, it isn't your pipeline's job at all. Then map the present path: who writes the files, who reads them, and what "
        "breaks when one is late. Move one farm first, run both paths side by side for a few weeks, and compare the daily totals. "
        "That comparison is what will convince people, more than the technology."),
    say("pipeline", "It's for the maintenance team, a dashboard. 212 turbines on nine sites, a reading every ten seconds.",
        "212 turbines at one reading every ten seconds is about 21 messages a second, or 1.8 million a day. That's small. A message "
        "broker plus one ordinary database handles it on a single machine, with a second one as a spare. Don't let anyone sell you "
        "a cluster. The hard parts will be sites that lose their connection, clocks that drift, and sensors that send the same value "
        "for hours. Ask how long a site is allowed to be offline before data may be lost.",
        ("detail", "212 turbines on nine sites", [["212"]], "How many turbines does the wind farm client have?")),
    say("pipeline", "Can you list what's in the export folder so you see what the files look like?",
        "They follow one pattern: site, date, and a part number. Most are 30 to 45 MB. Three things to ask about: one site writes two "
        "files a day, one night is missing altogether for another, and one file is almost empty. An almost empty file is worse than "
        "a missing one, because the import runs without an error.",
        ("detail", "The almost empty file is skarv_2026-02-11", [["skarv"]],
         "In the export folder, one file was almost empty. Which site was it from?"),
        tools=[("shell_run", {"command": "ls -l exports"}, rows("total 412", 58,
            lambda r, i: f"-rw-r--r--  1 etl  staff  {r.randint(30_000_000, 45_900_000)}  Feb {1 + i % 27:2d} 02:{r.randint(10, 59)}  "
                         f"{pick(r, 'lommel|havnsund|breen|tarnow|ostrev|kaldnes')}_2026-02-{1 + i % 27:02d}_p{1 + i % 2}.csv", 71,
            {33: "-rw-r--r--  1 etl  staff        1184  Feb 11 02:14  skarv_2026-02-11_p1.csv"}))]),
    say("talk", "Separate thing: my talk was accepted. 25 minutes at a conference in Ghent on 'boring infrastructure'. Help me find the thread.",
        "One claim, three stories. The claim: boring systems win because their failures are familiar. Then three short stories, each "
        "with a failure: one where the clever system broke in a way nobody knew, one where the dull one broke and was fixed in "
        "minutes, and one where you were wrong. The last one makes people trust the first two. End with a test they can use on "
        "Monday, such as 'who can fix this at three in the morning?' That fills 20 minutes and leaves five for questions."),
    say("talk", "I like the three in the morning question. That's the title now: 'Who fixes it at 3 a.m.?' The talk is on 8 October.",
        "Title: 'Who fixes it at 3 a.m.?', on 8 October. It's concrete, and it works in the programme without the subtitle. Send the "
        "organizers a two-sentence summary that promises the stories and not the lesson. For the preparation, tell one of the "
        "stories to somebody who doesn't work in the field. Where they look away, cut.",
        ("decision", "Talk title 'Who fixes it at 3 a.m.?' on 8 October", [["3 a.m", "3 am", "3am"], ["8 October", "October 8", "8 Oct"]],
         "What is the title of my conference talk, and when is it?")),
    say("bike", "I want to do a bike trip in Slovenia in September with my friend Anneke. Seven days. Is that too hilly?",
        "Hilly, but you can choose how much. The Soča valley and the coast are gentle if you go down the river, and the Julian Alps "
        "are not. For seven days I'd start in Bled, cross to the Soča by train through the Bohinj tunnel, follow the river to Nova "
        "Gorica, and end on the coast. That gives 45 to 65 km a day, with one real climb. September has stable weather and empty "
        "roads, but it's dark by half past seven."),
    say("bike", "The car train through the tunnel is great. Anneke has a bad knee, so max 55 km a day and no day above 600 metres of climbing.",
        "Then those are the limits: 55 km a day, and no day above 600 metres of climbing. The route still works with one change: "
        "split the stretch from Kobarid to Nova Gorica in two and sleep in Kanal, which is lovely anyway. Lower gears help a knee "
        "more than fewer kilometres do. If Anneke hires a bike, ask for a 34-tooth cassette, or take an e-bike and share the "
        "luggage unfairly.",
        ("decision", "At most 55 km a day and 600 m of climbing", [["55"], ["600"]],
         "What daily limits did we set for the bike trip?")),
    say("father", "My father had a hip operation yesterday. He comes home in about a week and lives alone. What do I need to organise?",
        "For the first six weeks: someone every day, no low chairs, no crossing of the legs, and no bending past 90 degrees. Practical "
        "things first. A raised toilet seat, a shower stool, a grabber, and a chair with arms. Clear rugs and cables. Put what he "
        "uses at hip height. Ask the ward before he leaves for a letter with the medicines, the exercises, and the date of the next "
        "check. And ask whether he has a right to help at home, because the hospital's social worker can apply for it before he "
        "leaves."),
    say("father", "He's in ward 4C, and the social worker is called Ms. Bielik. He's allergic to penicillin, they know that.",
        "Good. Ms. Bielik on ward 4C is your most useful contact this week. Call her tomorrow, since applications for help at home "
        "take a few working days. Ask three things: hours of help, who pays for the equipment, and transport on the day. The "
        "penicillin allergy is known at the hospital, but tell the home care service and his pharmacy too. It gets lost between "
        "systems.",
        ("detail", "The social worker is Ms. Bielik on ward 4C", [["Bielik"]],
         "What is the name of the social worker at my father's hospital?")),
    say("tax", "I have to do my tax return. I'm freelance and earned 71,400 last year. What can I deduct?",
        "The usual list for a freelance developer: the workspace, if it's a separate room, hardware and software, travel to clients, "
        "professional insurance, training, the phone and internet in the share you use for work, and your accountant. Pension "
        "contributions often make the largest difference. Keep the receipt and a word about the purpose for each. What people "
        "forget: conference tickets, bank fees, and books. Do you have your expenses in one file?"),
    say("tax", "Yes, expenses.csv. Anything odd in there?",
        "Mostly clean. Three rows need a look. There's a duplicate for the same monitor. A dinner has no names on it, and without "
        "names and a reason it won't count. And there's a large amount with no category. The total without the duplicate is about "
        "9,300, which is normal for your turnover.",
        ("detail", "The monitor was 489.90, entered twice", [["489.90", "489,90"]],
         "How much was the monitor that appears twice in my expenses?"),
        tools=[("file_read", {"path": "expenses.csv"}, rows("date,supplier,amount,category,note", 74,
            lambda r, i: f"2025-{1 + i // 7:02d}-{1 + (i * 3) % 28:02d},{pick(r, 'Railway|Hosting Co|Paperhouse|Mobile plan|Bookshop|Coworking|Software Ltd')},"
                         f"{r.randint(6, 240)}.{r.randint(10, 99)},{pick(r, 'travel|software|office|phone|training')},"
                         f"{pick(r, 'monthly|client visit|project|yearly plan|ticket')}", 91,
            {18: "2025-03-14,Bildhaus,489.90,hardware,monitor 27 inch", 19: "2025-03-14,Bildhaus,489.90,hardware,monitor 27 inch",
             44: "2025-07-02,Trattoria Lume,118.00,meals,dinner", 60: "2025-09-23,Norvik GmbH,1240.00,,"}))]),
    say("tax", "Norvik was the online course on databases. My accountant is Ferran, and he wants everything by 31 May.",
        "Then the 1,240 for Norvik is training, and it counts. Everything goes to Ferran by 31 May. Send one folder: the expense file "
        "with the duplicate removed, the receipts named by date, your invoices, and the pension statement. Add a short list of what "
        "changed since last year, because that's what an accountant asks first. If you send it a week early, you'll get the better "
        "answers.",
        ("decision", "Everything goes to Ferran by 31 May", [["Ferran"], ["31 May", "May 31"]],
         "Who gets my tax papers, and by when?")),
    say("pipeline", "Which database for the sensor data? The client mentioned Timescale, ClickHouse and just plain Postgres.",
        "Plain Postgres with partitions by day would carry this load, and their team already knows it. Timescale is Postgres plus "
        "automatic partitions, compression, and rollups, and you'd use all three here. ClickHouse is faster for large scans, but it's "
        "one more system to learn for a load that doesn't need it. I'd take Timescale, because it stays Postgres to everyone who "
        "queries it, and the ten-minute averages for the dashboard come nearly free."),
    say("pipeline", "Agreed, Timescale. Raw readings are kept for 90 days, ten-minute averages for ever.",
        "Timescale, with raw readings for 90 days and ten-minute averages kept for ever. With compression, 90 days of raw data is "
        "about 12 GB, so storage won't matter. Write both numbers into the contract appendix, because someone will ask for raw data "
        "from last year. Before the old partitions are dropped, let a monthly job put them in cheap storage as files. It costs "
        "almost nothing and saves an argument.",
        ("decision", "Timescale; raw data for 90 days, averages for ever", [["Timescale"], ["90"]],
         "Which database did we choose for the sensors, and how long do we keep raw readings?")),
    say("network", "My home network is a mess. The video calls drop every afternoon. Same room, same laptop.",
        "Always in the afternoon points to something with a rhythm: a neighbour's network on the same channel, a backup, or a warm "
        "router. Test in this order. Plug the laptop in with a cable for one afternoon. If the calls hold, it's the wireless part. "
        "Then look at which channel you're on and who else is there. If the calls drop on the cable too, it's the line or the "
        "router, and the provider has to measure it at that time of day."),
    say("network", "On the cable it holds. Here's the scan of the networks around me.",
        "That explains it. Eleven networks share channel 6 with you, and one of them is very strong. The 5 GHz band is nearly empty. "
        "Channel 44 has nobody on it at your place. Move the laptop there and give that band its own name, so the laptop can't fall "
        "back without you noticing.",
        ("detail", "The strong neighbour network is called Vlinder-Guest", [["Vlinder"]],
         "What is the name of the strong neighbouring wifi network in the scan?"),
        tools=[("shell_run", {"command": "wdutil scan"}, rows("SSID  CHANNEL  RSSI  SECURITY", 32,
            lambda r, i: f"{pick(r, 'Home|Box|KPN|Ziggo|FRITZ|TP-Link')}-{r.randint(1000, 9999)}  {pick(r, '1|6|6|6|11|36')}  "
                         f"-{r.randint(71, 93)}  {pick(r, 'WPA2|WPA3|WPA2')}", 55,
            {14: "Vlinder-Guest  6  -38  WPA2"}))]),
    say("network", "Channel 44 it is, and the network is now called Kelder5. Works.",
        "Channel 44, and the 5 GHz network is called Kelder5. Leave the old name on 2.4 GHz for the printer and the lamps, which often "
        "can't use the other band. If calls drop again on a hot day, feel the router. Many slow down above 40 degrees when they stand "
        "in a cupboard.",
        ("decision", "Channel 44, network called Kelder5", [["44"], ["Kelder5"]],
         "Which wifi channel did I move to, and what is the network called now?")),
    say("reading", "I host our reading group next month. Seven people. We want something short, not a thick novel.",
        "Under 200 pages, and something people can disagree about. Three ideas: 'Foster' by Claire Keegan, which takes two hours and "
        "keeps you talking for three. 'The Employees' by Olga Ravn, strange and funny, a workplace story in space. 'Convenience Store "
        "Woman' by Sayaka Murata, easy to read, with a main character people judge very differently. For seven people who vary in "
        "patience, I'd take Murata. Everybody finishes it, and nobody agrees."),
    say("reading", "We did Murata two years ago. Let's take The Employees. We meet on 19 June at my place.",
        "'The Employees', 19 June, at your place. Tell people that it's made of short statements and that being lost for the first 30 "
        "pages is normal, or two of them will give up. One good opening question: which statement would you have signed? Print three "
        "of them and put them on the table. It works better than going around the circle.",
        ("decision", "The Employees, on 19 June", [["Employees"], ["19 June", "June 19"]],
         "Which book is the reading group doing, and on what date?")),
    say("bike", "How do we get to Bled with bikes? We start from Utrecht.",
        "The night train to Munich and on through Salzburg is the calmest way. Bikes need a reserved place on each leg, and those sell "
        "out long before the seats. The other way is to go by train without bikes and hire them in Bled, which costs about as much "
        "as the bike tickets both ways.",
        ("detail", "Hiring from Planinc costs 31 a day with a repair kit", [["31"]],
         "What does Planinc in Bled charge per day for a bike?"),
        tools=[("web_search", {"query": "touring bike hire Bled one way"}, rows("Bike hire around Bled", 30,
            lambda r, i: pages(r, i, "Bled Cycles|Alpe Rent|Jezero Bikes|Triglav Sport|Gorenjska Rent", "from 24 a day|e-bikes only|no one-way hire|"
                         "helmet included|closed in October|deposit 200|return in Koper for 60|city bikes"), 63,
            {17: "18. Planinc, Bled: touring bikes with rack and two bags, 31 a day, repair kit and lock included. One-way hire possible, "
                 "return at the station in Koper for 45 a bike. Book two weeks ahead."}))]),
    say("bike", "We hire at Planinc and return in Koper. Dates are 12 to 19 September.",
        "Bikes from Planinc, returned in Koper, from 12 to 19 September. That gives you one spare day, which I'd keep for rain in the "
        "Soča valley. Take your own saddles and pedals if you can, because that decides comfort more than the frame. Send Planinc "
        "both your heights when you book, and ask for the low gears for Anneke in the same message.",
        ("decision", "Hire at Planinc, 12 to 19 September", [["Planinc"], ["12 to 19", "12–19", "12-19", "12 September", "September 12", "12th"]],
         "Where do we hire the bikes for Slovenia, and for which dates?")),
    say("bike", "Anneke still has to say whether she wants the e-bike.",
        "That stays open, then: Anneke decides between the touring bike and an e-bike. Planinc needs to know two weeks ahead, so by "
        "the end of August. A good test is a day of 50 km with one hill near home, followed by the stairs the next morning. The knee "
        "will answer for her.",
        ("open", "Anneke has to decide about the e-bike", [["Anneke"], ["e-bike", "ebike", "electric"]],
         "What is still undecided for the bike trip, and who has to decide it?")),
    say("father", "The home care is approved: 45 minutes every morning for six weeks. What about the rest of the day?",
        "The morning visit covers washing, dressing, and stockings. What's left is a warm meal, some company, and someone who'd notice "
        "a fall. A meal service at noon solves two of those, because a person comes to the door. For falls, an alarm on the wrist is "
        "better than one around the neck, since people take the neck one off at night. Make a short list of three neighbours who "
        "have a key. And you call at a fixed time, so that a missed call means something.",
        ("detail", "Home care comes for 45 minutes each morning", [["45"]],
         "How many minutes a day does my father's home care come for?")),
    say("father", "My brother Casper takes the weekends, I take Tuesday and Thursday evenings.",
        "So Casper has the weekends, and you have Tuesday and Thursday evenings. Write down the same three things after each visit: "
        "pain, walking, and mood. One shared note is enough, and it shows a trend that neither of you sees alone. Plan a break for "
        "both of you in week four. That's when helpers get tired and patients get careless.",
        ("decision", "Casper takes weekends, I take Tuesday and Thursday evenings", [["Casper"], ["Tuesday"], ["Thursday"]],
         "How did my brother and I split the visits to our father?")),
    say("pipeline", "How do the sites send the data? They have small industrial PCs with bad connections.",
        "Let each PC write to a local queue first and send from there. If the line drops, the queue grows and nothing is lost. MQTT "
        "with a persistent session is made for this. Give every reading the time from the site, a sequence number, and the turbine's "
        "id, so that a repeat can be recognized and dropped. Size the local disk for the longest outage you accept. For 24 turbines "
        "and seven days, that's under 2 GB."),
    say("pipeline", "Good. MQTT with a seven-day buffer at the site. The broker runs at their place in Aarhus, not in the cloud.",
        "Settled: MQTT, a seven-day buffer at each site, and the broker on their own machines in Aarhus. That keeps the control "
        "people calm, too. You need two things from them for it: a certificate for each site, so nobody else can write, and someone "
        "who gets the message when the broker's disk fills up. Ask for a name and not for a team.",
        ("decision", "MQTT with a seven-day buffer, broker in Aarhus", [["seven", "7"], ["Aarhus"]],
         "How long do the sites buffer data, and where does the broker run?")),
    say("pipeline", "Here's yesterday's log from the test site. Something repeats.",
        "Yes. The connection drops for a few seconds about every quarter of an hour. The queue catches it each time, so nothing is "
        "lost. A regular drop like that is usually a timeout in between, such as a firewall that closes idle connections. One line is "
        "different: the clock of that PC jumped. That one matters more, because the readings around it have the wrong time.",
        ("detail", "The clock of lommel-pc3 jumped by 412 seconds", [["412"]],
         "By how many seconds did the clock jump in the test site's log?"),
        tools=[("shell_run", {"command": "tail -n 90 lommel.log"}, rows("lommel edge log", 86,
            lambda r, i: f"2026-04-21T{8 + i // 12:02d}:{(i * 5) % 60:02d}:{r.randint(10, 59)}Z lommel-pc{1 + i % 4} "
                         + (f"mqtt: connection lost, queued {r.randint(3, 40)} readings" if i % 3 == 0 else
                            f"mqtt: reconnected, sent {r.randint(3, 40)} readings in {r.randint(20, 300)} ms" if i % 3 == 1 else
                            f"collector: {r.randint(118, 122)} readings, {pick(r, 'ok|ok|1 repeated|ok')}"), 13,
            {52: "2026-04-21T12:21:07Z lommel-pc3 ntp: clock stepped by +412 s, source changed to 10.4.0.9"}))]),
    say("pipeline", "Their network admin has to raise the firewall timeout. I asked but nothing yet.",
        "Open, then: their network admin has to raise the firewall's idle timeout. Until that's done, set the MQTT keepalive to 60 "
        "seconds, which hides the problem at no cost. Put the request in writing with the log lines, and say what you need: an idle "
        "timeout of at least 30 minutes for one port. Vague requests to network people go to the bottom.",
        ("open", "The network admin has to raise the firewall timeout", [["firewall"], ["timeout"]],
         "What am I still waiting for from the wind farm company's network admin?")),
    say("talk", "For story one I want the outage in 2021 where a clever cache took everything down. How do I tell it in four minutes?",
        "Begin in the middle: it's ten past two, everything is slow, and all the graphs are green. Then one sentence on what the "
        "cache was supposed to do. Then the search, with the two wrong ideas you had. Then the line that explains it. People should "
        "understand the bug about five seconds before you say it. Leave out the company, the product names, and the timeline slide. "
        "End with who fixed it, and how long that person had worked there."),
    say("talk", "It was Yusra, an intern, in her third week. She just turned the cache off.",
        "That's your ending: an intern in her third week, who asked what would happen if you turned it off. It makes the whole point "
        "without a slide. Ask Yusra whether you may use her name, and tell her the version you'll tell. If she agrees, say it "
        "clearly on stage. If not, 'an intern in her third week' works just as well.",
        ("detail", "Yusra, an intern, fixed the outage", [["Yusra"]], "In the outage story for my talk, who turned the cache off?")),
    say("talk", "I haven't asked her for permission yet.",
        "Then that's on the list: ask Yusra whether you may tell the story with her name. Do it before you send the slides, not the "
        "week before the talk. A short message is enough: what you'll say, where, and that it's about how well she did. Offer to "
        "leave the name out, so that saying no is easy.",
        ("open", "Ask for permission to use the name in the talk", [["permission", "ask"], ["Yusra", "her name", "intern"]],
         "What do I still have to sort out with someone before I give the talk?")),
    say("garden", "The hedge at the back is dying from one side. Brown needles, starting low. It's yew.",
        "Yew that browns from below on one side usually has wet feet. Dig a hole of 40 cm beside a brown plant and pour in a bucket of "
        "water. If it's still standing after a few hours, that's your answer. Yew stands shade, cold, and hard pruning, but not "
        "standing water. If the soil drains well, look under the bark near the ground for white threads. Don't feed it now. A sick "
        "root can't use it."),
    say("garden", "Water stood there until the next day. So drainage. The hedge is 14 metres long.",
        "Then it's the water. For 14 metres, a trench along the wet side, 50 cm deep with a drain pipe in gravel, and a slope of about "
        "1 cm per metre to the lowest corner. Keep 60 cm away from the stems so you don't cut the main roots. Do it in autumn. Cut "
        "the brown parts back in spring, once you see where it shoots again. Yew comes back from old wood, so be patient for a year.",
        ("detail", "The hedge is 14 metres long", [["14"]], "How long is the yew hedge?")),
    say("garden", "I'll dig the drain in October with Casper.",
        "The drain is planned for October, with Casper. Order the gravel for the week before, about one cubic metre, and have it "
        "tipped on a tarpaulin. Call the utility service first and ask where the cables are, since the back of a garden is a "
        "favourite place for them. And think of your talk on the 8th. The weekend after it would be better than the one before.",
        ("decision", "Dig the drain in October with Casper", [["October"], ["Casper"]],
         "When are we fixing the hedge's drainage, and who helps me?")),
    say("pipeline", "What do I charge for the rest of the project? I think it's 30 days of work. I normally take 680 a day.",
        "30 days at 680 is 20,400. I'd offer it in three parts and not as one sum: the first farm running side by side, all nine "
        "sites, and the handover with documentation. Each part has a price and a test that says it's finished. Add 15% for the sites "
        "with bad connections, or say that waiting for access is billed. And keep support after the handover separate, by the month."),
    say("pipeline", "I offered 23,500 in three parts, and they accepted. The first farm has to run by 15 August.",
        "23,500 in three parts, with the first farm live by 15 August. Send the first invoice when they confirm the comparison of the "
        "daily totals, since that is a test both sides can read. Block two weeks in August for surprises at the site. And get the "
        "certificates now, because that's what will hold you up in holiday season, not the code.",
        ("decision", "23,500 in three parts, first farm by 15 August", [["23,500", "23500", "23.500", "23 500"], ["15 August", "August 15", "15 Aug"]],
         "What price did the wind farm company accept, and when must the first site be running?")),
    say("reading", "Two people in the group don't eat gluten and one is vegan. I want to cook one thing for all.",
        "A big pot of dal with rice covers all three without anyone being the exception. Red lentils, coconut milk, tomatoes, ginger, "
        "and spinach at the end. For seven, take 600 grams of lentils and 500 of rice. Do it in the afternoon, since it gets better. "
        "Check the stock cube, which is where gluten hides. For afterwards: fruit and dark chocolate. Then you have the evening for "
        "the book."),
    say("father", "He's home. He says the exercises hurt and he doesn't want to do them.",
        "Some pull and tiredness is expected, and sharp pain isn't. Ask him to show you where and when. Often the painkiller is taken "
        "after the exercises when it should be 40 minutes before. Three short rounds a day are easier than one long one, and tied to "
        "meals they get done. If one exercise hurts sharply every time, leave that one out and call the physiotherapist. What he "
        "mustn't do is stop walking."),
    say("father", "The check-up is on 2 July at 9:40 with Dr. Sandvik. Can you remember that?",
        "Yes: check-up on 2 July at 9:40 with Dr. Sandvik. Bring the medicine list, the shared note on pain and walking, and his "
        "questions, written down by him. Ask when he may drive, sleep on his side, and bend. Book the transport a week before, with "
        "a car that has a high seat. If the wound gets red, warm, or wet before then, don't wait for the date.",
        ("detail", "Check-up on 2 July at 9:40 with Dr. Sandvik", [["2 July", "July 2"], ["9:40", "9.40"]],
         "When exactly is my father's check-up?")),
    say("network", "Could I also use the old laptop as a backup server? 1 TB disk.",
        "Yes, if you treat it as the second copy and not the only one. Put the new disk in, install a small Linux, and let your "
        "machine send encrypted backups every night. Keep a third copy somewhere else, such as cheap storage online or a disk at "
        "your father's place. Take the battery out if it's old. And test a restore once, with one folder. A backup that was never "
        "restored is a hope."),
    say("network", "Good, I'll do that with restic, every night at 2:30.",
        "Restic every night at 2:30 to the old laptop. Keep 7 daily, 5 weekly, and 12 monthly copies, which is small with restic. "
        "Write the repository's password on paper and put it with your passport, because without it the backup is noise. Let it send "
        "you a message when it fails, and one on the first of each month even when all is well, so that silence means something.",
        ("decision", "Restic backups every night at 2:30", [["restic"], ["2:30", "2.30", "02:30"]],
         "Which backup tool do I use at home, and at what time does it run?")),
    say("pipeline", "Can you draft the message to the maintenance team about the side-by-side period?",
        "Here it is:\n\n'From 1 July, the site at Lommel sends its readings in two ways: the nightly files as before, and live. "
        "Nothing changes for you. The files stay the ones that count until we've compared both for four weeks. You get a link to the "
        "new dashboard on the first day. If a number there looks wrong to you, please write to me with the turbine and the time. "
        "Those messages are the most useful thing you can send. After four weeks we decide together whether Lommel switches.'"),
    say("pipeline", "They want alarms on the dashboard as well. Which ones would you begin with?",
        "Three, and no more in the first month. No data from a turbine for 15 minutes. A gearbox temperature that's far from its "
        "neighbours in the same wind, which works better than a fixed limit. And the same value repeated for an hour, which means a "
        "stuck sensor. Every alarm needs a person and an action. If nobody can say what they'd do, it's a graph and not an alarm. "
        "Count the false ones each week, and show the count."),
    say("tax", "Ferran asks if I want to pay into a pension. I'd have about 6,000 a year for it.",
        "At your income, 6,000 into a pension lowers this year's tax by roughly a third of that, and you pay tax later at what is "
        "usually a lower rate. The price is that the money is locked in. Have three to six months of costs in a normal account "
        "first, since freelance income jumps. If that's there, yes. Choose low costs over a nice brochure: half a percent a year is "
        "a lot over 25 years. Ask Ferran for the most you can still pay in for last year."),
    say("tax", "I'll pay in 5,000, the rest stays as a reserve.",
        "5,000 into the pension, and the rest stays as a reserve. Do it before the end of the tax year, and not on the last day, since "
        "the date it arrives counts. Tell Ferran the figure, so it's in the return. Next year, look at it again in November, when you "
        "know what you've earned. A fixed monthly sum is easier, but with your income I'd keep it flexible.",
        ("decision", "Pay 5,000 into the pension", [["5,000", "5000", "5.000", "5 000"]],
         "How much am I paying into a pension?")),
    say("talk", "Where do I stay in Ghent? I'd like to walk to the venue.",
        "Near the Vooruit, on the south side of the centre. From there it's under ten minutes on foot to the venue, and the station "
        "is a short tram ride. Look for something on a side street, because the Overpoortstraat is loud until late in term time.",
        ("detail", "Hotel Zandpoort has a quiet room 12 and breakfast from 6:45", [["6:45", "6.45", "06:45"]],
         "From what time does Hotel Zandpoort serve breakfast?"),
        tools=[("search_and_extract", {"query": "hotels Ghent walking distance Vooruit October"}, rows("Hotels in Ghent, 7 to 9 October", 28,
            lambda r, i: f"{i + 1}. {pick(r, 'Hotel|Guesthouse|B&B')} {pick(r, 'Leie|Sint-Pieters|Korenlei|Patershol|Coupure|Muink')} {r.randint(1, 60)}: "
                         f"{r.randint(84, 196)} a night, {r.randint(4, 28)} minutes on foot, {pick(r, 'breakfast 14|breakfast included|no breakfast')}, "
                         f"{pick(r, 'street side|courtyard|above a bar|by the water')}, rated {r.randint(70, 94) / 10}.", 27,
            {9: "10. Hotel Zandpoort: 112 a night, 7 minutes on foot, courtyard side, breakfast from 6:45 for speakers and early trains, "
                "rated 8.9. Free cancellation until 1 October."}))]),
    say("talk", "Zandpoort, two nights. I booked it.",
        "Booked: Hotel Zandpoort, two nights. Put the free cancellation date in your calendar. Ask the organizers whether they pay for "
        "speakers' rooms, since many do and few say so. If they do, send them the invoice in the company's name. Arrive on the 7th "
        "in the afternoon, look at the room and the screen, and then go for a walk and don't touch the slides.",
        ("decision", "Two nights at Hotel Zandpoort", [["Zandpoort"], ["two", "2"]],
         "Where am I staying in Ghent, and for how many nights?")),
    say("car", "Something else: is it worth keeping my car? I drive maybe 4,000 km a year.",
        "On money alone, no. At 4,000 km a year, the insurance, tax, repairs, and loss of value come to about 60 to 70 cents a "
        "kilometre. A shared car and the train would cost less than half. But you visit your father twice a week now, and his "
        "transport needs a high seat. I'd keep it until he walks well, and then look again with real numbers."),
    say("car", "True. I'll keep it until the end of the year and then decide.",
        "You keep the car until the end of the year and decide then. Write down each trip from now on, with one word about whether a "
        "train or a shared car would have done it. By December that list decides for you. Check when the insurance renews, because "
        "it's often on 1 January with two months' notice, so the real deadline may be the end of October.",
        ("open", "Decide at the end of the year whether to keep the car", [["car"], ["end of the year", "December", "year-end", "end of year"]],
         "Which decision did I postpone, and until when?")),
    say("pipeline", "How should I name the topics in MQTT?",
        "From general to specific, with no spaces and nothing that changes: `farm/site/turbine/sensor`. For example "
        "`nord/lommel/t07/gearbox_temp`. Put the unit in the message and not in the name. Keep a separate branch for the health of "
        "the PCs, such as `ops/lommel/pc3/queue`, so the dashboard and you don't read each other's messages. Write it down on one "
        "page and freeze it before the second site joins. Renaming topics later is the expensive kind of small change."),
    say("reading", "What do I say if someone asks what the book means?",
        "That you'd like to hear what they'd answer first. If they insist: it's about what makes someone a person at work, and who gets "
        "to decide. The made ones and the born ones start to sound alike, and the company can't bear it. You can disagree with that "
        "and still have read it well. A host who says 'I don't know, but this page bothered me' gets a better evening than one with "
        "an answer."),
    say("bike", "Make a packing list for seven days with two bags each.",
        "On the bike: two bottles, a small pump, a tube, tyre levers, and a multitool, since the hire kit is shared. To wear: two sets "
        "for riding, one for the evening, a rain jacket, arm warmers, and shoes you can walk in. Lights, because of the early dark. "
        "A thin sleeping bag liner for the mountain huts. Medicine, plasters, and cream. Chargers, and one power bank for both. "
        "Leave out the second pair of trousers. You'll put it in anyway, and you'll carry it for a week."),
    say("father", "He walked to the bakery and back today on his own.",
        "That's a real step, and it's further than most people get at this point. Tell him so. The risk now is that he does twice as "
        "much tomorrow. A little more every other day is the way, with the stick outside until the physiotherapist says otherwise. "
        "Put it in the shared note, so Casper knows. And it means you can drop one of the evening visits soon, if he agrees and you "
        "want to."),
    say("garden", "Can I plant something under the hedge once it drains?",
        "Yes, something that stands dry shade, because yew takes most of the water once the drain works. Epimedium is the safest. "
        "Hellebores near the edge, where a little sun comes in, and ferns at the lowest corner. Plant in spring and not in the "
        "autumn of the digging, so the roots get a winter's rest. Keep 40 cm from the stems. For 14 metres, about 45 small plants "
        "close the ground in two years."),
    say("network", "Restic ran for the first time. 212 GB in five hours. Is that normal?",
        "For the first run over wifi, yes. That's about 12 MB a second. The next runs send only what changed, so expect a few minutes. "
        "If you want to do the first copy of the offsite one, plug it in with a cable. Now do the test: restore one folder to another "
        "place and open two files. After that you can say you have a backup."),
]

BAKERY_KINDS = {
    "mail": ("inbox", ["Anything important in the bakery inbox?", "Check the inbox again please.", "What came in by mail today?"],
             "search_files", {"query": "inbox today"}, "Inbox", 21,
             mail("Order for Saturday|Invoice attached|Question about allergens|Opening hours|Newsletter|Job application|Delivery window",
                  "Could you let me know by the end of the week?|Please find the details below.|We were very happy with the last order.|"
                  "This is a reminder, no action is needed.|I'd like to change the number from ten to twelve.|Do you also have it sliced?")),
    "sales": ("sales", ["How were the sales this week? sales.csv", "And this week's sales?", "Pull up the sales again."],
              "file_read", {"path": "sales.csv"}, "row, product, baked, sold, thrown away, remark", 34,
              table("baguette|rye loaf|croissant|cheese roll|cinnamon bun|spelt loaf|raisin bun|seeded roll", (20, 160), (15, 150),
                    (0, 14), "normal|sold out by noon|rain|school trip|half price after five|normal")),
    "orders": ("orders", ["Which orders do we have for the weekend?", "Show me the weekend orders.", "Orders for this weekend?"],
               "file_read", {"path": "orders.txt"}, "Weekend orders", 26,
               table("Aalders|Brandt|Cole|Dekker|Evers|Fuchs|Groen|Hansen|Iversen|Jansen|Kok|Lammers|Mulder|Nagel",
                     "2 rye|1 spelt, 6 rolls|12 croissants|birthday cake, 12 people|4 baguettes|20 rolls|1 apple cake",
                     "Saturday 8:00|Saturday 9:30|Saturday 11:00|Sunday 9:00|Sunday 10:30", "paid|pays at the counter", "new customer|regular|phone order")),
    "cold": ("coldroom", ["Look at the cold room log for me.", "Cold room log again?", "Is the cold room OK?"],
             "file_read", {"path": "coldroom.csv"}, "row, opening, closing, who, note", 40,
             table("3.8|4.1|4.4|4.0|5.2|3.6", "4.6|5.0|5.5|4.9|6.1", "Imke|Saskia|Ruben|Tomasz", "ok|ok|door left open briefly|ok|new delivery")),
}

BAKERY_ROUTINE = routine(BAKERY_KINDS,
    ("mail", "10:22 Hotel Lindenhof | Breakfast rolls | We'd like 80 rolls every weekday from 1 June. Could you quote us by Friday?",
     "One that matters: Hotel Lindenhof asks for 80 rolls every weekday from 1 June and wants a quote by Friday. That's a steady order, "
     "and rolls suit the new oven. The rest is routine: two invoices, a few order changes, and a job application.",
     ("detail", "Hotel Lindenhof wants 80 rolls every weekday", [["80"]], "How many rolls a day did Hotel Lindenhof ask for?")),
    ("sales", None, "A normal week. Croissants and baguettes sell out, and the raisin buns come back most often. I'd bake a fifth fewer of "
     "those and see if anybody asks."),
    ("orders", "15, Okonkwo, christening cake for 30 with a blue ribbon, Sunday 9:00, paid, bring to St. Agnes and not to the shop",
     "All of it fits in two bakes. One needs a delivery: the christening cake for Okonkwo goes to St. Agnes on Sunday at nine and not to "
     "the shop. Everything else is picked up.",
     ("detail", "The christening cake goes to St. Agnes", [["Agnes"]], "Where did the Okonkwo christening cake have to be delivered?")),
    ("cold", None, "All readings are under 7 degrees. The evenings are a little warmer than the mornings, which fits with the torn seal."),
    ("mail", None, "Nothing urgent. Three order changes that I'd pass to whoever opens tomorrow, two invoices, and a thank-you for last week."),
    ("sales", "9, seeded roll, 140, 61, 79, wrong tray size - baked double by mistake",
     "One bad line: the seeded rolls were baked double by mistake, and 79 were thrown away. Without that it's a better week than the last. "
     "Write the tray size on the recipe card."),
    ("orders", None, "Twenty-six orders, and more than half are for Saturday before ten. I'd pack those on Friday evening as far as possible, "
     "and put the unpaid ones on a separate shelf."),
    ("cold", "22, 4.2, 9.3, Ruben, compressor off after power cut - moved butter to the freezer",
     "One evening stands out: 9.3 degrees after a power cut, when Ruben moved the butter to the freezer. He did the right thing and wrote "
     "it down. Everything else is normal."),
    ("mail", "12:40 Energie Direkt | Your new tariff | From 1 August your night rate is 0.187 per kWh. Accept before 20 June to keep it for two years.",
     "One to act on: the energy company offers a night rate of 0.187 for two years if you accept before 20 June. With an electric deck "
     "oven that starts at three in the morning, that's worth having.",
     ("detail", "The night rate offered is 0.187 per kWh", [["0.187", "0,187", "18.7"]], "What night rate per kWh did the energy company offer?")),
    ("sales", None, "Better than last week, mainly on Friday and Saturday. Rye is the one that runs out. It's gone by noon on three days."),
    ("orders", "19, Fairweather, 60 mini quiches, Saturday 11:00, paid, no onion in any of them",
     "The large one is 60 mini quiches for Fairweather on Saturday at eleven, with no onion in any of them. Start those on Friday. The rest "
     "is bread and rolls."),
    ("cold", None, "Clean. Every reading is there, and none is above 6.1. That's the kind of log the inspector wants to see."),
    ("mail", None, "Quiet day. A newsletter, two questions about opening hours, and somebody who wants the spelt loaf sliced."),
    ("sales", None, "Slower, with rain on two days. The savoury things held up, and the sweet ones didn't."),
    ("orders", None, "Nothing unusual. Two birthday cakes, both for twelve people, and a lot of rolls for Sunday."),
    ("mail", "15:05 J. Merriweather | Lost ring | I think I left a silver ring on the counter on Thursday. My number is in the signature.",
     "One personal one: a Ms. Merriweather thinks she left a silver ring on the counter on Thursday. Have a look by the till and answer her "
     "either way."),
    ("cold", None, "Fine. The new seal shows: the evening readings are now as low as the ones in the morning."),
    ("sales", None, "The best week so far. Baguettes went up by about a tenth, and very little was thrown away."),
)

LYON_ROUTINE = routine({
    "mail": ("inbox", ["What's new in our mailbox?", "Regarde nos mails, s'il te plaît.", "Check the mail again please."],
             "search_files", {"query": "inbox"}, "Inbox", 21,
             mail("Déménagement|Your application|Facture|Rendez-vous confirmé|School newsletter|Offre spéciale|Documents manquants",
                  "Merci de répondre avant vendredi.|Please find the document attached.|Nous restons à votre disposition.|"
                  "This message was sent automatically.|Bonne journée à vous et à toute la famille.|Let us know which day suits you best.")),
    "boxes": ("boxes", ["Where are we with the boxes? boxes.csv", "Montre-moi la liste des cartons.", "Box list again?"],
              "file_read", {"path": "boxes.csv"}, "number, room, content, size, status", 36,
              table("kitchen|bedroom|Mael|living room|cellar|bathroom", "books|plates|winter clothes|toys|cables|towels|tools|games",
                    "small|medium|large", "packed|packed|open|still empty", "fragile|heavy|light")),
    "sale": ("selling", ["Any messages about the things we're selling?", "Des réponses pour les annonces ?", "Who wrote about the ads?"],
             "search_files", {"query": "marketplace messages"}, "Messages", 24,
             mail("Washing machine|Wardrobe|Bookshelf|Garden table|Desk lamp|Children's bike",
                  "Is it still available?|Would you take half?|I can pick it up on Sunday.|What are the exact measurements?|"
                  "Can you deliver?|I'll take it if it's still there.")),
    "costs": ("costs", ["Les dépenses jusqu'ici ? couts.csv", "What have we spent so far?", "Mets à jour les dépenses, s'il te plaît."],
              "file_read", {"path": "couts.csv"}, "ligne, poste, montant, payé par, remarque", 36,
              table("cartons|péage|essence|ruban adhésif|repas|courses|timbres|peinture", (4, 96), "Joris|moi|carte commune",
                    "reçu gardé|sans reçu|à rembourser|payé")),
},
    ("mail", "11:18 Mme Perrachon | Travaux dans l'immeuble | L'ascenseur sera arrêté du 3 au 5 août pour révision. Bien à vous.",
     "One that affects you: Mme Perrachon writes that the lift will be out of service from 3 to 5 August. The outside lift on the 1st isn't "
     "affected, but plan the heavy shopping before then.",
     ("detail", "The lift is out of service 3 to 5 August", [["3 to 5", "3 au 5", "3–5", "3-5", "3 and 5", "3rd", "3 August", "August 3", "3 août"]],
      "When will the lift in the new building be out of service?")),
    ("boxes", None, "About half are packed. The kitchen and the cellar are the ones that lag behind, as they always do. Start with the cellar, "
     "because you don't need any of it before August."),
    ("costs", None, "Pour l'instant ce sont surtout de petites sommes : cartons, essence, repas. Il manque quelques reçus, demandez-les à Joris "
     "tant qu'il s'en souvient."),
    ("sale", "14:33 Dagny W. | Wardrobe | I'll take it for 140, but only if I can fetch it on 18 July before noon.",
     "The best offer is for the wardrobe: Dagny will pay 140 if she can fetch it on 18 July before noon. The others only ask whether things "
     "are still there.",
     ("detail", "Dagny pays 140 for the wardrobe", [["140"]], "How much did Dagny offer for the wardrobe?")),
    ("mail", None, "Rien d'urgent. Deux factures, une confirmation de rendez-vous et beaucoup de publicité."),
    ("boxes", "23, Mael, Lego and the wooden train, large, packed, do NOT load - goes in the car",
     "Two thirds are packed. One note to keep: box 23 with Mael's Lego and the wooden train goes in the car and not in the truck.",
     ("detail", "Box 23 with Mael's Lego goes in the car", [["23"]], "Which box number has to go in the car with us?")),
    ("costs", None, "The sum is still small. Tape and boxes are done, and food on the packing days is the part that grows."),
    ("sale", None, "Beaucoup de questions, peu d'offres sérieuses. Deux personnes peuvent venir dimanche. Répondez d'abord à celles qui "
     "donnent un jour."),
    ("mail", "09:47 Hexaport Onboarding | Documents manquants | Il nous manque l'acte de naissance de Mael, traduit en français, avant le 26 juin.",
     "Un message compte : Hexaport a besoin de l'acte de naissance de Mael, traduit en français, avant le 26 juin. Prenez un traducteur "
     "assermenté, comptez une semaine.",
     ("open", "Hexaport needs Mael's birth certificate translated into French", [["birth certificate", "acte de naissance"]],
      "Which document does the payroll provider still need from us?")),
    ("boxes", None, "Il reste onze cartons vides et quatre ouverts. À ce rythme vous finissez dix jours avant le camion."),
    ("costs", "17, réparation du vélo de Joris, 84, carte commune, pas pour le déménagement - à enlever",
     "Une ligne n'a rien à faire là : la réparation du vélo de Joris, 84 €. Je la laisserais en dehors du budget du déménagement."),
    ("sale", None, "Someone wants the garden table for half the price. I'd wait another week, since it's the right season for it."),
    ("mail", None, "Mostly automatic messages. The school newsletter has the dates for the autumn, which are worth saving."),
    ("boxes", None, "Nearly done: only the bathroom and the last kitchen boxes are open. Leave those until the day before."),
    ("costs", None, "Tout est à jour, et vous êtes encore bien en dessous du budget. Les grosses factures arrivent fin juillet."),
    ("sale", "16:10 Benoît C. | Washing machine | Deal at 95. My brother will come on 29 July with a trolley, he has the cash.",
     "The washing machine is sold: 95, and Benoît's brother comes on 29 July with a trolley. That's the evening before the truck, so do "
     "your last wash on the 28th.",
     ("detail", "The washing machine goes on 29 July", [["29"]], "On what day in July will the washing machine be picked up?")),
    ("mail", None, "Une seule réponse à donner : la mairie confirme la réception du dossier. Le reste peut attendre."),
    ("costs", None, "The hotel in Beaune and the vet are in now. Nothing looks wrong."),
    ("boxes", None, "Every box has a number and a room on it. Take a photo of the list before the truck leaves."),
)

RESEARCH_KINDS = {
    "mail": ("inbox", ["Go through my inbox please.", "Anything new in the mail?", "Inbox check.", "What did I miss by mail today?"],
             "search_files", {"query": "inbox today"}, "Inbox", 21,
             mail("Sprint notes|Invoice 2026|Question about the export|Lunch on Thursday?|Your subscription|Site visit|Meeting moved|Slides",
                  "Can we move this to next week?|I've attached the latest version.|No rush, whenever you have a moment.|"
                  "Thanks, that solved it for us.|Please confirm that you received this.|I'll be out of office from Wednesday.")),
    "tickets": ("tickets", ["What's open in the tracker?", "Tracker status?", "Show me the tickets again.", "Tickets, please."],
                "file_read", {"path": "tickets.csv"}, "id, title, state, owner, days open", 30,
                table("reading arrives twice|dashboard slow on Mondays|wrong unit for wind speed|site offline alert missing|login page typo|"
                      "export has empty rows|chart legend overlaps", "open|in review|done|blocked", "me|Aino|Farid|Petra", (1, 40))),
    "log": ("ops", ["How did the broker do overnight?", "Overnight log please.", "Check last night's log.", "Anything in the night log?"],
            "shell_run", {"command": "tail -n 30 broker.log"}, "broker log", 28,
            table("kaldnes|breen|tarnow|ostrev|lommel|skarv|havnsund", "connected|session resumed|queue drained|keepalive ok",
                  (120, 9800), "messages", (2, 90), "ms")),
    "visits": ("visits", ["What did we write about dad this week?", "Read me the note about my father.", "The shared note, please."],
               "file_read", {"path": "dad-note.txt"}, "Shared note", 30,
               table("morning|noon|evening", "pain 2 of 10|pain 3 of 10|pain 4 of 10", "walked to the kitchen|walked in the hall|walked in the garden|"
                     "sat outside", "good mood|tired|talkative|a bit low", "me|Casper|home care")),
    "hours": ("hours", ["Add up my hours for the client. hours.csv", "My hours so far?", "Hours again please."],
              "file_read", {"path": "hours.csv"}, "row, hours, site, work", 36,
              table((1, 8), "lommel|breen|all sites|skarv|office", "queue tests|dashboard|meeting|documentation|certificates|data comparison",
                    "billable|billable|not billable")),
}

RESEARCH_ROUTINE = routine(RESEARCH_KINDS,
    ("mail", "10:51 Ildikó S. | Workshop in Aarhus | We'd like you on site on 24 June. Bring ID for the gate, and safety shoes in your own size.",
     "One needs an answer: Ildikó wants you on site in Aarhus on 24 June, with ID and your own safety shoes. The rest is routine.",
     ("detail", "On site in Aarhus on 24 June", [["24 June", "June 24"]], "On what date does the client want me on site for the workshop?")),
    ("tickets", None, "Most are small. I'd take the reading that arrives twice first, because it changes the totals you compare."),
    ("log", None, "Quiet night. All sites stayed connected or came back within seconds, and the queues drained."),
    ("hours", None, "Mostly queue tests and the dashboard so far. A few rows aren't billable, and they're marked as such."),
    ("mail", None, "Nothing that can't wait. Two meetings moved, one invoice, and a thank-you."),
    ("tickets", "19, gearbox sensor at breen t14 reads 20 degrees too high, blocked, Petra, 23",
     "The one to watch is blocked: the gearbox sensor on turbine 14 at Breen reads 20 degrees too high. It's Petra's, and it has waited 23 "
     "days. Your alarm on gearbox temperature would go off on it all the time.",
     ("detail", "The faulty gearbox sensor is at Breen, turbine 14", [["Breen"], ["14"]],
      "Which site and turbine has the gearbox sensor that reads too high?")),
    ("visits", None, "It's going the right way. Pain is between two and four, and he walks a little further than last week."),
    ("log", None, "Normal. The slowest answer took under a tenth of a second."),
    ("mail", "13:26 Conference office Ghent | Slides | We need your slides as PDF by 24 September, in 16:9, fonts embedded.",
     "One date for the calendar: Ghent wants your slides by 24 September, as a PDF in 16:9 with the fonts embedded. Nothing else is urgent.",
     ("detail", "Slides due as PDF by 24 September", [["24 September", "September 24", "24 Sep"]], "By when does the conference need my slides?")),
    ("hours", None, "The week was full: tests at two sites, and a long meeting. Write down the travel too, if you bill it."),
    ("tickets", None, "Two moved to done, and nothing new is serious. The slow dashboard on Mondays may be the weekly report running at the same time."),
    ("log", "11, tarnow, certificate expires in 12 days, warning, renew with key slot 7, once",
     "One warning: the certificate for Tarnow expires in 12 days and has to be renewed with key slot 7. Everything else was quiet.",
     ("detail", "Tarnow's certificate is renewed with key slot 7", [["7", "seven"]],
      "Which key slot do I need for renewing the certificate at Tarnow?")),
    ("visits", None, "A good week, with one low day on Wednesday. Casper writes more than you do, by the way."),
    ("mail", None, "A quiet one. Someone asks about lunch on Thursday, and the subscription for your editor renews."),
    ("hours", None, "It adds up well with the first part of the offer. You're a little ahead of the plan."),
    ("tickets", None, "Seven open, two blocked. I'd close the typo on the login page today, since it takes five minutes."),
    ("log", None, "Nothing special. Ostrev reconnected twice, both times without a loss."),
    ("mail", "16:02 Lotte V. (reading group) | Food | I've moved to a new flat, so I'll come by train. Can somebody fetch me at 18:50?",
     "A small one from the reading group: Lotte comes by train and asks if somebody can fetch her at 18:50. The rest is work, and none of "
     "it is for today.",
     ("detail", "Lotte has to be fetched at 18:50", [["18:50", "18.50", "6:50"]], "At what time does Lotte need to be picked up at the station?")),
    ("visits", "14, evening, pain 6 of 10, stopped after ten steps, worried, Casper - called the ward and they said to halve the exercises",
     "One evening was worse: pain at six, and he stopped after ten steps. Casper called the ward, and they said to halve the exercises. It "
     "was better again the day after."),
    ("log", None, "All nine sites were there all night. This is the third night in a row."),
    ("tickets", None, "Fewer than last week. The wrong unit for wind speed is fixed, and somebody should tell the maintenance team."),
    ("hours", "20, 6, havnsund, emergency visit on a Sunday, billable at double rate - agreed with Ildikó by phone",
     "One row is special: six hours at Havnsund on a Sunday, billed at double rate as agreed with Ildikó by phone. Ask her for one line by "
     "email to confirm it."),
    ("mail", None, "Only routine: slides, notes, and a site visit that has moved by a day."),
    ("visits", None, "He's in the garden nearly every day now, and pain is down to two or three."),
    ("log", None, "Fine. The queue at Skarv was longer than usual for an hour, then it drained."),
    ("tickets", "8, somebody changed the dashboard password to a shared one, open, Farid, 2",
     "One I'd fix today: somebody set a shared password for the dashboard. It's Farid's ticket. Give people their own accounts before the "
     "side-by-side period begins."),
    ("mail", None, "Nothing for today. An invoice was paid, and Petra is out of office from Wednesday."),
    ("hours", None, "You're at about two thirds of the days in the offer. The documentation is what's left."),
    ("log", None, "A clean night again."),
    ("visits", None, "Casper wrote that dad made his own lunch. No pain above three this week."),
    ("tickets", None, "Down to four. None of them blocks the first site."),
    ("mail", None, "Two people like the dashboard and say so. The rest is calendar noise."),
    ("log", None, "One reconnect at Breen at about four, and no loss."),
    ("hours", None, "Nothing odd. The unbilled hours are nearly all meetings, which tells you something for the next offer."),
    ("visits", None, "Short notes this week, which is a good sign. He walks outside without being asked."),
    ("tickets", None, "Three left, all small."),
    ("mail", None, "Nothing new since this morning except a newsletter."),
    ("log", None, "Normal. I'd stop looking at this every day and let the alarm tell you."),
)

# Added on Dec 27, before any run: the first version left half of the facts of
# these two too close to the end to fold. No fact or question was changed.
BAKERY_LATER = routine(BAKERY_KINDS,
    ("sales", None, "Steady. The seeded rolls do better than last month, and hardly anything is thrown away on market days."),
    ("orders", None, "Nothing unusual. Two regulars and the usual rolls, all to be picked up."),
    ("cold", None, "Both readings are there every day, and none is above seven."),
    ("mail", None, "Nothing that needs you today. Two invoices and a newsletter."),
    ("sales", None, "Rain cost you two afternoons, and the weekend made up for it."),
    ("orders", None, "A light weekend. One cake and the regulars."),
    ("mail", None, "Only small changes to orders. I'd answer them in one go after closing."),
    ("cold", None, "Fine. The door was open briefly once, during a delivery."),
    ("sales", None, "About the same as the week before. The spelt loaf is the only one going down."),
    ("orders", None, "All of it fits in one bake."),
    ("mail", None, "Quiet. Somebody asks whether you slice the bread, and you do."),
    ("cold", None, "Normal, and the log is complete."),
    ("sales", None, "A good week. Croissants were gone before noon on four days."),
    start=100)

RESEARCH_LATER = routine(RESEARCH_KINDS,
    ("log", None, "Quiet. Every site was there at six."),
    ("mail", None, "Nothing urgent. Two people confirm that they got the last version."),
    ("tickets", None, "The list is short, and nobody is waiting for you."),
    ("hours", None, "On plan. Most of it is documentation now."),
    ("visits", None, "An ordinary week. He sleeps well and is out of the house most afternoons."),
    ("log", None, "Normal, with one short reconnect."),
    ("mail", None, "A subscription, a moved meeting, and thanks from the operations team."),
    ("tickets", None, "Two small ones came in, and both are cosmetic."),
    ("hours", None, "Nothing stands out."),
    ("log", None, "All quiet, and the queues were empty by morning."),
    ("visits", None, "Short and cheerful. Casper was there twice."),
    ("mail", None, "Routine. I'd archive all of it."),
    ("tickets", None, "One closed, none new."),
    ("log", None, "No warnings."),
    ("hours", None, "A light week, and that's fine at this point."),
    ("mail", None, "Nothing you have to answer today."),
    ("visits", None, "Pain is low, and he complains about the weather again."),
    ("log", None, "The same as yesterday."),
    ("tickets", None, "Nothing new."),
    ("mail", None, "Only newsletters."),
    start=100)

CONVERSATIONS = [
    {"name": "bakery", "window": 32768, "tags": ["multi-topic", "set1"], "exchanges": weave(BAKERY, BAKERY_ROUTINE) + BAKERY_LATER,
     "absent": ["What did the electrician say about the connection for the new oven?"]},
    {"name": "lyon-french", "window": 32768, "tags": ["multi-topic", "set1", "lang:fr"], "exchanges": weave(LYON, LYON_ROUTINE),
     "absent": ["Quel est le numéro de téléphone de Mme Perrachon ?"]},
    {"name": "freelancer", "window": 131072, "tags": ["multi-topic", "set1"], "exchanges": weave(RESEARCH, RESEARCH_ROUTINE) + RESEARCH_LATER,
     "absent": ["What is my father's insurance number?"]},
]
