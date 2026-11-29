import Foundation

/// #2450: the spoken-punctuation command grammar for the languages that need a start word (#2450:
/// German, French, Spanish, Italian; #1677: Polish, Russian, Portuguese).
///
/// **Lives in Core, not beside the matcher.** The settings store (`EnviousWisprServices`) has to validate
/// a persisted start word against these forms when it loads, and it sits below PostProcessing in the
/// target graph, so the tables are shared data in the lowest module every consumer can see, the same
/// reason `LanguageNormalizer` is here. Matching and transformation stay in PostProcessing
/// (`applyStartWordPunctuation`). Moved from PostProcessing in the same change that introduced it
/// (founder-approved placement correction, 2026-10-04).
///
/// **Sole owner of "which spoken phrase becomes which mark" for each `supportedLanguages` code, and of each
/// language's default start word.** English keeps its bare-word table, `InverseTextNormalizer.punct`,
/// byte for byte, as its DEFAULT (no start word). Since the founder's 2026-10-05 request English can
/// also be given a start word; the `english` table below exists ONLY for that option and is guarded
/// against drifting from `punct` by a parity test (`MultilingualSpokenPunctuationTests`).
///
/// ## Why a start word
///
/// "Punkt" is an ordinary German noun; "Diktiere Punkt" is a command. Behind a start word an ordinary use of
/// a command word cannot become a mark, which is the failure a bare-word table has (#1367 measured 43.9%
/// corruption on real text for bare words). The start word is a user setting (`SpokenPunctuationSettings`)
/// with the defaults below; this file supplies only the DEFAULT and the forms.
///
/// ## Provenance of the rows
///
/// Ported from the parked branch `feat/2450-multilingual-spoken-punctuation` (`6478236f`), whose rows
/// were read off Apple's own dictation behaviour on synthesised clips (83 clips, two rounds, 2026-08-26;
/// recorded on #2450). They have NOT been re-measured for this change. Rows that were authored rather
/// than measured are marked at the row. Only the tables are ported: the branch's English half, matcher
/// and ownership claims are not. The #1677 tables (Polish, Russian, Portuguese) carry their own
/// provenance at the table.
package enum SpokenPunctuationCommand: String, Sendable, CaseIterable {
  case period, comma, questionMark, exclamationMark
  case colon, semicolon, lineBreak, paragraphBreak
  // #3738: symbols. Their spoken forms come from Apple's dictation table minus ordinary words and
  // regional forms (`docs/feature-requests/issue-3738-2026-10-14-spoken-symbols.md` D1).
  case openParenthesis, closeParenthesis, openSquareBracket, closeSquareBracket
  case openBrace, closeBrace, openAngleBracket, closeAngleBracket
  case openQuote, closeQuote, openSingleQuote, closeSingleQuote
  case hyphen, underscore, apostrophe, emDash, enDash, ellipsis
  case ampersand, plusSign, equalsSign, verticalBar, asterisk, hashSign, tilde

  /// #3738: what kind of command this is. The ONLY owner of that question: the recogniser-mark
  /// reconciliation, repeated-command merging, trailing-mark absorption, preceding-mark removal and the
  /// start-word collision check act on `.mark` and `.lineBreak` only, so a new symbol can never absorb
  /// or drop a sentence end next to it.
  package var role: SpokenPunctuationRole {
    switch self {
    case .period, .comma, .questionMark, .exclamationMark, .colon, .semicolon: return .mark
    case .lineBreak, .paragraphBreak: return .lineBreak
    case .openParenthesis, .closeParenthesis, .openSquareBracket, .closeSquareBracket,
      .openBrace, .closeBrace, .openAngleBracket, .closeAngleBracket, .openQuote, .closeQuote,
      .openSingleQuote, .closeSingleQuote, .hyphen, .underscore, .apostrophe, .emDash, .enDash,
      .ellipsis, .ampersand, .plusSign, .equalsSign, .verticalBar, .asterisk, .hashSign, .tilde:
      return .symbol
    }
  }

  /// #3738: how a symbol sits against its neighbours; nil for the legacy marks and breaks, whose
  /// spacing stays in their matchers. One renderer applies it on both routes
  /// (`InverseTextNormalizer.renderSymbol`).
  package var spacing: SpokenSymbolSpacing? {
    switch self {
    case .period, .comma, .questionMark, .exclamationMark, .colon, .semicolon, .lineBreak,
      .paragraphBreak:
      return nil
    case .openParenthesis, .openSquareBracket, .openBrace, .openAngleBracket, .openQuote,
      .openSingleQuote, .hashSign, .tilde:
      return .opens
    case .closeParenthesis, .closeSquareBracket, .closeBrace, .closeAngleBracket, .closeQuote,
      .closeSingleQuote, .ellipsis, .asterisk:
      return .closes
    case .hyphen, .underscore, .apostrophe, .emDash:
      return .joins
    case .enDash, .ampersand, .plusSign, .equalsSign, .verticalBar:
      return .spaced
    }
  }
}

