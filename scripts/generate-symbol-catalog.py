#!/usr/bin/env python3
"""Generate the Action Bar symbol catalog.

Writes Packages/OsaurusCore/Resources/Symbols/symbol-catalog.json from the
curated CATEGORIES below. Each symbol's search keywords are Apple's own
(`symbol_search.plist` in the system CoreGlyphs bundle) plus the synonyms in
SYNONYMS. Symbols introduced after MAX_MACOS are dropped, so every icon draws
on the package's deployment target and on the phones and peers that receive
an agent's Action Bar.

Run on a Mac: python3 scripts/generate-symbol-catalog.py
"""

import json
import plistlib
import re
import sys
from pathlib import Path

GLYPHS = Path("/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources")
OUT = Path(__file__).resolve().parent.parent / "Packages/OsaurusCore/Resources/Symbols/symbol-catalog.json"
WIDGET_CATALOG = (
    Path(__file__).resolve().parent.parent / "Packages/OsaurusCore/Models/Workflow/Widget/WidgetCatalog.swift"
)
MAX_MACOS = (15, 0)

CATEGORIES = [
    ("suggested", "Suggested", """
        sparkles lightbulb wand.and.stars star bolt flame text.bubble bubble.left.and.bubble.right
        questionmark.circle magnifyingglass list.bullet checklist calendar clock doc.text pencil.line
        square.and.pencil book graduationcap chart.bar chart.line.uptrend.xyaxis dollarsign.circle cart
        dumbbell figure.run fork.knife airplane house heart brain.head.profile globe envelope
        chevron.left.forwardslash.chevron.right terminal hammer wrench.and.screwdriver gearshape paintbrush
        photo music.note film camera mic person person.2 flag target trophy gift leaf map
    """),
    ("writing", "Writing and Documents", """
        pencil pencil.line pencil.and.outline square.and.pencil highlighter scribble signature text.cursor
        textformat textformat.size character.cursor.ibeam text.alignleft text.justify text.quote
        text.badge.checkmark text.badge.plus text.magnifyingglass text.book.closed doc doc.text
        doc.richtext doc.plaintext doc.on.doc doc.text.magnifyingglass doc.badge.plus doc.append
        doc.questionmark note.text note.text.badge.plus list.clipboard clipboard book book.closed books.vertical
        book.pages newspaper quote.opening quote.bubble character.book.closed a.magnify abc
        paragraphsign increase.indent decrease.indent list.bullet.indent textformat.abc
        rectangle.and.pencil.and.ellipsis keyboard printer paperclip archivebox folder folder.badge.plus
        tray tray.full magazine scroll
    """),
    ("work", "Work and Productivity", """
        briefcase case checklist checklist.checked checkmark.circle checkmark.circle.fill checkmark.seal
        list.bullet list.number list.bullet.rectangle list.bullet.clipboard list.dash
        calendar calendar.badge.clock calendar.badge.plus calendar.day.timeline.left clock alarm timer
        hourglass stopwatch deskclock flag flag.fill flag.checkered pin pin.fill bookmark tag
        target scope chart.bar chart.bar.xaxis chart.pie chart.line.uptrend.xyaxis chart.xyaxis.line
        chart.bar.doc.horizontal tablecells rectangle.split.3x3 square.grid.2x2 square.stack.3d.up
        rectangle.stack folder.badge.person.crop person.crop.rectangle.stack building.2 building.columns
        signpost.right arrow.triangle.branch arrow.triangle.2.circlepath arrow.clockwise repeat
        arrow.up.right arrow.down.right arrow.right gauge.with.dots.needle.67percent speedometer
        lightbulb lightbulb.max bolt bolt.circle exclamationmark.triangle exclamationmark.circle
        info.circle bell bell.badge megaphone trophy medal rosette crown
    """),
    ("communication", "Communication", """
        envelope envelope.open envelope.badge envelope.arrow.triangle.branch paperplane tray.and.arrow.down
        tray.and.arrow.up bubble.left bubble.right bubble.left.and.bubble.right text.bubble
        ellipsis.bubble quote.bubble captions.bubble exclamationmark.bubble questionmark.bubble
        phone phone.arrow.up.right phone.bubble video video.bubble mic mic.fill waveform
        speaker.wave.2 headphones antenna.radiowaves.left.and.right dot.radiowaves.left.and.right
        person.wave.2 hand.wave hand.raised hand.thumbsup hand.thumbsdown at number link
        megaphone bell shareplay person.2.wave.2 bubble.left.and.text.bubble.right translate
        character.bubble globe
    """),
    ("code", "Code and Technology", """
        chevron.left.forwardslash.chevron.right curlybraces curlybraces.square terminal apple.terminal
        command keyboard cpu memorychip server.rack externaldrive internaldrive opticaldiscdrive
        desktopcomputer laptopcomputer display iphone ipad applewatch macmini
        network wifi antenna.radiowaves.left.and.right point.3.connected.trianglepath.dotted
        point.topleft.down.to.point.bottomright.curvepath cable.connector powerplug battery.100percent
        ladybug ant hammer wrench.and.screwdriver wrench.adjustable gearshape gearshape.2 gear
        slider.horizontal.3 switch.2 cube cube.transparent shippingbox square.stack.3d.down.right
        cylinder cylinder.split.1x2 tablecells externaldrive.connected.to.line.below icloud
        icloud.and.arrow.up arrow.down.circle arrow.up.circle arrow.triangle.pull arrow.triangle.merge
        arrow.triangle.branch lock lock.open key key.horizontal shield shield.lefthalf.filled
        checkmark.shield exclamationmark.shield lock.shield qrcode barcode number function
        sum percent textformat.123 doc.text.magnifyingglass magnifyingglass app.badge app.connected.to.app.below.fill
        square.and.arrow.down square.and.arrow.up puzzlepiece puzzlepiece.extension
        brain brain.head.profile atom
    """),
    ("learning", "Learning and Research", """
        graduationcap book books.vertical book.closed text.book.closed character.book.closed
        studentdesk backpack pencil.and.ruler ruler studentdesk lightbulb brain brain.head.profile
        questionmark.circle questionmark.bubble magnifyingglass doc.text.magnifyingglass
        text.magnifyingglass globe globe.americas globe.europe.africa globe.asia.australia map
        newspaper books.vertical.circle bookmark list.bullet.rectangle character.textbox
        abc textformat.abc translate character.bubble a.book.closed puzzlepiece
        brain.filled.head.profile eyeglasses lanyardcard person.crop.square.filled.and.at.rectangle
        building.columns testtube.2 flask atom function sum x.squareroot plus.forwardslash.minus
        chart.bar music.quarternote.3 paintpalette
    """),
    ("money", "Money and Shopping", """
        dollarsign.circle dollarsign eurosign.circle sterlingsign.circle yensign.circle bitcoinsign.circle
        banknote creditcard wallet.pass giftcard cart cart.badge.plus bag bag.badge.plus basket
        storefront tag tag.circle percent chart.line.uptrend.xyaxis chart.line.downtrend.xyaxis
        chart.pie chart.bar building.columns signature doc.text receipt list.bullet.rectangle
        scalemass shippingbox box.truck gift barcode qrcode case briefcase arrow.left.arrow.right
        arrow.up.arrow.down banknote.fill dollarsign.square coloncurrencysign.circle
    """),
    ("fitness", "Fitness and Health", """
        dumbbell figure.strengthtraining.traditional figure.strengthtraining.functional
        figure.run figure.walk figure.hiking figure.yoga figure.pilates figure.flexibility
        figure.cooldown figure.core.training figure.cross.training figure.highintensity.intervaltraining
        figure.indoor.cycle figure.outdoor.cycle figure.pool.swim figure.open.water.swim figure.rower
        figure.elliptical figure.stair.stepper figure.step.training figure.dance figure.boxing
        figure.martial.arts figure.climbing figure.skiing.downhill figure.snowboarding figure.surfing
        figure.tennis figure.basketball figure.soccer figure.golf figure.baseball figure.badminton
        figure.mind.and.body figure.stand figure.arms.open figure.wave figure.roll
        sportscourt soccerball basketball tennisball football baseball volleyball tennis.racket
        bicycle stopwatch timer heart heart.fill heart.text.square waveform.path.ecg bolt.heart
        lungs lungs.fill brain bed.double moon.zzz zzz drop drop.fill pills cross.case cross.vial
        stethoscope medical.thermometer bandage syringe allergens carrot leaf scalemass flame
        trophy medal target chart.bar.fill
    """),
    ("food", "Food and Drink", """
        fork.knife fork.knife.circle takeoutbag.and.cup.and.straw cup.and.saucer mug wineglass
        birthday.cake carrot leaf frying.pan oven stove refrigerator microwave cooktop
        basket cart list.bullet.clipboard flame drop waterbottle popcorn fish birthday.cake.fill
        menucard scalemass timer storefront wineglass.fill cup.and.saucer.fill mug.fill
        laurel.leading laurel.trailing
    """),
    ("travel", "Travel and Places", """
        airplane airplane.departure airplane.arrival car car.fill bus tram train.side.front.car
        ferry sailboat bicycle scooter fuelpump ev.charger map map.fill mappin mappin.and.ellipse
        location location.fill location.circle signpost.right signpost.left globe globe.americas
        globe.europe.africa globe.asia.australia suitcase suitcase.rolling bed.double tent
        mountain.2 beach.umbrella building.2 building house compass.drawing binoculars camera
        ticket passport road.lanes parkingsign figure.walk figure.hiking point.bottomleft.forward.to.point.topright.scurvepath
        clock calendar sun.max sunrise sunset moon.stars
    """),
    ("home", "Home and Life", """
        house house.fill house.lodge building.2 sofa bed.double lamp.desk lamp.table lightbulb
        lightbulb.led fan air.conditioner.horizontal heater.vertical thermometer.medium washer dryer
        dishwasher refrigerator oven sink shower bathtub toilet spigot trash leaf tree
        pawprint dog cat bird hare tortoise fish ladybug teddybear stroller figure.and.child.holdinghands
        figure.2.and.child.holdinghands heart gift birthday.cake balloon party.popper calendar
        list.bullet clock alarm bell key lock door.left.hand.open door.garage.closed
        washer.fill hammer paintbrush.pointed screwdriver wrench.adjustable shippingbox
        powerplug lightswitch.on
    """),
    ("media", "Media and Creative", """
        photo photo.on.rectangle photo.stack camera camera.fill camera.aperture video film
        film.stack movieclapper tv play.rectangle play.circle music.note music.note.list
        music.mic music.quarternote.3 guitars pianokeys headphones speaker.wave.2 radio
        waveform mic paintbrush paintbrush.pointed paintpalette pencil.tip scribble.variable
        lasso wand.and.stars wand.and.rays sparkles theatermasks gamecontroller dice puzzlepiece
        swatchpalette eyedropper crop rotate.right slider.horizontal.3 square.on.circle
        circle.hexagongrid camera.filters photo.artframe rectangle.on.rectangle.angled
        book.pages text.below.photo person.crop.artframe star star.fill hand.draw
    """),
    ("nature", "Nature and Weather", """
        leaf leaf.fill tree tree.fill camera.macro mountain.2 globe.americas sun.max sun.min
        sunrise sunset moon moon.stars moon.fill sparkles cloud cloud.sun cloud.rain cloud.bolt
        cloud.snow cloud.fog snowflake wind tornado hurricane thermometer.sun thermometer.snowflake
        drop flame bolt rainbow humidity water.waves aqi.medium pawprint bird fish ant ladybug
        tortoise hare carrot globe.europe.africa sun.haze
    """),
    ("science", "Science and Math", """
        atom flask testtube.2 microbe allergens cross.vial pills brain lungs dna
        function sum x.squareroot plus.forwardslash.minus divide multiply equal percent number
        chart.xyaxis.line chart.bar chart.pie chart.dots.scatter ruler scalemass thermometer.medium
        gauge.with.dots.needle.33percent magnifyingglass binoculars telescope globe sun.max
        moon.stars sparkles bolt waveform.path.ecg cpu
    """),
    ("people", "People", """
        person person.fill person.circle person.crop.circle person.2 person.3 person.2.circle
        person.badge.plus person.badge.clock person.crop.circle.badge.checkmark person.text.rectangle
        person.crop.rectangle person.bubble person.wave.2 figure.wave figure.stand
        figure.2.arms.open figure.and.child.holdinghands person.2.badge.gearshape
        person.line.dotted.person person.crop.square.filled.and.at.rectangle shared.with.you
        hand.raised hand.wave hand.thumbsup hand.point.right hands.clap hands.sparkles
        face.smiling face.dashed eye ear mouth brain.head.profile heart.circle
        person.fill.questionmark person.fill.checkmark
    """),
    ("objects", "Objects and Tools", """
        hammer wrench.and.screwdriver wrench.adjustable screwdriver scissors paperclip pin
        pin.fill pushpin magnifyingglass key lock lock.open bell bag gift umbrella
        lightbulb flashlight.on.fill lamp.desk binoculars eyeglasses crown graduationcap
        tag ticket trophy medal rosette flag puzzlepiece cube shippingbox archivebox trash
        folder tray paintbrush pencil ruler level link gearshape eraser stapler printer
        scanner shield checkmark.shield clock alarm hourglass timer stopwatch calendar
        envelope book newspaper camera phone tv headphones gamecontroller
    """),
    ("symbols", "Shapes and Symbols", """
        star star.fill heart heart.fill circle circle.fill square square.fill triangle diamond
        hexagon seal checkmark checkmark.circle xmark xmark.circle plus plus.circle minus.circle
        exclamationmark.triangle exclamationmark.circle info.circle questionmark.circle
        arrow.right arrow.left arrow.up arrow.down arrow.up.right arrow.clockwise
        arrow.counterclockwise arrow.2.squarepath arrow.triangle.2.circlepath repeat shuffle
        infinity bolt sparkle sparkles burst rays sun.max moon flame drop asterisk
        number at dollarsign percent ellipsis line.3.horizontal circle.grid.3x3
        square.grid.2x2 rectangle.grid.1x2 chevron.right chevron.down
    """),
]

