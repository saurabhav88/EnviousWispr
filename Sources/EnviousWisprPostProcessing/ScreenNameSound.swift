import Foundation

/// How a written name sounds in English, roughly, so two spellings of one name can be compared
/// (#5556 part 3). `Kathy` and `Cathy`, `Sean` and `Shaun`, `Shivon` and `Siobhan`.
///
/// Pure letter rules, no model and no lookup outside this file. One name can have several readings
/// (`Joaquin`, `Xi`), so `readings` returns a small set and callers compare the best pair.
///
/// The alphabet of a reading: consonants keep one symbol per sound (`S` = sh, `C` = ch, `T` = th,
/// `N` = ng, `J` = j or soft g), vowels are `a e i o u` for short sounds and `A E I O U` for long ones,
/// `@` for an unstressed vowel.
package enum ScreenNameSound {
  /// Only plain letters and symbols are read here, so one is a single number. A `Character` costs far more,
  /// and the names of a full window are read while the paste waits.
  fileprivate typealias Letter = Unicode.Scalar

  /// One way to say a word, with everything that a comparison needs of it. The paste waits for up to a
  /// million comparisons, so they work on numbers that are made once.
  package struct Reading: Sendable, Equatable {
    package var text: String { String(decoding: symbols.map { UInt8($0 + 64) }, as: UTF8.self) }
    /// The symbols as numbers from 0 (`@`) to 58 (`z`). Another character counts as `@`.
    fileprivate let symbols: [Int]
    /// The cost of all symbols.
    fileprivate let weight: Double
    fileprivate let consonants: [Int]

    init(_ text: String) { self.init(Array(text.unicodeScalars)) }

    fileprivate init(_ text: [Letter]) {
      symbols = text.map { (64...122).contains($0.value) ? Int($0.value) - 64 : 0 }
      weight = symbols.reduce(0) { $0 + gaps[$1] }
      consonants = symbols.filter { isConsonant[$0] }
    }

    static func + (first: Reading, last: Reading) -> Reading { Reading(first.text + last.text) }
  }

  /// Names whose letters say nothing about the sound. Kept short: only spellings that no rule reaches.
  private static let irregular: [String: String] = [
    "sean": "Son", "shaun": "Son", "shawn": "Son", "siobhan": "Siv@n", "niamh": "nEv",
    "aoife": "Efa",
    "saoirse": "sErSa", "caoimhe": "kEva", "eoin": "On", "owen": "O@n", "ewan": "U@n",
    "euan": "U@n",
    "stephen": "stEv@n", "steven": "stEv@n", "stephan": "stef@n", "john": "jon", "jon": "jon",
    "thomas": "tom@s", "tomas": "tom@s", "geoffrey": "JefrE", "jeffrey": "JefrE", "geoff": "Jef",
    "hugh": "hU", "hugo": "hUgO", "leigh": "lE", "lee": "lE", "li": "lE", "isla": "Ila",
    "nguyen": "win",
    "phoebe": "fEbE", "zoe": "zOE", "chloe": "klOE", "yvonne": "ivon", "yves": "Ev",
    "jacques": "Jok",
    "guy": "gI", "eli": "ElI", "philippe": "filEp", "phillipe": "filEp", "lucia": "lUSa",
    "joaquin": "wokEn", "jorge": "horhA", "jose": "hOzA",
    "jesus": "hAsUs",
    "javier": "havEer",
    "elisabeth": "elizab@T", "elizabeth": "elizab@T", "stephens": "stEv@ns",
    "stevens": "stEv@ns", "alan": "al@n", "allen": "al@n", "allan": "al@n", "alen": "al@n",
    "ashley": "aSlE", "ashleigh": "aSlE", "ashlee": "aSlE", "aidan": "Ad@n", "aiden": "Ad@n",
    "aidyn": "Ad@n", "diane": "dIan", "dianne": "dIan", "riley": "rIlE", "reilly": "rIlE",
    "rylee": "rIlE", "leila": "lIla", "lila": "lIla", "omar": "Omar", "umar": "Omar",
    "ahmad": "am@d", "ahmed": "am@d", "brittany": "britnE", "brittney": "britnE",
    "britney": "britnE", "barbara": "barbra", "barbra": "barbra", "haley": "hAlE",
    "hayley": "hAlE", "hailey": "hAlE", "susan": "sUzan", "suzanne": "sUzAn", "whyte": "wIt",
    "white": "wIt", "deborah": "debra", "debra": "debra", "vivian": "vivEan", "vivien": "vivEan",
    "reuben": "rUb@n", "ruben": "rUb@n", "leo": "lEO", "lio": "lEO", "snyder": "snId@r",
    "schneider": "snId@r", "snider": "snId@r", "isaac": "Iz@k", "izaak": "Iz@k",
    "kathryn": "kaTrin", "katherine": "kaTrin", "catherine": "kaTrin", "cathryn": "kaTrin",
    "naomi": "nAOmE", "noemi": "nAOmE", "schmidt": "Smit", "schmitt": "Smit",
    "johnson": "jons@n", "rodgers": "roJ@rs", "rogers": "roJ@rs", "graham": "gram",
    "graeme": "gram", "jacqueline": "jaklin", "jaclyn": "jaklin", "jacklyn": "jaklin",
    "alicia": "aliSa", "alisha": "aliSa", "priya": "prEa", "pria": "prEa", "jamie": "JAmE",
    "jaime": "JAmE", "moore": "mor", "more": "mor", "jayden": "JAd@n", "jaden": "JAd@n",
    "hussain": "husAn", "hussein": "husAn", "stewart": "stU@rt", "stuart": "stU@rt",
    "vivienne": "vivEen",
    "rhys": "rEs", "krzysztof": "kSiStof", "leighanne": "lEan", "leanne": "lEan",
    "caitlin": "kAtlin", "katelyn": "kAtlin", "youssef": "yUs@f", "yusuf": "yUs@f",
    "schaefer": "SAfer",
    "schaffer": "SAfer", "michaela": "mikAla", "meghan": "mAgan", "megan": "mAgan",
    "katelynn": "kAtlin", "kaitlyn": "kAtlin", "kaitlin": "kAtlin", "caitlyn": "kAtlin",
    "michael": "mIkel",
    "meyer": "mIer", "meier": "mIer", "maier": "mIer", "mayer": "mIer", "makayla": "mikAla",
    "xavier": "zAvEer", "xiomara": "zEomara", "ximena": "himAna",
    "cillian": "kilEan", "killian": "kilEan", "kilian": "kilEan", "ciara": "kEra",
    "kira": "kEra", "kiera": "kEra", "keira": "kEra", "roisin": "roSEn", "rosheen": "roSEn",
    "sinead": "SinAd", "padraig": "podrig", "tadhg": "tIg", "eoghan": "O@n", "ruairi": "rorE",
    "rory": "rorE", "oisin": "oSEn", "grainne": "gronya", "aisling": "aSlin", "ashling": "aSlin",
    "orlaith": "orla", "orla": "orla", "cian": "kEan", "kian": "kEan", "deirdre": "dErdra",
    "maeve": "mAv", "neve": "nEv", "sian": "Son", "ceri": "kerE", "keri": "kerE",
    "dafydd": "daviT", "huw": "hU", "ioan": "yOan", "llewellyn": "luelin", "qiu": "CU",
    "xu": "SU", "hsu": "SU", "shu": "SU", "zhao": "Jow", "zhang": "JaN", "zhou": "JO",
    "cai": "tsI", "tsai": "tsI", "huynh": "win", "nguyet": "wet", "thuy": "twE", "phuong": "fuN",
    "xiao": "Sow", "xin": "Sin", "joao": "Zow", "ines": "inez", "inez": "inez", "soren": "sor@n",
    "jurgen": "yurg@n", "jorg": "yorg", "chiara": "kEara", "giulia": "JUlEa", "giulio": "JUlEO",
    "gianluca": "JonlUka", "giovanna": "JOvona", "margaux": "morgO", "margot": "morgO",
    "margo": "morgO", "thibault": "tEbO", "tebow": "tEbO", "renaud": "r@nO", "benoit": "benwo",
    "guillaume": "gEOm", "beauchamp": "bEC@m", "beecham": "bEC@m", "siemens": "sEm@ns",
    "thiago": "tEogO", "tiago": "tEogO", "anais": "anaEs", "guilherme": "gElerm",
    "matthias": "matEas", "etienne": "etyen", "genevieve": "Jen@vEv", "francois": "fronswo",
    "jean": "JEn", "mathieu": "matyU", "camille": "kamEl", "elodie": "elOdE", "aurelie": "orelE",
    "loic": "lOEk", "noemie": "nOemE", "wojciech": "voyCek", "agnieszka": "agnyeSka",
    "malgorzata": "malgoZata", "andrzej": "onJA", "jerzy": "yeZE", "lukasz": "lUkoS",
    "tomasz": "tomoS", "zofia": "zofEa", "pawel": "povel", "michal": "mEhow", "kasia": "koSa",
    "dvorak": "dvorZak", "jiri": "yErZE", "milos": "mEloS", "zeljko": "Zelko", "hakan": "hokon",
    "asa": "Osa", "bjork": "byork", "jens": "yens", "johan": "yOhan", "joost": "yOst",
    "geert": "gArt", "jimena": "himAna", "itzel": "Etsel", "xochitl": "sOCEl", "inigo": "inEgO",
    "porsche": "porSa", "hermes": "ermAz", "nestle": "neslA", "givenchy": "JivonSE",
    "huawei": "wowA", "hyundai": "hundA", "xero": "zErO", "ikea": "IkEa", "asus": "AsUs",
    "adobe": "adObE", "kaylee": "kAlE", "kayleigh": "kAlE", "kaleigh": "kAlE", "caleigh": "kAlE",
    "rylie": "rIlE", "cate": "kAt", "kate": "kAt", "brandi": "brandE", "brandy": "brandE",
    "smythe": "smIT", "blythe": "blIT", "reese": "rEs", "reece": "rEs", "jaxon": "Jakson",
    "jackson": "Jakson", "zack": "zak", "zach": "zak", "zac": "zak", "nic": "nik", "nick": "nik",
    "nik": "nik", "mikhail": "mikAl", "yann": "yan",
    "julia": "JUlEa", "julio": "hUlEO", "joe": "JO", "jo": "JO", "zero": "zErO", "fanshaw": "fanSo",
    "fanshawe": "fanSo", "featherstonhaugh": "fanSo", "portia": "porSa", "zhuo": "Zow",
    "sorin": "sorin",
  ]

  /// Up to `limit` ways to read `word`. Empty for a word without letters.
  package static func readings(_ word: String, limit: Int = 12) -> [Reading] {
    let letters = plain(word)
    guard !letters.isEmpty else { return [] }
    var out: [[Letter]] = []
    if let fixed = irregular[letters] { out.append(Array(fixed.unicodeScalars)) }
    for respelled in ScreenHardNames.respellings[letters] ?? [] {
      out.append(regular(Array(respelled.replacing("ow", with: "auw").unicodeScalars)))
    }
    // Read by its letters, "Eli" would be "Ellie".
    if letters == "eli" { return out.map { Reading($0) } }
    // The accents say how a name sounds: "Muñoz", "Đorđe", "Šárka".
    var spellings = spellingVariants(Array(letters.unicodeScalars))
    if !word.utf8.allSatisfy({ $0 < 128 }) {
      let respelled = plain(String(word.lowercased().flatMap { accents[$0] ?? String($0) }))
      if respelled != letters {
        spellings = spellingVariants(Array(respelled.unicodeScalars)) + spellings
      }
    }
    for variant in spellings {
      let sound = regular(variant)
      if !sound.isEmpty, !out.contains(sound) { out.append(sound) }
      if out.count >= limit { break }
    }
    return out.map { Reading($0) }
  }

  /// `word` as somebody says it who does not know the name: a hard "c" and a hard "g" before e, i and y
  /// ("Kipolina" for Cipollina). Nil when it has neither. It is no part of `readings`, because the word
  /// checks learned with those.
  static func misread(_ word: String) -> Reading? {
    let letters = Array(plain(word).unicodeScalars)
    func isSoft(_ i: Int) -> Bool {
      (letters[i] == "c" || letters[i] == "g") && i + 1 < letters.count
        && ["e", "i", "y"].contains(letters[i + 1])
    }
    guard letters.indices.contains(where: isSoft) else { return nil }
    return Reading(
      regular(
        letters.indices.flatMap { i -> [Letter] in
          isSoft(i) ? (letters[i] == "c" ? ["k"] : ["g", "h"]) : [letters[i]]
        }))
  }

  /// Lower case ASCII letters only: `Renée` and `Renee` are one spelling here.
  package static func plain(_ word: String) -> String {
    let folded = word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    var out = ""
    for ch in folded {
      switch ch {
      case "ß": out += "ss"
      case "ø": out += "o"
      case "ł": out += "l"
      case "æ": out += "ae"
      case "œ": out += "oe"
      case "đ", "ð": out += "d"
      case "þ": out += "th"
      default: if ch.isASCII, ch.isLetter { out.append(ch) }
      }
    }
    return out
  }

  private static let accents: [Character: String] = [
    "ñ": "ny", "ń": "ny", "ň": "ny", "ś": "sh", "š": "sh", "ş": "sh", "ș": "sh", "č": "ch",
    "ć": "ch", "ž": "zh",
    "ż": "zh", "ź": "zh", "ř": "rzh", "ł": "w", "ó": "oo", "ů": "oo", "ü": "oo", "ğ": "", "ț": "ts",
    "ţ": "ts",
    "ě": "ye", "å": "o", "đ": "j", "ą": "on", "ę": "en", "ø": "u", "ö": "u", "ã": "an",
  ]

  /// Letter groups that languages read in more than one way. Each rule adds a respelling.
  private static let branches: [(find: String, use: [String])] = [
    ("sio", ["sho"]), ("bh", ["v"]), ("mh", ["v"]), ("dh", ["d"]), ("aoi", ["ee"]), ("cz", ["ch"]),
    ("sz", ["sh"]), ("rz", ["zh"]), ("sch", ["sh"]), ("tsch", ["ch"]), ("ch", ["sh", "k"]),
    ("gn", ["ny"]),
    ("gli", ["li"]), ("x", ["sh", "z", "h"]), ("zh", ["j"]), ("q", ["ch"]),
    ("j", ["y", "h", "zh"]),
    ("w", ["v"]), ("ll", ["y"]), ("ei", ["ie", "ay"]), ("ie", ["ee"]), ("g", ["j"]), ("th", ["t"]),
    ("ng", ["n"]), ("kn", ["n"]), ("ps", ["s"]), ("ij", ["ay"]), ("oe", ["u"]), ("eu", ["oy"]),
    ("z", ["ts"]),
    ("kj", ["ch", "ki"]), ("aa", ["o"]),
    ("ey", ["igh"]), ("ei", ["igh"]), ("ai", ["igh"]), ("ay", ["igh"]), ("aye", ["igh"]),
    ("c", ["ts", "ch"]), ("au", ["ow"]), ("ae", ["ay"]),
  ]

  private static let branchLetters = branches.map { rule in
    (find: Array(rule.find.unicodeScalars), use: rule.use.map { Array($0.unicodeScalars) })
  }

  private static func spellingVariants(_ letters: [Letter]) -> [[Letter]] {
    var out = [letters]
    // "Nkosi", "Mbappe": the first letter is a syllable of its own.
    if letters.count >= 2, letters[0] == "n" || letters[0] == "m", !isVowel(letters[1]),
      !["y", "c", "h", letters[0]].contains(letters[1])
    {
      out.append(["e"] + letters)
    }
    for rule in branchLetters where place(of: rule.find, in: letters) != nil {
      for use in rule.use {
        for base in out.prefix(4) {
          let next = replacing(rule.find, with: use, in: base)
          if !out.contains(next) { out.append(next) }
        }
      }
      if out.count > 24 { break }
    }
    return out
  }

  /// Where `part` begins in `letters`, at `from` or later.
  private static func place(of part: [Letter], in letters: [Letter], from: Int = 0) -> Int? {
    let last = letters.count - part.count
    guard last >= from else { return nil }
    return (from...last).first { start in
      part.indices.allSatisfy { letters[start + $0] == part[$0] }
    }
  }

  private static func replacing(_ part: [Letter], with use: [Letter], in letters: [Letter])
    -> [Letter]
  {
    var out: [Letter] = []
    var from = 0
    while let start = place(of: part, in: letters, from: from) {
      out += letters[from..<start] + use
      from = start + part.count
    }
    return out + letters[from...]
  }

  private static func isVowel(_ letter: Letter?) -> Bool {
    switch letter {
    case "a", "e", "i", "o", "u": true
    default: false
    }
  }

  /// Plain English reading of a respelled word.
  private static func regular(_ c: [Letter]) -> [Letter] {
    var out: [Letter] = []
    var i = 0
    func at(_ n: Int) -> Letter? { n >= 0 && n < c.count ? c[n] : nil }
    func has(_ s: StaticString) -> Bool {
      let count = s.utf8CodeUnitCount
      return i + count <= c.count
        && (0..<count).allSatisfy { c[i + $0] == Letter(s.utf8Start[$0]) }
    }
    func isEnd(_ n: Int) -> Bool { i + n == c.count }
    func put(_ letter: Letter, _ n: Int) {
      if out.last != letter { out.append(letter) }
      i += n
    }
    while i < c.count {
      // Vowel groups first: longest match wins.
      if has("eigh") {
        put("A", 4)
        continue
      }
      if has("augh") {
        put("o", 4)
        continue
      }
      if has("ough") {
        put("O", 4)
        continue
      }
      if has("igh") {
        put("I", 3)
        continue
      }
      if has("iew") {
        put("U", 3)
        continue
      }
      if has("eau") {
        put("O", 3)
        continue
      }
      if has("ey") || has("ay") || has("ai") {
        // Unstressed `-ey` is "ee" (Tracey, Casey); elsewhere the group is "ay".
        put(has("ey") && isEnd(2) && i > 1 ? "E" : "A", 2)
        continue
      }
      if has("ei") {
        put(isEnd(2) ? "I" : "E", 2)
        continue
      }
      if has("ee") || has("ea") {
        put("E", 2)
        continue
      }
      if has("ie") {
        put(isEnd(2) && i <= 1 ? "I" : "E", 2)
        continue
      }
      if has("oa") {
        put("O", 0)
        if at(i + 2) == "n", at(i + 3) == "n" { put("a", 0) }
        i += 2
        continue
      }
      if has("oe"), isEnd(2) {
        put("O", 2)
        continue
      }
      if has("oo") || has("ou") || has("ew") || has("ue") {
        put("U", 2)
        continue
      }
      if has("au") || has("aw") {
        put("o", 2)
        continue
      }
      if has("oy") || has("oi") {
        put("O", 0)
        put("E", 2)
        continue
      }
      if has("ow") {
        put("O", 2)
        continue
      }
      // Consonant groups.
      if has("sh") {
        put("S", 2)
        continue
      }
      if has("tch") {
        put("C", 3)
        continue
      }
      if has("ch") {
        put(at(i + 2) == "r" || at(i + 2) == "l" ? "k" : "C", 2)
        continue
      }
      if has("ph") {
        put("f", 2)
        continue
      }
      if has("th") {
        put("T", 2)
        continue
      }
      if has("ck") {
        put("k", 2)
        continue
      }
      if has("gh") {
        put("g", 2)
        continue
      }
      if has("wh") {
        put("w", 2)
        continue
      }
      if has("wr") {
        put("r", 2)
        continue
      }
      if has("qu") {
        put("k", 0)
        put("w", 2)
        continue
      }
      if has("ng"), isEnd(2) {
        put("N", 2)
        continue
      }
      let ch = c[i]
      let next = at(i + 1)
      switch ch {
      case "a", "e", "i", "o", "u":
        // A silent final e, also before a final s ("James"), makes the vowel before it long.
        if ch == "e", isEnd(1), out.count > 1, let last = out.last,
          !vowelSymbols.contains(Character(last))
        {
          i += 1
          continue
        }
        let afterNext = at(i + 2)
        let magic =
          !isVowel(next) && next != "y" && next != "h" && next != "x"
          && afterNext == "e" && i + 3 == c.count
        if magic {
          put(Letter(UInt8(ch.value) - 32), 1)
        } else if ch == "i", isEnd(1) || isVowel(next) {
          put("E", 1)
        } else if ch == "o", isEnd(1) || isVowel(next) {
          put("O", 1)
        } else {
          put(ch, 1)
        }
      case "y":
        if i == 0 || isVowel(at(i - 1)) && isVowel(next) {
          put(isVowel(next) ? "y" : "i", 1)
        } else if isEnd(1) || isVowel(next) {
          put("E", 1)
        } else if at(i + 2) == "e", i + 3 == c.count {
          // "Thryve", "Northlyne": like a long i.
          put("I", 1)
        } else {
          put("i", 1)
        }
      case "h":
        // Sounded only before a vowel at the start or after a vowel ("Rahul"); silent in "Sarah", "Dhruv".
        let sounded = (isVowel(next) || next == "y") && (i == 0 || isVowel(at(i - 1)))
        if sounded { put("h", 0) }
        i += 1
      case "c": put(next == "e" || next == "i" || next == "y" ? "s" : "k", 1)
      case "q": put("k", 1)
      case "x":
        put("k", 0)
        put("s", 1)
      case "g": put(next == "e" || next == "i" || next == "y" ? "J" : "g", 1)
      case "j": put("J", 1)
      default: put(ch, 1)
      }
    }
    return out
  }

  fileprivate static let vowelSymbols: Set<Character> = [
    "a", "e", "i", "o", "u", "A", "E", "I", "O", "U", "@",
  ]

  // MARK: - Comparing

  /// 1.0 = the same sound, 0.0 = nothing alike. The best pair of readings counts.
  package static func similarity(_ a: String, _ b: String) -> Double {
    similarity(readings(a), readings(b))
  }

  /// - Parameter least: what the caller needs. A pair that cannot reach it counts as 0, which saves nearly
  ///   all of the work beside a full window.
  package static func similarity(
    _ a: [Reading], _ b: [Reading], atLeast least: Double = 0
  ) -> Double {
    var best = 0.0
    for x in a {
      for y in b {
        best = max(best, pair(x, y, atLeast: least))
        if best >= 1 { return 1 }
      }
    }
    return best
  }

  /// The nearest pair of readings of what was heard and of a visible name, for the word check.
  ///
  /// `likeness` has 3 digits. Of equally near pairs the first one counts, so two texts with nothing in
  /// common give their first readings. A text without letters has the reading "".
  package static func compare(
    heard: String, shown: String
  ) -> (likeness: Double, heard: String, shown: String, sameConsonants: Bool) {
    let said = readings(heard.split(separator: " ").map { plain(String($0)) }.joined())
    let visible = readings(shown)
    var best = (likeness: 0.0, heard: said.first?.text ?? "", shown: visible.first?.text ?? "")
    for x in said {
      for y in visible {
        let likeness = pair(x, y, atLeast: 0)
        if likeness > best.likeness { best = (likeness, x.text, y.text) }
      }
    }
    return (
      (best.likeness * 1000).rounded() / 1000, best.heard, best.shown,
      sameConsonants(said, visible)
    )
  }

  /// Do two names share the same consonants in the same order, in any reading?
  package static func sameConsonants(_ a: [Reading], _ b: [Reading]) -> Bool {
    b.contains { shown in a.contains { $0.consonants == shown.consonants } }
  }

  private static let symbols = (64...122).map { Character(UnicodeScalar(UInt8($0))) }
  private static let isConsonant = symbols.map { !vowelSymbols.contains($0) && !"hwy".contains($0) }
  private static let gaps = symbols.map(gap)
  /// `swap` of each symbol with each other one.
  private static let swaps = symbols.map { x in symbols.map { swap(x, $0) } }
  private static let h = Reading("h").symbols[0]

  /// Weighted edit distance: vowels cost little, a wrong consonant costs a lot, close consonants cost half.
  private static func pair(_ x: Reading, _ y: Reading, atLeast least: Double) -> Double {
    let (a, b) = (x.symbols, y.symbols)
    if a == b { return 1 }
    guard !a.isEmpty, !b.isEmpty else { return 0 }
    let (gaps, weight) = (gaps, max(x.weight, y.weight))
    // The first sound carries a name: a different start is never a respelling of the same name.
    // A lost "h" is a small slip ("Anna" for "Hannah").
    let first = swaps[a[0]][b[0]]
    let start = first <= 0.55 ? 0 : (a[0] == h) != (b[0] == h) ? 0.1 : 0.25
    func likeness(_ distance: Double) -> Double { 1 - distance / weight - start }
    // The first sounds alone already cost this much.
    if likeness(min(first, gaps[a[0]], gaps[b[0]])) < least { return 0 }

    var row = [Double](repeating: 0, count: b.count + 1)
    for j in 1...b.count { row[j] = row[j - 1] + gaps[b[j - 1]] }
    for symbol in a {
      let (lost, swaps) = (gaps[symbol], swaps[symbol])
      var corner = row[0]
      row[0] += lost
      var nearest = row[0]
      for j in 1...b.count {
        let y = b[j - 1]
        let above = row[j]
        row[j] = min(above + lost, row[j - 1] + gaps[y], corner + swaps[y])
        nearest = min(nearest, row[j])
        corner = above
      }
      // The distance never gets smaller than the best of a row.
      if likeness(nearest) < least { return 0 }
    }
    return max(0, likeness(row[b.count]))
  }

  private static func gap(_ c: Character) -> Double {
    if c == "@" { return 0.3 }
    // Many voices drop it: "Zapia" for "Zapier".
    if c == "r" { return 0.6 }
    // "Keo" for "Kehoe".
    if c == "h" { return 0.3 }
    return vowelSymbols.contains(c) ? 0.5 : (c == "w" || c == "y" ? 0.6 : 1)
  }

  private static let close: [Set<Character>] = [
    ["s", "z"], ["S", "C", "J"], ["t", "d", "T"], ["k", "g"], ["p", "b"], ["f", "v"],
    ["m", "n", "N"],
    ["s", "S"], ["T", "f"], ["z", "J"],
  ]

  private static func swap(_ x: Character, _ y: Character) -> Double {
    if x == y { return 0 }
    let vx = vowelSymbols.contains(x)
    let vy = vowelSymbols.contains(y)
    if vx, vy {
      if x == "@" || y == "@" { return 0.1 }
      // Same letter, short against long ("a" and "A"), or two long sounds: a small slip.
      return 0.25
    }
    if vx != vy { return 1.2 }
    return close.contains { $0.contains(x) && $0.contains(y) } ? 0.4 : 1
  }
}
