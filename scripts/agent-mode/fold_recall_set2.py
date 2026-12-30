"""Fold recall set 2. Written before any run of set 1 or set 2. See
build_fold_recall_cases.py."""

from fold_recall_text import mail, pick, routine, rows, say, table, weave

THEATRE = [
    say("play", "I run a small amateur theatre. We need a play for November: nine actors, two of them teenagers, and a tiny stage.",
        "Look for an ensemble play with many short scenes and hardly any set. Three that fit nine people: 'Our Town', which needs two "
        "ladders and some chairs. 'The Government Inspector', loud and funny, with small parts that are all worth playing. 'Under Milk "
        "Wood', which is mostly voices and forgives a tiny stage. The teenagers get real parts in the first two. Ask your group which "
        "one they'd like to rehearse twenty times, not which one they'd like to see."),
    say("play", "The Government Inspector. We play it on 13, 14, 20 and 21 November.",
        "'The Government Inspector', on 13, 14, 20 and 21 November. Two weekends are good, because the second one sells through people "
        "who saw the first. Choose the translation before you do anything else, since rights and length depend on it. Aim for two "
        "hours with an interval. Count back from the 13th: the set stands a week before, and texts are known a month before.",
        ("decision", "The Government Inspector, first night 13 November", [["Inspector"], ["13"]],
         "Which play are we doing, and on what date in November is the first night?")),
    say("rights", "Who do I ask for the rights? The translation is by Merrivale, from 1987.",
        "The original is free, but the 1987 translation isn't. Write to the publisher named in the book, in the department for amateur "
        "rights. Tell them the number of performances, the seats, the ticket price, and whether you cut anything. Ask for the fee per "
        "performance and whether you may print the text for the actors. Don't announce the play before you have it in writing."),
    say("rights", "They want 62 per performance, and cuts are allowed up to ten percent.",
        "62 for each of four performances makes 248, which is fair. Ten percent is about twelve minutes, enough to tighten the third "
        "act. Mark the cuts in one book and have everybody copy them from it. Pay for all four now, and keep the letter in the folder "
        "for the hall, because somebody will ask for it.",
        ("detail", "The rights cost 62 per performance", [["62"]], "How much do the rights cost for each performance?")),
    say("cast", "How do I handle auditions without hurting people? Everybody knows everybody.",
        "Let everyone read in pairs, in front of the group, and let everybody read at least three parts, some of them the wrong ones. It "
        "becomes an evening and not an exam. Ask each person in private which part they want, which they'd accept, and which evenings "
        "they can't come. Then cast it with one other person and announce everything at once, in writing. If someone is hurt, call "
        "them the same day."),
    say("cast", "Done. Lorcan plays the inspector and Mireille the mayor. We made the mayor a woman.",
        "Lorcan as the inspector and Mireille as the mayor. A woman as mayor works very well, since it makes the flattery sharper. Go "
        "through the text for every 'sir' and 'Anton', and check the scenes with the wife: a husband there changes some jokes, mostly "
        "for the better. Tell the publisher, because some see it as more than a cut.",
        ("decision", "Lorcan is the inspector, Mireille the mayor", [["Lorcan"], ["Mireille"]],
         "Who plays the two leading parts in our play?")),
    say("cast", "Fenna is 15 and can only rehearse until 20:30. Her mother was clear about that.",
        "Then put every scene with Fenna before the break, and let her go at 20:15, so that half past eight is really half past eight. "
        "Write it on the plan, so nobody asks her to stay 'just for one more'. For the performance nights, talk to her mother now. "
        "Those end after ten, and a yes in June is easier to get than one in November.",
        ("detail", "Fenna can rehearse until 20:30", [["20:30", "8:30", "20.30", "half past eight"]],
         "Until what time in the evening can Fenna rehearse?")),
    say("hall", "I need to compare the halls. halls.txt",
        "The parish hall wins. It has a real stage with a curtain, it's free on both weekends, and you may leave the set standing in "
        "between. The school is cheaper, but you'd have to clear everything out each night. For a play with doors that slam, a set that "
        "stays up is worth more than the difference in rent.",
        ("detail", "The parish hall's fuse limit is 3,600 watts per circuit", [["3,600", "3600", "3.6", "3.600"]],
         "What is the most power we may use per circuit in the parish hall?"),
        tools=[("file_read", {"path": "halls.txt"},
            "PARISH HALL\nStage 6.2 by 4.1 m, curtain by hand, 96 seats\nFree 9 to 22 November\nRent 165 a night, set may stay\n"
            "Electricity: two circuits, 3,600 watts each at most. The kitchen is on the second one.\nKeys: Mrs. Abernathy, mornings only\n\n"
            "SCHOOL AULA\nNo raised stage, 140 seats\nFree 13, 14, 20 November, not the 21st\nRent 90 a night, clear out every evening\n"
            "Electricity: no limit named\nKeys: caretaker until 22:00\n\nOLD CINEMA\nStage 8 by 3 m, 210 seats, balcony closed\n"
            "Free both weekends\nRent 420 a night\nElectricity: own technician required, 35 an hour")]),
    say("hall", "Parish hall. I booked it from 9 to 22 November.",
        "The parish hall from 9 to 22 November. That gives you four evenings in the hall before the first night. Use the first for "
        "building, the second for light, and two for full runs. Ask whether the choir uses the room in those weeks, because that's the "
        "usual surprise in a parish hall. And collect the key in the morning.",
        ("decision", "Parish hall, 9 to 22 November", [["parish"], ["9 to 22", "9–22", "9-22", "9 November", "November 9"]],
         "Which hall did we book, and for which period?")),
    say("set", "The play needs at least three doors. How do we do that on six metres?",
        "Use one wall with three doors in it, slightly angled, and play everything in front of it. Doors have to be real: solid, on "
        "frames braced from behind, opening away from the audience. A slam that shakes the wall kills the joke. Two people can build it "
        "over three Saturdays from old interior doors, which people give away. Change the room with one piece of furniture and the "
        "light, and don't try to change the wall."),
    say("set", "Osric builds it. He has two doors already and needs one more, 83 cm wide.",
        "Osric has two and needs a third one of 83 cm. Look at the reuse centre and ask in the group, since somebody always has one in "
        "the shed. All three should have the same height, or the wall looks like a mistake. Have him build it in sections of at most "
        "120 cm, so it fits through the hall's side entrance and in one van.",
        ("open", "Osric needs a third door, 83 cm wide", [["door"], ["83", "third", "one more"]],
         "What does Osric still need before he can finish building?")),
    say("costumes", "Costumes: 1830s Russia, or something else? We have a budget of 400 for all of them.",
        "With 400 for nine people, don't try the real 1830s. It always looks rented. Choose a small town in the 1950s: suits, hats, "
        "aprons, and one uniform, all from charity shops. It suits corruption and gossip just as well. One rule holds it together: only "
        "browns and greens for the town, and one bright colour for the inspector."),
    say("costumes", "Love it. 1950s, town in brown and green, and Lorcan gets a mustard yellow coat.",
        "The 1950s, with the town in brown and green and Lorcan in a mustard yellow coat. The audience will find him on that tiny stage "
        "at once. Buy the coat first, because it's the hardest one to find, and everything else follows its colour. Let everyone bring "
        "shoes of their own by September and rehearse in them. Shoes change how people walk more than any note from you.",
        ("decision", "1950s costumes, mustard yellow coat for Lorcan", [["1950", "fifties", "50s"], ["mustard", "yellow"]],
         "What period are the costumes, and what colour is the inspector's coat?")),
    say("tickets", "What should a ticket cost? Last year it was 9.",
        "12, with 7 for anybody under 18. You have 96 seats and four nights, so if you fill two thirds, that's about 2,800. From 9 to 12 "
        "is a step people accept if the poster looks good. Sell online with a link and keep fifteen at the door, for those who never "
        "book. Give each actor two free tickets, not more, and only for the first weekend."),
    say("tickets", "12 and 7 it is. Sales open on 1 October.",
        "12 and 7, with sales from 1 October. Tell the group two weeks before, so they can bring the first hundred people. Watch the "
        "first Friday. If it's thin a week ahead, ask three local shops for a window and offer the school a group price. Don't lower "
        "the price later. People who paid it talk to each other.",
        ("decision", "Tickets at 12 and 7, on sale from 1 October", [["12"], ["7"], ["October", "Oct"]],
         "What do our tickets cost, and when does the sale start?")),
    say("dog", "My own thing: my dog Pickle limps after long walks. He's nine. Front left leg.",
        "At nine, a front leg that limps after long walks and is fine the next morning is often the elbow or the shoulder. Do shorter "
        "walks, three a day, on soft ground, and no ball throwing, since the braking is what hurts. Film him walking toward you and away "
        "on a flat street. That helps the vet more than an examination on a slippery floor. If he limps in the morning too, or holds the "
        "leg up, don't wait."),
    say("dog", "Vet says arthritis in the elbow. 25 mg of Carprodyl a day, with food, and lose two kilos.",
        "Arthritis, then, with 25 mg of Carprodyl a day with food. Watch for a poor appetite or a dark stool, and call if you see "
        "either. Two kilos matter more than the pill: weigh his food for once, take away a quarter, and count the treats. Swimming is "
        "the best exercise for him. Weigh him every other Sunday on the same scale.",
        ("detail", "Pickle takes 25 mg of Carprodyl", [["25"], ["Carprodyl"]], "Which medicine does my dog get, and how much a day?")),
    say("light", "We own eight old lamps of 1,000 watts each. Is that a problem in the parish hall?",
        "Yes. Eight at 1,000 is 8,000 watts, and the hall gives you two circuits with a limit each. You could run three on each at "
        "most, and nobody could boil water. Rent LED lamps instead. Six of them use under 1,000 watts together, they stay cool on a "
        "small stage, and they change colour. Keep one old lamp for the end, where a warm light from one side is worth it."),
    say("light", "Renting six LED ones from Brightside, 210 for the two weeks. Hanneke runs the light.",
        "Six LED lamps from Brightside for 210, with Hanneke at the desk. Let her come to rehearsals from October, with the text, so she "
        "knows where people stand. Keep it to about twelve changes. In a comedy, light should be bright and leave people alone. Ask "
        "Brightside for the cables and one spare lamp in the same price.",
        ("decision", "Six LED lamps from Brightside, Hanneke runs the light", [["Brightside"], ["Hanneke"]],
         "Where do we rent the lamps, and who operates them?")),
    say("safety", "Do we need someone from the fire service there?",
        "For 96 seats, usually not, but the town decides. Write to them with a plan of the hall, showing seats, exits, and the set. Two "
        "things they always look at: a free way of 1.20 metres to each exit, and whether the fabric on stage is flame-resistant. Name "
        "two people per night who know where the extinguishers are and who open the doors. Actors can't be those two."),
    say("safety", "The town hasn't answered my letter about the seating plan.",
        "Open, then: the town's answer about the seating plan. Call and don't write again, and ask for the name of whoever has it on the "
        "desk. If it isn't settled by the middle of October, you risk having to take out a row after the tickets are sold. Until then, "
        "sell only 88 of the 96 seats.",
        ("open", "The town has to answer about the seating plan", [["seating", "seat"]],
         "Which answer am I still waiting for from the town?")),
    say("poster", "My nephew drew a poster. A rat with a briefcase. Too much?",
        "No, it's good. A rat with a briefcase says comedy, money, and lies in one picture, and people will remember it. Keep the text to "
        "five things: title, dates, place, price, and the link. The title should be readable from across a street. Print sixty in A3 and "
        "put them where people wait: bakeries, bus stops, the dentist."),
    say("poster", "Printing at Koppel & Zoon, 60 pieces for 74. They're ready on 22 September.",
        "Sixty posters from Koppel & Zoon for 74, ready on 22 September. That leaves a week before the sale begins. Check the dates and "
        "the link on the proof by reading them out loud to someone else. Divide the town into six streets and give each actor one, with "
        "a photo as proof. It sounds strict, and it works.",
        ("detail", "The posters are ready on 22 September", [["22"]], "On which day in September can I pick up the posters?")),
    say("cast", "Mireille wants to change the ending. She wants the mayor to laugh and not to cry.",
        "Try it. The famous line where the mayor asks the audience what they're laughing at works from both sides. If she laughs first, "
        "alone and too long, it gets darker than crying. The danger is that the audience laughs along and misses the turn. So she has to "
        "stop suddenly. Rehearse both versions in the same evening, and let someone who doesn't know the play tell you which one hurt."),
    say("party", "After the last night we want to eat together, about 30 people. At the hall?",
        "At the hall, since everyone is there and nobody wants to go home. The set has to come down first, though, or it won't come down "
        "at all. An hour of work with thirty people, then food. A big pot of soup, bread, and cheese, made the day before. Ask Mrs. "
        "Abernathy whether the kitchen is included, and how late you may stay."),
    say("party", "She says until 1 a.m., and we have to mop the floor. Soup is good, Osric's lentil soup.",
        "Until one in the morning, with the floor mopped, and Osric makes his lentil soup. For 30 people that's about 12 litres. Put two "
        "people on the floor before the party starts to feel like the end, around half past midnight. Say thank you by name, to those "
        "behind the stage first. Then hand the coat to Lorcan. He'll want to keep it.",
        ("decision", "Osric's lentil soup for the party, until 1 a.m.", [["lentil"], ["1 a.m", "1 am", "1:00", "one in the morning", "01:00", "1am"]],
         "What do we eat at the closing party, and how late may we stay?")),
]