# Words people search for that Apple's keywords miss.
SYNONYMS = {
    "dumbbell": "gym weights workout training barbell lifting strength fitness exercise",
    "figure.strengthtraining.traditional": "gym weights barbell lifting strength workout",
    "figure.strengthtraining.functional": "gym kettlebell workout training",
    "figure.run": "running jog cardio exercise workout marathon",
    "figure.walk": "walking steps exercise",
    "figure.yoga": "yoga stretch meditation mindfulness",
    "figure.mind.and.body": "meditation mindfulness calm wellbeing",
    "heart": "love health favourite favorite wellbeing",
    "fork.knife": "food meal eat dinner lunch restaurant recipe cooking nutrition meal plan",
    "carrot": "vegetable nutrition diet healthy food",
    "leaf": "plant eco green nature vegan",
    "frying.pan": "cooking recipe kitchen",
    "cart": "shopping groceries buy store",
    "basket": "groceries shopping",
    "list.bullet.clipboard": "shopping list groceries checklist plan",
    "checklist": "todo tasks list plan",
    "calendar": "schedule date plan week month agenda",
    "clock": "time schedule",
    "lightbulb": "idea explain concept tip brainstorm",
    "sparkles": "magic ai generate new creative",
    "wand.and.stars": "magic ai generate transform",
    "text.bubble": "chat message reply conversation",
    "bubble.left.and.bubble.right": "chat conversation discuss talk",
    "doc.text": "document summary summarize report file",
    "pencil.line": "write edit draft",
    "square.and.pencil": "write compose new draft",
    "book": "read reading learn study",
    "graduationcap": "learn study school education course",
    "magnifyingglass": "search find look up research",
    "chevron.left.forwardslash.chevron.right": "code programming develop html",
    "terminal": "shell command line console cli",
    "ladybug": "bug debug fix",
    "hammer": "build fix tools make",
    "chart.bar": "stats statistics analytics report data",
    "chart.line.uptrend.xyaxis": "growth trend analytics progress",
    "dollarsign.circle": "money finance budget cost price",
    "banknote": "money cash pay budget",
    "creditcard": "pay payment card spend",
    "envelope": "email mail inbox message",
    "paperplane": "send email message",
    "airplane": "travel flight trip holiday vacation",
    "suitcase": "travel trip packing luggage",
    "map": "travel route directions trip",
    "house": "home house chores",
    "person.2": "team people group meeting",
    "brain.head.profile": "think mind reason psychology",
    "brain": "think mind memory intelligence",
    "globe": "world web internet language translate",
    "photo": "image picture",
    "paintbrush": "design art paint style",
    "paintpalette": "design colors art",
    "music.note": "music song audio",
    "film": "movie video",
    "mic": "record voice podcast speak",
    "target": "goal aim focus objective",
    "trophy": "win award achievement goal",
    "flag": "goal milestone report",
    "bed.double": "sleep rest recovery",
    "moon.zzz": "sleep rest night",
    "drop": "water hydration",
    "pills": "medicine medication supplement",
    "stethoscope": "doctor health medical",
    "waveform.path.ecg": "heart rate health cardio",
    "timer": "countdown interval",
    "stopwatch": "time lap interval",
    "scalemass": "weight weigh scale",
    "flame": "calories burn hot trending",
    "puzzlepiece.extension": "plugin extension add-on mcp",
    "puzzlepiece": "puzzle plugin extension",
    "server.rack": "server mcp backend infrastructure",
    "point.3.connected.trianglepath.dotted": "connect integration network mcp delegate",
    "gearshape": "settings configure setup",
    "wrench.and.screwdriver": "tools setup configure fix",
    "key": "password secret api key credential",
    "lock": "secure private password",
    "shield": "security protect safe",
    "newspaper": "news article",
    "translate": "language translation",
    "gift": "present birthday gift idea",
    "birthday.cake": "birthday party celebrate",
    "party.popper": "celebrate party event",
    "pawprint": "pet dog cat animal",
    "tree": "nature outdoors",
    "sun.max": "weather sunny day",
    "cloud.rain": "weather rain forecast",
    "camera": "photo picture",
    "gamecontroller": "game play gaming",
    "briefcase": "work job business career",
    "building.2": "office company business city",
    "megaphone": "announce marketing promote",
    "quote.bubble": "quote testimonial",
    "receipt": "expense invoice bill",
    "storefront": "shop store business",
    "shippingbox": "package delivery order",
    "wallet.pass": "wallet pass ticket",
}