/// #3738: the three kinds of spoken command. See `SpokenPunctuationCommand.role`.
package enum SpokenPunctuationRole: Sendable, Equatable {
  /// A sentence mark that attaches to the previous word: `.`, `,`, `?`, `!`, `:`, `;`.
  case mark
  /// A line or paragraph break.
  case lineBreak
  /// A symbol (#3738): brackets, quotes, dashes and the rest.
  case symbol
}

/// #3738: how a spoken symbol sits against the words around it.
package enum SpokenSymbolSpacing: Sendable, Equatable {
  /// Keeps the space before it and joins the next word: `(`, `"` (opening), `#`.
  case opens
  /// Joins the previous word and keeps the space after it: `)`, `"` (closing), `…`.
  case closes
  /// Joins both sides: `-`, `_`, `'`, `—`.
  case joins
  /// One space on each side: `&`, `+`, `=`, `|`, `–`.
  case spaced
}

/// One command and its spoken forms in one language.
package struct SpokenPunctuationRule: Sendable, Equatable {
  package let command: SpokenPunctuationCommand
  /// Display order. Matching is longest-first and does not depend on this order.
  package let spokenForms: [String]
  /// What the command inserts. A line break is `"\n"` and a paragraph break `"\n\n"`.
  package let replacement: String

  package init(command: SpokenPunctuationCommand, spokenForms: [String], replacement: String) {
    self.command = command
    self.spokenForms = spokenForms
    self.replacement = replacement
  }
}