OLIVE = [
    say("supplier", "I want to import olive oil from Portugal and sell it to restaurants here in Rotterdam. Small, maybe 1,000 litres at first. Is that sensible?",
        "It can be, if you sell a story and a steady taste and not a low price. 1,000 litres is about one pallet and a half in tins of "
        "five litres. Restaurants change oil rarely, so you need about eight kitchens that use 10 litres a month. Before you buy, visit "
        "ten and leave a sample. If four of them order in writing, buy the first pallet. Work with one producer, with this year's "
        "harvest date on the tin."),
    say("supplier", "Vê os produtores que guardei, por favor: produtores.txt",
        "Dois parecem certos para começar. A Quinta do Zambujal vende pequenas quantidades e tem análise de cada lote. O Lagar da Ribeira é "
        "mais barato, mas pede um mínimo de duas paletes. Os outros ou só vendem engarrafado, ou não dizem a data da colheita. Eu pedia "
        "amostras aos dois e provava com pão, sem saber qual é qual.",
        ("detail", "A acidez da Quinta do Zambujal é 0,17", [["0,17", "0.17"]], "Qual é a acidez do azeite da Quinta do Zambujal?"),
        tools=[("file_read", {"path": "produtores.txt"}, rows("Produtores", 28,
            lambda r, i: f"{i + 1}. {pick(r, 'Herdade|Quinta|Lagar|Casa')} {pick(r, 'do Vale|da Serra|de São Bento|dos Moinhos|do Monte|da Fonte')}: "
                         f"{pick(r, 'Galega|Cobrançosa|Picual|Arbequina|lote misto')}, {r.randint(52, 96) / 10:.2f} € por litro, mínimo "
                         f"{r.choice([200, 300, 500, 1000])} litros, {pick(r, 'só garrafas|latas de 5 litros|a granel|latas e garrafas')}.", 23,
            {12: "13. Quinta do Zambujal, perto de Moura: Galega e Cobrançosa, 7,35 € por litro, mínimo 300 litros, latas de 5 litros, "
                 "acidez 0,17, análise por lote. Falar com Leonor Quaresma.",
             20: "21. Lagar da Ribeira, Mirandela: 6,10 € por litro, mínimo duas paletes, latas de 5 litros, acidez 0,30."}))]),
    say("supplier", "Provei os dois. Fico com a Quinta do Zambujal, 600 litros para começar.",
        "Quinta do Zambujal, com 600 litros na primeira encomenda. São 120 latas de cinco litros, cabem numa palete. Peça à Leonor que "
        "guarde uma lata do mesmo lote, para comparar se um cliente reclamar. Combine por escrito o lote, a data da colheita, e quem paga "
        "se uma lata chegar amassada. Pague metade agora e metade quando a palete sair.",
        ("decision", "Quinta do Zambujal, 600 litros", [["Zambujal"], ["600"]],
         "Which producer did I choose, and how much do I order first?")),
    say("transport", "How do I get a pallet from Moura to Rotterdam?",
        "By groupage: your pallet shares a truck with others. It takes five to eight days and costs about 180 to 260. Ask for a pallet "
        "with edge protection and film, no stacking, and delivery with a tail lift, if you don't have a loading dock. Avoid July and "
        "August, since a truck in the sun gets hot, and heat ages the oil. Late September is better. Take photos before you sign for it."),
    say("transport", "Transvasco does it for 215, pickup on 28 September.",
        "Transvasco for 215, with pickup on 28 September. Expect it between 5 and 7 October. Send them the exact size and weight: 120 by "
        "80 cm, about 1.40 m high, close to 620 kg. Then have Leonor confirm that someone is there to load it. Insurance on a groupage "
        "truck covers very little per kilo, so ask what full cover would cost.",
        ("decision", "Transvasco for 215, pickup on 28 September", [["Transvasco"], ["28"]],
         "Who transports the pallet, and on what day in September is it picked up?")),
    say("legal", "What do I need legally to sell food here?",
        "Register with the Chamber of Commerce, and with the food authority as a food business. Registering is free and quick. You need a "
        "simple hygiene plan for storing and moving closed tins, and a way to trace each lot: from whom, to whom, and when. A spreadsheet "
        "does it. The label has to be in Dutch, with the origin, the category, the best-before date, and how to store it. From inside the "
        "EU there's no customs duty, but your VAT return has to show the purchase."),
    say("legal", "Registered. The name is Azul & Oak, and the food authority number is NL-40718.",
        "Azul & Oak, registered with the food authority as NL-40718. Put that number on your invoices, since restaurant chains ask for "
        "it. Reserve the web address today, before you tell more people the name. And check the name once in the trademark register for "
        "class 29, which covers oils. It takes ten minutes, and it's much cheaper than a letter from a lawyer.",
        ("detail", "The food authority number is NL-40718", [["40718"]], "What is our registration number with the food authority?")),
    say("legal", "O rótulo em neerlandês ainda não está pronto. A Leonor precisa dele até 10 de setembro.",
        "Fica em aberto, então: o rótulo em neerlandês, para a Leonor, até 10 de setembro. O texto tem de ter a categoria completa, a "
        "origem, o lote, a validade, o volume, a morada, e a frase sobre guardar longe da luz e do calor. As letras têm altura mínima, por "
        "isso deixe espaço. Peça a alguém neerlandês que o leia antes de mandar imprimir.",
        ("open", "O rótulo em neerlandês para a Leonor até 10 de setembro", [["rótulo", "label"]],
         "What does Leonor still need from me before September 10?")),
    say("price", "Compro a 7,35. A quanto vendo aos restaurantes?",
        "Some primeiro: 7,35 pelo azeite, cerca de 0,36 de transporte, 0,40 de rótulos e perdas, e 0,60 de entrega na cidade. Dá perto de "
        "8,70 por litro. Com uma margem de 30% fica em 12,40, ou 62 € por lata. Um restaurante compara com 9 ou 10 € por litro do "
        "grossista. Por isso venda-o para acabar os pratos e para a mesa, não para fritar."),
    say("price", "61 euros por lata, e 57 a partir de seis latas.",
        "61 € por lata, e 57 € a partir de seis. Em seis latas ainda ganha perto de 80 €. Escreva os preços sem IVA, com a data até quando "
        "valem, por exemplo o fim de março. Não dê desconto a quem pede só uma lata, ofereça antes uma prova para a equipa da cozinha. "
        "Isso vende mais do que quatro euros.",
        ("decision", "61 por lata, 57 a partir de seis", [["61"], ["57"]], "What do restaurants pay per tin, with and without the volume discount?")),
    say("storage", "Where do I keep 120 tins? I have a garage, but it gets warm in summer.",
        "Not in the garage in summer. Oil wants 14 to 18 degrees, dark, and no smells. For one pallet, look for a shared storage place "
        "with a cool room, or ask a wine merchant for a corner. Wine wants the same climate, and he may become a customer. Expect 40 to 70 "
        "a month. You need access on weekday mornings, because that's when kitchens call and say they've run out."),
    say("storage", "A wine merchant called Terpstra rents me a corner for 45 a month. Gate code 6619.",
        "A corner at Terpstra's for 45 a month, with gate code 6619. Put the tins on the pallet and not on the floor, and first in, first "
        "out. Agree on one page about who's liable if a pipe leaks, and whether his insurance covers other people's goods. It usually "
        "doesn't. Bring him the first tin. A wine merchant who likes your oil talks about it all day.",
        ("detail", "The gate code at Terpstra's is 6619", [["6619"]], "What is the gate code for the storage?")),
    say("customers", "I visited ten restaurants. Which ones should I follow up first? visits.csv",
        "Four are warm. Bistro Maaskant asked for a price list, and Lotus Noord wants to try it for a month. Two others liked it but buy "
        "through a wholesaler until the new year. I'd call Maaskant first, before eleven in the morning, and bring the price list "
        "yourself.",
        ("detail", "The chef at Bistro Maaskant is Ilse Vroom", [["Vroom", "Ilse"]], "What is the name of the chef at Bistro Maaskant?"),
        tools=[("file_read", {"path": "visits.csv"}, rows("restaurant,date,spoke with,reaction,oil now,next step", 26,
            lambda r, i: f"{pick(r, 'Kade|Zuid|De Kelk|Santé|Havenhuis|Pluk|Brasa|Noordzij')} {i + 1},2026-08-{1 + i:02d},{pick(r, 'owner|waiter|cook|nobody')},"
                         f"{pick(r, 'polite|not interested|too expensive|call in winter|liked it')},{pick(r, 'wholesale|own import|sunflower|unknown')},"
                         f"{pick(r, 'none|call again|send mail')}", 37,
            {6: "Bistro Maaskant,2026-08-07,chef Ilse Vroom,very keen - uses 14 litres a month,wholesale,send price list - call before 11",
             15: "Lotus Noord,2026-08-16,owner Mr. Pham,wants a trial month,own import,bring two tins"}))]),
    say("customers", "Maaskant ordered three tins a month, for a year. Fixed!",
        "Your first customer: Bistro Maaskant, three tins a month for a year. Put it on one page: three tins, the price, delivery in the "
        "first week, and one month's notice. Three tins is just their use, so they won't stockpile. Ask Ilse whether you may name the "
        "restaurant to others. One known name opens more doors than ten samples.",
        ("decision", "Bistro Maaskant takes three tins a month", [["three", "3"]], "How many tins a month does Bistro Maaskant take?")),
    say("customers", "O Sr. Pham do Lotus Noord ainda não disse se continua depois do mês de prova.",
        "Então está em aberto: o Sr. Pham tem de dizer se continua depois do mês de prova. Passe por lá na última semana, numa tarde calma, "
        "e pergunte o que a cozinha achou, não se quer comprar. Se houver metade da lata por usar, o problema é o hábito. Mostre-lhe um "
        "prato em que faz diferença, por exemplo com tofu frio ou com peixe cru.",
        ("open", "Mr. Pham has to say whether he continues after the trial", [["Pham", "Lotus"]],
         "Which customer has not decided yet?")),
    say("language", "Quero melhorar o meu neerlandês para vender. Tenho duas horas por semana. Como faço?",
        "Uma hora com uma pessoa, e uma hora sozinho repartida em dez minutos por dia. Com a pessoa, treine só as suas situações: "
        "apresentar-se, falar do azeite, ouvir um não, combinar a entrega. Grave as frases e repita-as no caminho. Aprenda trinta palavras "
        "de cozinha antes da gramática. E peça às pessoas que não mudem para inglês, porque em Roterdão mudam logo."),
    say("language", "Encontrei uma professora, a Wietske, às segundas às 19 h.",
        "A Wietske, às segundas às 19 h. Leve-lhe na primeira aula a sua lista de preços e o rótulo, e faça de conta que ela é a chefe de "
        "cozinha. Peça-lhe que corrija só o que impede de perceber. Ao fim de seis semanas, faça uma visita a um restaurante só em "
        "neerlandês e conte-lhe como correu. É melhor do que um exame.",
        ("detail", "A aula com a Wietske é às segundas às 19 h", [["segunda", "Monday"], ["19", "7 p", "7:00 p"]],
         "When is my Dutch lesson with Wietske?")),
    say("bike", "Can I deliver by cargo bike? Six tins weigh about 28 kilos.",
        "Easily. An electric cargo bike carries 80 to 100 kilos, so twelve tins with a margin. Within the ring you're faster than a van, "
        "and you can stop in front of the door. Rent one by the day until you have more than eight customers. Put a rubber mat under the "
        "tins, and strap them. A tin that slides gets a dent, and a cook sends back a dented tin."),
    say("bike", "I'll rent one every Tuesday at Rijwiel Oost for 27 a day.",
        "Tuesdays, at Rijwiel Oost for 27 a day. One fixed delivery day is good for you and for the kitchens: they order by Sunday "
        "evening, and you ride on Tuesday before eleven. Say so on the price list. If someone runs out on a Thursday, bring one tin "
        "anyway the first time, and mention the Tuesday.",
        ("decision", "Deliver every Tuesday with a bike from Rijwiel Oost", [["Tuesday", "terça"], ["Rijwiel"]],
         "On which day do I deliver, and where do I rent the bike?")),
    say("money", "How much money do I need to start? I have 9,000 saved.",
        "Roughly: oil for 600 litres 4,410, transport 215, labels 240, storage for six months 270, insurance 350, samples and bike 400, "
        "the website 150, and VAT that you pay before you get it back. That's about 6,300. So 9,000 is enough, if you don't order the "
        "second pallet before two thirds of the first is sold. Keep 2,000 untouched. Restaurants pay late."),
    say("money", "Then 2,000 stays in a separate account, and invoices are due in 14 days.",
        "2,000 in a separate account, and 14 days on every invoice. Send the invoice on the day of delivery, by email, to the person who "
        "pays and not to the kitchen. Remind them in a friendly way on day 15, and call on day 21. If somebody is over 30 days late twice, "
        "they pay on delivery from then on. Say it calmly, and mean it.",
        ("decision", "2,000 in reserve, invoices due in 14 days", [["2,000", "2000", "2.000", "2 000"], ["14"]],
         "How much do I keep in reserve, and what is the payment term on our invoices?")),
    say("fair", "Há uma feira de produtos em Haarlem no dia 25 de outubro. Um lugar custa 130. Vale a pena?",
        "Como publicidade talvez, como venda não. Em feiras compram garrafas pequenas para oferecer, e o senhor só tem latas de cinco "
        "litros. Se for, leve quarenta garrafas de 250 ml, uma prova com pão, e um caderno para os contactos de restaurantes. Com 130 do "
        "lugar mais o comboio, precisa de vender umas trinta garrafas para não perder dinheiro."),
    say("fair", "Este ano não vou. Talvez no próximo.",
        "Este ano sem feira, talvez no próximo ano. É uma boa decisão: em outubro chega a palete, e o tempo é melhor gasto em cozinhas. Aponte a data em que abrem "
        "as inscrições para o próximo ano, normalmente em maio. Até lá sabe se faz sentido ter garrafas pequenas. Entretanto vá lá como "
        "visitante, por duas horas, e veja quem prova e quem compra.",
        ("decision", "No fair this year", [["not going", "not this year", "not to go", "no fair", "skip", "next year", "não ir", "não vai", "não vou", "próximo ano", "sem feira"]],
         "What did we decide about the fair in Haarlem?")),
]