def macos_version(release, table):
    raw = table.get(release, {}).get("macOS")
    if not raw:
        return None
    return tuple(int(p) for p in raw.split("."))


def words(name):
    return [w for w in re.split(r"[.\s]+", name) if w and not w.isdigit()]


def widget_icons():
    text = WIDGET_CATALOG.read_text()
    block = text.split("iconsInOrder: [String] = [", 1)[1].split("]", 1)[0]
    return re.findall(r'"([^"]+)"', block)


def main():
    availability = plistlib.loads((GLYPHS / "name_availability.plist").read_bytes())
    introduced = availability["symbols"]
    releases = availability["year_to_release"]
    search = plistlib.loads((GLYPHS / "symbol_search.plist").read_bytes())

    def available(name):
        release = introduced.get(name)
        version = release and macos_version(release, releases)
        return bool(version) and version <= MAX_MACOS

    dropped = []
    seen_overall = set()
    out = []
    for cid, title, block in CATEGORIES:
        names = []
        for name in block.split():
            if name in names:
                continue
            if not available(name):
                dropped.append(name)
                continue
            names.append(name)
        out.append({"id": cid, "title": title, "symbols": names})
        seen_overall.update(names)

    # Every widget icon is in the catalog, so the two curated lists can't drift.
    missing = [n for n in widget_icons() if n not in seen_overall]
    objects = next(c for c in out if c["id"] == "objects")
    for name in missing:
        if available(name):
            objects["symbols"].append(name)
            seen_overall.add(name)
        else:
            dropped.append(name)

    keywords = {}
    for name in sorted(seen_overall):
        kw = []
        for k in list(search.get(name, [])) + SYNONYMS.get(name, "").split():
            k = k.strip().lower()
            if k and k not in kw and k not in words(name):
                kw.append(k)
        keywords[name] = kw

    document = {
        "comment": "Generated by scripts/generate-symbol-catalog.py. Every symbol draws on macOS 15.",
        "categories": [
            {
                "id": c["id"],
                "title": c["title"],
                "symbols": [{"name": n, "keywords": keywords[n]} for n in c["symbols"]],
            }
            for c in out
        ],
    }
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(document, indent=1, ensure_ascii=False) + "\n")
    print(f"{len(seen_overall)} unique symbols in {len(out)} categories -> {OUT}")
    if dropped:
        print("dropped (unknown or newer than macOS 15):", " ".join(sorted(set(dropped))), file=sys.stderr)


if __name__ == "__main__":
    main()
