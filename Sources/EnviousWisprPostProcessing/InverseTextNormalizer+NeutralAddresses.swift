import Foundation

/// #3226: spoken addresses, links and codes in French, Spanish, Polish and Dutch, on a take the
/// app resolved as non-English (`normalizeLanguageNeutral`). #3233 adds German, Russian,
/// Portuguese and Italian (perfect-hearing baseline 68/120 before, same method; #3233 baseline v1).
///
/// Target is the CORRECTLY HEARD sentence: a speaker of these languages uses Whisper with the
/// language set and repairs a misheard word with the custom dictionary, which runs before this
/// cleanup (founder, 2026-09-26). Measured on 120 Azure clips (#3226 baseline v3): perfect-hearing
/// transcripts 54/120 before this file. No open-source inverse normalizer covers these shapes for
/// Polish or Dutch (NeMo has fr/es spelled-letter emails only; survey on #3226); the word lists
/// follow NeMo's fr/es electronic tables and each language's own dictionary words.
///
/// Every pass converts a whole address or nothing, and runs ONLY on this route, so English output
/// is untouched. A lost word is never inferred: `Localhost 2.3000` stays as written.
extension InverseTextNormalizer {

  // MARK: - Word tables

  /// One language's spoken URL syntax. Multi-word phrases match with any whitespace between
  /// their words; `glueSlash` lets the recogniser's `schuine streephelp` read as slash + segment.
  /// A row groups one language's words; every row runs on every neutral take (#3233 plan G1).
  struct SpokenURLWords {
    let dot: [String]
    let slash: [String]
    let colon: [String]
    let glueSlash: Bool
    /// This language's spoken question mark (#3233); `allQueryWords` reads every row's.
    var query: [String] = []
  }

  static let spokenURLWords: [SpokenURLWords] = [
    // French; Parakeet writes `bar oblique` for `barre oblique`.
    SpokenURLWords(
      dot: ["point"], slash: ["barre oblique", "bar oblique"],
      colon: ["deux points", "deux-points"], glueSlash: false),
    SpokenURLWords(dot: ["punto"], slash: ["barra"], colon: ["dos puntos"], glueSlash: false),
    SpokenURLWords(dot: ["kropka"], slash: ["ukośnik"], colon: ["dwukropek"], glueSlash: false),
    SpokenURLWords(
      dot: ["punt"], slash: ["schuine streep"], colon: ["dubbele punt"], glueSlash: true),
    // #3233. German nouns arrive capitalised (`Punkt`); every pattern here is case-insensitive.
    SpokenURLWords(
      dot: ["punkt"], slash: ["schrägstrich"], colon: ["doppelpunkt"], glueSlash: false,
      query: ["fragezeichen"]),
    SpokenURLWords(
      dot: ["точка"], slash: ["слэш", "слеш", "косая черта"], colon: ["двоеточие"],
      glueSlash: false, query: ["вопросительный знак"]),
    SpokenURLWords(
      dot: ["ponto"], slash: ["barra"], colon: ["dois pontos"], glueSlash: false,
      query: ["ponto de interrogação"]),
    // Italian shares `punto` and `barra` with Spanish; `barra obliqua` is the full name, and the
    // Spanish row's `barra` never reads its first word alone (`neutralSlashAlt`).
    SpokenURLWords(
      dot: ["punto"], slash: ["barra obliqua", "barra"], colon: ["due punti"], glueSlash: false,
      query: ["punto interrogativo"]),
  ]