FIELD = [
    say("season", "I'm a glaciology PhD. My field season in Iceland is from 3 to 29 August, four people. Help me get organised.",
        "Work backwards from the day you stand on the ice. Four lists: science, safety, transport, and people. Science first, because "
        "everything else depends on how many stakes, cores, and scans you need. Then a plan for each day with a third of the days left "
        "empty for weather. Name one person who decides about safety, and it shouldn't be the one who wants the data most. Which "
        "measurements would make the trip a failure if you came home without them?"),
    say("season", "The radar lines. 38 km of ground radar on Skaftafellsjökull. Everything else is a bonus.",
        "Then the radar goes first, from the first good day on, and nothing else gets a good day until it's done. 38 km at about 5 km a day "
        "on foot is eight days, so with weather it's twelve. Carry a spare battery and a spare antenna cable, since a broken cable is the "
        "classic end of a radar season. Copy the data every evening to two disks that sleep in different tents.",
        ("detail", "38 km of radar lines", [["38"]], "How many kilometres of radar lines do I need to measure?")),
    say("season", "The team is me, Tindra, Emeka and Solveig. Solveig decides about safety.",
        "Solveig decides about safety, and that means her no ends the discussion. Tell all four of you together, before you leave. Give "
        "each of the others one thing they own: the radar, the food, the data. Write down each person's allergies, medicines, and "
        "emergency contact, and let Solveig carry the list. Do one evening of rope rescue at home. Practising on a staircase in slippers "
        "beats reading.",
        ("decision", "Solveig decides about safety", [["Solveig"]], "Who has the last word on safety in the field?")),
    say("permits", "Which permits do we need?",
        "Three, most likely. The research council, for foreign research. The national park, for camping and for anything you put in the "
        "ice. And the aviation authority, if you fly a drone. The park takes four to six weeks, and it wants to know how you bring out "
        "everything that you carry in, stakes included. Write one two-page description and use it for all three. Nothing annoys an office "
        "more than three versions of the same trip."),
    say("permits", "Park permit is in: number VJP-2291. We may camp at two places, max eight nights each.",
        "Park permit VJP-2291, with two camps and at most eight nights at each. That makes sixteen nights on the glacier side, so plan the "
        "move for the middle and use a bad radar day for it. Print it twice, because rangers do ask. The remaining nights are at the "
        "hostel. Book those now, as August is full.",
        ("detail", "Park permit VJP-2291", [["2291"]], "What is the number of our park permit?")),
    say("permits", "The drone permit isn't there yet. I sent it three weeks ago.",
        "So the drone permit is open. Three weeks is within the normal time, but August is close. Send a short message with the date of "
        "your application and your travel dates in the subject line. Plan the surface survey without the drone too: a handheld GPS and "
        "photos from fixed points give you a poorer map, but a usable one. Decide on 20 July which version you pack for.",
        ("open", "The drone permit hasn't arrived", [["drone"]], "Which permit are we still waiting for?")),
    say("gear", "Here's the gear list. What's missing? gear.csv",
        "The list is good. Missing: a repair kit for the tents, a second stove, and spare gloves for everybody. Two things to check: one "
        "rope is from 2014, which is too old for glacier travel, and the satellite phone has little credit left. And the radar battery "
        "has to be declared to the airline because of its size.",
        ("detail", "The satellite phone has 23 minutes left", [["23"]], "How many minutes are left on the satellite phone?"),
        tools=[("file_read", {"path": "gear.csv"}, rows("item,count,owner,condition,weight_kg", 60,
            lambda r, i: f"{pick(r, 'tent|ice screw|crampons|harness|dry bag|stake|shovel|probe|stove|mat|helmet|carabiner')} {i + 1},{r.randint(1, 12)},"
                         f"{pick(r, 'institute|me|Tindra|Emeka|Solveig')},{pick(r, 'good|good|new|used|check')},{r.randint(1, 90) / 10}", 49,
            {13: "rope 60 m,1,institute,bought 2014 - replace,3.9", 37: "satellite phone,1,institute,23 minutes of credit left,0.4",
             45: "radar battery 480 Wh,2,institute,declare to airline,4.1"}))]),
    say("gear", "New rope ordered. Emeka brings his own second stove. Total weight is a problem: 214 kg.",
        "214 kg for four people is too much to fly as luggage. Send the heavy things ahead by sea freight: stakes, drill, shovels, tents, "
        "and food that keeps. That's about 130 kg, and it has to leave by the end of June. Keep the radar with you, always. Buy fuel "
        "there. What's left is about 20 kg each. Weigh it at home and not at the airport."),
    say("gear", "Sea freight goes with Norrskip, 640 euros, drop-off on 26 June in Rostock.",
        "Norrskip, 640, with drop-off in Rostock on 26 June. Pack in boxes that one person can lift, and number them with a list inside "
        "each lid. Take a photo of every open box. Put nothing in there that you couldn't replace in Reykjavik within two days. The sharp "
        "things need covers, and the stove has to be clean, with no smell of fuel.",
        ("decision", "Norrskip, drop-off on 26 June in Rostock", [["Norrskip"], ["26 June", "June 26"]],
         "Who ships our heavy gear, and when is the drop-off?")),
    say("paper", "Other topic. The reviews for my first paper came back. Major revisions. Reviewer 2 says my error estimate is wrong.",
        "Major revisions means they want it. Print the reviews, wait one day, then copy every point into a table: what they say, what you "
        "do, where in the text. Begin with reviewer 2 and the errors, because the rest depends on it. If the reviewer is right, say so in "
        "the first sentence and show the new number. If not, show the test that proves it, and still explain it better in the paper, since "
        "one careful reader misunderstood it."),
    say("paper", "He's right. I treated the errors as independent. With correlation the uncertainty goes from 4% to 11%.",
        "Then the honest number is 11%, and it's still a result. Check which of your conclusions survive it. The trend over the whole period "
        "probably does, and the difference between two single years probably doesn't. Say that openly. Write to your supervisor before you "
        "rewrite, with one figure that shows old and new. An error you found and corrected yourself reads very differently from one you "
        "defended.",
        ("detail", "The uncertainty is 11% with correlated errors", [["11"]],
         "What is the uncertainty in my paper once correlation is taken into account?")),
    say("paper", "My supervisor Prof. Achterberg agrees. We drop the comparison of single years. Deadline for the revision is 30 June.",
        "Agreed with Prof. Achterberg: the comparison of single years goes, and the revision is due on 30 June. That's four days after the "
        "freight leaves, so finish the paper first, by the 20th. Cutting the section also shortens the discussion, which reviewer 1 asked "
        "for. Mention in the letter that both reviewers led to the same change. Editors like that.",
        ("decision", "Drop the comparison of single years; revision due 30 June", [["single year", "individual year", "year-to-year", "single-year", "between years"], ["30 June", "June 30"]],
         "What did we cut from the paper, and when is the revision due?")),
    say("sister", "My sister Jorinde gets married on 5 September, a week after I'm back. I'm supposed to give a speech.",
        "Write it before you leave, because after four weeks on the ice you'll want to talk about the ice. Four minutes. One story from "
        "when you were children, one about how she changed when she met her partner, and one wish. No list of qualities, no former "
        "boyfriends. Say it out loud to one person who loves her. Print it in large letters. People shake, and screens go dark."),
    say("sister", "Her partner is Amadou. The story is how she let my hamster 'escape' in 2003 and confessed at 25.",
        "That's a great story, because it's funny, it's about conscience, and it has an ending. Tell it slowly: the hamster in 2003, the "
        "search, the funeral without a body, and then the confession at 25. Then turn: what Amadou should know is that she always tells the "
        "truth, though it may take a few years. After that, the wish. Ask her beforehand only whether the hamster is allowed.",
        ("decision", "The speech is about the hamster", [["hamster"]], "Which story do I tell in the speech for my sister?")),
    say("sister", "I still need a suit. Mine is too small.",
        "So a suit is on the list. Buy it before the trip and have it changed in August while you're away. But you'll lose three or four "
        "kilos on the glacier, so leave the last fitting for the first week of September. Dark blue suits a wedding in late summer. Ask "
        "Jorinde about the colours, so you don't match the waiters.",
        ("open", "Buy a suit for the wedding", [["suit"]], "What do I still have to buy for the wedding?")),
    say("flat", "My flat is empty in August. Sublet it?",
        "Yes, if your lease allows it, and ask in writing. For four weeks, a guest of the institute is ideal. Take what you pay and not "
        "more, plus a deposit. Lock one cupboard for papers and valuables. Take photos of every room. Write one page about the heating, the "
        "bins, and the neighbour who doesn't like music. And leave a key with somebody who can go there if water comes through the "
        "ceiling."),
    say("flat", "A guest researcher from Chile takes it, Dr. Ibacache, for 720. Key is with my neighbour Mr. Lindholm.",
        "Dr. Ibacache for 720, and the key is with Mr. Lindholm. Meet before you leave, if only by video, and walk through the flat with the "
        "camera. Write down the dates and the deposit, and get both signatures. Tell the insurance that someone else lives there in August. "
        "Leave a good coffee and a map with three places you like.",
        ("detail", "Dr. Ibacache sublets the flat for 720", [["720"]], "How much does the guest researcher pay for my flat?"),
        ("detail", "The key is with Mr. Lindholm", [["Lindholm"]], "Who has the key to my flat?")),
    say("food", "Food for four people, 16 nights in tents. How do I plan it?",
        "Count on 3,800 kilocalories a day each, so about 750 grams of dry food. Breakfast is oats with milk powder and nuts. During the "
        "day no lunch, but a bag for each with 400 grams of things to eat while standing. In the evening, one pot: couscous, polenta, or "
        "noodles, with fat and something with taste. Pack by day and not by kind, so that you can't eat the good things first. Two extra "
        "days for storms, in a separate bag."),
    say("food", "Tindra doesn't eat pork and Emeka can't have lactose. We order from Fjellmat.",
        "No pork for Tindra, no lactose for Emeka. So oat milk powder for everybody, since two kinds in one box get mixed up in the dark. "
        "Many dried meals contain milk powder even when the name doesn't say so. Order one bag of each from Fjellmat first and taste them "
        "at home, all four together. Whatever isn't good in a warm kitchen is terrible at minus five.",
        ("detail", "Emeka can't have lactose", [["lactose", "milk", "dairy"]], "What can't Emeka eat?")),
    say("radar", "Can you look at the test scan log? We did a trial run on Sunday.",
        "Most of it is clean. Signal quality falls in the last third, together with the battery voltage, so the cold isn't your problem "
        "yet, but the charge is. One line shows a cable fault that went away by itself. That's the one that will come back on day three in "
        "the rain. Change the cable now.",
        ("detail", "The cable fault was at trace 1846", [["1846", "1,846"]], "At which trace did the cable fault show up in the radar test?"),
        tools=[("shell_run", {"command": "cat trial_scan.log"}, rows("trial scan", 80,
            lambda r, i: f"trace {1000 + i * 18}  depth window {r.choice([400, 400, 500])} m  snr {r.randint(18, 31) - i // 10} dB  battery "
                         f"{12.9 - i * 0.02:.2f} V  {pick(r, 'ok|ok|ok|gps 4 satellites|speed high')}", 87,
            {47: "trace 1846  depth window 400 m  snr 2 dB  battery 11.96 V  RX cable open circuit, recovered after 3 s"}))]),
    say("radar", "New cable from Geotronik, and we set the frequency to 25 MHz.",
        "A new cable, and 25 MHz. That sees through 400 metres of wet ice, and you lose detail near the surface, which you don't need for the "
        "bed. Write the setting on the housing with tape, because someone will press the wrong button with gloves on. Do one crossing line "
        "every day. Where two lines cross, the depths have to agree, and that's the best quality check you have.",
        ("decision", "Radar at 25 MHz", [["25"]], "Which frequency did we choose for the radar?")),
    say("teaching", "In the autumn I teach a course for the first time: 'Ice and climate', 14 weeks, 30 students. Where do I start?",
        "With the last week. What should they be able to do then? Three sentences, such as 'read a mass balance curve and say what's wrong "
        "with it'. Then build backwards. Each week gets one question and not one topic. Half of the time you talk, and in the other half "
        "they do something with real data. Plan ten weeks properly and leave four loose. You'll be slower than you think, and in week five "
        "they'll tell you what they don't understand."),
    say("teaching", "Exam: no written exam, they do a project in pairs. Presentations in the last week, 4 December.",
        "Projects in pairs, no written exam, and presentations on 4 December. Fifteen pairs at eight minutes with questions is two and a "
        "half hours, so book the room for three. Give out the marking scheme in the first week: question, data, honesty about errors, and "
        "clarity. Have them hand in one page in week eight, or half of them will begin in week twelve.",
        ("decision", "Project in pairs, presentations on 4 December", [["project"], ["4 December", "December 4", "4 Dec"]],
         "How are the students examined in my course, and when do they present?")),
    say("teaching", "The room isn't confirmed. The office said they'd tell me.",
        "Open: the room for the course. Offices forget those who wait politely, so ask again next week, with a yes-or-no question: 'Is room "
        "so-and-so ours on Fridays?' You need tables that move and sockets for thirty laptops. If you only get a lecture hall with fixed "
        "rows, the pairs won't work, and you'd have to change the plan. So it's worth insisting.",
        ("open", "The room for the course isn't confirmed", [["room"]], "What is still missing for the course in autumn?")),
    say("health", "I have a wisdom tooth that hurts now and then. Before four weeks in a tent?",
        "Go now. A tooth that hurts now and then at home will hurt all the time at altitude, in the cold, and three hours from a dentist. If "
        "it has to come out, you need two to three weeks before carrying heavy loads. So the last sensible date is about 10 July. Tell the "
        "dentist where you're going. Ask for an antibiotic to take with you, and for a letter that explains what it's for."),
    say("health", "It comes out on 1 July, Dr. Rasmussen. No heavy lifting for ten days after.",
        "The tooth comes out on 1 July at Dr. Rasmussen's, and no heavy lifting until the 11th. The freight has left by then, which is lucky, "
        "because someone else would have had to carry the boxes. Cool it on the first day, eat soft things, don't smoke, and don't use a "
        "straw. If it hurts more on the third day than on the second, call. That isn't normal.",
        ("detail", "The tooth comes out on 1 July", [["1 July", "July 1", "1st"]], "When is my wisdom tooth being removed?")),
    say("code", "My analysis scripts are chaos. 40 notebooks, and I don't know which one made which figure.",
        "Don't tidy the notebooks. Start with the figures in the paper: for each one, find the notebook that makes it, and turn just that "
        "into a script which reads raw data and writes the figure. Name the script after the figure. When all seven run from one command, "
        "the rest goes in a folder called 'old', and you never open it again. Two days of work, and it's the answer to reviewer 1, who "
        "asked for the code."),
    say("code", "Done for all seven. I'll publish the code with the paper, MIT licence, on Zenodo.",
        "The code goes on Zenodo under the MIT licence, with the paper. Publish it when the paper is accepted, and reserve the DOI now, so "
        "you can print it in the text. Put three things in the readme: how to run it, where the raw data is, and which version of the "
        "libraries. Then let Tindra run it on her computer. If it works there without a question, it's ready.",
        ("decision", "Code on Zenodo under the MIT licence", [["Zenodo"], ["MIT"]],
         "Where do I publish my analysis code, and under which licence?")),
    say("travel", "Flights: we have to be in Reykjavik on 2 August. What's the best way with the radar?",
        "Fly direct, even if it costs more, because every change is a chance to lose the radar. Take it as hand luggage without the "
        "battery, in a case that fits the airline's size. The two batteries are above the normal limit, so you need the airline's written "
        "approval. Arrive on a weekday, since the freight terminal is closed on weekends."),
    say("travel", "2 August is a Sunday. So we fly on Friday 31 July. Flight HF 518 at 14:05.",
        "Friday 31 July, HF 518 at 14:05. You land in the afternoon, and that leaves the weekend for shopping and a rest, with the freight "
        "terminal first thing on Monday. Reserve the hire car from Friday, a van with a high clearance, as you don't need four-wheel drive "
        "on that road. Send the airline the battery form today. They need fourteen days.",
        ("detail", "Flight HF 518 at 14:05", [["518"]], "What is our flight number to Iceland?")),
    say("budget", "The grant pays 8,900 for the season. Is that enough?",
        "Tight, but it works. Freight 640, flights about 1,500, van and fuel 2,300, hostel 1,400, food 900, permits 200, rope and repairs "
        "500, and insurance 350. That's about 7,800. Keep the 1,100 for what always happens: a night in a hotel, a broken part, a second "
        "ferry. Give Emeka the receipts, one envelope for each week, and take a photo of each on the same evening. Paper gets wet."),
    say("budget", "Emeka does the money. Anything over 150 needs two of us to agree.",
        "Emeka looks after the money, and anything above 150 needs two people to agree. It's a good rule, because it stops the expensive tired "
        "decision at nine in the evening. Give him a card of the institute, and a second one to Solveig in case the first gets lost. Once a "
        "week, he reads the total out loud at dinner.",
        ("decision", "Emeka handles the money; over 150 two must agree", [["Emeka"], ["150"]],
         "Who handles the field budget, and above what amount do two people have to agree?")),
    say("safety", "What do we do if someone falls into a crevasse? I want a plan that everybody knows.",
        "One page, three steps. First: whoever is on the rope holds, sits down, and shouts. Nobody runs to the edge. Second: the next "
        "person builds an anchor, and then the load goes on it. Third: talk to the one who fell before you pull. Then the haul system you "
        "practised. If you can't get them out within 30 minutes, or if they're hurt, call 112 and give the coordinates in the format the "
        "rescue service uses. Everybody carries the page, laminated, in the same pocket."),
    say("safety", "Check-in with the institute every evening at 20:00 by satellite message. If we miss two, they call for help.",
        "A message every evening at 20:00, and after two missed ones they call for help. Name the person at the institute and a second one "
        "for weekends. Agree on the text, such as 'OK, camp 1, four people', so that a missing word stands out. And agree what happens "
        "after one missed message: they try to reach you, calmly. Test it on the first evening in Reykjavik.",
        ("decision", "Check-in at 20:00; after two missed ones they call for help", [["20:00", "8 p", "20.00", "8:00"], ["two", "2"]],
         "When do we check in with the institute, and after how many missed messages do they call for help?")),
    say("sister", "Read this first line: 'When Jorinde was nine, she committed a crime.' Good?",
        "Very good. It makes everybody look up, and it's true. Pause after it. Then say 'It took her sixteen years to confess', and then "
        "begin with the hamster. Don't laugh yourself, that's their job. And look at her when you say the last line and not at the paper. "
        "Learn the first and the last sentence by heart and read the rest."),
]

