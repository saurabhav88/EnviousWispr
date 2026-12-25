"""Made-up questions for the parity fixture (#5673): nine languages, then the difficult texts. Every
sentence is invented here, because this repository is public. `[x]` marks the heard text."""

# Heard text and dictionary word.
PAIRS = {
    "en": [("Clarenthal", "Klarenthal"), ("carrow", "Kairav"), ("a joint", "Joyent"), ("twist", "Tuist"),
           ("pay pal", "PayPal"), ("Quentin", "Qwen")],
    "de": [("Meier Hof", "Mayerhoff"), ("Schuhmann", "Szumann"), ("klaus thal", "Clausthal"),
           ("Grüße", "Gruess"), ("weiß", "Wyss"), ("Lorenz", "Laurenz")],
    "fr": [("Gauthier", "Gottier"), ("l'eau", "Lowe"), ("Élodie", "Elody"), ("bon jour", "BonJoor"),
           ("Sœur", "Soeur"), ("château", "Shatto")],
    "es": [("Jiménez", "Ximenes"), ("la niña", "Laninia"), ("Vásquez", "Baskez"), ("queso", "Keso"),
           ("Iñaki", "Inacki"), ("sol", "Zoll")],
    "it": [("Gianni", "Johnny"), ("la chiesa", "Lakiesa"), ("Perché", "Perkeo"), ("sciare", "Shiarre"),
           ("Bologna", "Bolonia"), ("cuore", "Kuorre")],
    "pt": [("João", "Joau"), ("coração", "Corassao"), ("São Paulo", "Sanpaolo"), ("irmã", "Irma"),
           ("Guimarães", "Gimaraish"), ("mesa", "Meza")],
    "nl": [("Van Dijk", "Vandyke"), ("schoon", "Skoon"), ("Joost", "Yoast"), ("de leeuw", "Deleu"),
           ("huis", "Hoys"), ("IJsbrand", "Isbrand")],
    "pl": [("Łukasz", "Lukash"), ("rzeka", "Zheka"), ("Wojciech", "Voytek"), ("święty", "Swienty"),
           ("dom", "Domm"), ("Szczecin", "Stettin")],
    "ru": [("Суки", "Sukey"), ("Вагнер", "Wagner"), ("ёлка", "Yolka"), ("Щукин", "Schukin"),
           ("дом", "Domm"), ("майский", "Mayski")],
}
SENTENCES = {
    "en": ["Please ask [] about the budget before Friday.", "[] was late again.",
           "It rained all day. Then [] called from the station! We left at six.",
           "I put the notes for [] on your desk, next to the blue cup",
           "We met near \"[]\" (the old one), and nobody knew why.", "Tell [], please."],
    "de": ["Kannst du [] bitte morgen anrufen?", "[] kommt später.",
           "Der Zug war voll. Ich habe [] am Fenster gesehen, aber er schlief.",
           "Das ist für [], nicht für uns.", "Wir treffen uns bei [] um halb acht",
           "Gestern sprach ich mit []; heute nicht."],
    "fr": ["Peux-tu demander à [] s'il vient ce soir ?", "[] n'est pas là.",
           "Il fait froid. J'ai vu [] près du marché, avec un grand sac.",
           "C'est pour [], je crois.", "On se retrouve chez [] à huit heures",
           "Hier, « [] » était fermé !"],
    "es": ["¿Puedes llamar a [] antes de comer?", "[] no vino ayer.",
           "Hacía calor. Entonces [] abrió la ventana y se fue.", "Es para [], no para mí.",
           "Quedamos con [] a las nueve", "¡Qué bien! [] ya está aquí."],
    "it": ["Puoi chiedere a [] se arriva domani?", "[] è già partito.",
           "Pioveva molto. Ho visto [] vicino alla stazione, con due valigie.",
           "Questo è per [], non per noi.", "Ci vediamo da [] alle otto", "Ieri [] era chiuso."],
    "pt": ["Você pode falar com [] amanhã?", "[] já saiu.",
           "Estava frio. Então [] fechou a porta e foi embora.", "Isto é para [], não para nós.",
           "A gente se encontra com [] às nove", "Ontem [] ficou em casa."],
    "nl": ["Kun je [] morgen even bellen?", "[] is er nog niet.",
           "Het was druk. Toen zag ik [] bij het raam staan, met een rode jas.",
           "Dit is voor [], niet voor ons.", "We zien elkaar bij [] om acht uur",
           "Gisteren was [] gesloten."],
    "pl": ["Czy możesz jutro zadzwonić do []?", "[] już wyszedł.",
           "Było zimno. Wtedy [] zamknął okno i poszedł do domu.", "To jest dla [], nie dla nas.",
           "Spotkamy się u [] o ósmej", "Wczoraj [] nie działał."],
    "ru": ["Ты можешь завтра позвонить []?", "[] уже ушёл.",
           "Было холодно. Тогда [] закрыл окно и пошёл домой.", "Это для [], не для нас.",
           "Встретимся у [] в восемь", "Вчера [] не работал."],
}