  /// `alt` for phrases: whitespace inside a phrase matches any run of whitespace, and a straight
  /// or typographic apostrophe matches either.
  static func phraseAlt(_ phrases: [String]) -> String {
    phrases.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
      .map { p in
        p.split(separator: " ").map {
          NSRegularExpression.escapedPattern(for: String($0)).replacingOccurrences(
            of: "'", with: "['’]")
        }.joined(separator: #"\s+"#)
      }.joined(separator: "|")
  }

  /// Every language's spoken question mark (the shared list and each row's own).
  static let allQueryWords = spokenQueryWords + spokenURLWords.flatMap { $0.query }

  /// Dot words as a separator alternation that never reads the first word of a spoken question
  /// mark: Portuguese `ponto de interrogação` is not a dot and a `.de` label (cloud review, PR
  /// #3235). Used by every neutral host and email separator.
  static func neutralDotAlt(_ dots: [String]) -> String {
    let tails = allQueryWords.compactMap { q -> String? in
      guard let d = dots.first(where: { q.lowercased().hasPrefix($0.lowercased() + " ") })
      else { return nil }
      return String(q.dropFirst(d.count + 1))
    }
    let base = #"(?:"# + phraseAlt(dots) + #")"#
    guard !tails.isEmpty else { return base }
    return base + #"(?!\s+(?:"# + phraseAlt(tails) + #")(?![\p{L}\p{M}\p{N}]))"#
  }

  /// `addressWordPairs`' dot words, guarded as above.
  static let neutralAddressDotAlt = neutralDotAlt(
    Array(Set(addressWordPairs.values.flatMap { $0 })))

  /// A Unicode label: letters (with combining marks after a base), digits, inner `_`/`-`.
  static let uLabel = #"[\p{L}\p{N}][\p{L}\p{M}\p{N}_-]*(?<![_-])"#
  static let neutralTLDAlt = alt(
    Set(
      ["com", "org", "io", "co", "dev", "me", "net", "edu", "gov", "ai", "app", "xyz"]
        + countryCodeTLDs + neutralExtraTLDs + Array(spokenTLDWords.keys)))

  /// #3233: endings the neutral route reads and the shared `countryCodeTLDs` refuses. `it` is
  /// refused there because the ENGLISH frame would read "at the dot it" (#2763 D2); here it needs a
  /// written dot or a non-English dot word (`neutralTLDSeparatorAllowed`). `br` is Brazil.
  static let neutralExtraTLDs = ["br", "it"]
  /// A country ending said as a word: Russian `точка ру` is `.ru` (Gramota). Read only after
  /// `точка` (`neutralTLDSeparatorAllowed`) and written as the ASCII ending.
  static let spokenTLDWords: [String: String] = ["ру": "ru"]
  /// The email endings of the neutral route: the shared ones plus the two above.
  static let neutralEmailTLDs = Set(
    ["com", "org", "io", "co", "dev", "me", "net", "edu", "gov"] + countryCodeTLDs
      + neutralExtraTLDs + Array(spokenTLDWords.keys))
  static let neutralEmailTLDAlt = alt(neutralEmailTLDs)
  /// Also the wider list of a host that already has its dot (#5620).
  static let neutralDottedTLDAlt = alt(neutralEmailTLDs.union(joinedAddressEndings))

  /// May this ending follow this separator? `before` is the text up to the ending. `it` never after
  /// the English `dot`; a spoken ending word only after its own language's dot word.
  static func neutralTLDSeparatorAllowed(_ tld: String, before: String) -> Bool {
    switch tld.lowercased() {
    case "it": return firstMatch(#"(?:^|\s)dot\s+$"#, before) == nil
    case "ру": return firstMatch(#"(?:^|\s)точка\s+$"#, before) != nil
    default: return true
    }
  }

  static func writtenTLD(_ tld: String) -> String { spokenTLDWords[tld.lowercased()] ?? tld }

  /// A spoken ending word before the last label (`… точка ру точка com`): `ру` is read only as the
  /// ending, so such a domain is left as said (local Codex r2). Every domain writer checks this:
  /// the link host (`neutralCanonicalHost`), `neutralUnicodeEmails` and `gluedAtWord`; the ASCII
  /// `emails` frame cannot hold a Cyrillic label.
  static func hasInnerSpokenTLDWord(_ domainLabels: [String]) -> Bool {
    domainLabels.contains { spokenTLDWords[$0.lowercased()] != nil }
  }

  // MARK: - Dash words (neutral route only)

  /// Dash words the neutral route reads in a code, beside the shared `foreignDashWords`. Kept
  /// out of `dashWordAlt`, which the English route and the date guard also read.
  static let neutralOnlyDashWords = [
    "łącznik", "myślnik", "kreska",  // Polish
    "streepje", "koppelteken", "koppel teken",  // Dutch
    "trait d'union",  // French
    "дефис", "тире",  // Russian (#3233)
  ]
  /// #5620: the spoken underscore. No route but the English one writes it, so it is read only to
  /// see that a name began earlier ("max unterstrich mustermann at gmail.com" stays as said).
  static let neutralUnderscoreWords = [
    "underscore", "unterstrich", "guion bajo", "guión bajo", "barra baja", "sublinhado",
    "underline", "trattino basso", "tiret bas", "laag streepje", "подчёркивание", "подчеркивание",
    "podtržítko", "podčiarkovník", "podkreślnik", "podkreślenie", "understreck", "understreg",
    "understrek",
  ]
  static let dutchDashWords: Set<String> = ["streepje", "koppelteken", "koppel teken"]
  static let neutralDashWordAlt =
    phraseAlt(Array(foreignDashWords) + neutralOnlyDashWords + Array(englishDashWords))
  /// Dutch digit words, read only as the number of a code joined by a Dutch dash word
  /// (`GPT streepje vier`). `een` is left out: it is the article.
  static let dutchDigitWords: [String: String] = [
    "nul": "0", "één": "1", "twee": "2", "drie": "3", "vier": "4", "vijf": "5", "zes": "6",
    "zeven": "7", "acht": "8", "negen": "9",
  ]

  // MARK: - Number dot words (neutral route only)

  /// Polish `kropka`, Dutch `punt` and Russian `точка` between DIGITS (`2 kropka 5 kropka 0`).
  /// Neutral route only: the English route's `numberDotWordAlt` is unchanged.
  static let neutralNumberDotWordAlt = numberDotWordAlt + "|kropka|punt|точка"

  // MARK: - Emails with Unicode names, or a domain the recogniser already dotted

  /// Short function words that stand right before an at-word when the NAME was not heard
  /// ("envía a arroba gmail punto com", "stuur een bericht naar apenstaartje gmail punt com";
  /// local Codex diff review). A one-label name from this set is never a mailbox on the neutral
  /// route: converting it would invent an address the speaker did not say.
  static let neutralNameRefusedWords: Set<String> = [
    "a", "al", "de", "del", "en", "para", "por", "con", "y", "o", "e", "u", "es", "la", "el", "los",
    "las", "un", "una",  // es
    "à", "au", "aux", "du", "des", "pour", "par", "avec", "et", "ou", "le", "les", "une", "chez",  // fr
    "do", "na", "w", "z", "i", "dla", "od", "to", "jest", "ze", "we",  // pl
    "naar", "aan", "voor", "van", "met", "of", "het", "een", "op", "in", "bij", "is",  // nl
    "an", "zu", "für", "und", "oder", "der", "die", "das", "ein", "eine", "mit", "bei",  // de
  ]

  static func isRefusedNeutralName(_ labels: [String]) -> Bool {
    labels.count == 1 && neutralNameRefusedWords.contains(labels[0].lowercased())
  }

  /// #3233: the same missing-name refusal for Russian, Portuguese and Italian, applied ONLY to that
  /// language's address (Codex plan r3): kept out of the shared set above so a one-word mailbox in
  /// another language is never refused. Portuguese `arroba` is also Spanish, so the Portuguese words
  /// apply only when `ponto` marks the address as Portuguese, or when no spoken dot word says which
  /// language it is (#5620), or in the glued Portuguese shape.
  static let russianNameRefusedWords: Set<String> = ["на", "и", "в", "это", "к", "для"]
  static let portugueseNameRefusedWords: Set<String> = [
    "ao", "aos", "à", "que", "em", "o", "os", "é",
  ]
  static let italianNameRefusedWords: Set<String> = [
    "ai", "alla", "allo", "alle", "il", "lo", "di", "della",
  ]

  /// #5620: at-words that speakers do not use to name a website, so a one-word name before a host
  /// that already has its dot is a mailbox unless it is refused. `małpa` (monkey) and the others
  /// still need an address word there.
  static let atWordsNeverNamingAWebsite: Set<String> = [
    "arroba", "arobase", "chiocciola", "apenstaartje", "apestaartje", "собака", "собачка",
    "zavináč",
  ]

  /// #5620: words of a command, of talk about the sign, or of the sentence around the address
  /// ("mon adresse est arobase solaris.fr") that stand before an at-word when no name was said or
  /// heard. One list per language, like the sets above.
  static let spanishTalkWords = wordSet(
    """
    escribe escribes escribir pon poner falta usa usar añade añadir borra primero luego después
    símbolo signo tecla lleva tiene sin no mi tu su como sobre desde hasta se está dirección palabra
    """)
  static let portugueseTalkWords = wordSet(
    """
    escreve escreva escrever digite digita coloca coloque falta usa use adicione primeiro depois
    símbolo sinal tecla sem não meu minha seu sua no como sobre endereço palavra
    """)
  static let talkWords: [String: Set<String>] = {
    let russian = russianNameRefusedWords.union(
      wordSet(
        """
        напиши введи поставь добавь забыл нет сначала потом символ знак значок без не моя твоя
        наша ваша эта та мой твой наш ваш у от с по как адрес почта почту слово
        """))
    let dutch = wordSet(
      """
      schrijf typ type zet gebruik mist eerst dan symbool teken zonder geen mijn je jouw uw dat dit
      deze als uit over ook adres woord
      """)
    let polish = wordSet("wpisz napisz dodaj najpierw potem znak symbol")
    return [
      "arobase": wordSet(
        """
        écris écrivez tape tapez tapes mets mettez ajoute ajoutez manque utilise utilisez puis
        ensuite symbole signe caractère sans pas est sur dans mon ma mes ton ta tes son sa ses
        notre votre comme adresse abord hui mot
        """),
      "chiocciola": italianNameRefusedWords.union(
        wordSet(
          """
          scrivi digita metti aggiungi inserisci usa manca prima poi subito simbolo segno senza
          non mia tua sua nostra vostra questa quella una è nel nella nello sul sulla dal dalla per
          su come indirizzo parola
          """)),
      "apenstaartje": dutch, "apestaartje": dutch,
      "małpa": polish, "malpa": polish,
      "собака": russian, "собачка": russian, "sobaka": russian,
      "zavináč": wordSet(
        """
        napiš napište zadej přidej chybí nejdřív pak symbol znak bez je v ve k ke pro s se přes můj
        moje adresa slovo
        """),
    ]
  }()

  /// Every refused name of the at-word's language or languages.
  static func refusedNames(atWord: String) -> Set<String> {
    atWord == "arroba"
      ? spanishTalkWords.union(portugueseTalkWords).union(portugueseNameRefusedWords)
      : talkWords[atWord] ?? []
  }

  /// `dots` are the spoken dot-words of the address, lower-cased.
  static func isRefusedLanguageName(_ labels: [String], atWord: String, dots: [String]) -> Bool {
    guard labels.count == 1 else { return false }
    let name = labels[0].lowercased()
    let atWord = atWord.lowercased()
    // `arroba` is Spanish and Portuguese: the words of both, unless a dot word says which.
    guard atWord == "arroba" else { return talkWords[atWord]?.contains(name) == true }
    if dots.contains("ponto") {
      return portugueseNameRefusedWords.contains(name) || portugueseTalkWords.contains(name)
    }
    if spanishTalkWords.contains(name) { return true }
    guard !dots.contains("punto") else { return false }
    return portugueseTalkWords.contains(name) || portugueseNameRefusedWords.contains(name)
  }

  /// #5620: whether the user saved exactly this mailbox, which is evidence for the at-sign before
  /// every check but two: the host refusals, and the end of a longer mailbox ("john dash rose at").
  /// `saved` is lower-cased.
  func joinsSavedAddress(_ name: String, host: String, _ saved: Set<String>, _ m: Match) -> Bool {
    !saved.isEmpty && saved.contains((name + "@" + host).lowercased())
      && !refusesNeutralJoinedHost(host, m) && !Self.startsAfterSpokenDot(m)
      && !Self.startsAfterSpokenDash(m)
  }

  /// The host refusals of an address on this route: the English ones, and a slash or a further
  /// dot-word of any language after it.
  func refusesNeutralJoinedHost(_ host: String, _ m: Match) -> Bool {
    let end = m.result.range.location + m.result.range.length
    let rest = m.ns.substring(with: NSRange(location: end, length: min(60, m.ns.length - end)))
    let tail = String(String.UnicodeScalarView(rest.unicodeScalars.prefix(30)))
    return Self.refusesJoinedHost(host, tail: tail) || neutralEmailFollowedBySlash(m)
      || hasFurtherSpokenLabel(m)
  }

  /// `maría punto lópez arroba gmail punto com` → `maría.lópez@gmail.com`,
  /// `recepción arroba empresa.es` → `recepción@empresa.es` (#5620: `atWordsNeverNamingAWebsite`
  /// join unless the name is refused, so `Escribe arroba gmail.com` stays; the other at-words need
  /// a dotted name or an address word before a joined domain),
  /// `łukasz małpa przykład kropka pl` → `łukasz@przykład.pl`.
  ///
  /// The ASCII frame in `emails` stays the English route's; this one reads Unicode labels and a
  /// domain the recogniser already joined. Every spoken dot-word must belong to the at-word's
  /// language (`addressWordPairs`). The English at-word is not read here, except German `at`
  /// paired with `punkt` (German borrowed "at"). A joined domain needs a non-English at-word
  /// here; `at` before a joined domain is `joinedNeutralAddresses`' (#2770, #5620).
  /// `savedAddresses` are lower-cased.
  func neutralUnicodeEmails(_ t: String, savedAddresses: Set<String> = []) -> String {
    let dot = #"\s+"# + Self.neutralAddressDotAlt + #"\s+"#
    // A spoken hyphen joins labels too ("jean trait d'union dupont", "juan guion pérez";
    // local Codex class enumeration), written `-`.
    let dash = #"\s+(?:"# + Self.neutralDashWordAlt + #")\s+"#
    let sep = #"(?:\.|"# + dot + "|" + dash + #")"#
    let label = Self.uLabel
    let pat =
      #"(?<![\p{L}\p{M}\p{N}_.@-])(?<name>"# + label + #"(?:"# + sep + label + #"){0,5})\s+(?<atw>"#
      + Self.addressAtAlt + #")(?<comma>,)?\s+(?<dom>"# + label + #"(?:"# + sep + label
      + #"){0,5})"# + sep + #"(?<tld>"# + Self.neutralDottedTLDAlt
      + #")(?![\p{L}\p{M}\p{N}_-]|\.[\p{L}\p{N}])"#
    return reSub(pat, t) { m in
      let written: (String) -> String = { raw in
        // A separator said as a word has whitespace around it.
        guard raw.contains(where: \.isWhitespace) else { return raw }
        var out = raw.replacingOccurrences(
          of: dash, with: "-", options: [.regularExpression, .caseInsensitive])
        out = out.replacingOccurrences(
          of: dot, with: ".", options: [.regularExpression, .caseInsensitive])
        return out
      }
      let tld = m.g("tld") ?? ""
      let name = written(m.g("name") ?? "")
      let host = written(m.g("dom") ?? "") + "." + Self.writtenTLD(tld)
      if joinsSavedAddress(name, host: host, savedAddresses, m) { return name + "@" + host }
      // A name longer than the bounded chain began earlier, after a spoken dot or hyphen.
      guard !Self.startsAfterSpokenDot(m), !Self.startsAfterSpokenDash(m) else { return nil }
      let atw = (m.g("atw") ?? "").lowercased()
      let whole = " " + m.whole + " "
      let dots = allMatches(#"\s("# + Self.addressDotAlt + #")(?=\s)"#, whole).map {
        $0.lowercased()
      }
      guard dots.allSatisfy({ Self.isPairedAddressWording(atw, $0) }) else { return nil }
      // A spoken dot-word inside the domain half (not only in the name).
      let spokenDomainDot =
        firstMatch(dot, " " + (m.g("dom") ?? "") + " ") != nil
        || firstMatch(
          #"(?:"# + Self.addressDotAlt + #")\s+(?:"# + Self.neutralDottedTLDAlt + #")$"#,
          m.whole) != nil
      if atw == "at" {
        // German only: `at` with `punkt`, spoken IN THE DOMAIN. This pass does not read `at`
        // before an already-dotted domain ("john punkt smith at example.com"; local Codex diff
        // review): `joinedNeutralAddresses` does (#5620).
        guard !dots.isEmpty, dots.allSatisfy({ $0 == "punkt" }), spokenDomainDot else {
          return nil
        }
      }
      // The ASCII frame already converted every all-ASCII fully spoken address; what reaches
      // here needs a Unicode letter or a joined domain to be new (otherwise `emails` refused it
      // for a reason this frame must not override).
      // A spoken ending word (`ру`) counts as its ASCII ending here: `emails` read that address.
      let ascii = (m.whole.dropLast(tld.count) + Self.writtenTLD(tld)).unicodeScalars.allSatisfy {
        $0.isASCII
      }
      let spokenDash = firstMatch(dash, m.whole) != nil
      if ascii, spokenDomainDot, !spokenDash { return nil }
      // A domain the recogniser already joined says little on its own: the word before the
      // at-word may be any word ("El símbolo arroba gmail.com", "Escribe arroba gmail.com";
      // local Codex diff review r6). #5620: an at-word that never names a website converts, and
      // the refused names below keep those sentences. Any other converts only when the name is
      // itself a dotted or hyphenated mailbox ("maria.lopez") or an address word precedes it.
      // This also keeps Polish `małpa`, "monkey", as prose.
      let beforeTLD = m.ns.substring(
        with: NSRange(
          location: m.result.range.location,
          length: m.result.range(withName: "tld").location - m.result.range.location))
      let joinsUnlessRefused =
        !spokenDomainDot && beforeTLD.hasSuffix(".")
        && Self.atWordsNeverNamingAWebsite.contains(atw) && !refusesNeutralJoinedHost(host, m)
      // The wider endings are read only on that shape.
      guard joinsUnlessRefused || Self.neutralEmailTLDs.contains(tld.lowercased()) else {
        return nil
      }
      if !spokenDomainDot, !joinsUnlessRefused {
        // A written hyphen counts too ("juan-perez arroba gmail.com"; local Codex r11).
        let nameIsCompound = splitOnPattern(m.g("name") ?? "", sep + "|-").count > 1
        // #3233: the Italian, Portuguese and Russian address words license only their own
        // at-words, so the #3226 languages' admission is unchanged (local Codex r4).
        let newLanguageCue =
          Self.gluedCueAtWords.contains(atw) && hasGluedAtWordCue(m)
        guard nameIsCompound || hasAddressCue(m) || newLanguageCue else { return nil }
      }
      // A comma after the at-word: Polish `małpa` only, and only after an address cue
      // ("Teraz to Łukasz małpa, przykład.pl"; Codex plan r2 N2).
      if m.g("comma") != nil {
        guard atw == "małpa" || atw == "malpa", hasAddressCue(m) else { return nil }
      }
      // The address goes on past what reads ("… kropka pl kropka xyz").
      guard !hasFurtherSpokenLabel(m) else { return nil }
      guard !neutralEmailFollowedBySlash(m) else { return nil }
      let nameLabels = splitOnPattern(m.g("name") ?? "", sep)
      // One letter or a number alone is the end of a name ("juan 23 arroba gmail.com").
      if joinsUnlessRefused {
        let isTail =
          nameLabels.count == 1 && (name.unicodeScalars.count == 1 || Self.isAllDigits(name))
        guard !isTail, !Self.endsFullName(m, notAfter: Self.refusedNames(atWord: atw)) else {
          return nil
        }
      }
      guard !Self.isRefusedNeutralName(nameLabels),
        !Self.isRefusedLanguageName(nameLabels, atWord: atw, dots: dots)
      else { return nil }
      // A domain the recogniser dotted carries no `ponto`: a Portuguese address word marks the
      // address as Portuguese instead (second-pass review).
      if atw == "arroba", nameLabels.count == 1,
        Self.portugueseNameRefusedWords.contains(nameLabels[0].lowercased()),
        hasCue(Self.portugueseAddressCue, m)
      {
        return nil
      }
      guard Self.neutralTLDSeparatorAllowed(tld, before: beforeTLD),
        !Self.hasInnerSpokenTLDWord(splitOnPattern(m.g("dom") ?? "", sep))
      else { return nil }
      if nameLabels.count > 1, let last = nameLabels.last?.lowercased(),
        Self.dottedNameRefusedSuffixes.contains(last)
      {
        return nil
      }
      return name + "@" + host
    }
  }

  /// True when a dot-word (any language's) or a `.` stands right before the match: an address
  /// chain began earlier than the bounded pattern reads, and converting its tail would be a
  /// half-conversion.
  static func startsAfterSpokenDot(_ m: Match) -> Bool {
    let r = m.result.range
    let lead = min(r.location, 24)
    let before = m.ns.substring(with: NSRange(location: r.location - lead, length: lead))
    return firstMatch(#"(?:(?:^|\s)(?:"# + addressDotAlt + #")\s+|\.)$"#, before) != nil
  }

  /// True when a dash or underscore word stands right before the match (the name began earlier).
  static func startsAfterSpokenDash(_ m: Match) -> Bool {
    let r = m.result.range
    let lead = min(r.location, 24)
    let before = m.ns.substring(with: NSRange(location: r.location - lead, length: lead))
    return firstMatch(neutralJoinerBeforeNamePattern, before) != nil
  }

  private static let neutralJoinerBeforeNamePattern =
    #"(?:^|\s)(?:"# + neutralDashWordAlt + "|" + phraseAlt(neutralUnderscoreWords) + #")\s+$"#

  /// An address word shortly before the match, alone or inside a compound ("adres", "privéadres",
  /// "e-mail", "correo", "adresse").
  ///
  /// Known limit (local Codex r13, declined): the cue is read within 48 characters, not as the
  /// word that introduces the name, so "El correo dice Escribe arroba gmail.com" converts. The
  /// measured Polish take "Mój prywatny adres się zmienił. Teraz to Łukasz małpa, przykład.pl"
  /// has its cue even farther from the name and must convert; no distance separates the two.
  func hasAddressCue(_ m: Match) -> Bool {
    let r = m.result.range
    let lead = min(r.location, 48)
    let before = m.ns.substring(with: NSRange(location: r.location - lead, length: lead))
    return firstMatch(
      #"\p{L}*(?:mail|adres|correo)\p{L}*|(?:^|[^\p{L}])(?:napisz|wyślij|bericht)(?:[^\p{L}]|$)"#,
      before) != nil
  }

  /// Dutch `apenstaartje` glued into the name by the recogniser:
  /// `receptieapenstaartjebedrijf.nl` → `receptie@bedrijf.nl`,
  /// `jan.jansenapenstaartje gmail.com` → `jan.jansen@gmail.com`.
  /// Needs an address cue before it, and a glued domain may not start with `s` (the plural
  /// `apenstaartjes`; Codex plan r2 N1). Polish `małpa` is never split out of a word: it is also
  /// "monkey" and sits inside inflected forms.
  /// #3233: the name is bounded to 64 characters (a mailbox name's limit); unbounded,
  /// `apenstaartje` x 1700 took 0.77 s of a 1.01 s deadline on main 825c4fc8.
  private func neutralGluedDutchEmails(_ t: String) -> String {
    let label = Self.uLabel
    let pat =
      #"(?<![\p{L}\p{M}\p{N}_.@-])(?<name>[\p{L}\p{N}][\p{L}\p{M}\p{N}_.-]{0,63}?)(?<atw>apenstaartje|apestaartje)(?<gap>\s?)(?<dom>"#
      + label + #"(?:\."# + label + #")*)\.(?<tld>"# + Self.emailTLDAlt
      + #")(?![\p{L}\p{M}\p{N}_-]|\.[\p{L}\p{N}])"#
    return reSub(pat, t) { m in
      let name = m.g("name") ?? ""
      let dom = m.g("dom") ?? ""
      guard !name.isEmpty, !name.hasSuffix("."), !name.hasSuffix("-"),
        !Self.isRefusedNeutralName([name])
      else { return nil }
      if (m.g("gap") ?? "").isEmpty, dom.lowercased().hasPrefix("s") { return nil }
      // A spoken dot or dash before the glued name: it began earlier ("jan punt
      // jansenapenstaartje…"; local Codex diff review r3); leave it whole.
      guard hasAddressCue(m), !neutralEmailFollowedBySlash(m), !Self.startsAfterSpokenDot(m),
        !Self.startsAfterSpokenDash(m)
      else { return nil }
      return name + "@" + dom + "." + (m.g("tld") ?? "")
    }
  }

  /// #3233: the glued at-word pass. Dutch keeps its exact #3226 shape (above, unchanged); Italian,
  /// Portuguese and Russian read the shapes WhisperKit writes with the language set (#3233 baseline
  /// v1): `infochiocciolaazienda.it` → `info@azienda.it`, `marco.rossichiocciolagmail.com` →
  /// `marco.rossi@gmail.com`, `contato arrobaempresa.com.br` → `contato@empresa.com.br`,
  /// `info.собака.yandex.ru` → `info@yandex.ru`. Polish `małpa` and Latin `sobaka` are split out of
  /// a token only after a DOTTED name (`jan.kowalski23małpa.wp.pl`, `иван.петров23sobaka.mail.ru`,
  /// #1677 measured engine shapes), never out of a single word (`małpami`). #5620: `chiocciola`
  /// glued on ONE side ("info chiocciolaverbena.it", "marcochiocciola gmail.com") needs no address
  /// word; glued on both sides it still does.
  func neutralGluedAtWordEmails(_ t: String, savedAddresses: Set<String> = []) -> String {
    let label = Self.uLabel
    let end =
      #"\.(?<tld>"# + Self.neutralEmailTLDAlt + #")(?![\p{L}\p{M}\p{N}_-]|\.[\p{L}\p{N}])"#
    let dom = #"(?<dom>"# + label + #"(?:\."# + label + #"){0,5})"#
    let start = #"(?<![\p{L}\p{M}\p{N}_.@-])"#
    let dotted = label + #"(?:\."# + label + #"){0,5}"#
    var out = neutralGluedDutchEmails(t)
    // Italian: `chiocciola` inside the token; the name and the host each whole. A `c` right before
    // it makes the split a guess (`niccolocchiocciolaesempio.it`, #3233 baseline v1, is `niccolò`
    // plus a doubled `c`): an address with a wrong name looks finished, so that shape stays.
    // The name is at most 64 characters (a mailbox name's limit), so a long run of the word stays
    // linear: unbounded, `chiocciola` x 2000 took 0.87 s of a 1.00 s deadline.
    out = gluedAtWord(
      out,
      // #1677: Parakeet may also leave a space before the glued word (`marco.rossi23
      // chiocciolalibero.it`).
      // #5620: the word names no website, so with ONE side glued no address word is needed;
      // the refused names keep "Digita chiocciolaverbena.it". The `c` rule is for a glued name.
      start + #"(?<name>[\p{L}\p{N}][\p{L}\p{M}\p{N}_.-]{0,63}?)(?<before>[ \t]|(?<![cC]))"#
        + #"(?<atw>chiocciola)(?<after>\s?)"# + dom + end,
      refused: Self.talkWords["chiocciola"] ?? [], savedAddresses: savedAddresses)
    // #5620: Czech `zavináč`, glued on one side or both ("janzavináčseznam.cz",
    // "Jan zavináčseznam.cz"); the separate form is `neutralUnicodeEmails`'. The word names no
    // website, so no address word is needed.
    out = gluedAtWord(
      out,
      start + #"(?<name>[\p{L}\p{N}][\p{L}\p{M}\p{N}_.-]{1,63}?)(?:(?<atw>zavináč)[ \t]?|"#
        + #"[ \t](?<atw2>zavináč))"# + dom + #"\.(?<tld>"# + Self.neutralDottedTLDAlt
        + #")(?![\p{L}\p{M}\p{N}_-]|\.[\p{L}\p{N}])"#,
      refused: Self.talkWords["zavináč"] ?? [], needsCue: false,
      savedAddresses: savedAddresses)
    // Portuguese (and Spanish): a separate name, `arroba` glued to the host. `arrobas` (the old
    // weight unit, plural) is prose.
    out = gluedAtWord(
      out, start + #"(?<name>"# + dotted + #")\s+(?<atw>arroba)"# + dom + end,
      refused: Self.portugueseNameRefusedWords, pluralS: true,
      // `arroba` is Spanish too: the Portuguese words refuse only a Portuguese address
      // (local Codex r4).
      refusedOnlyAfter: Self.portugueseAddressCue, savedAddresses: savedAddresses)
    // Russian: `собака` as a dotted label between the name and the host.
    out = gluedAtWord(
      out, start + #"(?<name>"# + dotted + #")\.(?<atw>собака)\."# + dom + end,
      refused: Self.russianNameRefusedWords, savedAddresses: savedAddresses)
    // #1677: Polish `małpa` and Latin-spelled Russian `sobaka` glued to the end of a dotted name,
    // then a dot or a space before the host (the engines' shapes).
    for row in Self.additionalGluedEmailWords {
      out = gluedAtWord(
        out,
        start + #"(?<name>[\p{L}\p{N}][\p{L}\p{M}\p{N}_.-]{0,63}?)(?<atw>"#
          + Self.phraseAlt(row.words) + #")(?:\.|[ \t]+)"# + dom + end,
        refused: row.refused, requireCompoundName: true, savedAddresses: savedAddresses)
    }
    return out
  }

  /// The at-words read only when glued to a dotted name (#1677), with their language's refused
  /// name words.
  static let additionalGluedEmailWords: [(words: [String], refused: Set<String>)] = [
    (["małpa", "malpa"], []),
    (["sobaka"], russianNameRefusedWords),
  ]

  /// One glued at-word shape; converts the whole address or nothing.
  private func gluedAtWord(
    _ t: String, _ pat: String, refused: Set<String>, pluralS: Bool = false,
    refusedOnlyAfter cue: String? = nil, requireCompoundName: Bool = false, needsCue: Bool = true,
    savedAddresses: Set<String>
  ) -> String {
    reSub(pat, t) { m in
      let name = m.g("name") ?? ""
      let dom = m.g("dom") ?? ""
      let tld = m.g("tld") ?? ""
      let host = dom + "." + Self.writtenTLD(tld)
      if joinsSavedAddress(name, host: host, savedAddresses, m) { return name + "@" + host }
      // `before` and `after` are captured for `chiocciola` only: one of them empty, not both.
      let oneSideGlued =
        m.g("before").flatMap { before in m.g("after").map { before.isEmpty != $0.isEmpty } }
        ?? false
      let needsCue = needsCue && !oneSideGlued
      // With no cue to license it, the host and the name get the checks of a dotted shape.
      if !needsCue {
        guard !refusesNeutralJoinedHost(host, m) else { return nil }
        let labels = name.components(separatedBy: ".")
        if labels.count > 1, let last = labels.last?.lowercased(),
          Self.dottedNameRefusedSuffixes.contains(last)
        {
          return nil
        }
      }
      if requireCompoundName {
        // A dotted name (`jan.kowalski23`), never one word, and not a file name (`raport.pdf`).
        let compound = #"^"# + Self.uLabel + #"(?:\."# + Self.uLabel + #"){1,5}$"#
        guard firstMatch(compound, name) != nil,
          let last = name.components(separatedBy: ".").last,
          !Self.dottedNameRefusedSuffixes.contains(last.lowercased())
        else { return nil }
      }
      guard !name.isEmpty, !name.hasSuffix("."), !name.hasSuffix("-"),
        !Self.isRefusedNeutralName([name]),
        !Self.endsFullName(
          m, notAfter: Self.refusedNames(atWord: (m.g("atw") ?? m.g("atw2") ?? "").lowercased()))
      else { return nil }
      // `refused` belongs to one language; with `cue`, only when that language's cue precedes.
      if refused.contains(name.lowercased()), cue.map({ hasCue($0, m) }) ?? true { return nil }
      if pluralS, dom.lowercased().hasPrefix("s") { return nil }
      // A spoken ending word only after its dot word, as in every other pass (local Codex r1).
      guard Self.neutralTLDSeparatorAllowed(tld, before: "."),
        !Self.hasInnerSpokenTLDWord(dom.components(separatedBy: "."))
      else { return nil }
      guard !needsCue || hasAddressCue(m) || hasGluedAtWordCue(m), !neutralEmailFollowedBySlash(m),
        !Self.startsAfterSpokenDot(m), !Self.startsAfterSpokenDash(m), !hasFurtherSpokenLabel(m)
      else { return nil }
      return name + "@" + host
    }
  }

  /// Portuguese address words: with `arroba`, which Spanish shares, they mark the address as
  /// Portuguese for the Portuguese missing-name refusals.
  static let portugueseAddressCue = #"\p{L}*(?:endereço|mensagem)\p{L}*"#

  /// The at-words whose address the Italian, Portuguese and Russian address words may license.
  static let gluedCueAtWords: Set<String> = ["chiocciola", "arroba", "собака", "sobaka"]

  /// Address words for Italian, Portuguese and Russian addresses only (Codex plan r2): kept out of
  /// `hasAddressCue`, which licenses the #3226 passes.
  func hasGluedAtWordCue(_ m: Match) -> Bool {
    hasCue(
      #"\p{L}*(?:indirizzo|endereço|mensagem|адрес|письм|почт)\p{L}*|(?:^|[^\p{L}])(?:"#
        + Self.phraseAlt(Self.italianGluedEmailCueWords) + #")(?:[^\p{L}]|$)"#,
      m)
  }

  /// Italian verbs that introduce an address ("scrivimi a …", #1677 measured).
  static let italianGluedEmailCueWords = ["scrivi", "scrivimi", "manda"]

  /// `pattern` within 48 characters before the match.
  func hasCue(_ pattern: String, _ m: Match) -> Bool {
    let r = m.result.range
    let lead = min(r.location, 48)
    let before = m.ns.substring(with: NSRange(location: r.location - lead, length: lead))
    return firstMatch(pattern, before) != nil
  }

  // MARK: - Links: protocol, path, www, localhost

  /// Spoken `www`: the word, or the letters as each language says them.
  static let neutralWWWAlias =
    #"(?:www|w\s+w\s+w|wu\s+wu\s+wu|uve\s+doble\s+uve\s+doble\s+uve\s+doble|triple\s+w"#
    // #3233: German, Russian, Portuguese and Italian letter names.
    + #"|we\s+we\s+we|вэ\s+вэ\s+вэ|dáblio\s+dáblio\s+dáblio|vu\s+vu\s+vu)"#

  /// A host: an optional spoken `www`, labels joined by `.` or this language's dot word, ending
  /// in an allowed TLD.
  static func neutralHostPat(_ w: SpokenURLWords) -> String {
    let sep = #"(?:\.|\s+"# + neutralDotAlt(w.dot) + #"\s+)"#
    return #"(?:"# + neutralWWWAlias + sep + #")?"# + uLabel + #"(?:"# + sep + uLabel
      + #"){0,5}"# + sep + #"(?:"# + neutralTLDAlt + #")"#
  }

  /// A host, or `localhost` with this language's colon word and a port (a path or a protocol
  /// around it reads as one link).
  static func neutralHostOrLocalPat(_ w: SpokenURLWords, portRequired: Bool) -> String {
    let port = #"\s+(?:"# + phraseAlt(w.colon) + #")\s+\d{1,5}"#
    // An IPv4 host, digits joined by `.` or the dot word ("192 punto 168 punto 1 punto 1").
    let ip = #"\d{1,3}(?:(?:\.|\s+(?:"# + phraseAlt(w.dot) + #")\s+)\d{1,3}){3}"#
    return #"(?:"# + neutralHostPat(w) + "|" + ip + #"|localhost(?:"# + port
      + (portRequired ? ")" : ")?") + #")"#
  }

  static func neutralHostLabels(_ host: String, _ w: SpokenURLWords) -> [String] {
    splitOnPattern(host, #"\.|\s+(?:"# + phraseAlt(w.dot) + #")\s+"#)
  }

  /// The written form of a matched host: a spoken `www` becomes `www`, labels join with `.`,
  /// `localhost <colon> 3000` becomes `localhost:3000`. Nil for a port outside 1...65535.
  static func neutralCanonicalHost(_ raw: String, _ w: SpokenURLWords) -> String? {
    // Standalone `localhost`, with an optional port: `localhost punto com` is a domain whose
    // first label happens to be the word (local Codex diff review r4).
    if firstMatch(#"^localhost(?:\s+(?:"# + phraseAlt(w.colon) + #")\s+\d{1,5})?$"#, raw) != nil {
      let word = (raw as NSString).substring(to: 9)
      guard let digits = firstMatch(#"\d+$"#, raw) else { return word }
      guard let port = Int(digits), (1...65535).contains(port) else { return nil }
      return "\(word):\(digits)"
    }
    var host = raw
    if let alias = firstMatch(#"^"# + neutralWWWAlias, host), alias.lowercased() != "www" {
      host = "www" + (host as NSString).substring(from: (alias as NSString).length)
    }
    // Only the spoken separators change; every word keeps the case the recogniser wrote, as the
    // English email pass does (cloud review, PR #3232, and its local class enumeration).
    var labels = neutralHostLabels(host, w)
    // #3233: `it` never after the English `dot`, `ру` only after `точка`, written as `ru`.
    guard !hasInnerSpokenTLDWord(Array(labels.dropLast())) else { return nil }
    if let tld = labels.last {
      guard neutralTLDSeparatorAllowed(tld, before: String(host.dropLast(tld.count))) else {
        return nil
      }
      labels[labels.count - 1] = writtenTLD(tld)
    }
    return labels.joined(separator: ".")
  }

  /// This row's slash phrases, never as the first words of a LONGER slash phrase of any row:
  /// Spanish `barra` does not read the `barra` of Italian `barra obliqua` and leave `obliqua` as a
  /// path segment (Codex plan r4).
  static func neutralSlashAlt(_ w: SpokenURLWords) -> String {
    let all = spokenURLWords.flatMap { $0.slash }
    // Each phrase of this row carries its own guard: only a phrase that begins a longer one is
    // refused before that longer phrase's rest, so `barra obliqua obliqua` still reads the full
    // phrase and the segment `obliqua` (local Codex r3).
    return #"(?:"# + w.slash.sorted { $0.count > $1.count }.map { p -> String in
      let tails = all.filter { $0.lowercased().hasPrefix(p.lowercased() + " ") }
        .map { String($0.dropFirst(p.count + 1)) }
      let one = phraseAlt([p])
      guard !tails.isEmpty else { return one }
      return one + #"(?!\s+(?:"# + phraseAlt(tails) + #")(?![\p{L}\p{M}\p{N}]))"#
    }.joined(separator: "|") + #")"#
  }


  /// Path segments after a host: each language's slash phrase, then one segment; Dutch may
  /// glue `streep` to the segment (`schuine streephelp`).
  static func neutralPathPat(_ w: SpokenURLWords) -> (pattern: String, split: String) {
    let slash = neutralSlashAlt(w)
    let gap = w.glueSlash ? #"\s*"# : #"\s+"#
    return (#"(?:\s+"# + slash + gap + uLabel + #")"#, #"\s+"# + slash + gap)
  }

  /// Dutch glues `streep` to the next word, but `streepje`, `streepjes` and `strepen` are
  /// ordinary words ("schuine streepjes"; local Codex r11): a glued segment that is only a Dutch
  /// word ending is not a path.
  static func neutralGluedSlashIsWord(_ raw: String, _ w: SpokenURLWords) -> Bool {
    // Only text glued to the slash phrase itself ("schuine streepjes"), not a separate segment
    // that happens to be the word ("schuine streep streepje"; local Codex r12).
    w.glueSlash
      && firstMatch(#"schuine\s+streep(?:je|jes|en|e|s)(?![\p{L}\p{M}\p{N}])"#, raw) != nil
  }

  static func neutralPathSegments(_ raw: String, _ w: SpokenURLWords) -> [String] {
    splitOnPattern(raw, neutralPathPat(w).split)
      .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// Spoken URL syntax or an at-word just BEFORE a host (`https dos puntos barra barra …`, a
  /// slash word, `arroba`) means a longer link or address an earlier pass refused; converting
  /// its tail would half-convert it.
  func neutralLinkStartsEarlier(_ m: Match, _ words: [SpokenURLWords]) -> Bool {
    let r = m.result.range
    let lead = min(r.location, 48)
    let before = m.ns.substring(with: NSRange(location: r.location - lead, length: lead))
    let syntax = Self.phraseAlt(words.flatMap { $0.dot + $0.slash + $0.colon })
    // An at-word before the host: an address the email passes refused is not a link either.
    return firstMatch(
      #"(?:^|[^\p{L}])(?:https?|"# + syntax + "|" + Self.addressAtAlt + #"),?\s+$"#, before) != nil
      || firstMatch(#"/\s*$"#, before) != nil
  }

  /// A spoken host with no `www` or protocol takes the lower-risk endings only: `ai`, `app` and
  /// `xyz` are ordinary words, and a path after them still reads as notation (the English URL
  /// pass keeps the same split, `lowerRiskURLTLDAlt`). A host the recogniser joined may use any.
  func neutralSpokenHostEndingAllowed(_ host: String, _ w: SpokenURLWords) -> Bool {
    let spoken = firstMatch(#"\s+(?:"# + Self.phraseAlt(w.dot) + #")\s+"#, host) != nil
    guard spoken, firstMatch(#"^"# + Self.neutralWWWAlias, host) == nil,
      firstMatch(#"^localhost(?:\s+(?:"# + Self.phraseAlt(w.colon) + #")\s+\d{1,5})?$"#, host)
        == nil,
      let last = Self.neutralHostLabels(host, w).last?.lowercased()
    else { return true }
    return !["ai", "app", "xyz"].contains(last)
  }

  /// Each language's spoken question mark, the start of a query no pass here reads.
  static let spokenQueryWords = [
    "point d'interrogation", "signo de interrogación", "signo de interrogacion", "znak zapytania",
    "vraagteken", "question mark",
  ]

  /// Spoken URL syntax right after a converted link means the link goes on past what reads.
  func neutralLinkContinues(
    _ rest: String, _ words: [SpokenURLWords]
  ) -> Bool {
    // A dash word or a written `/` after the link also means it goes on ("… barra api guion v2",
    // "… punto es / ayuda"; local Codex class enumeration).
    // A spoken query mark too ("… barra ayuda signo de interrogación q"; local Codex r13).
    let syntax = Self.phraseAlt(
      // Every language's question mark: a `www` alias or a written host does not say which row
      // read the link (cloud review, PR #3235).
      words.flatMap { $0.dot + $0.slash + $0.colon } + Self.allQueryWords)
    // So does a written `.label` or `:port` the pass did not read ("… punto es.foo", "…:8080").
    return firstMatch(#"^\s+(?:"# + syntax + "|" + Self.neutralDashWordAlt + #")(?:\s+|$)"#, rest)
      != nil
      || firstMatch(#"^\s*/"#, rest) != nil
      || firstMatch(#"^[.:][\p{L}\p{N}]"#, rest) != nil
      || firstMatch(#"^[\p{L}\p{M}\p{N}_@-]"#, rest) != nil
  }

  /// Built once: it is asked about every address candidate.
  private static let spokenSlashAfterAddressPattern =
    #"^\s+(?:"# + phraseAlt(spokenURLWords.flatMap { $0.slash }) + #")\s*[\p{L}\p{N}]"#

  /// A converted email followed by a slash phrase and a segment: an address with a path is not
  /// a mailbox, and converting the email alone would half-convert what was said.
  func neutralEmailFollowedBySlash(_ m: Match) -> Bool {
    let end = m.result.range.location + m.result.range.length
    let rest = m.ns.substring(
      with: NSRange(location: end, length: min(m.ns.length - end, 40)))
    return firstMatch(Self.spokenSlashAfterAddressPattern, rest) != nil
      || firstMatch(#"^\s*/\s*[\p{L}\p{N}]"#, rest) != nil
  }

  /// `https deux points barre oblique barre oblique exemple point fr` → `https://exemple.fr`,
  /// with a spoken `www`, a path, or `localhost` and its port.
  func neutralURLSchemes(_ t: String) -> String {
    var t = t
    for w in Self.spokenURLWords {
      let slash = Self.neutralSlashAlt(w)
      let path = Self.neutralPathPat(w).pattern
      let pat =
        // The scheme spoken, or already written by the recogniser ("https://ejemplo punto es
        // barra ayuda"; local Codex r12).
        #"(?<![\p{L}\p{N}])(?<p>https?)(?:\s+(?:"# + Self.phraseAlt(w.colon) + #")\s+"# + slash
        + #"\s+"# + slash + #"\s+|://\s*)(?<host>"#
        + Self.neutralHostOrLocalPat(w, portRequired: false)
        + #")(?<path>"# + path + #"*)(?![\p{L}\p{M}\p{N}_@-])"#
      t = reSub(pat, t) { m in
        let end = m.result.range.location + m.result.range.length
        guard !neutralLinkContinues(m.ns.substring(from: end), Self.spokenURLWords),
          let host = Self.neutralCanonicalHost(m.g("host") ?? "", w)
        else { return nil }
        guard !Self.neutralGluedSlashIsWord(m.g("path") ?? "", w) else { return nil }
        // A written scheme converts only with something spoken after it: a fully written link
        // is the user's own text and stays byte-identical.
        let spokenScheme = firstMatch(#"^https?\s"#, m.whole) != nil
        let spokenRest =
          firstMatch(#"\s+(?:"# + Self.phraseAlt(w.dot + w.colon) + #")\s+"#, m.g("host") ?? "")
          != nil || !(m.g("path") ?? "").isEmpty
          || firstMatch(#"^"# + Self.neutralWWWAlias + #"\s"#, m.g("host") ?? "") != nil
        guard spokenScheme || spokenRest else { return nil }
        let segs = Self.neutralPathSegments(m.g("path") ?? "", w)
        return (m.g("p") ?? "https") + "://" + host + segs.map { "/" + $0 }.joined()
      }
    }
    return t
  }

  /// `ejemplo punto es barra ayuda` / `ejemplo.es barra ayuda` → `ejemplo.es/ayuda`. The host
  /// must end in an allowed TLD (or be `localhost` with a port) and a slash phrase must follow
  /// it, so `la barra del bar` has no host to attach to. Path case is kept as written
  /// (`przykład.pl/Pomoc`).
  func neutralURLPaths(_ t: String) -> String {
    var t = t
    for w in Self.spokenURLWords {
      let pat =
        #"(?<![\p{L}\p{M}\p{N}_.@/:-])(?<host>"# + Self.neutralHostOrLocalPat(w, portRequired: true)
        + #")(?<path>"# + Self.neutralPathPat(w).pattern + #"+)(?![\p{L}\p{M}\p{N}_@-])"#
      t = reSub(pat, t) { m in
        let end = m.result.range.location + m.result.range.length
        guard !neutralLinkContinues(m.ns.substring(from: end), Self.spokenURLWords),
          !neutralLinkStartsEarlier(m, Self.spokenURLWords),
          neutralSpokenHostEndingAllowed(m.g("host") ?? "", w),
          let host = Self.neutralCanonicalHost(m.g("host") ?? "", w)
        else { return nil }
        guard !Self.neutralGluedSlashIsWord(m.g("path") ?? "", w) else { return nil }
        let segs = Self.neutralPathSegments(m.g("path") ?? "", w)
        guard !segs.isEmpty else { return nil }
        return host + segs.map { "/" + $0 }.joined()
      }
    }
    return t
  }

  /// `www punto ejemplo punto es` → `www.ejemplo.es`. A spoken host with no `www`, protocol or
  /// path is left alone: prose about a website reads the same way.
  func neutralWWWHosts(_ t: String) -> String {
    var t = t
    for w in Self.spokenURLWords {
      let dot = #"\s+"# + Self.neutralDotAlt(w.dot) + #"\s+"#
      let pat =
        #"(?<![\p{L}\p{M}\p{N}_.@/-])(?<host>"# + Self.neutralWWWAlias + #"(?:\.|"# + dot + #")"#
        + Self.uLabel
        + #"(?:(?:\.|"# + dot + #")"# + Self.uLabel + #"){0,5}(?:\.|"# + dot + #")(?:"#
        + Self.neutralTLDAlt + #"))"#
      t = reSub(pat, t) { m in
        let end = m.result.range.location + m.result.range.length
        // Only a host with something SPOKEN in it: a fully written `WWW.Example.COM` is the
        // user's own text and is left byte-identical (cloud review, PR #3232).
        guard
          firstMatch(dot, m.g("host") ?? "") != nil
            || firstMatch(#"^(?!www)"# + Self.neutralWWWAlias, m.g("host") ?? "") != nil,
          !neutralLinkContinues(m.ns.substring(from: end), Self.spokenURLWords),
          !neutralLinkStartsEarlier(m, Self.spokenURLWords)
        else { return nil }
        return Self.neutralCanonicalHost(m.g("host") ?? "", w)
      }
    }
    return t
  }

  /// `localhost dos puntos 3000` → `localhost:3000`. Digits only; a colon word is read only
  /// right after `localhost`, so `Ganamos dos puntos` stays. A path or protocol around it was
  /// read by the passes above; one they refused is left whole here.
  func neutralLocalhostPorts(_ t: String) -> String {
    let colon = Self.phraseAlt(Self.spokenURLWords.flatMap { $0.colon })
    let pat =
      #"(?<![\p{L}\p{N}])(?<h>localhost)\s+(?:"# + colon
      + #")\s+(?<p>\d+)(?![\p{L}\p{N}.,]\d|[\p{L}\p{N}])"#
    return reSub(pat, t) { m in
      let end = m.result.range.location + m.result.range.length
      guard !neutralLinkContinues(m.ns.substring(from: end), Self.spokenURLWords),
        !neutralLinkStartsEarlier(m, Self.spokenURLWords),
        let port = Int(m.g("p") ?? ""), (1...65535).contains(port)
      else { return nil }
      return "\(m.g("h") ?? "localhost"):\(m.g("p") ?? "")"
    }
  }
}