# More visits, spread between the ones below.
THEATRE_MORE = [
    ("props", "11, medal, act 1, Birgit, found - her grandfather's, real silver, must not leave the building",
     "One needs care: Birgit's medal is real silver, from her grandfather, and it must not leave the building. Make a copy from cardboard and "
     "gold paint for the rehearsals.",
     ("detail", "Birgit's medal is real silver from her grandfather", [["Birgit"]], "Who lent us the real silver medal?")),
    ("sales", None, "Slow start of the week and a good Thursday. That was the poster at the bakery, I think."),
    ("attendance", None, "Two came late, and both had called. Act one was complete."),
    ("mail", "09:12 Local radio | Interview | We'd like to have two of you in the studio on 4 November at 16:30. Which ones?",
     "Good news: local radio wants two of you in the studio on 4 November at 16:30. Send Mireille and one of the teenagers, because that "
     "makes a better conversation than two directors.",
     ("detail", "Radio interview on 4 November at 16:30", [["4 November", "November 4", "4 Nov"], ["16:30", "4:30", "16.30"]],
      "When exactly is the radio interview?")),
    ("props", None, "Two more were found this week. The candlestick is too heavy for the small table, so look for a lighter one."),
    ("sales", "24, 14 Nov, 12, 0, Zonneveld, wants the front row, pays by invoice to the bank branch",
     "One group stands out: twelve tickets for Zonneveld on the 14th, front row, to be paid by invoice. Otherwise it's couples and families.",
     ("detail", "Zonneveld booked twelve tickets", [["Zonneveld"]], "Who booked twelve front-row tickets?")),
    ("attendance", None, "The best evening so far. All nine were there from the first minute."),
    ("mail", None, "Three questions about tickets, all answered by the page. Nothing for you."),
    ("props", None, "The list is stable. What's missing is small and cheap."),
]
OLIVE_MORE = [
    ("deliveries", "12, Santé, 1, 10:20, waiter, closed on Tuesdays from November - bring it on Monday after 15:00",
     "Uma mudança: a partir de novembro o Santé fecha às terças. Entregue lá à segunda, depois das 15 h.",
     ("detail", "Santé is closed on Tuesdays from November", [["Santé", "Sante"]], "Which customer will be closed on my delivery day from November?")),
    ("invoices", None, "Three open, none of them late. Send the next ones on the day you deliver."),
    ("stock", None, "Está tudo contado. Faltam poucas latas reservadas, e o resto está livre."),
    ("mail", "11:40 Terpstra Wijnen | Kerstpakketten | For our Christmas boxes I'd need 85 small bottles by 1 December. Possible?",
     "An idea worth money: Terpstra wants 85 small bottles for his Christmas boxes by 1 December. You only have tins, so ask Leonor today "
     "whether she can fill bottles.",
     ("detail", "Terpstra wants 85 small bottles", [["85"]], "How many small bottles does the wine merchant want for his Christmas boxes?")),
    ("deliveries", None, "Tudo assinado. Numa das paragens pediram para entrar pelas traseiras."),
    ("invoices", None, "O dinheiro está a entrar mais depressa do que no mês passado."),
    ("stock", None, "Fine. Turn the tins on the lower shelf so that the lot number faces the front."),
]
FIELD_MORE = [
    ("samples", None, "The first ones look good. Wait for the whole core before you draw anything from it."),
    ("jobs", None, "Long queue today. The short jobs went through, and the spinup is still running."),
    ("mail", "08:44 Workshop | Radar case | The foam insert is ready. Collect it from Gunvor in room B-117 before noon.",
     "One to collect: the foam insert for the radar case is ready with Gunvor in room B-117, before noon. Try the radar in it right there.",
     ("detail", "The foam insert is in room B-117", [["117"]], "In which room do I collect the foam insert for the radar case?")),
    ("todo", None, "Good progress. The phone calls are still open, as they always are."),
    ("weather", "9, 7, 5, 11, 0, clear - meltwater river too high to cross after 15:00",
     "Clear weather, with one remark to remember: the meltwater river is too high to cross after 15:00. So you have to be back on the camp's "
     "side before three.",
     ("detail", "The river can't be crossed after 15:00", [["15:00", "3 p", "three", "15.00", "3:00"]],
      "After what time is the river by the glacier too high to cross?")),
    ("samples", "26, K2, 655, 702, -11.4, repeat - bag was labelled K4 by mistake, corrected by Tindra",
     "One correction: the sample at 655 cm in K2 was labelled K4 by mistake, and Tindra has fixed it. Check that your plot uses the new table."),
    ("mail", None, "Mostly group mail. Someone took your cup, and someone else is sorry about it."),
    ("jobs", "20, mass_balance, done, 9, n23 - result differs from May because of new snow density 385",
     "All done. One result differs from May, and the reason is in the note: the new snow density of 385. Write that number in the paper's "
     "methods section.",
     ("detail", "The new snow density is 385", [["385"]], "Which snow density did the new mass balance run use?")),
    ("todo", None, "Three more are done. Test the stove outside and not in the kitchen."),
    ("weather", None, "Changeable, with short clear spells. Nothing you couldn't work in."),
    ("mail", "17:20 Rental desk | Van | Your van is a manual, and the second driver has to be over 25. Please send both licences.",
     "The van needs an answer: it's a manual, and the second driver has to be over 25. Send both licences this week. I'd ask who has the most "
     "practice on gravel."),
    ("samples", None, "Two are flagged, and both are at the edge of a core piece. That's normal."),
    ("jobs", None, "Everything went through overnight."),
]