FAR = ("the green door on the left side of the long hall was open and " * 12).strip()
DIFFICULT = [
    ("[Clarenthal]", "Klarenthal"), ("[clarenthal]", "klarenthal"), (" [Clarenthal] ", "Klarenthal"),
    (f"{FAR} [carrow] said so.", "Kairav"), (f"Ask [carrow] why {FAR}.", "Kairav"),
    (f"{FAR} [carrow] {FAR}", "Kairav"), (f"{FAR} [a joint] {FAR}", "Joyent and the other long company name"),
    ("Open [" + "Donaudampfschifffahrtsgesellschaft und noch viel mehr" + "] now.", "DDSG"),
    ("Open [ddsg] now.", "Donaudampfschifffahrtsgesellschaftskapitänsmützenabzeichen"),
    ("Use [gpt four] for it.", "GPT-4o"), ("Use [cube control] for it.", "kubectl"),
    ("The [1984] report", "1984b"), ("Room [B12], floor 3", "B-12"), ("It costs [5,5] euro", "5.5"),
    ("Mail [anna at home] now", "anna@home.example"), ("The [C sharp] file", "C#"),
    ("Line one\nthen [Sersha] came\tback", "Saoirse"), ("Wait… [Sersha]? Yes!", "Saoirse"),
    ("Zoe\u0308 and [Zoe\u0308]", "Zoë"), ("The cafe\u0301 [Noe\u0301l] bar", "Noel"),
    ("Она сказала: [й]", "J"), ("Ο [ΝΙΚΟΣ] ήρθε χθες.", "Nikos"), ("Ο [Γιώργος] ήρθε.", "Yorgos"),
    ("İzmir'de [İpek] ile", "Ipek"), ("[ırmak] aktı", "Irmak"), ("Þetta er [Þór] hér", "Thor"),
    ("Đây là [Đặng] nhé", "Dang"), ("הנה [שרה] באה", "Sara"), ("جاء [محمد] أمس", "Mohamed"),
    ("मेरा दोस्त [राहुल] है", "Rahul"), ("我 见 [小明] 了", "Xiaoming"), ("これは [さくら] です", "Sakura"),
    ("안녕 [민수] 씨", "Minsu"), ("สวัสดี [สมชาย] ครับ", "Somchai"), ("Hi [👩‍💻 Ada] 🎉", "Ada"),
    ("The ﬁle of [ﬁnn] is ½ done", "Finn"), ("A\u00a0[Sersha]\u00a0B", "Saoirse"),
    ("Say [aaa bbb] twice", "aabb"), ("[Knight] and night", "Nite"), ("[pterodactyl] bones", "Teradactil"),
    ("[Psalm] book", "Salm"), ("[wrench] set", "Rench"), ("the [thee] end", "The"),
    ("a [b] c", "B"), ("x << [Sersha] >> y", "Saoirse"), ("<s> [Sersha] </s>", "Saoirse"),
    ("snake_case [my var] here", "my_var"), ("Is it [O'Brien]'s?", "OBrien"),
    ("The [Coca Cola] can", "Coca-Cola"), ("[MüLLER] rief an", "Mueller"),
    ("Ask [Sersha] now. ", "Saoirse"), ("Ask [carrow] now.\n\n", "Kairav"), ("Then [twist] ran\u00a0", "Tuist"),
    ("I saw [Quentin] there\x85", "Qwen"),
]


def all_questions():
    """(sentence, start, end, word), with places in code points."""
    marked = [
        (sentence.replace("[]", f"[{heard}]"), word)
        for language, pairs in PAIRS.items()
        for i, (heard, word) in enumerate(pairs)
        for j, sentence in enumerate(SENTENCES[language]) if (i + j) % 6 != 5]
    for text, word in marked + DIFFICULT:
        start, end = text.index("["), text.index("]") - 1
        yield text.replace("[", "", 1).replace("]", "", 1), start, end, word