package enum SpokenPunctuationRules {

  /// Languages that have a table, in help-article order.
  package static let supportedLanguages = ["de", "fr", "es", "it", "pl", "ru", "pt"]

  /// The languages the Start word row offers, in picker order: English first (its default is NO start
  /// word, today's bare words), then the languages that need one.
  package static let startWordLanguages = ["en"] + supportedLanguages

  /// The rules a start word gates: the language tables, and for English the `english` table. `nil` for
  /// any other language. `rules(for:)` stays `nil` for English on purpose (it is the table of the
  /// languages that REQUIRE a start word); this is the lookup of the Start word feature.
  package static func startWordRules(for language: String) -> [SpokenPunctuationRule]? {
    baseCode(language) == "en" ? english : rules(for: language)
  }

  /// #4216: the ACTIVE English vocabulary, the single owner every English matcher reads (bare-row
  /// eligibility, recognizer-mark reconciliation, the start-word pass and its routing probe, the
  /// final-full-stop report and symbol spacing). With `periodWord` false the form "period" is removed
  /// and the `.period` rule keeps "full stop"; every other row is unchanged. Start-word VALIDATION
  /// deliberately keeps the complete list (`startWordForms`), so a stored start word can never start
  /// colliding when the user turns the switch back on.
  package static func englishRules(periodWord: Bool) -> [SpokenPunctuationRule] {
    guard !periodWord else { return english }
    return english.map { rule in
      guard rule.command == .period else { return rule }
      return SpokenPunctuationRule(
        command: rule.command, spokenForms: rule.spokenForms.filter { $0 != "period" },
        replacement: rule.replacement)
    }
  }

  /// `startWordRules(for:)` with the English switch applied: the language's matching rules for a take.
  package static func activeStartWordRules(for language: String, englishPeriodWord: Bool)
    -> [SpokenPunctuationRule]?
  {
    baseCode(language) == "en" ? englishRules(periodWord: englishPeriodWord) : rules(for: language)
  }

  /// Every spoken form of the LEGACY commands (`.mark` and `.lineBreak`) `startWordRules(for:)` knows,
  /// for start-word collision checks. #3738: symbol forms are left out on purpose, so a start word that
  /// was valid before the symbols existed ("open", "left", "close") can never be newly refused, which
  /// would silently put English back into bare-word mode. Matching still uses every rule.
  package static func startWordForms(for language: String) -> [String]? {
    startWordRules(for: language)?.filter { $0.command.role != .symbol }.flatMap(\.spokenForms)
  }

  /// The default start word of a Start word language: the shipped word, or `""` for English, whose
  /// default is no start word. `nil` for a language the row does not offer.
  package static func startWordDefault(for language: String) -> String? {
    baseCode(language) == "en" ? "" : defaultStartWord(for: language)
  }

  /// The rules for a language, or `nil` when there is no table for it.
  ///
  /// **`nil`, never an empty array, and never English.** A caller must be able to tell "unsupported
  /// language" from "supported and nothing matched"; collapsing the two is how a positively identified
  /// Dutch take would silently receive another language's table. Accepts `de`, `de-DE`, `de_DE`, any case.
  package static func rules(for language: String) -> [SpokenPunctuationRule]? {
    switch baseCode(language) {
    case "de": return german
    case "fr": return french
    case "es": return spanish
    case "it": return italian
    case "pl": return polish
    case "ru": return russian
    case "pt": return portuguese
    default: return nil
    }
  }

  /// The default start word, or `nil` for a language with no table (English included).
  ///
  /// Defaults are a public contract: once shipped they are never silently changed, because a user who
  /// never customised would find their command vocabulary different after an update (plan 3.1).
  /// Chosen for how the shipping recogniser writes them: 144 Azure Neural clips (2 voices, 2 sentences, 4 per
  /// word) through the real Parakeet v3 runner on 2026-10-05 (#2450). The first candidates "Setze", "Insère"
  /// and "Pon" were heard 0, 0 and 1 times in 4 ("Sätze", "un serre", "con"); "Diktiere", "Place" and
  /// "Añade" were each heard 4 of 4, and "Metti" stayed 4 of 4. A small synthetic sample, not human
  /// speech. Spanish avoids "signo", which already heads "signo de interrogación".
  /// #1677: "Dyktuj", "Вставить" and "Escreva" were chosen the same way on 2026-11-28: Parakeet v3 at
  /// FluidAudio `8e64f574`, 2 Azure Neural voices per locale (pt-BR and pt-PT both), each word heard
  /// and fired on every start-word clip: Dyktuj 4/4, Вставить 4/4, Escreva 8/8. Portuguese "Coloque"
  /// was heard as "coloco" on pt-PT voices. Dutch has no default: the recogniser writes the start
  /// word and the command as one word ("dicteerpunt").
  package static func defaultStartWord(for language: String) -> String? {
    switch baseCode(language) {
    case "de": return "Diktiere"
    case "fr": return "Place"
    case "es": return "Añade"
    case "it": return "Metti"
    case "pl": return "Dyktuj"
    case "ru": return "Вставить"
    case "pt": return "Escreva"
    default: return nil
    }
  }

  /// The start word in force for each supported language: the override when there is one, else the
  /// default. An override of `""` means the user chose NO start word and is returned as `""`. The
  /// single place that derives it, used by every consumer that needs the whole set
  /// (recovery capture, file import freeze, the cleanup step, the Settings row). An override for an
  /// unsupported language is ignored.
  package static func effectiveStartWords(overrides: [String: String]) -> [String: String] {
    var words: [String: String] = [:]
    for language in startWordLanguages {
      words[language] = overrides[language] ?? startWordDefault(for: language)
    }
    return words
  }

  /// Validate a language-keyed map of start words: the one rule both the persisted settings loader and
  /// the recovery snapshot reader use, so neither carries its own copy.
  ///
  /// Each entry stands alone. A key that is not a supported language, and a word that is
  /// malformed, over-long or colliding with a command form, are dropped without touching the others.
  /// A BLANK value is kept as the empty string: it is the user's choice of NO start word for that
  /// language (command words then work bare, as English does), and it is never the language default.
  /// Keys are normalised to the base code (`de-DE` becomes `de`) and processed in sorted order so two
  /// keys that normalise alike resolve the same way every run. Accepted words are trimmed and NFC.
  ///
  /// - Parameter dropDefaults: `true` for the settings store, which is SPARSE (a word equal to the
  ///   language's default, ignoring case, is "not customised" and is dropped). `false` for a
  ///   recovery or import snapshot, which records the EFFECTIVE word per language and must keep it
  ///   even when it equals today's default, so a later change of default cannot alter a replay.
  package static func validatedStartWords(_ raw: [String: String], dropDefaults: Bool)
    -> [String: String]
  {
    var result: [String: String] = [:]
    for key in raw.keys.sorted() {
      guard let value = raw[key],
        let code = LanguageNormalizer.baseCode(key),
        let forms = startWordForms(for: code)
      else { continue }
      if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        // Blank is the choice of no start word. For a language whose default already IS no start word
        // (English) the sparse store holds nothing, so it is dropped there.
        if !(dropDefaults && startWordDefault(for: code) == "") { result[code] = "" }
        continue
      }
      guard
        case .accepted(let word) = SpokenPunctuationStartWord.validate(
          value, language: code, spokenForms: forms)
      else { continue }
      if dropDefaults, let defaultWord = startWordDefault(for: code),
        word.lowercased() == defaultWord.lowercased()
      {
        continue
      }
      result[code] = word
    }
    return result
  }

  /// Every spoken form of a language's LEGACY commands, for start-word collision checks (#3738: symbol
  /// forms left out, see `startWordForms`). `nil` when unsupported.
  package static func spokenForms(for language: String) -> [String]? {
    rules(for: language)?.filter { $0.command.role != .symbol }.flatMap(\.spokenForms)
  }

  /// #3738: the English symbol rules, for the bare-word route. The same rows the English start-word
  /// table holds, so the two routes can never disagree on a symbol's forms.
  package static var englishSymbolRules: [SpokenPunctuationRule] {
    english.filter { $0.command.role == .symbol }
  }

  // MARK: - Tables

  /// German. `Neuabsatz` is what the reporting user actually said (#2450 transcript), so it is in the
  /// table; a textbook list would carry only "neuer Absatz". `neuen Absatz` is AUTHORED, not measured:
  /// it is the natural accusative after an imperative ("Diktiere neuen Absatz"), and behind a start word an
  /// unrecognised form costs nothing. `Strichpunkt` and `Semikolon` both convert in Apple's model.
  private static let german: [SpokenPunctuationRule] = [
    .init(
      command: .paragraphBreak, spokenForms: ["neuer Absatz", "neuen Absatz", "Neuabsatz"],
      replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["neue Zeile"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["Fragezeichen"], replacement: "?"),
    .init(command: .exclamationMark, spokenForms: ["Ausrufezeichen"], replacement: "!"),
    .init(command: .colon, spokenForms: ["Doppelpunkt"], replacement: ":"),
    .init(command: .semicolon, spokenForms: ["Semikolon", "Strichpunkt"], replacement: ";"),
    .init(command: .comma, spokenForms: ["Komma"], replacement: ","),
    .init(command: .period, spokenForms: ["Punkt"], replacement: "."),
    // #3738: Apple's German forms (macOS 27 dictation commands page), not measured on speech.
    // "Klammer auf/zu", "Anführungszeichen auf/zu" and "Auslassungspunkte" are our own aliases, not Apple's.
    .init(
      command: .openParenthesis, spokenForms: ["linke Klammer", "Klammer auf"], replacement: "("),
    .init(
      command: .closeParenthesis, spokenForms: ["rechte Klammer", "Klammer zu"], replacement: ")"),
    .init(
      command: .openQuote, spokenForms: ["Anführungszeichen unten", "Anführungszeichen auf"],
      replacement: "\u{201E}"),
    .init(
      command: .closeQuote, spokenForms: ["Anführungszeichen oben", "Anführungszeichen zu"],
      replacement: "\u{201C}"),
    .init(command: .hyphen, spokenForms: ["Bindestrich"], replacement: "-"),
    .init(
      command: .ellipsis, spokenForms: ["Ellipse", "Auslassungspunkte"], replacement: "\u{2026}"),
  ]

  /// French. **`nouveau paragraphe` is AUTHORED, not measured**: Apple converted both French line-break
  /// forms and no paragraph form across eight candidates, so there was nothing to read off. It is here
  /// because French speakers say it and an unrecognised command behind a start word costs nothing.
  private static let french: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["nouveau paragraphe"], replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["nouvelle ligne", "à la ligne"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["point d'interrogation"], replacement: "?"),
    .init(command: .exclamationMark, spokenForms: ["point d'exclamation"], replacement: "!"),
    .init(command: .semicolon, spokenForms: ["point-virgule"], replacement: ";"),
    .init(command: .colon, spokenForms: ["deux points"], replacement: ":"),
    .init(command: .comma, spokenForms: ["virgule"], replacement: ","),
    .init(command: .period, spokenForms: ["point"], replacement: "."),
    // #3738: Apple's French forms, AUTHORED. Guillemets carry the French no-break space inside.
    .init(command: .openParenthesis, spokenForms: ["parenthèse ouvrante"], replacement: "("),
    .init(command: .closeParenthesis, spokenForms: ["parenthèse fermante"], replacement: ")"),
    .init(command: .openQuote, spokenForms: ["guillemet ouvrant"], replacement: "\u{00AB}\u{00A0}"),
    .init(
      command: .closeQuote, spokenForms: ["guillemet fermant"], replacement: "\u{00A0}\u{00BB}"),
    .init(command: .hyphen, spokenForms: ["trait d'union"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["points de suspension"], replacement: "\u{2026}"),
  ]

  /// Spanish. Apple emits only the CLOSING `?` and `!`, never the opening `¿` `¡`, so neither does this
  /// table.
  private static let spanish: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["nuevo párrafo"], replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["nueva línea"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["signo de interrogación"], replacement: "?"),
    .init(command: .exclamationMark, spokenForms: ["signo de exclamación"], replacement: "!"),
    .init(command: .semicolon, spokenForms: ["punto y coma"], replacement: ";"),
    .init(command: .colon, spokenForms: ["dos puntos"], replacement: ":"),
    .init(command: .comma, spokenForms: ["coma"], replacement: ","),
    .init(command: .period, spokenForms: ["punto"], replacement: "."),
    // #3738: Apple's Spanish forms, not measured on speech; "abrir/cerrar paréntesis" and "abrir/cerrar
    // comillas" are our own aliases.
    .init(
      command: .openParenthesis, spokenForms: ["paréntesis de apertura", "abrir paréntesis"],
      replacement: "("),
    .init(
      command: .closeParenthesis, spokenForms: ["paréntesis de cierre", "cerrar paréntesis"],
      replacement: ")"),
    .init(
      command: .openQuote, spokenForms: ["abrir comillas", "comillas"], replacement: "\u{201C}"),
    .init(
      command: .closeQuote, spokenForms: ["comillas de cierre", "cerrar comillas"],
      replacement: "\u{201D}"),
    .init(command: .hyphen, spokenForms: ["guion"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["puntos suspensivos"], replacement: "\u{2026}"),
  ]

  /// Italian.
  private static let italian: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["nuovo paragrafo"], replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["nuova riga"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["punto interrogativo"], replacement: "?"),
    .init(command: .exclamationMark, spokenForms: ["punto esclamativo"], replacement: "!"),
    .init(command: .semicolon, spokenForms: ["punto e virgola"], replacement: ";"),
    .init(command: .colon, spokenForms: ["due punti"], replacement: ":"),
    .init(command: .comma, spokenForms: ["virgola"], replacement: ","),
    .init(command: .period, spokenForms: ["punto"], replacement: "."),
    // #3738: Apple's Italian forms, not measured on speech (Apple's page mixes "parentesi chiusa" and
    // "parentesi tonda chiusa"); "parentesi tonda aperta" is our own alias.
    .init(
      command: .openParenthesis, spokenForms: ["parentesi aperta", "parentesi tonda aperta"],
      replacement: "("),
    .init(
      command: .closeParenthesis, spokenForms: ["parentesi chiusa", "parentesi tonda chiusa"],
      replacement: ")"),
    .init(command: .openQuote, spokenForms: ["apri virgolette"], replacement: "\u{201C}"),
    .init(command: .closeQuote, spokenForms: ["chiudi virgolette"], replacement: "\u{201D}"),
    .init(command: .hyphen, spokenForms: ["trattino"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["puntini di sospensione"], replacement: "\u{2026}"),
  ]

  /// #1677: Polish. Forms are Apple's (pl Mac dictation commands page `mh40695`, or the iPhone page
  /// `iph3bf19d7b9`) unless marked AUTHORED. Polish puts the noun in the accusative after an imperative
  /// ("Dyktuj kropkę"), so the accusative forms are AUTHORED, as German "neuen Absatz" is. Apple's
  /// "myślnik" is the en dash, so it is not a hyphen form. Quotes are Polish low-high „…”.
  private static let polish: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["nowy akapit"], replacement: "\n\n"),
    // "nowy wiersz" Mac, "od nowej linii" iPhone; "nowa linia" and "nową linię" AUTHORED.
    .init(
      command: .lineBreak,
      spokenForms: ["nowy wiersz", "od nowej linii", "nowa linia", "nową linię"],
      replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["znak zapytania"], replacement: "?"),
    // "znak wykrzyknika" AUTHORED; Parakeet wrote it as said (#1677 measurement).
    .init(
      command: .exclamationMark, spokenForms: ["wykrzyknik", "znak wykrzyknika"], replacement: "!"),
    .init(command: .colon, spokenForms: ["dwukropek"], replacement: ":"),
    .init(command: .semicolon, spokenForms: ["średnik"], replacement: ";"),
    .init(command: .comma, spokenForms: ["przecinek"], replacement: ","),
    // "kropkę" AUTHORED (accusative); first, so the Settings example reads "Dyktuj kropkę".
    .init(command: .period, spokenForms: ["kropkę", "kropka"], replacement: "."),
    .init(command: .openParenthesis, spokenForms: ["otwórz nawias"], replacement: "("),
    .init(command: .closeParenthesis, spokenForms: ["zamknij nawias"], replacement: ")"),
    // The "podwójny" forms are the iPhone page's.
    .init(
      command: .openQuote, spokenForms: ["otwórz cudzysłów", "otwórz podwójny cudzysłów"],
      replacement: "\u{201E}"),
    .init(
      command: .closeQuote, spokenForms: ["zamknij cudzysłów", "zamknij podwójny cudzysłów"],
      replacement: "\u{201D}"),
    // "kreskę" (accusative; Parakeet wrote it for a spoken "kreska") and "łącznik" AUTHORED.
    .init(command: .hyphen, spokenForms: ["kreska", "kreskę", "łącznik"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["wielokropek"], replacement: "\u{2026}"),
  ]

  /// #1677: Russian. Apple's Mac page lists the command words in English, so the APPLE forms are the
  /// ru iPhone page's (`iph3bf19d7b9`); the rest are AUTHORED. Accusatives after the imperative start
  /// word ("Вставить точку") are AUTHORED. "точка запятой" and "точку запятой" are what Parakeet v3
  /// wrote for a spoken "точка с запятой" in 2 of 4 clips (#1677 measurement). Apple's "скобка
  /// открывается/закрывается" are kept although Parakeet wrote "скобко" for them; "открыть скобку" and
  /// "закрыть скобку" were heard 4 of 4. Guillemets sit tight, with no space inside, unlike French.
  private static let russian: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["новый абзац"], replacement: "\n\n"),
    // "новая линия" APPLE; the accusatives and "новая строка" AUTHORED.
    .init(
      command: .lineBreak,
      spokenForms: ["новая линия", "новую линию", "новая строка", "новую строку"],
      replacement: "\n"),
    // "знак вопроса" and "знак восклицания" AUTHORED; Parakeet wrote both as said (#1677 measurement).
    .init(
      command: .questionMark, spokenForms: ["вопросительный знак", "знак вопроса"], replacement: "?"
    ),
    .init(
      command: .exclamationMark, spokenForms: ["восклицательный знак", "знак восклицания"],
      replacement: "!"),
    .init(command: .colon, spokenForms: ["двоеточие"], replacement: ":"),
    // "точка с запятой" APPLE; the rest AUTHORED (accusative, and the measured forms without "с").
    .init(
      command: .semicolon,
      spokenForms: ["точка с запятой", "точку с запятой", "точка запятой", "точку запятой"],
      replacement: ";"),
    .init(command: .comma, spokenForms: ["запятая", "запятую"], replacement: ","),
    // Accusative first: Settings shows the first form as its example ("Вставить точку"), and the
    // matcher tries forms longest first, so the order changes nothing else.
    .init(command: .period, spokenForms: ["точку", "точка"], replacement: "."),
    // "скобка открывается/закрывается" APPLE; the rest AUTHORED ("открывающая скобка" heard as said;
    // its closing pair came out as "закрывающее скобко", so it is not a form).
    .init(
      command: .openParenthesis,
      spokenForms: ["скобка открывается", "открыть скобку", "открывающая скобка"],
      replacement: "("),
    .init(
      command: .closeParenthesis,
      spokenForms: ["скобка закрывается", "закрыть скобку"],
      replacement: ")"),
    // "кавычки открываются/закрываются" APPLE; "открыть/закрыть кавычки" AUTHORED.
    .init(
      command: .openQuote, spokenForms: ["кавычки открываются", "открыть кавычки"],
      replacement: "\u{00AB}"),
    .init(
      command: .closeQuote, spokenForms: ["кавычки закрываются", "закрыть кавычки"],
      replacement: "\u{00BB}"),
    // AUTHORED: Apple's Russian pages give no hyphen or ellipsis form.
    .init(command: .hyphen, spokenForms: ["дефис"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["многоточие"], replacement: "\u{2026}"),
  ]

  /// #1677: Portuguese, ONE table for pt-BR and pt-PT (`rules(for:)` keys on the base code), so it
  /// carries both variants' forms from Apple's pt-BR and pt-PT pages (`mh40695`, `iph3bf19d7b9`).
  /// The "parênteses" plurals are AUTHORED: Parakeet v3 wrote the plural in 28 of 32 parenthesis
  /// clips, whichever singular form was spoken (#1677 measurement). pt-PT's "Período" for `.` is
  /// left out (an ordinary word). Quotes are the curly “…” all four Apple pages show; pt-PT print also
  /// uses « », which one table cannot carry as well.
  private static let portuguese: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["novo parágrafo"], replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["nova linha"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["ponto de interrogação"], replacement: "?"),
    .init(command: .exclamationMark, spokenForms: ["ponto de exclamação"], replacement: "!"),
    .init(command: .colon, spokenForms: ["dois pontos"], replacement: ":"),
    .init(
      command: .semicolon, spokenForms: ["ponto e vírgula", "ponto-e-vírgula"], replacement: ";"),
    .init(command: .comma, spokenForms: ["vírgula"], replacement: ","),
    .init(command: .period, spokenForms: ["ponto final", "ponto"], replacement: "."),
    // "abrir/abre parêntese" pt-BR, "abrir parêntesis" pt-PT; the "parênteses" plurals AUTHORED.
    .init(
      command: .openParenthesis,
      spokenForms: [
        "abrir parêntese", "abre parêntese", "abrir parênteses", "abre parênteses",
        "abrir parêntesis",
      ],
      replacement: "("),
    .init(
      command: .closeParenthesis,
      spokenForms: [
        "fechar parêntese", "fecha parêntese", "fechar parênteses", "fecha parênteses",
        "fechar parêntesis",
      ],
      replacement: ")"),
    // "abrir/abre aspas" pt-BR, "citação" pt-PT.
    .init(
      command: .openQuote, spokenForms: ["abrir aspas", "abre aspas", "citação"],
      replacement: "\u{201C}"),
    .init(
      command: .closeQuote, spokenForms: ["fechar aspas", "fecha aspas", "terminar citação"],
      replacement: "\u{201D}"),
    .init(command: .hyphen, spokenForms: ["hífen"], replacement: "-"),
    .init(command: .ellipsis, spokenForms: ["reticências"], replacement: "\u{2026}"),
  ]

  /// English, for the OPTIONAL start word only (the default, bare words, is `InverseTextNormalizer.punct`
  /// and is untouched). The forms and marks mirror `punct` row for row; `MultilingualSpokenPunctuationTests`
  /// runs both paths on every form so a change to one that the other does not follow fails.
  /// `backslash` is not here: it stays on the plain switch and is not a start-word command.
  private static let english: [SpokenPunctuationRule] = [
    .init(command: .paragraphBreak, spokenForms: ["new paragraph"], replacement: "\n\n"),
    .init(command: .lineBreak, spokenForms: ["new line"], replacement: "\n"),
    .init(command: .questionMark, spokenForms: ["question mark"], replacement: "?"),
    .init(
      command: .exclamationMark, spokenForms: ["exclamation mark", "exclamation point"],
      replacement: "!"),
    .init(command: .colon, spokenForms: ["colon"], replacement: ":"),
    .init(command: .semicolon, spokenForms: ["semicolon"], replacement: ";"),
    .init(command: .comma, spokenForms: ["comma"], replacement: ","),
    .init(command: .period, spokenForms: ["period", "full stop"], replacement: "."),
    // #3738: symbols, on BOTH English routes (the bare-word route matches this table's symbol rows). Forms
    // from Apple's English table (`docs/audits/2026-10-14-3738-apple-embedded-commands-en.txt`) minus
    // ordinary words and regional forms: no bare "quote", "dash", "star", "dot", "point", "at", no
    // "open/close bracket" (UK `(`, US `[`). Quotes are straight, as Apple's table writes them.
    .init(
      command: .openParenthesis,
      spokenForms: ["open parenthesis", "open paren", "left parenthesis", "left paren"],
      replacement: "("),
    .init(
      command: .closeParenthesis,
      spokenForms: ["close parenthesis", "close paren", "right parenthesis", "right paren"],
      replacement: ")"),
    .init(
      command: .openSquareBracket, spokenForms: ["open square bracket", "left square bracket"],
      replacement: "["),
    .init(
      command: .closeSquareBracket, spokenForms: ["close square bracket", "right square bracket"],
      replacement: "]"),
    .init(
      command: .openBrace,
      spokenForms: [
        "open curly bracket", "open curly brace", "open brace", "left curly bracket",
        "left curly brace", "left brace",
      ],
      replacement: "{"),
    .init(
      command: .closeBrace,
      spokenForms: [
        "close curly bracket", "close curly brace", "close brace", "right curly bracket",
        "right curly brace", "right brace",
      ],
      replacement: "}"),
    .init(
      command: .openAngleBracket, spokenForms: ["open angle bracket", "left angle bracket"],
      replacement: "<"),
    .init(
      command: .closeAngleBracket, spokenForms: ["close angle bracket", "right angle bracket"],
      replacement: ">"),
    .init(
      command: .openQuote,
      spokenForms: [
        "open double quote", "begin double quote", "open quotes", "begin quotes", "open quote",
        "begin quote",
      ],
      replacement: "\""),
    .init(
      command: .closeQuote,
      spokenForms: [
        "close double quote", "end double quote", "close quotes", "end quotes", "close quote",
        "end quote", "unquote",
      ],
      replacement: "\""),
    .init(
      command: .openSingleQuote, spokenForms: ["open single quote", "begin single quote"],
      replacement: "'"),
    .init(
      command: .closeSingleQuote, spokenForms: ["close single quote", "end single quote"],
      replacement: "'"),
    .init(command: .hyphen, spokenForms: ["hyphen"], replacement: "-"),
    .init(command: .underscore, spokenForms: ["underscore"], replacement: "_"),
    .init(command: .apostrophe, spokenForms: ["apostrophe"], replacement: "'"),
    .init(command: .emDash, spokenForms: ["em dash"], replacement: "\u{2014}"),
    .init(command: .enDash, spokenForms: ["en dash"], replacement: "\u{2013}"),
    .init(command: .ellipsis, spokenForms: ["ellipsis"], replacement: "\u{2026}"),
    .init(command: .ampersand, spokenForms: ["ampersand"], replacement: "&"),
    .init(command: .plusSign, spokenForms: ["plus sign"], replacement: "+"),
    .init(command: .equalsSign, spokenForms: ["equals sign", "equal sign"], replacement: "="),
    .init(command: .verticalBar, spokenForms: ["vertical bar"], replacement: "|"),
    .init(command: .asterisk, spokenForms: ["asterisk"], replacement: "*"),
    .init(command: .hashSign, spokenForms: ["hash sign", "number sign"], replacement: "#"),
    .init(command: .tilde, spokenForms: ["tilde"], replacement: "~"),
  ]

  /// `de`, `de-DE`, `de_DE` and any casing all name the same table.
  private static func baseCode(_ language: String) -> String {
    let lowered = language.lowercased()
    guard let separator = lowered.firstIndex(where: { $0 == "-" || $0 == "_" }) else {
      return lowered
    }
    return String(lowered[lowered.startIndex..<separator])
  }
}