THEATRE_ROUTINE = routine({
    "mail": ("inbox", ["What's in the theatre mailbox?", "Any mail for the theatre?", "Theatre inbox please."],
             "search_files", {"query": "inbox"}, "Inbox", 20,
             mail("Rehearsal on Tuesday|Membership|Programme notes|Tickets for a group|Lost scarf|Volunteers|Spring season",
                  "I'll be ten minutes late.|Could you send me the plan again?|Happy to help with the coffee.|See you at rehearsal.|"
                  "Is there parking at the hall?|I've paid the yearly fee.")),
    "attendance": ("attendance", ["Who was at rehearsal? attendance.csv", "Attendance again?", "Who missed rehearsals lately?"],
                   "file_read", {"path": "attendance.csv"}, "row, who, arrived, scenes, note", 34,
                   table("Lorcan|Mireille|Fenna|Osric|Hanneke|Teun|Birgit|Alasdair", "19:00|19:05|19:10|19:25|absent",
                         "act 1|act 2|act 3|acts 1 and 2", "knew the text|needed the book|had a cold|good|left early")),
    "props": ("props", ["Where are we with the props? props.csv", "Props list please.", "Show me the props again."],
              "file_read", {"path": "props.csv"}, "row, prop, act, who brings it, state", 34,
              table("letter|tray|six glasses|suitcase|candlestick|umbrella|telephone|cash box|medal|samovar", "act 1|act 2|act 3|act 4",
                    "Teun|Birgit|Alasdair|Osric|me", "found|missing|borrowed|needs paint")),
    "sales": ("ticketsales", ["How are the ticket sales?", "Ticket sales now?", "Look at the bookings again."],
              "file_read", {"path": "bookings.csv"}, "row, night, tickets, under 18, name, paid", 34,
              table("13 Nov|14 Nov|20 Nov|21 Nov", (1, 6), (0, 2), "Visser|Bakker|Smit|Meijer|Bos|Vos|Peters", "yes|yes|at the door")),
}, *weave([
    ("mail", "11:32 Alasdair K. | Rehearsals in October | I'm in hospital for my knee from 5 to 9 October and need a chair for two weeks after.",
     "One that touches the plan: Alasdair has a knee operation from 5 to 9 October and needs a chair for two weeks after that. His judge can "
     "sit anyway, so it may even help the part. The rest is small.",
     ("detail", "Alasdair is in hospital from 5 to 9 October", [["5 to 9", "5–9", "5-9", "5 October", "October 5", "5th"]],
      "When is Alasdair in hospital?")),
    ("attendance", None, "Most were there and on time. Two people still need the book in act three, which is fine for this month."),
    ("props", None, "About a third is still missing. The samovar is the hard one, so ask for that first."),
    ("mail", None, "Nothing urgent. A few people ask for the plan, and one offers to make coffee on the performance nights."),
    ("attendance", "17, Teun, absent, act 2, new job - can't come on Thursdays any more, only Tuesdays",
     "One thing to solve: Teun has a new job and can't come on Thursdays any more, only on Tuesdays. Move his scenes in act two to Tuesday.",
     ("detail", "Teun can't come on Thursdays", [["Thursday"]], "On which weekday can Teun no longer rehearse?")),
    ("props", "14, telephone from the 1950s, act 2, borrowed from the museum, insured for 180, back by 30 November",
     "The telephone is a find: borrowed from the museum, insured for 180, and due back by 30 November. Give it to one person who locks it "
     "away after each night.",
     ("open", "The museum's telephone has to be returned by 30 November", [["telephone", "phone"]],
      "Which borrowed prop do we have to give back at the end of November?")),
    ("mail", None, "Only small things today. Someone lost a scarf, and two people paid their yearly fee."),
    ("sales", None, "Good for the first week. The Saturdays are ahead of the Fridays, as always."),
    ("attendance", None, "Better than last month. Nobody was absent twice in a row."),
    ("props", None, "Down to four missing pieces. Paint the tray and the cash box on the same afternoon."),
    ("mail", "15:20 Care home De Linde | Group booking | We'd like to come with 18 people on 20 November, five of them in wheelchairs.",
     "One to answer today: the care home De Linde wants to come with 18 people on 20 November, five of them in wheelchairs. Take out part of "
     "the front row, and tell the town, because it changes the seating plan.",
     ("detail", "De Linde comes with 18 people", [["18"]], "How many people does the care home want to bring?")),
    ("sales", None, "The second Saturday is nearly full. The first Friday still has room, so point people there."),
    ("attendance", None, "Everyone was there. The third act took four minutes less than last week."),
    ("props", None, "Everything is found. Put a table on each side of the stage, and mark the place of each piece with tape."),
    ("mail", None, "A few late questions about parking. Put one line about it on the ticket page."),
    ("sales", None, "Three nights are above two thirds, so the costs are covered."),
    ("attendance", None, "One cold, otherwise complete. Keep the warm-up short for those with a sore throat."),
], THEATRE_MORE))

OLIVE_ROUTINE = routine({
    "mail": ("inbox", ["What came in by mail?", "Vê o correio, por favor.", "Mail again please."],
             "search_files", {"query": "inbox"}, "Inbox", 20,
             mail("Encomenda|Invoice|Amostras|Price list|Reunião|Newsletter|Pagamento recebido",
                  "Obrigado pela resposta rápida.|Could you send us the details?|Ficamos a aguardar.|We'll get back to you after the holidays.|"
                  "Com os melhores cumprimentos.|This is an automatic reply.")),
    "stock": ("stock", ["How much stock do we have? stock.csv", "Mostra o stock.", "Stock again?"],
              "file_read", {"path": "stock.csv"}, "row, lot, tins, shelf, state, note", 34,
              table("Z-101|Z-102|Z-103|Z-104", (1, 9), "left|right|pallet", "full|full|sample|small dent", "reserved|free|free|for tasting")),
    "deliveries": ("deliveries", ["Tuesday's deliveries?", "As entregas desta semana?", "Deliveries this week please."],
                   "file_read", {"path": "deliveries.csv"}, "row, restaurant, tins, time, signed by, remark", 32,
                   table("Maaskant|Lotus Noord|Kade 12|Santé|Brasa|De Kelk", (1, 4), "8:40|9:15|9:50|10:20|10:45",
                         "cook|owner|waiter", "fine|back door|cash|asked for flyer")),
    "invoices": ("invoices", ["Who hasn't paid? invoices.csv", "Quem falta pagar?", "Open invoices please."],
                 "file_read", {"path": "invoices.csv"}, "row, customer, amount, days, state", 34,
                 table("Maaskant|Lotus Noord|Kade 12|Santé|Brasa|De Kelk", (57, 366), (1, 20), "paid|paid|open|reminder sent")),
}, *weave([
    ("mail", "10:05 Leonor Quaresma | Colheita | Este ano começamos mais cedo, a 12 de outubro. O azeite novo pode sair em novembro.",
     "Uma notícia boa: a Leonor começa a colheita mais cedo, a 12 de outubro, e o azeite novo pode sair em novembro. Pense já se a segunda "
     "palete deve ser da colheita nova.",
     ("detail", "A colheita começa a 12 de outubro", [["12"]], "On what day in October does the harvest start?")),
    ("invoices", None, "Nothing is late yet. Two invoices are open, and both are within the 14 days."),
    ("stock", None, "Tudo certo. A maior parte está livre, e as latas com uma mossa pequena servem para provas."),
    ("mail", None, "Nada urgente. Duas respostas automáticas e um pedido de lista de preços."),
    ("deliveries", "9, Kade 12, 2, 9:50, owner, wants delivery through the courtyard in Zaagmolen street, the front is a bus stop",
     "All delivered. One change for next time: Kade 12 wants the tins through the courtyard in the Zaagmolen street, since the front is a bus "
     "stop.",
     ("detail", "Kade 12 is delivered through the courtyard in the Zaagmolen street", [["Zaagmolen", "courtyard", "pátio"]],
      "Where do I have to go in when I deliver to Kade 12?")),
    ("stock", "19, Z-103, 5, right, bulging lids, blocked - do not sell, ask Leonor",
     "One warning: five tins of lot Z-103 have bulging lids and are blocked. Don't sell those, and ask Leonor before you open one. Everything "
     "else is fine.",
     ("open", "Ask Leonor about the five bulging tins of lot Z-103", [["Z-103", "bulging", "lids", "Z103"]],
      "Is there anything in the stock that we still have to clear up with the producer?")),
    ("invoices", None, "Está quase tudo pago. Só falta um, e já recebeu o primeiro aviso."),
    ("mail", None, "A few polite answers and a newsletter. Nobody needs a reply today."),
    ("deliveries", None, "Correu bem: tudo entregue antes das onze, e ninguém reclamou."),
    ("stock", None, "Enough for about seven weeks at this speed. Order again when you're down to forty tins."),
    ("invoices", "22, Brasa, 183, 34, disputed - says only two of three tins arrived on 13 October",
     "One is disputed: Brasa says that only two of three tins arrived on 13 October. It's about 61, so check the signed note, and if it isn't "
     "clear, give them the tin.",
     ("detail", "Brasa disputes the delivery of 13 October", [["Brasa"]], "Which restaurant disputes one of our invoices?")),
    ("mail", "14:48 Food Festival Kralingen | Uitnodiging | Free tasting table on 14 November, electricity included, reply by Monday.",
     "One nice offer: a free tasting table at the food festival in Kralingen on 14 November, with an answer by Monday. Unlike the fair in "
     "Haarlem, this one costs you nothing but the day.",
     ("detail", "The free tasting table is at the Kralingen festival", [["Kralingen"]], "Which festival offered us a free tasting table?")),
    ("deliveries", None, "All of them before eleven. The new customer asked for a flyer, so take a few along."),
    ("stock", None, "Sem surpresas. O lote mais antigo está quase no fim, continue a vender esse primeiro."),
    ("invoices", None, "Good: everything older than two weeks is paid."),
    ("mail", None, "Só rotina. Um pagamento entrou, e uma reunião passou para a semana seguinte."),
    ("deliveries", None, "Six stops in two hours. That's about as much as one morning holds."),
    ("stock", None, "Down to about sixty tins, and none of them is dented."),
    ("invoices", None, "Tudo em dia. O prazo de 14 dias está a funcionar."),
], OLIVE_MORE))

FIELD_ROUTINE = routine({
    "mail": ("inbox", ["Go through my mail.", "Mail?", "What's new in my inbox?", "Check my mail again."],
             "search_files", {"query": "inbox"}, "Inbox", 20,
             mail("Group meeting|Library|Seminar on Thursday|Data request|Travel form|Coffee machine|Newsletter|Printer",
                  "Please fill in the form by Friday.|Thanks for the quick answer.|The room has changed.|Could you share the slides?|"
                  "Just a reminder.|See the attachment.")),
    "weather": ("weather", ["What's the weather like on the glacier?", "Weather at the station again?", "Glacier weather, please.", "Weather station?"],
                "search_and_extract", {"query": "Skaftafell weather station"}, "row, temperature, wind m/s, gusts, rain mm", 38,
                table((1, 12), (2, 14), (6, 28), (0, 18), "cloud|clear|fog|showers")),
    "samples": ("samples", ["Show me the lab results. samples.csv", "Lab results again?", "New samples back?", "Samples list please."],
                "file_read", {"path": "samples.csv"}, "row, core, depth cm, density, delta18O, flag", 34,
                table("K1|K2|K3|K4", (10, 900), (410, 890), "-11.2|-12.6|-10.9|-13.1|-12.0", "ok|ok|ok|repeat")),
    "jobs": ("cluster", ["Did my jobs on the cluster finish?", "Cluster jobs?", "Job list please.", "How are my runs doing?"],
             "shell_run", {"command": "squeue --me"}, "job, name, state, hours, node", 34,
             table("bedmap|friction|spinup|mass_balance|inversion", "done|done|running|waiting", (1, 47), "n04|n11|n17|n23")),
    "todo": ("todo", ["My to-do list?", "What's on the list?", "Read me the list.", "List again please."],
             "file_read", {"path": "todo.txt"}, "row, task, for, state", 34,
             table("print maps|call insurance|charge batteries|label boxes|update website|order notebooks|write to landlord|test stove",
                   "trip|paper|course|home", "open|done|done|half done")),
}, *weave([
    ("mail", "10:17 Dr. Hrafnhildur J. | Weather mast | You can use our mast at 640 m. The logger PIN is 3058, please don't change the interval.",
     "A kind offer from Dr. Hrafnhildur: you can use her weather mast at 640 metres. The logger's PIN is 3058, and you shouldn't change the "
     "interval. The rest is department noise.",
     ("detail", "The logger PIN is 3058", [["3058"]], "What is the PIN of the weather logger we may use?")),
    ("weather", None, "Typical: a few good hours, then rain. The gusts are what would stop you, not the temperature."),
    ("jobs", None, "Most are done. Two are waiting for a node, and nothing failed."),
    ("samples", None, "The densities look sensible, and a few are marked for a repeat. None of those changes the profile."),
    ("todo", None, "More is done than you think. I'd do the calls today, because those need office hours."),
    ("mail", None, "Nothing for you in particular. The seminar has moved to another room, and the coffee machine is broken."),
    ("samples", "17, K3, 412, 867, -12.9, ash layer 4 mm thick - probably Eyjafjallajökull 2010",
     "One is exciting: core K3 has a 4 mm ash layer at 412 cm, probably from Eyjafjallajökull in 2010. That gives you a date you can trust in "
     "the middle of the core.",
     ("detail", "The ash layer in K3 is at 412 cm", [["412"]], "At what depth is the ash layer in core K3?")),
    ("weather", None, "Fog most mornings, clear after ten. Plan the radar for the middle of the day."),
    ("jobs", "13, friction, failed, 31, n17 - out of memory, needs 96 GB",
     "One failed: the friction run ran out of memory on n17 and needs 96 GB. Start it again tonight with that setting, and it'll be done "
     "tomorrow evening.",
     ("detail", "The friction run needs 96 GB", [["96"]], "How much memory does the friction run need?")),
    ("mail", None, "Two forms, one reminder. The travel form is the only one with a date."),
    ("todo", "11, return Bertil's ice drill bits, home, open since March - he asked twice",
     "One to do before you leave: Bertil has asked twice for his ice drill bits. They've been on this list since March.",
     ("open", "Return Bertil's ice drill bits", [["drill"]], "What do I still have to return to Bertil?")),
    ("weather", None, "Two storms in ten days. Your third of empty days is realistic."),
    ("samples", None, "The repeats agree with the first values. You can close K1 and K2."),
    ("jobs", None, "All done, including the friction run. The output is about 40 GB, so move it off the scratch disk."),
    ("mail", "13:55 Journal office | Cover image | The editor would like your crevasse photo for the cover. We need it in 300 dpi by 8 July.",
     "Lovely one: the editor wants your crevasse photo for the cover, in 300 dpi, by 8 July. Send it before the tooth and the packing get in "
     "the way.",
     ("detail", "The journal needs the cover photo by 8 July", [["8 July", "July 8", "8th"]], "By when does the journal want the photo for the cover?")),
    ("todo", None, "Half of it is for the trip, and nearly all of that is done."),
    ("weather", None, "Calm and dry for four days. That would have been the radar week."),
    ("jobs", None, "Three are running, and none is close to its time limit."),
    ("samples", None, "K4 came back. The top metre is noisy, as you'd expect after a warm summer."),
    ("mail", None, "A data request from another group. You can answer it with the link once the code is public."),
    ("weather", "22, 4, 31, 47, 26, storm - road 1 closed east of Vík",
     "One bad day in the list: gusts of 47, and road 1 closed east of Vík. That's the road to your freight, so keep a day in hand after you "
     "land."),
    ("todo", None, "Short list today. The maps are printed, and the boxes are labelled."),
    ("jobs", None, "Finished. The inversion agrees with the old one within the new uncertainty, which is what you want for the revision."),
    ("samples", None, "Nothing new since the last time."),
    ("mail", None, "The library wants a book back, and the printer is fixed."),
    ("weather", None, "Normal August weather, only a bit warmer than last year."),
    ("todo", None, "What's open is for the course, and it can wait until September."),
    ("jobs", None, "Two waiting. The cluster is full because of a deadline in another group."),
    ("mail", None, "Only one matters, and you've answered it already. The rest is automatic."),
    ("samples", None, "All four cores are complete. Make a copy of the table before you leave."),
    ("weather", None, "Rain, then two clear days. The pattern hasn't changed for a month."),
    ("todo", None, "Four things left, and all of them are small."),
    ("jobs", None, "No jobs left. Cancel nothing, and enjoy it."),
    ("mail", None, "Quiet. Everyone seems to be on holiday already."),
    ("weather", None, "Good for the next days. Wind under ten."),
    ("samples", None, "No change. The lab is closed until the middle of the month."),
    ("todo", None, "Nothing left that can't be done from the airport."),
], FIELD_MORE))

CONVERSATIONS = [
    {"name": "theatre", "window": 32768, "tags": ["multi-topic", "set2"], "exchanges": weave(THEATRE, THEATRE_ROUTINE),
     "absent": ["What did the insurance for the performances cost?"]},
    {"name": "olive-portuguese", "window": 32768, "tags": ["multi-topic", "set2", "lang:pt"], "exchanges": weave(OLIVE, OLIVE_ROUTINE),
     "absent": ["Qual é o número de telefone da Leonor?"]},
    {"name": "glacier", "window": 131072, "tags": ["multi-topic", "set2"], "exchanges": weave(FIELD, FIELD_ROUTINE),
     "absent": ["What is the name of the hostel we booked?"]},
]
