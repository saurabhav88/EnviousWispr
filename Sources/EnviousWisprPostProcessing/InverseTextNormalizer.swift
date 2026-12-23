import EnviousWisprCore
import Foundation

/// Deterministic inverse text normalization (ITN): spoken-form → written-form.
/// "two one two five five five…" → "212-555-0147", "twenty twenty six" → "2026",
/// "eighty million dollars" → "$80 million".
///
/// This is a faithful Swift port of the hand-rolled deterministic normalizer that
/// won the #145 ITN bake-off (research lane, 2026-06-02): it matched/beat canonical
/// NeMo on accuracy, ships in house style, runs ~40x faster, and needs no C++/OpenFst
/// packaging. Validated on independent Google-TN data (digit-content 82%, real-prose
/// corruption ~0%), original corpus 99.8%, holdout 99.7%.
///
/// The Python reference is the ORACLE; `Tests/.../InverseTextNormalizer/parity.jsonl`
/// pins byte-for-byte behavioral equivalence (see `InverseTextNormalizerParityTests`).
///
/// Frozen Python-reference fixtures (`parity.jsonl`, `parity_holdout.jsonl`) pin behaviour on their
/// RECORDED INPUTS. Later product extensions carry separate explicit expectations; passing the
/// fixtures does not establish equivalence on inputs outside them (#2764).
///
/// Pure value transform, no state, `Sendable`. Context-aware where cheap; ambiguous
/// minimal pairs ("meet at one twenty" = 1:20 vs "paid one twenty" = $1.20) are left
/// for the AI-polish layer by design — every rule/grammar engine scores ~39% on those,
/// only an LLM cracks them, so context belongs above the deterministic floor.
public struct InverseTextNormalizer: Sendable {

  public init() {}

  // MARK: - Lexicon

  static let units: [String: Int] = [
    // 'o' (the letter) = 0 in spoken digit reads — real ASR emits it constantly for
    // leading-zero phone numbers ("o five two one…") and decimals ("three point o eight").
    // Safe globally: a lone/mid-cardinal zero makes wordsToInt return nil (the v==0 guard),
    // so cardinals with 'o' stay untouched; only the digit-read / decimal passes map it.
    "zero": 0, "oh": 0, "o": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
    "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12,
    "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
    "eighteen": 18, "nineteen": 19,
  ]
  static let tens: [String: Int] = [
    "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70,
    "eighty": 80, "ninety": 90,
  ]
  static let scales: [String: Int] = [
    "hundred": 100, "thousand": 1000, "million": 1_000_000, "billion": 1_000_000_000,
  ]
  static let ordinalWord: [String: Int] = [
    "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6,
    "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12,
    "thirteenth": 13, "fourteenth": 14, "fifteenth": 15, "sixteenth": 16, "seventeenth": 17,
    "eighteenth": 18, "nineteenth": 19, "twentieth": 20, "thirtieth": 30, "thirty first": 31,
    "twenty first": 21, "twenty second": 22, "twenty third": 23, "twenty fourth": 24,
    "twenty fifth": 25, "twenty sixth": 26, "twenty seventh": 27, "twenty eighth": 28,
    "twenty ninth": 29,
  ]
  static let ordUnit: [String: Int] = [
    "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6,
    "seventh": 7, "eighth": 8, "ninth": 9,
  ]
  static let ordStandalone: [String: Int] = [
    "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
    "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15,
    "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19, "twentieth": 20,
    "thirtieth": 30, "fortieth": 40, "fiftieth": 50, "sixtieth": 60, "seventieth": 70,
    "eightieth": 80, "ninetieth": 90,
  ]
  // "thirty second video" is a 30-SECOND duration, not the 32nd: guard the second/seconds collision.
  static let durationNouns: Set<String> = [
    "second", "seconds", "video", "clip", "ad", "ads", "advert", "advertisement",
    "commercial", "timer", "countdown", "break", "intro", "introduction", "delay",
    "pause", "window", "interval", "mark", "segment", "spot", "trailer", "teaser",
    "rule", "gap", "lead", "burst", "sprint", "rest", "head", "window.",
  ]
  // Year-pair concatenation (founder call 2026-06-02: convert years always). Bound to
  // YEAR-SHAPED century pairs so "twenty one"->21 (cardinal) survives.
  static let century: [String: Int] = [
    "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19, "twenty": 20,
  ]
  static let months: [String: Int] = [
    "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6, "july": 7,
    "august": 8, "september": 9, "october": 10, "november": 11, "december": 12,
  ]
  static let monthsW: [String] = [
    "", "January", "February", "March", "April", "May", "June", "July", "August",
    "September", "October", "November", "December",
  ]

  /// number-word set: UNITS ∪ TENS ∪ SCALES ∪ {"and"}.
  static let numword: Set<String> = Set(units.keys).union(tens.keys).union(scales.keys)
    .union(["and"])

  // ── AP-style number policy ──────────────────────────────────────────────────
  static let apThreshold = 10  // spell out 1..9, digits for 10+
  static let unitNouns: Set<String> = [
    "miles", "mile", "feet", "foot", "inch", "inches", "yard", "yards", "pound", "pounds", "lb",
    "lbs", "ounce", "ounces", "oz", "kg", "kilogram", "kilograms", "gram", "grams", "km",
    "kilometer", "kilometers", "meter", "meters", "metre", "metres", "cm", "centimeter",
    "centimeters", "liter", "liters", "litre", "litres", "gallon", "gallons", "cup", "cups",
    "tablespoon", "tablespoons", "tbsp", "teaspoon", "teaspoons", "tsp", "degree", "degrees",
    "mph", "percent", "milligram", "milligrams", "mg", "milliliter", "milliliters", "ml",
    "millimeter", "millimeters", "mm",
  ]
  static let agePeriods: Set<String> = [
    "year", "years", "month", "months", "week", "weeks", "day", "days",
  ]
  // compound-ordinal tails (additive): final ordinal word in 'one hundred (and) <tail>'.
  static let ordTail: [String: Int] = [
    "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7,
    "eighth": 8, "ninth": 9, "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13,
    "fourteenth": 14, "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18,
    "nineteenth": 19, "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50,
    "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90,
  ]
  // scale ordinals: '(coeff) hundredth/thousandth/...' -> coeff*scale, suffix 'th'.
  static let ordScale: [String: Int] = [
    "hundredth": 100, "thousandth": 1000, "millionth": 1_000_000, "billionth": 1_000_000_000,
  ]
  /// `re.sub(r"[^a-z]", "", w.lower())` — strip to bare lowercase letters.
  static func clean(_ w: String) -> String {
    String(w.lowercased().unicodeScalars.filter { ("a"..."z").contains(Character($0)) })
  }

  // MARK: - Precomputed alternations (longest-first, deterministic — strictly safe vs
  // Python's hash-ordered sets: \b-wrapped uses and backtracking make output identical).

  /// `|`-joined, longest token first, then alphabetical (deterministic). Tokens are
  /// `[a-z]` only — no regex metacharacters, no escaping needed.
  static func alt(_ words: [String]) -> String {
    words.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }.joined(separator: "|")
  }
  static func alt(_ words: Set<String>) -> String { alt(Array(words)) }

  static let numwordAlt = alt(numword)
  // A number token: a number-WORD or an already-digit token ('20', '1,234') for mixed-state.
  // A comma counts only as a thousands separator (three digits after it). A list comma ends the
  // token, so "40, 20, 10 percent" is a list ending in "10%", never one run summed to "70%" (#4632).
  // The digit half, shared with the localhost port pass so a comma after a port stays (#4635).
  static let digitNumtok = #"\d{1,3}(?:,\d{3})+|\d+"#
  static let numtok = alt(numword) + "|" + digitNumtok
  static let numtokNoAnd = numwordNoAndAlt + "|" + digitNumtok
  /// What may sit between two numbers of one run: spaces, and the speaker's "and".
  static let numberGap = #"(?:\s+and)*\s+"#
  /// A spoken number run: it starts and ends with a number, and "and" may sit between two of
  /// them. An "and" at either end is the speaker's word and stays in the text (#5610).
  /// `token` must not match "and".
  static func numberRun(_ token: String) -> String {
    #"(?:"# + token + #")(?:"# + numberGap + #"(?:"# + token + #"))*"#
  }
  static let tensAlt = alt(Array(tens.keys))
  static let unit19Alt = alt(units.filter { (1...9).contains($0.value) }.map(\.key))
  static let teenAlt = alt(units.filter { (10...19).contains($0.value) }.map(\.key))
  static let digitWordAlt = alt(units.filter { $0.value < 10 }.map(\.key))
  static let unitsTensAlt = alt(Set(units.keys).union(tens.keys))
  static let monthsAlt = alt(Array(months.keys))
  static let centuryAlt = alt(Array(century.keys))
  // AP additions
  static let numwordNoAnd = numword.subtracting(["and"])
  static let numwordNoAndAlt = alt(numwordNoAnd)
  // range/slash/by token: a number-word (no "and") OR an already-digit token.
  static let rangeTok = alt(numwordNoAnd) + #"|\d[\d,]*"#
  static let rangeRun = #"(?:"# + rangeTok + #")(?:\s+(?:"# + rangeTok + #"))*"#  // no "and" (between)
  // to/through/slash/by endpoints allow an internal "and" so spoken hundreds parse whole
  // ("one hundred and five to one hundred and ten" -> "105-110", not "100 5-100 and 10").
  static let rangeRunAnd = numberRun(rangeTok)
  static let ordTailAlt = alt(Array(ordTail.keys))
  static let ordScaleAlt = alt(Array(ordScale.keys))
  static let cardRun = numberRun(numwordNoAndAlt)
  /// Horizontal-only bare number-word run (no "and"), for the #2496 list-marker passes ONLY. A marker
  /// is one spoken phrase, so a number ending one line must never glue to a capital starting
  /// the next: with `\s+`, "There are twenty\nA dog ran home" became "There are 20A dog ran
  /// home" (Codex diff review r1). Every other pass keeps the `\s+` form — this narrowing is
  /// deliberately scoped to #2496 rather than applied to the shared primitive.
  static let numwordRunH = #"(?:"# + numwordNoAndAlt + #")(?:[ \t]+(?:"# + numwordAlt + #"))*"#

  // MARK: - URL/email TLDs and host/path shapes (#2257)
  // `ai`/`app`/`xyz` are ordinary words/notation ("open the dot app", "I use X dot XYZ
  // coordinates", "plot the X dot XYZ slash Y coordinates" — local Codex review). A
  // required path does NOT reliably disambiguate them from technical notation, so
  // `urls(_:)`'s spoken-form pass excludes them entirely; they convert only via the
  // joined-host pass, where the recognizer has already committed to a literal "." —
  // independent, stronger evidence of domain intent a path alone is not. Residual risk:
  // if the recognizer ALSO happens to pre-join non-URL notation this way, there is no
  // further text-level signal to tell them apart post-join — an accepted limit of
  // supporting these three TLDs at all, not something a narrower regex can fix.
  static let lowerRiskURLTLDAlt = #"com|org|io|co|dev|me|net"#
  static let commonWordURLTLDAlt = #"ai|app|xyz"#
  static let urlTLDAlt = lowerRiskURLTLDAlt + "|" + commonWordURLTLDAlt

  /// Selected ccTLD additions for the existing English spoken-email grammar.
  ///
  /// The previous allowlist ALREADY included the ccTLDs `co`, `io` and `me`, so this is not "no
  /// country codes" being fixed — it is a reviewed extension of a list that omitted the European
  /// codes our users' addresses actually end in (`de`, `nl`, `fr`, `es`, `pt`, `pl`, …).
  ///
  /// This is a REVIEWED ALLOWLIST, not an exhaustive ccTLD list and not a guarantee its entries
  /// have no English dictionary meaning: `de`, `es` and `si` all retain lexical ambiguity. It
  /// excludes selected HIGH-RISK words, because `emails()` matches `<name> at <dom> dot <tld>`
  /// with `dom` as any single token, so a word-like code has no protection left — admitting `it`
  /// turns "he pointed at the dot it made" into "he pointed@the.it made". Excluded on those
  /// grounds: `am as at be by do id in is it my no so to us`.
  ///
  /// Examples excluded by this policy include Italy (.it), Austria (.at), Belgium (.be),
  /// Norway (.no), American Samoa (.as), Belarus (.by), Tonga (.to) and Indonesia (.id).
  ///
  /// **Only `emailTLDAlt` consumes this table.** Since #3210 the spoken URL pass also reads it for a
  /// host of two or more labels (`co dot uk`), and a take resolved as non-English runs `emails`
  /// through `normalizeLanguageNeutral`, so the table reaches a spoken address on such a take too.
  ///
  /// Residual risk, unchanged in kind and now extended to these suffixes: the grammar cannot tell
  /// an address from prose about a website, so "learn more at example dot de" also converts.
  static let countryCodeTLDs = [
    "de", "nl", "fr", "es", "pt", "pl", "se", "dk", "fi", "hu", "cz", "sk", "ru", "ua",
    "ch", "gr", "ie", "uk", "eu", "si", "hr", "lt", "lv", "ee", "bg", "ro",
  ]

  // Email and URL allowlists remain independent. `ai`/`app`/`xyz` stay URL-only; the ccTLDs above
  // are added only to the email grammar.
  // #2257 kept ai/app/xyz out of the email grammar because website prose such as
  // "learn more at startup dot ai" would otherwise become "learn more@startup.ai".
  // The ccTLD extension accepts that existing ambiguity for its selected suffixes,
  // as documented above; it does not change either URL pass.
  static let emailTLDAlt = alt(
    ["com", "org", "io", "co", "dev", "me", "net", "edu", "gov"]
      + countryCodeTLDs)
  // A domain label: may start with a letter OR digit (cloud Codex review, PR #2265 —
  // "3m.com", "1password.com" are real domains excluded by a letter-only start), may
  // contain digits/hyphens, never ENDS on a hyphen (a trailing "-" is not a valid
  // label). A leading digit alone is not TLD-shaped ("3" is never a supported TLD), so
  // this cannot turn an ordinary number into a false host on its own.
  static let urlHostLabelPat = #"[a-z0-9](?:[a-z0-9-]*[a-z0-9])?"#
  // NOT `\b`-terminated (local Codex review, round 15): a trailing `\b` forces a
  // segment ending in "-" to backtrack and drop the hyphen to find a word boundary
  // ("docs-" before " slash next" has no boundary between "-" and the following
  // space, both non-word characters), truncating the segment AND aborting the rest of
  // the path's repetition — "example.com slash docs- slash next" became the
  // half-formed "example.com/docs- slash next" instead of converting the whole path.
  // A `\b` here was originally added to stop a regex-EMBEDDED lookahead from
  // backtracking into a match (see the guard functions below); since those guards
  // moved into the callback, nothing after this class needs the boundary anymore.
  static let urlPathSegmentPat = #"[a-z0-9-]+"#
  // A closed set of spoken words that name URL-syntax characters this file does not
  // otherwise convert inside a host/path (local Codex review, round 13, generalizing
  // rounds 11-12's single-word point fixes into one bounded set rather than adding
  // another trigger word each round): a match adjacent to one of these, on either
  // side, means the recognizer's segmentation is incomplete or the phrase continues in
  // a shape this file does not support — refuse the whole match rather than partially
  // convert it. `question mark` is the one of these ALREADY meaningful as punctuation
  // elsewhere in this file (`punct`, below); the rest are simply common English words
  // that happen to double as URL-syntax names, so they carry no special meaning
  // outside this adjacency check.
  // `slash` included (local Codex review, round 16): a DANGLING trailing "slash" with
  // no segment after it ("example.com slash docs slash") is not consumed by the path
  // pattern at all — a real, distinct signal from the other connector words, but the
  // same "incomplete, refuse rather than partially convert" shape.
  static let urlSyntaxConnectorWordsAlt =
    #"dot|dash|hyphen|underscore|colon|question\s+mark|equals|ampersand|percent|tilde|hash|pound"#
    + #"|slash"#

  // MARK: - Public entry point

  /// - Parameter spokenPunctuation: gates ONLY the bare spoken-punctuation
  ///   commands (see `punct`) and the backslash joiner. Every other conversion — numbers,
  ///   currency, dates, times, phone, email, URL, ordinals, ranges, the spoken slash
  ///   (#3038, `slashReading`) — and the sentence-capitalization pass run regardless.
  ///   Defaults to `false`, matching the shipped product default (#1794) so a caller that
  ///   forgets it gets the shipped behaviour.
  ///   `true` means the bare English commands with "period" still a command (#4216); a caller that
  ///   needs the period switch passes `SpokenPunctuationSettings` to `normalizeReportingFinalFullStop`.
  public func normalize(
    _ text: String, spokenPunctuation: Bool = false, savedAddresses: Set<String> = []
  ) -> String {
    normalizeReportingFinalFullStop(
      text, spokenPunctuation: Self.bareEnglishSettings(enabled: spokenPunctuation),
      savedAddresses: savedAddresses
    ).text
  }

  /// The Bool facades' meaning (#4216): `false` is `.off`; `true` is the switch on with no start word
  /// and "period" still a command, which is exactly what `true` meant before the period switch existed.
  package static func bareEnglishSettings(enabled: Bool) -> SpokenPunctuationSettings {
    SpokenPunctuationSettings(enabled: enabled, startWordOverrides: [:], englishPeriodWord: true)
  }

  /// `normalize`, plus whether the text ENDS with a full stop the user SAID (#3737 Casual mode keeps
  /// it). True only when a bare `period` / `full stop` command is followed by nothing but whitespace
  /// and line or paragraph break commands, judged on the text the command rows convert (after the
  /// recogniser-mark reconciliation has absorbed the engine's mark beside a command). Any surviving
  /// mark after the command makes it false, so an untouched input dot is never attributed to a
  /// command. Always false while `spokenPunctuation` is off.
  package func normalizeReportingFinalFullStop(
    _ text: String, spokenPunctuation settings: SpokenPunctuationSettings,
    savedAddresses: Set<String> = []
  ) -> (text: String, spokenFinalFullStop: Bool) {
    // Only the switch and the English period word matter here; start words are the caller's route.
    let spokenPunctuation = settings.enabled
    let periodWord = settings.englishPeriodWord
    var t = " " + text.trimmingCharacters(in: .whitespacesAndNewlines) + " "

    // "shout" = the whole utterance is upper-case (typed in caps). In shout text a capitalized
    // number word is a number, not a proper noun, so the cardinal pass converts it. Computed from
    // the original text (capitalization is preserved through the passes). A Title fragment inside
    // normal text ('TWELVE ANGRY MEN screened tonight') is NOT shout, so titles stay protected.
    let lineAlpha = String(
      text.unicodeScalars.filter {
        ("A"..."Z").contains(Character($0)) || ("a"..."z").contains(Character($0))
      })
    let shout = lineAlpha.count > 1 && lineAlpha == lineAlpha.uppercased()

    // register-preserve (our enhancement): keep "quarter to/past N", "half past N" spelled,
    // plus ordinal idioms ("eleventh hour"). Shielded from the number passes via a sentinel.
    var protected: [String] = []
    let protect: (Match) -> String? = { m in
      protected.append(m.whole)
      var sentinel = " \u{0}\(protected.count - 1)\u{0} "
      // A pad next to a line break would survive restoration as indentation or as a trailing
      // space (#3240); drop it there, as the street-address pass does for its own spans.
      let before = m.result.range.location - 1
      let after = m.result.range.location + m.result.range.length
      if before >= 0, Self.isLineBreak(m.ns.character(at: before)) { sentinel.removeFirst() }
      if after < m.ns.length, Self.isLineBreak(m.ns.character(at: after)) { sentinel.removeLast() }
      return sentinel
    }
    let protectSub: (String) -> String = { val in
      protected.append(val)
      return " \u{0}\(protected.count - 1)\u{0} "
    }
    t = reSub(#"\b(?:a |an )?(?:quarter|half)\s+(?:past|to)\s+\w+"#, t) { protect($0) }
    t = reSub(
      #"\beleventh hour\b|\bseventh heaven\b|\bthe fourth wall\b|\bthe fifth wheel\b"#
        + #"|\bthe fifth column\b|\bthe fourth estate\b|\bfirst among equals\b"#, t
    ) { protect($0) }
    // AP "a hundred": shield approximations ("a couple/few/several/many hundred" stay spelled),
    // then drop the article on a bare "a/an hundred" so the cardinal pass yields 100 (not "a 100").
    t = reSub(#"\b(?:a |an )?(?:couple|few|several|many)\s+hundred\b"#, t) { protect($0) }
    // lowercase only: a capitalized "A Hundred ..." is a title ("A Hundred Years of Solitude"),
    // not a number — dropping its article would corrupt the title.
    // not before a hyphenated compound ("a hundred-year lease" keeps its article); only bare
    // "a hundred <noun>" drops the article so the cardinal yields 100.
    t = reSub(#"\b(?:a|an)\s+(hundred\b)(?!-)"#, t, caseInsensitive: false) { m in
      " " + (m.g(1) ?? "")
    }
    // idiom: keep "the whole nine yards" spelled despite the unit rule on "yards"
    t = reSub(#"\bthe whole nine yards\b"#, t) { protect($0) }
    // idiom "Catch-22" ONLY as a determiner-led noun phrase ("a/the/that catch twenty two"), so the
    // literal verb usage "catch twenty two fish" still becomes "catch 22 fish".
    t = reSub(#"\b(a|an|the|this|that|another)\s+catch[\s-]+twenty[\s-]+two\b"#, t) { m in
      " \(m.g(1) ?? "") " + protectSub("Catch-22")
    }
    t = reSub(#"\b(a|an|the|this|that|another)\s+catch[\s-]+22\b"#, t) { m in
      " \(m.g(1) ?? "") " + protectSub("Catch-22")
    }
    // join hyphenated number compounds: "twenty-two" -> "twenty two" so the run parses as 22.
    // EXCLUDE "and": a hyphenated "and" ("one-and-done") is an idiom, not a spoken compound.
    // First part any-case, second part LOWERCASE: joins "twenty-two" and sentence-start
    // "Twenty-two" (-> 22) but NOT the Title "Twenty-Two" (a name; second part capitalized).
    // second part may also be an ordinal tail ("twenty-first" -> "twenty first" -> "21st").
    let hyphenJoinPat =
      #"\b((?i:"# + Self.numwordNoAndAlt + #"))-(?=(?:"# + Self.numwordNoAndAlt + #"|"#
      + Self.ordTailAlt + #")\b)"#
    var prev = ""
    while prev != t {
      prev = t
      t = reSub(hyphenJoinPat, t, caseInsensitive: false) { m in (m.g(1) ?? "") + " " }
    }

    // First, or `emails` writes only the last word of a full name (#5632).
    let fullNames = fullNameAddresses(
      t, english: true, savedAddresses: Set(savedAddresses.map { $0.lowercased() }))
    t = emails(fullNames.text, refused: fullNames.refused)
    t = joinedAddresses(t, savedAddresses: savedAddresses)
    t = urls(t)
    // Again: the link pass writes the dot of a host said as words ("priya at mail dot northwind
    // dot com").
    t = joinedAddresses(t, savedAddresses: savedAddresses)
    // #3210: dotted numbers of three or more parts (versions, IP addresses) convert whole,
    // BEFORE the decimal pass can read the first pair as a decimal and strand the rest.
    // #3210 cloud review: "at one point" followed by another "<number> point" is the idiom, not
    // the start of a version ("At one point two point three million people left"). Shielded
    // before the chain pass so the rest reads on its own. Only that shape: "still at one point
    // six oh" is a decimal (founder history, 1.60) and keeps reading as one.
    t = reSub(
      #"\bat\s+one\s+point\b(?=\s+(?:\d+|(?:"# + Self.identifierNumberWordAlt + #")(?:\s+(?:"#
        + Self.identifierNumberWordAlt + #"))*)\s+point\b)"#, t
    ) { protect($0) }
    t = dottedNumberChains(t, englishWords: true)
    // protect spoken dotted chains (versions / IP-like: "one dot two dot three", >=2 dots) so the
    // 'dot'-decimal path can't partly convert them ("1.2 dot three"). #3210: a chain whose every
    // part reads has already converted above; what reaches this shield is a chain with a part
    // the pass above refused ("one twenty three dot …"), left whole for the AI-polish layer.
    // #3210: "point" as well as "dot", every number word the chain pass reads, and a chain that
    // begins at an already-dotted number: a refused "one point two point three point x" or
    // "2.5 point twenty point x" must stay whole, not reach the decimal or cardinal pass as
    // "1.2 point three point x" / "2.5 point 20 point x" (local Codex r1, r2).
    let dotPart = Self.identifierPartPat
    let dotChainPat: String =
      #"\b(?:"# + dotPart + #"(?:\s+(?:"# + Self.numberDotWordAlt + #")\s+"# + dotPart + #"){2,}"#
      + #"|\d+(?:\.\d+)+(?:\s+(?:"# + Self.numberDotWordAlt + #")\s+"# + dotPart + #")+)\b"#
    t = reSub(dotChainPat, t) { protect($0) }
    t = twoDigitMinorVersions(t)
    t = decimals(t)
    // #3210: dashed dates, dashed codes and localhost ports, before the year, list-marker and
    // cardinal passes read their number words on their own.
    t = dashedDates(t, englishWords: true)
    t = dashedCodes(t, englishWords: true)
    t = localhostPorts(t)

    t = moneyPct(t)  // currency + percent (re-run after years below)

    // time: H [M] a m/p m ; H o'clock ; preserve quarter to/past
    if firstMatch(#"\bquarter (to|past)\b|\bhalf past\b"#, t) == nil {
      let timePat =
        #"\s(?<h>"# + Self.unitsTensAlt + #"|\d{1,2})(?:\s+(?<m>"#
        + Self.numberRun(Self.numtokNoAnd) + #"))?\s+(?<ap>[ap]\s*m)\b"#
      t = reSub(timePat, t) { m in
        guard let h = Self.wordsToInt(Self.splitWords(m.g("h") ?? "")) else { return nil }
        var mins = 0
        if let mraw = m.g("m") {
          let mw = Self.splitWords(mraw)
          if let parsed = Self.wordsToInt(mw) {
            mins = parsed
          } else if mw.allSatisfy({ (Self.units[$0].map { $0 < 10 }) ?? false }) {
            mins = Int(mw.map { String(Self.units[$0]!) }.joined()) ?? 0  // 'o five'->05
          } else {
            return nil
          }
        }
        let ap = (m.g("ap") ?? "").replacingOccurrences(of: " ", with: "").uppercased()
        return " \(h):\(pad2(mins)) \(ap) "
      }
      let oclockPat = #"\s("# + Self.unitsTensAlt + #")\s+o'?clock\b"#
      t = reSub(oclockPat, t) { m in
        guard let n = Self.wordsToInt([m.g(1) ?? ""]) else { return nil }
        return " \(n):00 "
      }
    }

    // date: MONTH ORDINAL YEAR(words) -> Month D, YYYY
    let ordAlt = Self.alt(Array(Self.ordinalWord.keys))
    // year must be year-SHAPED (>=2 number words: "twenty twelve", "two thousand nine"); a single
    // word ("On June second, five people signed up") is a count, not a year -> no false date match.
    let datePat =
      #"\s(?<mon>"# + Self.monthsAlt + #")\s+(?<day>"# + ordAlt + #"|\d{1,2}),?\s+(?<yr>(?!and\b)(?:"#
      + Self.numwordAlt + #")(?:\s+(?:"# + Self.numwordAlt
      // The year never starts or ends with "and": that word is the speaker's (#5610).
      + #")){1,3}(?<!\band))(?=[\s.,;:!?)\]”"']|$)"#
    t = reSub(datePat, t) { m in
      guard let mon = Self.months[(m.g("mon") ?? "").lowercased()] else { return nil }
      let dayraw = (m.g("day") ?? "").trimmingCharacters(in: .whitespaces)
      let day: Int? = Int(dayraw) ?? Self.ordinalWord[dayraw.lowercased()]
      guard let day, (1...31).contains(day) else { return nil }
      guard let yr = Self.parseYear(Self.splitWords(m.g("yr") ?? "")) else { return nil }
      return " \(Self.monthsW[mon]) \(day), \(yr) "
    }

    // #2496 alphanumeric list markers: after the date pass, BEFORE ordinals()/years().
    t = listMarkers(t)

    // standalone ordinals: after dates consume "Month Nth Year", before cardinals.
    t = ordinals(t)
    // #3211: a whole US street address, after ordinals (`38th`) and before the year, digit-read
    // and AP cardinal passes can read its house number, unit or ZIP on their own.
    t = streetAddresses(t, protectFormatted: protectSub)
    // year-pairs (founder option 1): after dates/ordinals, before cardinals.
    t = years(t)
    t = moneyPct(t)  // re-run: 'twenty twenty six dollars'->'2026 dollars'->'$2,026' (idempotence)

    // phone / digit-read runs (before generic cardinal so "two zero three…" stays a read).
    // #4991: an "o" glued to an apostrophe and a letter ("o'clock", "O'Brien") is a word, not a
    // spoken zero, so "3 o'clock" is not read as "30 'clock". A closing quote after the "o"
    // (‘3 o’) is still a zero. Only the letter "o"; other digit words unchanged.
    let runPat =
      #"(?:\b(?:"# + Self.digitWordAlt + #")\b(?!(?<=\bo)['’]\p{L})\s*|\b\d{1,4}\b\s*){2,}"#
    t = reSub(runPat, t) { m in
      let toks = Self.splitWords(m.whole)
      var out: [String] = []
      for w in toks {
        let wl = w.lowercased()
        if let v = Self.units[wl], v < 10 {
          out.append(String(v))
        } else if Self.isFixedDigits(w, 1...4) {
          out.append(w)
        } else {
          return nil
        }
      }
      let d = out.joined()
      if d.count == 7 || d.count == 10 { return " " + fmtPhone(d) + " " }
      // short WORD-driven reads ("two zero three"->203) only: explicit zero-word AND length <=6.
      let hasWord = toks.contains { (Self.units[$0.lowercased()].map { $0 < 10 }) ?? false }
      let hasWordZero = toks.contains { ["zero", "oh", "o"].contains($0.lowercased()) }
      if hasWord && hasWordZero && d.count <= 6 { return " " + d + " " }
      return nil
    }

    // mixed-state: 'digit + scale' like '15 hundred'->1,500. hundred|thousand only (idempotence).
    let digitScalePat =
      #"\b(\d[\d,]*\s+(?:hundred|thousand)(?:"# + Self.numberGap + #"(?:"#
      + Self.numwordNoAndAlt + #"))*)\b"#
    t = reSub(digitScalePat, t) { m in
      guard let n = Self.wordsToInt(Self.splitWords(m.g(1) ?? "")) else { return nil }
      return " \(comma(n)) "
    }

    // AP word-ranges / word-slashes / dimensions: BEFORE the cardinal threshold so spoken
    // endpoints are digitized (a range/date is a numeric context -> digits regardless of size).
    // Endpoints may be number-words OR already-digit tokens; pure-digit pairs defer to the guarded
    // numeric passes below.
    func rng(_ a: String, _ b: String) -> String? {
      let digitCommaSpace: (String) -> Bool = { s in
        !s.isEmpty && s.allSatisfy { ("0"..."9").contains($0) || $0 == "," || $0 == " " }
      }
      if digitCommaSpace(a) && digitCommaSpace(b) { return nil }  // pure-digit -> numeric pass owns it
      guard let x = Self.wordsToInt(Self.splitWords(a.lowercased())),
        let y = Self.wordsToInt(Self.splitWords(b.lowercased()))
      else { return nil }
      return "\(comma(x))-\(comma(y))"  // group thousands ("one thousand to two thousand"->1,000-2,000)
    }
    let betweenPat =
      #"\b(?<w>between)\s+(?<a>"# + Self.rangeRun + #")\s+and\s+(?<b>"# + Self.rangeRun
      + #")\b(?!:\d)"#
    // 'between A and B' uses no-"and" endpoints (the "and" is the separator). When an endpoint
    // itself contains "and" ("between one hundred and five and one hundred and ten") the split is
    // ambiguous, so DECLINE rather than corrupt: a trailing "and <number>" means the endpoint was
    // truncated — leave the phrase spelled for the AI-polish layer.
    let trailAndPat = #"^\s+and\s+(?:"# + Self.numwordAlt + #"|\d)"#  // number-word OR digit endpoint
    t = reSub(betweenPat, t) { m in
      let end = m.result.range.location + m.result.range.length
      // No readable neighbour = no conversion (see `neighbourScanCap`).
      guard let after = Self.tailWindow(m.ns, end) else { return nil }
      if firstMatch(trailAndPat, after) != nil { return nil }
      guard let r = rng(m.g("a") ?? "", m.g("b") ?? "") else { return nil }
      return " \(m.g("w") ?? "between") \(r) "
    }
    // (?<![\d.]) so the endpoint can't begin at the fraction digit of an existing decimal
    // ("version 1.2 to three" must not grab "2 to three").
    let toPat =
      #"(?<![\d.])\b(?<a>"# + Self.rangeRunAnd + #")\s+(?:to|through)\s+(?<b>"# + Self.rangeRunAnd
      + #")\b"#
    t = reSub(toPat, t) { m in
      guard let r = rng(m.g("a") ?? "", m.g("b") ?? "") else { return nil }
      return " \(r) "
    }
    // match ALL slash-separated parts (not just 2-3) so a 4+ chain isn't left half-rewritten.
    let wslashPat =
      #"(?<![\d.])\b(?<a>"# + Self.rangeRunAnd + #")(?:\s+slash\s+(?:"# + Self.rangeRunAnd
      + #"))+\b"#
    t = reSub(wslashPat, t) { m in
      let parts = splitOnSlash(m.whole)
      let vals = parts.compactMap { Self.wordsToInt(Self.splitWords($0.lowercased())) }
      guard vals.count == parts.count else { return nil }
      return " " + vals.map { String($0) }.joined(separator: "/") + " "
    }
    // match ALL legs so a 3D size ("two by four by six" -> "2 by 4 by 6") is fully normalized.
    let byPat =
      #"(?<![\d.])\b(?<a>"# + Self.rangeRunAnd + #")(?:\s+by\s+(?:"# + Self.rangeRunAnd + #"))+\b"#
    t = reSub(byPat, t) { m in
      let parts = splitOnBy(m.whole)
      let legs = parts.compactMap { Self.wordsToInt(Self.splitWords($0.lowercased())) }
      guard legs.count == parts.count else { return nil }
      // idiom guard: "one by one" is prose ("do it one by one"), not a dimension. Narrow to
      // all-ones AND no unit noun after (so "one by one inch" stays a real dimension). "two by
      // two", "three by three", or any >=10 are dimensions and convert.
      let end = m.result.range.location + m.result.range.length
      guard let afterBy = Self.tailWindow(m.ns, end) else { return nil }
      let nxtAfter = Self.clean(Self.splitWords(afterBy).first ?? "")
      if Set(legs) == [1], !Self.unitNouns.contains(nxtAfter) { return nil }
      return " " + legs.map { comma($0) }.joined(separator: " by ") + " "
    }

    // generic cardinals -> AP policy. spell 1-9, digits 10+, with digit-forcing exceptions
    // (age / measurement unit) and ALL-CAPS handling (shout convert / isolated emphasis / Title
    // protect). A capitalized number word with no unit/operator anchor stays a word — it is
    // ambiguous between a count and a proper noun ("Hundred Acre Wood", "One Million Moms"), left
    // to the AI-polish layer. Unit-anchored caps ARE handled (see currency/percent/decimals).
    // First token may NOT be "and" (else "cats and fifteen" matches as a run and drops the "and");
    // subsequent tokens may be the full numword set ("one hundred and one").
    let cardPat = #"\b(?:"# + Self.numwordNoAndAlt + #")\b(?:\s+(?:"# + Self.numwordAlt + #")\b)*"#
    t = reSub(cardPat, t) { m in
      let raw = m.whole
      var words = Self.splitWords(raw)
      if words.isEmpty || raw.trimmingCharacters(in: .whitespaces) == "and" { return nil }
      // a trailing "and" is a conjunction, not part of the number ("Twenty and change"); strip it
      // and re-append it as spoken so it isn't swallowed (wordsToInt ignores "and", which would
      // drop it) and keeps the speaker's capitals (#5617).
      var tailAnd = ""
      while let last = words.last, last.lowercased() == "and" {
        tailAnd = " " + words.removeLast() + tailAnd
      }
      if words.isEmpty { return nil }
      let start = m.result.range.location
      let end = start + m.result.range.length
      guard let after = Self.tailWindow(m.ns, end) else { return nil }
      let toksAfter = Self.splitWords(after)
      let nxt = toksAfter.first ?? ""
      let nxtCap = nxt.first?.isUppercase ?? false
      // a capitalized hyphenated compound ('Twenty-Two') is not joined (lowercase-only join) and
      // the proper-noun guard can't see past the leading '-'; leave the whole compound spelled
      // rather than convert only the first half into '20-Two'.
      if after.first == "-",
        Self.numword.contains(Self.clean(nxt)) || Self.ordTail[Self.clean(nxt)] != nil
      {
        return nil  // capitalized hyphenated compound/ordinal ("Twenty-Two","Twenty-First") -> leave
      }
      guard let n = Self.wordsToInt(words.map { $0.lowercased() }) else {
        // dosage salvage: a failed run ending in a 1-9 word a unit noun anchors
        // ('two five milligram' = count + dosage -> 'two 5 milligram'); keep the count spelled.
        let lw = (words.last ?? "").lowercased()
        if words.count >= 2, let v = Self.units[lw], (1..<Self.apThreshold).contains(v),
          Self.unitNouns.contains(Self.clean(nxt))
        {
          return " \(words.dropLast().joined(separator: " ")) \(v)\(tailAnd) "
        }
        return nil
      }
      let firstCap = words[0].first?.isUppercase ?? false
      let noninitialCap = words.dropFirst().contains { $0.first?.isUppercase ?? false }
      let single = words.count == 1
      let capsw: (String) -> Bool = { w in
        !w.isEmpty && w.contains(where: { $0.isLetter }) && w == w.uppercased()
      }
      let runAllcaps = raw.contains(where: { $0.isLetter }) && raw == raw.uppercased()
      var capsConvert = false
      if runAllcaps {
        if shout {
          capsConvert = true
        } else {
          guard let prevW = Self.lastTokenBefore(m.ns, start)?.token else { return nil }
          if capsw(prevW) || capsw(nxt) { return nil }  // part of an all-caps Title -> leave
          capsConvert = true  // isolated caps number = emphasis -> convert
        }
      }
      if !capsConvert {
        if noninitialCap { return nil }  // "One Million Moms"
        if firstCap && single && nxtCap { return nil }  // brand "Hundred Acre Wood","Forty Niners"
        if firstCap {
          guard let before = Self.lastTokenBefore(m.ns, start) else { return nil }
          let sentinel: Set<Character> = [".", "!", "?", "\n", "\"", "'", "(", "["]
          let sentenceInitial = before.headIsBlank || sentinel.contains(before.token.last!)
          if !sentenceInitial { return nil }  // capitalized mid-sentence, ambiguous -> spelled
        }
      }
      var force = false
      if n < Self.apThreshold {
        let nxtw = Self.clean(nxt)
        if Self.unitNouns.contains(nxtw) {
          force = true
        } else if nxtw == "square" || nxtw == "cubic", toksAfter.count >= 2,
          Self.unitNouns.contains(Self.clean(toksAfter[1]))
        {
          force = true  // unit with a modifier: "two square miles", "two cubic meters"
        } else if Self.agePeriods.contains(nxtw), toksAfter.count >= 2,
          Self.clean(toksAfter[1]) == "old"
        {
          force = true
        } else if firstMatch(#"^-(?:year|month|week|day)s?-old\b"#, after) != nil {
          // hyphenated age compound ("five-year-old") is one token; AP uses figures for ages.
          force = true
        } else if after.first == "-",
          (after.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? "")
            .split(separator: "-").contains(where: {
              Self.unitNouns.contains(Self.clean(String($0)))
            })
        {
          force = true  // unit inside a hyphenated compound: "five-foot-tall" -> "5-foot-tall"
        }
      }
      if n >= Self.apThreshold || force { return " \(comma(n))\(tailAnd) " }
      return nil
    }

    // numeric slash-dates: "4 slash 6 slash 2,021" -> "4/6/2021". digit-slash-digit only.
    t = reSub(#"\b[\d,]+(?:\s+slash\s+[\d,]+)+\b"#, t) { m in
      let parts = splitOnSlash(m.whole)
      return " "
        + parts.map {
          $0.replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        }.joined(separator: "/") + " "
    }

    // numeric ranges: "6 to 55" -> "6-55". digit-to-digit only; lookbehind rejects -/. lead.
    t = reSub(#"(?<![-\d.])\b(\d+)\s+to\s+(\d+)\b"#, t, caseInsensitive: false) { m in
      "\(m.g(1) ?? "")-\(m.g(2) ?? "")"
    }

    // decimal percent: "5.5 percent" -> "5.5%" (the word-amount percent pass can't span the dot).
    t = reSub(#"\b(\d[\d,]*\.\d+)\s+(?:percent|per\s+cent)\b"#, t) { m in "\(m.g(1) ?? "")% " }

    t = keepMagnitude(t)  // '$80,000,000'->'$80 million' (founder house style), keep the word
    if spokenPunctuation {  // #3594
      t = Self.reconcileEnglishRecognizerMarks(t, periodWord: periodWord)
    }
    let finalFullStopPattern =
      periodWord ? Self.spokenFinalFullStopPattern : Self.spokenFinalFullStopOnlyPattern  // #4216
    let spokenFinalFullStop =
      spokenPunctuation && firstMatch(finalFullStopPattern, t) != nil  // #3737
    t = applyPunct(t, spokenPunctuation: spokenPunctuation, periodWord: periodWord)

    // restore register-preserved spans verbatim
    t = Self.restoreProtectedSpans(t, protected)
    // #2049: Keep the space between a word and a leading-dot decimal, such as "is .567";
    // every other space before a period closes as before ("20 .5", "1 .2 .3", "$ .50", "hello .").
    t = reSub(#"\s+([,!?;:])"#, t, caseInsensitive: false) { m in m.g(1) }
    t = reSub(#"(?<![\p{L}\s])\s+(?=\.)|\s+(?=\.(?!\d))"#, t, caseInsensitive: false) { _ in "" }
    t = reSub(#"([(\[“‘])\s+"#, t, caseInsensitive: false) { m in m.g(1) }  // open quote/bracket tight
    t = reSub(#"\s+([)\]”’])"#, t, caseInsensitive: false) { m in m.g(1) }  // space before close tight
    // straight-quoted number: tighten ONLY when a number is fully enclosed in straight quotes
    // ('" 23 "' -> '"23"'). A single-sided rule corrupted adjacent quotes ('twenty "special"' ->
    // '20"special"'), so require both quotes around the number.
    t = reSub(#""\s+(\d[\d.,]*)\s+""#, t, caseInsensitive: false) { m in "\"\(m.g(1) ?? "")\"" }
    // opening straight quote + padded number ('"Twenty..."' -> '" 20 ...' -> '"20 ...'): tighten
    // ONLY in opening position (preceded by start or whitespace) so a CLOSING quote before a number
    // ('he said "hi." 5 times') is never merged.
    t = reSub(#"(^|\s)(["'])\s+(?=\d)"#, t, caseInsensitive: false) { m in
      (m.g(1) ?? "") + (m.g(2) ?? "")
    }
    // hyphenated compound modifier: converting "twenty-step" leaves "20 -step" (the cardinal pass
    // re-emits " 20 " with pad spaces). Re-tighten "digit space-hyphen word" -> "digit-word".
    // The compound-ordinal pass emits the same pad-space artifact ending in our own lowercase
    // suffix ("twenty-third-century" -> "23rd -century" #1202), so accept an optional st/nd/rd/th.
    t = reSub(#"(\d(?:st|nd|rd|th)?)\s+-(\w)"#, t, caseInsensitive: false) {
      m in "\(m.g(1) ?? "")-\(m.g(2) ?? "")"
    }
    t = reSub(#"[ \t]+"#, t, caseInsensitive: false) { _ in " " }  // collapse spaces (keep newlines)
    return (t.trimmingCharacters(in: .whitespacesAndNewlines), spokenFinalFullStop)
  }

  // MARK: - Strict cardinal parser

  /// Parse number-words into an Int as a STRICT cardinal. Returns nil for any sequence that
  /// is not a single valid English cardinal so the caller leaves it untouched rather than
  /// summing wrongly. This kills 'two zero three'->5, 'twenty twenty'->40, 'one twenty'->21.
  /// `whole.fraction` times a power of ten (`scales`), computed on the digits so the answer is
  /// exact: the point moves `zeros` places right, and what remains past it rounds half to even,
  /// as the old `Double` path rounded. Nil when the integer does not fit an `Int`.
  static func scaleDecimal(whole: String, fraction: String, by scale: Int) -> Int? {
    let digitsOfScale = String(scale)
    guard digitsOfScale.first == "1", digitsOfScale.dropFirst().allSatisfy({ $0 == "0" }) else {
      return nil
    }
    let zeros = digitsOfScale.count - 1
    let padded = fraction + String(repeating: "0", count: max(0, zeros - fraction.count))
    let intDigits = whole + padded.prefix(zeros)
    let rest = padded.dropFirst(zeros)
    guard var value = Int(intDigits) else { return nil }
    if let first = rest.first {
      let tail = rest.dropFirst()
      let roundUp: Bool
      if first > "5" {
        roundUp = true
      } else if first < "5" {
        roundUp = false
      } else if tail.contains(where: { $0 != "0" }) {
        roundUp = true
      } else {
        roundUp = value % 2 == 1  // exactly half: to even
      }
      if roundUp {
        let (sum, overflow) = value.addingReportingOverflow(1)
        guard overflow == false else { return nil }
        value = sum
      }
    }
    return value
  }

  /// Two or more words that are each a single spoken digit ("two four oh seven"), read as the
  /// digits they spell, leading zeros kept ("oh seven" is "07", as the digit-read pass writes
  /// it). Nil for anything else: one word, a teen or a ten, a scale word.
  static func digitString(_ words: [String]) -> String? {
    guard words.count >= 2 else { return nil }
    var digits = ""
    for w in words {
      guard let v = units[w], v < 10 else { return nil }
      digits.append(String(v))
    }
    return digits
  }

  static func wordsToInt(_ words: [String]) -> Int? {
    if words.isEmpty { return nil }
    if words.count == 1, words[0].lowercased() == "zero" || words[0] == "0" { return 0 }
    var total = 0
    var current = 0
    var last: String? = nil
    var seen = false
    var afterAnd = false
    var lastScale = Int.max
    for w in words {
      if w == "and" {
        afterAnd = true
        continue
      }
      // "100 and 5" is one amount, as "one hundred and five" is; only an explicit "and" may
      // follow a whole-hundreds digit token, so "100 20" stays a list (#4632).
      let joinsHundreds = afterAnd && last == "big" && current % 100 == 0
      afterAnd = false
      if isDigitComma(w) {
        guard let dv = Int(w.replacingOccurrences(of: ",", with: "")) else { return nil }
        if dv == 0 { return nil }
        // A digit token obeys the same order rules as the word it stands for, and a number of 100
        // or more is already whole. Without this, "40 20 10" summed to 70 (#4632).
        let kind = dv < 10 ? "unit" : dv < 20 ? "teen" : dv < 100 ? "ten" : "big"
        switch kind {
        case "unit":
          if last == "unit" || last == "teen" || (last == "big" && !joinsHundreds) { return nil }
        case "teen", "ten":
          if last == "unit" || last == "teen" || last == "ten" { return nil }
          if last == "big" && !joinsHundreds { return nil }
        default:
          if last != nil && last != "scale" { return nil }
        }
        current += dv
        seen = true
        last = kind
        continue
      }
      if let v = units[w] {
        if v == 0 { return nil }
        if v < 10 {
          if last == "unit" || last == "teen" { return nil }
          current += v
          last = "unit"
        } else {
          if last == "unit" || last == "teen" || last == "ten" { return nil }
          current += v
          last = "teen"
        }
        seen = true
      } else if let tv = tens[w] {
        if last == "unit" || last == "teen" || last == "ten" { return nil }
        current += tv
        last = "ten"
        seen = true
      } else if w == "hundred" {
        if (last == "unit" || last == "teen" || last == "ten") && (1...99).contains(current) {
          current *= 100
        } else if last == nil || last == "scale" {
          current = 100
        } else {
          return nil
        }
        last = "hundred"
        seen = true
      } else if let sv = scales[w] {
        if current == 0 && total == 0 && last == nil { return nil }  // lone leading scale (idempotence)
        // A thousand, million or billion that repeats or grows starts another amount: "one
        // thousand and two thousand" is not 3,000 (#5610).
        if sv >= lastScale { return nil }
        lastScale = sv
        total += (current == 0 ? 1 : current) * sv
        current = 0
        last = "scale"
        seen = true
      } else {
        return nil
      }
    }
    return seen ? total + current : nil
  }

  static func parseYear(_ wordsIn: [String]) -> Int? {
    let words = wordsIn.filter { !$0.isEmpty }.map { $0 == "o" ? "oh" : $0 }  // 'twenty o six'=='twenty oh six'
    if words.contains("thousand") || words.contains("hundred") { return wordsToInt(words) }
    if words.contains("oh"), words.count == 3 {
      let a = wordsToInt([words[0]])
      let c = wordsToInt([words[2]])
      if let a, a != 0, let c { return a * 100 + c }
    }
    if words.count >= 2 {
      for split in 1..<words.count {
        let left = wordsToInt(Array(words[0..<split]))
        let right = wordsToInt(Array(words[split...]))
        if let left, let right, (10...99).contains(left), (0...99).contains(right) {
          return left * 100 + right
        }
      }
    }
    return wordsToInt(words)
  }

  // MARK: - Lexical passes (email / url / decimals)

  /// The shape a recogniser leaves when it writes the dot itself (`anna.schmidt at gmail.com`) is
  /// joined by `joinedAddresses` on the English route, and by `joinedNeutralAddresses` and
  /// `neutralUnicodeEmails` on the others (#5620). `emails(_:)` below still needs a SPOKEN
  /// dot-word in the host.
  ///
  /// Three licences for that shape failed on ordinary sentences in #2770, each falsified by
  /// running them through `normalize`, 2026-09-10:
  ///
  /// 1. A property of the CANDIDATE (punctuation in the name, or a context word within four tokens)
  ///    converted `download report.pdf at example.com` and `read the email online at
  ///    example.com`. `report.pdf` and `anna.schmidt` are the same shape.
  /// 2. A property of the SENTENCE (an English introducer or noun-plus-copula right before)
  ///    converted `You need to register at example.com`, `Contact us at example.com for details`
  ///    and `my email address is listed at example.com`, among others.
  /// 3. A NON-ENGLISH cue within two tokens converted `Read about Mir online at wikipedia.org` and
  ///    `Send the Mich. tax-free at example.com`: English names and abbreviations lowercase onto
  ///    German cues.
  ///
  /// The root was that English spells a website `<word> at <host>` and an address `<name> at
  /// <host>`, and no amount of surrounding context decides it. The clue none of the three asked
  /// about is whether the word before `at` is an ordinary English word, a question a bundled word
  /// list answers; ordered refusals go in front of it. Measured with the frozen reference script on
  /// 1,030 real addresses and 685 website phrases from public pages: 81% written exactly, 0 written
  /// as another mailbox, 10 website phrases joined.
  ///
  /// Reopen it if users report website phrases written as addresses, or an address written as a
  /// different mailbox. The answer is a narrower check or no join, not a longer list of cues.
  ///
  /// What speakers actually say for `@` and for `.`, in the languages we cover.
  ///
  /// German has no localised at-word here and that is the measured point, not an omission: German
  /// borrowed the English word and says "at" (before a host that already has its dot it is read by
  /// `joinedNeutralAddresses`, #5620). `klammeraffe` and `affenschwanz` appear only
  /// because Apple's German voice renders a written `@` as those words, so they turn up in
  /// synthesised audio even though speakers do not use them.
  ///
  /// These words are only ever read INSIDE the address frame, never as standalone rewrites, which
  /// is what keeps an ordinary `chiocciola` (snail), `собака` (dog), `malpa` (monkey) or `punto`
  /// (full stop) safe in prose.
  ///
  /// Native spellings checked against dictionaries, 2026-09-10, one word at a time rather than by
  /// eye: `małpa` is the only ASCII-looking entry whose standard spelling is not ASCII (Polish
  /// Academy dictionary), and the ASCII `malpa` is kept beside it because a recognizer may drop
  /// the diacritic. A missing native spelling is SILENT — the conversion simply never fires —
  /// and an ASCII-only test row hides it, which is how `małpa` was missed.
  ///
  /// A language needs BOTH halves or it converts nothing. Belarusian shipped with `малпа` and no
  /// `кропка` and was dead on arrival; the Latin `kropka` beside it is the POLISH word. That is
  /// why the two halves live in ONE table below and the regex alternations are GENERATED from it.
  /// Completed 2026-09-10 with sources: Belarusian `сабака`/`кропка`, Ukrainian
  /// `собачка`/`равлик`/`крапка`, Finnish `ät`/`miuku`/`miukumauku`/`kissanhäntä` beside the
  /// existing `piste`, Norwegian `krøllalfa`, and `punktum` for Norwegian and Danish, which had
  /// `snabel-a` and no dot-word at all.
  ///
  /// NOT COVERED, recorded rather than implied: Estonian, Bulgarian,
  /// Macedonian, Catalan and Afrikaans. `prikk` is kept for Norwegian but its use for reciting an
  /// address is NOT VERIFIED — Norway's language council uses `punktum`, which is why that was
  /// added rather than substituted. `.no` and `.by` stay excluded from `countryCodeTLDs` under the
  /// existing English-word policy, so a Norwegian or Belarusian address at its own national
  /// domain still does not convert.
  ///
  /// WHERE THIS RUNS (#2783, #3210). A take whose language is UNKNOWN (Parakeet reports none) or
  /// resolved as English reads these words through the full engine. A take resolved as another
  /// language skips the full engine (`InverseTextNormalizationStep.skipReason`) and reads them
  /// through `normalizeLanguageNeutral`, which calls `emails(_:neutral:)`. Both halves are pinned in
  /// `InverseTextNormalizationStepTests`, which is the only suite that sees the gate — the
  /// direct-formatter suite calls `normalize` and cannot.
  ///
  /// THE LICENCE: the at-word and dot-word a language ACTUALLY uses together, keyed by at-word.
  /// A table, not a judgement about which words are English. Three review rounds falsified the judgement version, each with a measured sentence:
  ///
  /// - `We left because at one point me and John got tired.` -> `We left because@one.me`.
  ///   `point` is an English word in the dot slot beside the English `at`.
  /// - `look at the punto de vista` -> `look@the.de vista`. `punto` is NOT an English word, and
  ///   English prose carries borrowed phrases anyway, with `de` a valid TLD.
  /// - `Can the arroba example point me to the setting?` -> `Can the@example.me to the setting?`.
  ///   An English sentence ABOUT the `arroba` symbol, with English `point` in the dot slot.
  ///
  /// "Can this word appear in an English sentence" has no bound and returned a new counterexample
  /// every round. "Which pair does this language use" is a finite table, and the third sentence
  /// above is refused by it because Spanish says `punto`, never `point`.
  ///
  /// English and German share the `at` key: German borrowed the English word (measured on a
  /// native teaching recording and on four of the founder's own dictations, 2026-09-10) and pairs
  /// it with `punkt`, English with `dot`.
  ///
  /// RESIDUAL RISK, stated rather than implied. French pairs `arobase` with `point`, which IS an
  /// English word, so an English sentence ABOUT the `arobase` symbol in this exact frame still
  /// converts. That is the same shape as the third sentence above and it is not closed — it is
  /// narrower, because it needs the reader to be discussing the French term by name. Dropping
  /// `point` would remove French entirely, since `point` is the French word for the dot.
  /// The equivalent hole in the shipped `at`/`dot` pair is narrowed by `englishProseDomainWords`
  /// (#2781): a function word in the DOMAIN slot refuses the frame; a name-shaped domain in prose
  /// still converts.
  static let addressWordPairs: [String: Set<String>] = [
    "at": ["dot", "punkt"],  // English, and German which borrowed "at"
    "klammeraffe": ["punkt"], "affenschwanz": ["punkt"],  // German
    "arroba": ["punto", "ponto"],  // Spanish, Portuguese
    "chiocciola": ["punto"],  // Italian
    "apenstaartje": ["punt"], "apestaartje": ["punt"],  // Dutch
    "malpa": ["kropka"], "małpa": ["kropka"],  // Polish
    "sobaka": ["точка"], "собака": ["точка"],  // Russian
    "сабака": ["кропка"], "малпа": ["кропка"],  // Belarusian
    // Ukrainian; `точка` beside `собачка` is Russian (#5620).
    "собачка": ["крапка", "точка"], "равлик": ["крапка"],
    "zavináč": ["tečka", "bodka"],  // Czech, Slovak
    "snabel-a": ["punkt", "punktum"], "snabela": ["punkt", "punktum"],  // Swedish, Danish
    "krøllalfa": ["punktum", "prikk"],  // Norwegian
    "kukac": ["pont"],  // Hungarian
    "arobase": ["point"],  // French
    "ät": ["piste"], "miuku": ["piste"], "miukumauku": ["piste"], "kissanhäntä": ["piste"],  // Finnish
  ]

  /// Both halves of the table as regex alternations. Generated FROM the table, never written out
  /// again beside it — a second hand-written list is how a word ends up in one and not the other,
  /// which is exactly what made Belarusian dead on arrival.
  static let addressAtAlt = alt(Array(addressWordPairs.keys))
  static let addressDotAlt = alt(Array(Set(addressWordPairs.values.flatMap { $0 })))

  /// Does this at-word and this dot-word belong to one language?
  static func isPairedAddressWording(_ atWord: String, _ dotWord: String) -> Bool {
    guard let dots = addressWordPairs[atWord.lowercased()] else { return false }
    return dots.contains(dotWord.lowercased())
  }

  /// #2781: English words that fill the DOMAIN slot when an ordinary sentence happens to carry
  /// `at <word> dot <tld>` — "we left because at one dot me and John got tired" became
  /// `because@one.me`, "he stared at the dot net" became `stared@the.net`. The frame's domain
  /// slot is open (any letter-led token); the TLD slot is not the discriminator, because a real
  /// address ("casey at proton dot me", "bob at example dot net") shares the TLD and differs
  /// only here. So the guard sits on the domain: the English function words and small number
  /// words that the measured and pinned false positives put in the slot, plus their siblings.
  /// Applied to the English pair only (`at` … `dot`) and to `urls`' spoken host slot, which
  /// would otherwise take "one dot me" the moment `emails` stops consuming it.
  ///
  /// This is data, not a judgement about English: the falsification condition is one real
  /// dictated address whose domain label is one of these words. None exists in `parity.jsonl`
  /// (`InverseTextNormalizerDottedEmailTests` pins that mechanically); if one ever appears,
  /// that word leaves the list. The cost is stated, not hidden: `one.com` is a real hosting
  /// domain, so "bob at one dot com" is left as spoken (readable, and polish can still make
  /// it an address), because the measured production corruption put "one" in this slot and
  /// corrupted prose has no recovery path. Left open on purpose: a NAME-shaped domain in
  /// prose ("the shop at corner dot net") still converts, the same residual the country-code
  /// list carries.
  static let englishProseDomainWords: Set<String> = [
    "the", "a", "an", "this", "that", "these", "those",
    "my", "your", "our", "his", "her", "its", "their",
    "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
  ]

  /// #3210: a spoken dot-word and another label right after a converted address mean the
  /// address went on past an ending this file reads ("… gmail dot com dot xyz"); converting the
  /// readable part leaves a half-address (local Codex r1).
  func hasFurtherSpokenLabel(_ m: Match) -> Bool {
    let end = m.result.range.location + m.result.range.length
    let tail = m.ns.substring(with: NSRange(location: end, length: min(48, m.ns.length - end)))
    // Any script: "… dot com dot рф" goes on as surely as "… dot com dot xyz".
    return firstMatch(#"^\s+(?:"# + Self.addressDotAlt + #")\s+[\p{L}\p{N}]"#, tail) != nil
  }

  /// - Parameter savedAddresses: lower-cased; read on the neutral route only.
  /// - Parameter neutral: true on a take resolved as another language (`normalizeLanguageNeutral`).
  ///   There the English pair "at … dot" after a one-word name is refused: it is how an English
  ///   phrase inside the take reads ("Ich arbeite at example dot com"), and a speaker of that
  ///   language says their own dot-word (local Codex r1).
  ///   - refused: phrases `fullNameAddresses` left as said, in lower case (#5632).
  func emails(
    _ t: String, neutral: Bool = false, savedAddresses: Set<String> = [], refused: Set<String> = []
  ) -> String {
    // Fully spoken: "name <at-word> domain <dot-word> tld", where the at-word and the dot-word
    // must belong to ONE language. The pair is checked in the closure rather than by running a
    // frame per language, so this stays a single pass — `emails` runs on every dictation and the
    // engine has a 0.5 s deadline (#2770).
    //
    // #3210: the name and the domain may each be a CHAIN, joined by a spoken dot-word or by a
    // "." the recogniser already wrote ("john dot smith at gmail dot com", "john.smith at gmail
    // dot com", "john at mail dot example dot com"). The single-label form converted only its
    // tail ("john dot smith@gmail.com"). The DOMAIN must still carry at least one SPOKEN dot-word:
    // a domain the recogniser already joined is the already-dotted shape, which this frame never
    // reads. `joinedAddresses` owns it on the English route. On a non-English take,
    // `neutralUnicodeEmails` reads it after a NON-English at-word (#3226) and
    // `joinedNeutralAddresses` after "at" or German "ät" (#5620).
    // #3233: on the neutral route a dot word never reads the first word of a spoken question mark
    // (`ponto de interrogação`; cloud review, PR #3235). The English separator is unchanged.
    let dotAlt = neutral ? Self.neutralAddressDotAlt : #"(?:"# + Self.addressDotAlt + #")"#
    let sep = #"(?:\.|\s+"# + dotAlt + #"\s+)"#
    // #3233: the neutral route also reads `br`, `it` and the spoken `ру` (guarded below); the
    // English route's ending list is unchanged.
    let tldAlt = neutral ? Self.neutralEmailTLDAlt : Self.emailTLDAlt
    // #5620: the English route also reads a spoken "underscore" between name labels, alone or
    // glued to the next label ("underscoresmith"); two letters at least, so "underscores" stays.
    let underscore = #"\s+underscore(?:\s+|(?=[a-z0-9]{2}))"#
    let nameSep = neutral ? sep : #"(?:"# + sep + "|" + underscore + ")"
    let pat =
      #"(?<![\w.@])(?<name>[a-z][a-z0-9_]*(?:"# + nameSep + #"[a-z0-9_]+){0,5})\s+(?<atw>"#
      + Self.addressAtAlt + #")\s+(?<dom>[a-z][a-z0-9-]*(?:"# + sep + #"[a-z0-9][a-z0-9-]*){0,5})"#
      + sep + #"(?<tld>"# + tldAlt + #")\b(?!\.[a-z0-9])"#
    return reSub(pat, t) { m in
      // Chains are bounded (six labels a side) so a long run of dot-words stays linear; a name
      // that began before the bound, right after a dot-word, is refused whole.
      guard !Self.startsAfterSpokenDot(m) else { return nil }
      let phrase = m.whole.lowercased()
      guard !refused.contains(where: { $0.hasSuffix(phrase) }) else { return nil }
      let atw = (m.g("atw") ?? "").lowercased()
      let spokenName = m.g("name") ?? ""
      let name = neutral ? spokenName : reSub(underscore, spokenName) { _ in "_" }
      let domChain = m.g("dom") ?? ""
      let tld = m.g("tld") ?? ""
      // The spoken dot-words of the domain half (between the at-word and the TLD).
      let atRange = m.result.range(withName: "atw")
      let matchEnd = m.result.range.location + m.result.range.length
      let domainHalf =
        " "
        + m.ns.substring(
          with: NSRange(
            location: atRange.location + atRange.length,
            length: matchEnd - atRange.location - atRange.length)) + " "
      let domainDots = allMatches(#"\s("# + Self.addressDotAlt + #")(?=\s)"#, domainHalf)
      guard !domainDots.isEmpty else { return nil }
      // Every spoken dot-word in the address must belong to the at-word's language.
      let allDots = allMatches(#"\s("# + Self.addressDotAlt + #")(?=\s)"#, " " + m.whole + " ")
      guard allDots.allSatisfy({ Self.isPairedAddressWording(atw, $0) }) else { return nil }
      let nameLabels = splitOnPattern(name, sep)
      let domLabels = splitOnPattern(domChain, sep)
      let writtenDomain = (domLabels + [neutral ? Self.writtenTLD(tld) : tld]).joined(separator: ".")
      let writtenName = nameLabels.joined(separator: ".")
      if neutral, joinsSavedAddress(writtenName, host: writtenDomain, savedAddresses, m) {
        return writtenName + "@" + writtenDomain
      }
      // #3226: on a non-English take a function word before the at-word is where the NAME was
      // not heard ("envía a arroba gmail punto com"); converting it invents an address.
      if neutral, Self.isRefusedNeutralName(nameLabels) { return nil }
      // #3233: the Russian, Portuguese and Italian function words, for that language's address.
      if neutral,
        Self.isRefusedLanguageName(
          nameLabels, atWord: atw, dots: allDots.map { $0.lowercased() })
      {
        return nil
      }
      if neutral {
        let tldRange = m.result.range(withName: "tld")
        let beforeTLD = m.ns.substring(
          with: NSRange(
            location: m.result.range.location, length: tldRange.location - m.result.range.location))
        guard Self.neutralTLDSeparatorAllowed(tld, before: beforeTLD) else { return nil }
      }
      // "Read the docs at docs dot example dot com": after the English "at", a one-word name
      // before a MULTI-label domain is a website in prose far more often than an address; the
      // URL pass takes it (confirming diff review). A dotted name still says address.
      // An "email"/"mail" cue right before the name says address ("email john at mail dot
      // example dot com"; cloud-review enumeration).
      let lead = min(m.result.range.location, 24)
      let beforeName = m.ns.substring(
        with: NSRange(location: m.result.range.location - lead, length: lead))
      let emailCue = firstMatch(#"\be-?mail(?:\s+me)?(?:\s+at)?\s+$"#, beforeName) != nil
      if atw == "at", nameLabels.count == 1, name == spokenName, domLabels.count > 1, !emailCue {
        return nil
      }
      if neutral, atw == "at", nameLabels.count == 1,
        allDots.contains(where: { $0.lowercased() == "dot" })
      {
        return nil
      }
      guard !hasFurtherSpokenLabel(m) else { return nil }
      // #3226: on a non-English take a slash phrase after the address means a path follows.
      if neutral, neutralEmailFollowedBySlash(m) { return nil }
      // A spoken hyphen right before the name: the name began earlier ("jean trait d'union dupont
      // arobase …"); `neutralUnicodeEmails` reads the whole hyphenated name.
      if neutral, Self.startsAfterSpokenDash(m) { return nil }
      // "report.pdf at example dot com": a dotted name that ends in a file or domain suffix is a
      // name of a thing, not a mailbox.
      if nameLabels.count > 1,
        let last = nameLabels.last?.lowercased(), Self.dottedNameRefusedSuffixes.contains(last)
      {
        return nil
      }
      // #2781: on the English pair, a function word in the domain slot is prose, not a host.
      if atw == "at", allDots.allSatisfy({ $0.lowercased() == "dot" }),
        let first = domLabels.first?.lowercased(), Self.englishProseDomainWords.contains(first)
      {
        return nil
      }
      return writtenName + "@" + writtenDomain
    }
  }

  /// #3210: the last label of a dotted name that makes it a file or a domain, not a mailbox.
  static let dottedNameRefusedSuffixes: Set<String> = [
    "js", "ts", "py", "rb", "go", "rs", "md", "txt", "html", "css", "json", "swift", "app",
    "pdf", "doc", "docx", "xls", "xlsx", "csv", "png", "jpg", "zip",
    "com", "net", "org", "io", "ai", "dev", "co",
  ]

  /// Two independent passes over two different recognizer shapes for the same spoken
  /// URL (#2257, #2049/#2050 — Parakeet v3 sometimes leaves "dot"/"slash" as literal
  /// words and sometimes pre-joins the host into `word.tld` before ITN ever runs; which
  /// one happens is inconsistent even between near-identical dictations, so both entry
  /// points are needed). `emails(_:)` runs first, so any domain it already converted to
  /// `name@host.tld` is excluded here via a negative lookbehind on `@` — a trailing
  /// "slash word" after an email is NOT a URL path.
  // #2315: both ASR backends can transcribe a spoken "https" prefix as a lone letter
  // ("H slash slash example.com") instead of the word. Not recovered by
  // `precededByProtocolPrefix` below, since that guard only RECOGNIZES an existing "https"/
  // "http" prefix to refuse a bad partial match — it has nothing to say about a truncated one.
  // This runs BEFORE spokenPat/joinedPat so a corrected "https slash slash" prefix reaches
  // downstream (LLM polish) as clean, recognizable text instead of the garbled original.
  //
  // Scoped to exactly this one shape, not "any bare protocol connector with https missing" —
  // this repo's own oracle corpus (`parity.jsonl`) establishes a well-tested, DIFFERENT
  // producer for a dropped "https": the recognizer spells it out letter-by-letter
  // ("h t t p colon slash slash..."), which already carries its own oracle-verified handling
  // elsewhere in this file. A same-shaped "bare colon slash slash" normalizer here would have
  // no way to distinguish that established shape from a genuinely https-less utterance (the
  // spelled letters are separated by ordinary word-boundary whitespace, so a same-length
  // lookbehind for the contiguous word "http" cannot see them) — measured against the oracle,
  // it collided with 44 existing "h t t p colon slash slash" rows before this comment was
  // written narrower. A standalone "H"/"h" immediately followed by "slash slash" has no such
  // established alternate producer in the corpus, so it stays a safe, narrow fix.
  //
  // Cloud review (PR #2463), round 1: unanchored, this also rewrote ordinary technical
  // dictation with no URL intent at all ("the variable H slash slash is malformed" ->
  // "...https slash slash..."). A zero-width lookahead requiring what FOLLOWS to actually be
  // a host (spoken "host dot tld" or already-joined "host.tld") closed that specific case.
  //
  // Cloud review, round 2: the follows-a-host guard alone is insufficient — a constructed
  // sentence can put a REAL domain right after an unrelated "H" ("the variable H slash slash
  // example.com is malformed"), satisfying the lookahead while still meaning something else
  // entirely. The follows-a-host check answers "is what's AFTER this shaped like a URL"; it
  // has nothing to say about what PRECEDES it, which is exactly where the ambiguity lives — a
  // bare single letter is ONLY unambiguous as a truncated "https" at the very start of the
  // utterance, matching how a real truncated protocol prefix actually arrives (nothing spoken
  // before it), never buried mid-sentence after other words. Checked in the callback (this
  // file's established pattern for a preceding-context guard, see `isBareURLUtterance` below):
  // requiring nothing but whitespace before the match closes this round's case too, since
  // "the variable " precedes "H" there.
  private func normalizeGarbledHTTPSPrefix(_ t: String) -> String {
    let hostChain = #"(?:"# + Self.urlHostLabelPat + #"\.)*"# + Self.urlHostLabelPat
    let tldAlt = Self.lowerRiskURLTLDAlt + #"|"# + Self.commonWordURLTLDAlt
    let urlAhead =
      #"(?=\s+"# + hostChain + #"\s+dot\s+(?:"# + tldAlt + #")\b|\s+"# + hostChain
      + #"\.(?:"# + tldAlt + #")\b)"#
    return reSub(#"\b[Hh]\s+slash\s+slash\b"# + urlAhead, t) { m in
      let start = m.result.range.location
      guard
        start == 0
          || m.ns.substring(with: NSRange(location: 0, length: start))
            .trimmingCharacters(in: .whitespaces).isEmpty
      else { return nil }
      return "https slash slash"
    }
  }

  // #2315: the recognizer's own end-of-utterance period lands right after a bare spoken URL
  // ("https slash facebook dot com.") indistinguishable, at the ITN layer, from a real sentence
  // period on a URL that happens to end a real sentence ("I visited facebook.com."). And a
  // trailing "dot"/"dot." word can survive a conversion untouched, on either the spoken-word
  // ("facebook dot com dot.") or ASR-pre-joined ("www.facebook.com dot.") shape, because neither
  // existing pass ever inspects text after a match it already accepted.
  //
  // Both are handled by ONE optional trailer group appended to the end of each pattern below
  // (`(?<trailer>...)`), never a post-hoc window check: `reSub` only rewrites the exact matched
  // span and copies everything else through verbatim, so a trailing period or stray "dot" is
  // only actually CONSUMED if it is part of the match itself. The trailer only ever matches
  // right at true end-of-string, so a real following sentence or a genuine mid-utterance
  // continuation ("facebook.com dot five percent off") is never part of the match and is left
  // completely untouched.
  //
  // `trailerSuffix` turns whichever trailer this match captured into what to append: a stray
  // "dot"/"dot." is always the recognizer's own artifact (nobody ends a real sentence with the
  // literal word "dot"), so it always folds to a period. A literal "." only folds away when the
  // WHOLE utterance was nothing but the spoken URL (`isBareURLUtterance`) — otherwise it is a
  // real sentence period and is put back exactly as it was.
  //
  // `\s+` (not `\s*`) before the "dot" word (cloud review, PR #2463): a real trailing "dot"
  // is always a distinct spoken/ITN token, separated from the domain by whitespace — requiring
  // at least one space rules out this group ever splitting a glued, unrelated identifier like
  // "example.comdot" into a domain plus a bogus trailer. The bare-period alternative needs no
  // such guard: a literal "." is punctuation, not a word, so it never has this ambiguity.
  private static let urlTrailerPat = #"(?<trailer>\s+dot\.?\s*$|\.\s*$)?"#
  private func trailerSuffix(_ m: Match) -> String {
    guard let trailer = m.g("trailer"), !trailer.isEmpty else { return "" }
    if firstMatch(#"dot\.?\s*$"#, trailer) != nil { return "." }
    return isBareURLUtterance(m) ? "" : "."
  }

  // Whether the text BEFORE a match is nothing but whitespace and bare protocol-prefix words —
  // i.e. the entire utterance IS the spoken URL, so a trailing period is the recognizer's own
  // artifact rather than real sentence punctuation the user dictated around the address.
  private func isBareURLUtterance(_ m: Match) -> Bool {
    let start = m.result.range.location
    guard start > 0 else { return true }
    let lead = m.ns.substring(with: NSRange(location: 0, length: start))
    // #3210: `spokenProtocolPrefix` may already have written the scheme as "https://".
    return firstMatch(#"^\s*(?:https?://|(?:https?\s*:?\s*)?(?:slash\s*){0,2})$"#, lead) != nil
  }

  private func urls(_ t: String) -> String {
    let t = spokenProtocolPrefix(normalizeGarbledHTTPSPrefix(t))
    func withPath(_ base: String, _ path: String?) -> String {
      var s = base
      if let path, !path.isEmpty {
        for seg in allMatches(#"slash\s+("# + Self.urlPathSegmentPat + #")"#, path) {
          s += "/" + seg
        }
      }
      return s
    }

    // Guards checked in the CALLBACK, not the regex (local Codex review, confirming
    // round): a partial conversion is worse than none — it looks broken rather than
    // merely unconverted — but a lookbehind/lookahead expressing that is evaluated at
    // every position the regex ATTEMPTS a match, not just where one succeeds, and
    // measured 189ms on a 50k-char no-URL dictation (vs ~95ms without). A callback
    // check runs once per ACTUAL match, which is rare in ordinary prose by construction.
    // Un-owned protocol/query syntax stay explicit non-goals (see the plan) — these
    // guards exist only to refuse the match, never to add protocol/query support.
    func precededByProtocolPrefix(_ m: Match) -> Bool {
      let start = m.result.range.location
      guard start > 0 else { return false }
      let windowLen = min(start, 30)
      let window = m.ns.substring(with: NSRange(location: start - windowLen, length: windowLen))
      // "colon slash slash" immediately before the match is a spoken protocol prefix
      // ("https colon slash slash example.com..."); converting only the host/path and
      // leaving the protocol as dangling literal words is worse than not converting.
      // Also matches an already-materialized ":" (local Codex review, round 14): the
      // recognizer can insert real punctuation on its own, independent of the
      // spokenPunctuation feature — "https: slash slash example.com..." is the same
      // incomplete-protocol shape wearing the symbol instead of the word.
      return firstMatch(#"(?:colon|:)\s{0,4}slash\s{0,4}slash\s{0,4}$"#, window) != nil
    }
    func precededByUnresolvedConnector(_ m: Match) -> Bool {
      let start = m.result.range.location
      guard start > 0 else { return false }
      let windowLen = min(start, 20)
      let window = m.ns.substring(with: NSRange(location: start - windowLen, length: windowLen))
      // "www dot example.com slash docs" (the "www" prefix stayed spoken while the
      // recognizer joined "example.com") or "my dash site.com slash docs" (the same
      // shape "dash" support couldn't fix in the spoken pass — see the TLD note above —
      // arriving here instead): converting only the joined suffix leaves the unresolved
      // prefix as dangling literal words, which is the same "worse than unconverted"
      // shape the other guards exist for. The bare symbol alternative (tight, no
      // whitespace) covers the recognizer materializing it directly — "sub.example dot
      // com" isn't the only mixed shape; ".example dot com" (a stray leading dot) is
      // the same idea one character over.
      return firstMatch(
        #"(?:\b(?:"# + Self.urlSyntaxConnectorWordsAlt + #")\s{1,4}|[._:?=&%~#-])$"#, window
      ) != nil
    }
    func followedByUnsupportedContinuation(_ m: Match) -> Bool {
      let end = m.result.range.location + m.result.range.length
      let remaining = m.ns.length - end
      guard remaining > 0 else { return false }
      let windowLen = min(remaining, 20)
      let window = m.ns.substring(with: NSRange(location: end, length: windowLen))
      // "example.com slash docs dot html" or "...slash user underscore settings" (or a
      // dangling "example.com slash docs slash" with nothing after the final slash):
      // the path match stops at the first unsupported segment, and converting only the
      // prefix it did match produces the same half-formed shape the protocol/query
      // guards exist for.
      //
      // Deliberately WORD-ONLY, not tight-symbol (round 14 added a tight-symbol form,
      // round 16 found it regressed the opposite direction): an already-materialized
      // "?" or ":" immediately after a path is far more often ordinary SENTENCE
      // punctuation ("did you check example.com/docs?") than a real query continuation
      // — round 14's own motivating case needed "?" to be followed by more lowercase
      // query text to distinguish the two, which the "." exclusion added the same round
      // already showed is the harder-to-get-right side of this trade. A spoken WORD
      // form ("question mark", "colon") is a much less ambiguous signal of genuine
      // intent than the recognizer's own auto-inserted terminal punctuation, so it
      // stays; the tight-symbol form does not.
      return firstMatch(
        #"^\s+(?:"# + Self.urlSyntaxConnectorWordsAlt + #")\b"#, window
      ) != nil
    }
    // A single "@" is the fixed-length exclusion already baked into both patterns
    // below via `(?<![@a-z0-9.-])`; this handles the recognizer emitting it with
    // surrounding whitespace ("alice @ example.com slash unsubscribe") instead of
    // tight against the domain.
    func precededBySpacedAtSign(_ m: Match) -> Bool {
      let start = m.result.range.location
      guard start > 0 else { return false }
      let windowLen = min(start, 6)
      let window = m.ns.substring(with: NSRange(location: start - windowLen, length: windowLen))
      return firstMatch(#"@\s{1,4}$"#, window) != nil
    }

    // Pass 1: recognizer left "dot"/"slash" as literal spoken words, but MAY have
    // pre-joined a leading subdomain prefix onto the host ("www.example dot com" —
    // the same recognizer inconsistency pass 2 exists for). The host captures that
    // whole optional prefix chain, matched from its true start, so the exclusion
    // lookbehind only needs to check ONE fixed position — mirroring pass 2 exactly.
    // Excluding "@"/"."/another host char there closes the mixed-email case
    // ("alice@sub.example dot ai slash unsubscribe" has no valid start position: "sub"
    // is preceded by "@", "example" by "."), while still matching a legitimate
    // pre-joined URL prefix like "www." (preceded only by whitespace).
    // `ai`/`app`/`xyz` are deliberately absent here (unlike the joined-host pass below):
    // a required path does NOT disambiguate them from ordinary technical notation —
    // "look inside the dot app slash Contents slash MacOS folder" and "plot the X dot
    // XYZ slash Y coordinates" both have a spoken "dot <TLD>" AND a following "slash
    // word" without being URLs at all. The recognizer already having committed to a
    // literal "." (the joined-host pass's trigger) is independent, stronger evidence of
    // domain intent that a path alone is not.
    //
    // #3210: host labels may also be joined by a SPOKEN "dot" ("www dot example dot com",
    // "docs dot example dot com"). Before, only the last "dot" was read, and the guard below
    // then refused the whole match because a "dot" stood before it, so every subdomain, "www"
    // and "co dot uk" address stayed spoken. A host of two or more labels may end in a country
    // code as well (`emailTLDAlt`): the extra labels are the evidence a lone "X dot de" lacks.
    let spokenPat =
      #"(?<![@a-z0-9.-])\b(?<host>"# + Self.urlHostLabelPat + #"(?:(?:\.|\s+dot\s+)"#
      + Self.urlHostLabelPat + #")*)\s+dot\s+(?<tld>"# + Self.lowerRiskURLTLDAlt + "|"
      + Self.emailTLDAlt + #")\b"#
      + #"(?<path>(?:\s+slash\s+"# + Self.urlPathSegmentPat + #")*)"# + Self.urlTrailerPat
    var result = reSub(spokenPat, t) { m in
      // followedByUnsupportedContinuation only applies once a path is actually being
      // converted: with an EMPTY path (this pass's is optional, `*`), the host.tld
      // conversion is already complete, so a word immediately after is unrelated
      // surrounding prose, not a truncated path — checking it here regressed the
      // pre-existing "h t t p colon slash slash w w w dot ... n e w s dot com dot s m"
      // shape, where "s.com" converts and "dot s m" that follows is unconnected text.
      let hasPath = !(m.g("path") ?? "").isEmpty
      var labels = splitOnPattern(m.g("host") ?? "", #"\.|\s+dot\s+"#)
      let tld = m.g("tld") ?? ""
      guard labels.count > 1 || firstMatch(#"^(?:"# + Self.lowerRiskURLTLDAlt + #")$"#, tld) != nil
      else { return nil }
      // #3210: Parakeet hears a spoken "w w w" as one "W" (founder log, twice). A lone "w"
      // leading a host of two or more labels is read as that "www". Accepted cost: a real
      // one-letter subdomain ("w.example.com") dictated this way becomes "www.example.com".
      if labels.count > 1, labels[0].lowercased() == "w" { labels[0] = "www" }
      // A host that goes on past its ending ("docs dot example dot com dot xyz") is refused
      // whole when it has 2+ labels, or when an at-word stands before it (the domain of an
      // address `emails` just refused for the same reason). Any other single-label host keeps its
      // #2257 behaviour, which the spelled-URL oracle rows pin ("… n e w s dot com dot s m" →
      // "… n e w s.com dot s m").
      if hasFurtherSpokenLabel(m) {
        let lead = min(m.result.range.location, 24)
        let before = m.ns.substring(
          with: NSRange(location: m.result.range.location - lead, length: lead))
        let afterAtWord =
          firstMatch(#"(?:^|\s)(?:"# + Self.addressAtAlt + #")\s+$"#, before) != nil
        if labels.count > 1 || afterAtWord { return nil }
      }
      let host = labels.joined(separator: ".")
      guard
        !precededByProtocolPrefix(m), !precededByUnresolvedConnector(m),
        !precededBySpacedAtSign(m),
        // #3210: a multi-label host is new here, so it also refuses URL syntax it cannot finish
        // ("docs dot example dot com question mark page"); a bare single-label host keeps the
        // #2257 reading below.
        !((hasPath || labels.count > 1) && followedByUnsupportedContinuation(m)),
        // #2781: "the score was one dot me nothing" is prose; a single-label host that is an
        // English function word is refused here as `emails` refuses it in the domain slot.
        // One-letter hosts are exempt: a spelled-out URL ends in a single letter before "dot"
        // ("a l l a f r i c a dot com" → `a l l a f r i c a.com`, parity holdout, gtn), and the
        // article "a" is the only one-letter entry on the list. Residual: "he laughed at a dot
        // me" is refused by `emails` and then converts here to `a.me`.
        !(labels.count == 1 && host.count > 1
          && Self.englishProseDomainWords.contains(host.lowercased()))
      else { return nil }
      return withPath("\(host).\(tld)", m.g("path")) + trailerSuffix(m)
    }

    // Pass 2: recognizer already pre-joined the host into `word.tld`; only a trailing
    // "slash word" is still spoken and needs converting. Requires >=1 path segment so a
    // bare already-correct "example.com" mid-sentence is left untouched.
    let joinedPat =
      // Matches the WHOLE dotted host chain (any subdomain labels + the final label) from
      // its true start, so a single fixed-length negative lookbehind is enough to exclude
      // an email — a variable-length lookbehind evaluated at every word boundary measured
      // 397ms on a 50k-char no-URL dictation (vs 76ms before this change); this form
      // measured 81ms, back near baseline. An email with a subdomain
      // ("alice@sub.example.com") has no valid start position for this match: every label
      // boundary inside it is preceded by "@" or ".", both excluded.
      //
      // A second exclusion — not preceded by a spoken "at " — matches an existing
      // precedent rather than inventing a new one: emails(_:) ALREADY treats any
      // "word at word dot tld" as an email unconditionally, whether or not that's what
      // the speaker meant ("check the report at example dot com slash budget" already
      // becomes "report@example.com slash budget", pre-#2257, unrelated TLD). When the
      // recognizer instead pre-joins that same domain into a literal ".", the "at" word
      // survives as ordinary text and this pass must not treat it differently — otherwise
      // "bob at example.com slash unsubscribe" becomes "bob at example.com/unsubscribe"
      // where the spoken-word form of the identical phrase would have kept it an email.
      // `\s{1,4}` (bounded, not `\s+`) keeps this a cheap lookbehind — repeated whitespace
      // reaching here is already rare since FillerRemovalStep collapses `\s{2,}` earlier
      // in the pipeline whenever filler removal is on (its default), but a bounded check
      // covers a user who has turned that off at negligible extra cost.
      //
      // The "at " exclusion applies ONLY to lowerRiskURLTLDAlt, not to ai/app/xyz: those
      // three are deliberately absent from emailTLDAlt entirely (see above), so "at
      // <domain>.(ai|app|xyz)" can never be misread as an email in the first place —
      // excluding it here would just leave a real URL unconverted for no reason
      // ("find it at docs.xyz slash page" must still become "find it at docs.xyz/page").
      #"(?<![@a-z0-9.-])(?:(?<!\bat\s{1,4})(?<domain>(?:"# + Self.urlHostLabelPat + #"\.)*"#
      + Self.urlHostLabelPat + #"\.(?:"# + Self.lowerRiskURLTLDAlt + #"))"#
      + #"|(?<domain2>(?:"# + Self.urlHostLabelPat + #"\.)*"# + Self.urlHostLabelPat
      + #"\.(?:"# + Self.commonWordURLTLDAlt + #")))"#
      + #"(?<path>(?:\s+slash\s+"# + Self.urlPathSegmentPat + #")+)"# + Self.urlTrailerPat
    result = reSub(joinedPat, result) { m in
      guard
        !precededByProtocolPrefix(m), !precededByUnresolvedConnector(m),
        !precededBySpacedAtSign(m), !followedByUnsupportedContinuation(m)
      else { return nil }
      let domain = m.g("domain") ?? m.g("domain2") ?? ""
      return withPath(domain, m.g("path")) + trailerSuffix(m)
    }

    // Pass 3 (#2315): a bare, already-correct `host.tld` with NO path — deliberately outside
    // joinedPat's scope above, since that pattern requires >=1 path segment precisely so an
    // ordinary mid-sentence "example.com" is left untouched — immediately followed by a stray
    // trailing "dot"/"dot." WORD and nothing else before end-of-string. Never touches the
    // domain itself, only strips what the recognizer glued on after it.
    //
    // WORD-ONLY trailer, deliberately narrower than `Self.urlTrailerPat` (no bare "."
    // alternative): passes 1/2 above already run this SAME text and, via their own trailer
    // group, correctly decide whether a literal "." they matched should stay or go — a bare
    // "." is real, ordinary sentence punctuation on an ALREADY-CORRECT domain (nothing to
    // fix), never an artifact this pass exists to clean up. Matching it too would re-scan
    // pass 1/2's OWN just-emitted period on their own output and re-run the bare-utterance
    // check a second time with a different lead context, silently overturning their decision
    // — measured: "facebook dot com dot" correctly became "facebook.com." in pass 1, then
    // this pass matched the trailing "." it had just added and stripped it right back off.
    //
    // `\s+` (not `\s*`, cloud review PR #2463): without a required space, the TLD alternation
    // has no trailing `\b` of its own, so this could split a glued, unrelated identifier like
    // "example.comdot" into a domain plus a bogus trailer — a real trailing "dot" word is
    // always separated from the domain by whitespace, so requiring one costs nothing genuine.
    let bareTrailerPat =
      #"(?<![@a-z0-9.-])\b(?<domain>(?:"# + Self.urlHostLabelPat + #"\.)*"# + Self.urlHostLabelPat
      + #"\.(?:"# + Self.lowerRiskURLTLDAlt + #"|"# + Self.commonWordURLTLDAlt + #"))"#
      + #"(?<trailer>\s+dot\.?\s*$)"#
    result = reSub(bareTrailerPat, result) { m in
      guard
        !precededByProtocolPrefix(m), !precededByUnresolvedConnector(m), !precededBySpacedAtSign(m)
      else { return nil }
      return (m.g("domain") ?? "") + trailerSuffix(m)
    }

    return result
  }

  private func decimals(_ t0: String) -> String {
    var t = t0
    let sep = #"(?:point|dot)"#  // 'dot' accepted alongside 'point' (spoken versions / measures)
    let endB = #"(?=[\s.,;:!?)\]”"']|$)"#
    func digsOf(_ s: String) -> String {
      Self.splitWords(s.lowercased()).compactMap { Self.units[$0].map { String($0) } }.joined()
    }
    let pat =
      #"\s(?<w>"# + Self.numberRun(Self.numtokNoAnd) + #")\s+"# + sep + #"\s+"#
      + #"(?<d>(?:"# + Self.digitWordAlt + #")(?:\s+(?:"# + Self.digitWordAlt + #"))*)"#
      + #"(?:\s+(?<scale>million|billion|thousand))?"# + endB
    t = reSub(pat, t) { m in
      // 'point'/'dot' anchors numeric intent, so lowercasing the captured amount is corruption-safe.
      let wholeWords = Self.splitWords((m.g("w") ?? "").lowercased())
      // The whole part is a cardinal ("twenty five") OR a digit STRING read out one digit at a
      // time ("two four oh seven", "one two"). `wordsToInt` refuses the second shape (a unit after
      // a unit, and `oh`), and the earliest match holds the WHOLE run, so refusing it here handed
      // the run to later, shorter matches: "two four oh seven point one two three" became
      // "7.123" beside a separate "2407", pasted as 24070.123 (#2874). Read a digit string the
      // way the digit-read pass does; a lone "oh" is never a string (two words minimum), so
      // "oh point five is fine" stays prose.
      guard
        let whole = Self.wordsToInt(wholeWords).map(String.init) ?? Self.digitString(wholeWords)
      else {
        return nil
      }
      let digs = digsOf(m.g("d") ?? "")
      let scale = (m.g("scale") ?? "").trimmingCharacters(in: .whitespaces).lowercased()
      if !scale.isEmpty, let sv = Self.scales[scale] {
        // Scaled in DECIMAL, never through a Double: a digit string has no length cap, and a
        // Double past 2^53 hands back digits that were not spoken (three review rounds, PR
        // #2948, each a new value of the same class). Nil when the product does not fit an Int;
        // the match is then left as spoken.
        guard let scaled = Self.scaleDecimal(whole: whole, fraction: digs, by: sv) else {
          return nil
        }
        return " \(comma(scaled)) "
      }
      return " \(whole).\(digs) "
    }
    // leading decimal (no integer word): 'negative point five'->'-0.5', 'point three zero one'
    // ->'0.301'. Fired only when unambiguous (sign word present, or >=3 fractional digits) so the
    // everyday noun 'point' ('at this point one thing') is safe.
    // LEADING decimal uses 'point' ONLY (never 'dot'): a leading 'dot N' is almost always a spoken
    // dotted identifier / IP segment, not a decimal, so converting it would corrupt the address.
    // (The main path keeps 'dot' — its required whole-number part disambiguates 'two dot oh'->2.0.)
    let leadPat =
      #"\s(?<sg>negative\s+|minus\s+)?point\s+(?<d>(?:"# + Self.digitWordAlt
      + #")(?:\s+(?:"# + Self.digitWordAlt + #"))*)"# + endB
    t = reSub(leadPat, t) { m in
      let sign = (m.g("sg") ?? "").trimmingCharacters(in: .whitespaces)
      let digs = digsOf(m.g("d") ?? "")
      if sign.isEmpty && digs.count < 3 { return nil }
      // "negative" is written for "negative" or "minus", with the speaker's capitals (#5617).
      let word =
        sign == sign.uppercased()
        ? "NEGATIVE" : sign.first?.isUppercase == true ? "Negative" : "negative"
      return " \(sign.isEmpty ? "" : word + " ")0.\(digs) "
    }
    return t
  }

  // MARK: - Currency / percent

  private func moneyPct(_ t0: String) -> String {
    var t = t0
    // trailing boundary is a LOOKAHEAD (whitespace OR sentence punctuation OR end), not a consumed
    // space — otherwise a sentence-final "...dollars." / "...percent." never fires. "per cent"
    // (two words) is accepted alongside "percent".
    let endB = #"(?=[\s.,;:!?)\]”"']|$)"#
    let curPat =
      #"\s((?<d>"# + Self.numberRun(Self.numtokNoAnd) + #")\s+dollars?"#
      + #"(?:\s+and\s+(?<c>(?:"# + Self.numtok + #")(?:\s+(?:"# + Self.numtok
      + #"))*)\s+cents?)?)"# + endB
    // 'dollars'/'cents'/'percent' anchor numeric intent, so lowercasing the captured amount is
    // corruption-safe: a capitalized sentence-initial 'Twenty dollars'/'Twenty percent' is a number,
    // never prose. (Bare cardinals stay case-sensitive — see the cardinal pass above.)
    t = reSub(curPat, t) { m in
      guard let d = Self.wordsToInt(Self.splitWords((m.g("d") ?? "").lowercased())) else {
        return nil
      }
      if let cRaw = m.g("c"), let c = Self.wordsToInt(Self.splitWords(cRaw.lowercased())) {
        return " $\(comma(d)).\(pad2(c)) "
      }
      return " $\(comma(d)) "
    }
    let centsPat =
      #"\s((?<c>"# + Self.numberRun(Self.numtokNoAnd) + #")\s+cents?)"# + endB
    t = reSub(centsPat, t) { m in
      guard let c = Self.wordsToInt(Self.splitWords((m.g("c") ?? "").lowercased())) else {
        return nil
      }
      return " $\(String(format: "%.2f", Double(c) / 100.0)) "
    }
    let pctPat =
      #"\s("# + Self.numberRun(Self.numtokNoAnd) + #")\s+(?:percent|per\s+cent)"# + endB
    t = reSub(pctPat, t) { m in
      guard let n = Self.wordsToInt(Self.splitWords((m.g(1) ?? "").lowercased())) else {
        return nil
      }
      return " \(n)% "
    }
    return t
  }

  // MARK: - Years

  // MARK: - #2496 alphanumeric list markers

  /// The whitespace-separated token immediately preceding `start`, with its start offset.
  ///
  /// Adjacency is whitespace-only on purpose: punctuation BREAKS the chain, so
  /// "P one, then two B" is two independent markers rather than an alternating run.
  /// Returns "" when the preceding character is not a space/tab, when there is no preceding
  /// token, or when that token carries anything but ASCII letters.
  /// The token with attached punctuation stripped from BOTH ends, or "" if what remains is not
  /// pure ASCII letters.
  ///
  /// Attached punctuation hiding a token from a check is ONE class, and it surfaced twice:
  /// trailing punctuation defeated the title-case guard ("Day's"), and a LEADING opening
  /// delimiter defeated the run walk, so `He said, "P one Q two"` paired the wrong tokens and
  /// produced `"P 1Q two"` (Codex diff review r6 and r9). Asked in the closed direction — keep
  /// only what is letters — rather than listing which delimiters count.
  ///
  /// Stripping can only make a run LONGER, which can only turn an even run odd and refuse; it
  /// cannot invent a conversion. MEASURED, and it is not free — an earlier version of this
  /// comment claimed "identical", which was wrong. On the founder's 38,113 real texts, converted
  /// utterances go 99 → 97. Both losses are correct refusals: "P one Q two R," is an odd run with
  /// a dangling R, and a garbled priorities dictation ("P0, P1 zero, P one, P two…") gains a
  /// dangling "zero" once the comma stops hiding it, which costs four tags the speaker did want.
  /// Stripping only LEADING openers would keep those four, but it mis-pairs a bracketed list —
  /// "(one B two C)" comes back "(one B 2C)" — and a wrong glue is worse than a missed one, so
  /// both ends is the deliberate choice.
  static func tokenCore(_ tok: String) -> String {
    let core = tok.trimmingCharacters(in: tokenStripSet)
    return isASCIILetters(core) ? core : ""
  }

  static let tokenStripSet = CharacterSet(
    charactersIn:
      "\"'\u{201C}\u{201D}\u{2018}\u{2019}([{<\u{00AB})]}>\u{00BB}.,;:!?-\u{2014}\u{2013}*\u{2022}")

  /// Sentinel for "there IS a neighbour but it cannot be classified" — distinct from "no
  /// neighbour". Collapsing those two is what produced the bug: the walk helpers answered "" for
  /// both, and the caller read both as a clean run boundary. So `one B/two C` — where "B/" is
  /// glued to "two" with no space — looked like a run that simply started at "two", and the
  /// second marker converted alone: `one B/2C`. Same for `P one/Q two` → `P one/Q2` (cloud
  /// review r1). Closed test, no separator list: look at the glued characters between us and the
  /// nearest whitespace. Only strippable punctuation means there genuinely is no neighbour —
  /// that is `(one B two C)`, which must still convert. A letter or digit means something is
  /// glued to this match and the run cannot be read, so refuse.
  /// Put every register-preserved span back in ONE left-to-right pass (#2759).
  ///
  /// The sentinel is `\u{0}<index>\u{0}`, minted by `normalize`'s `protect` closures. The
  /// previous shape was one `replacingOccurrences` per span, a full scan and copy of the text
  /// for each idiom the take contains, so a take that repeats "quarter past four" paid
  /// O(text x spans) inside the same 0.5 s budget #2758 already had to defend. One regex pass
  /// visits each character once whatever the span count.
  ///
  /// Same result as the loop by construction: a span's text comes from the ORIGINAL take,
  /// where `\w+` and the idiom literals cannot match across a NUL, so no restored span can
  /// itself contain a sentinel for the loop to have found on a later iteration. An index the
  /// take carries by accident that names no span (`\u{0}9\u{0}` with two spans) is left as
  /// it was, which is also what the loop did. `InverseTextNormalizerSpanRestoreTests` pins both.
  static func restoreProtectedSpans(_ text: String, _ protected: [String]) -> String {
    guard !protected.isEmpty else { return text }
    return reSub("\u{0}([0-9]+)\u{0}", text, caseInsensitive: false) { m in
      guard let digits = m.g(1), let index = Int(digits), protected.indices.contains(index)
      else { return nil }
      return protected[index].trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  /// Whether a character is a line break: the Unicode line terminators, the same set
  /// `lineTerminatorSet` names.
  static func isLineBreak(_ unit: unichar) -> Bool {
    guard let scalar = Unicode.Scalar(unit) else { return false }
    return lineTerminatorSet.contains(scalar)
  }

  static let unreadableToken = "\u{0}unreadable"

  /// The Unicode White_Space property, written out so the Python oracle carries the SAME literal
  /// and the two cannot drift. Whitespace is never part of a token, so an adjacent whitespace
  /// character means there is nothing glued to us — a clean run boundary — even for the kinds the
  /// walk does not cross. The walk crosses only space and tab on purpose (the marker patterns are
  /// horizontal-whitespace-only via numwordRunH, so a marker never spans lines), and a newline
  /// therefore STOPS the walk rather than making the run unreadable. Cloud review r2 caught the
  /// difference: without this, `Tasks:\nP one is urgent` refused, because the newline entered the
  /// glued branch and no newline appears in tokenStripSet.
  static let whitespaceSet = CharacterSet(
    charactersIn:
      "\t\n\u{000B}\u{000C}\r \u{0085}\u{00A0}\u{1680}"
      + "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}"
      + "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")

  /// Unicode's line terminators — also a closed external set, not a list of ours. Everything the
  /// White_Space property contains that is NOT one of these is horizontal, so the third question
  /// this pass asks ("is this a gap WITHIN a line") is DERIVED rather than written out. Three
  /// closed questions, no hand-made character lists:
  ///
  /// - is it whitespace        → `whitespaceSet`          (token boundaries, end of a marker)
  /// - is it a line terminator → `lineTerminatorSet`      (never crossed; a new line starts here)
  /// - is it horizontal space  → `horizontalWhitespaceSet` (crossed to reach the next token)
  ///
  /// The two regex patterns keep a literal `[ \t]` instead. Widening them would change what
  /// MATCHES rather than how a match is judged, and the failure direction there is a MISS
  /// (`one\u{00A0}B` simply does not match), which this design accepts.
  static let lineTerminatorSet =
    CharacterSet(charactersIn: "\n\u{000B}\u{000C}\r\u{0085}\u{2028}\u{2029}")

  static let horizontalWhitespaceSet = whitespaceSet.subtracting(lineTerminatorSet)

  static func isWhitespace(_ u: unichar) -> Bool {
    guard let scalar = Unicode.Scalar(u) else { return false }
    return whitespaceSet.contains(scalar)
  }

  static func isHorizontalWhitespace(_ u: unichar) -> Bool {
    guard let scalar = Unicode.Scalar(u) else { return false }
    return horizontalWhitespaceSet.contains(scalar)
  }

  // MARK: - Bounded neighbour reads (Sentry `inverse_normalization_timeout`)
  //
  // A callback that asks "what follows this match" by taking `ns.substring(from: end)` copies
  // — and `splitWords` then tokenizes — EVERY remaining character of the transcript. The
  // cardinal pass fires once per number-word run, so that is O(text) work per match and
  // O(text x matches) per call: quadratic in a long numeric dictation, which is how a pure-CPU
  // regex chain that is milliseconds on a sentence reaches the step's 0.5s `withDeadline` and
  // reports `inverse_normalization_timeout`. The two helpers below answer the same questions by
  // SCANNING utf-16 units to a token boundary and materializing only that, so the cost is the
  // length of the neighbouring tokens rather than the length of the rest of the take.
  //
  // The scan walks utf-16 units against `isWhitespace` (`whitespaceSet`, the Unicode White_Space
  // property). THAT IS NOT THE SAME BOUNDARY `splitWords` USES, and assuming it was is what an
  // earlier draft of these helpers got wrong: `splitWords` asks `Character.isWhitespace`, which
  // classifies a whole GRAPHEME CLUSTER by its FIRST scalar. A combining mark after a space joins
  // the space's cluster, so Swift calls the pair whitespace while a scalar scan calls the mark a
  // token of its own. Measured: on `"it covers two \u{0301} square miles"` the whole tail splits
  // to `["square", "miles"]` and a two-token scalar window yields only `["square"]`, so the
  // cardinal pass stopped seeing the unit noun and left "two" spelled.
  //
  // So the scan PROPOSES and `splitWords` DISPOSES: each helper grows its window by scalar-token
  // steps and hands the candidate back to `splitWords` itself, stopping only once `splitWords`
  // reports enough complete tokens. Whatever the scan miscounts on the way, the tokens the caller
  // actually reads are the ones the whole text would have given. Surrogates are not whitespace
  // under either rule, so a cut can never land inside a pair.
  //
  // `neighbourScanCap` bounds the growth, and hitting it returns `nil` rather than a short window.
  // A short window is NOT the safe answer, because these guards are mostly PROTECTIONS: the
  // all-caps title guard declines when the previous token is all-caps, and the brand guard
  // declines when the next token is capitalized. Hand either of them an empty neighbour and the
  // protection simply does not fire, so a capped read CONVERTS what the whole text preserved —
  // measured on a lead of 33 combining marks, where "NASA … TWELVE times" turned into "12" and
  // "Twenty … Niners" into "20". `nil` means "I could not see the neighbour", every caller
  // declines on it, and the number stays spelled, which is the direction `runIsCleanlyPaired`'s
  // walk ceiling already fails in.
  //
  // One shape stays linear in the take and cannot be helped here: text with no whitespace at all
  // ("twenty/twenty/twenty/…") is ONE token, so the window is the rest of the take. Speech
  // arrives with spaces; this is a property of the input, not of the window.
  static let neighbourScanCap = 32

  /// The text from `end` through the end of its THIRD `splitWords` token — the window every
  /// "what follows this match" reader in this file stays inside.
  ///
  /// TWO tokens are what a caller reads: the cardinal pass reads `toksAfter[1]` for a unit with a
  /// modifier ("two square miles") and for an age period ("two years old"). The window carries a
  /// third so those two are each closed inside it; see the note above. Leading whitespace is
  /// preserved so an anchored `^\s+...` probe and a `.first == "-"` glue test read exactly what
  /// they read on the full tail.
  ///
  /// Ending on a `splitWords` boundary cannot change an answer: a reader that wants token 1 or 2
  /// gets it whole, `count >= 2` is decided identically, and a `\b` closing an anchored probe
  /// inside token 1 sees the same following character (the boundary that ended the token) as it
  /// would in the full text. There is no character cap — a cap could cut a token in half and
  /// change what `clean` compares against, and a token is short in real dictation.
  static func tailWindow(_ ns: NSString, _ end: Int) -> String? {
    let n = ns.length
    guard end < n else { return "" }
    var i = end
    var scanned = 0
    while i < n, scanned < neighbourScanCap {
      while i < n, isWhitespace(ns.character(at: i)) { i += 1 }
      guard i < n else { break }
      while i < n, !isWhitespace(ns.character(at: i)) { i += 1 }
      scanned += 1
      // THREE, so the two the callers read are each closed by a whitespace run INSIDE the window.
      // Stopping at two would leave token 2 ending on the window edge, and a cluster that Swift
      // continues across that edge (a Prepend scalar before the space the scan stopped on) would
      // hand the caller a token the whole text does not have.
      guard scanned >= 3,
        Self.splitWords(ns.substring(with: NSRange(location: end, length: i - end))).count >= 3
      else { continue }
      break
    }
    let window = ns.substring(with: NSRange(location: end, length: i - end))
    // `i == n` means the scan ran out of TEXT, not out of budget: the window is the whole tail and
    // is complete however few tokens it holds. Anything else that stopped short of three tokens
    // stopped on the cap, and cannot answer what the caller is about to ask.
    guard i == n || Self.splitWords(window).count >= 3 else { return nil }
    return window
  }

  /// The last `splitWords` token before `start`, plus whether NOTHING but whitespace precedes it —
  /// the two things a "what came before this match" reader in this file asks.
  ///
  /// `token` is `splitWords(everythingBefore).last ?? ""`, and `headIsBlank` is what
  /// `everythingBefore` trimmed of trailing whitespace answers to `isEmpty` (the two agree:
  /// trimming trailing whitespace empties a head exactly when it holds no token). When
  /// `headIsBlank` is false the token is non-empty and its LAST character is the last character
  /// of that trimmed head, which is the sentence-boundary sentinel the cardinal pass tests.
  static func lastTokenBefore(_ ns: NSString, _ start: Int) -> (token: String, headIsBlank: Bool)? {
    var q = start
    var scanned = 0
    while q > 0, scanned < neighbourScanCap {
      while q > 0, isWhitespace(ns.character(at: q - 1)) { q -= 1 }
      guard q > 0 else { break }
      while q > 0, !isWhitespace(ns.character(at: q - 1)) { q -= 1 }
      scanned += 1
      // TWO. The last token is already closed on its right by `start`, so one complete token in
      // front of it is what puts its LEFT boundary inside the window.
      guard scanned >= 2,
        Self.splitWords(ns.substring(with: NSRange(location: q, length: start - q))).count >= 2
      else { continue }
      break
    }
    let head = ns.substring(with: NSRange(location: q, length: start - q))
    let tokens = Self.splitWords(head)
    // `q == 0` means the scan ran out of TEXT: the window IS the whole head. Otherwise a window
    // holding fewer than two tokens stopped on the cap, and its last token may be cut by the
    // window's own left edge rather than by real whitespace.
    guard q == 0 || tokens.count >= 2 else { return nil }
    // `splitWords(head).last` and "the head trimmed of trailing whitespace is empty" are the two
    // questions the whole-head read answered, and asking `splitWords` for BOTH is what keeps the
    // pair consistent: a non-empty token is returned only when `splitWords` found one, so
    // `headIsBlank == false` always carries a token whose `.last` exists.
    if let last = tokens.last, !last.isEmpty { return (last, false) }
    return ("", true)
  }

  static func gluedRunIsOnlyPunctuation(_ ns: NSString, _ from: Int, _ to: Int) -> Bool {
    guard from < to else { return true }
    let glued = ns.substring(with: NSRange(location: from, length: to - from))
    return glued.unicodeScalars.allSatisfy { tokenStripSet.contains($0) }
  }

  static func adjacentTokenBefore(_ ns: NSString, _ start: Int) -> (String, Int) {
    guard start > 0 else { return ("", start) }
    if !isHorizontalWhitespace(ns.character(at: start - 1)) {
      // Whitespace we do not cross (a line terminator) is still a clean run boundary: nothing is
      // glued to us. Otherwise something IS glued — only-punctuation still means no neighbour, and
      // anything else is a neighbour we cannot read, which must not be half-converted.
      if isWhitespace(ns.character(at: start - 1)) { return ("", start) }
      var k = start
      while k > 0, !isWhitespace(ns.character(at: k - 1)) { k -= 1 }
      return gluedRunIsOnlyPunctuation(ns, k, start) ? ("", start) : (unreadableToken, start)
    }
    var i = start - 1
    while i > 0, isHorizontalWhitespace(ns.character(at: i - 1)) { i -= 1 }
    var j = i
    while j > 0, !isWhitespace(ns.character(at: j - 1)) { j -= 1 }
    let core = tokenCore(ns.substring(with: NSRange(location: j, length: i - j)))
    return core.isEmpty ? ("", start) : (core, j)
  }

  /// The whitespace-separated token immediately following `end`, with its end offset.
  /// Same punctuation-breaks-the-chain rule as `adjacentTokenBefore`.
  static func adjacentTokenAfter(_ ns: NSString, _ end: Int) -> (String, Int) {
    let n = ns.length
    guard end < n else { return ("", end) }
    if !isHorizontalWhitespace(ns.character(at: end)) {
      if isWhitespace(ns.character(at: end)) { return ("", end) }
      var k = end
      while k < n, !isWhitespace(ns.character(at: k)) { k += 1 }
      return gluedRunIsOnlyPunctuation(ns, end, k) ? ("", end) : (unreadableToken, end)
    }
    var i = end
    while i < n, isHorizontalWhitespace(ns.character(at: i)) { i += 1 }
    var j = i
    while j < n, !isWhitespace(ns.character(at: j)) { j += 1 }
    let core = tokenCore(ns.substring(with: NSRange(location: i, length: j - i)))
    return core.isEmpty ? ("", end) : (core, j)
  }

  static func isASCIILetters(_ s: String) -> Bool {
    !s.isEmpty && s.allSatisfy { ("a"..."z").contains($0) || ("A"..."Z").contains($0) }
  }

  /// Shared rule 1: convert an UPPERCASE marker letter, never "I", never lowercase.
  ///
  /// The case is the SHIPPED ASR's own article-versus-tag decision, recorded as
  /// capitalisation because the article "a" is a reduced schwa and the letter "A" is spoken
  /// as its name. "I" is the one letter where case carries no signal, because English
  /// capitalises the pronoun regardless of meaning.
  static func markerLetterOK(_ letter: String) -> Bool {
    letter != "I" && isASCIILetters(letter) && letter == letter.uppercased()
  }

  /// Is this token a lone letter, and therefore a RUN UNIT?
  ///
  /// Deliberately a different question from `markerLetterOK`. Case decides whether a letter can
  /// BE a tag letter; adjacency decides whether it is part of a spelled abbreviation, and the
  /// recogniser does not reliably capitalise both letters of one — "EG-1" came back as
  /// "e G One", whose [G][One] pair is a perfectly clean marker in isolation and glued to
  /// "e G1". Asking only the accept question here made the run rule refuse "E G one" and accept
  /// "e G One", which is the same utterance.
  ///
  /// The two standalone single-letter English words are the only exception, and they are a
  /// CLOSED set: "a" and "i" are ordinary words rather than spelled letters, so counting them
  /// would refuse "make it a three D model" and "a P two ticket".
  ///
  /// MEASURED on the founder's real transcripts: this refuses two conversions on stuttered
  /// input where a stray single letter sits beside a real marker ("a 2D s image", "phase t 2A")
  /// — both MISSES, the acceptable direction — and removes one wrong glue.
  /// CASE MATTERS HERE, and getting it wrong cost a real refusal: excluding every "a" also
  /// excluded the UPPERCASE "A", which is an ordinary tag letter, and "the sequence is A one B
  /// two C" then read as an even [one][B][two][C] run and converted. Only the LOWERCASE "a" is
  /// the article. "I"/"i" is never a tag letter in either case — English capitalises the pronoun
  /// regardless of meaning, which is the whole reason it is excluded from markers.
  static func isMarkerLetterShape(_ tok: String) -> Bool {
    tok.count == 1 && isASCIILetters(tok) && tok != "a" && tok != "I" && tok != "i"
  }

  static func isCardinalWord(_ tok: String) -> Bool { numwordNoAnd.contains(tok.lowercased()) }

  /// True when a capital at `start` is there for POSITION rather than for meaning.
  ///
  /// Only absent-signal for a letter that is ALSO an English word: "A one time thing
  /// happened." cannot be told from a tag, while "P zero is blocked." can, because no English
  /// word is a bare "P". So the caller applies this to "A" only. Direction 2 only; direction 1's
  /// letter always has a cardinal word in front of it.
  ///
  /// ENUMERATED, not listed. Two rounds of diff review each returned a new member of this set
  /// — opening quotes, then colons — so the question is asked in its closed form instead: a
  /// capital is positional UNLESS the preceding non-space character is a letter or a digit.
  /// That covers every sentence, clause, delimiter, bullet and newline case in one line, with
  /// nothing left to extend. A comma also refuses, which is a deliberate under-conversion:
  /// mid-clause "A one" after a comma is genuinely ambiguous.
  static func isPositionalCapital(_ ns: NSString, _ start: Int) -> Bool {
    var i = start - 1
    while i >= 0, isHorizontalWhitespace(ns.character(at: i)) { i -= 1 }
    if i < 0 { return true }
    let c = ns.character(at: i)
    let isASCIIAlnum =
      (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122)
    if !isASCIIAlnum { return true }
    // A spoken-punctuation COMMAND is a pending delimiter: once `applyPunct` rewrites it, the
    // capital after it is positional. "Note colon A one time fee applies." became
    // "Note: A1 time fee applies." (Codex diff review r5). The trigger set is the LAST word of
    // each delimiter command that pass owns — a closed table, not a list to extend.
    let (tok, _) = adjacentTokenBefore(ns, start)
    return punctCommandTails.contains(tok.lowercased())
  }

  /// Last word of each DELIMITER command `punct` rewrites ("new paragraph", "new line", "comma",
  /// "period", "full stop", "question mark", "exclamation mark/point", "colon", "semicolon").
  /// `punct` is the authority; a command added there that becomes a delimiter adds its last word
  /// here. The joiners "slash" and "backslash" (#2955) are deliberately ABSENT: `/` and `\` glue
  /// words rather than end a clause, so "docs slash A one" keeps the reading a spoken word gets
  /// ("docs/A1" in both switch positions since #3038; "docs backslash A one" is "docs\A1" on and
  /// "docs backslash A1" off), and leaving this set alone is what keeps the setting-off output
  /// for the gated commands byte-identical. Applied unconditionally rather than gated on
  /// `spokenPunctuation`, so this port and the Python oracle stay identical — with the setting off
  /// the cost is an under-conversion after a rare phrase ("the finish line A one"), which is the
  /// safe direction.
  static let punctCommandTails: Set<String> = [
    "paragraph", "line", "comma", "period", "stop", "mark", "point", "colon", "semicolon",
  ]

  /// True when the marker letter ending at `end` really is a bare single letter.
  ///
  /// `\b` ends a match at any non-word character, so "ten C++ developers" and "twenty C#
  /// libraries" matched with letter="C" and emitted "10C++" / "20C#" (Codex diff review r2).
  /// Asked in the closed direction: the letter ends here only if what follows is the end of the
  /// text, whitespace, or ordinary sentence/closing punctuation. Every other character — `+`
  /// `#` `*` `_` `/` `=` `~` `^` `$` `%` `&` and the rest — means the letter is part of a larger
  /// token, and there is no list to keep extending. `-` is deliberately EXCLUDED, so a
  /// hyphenated compound under-converts rather than risking "10C-sharp".
  /// TWO questions, and only the punctuation half is a list. Whitespace goes through the single
  /// `whitespaceSet` authority, because a hand-written whitespace subset is exactly what failed
  /// here: this set held space, tab and newline with no carriage return, so CRLF text
  /// half-converted (`P one\r\nQ two` normalised the second marker only), and the same hole
  /// covered vertical tab, form feed, U+2028, U+2029 and a non-breaking space (cloud review r3).
  static let letterEndsHereFollowers: Set<unichar> = [
    46, 44, 59, 58, 33, 63,  // . , ; : ! ?
    41, 93, 125,  // ) ] }
    34, 39, 0x201D, 0x2019, 0x00BB,  // " ' ” ’ »
  ]

  static func letterEndsHere(_ ns: NSString, _ end: Int) -> Bool {
    guard end < ns.length else { return true }
    let c = ns.character(at: end)
    return isWhitespace(c) || letterEndsHereFollowers.contains(c)
  }

  /// Ceiling on how far `runIsCleanlyPaired` walks out from a match, in run units.
  ///
  /// The walk is O(run length) and happens once per match, so an uninterrupted alternating run
  /// is O(n²). Measured on the founder's 19,711 real transcripts this pass adds a median of
  /// 0.015 ms and a p99 of 0.08 ms — the shape simply does not occur in speech — but 1,000
  /// synthetic markers cost 1,257 ms, and this is a limb with a wall-clock deadline. The cap
  /// makes each walk O(1) and fails SAFE: hitting it refuses the conversion rather than
  /// classifying a truncated run. 64 units is ~32 markers in ONE uninterrupted run, far past
  /// anything a person says, so it is a ceiling rather than a tuned threshold. Controlled on a
  /// fixed 38,111-text snapshot with the cap on and off in one process: zero results differ.
  static let runWalkCap = 64

  /// A COUNT NOUN right after the cardinal means the number belongs to that noun, not to the
  /// letter: "I took Plan B one time" is "Plan B" plus "one time", not a "B1" tag, and it came
  /// back "Plan B1 time" (Codex diff review r10). Reuses the file's EXISTING closed authorities
  /// rather than inventing a list; the only additions are "time"/"times", which are count words
  /// the other sets happen not to carry. Measured on the founder's 38,113 real texts: this
  /// refuses ZERO of today's 97 conversions, so it costs nothing.
  static let countNouns: Set<String> =
    Set(unitNouns).union(agePeriods).union(durationNouns).union(["time", "times"])

  static func cardinalBelongsToAFollowingNoun(_ ns: NSString, _ end: Int) -> Bool {
    let tok = nextRawToken(ns, end)
      .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"')]}"))
    return countNouns.contains(tok.lowercased())
  }

  /// True when the alternating run containing `[start, end)` partitions into complete markers.
  ///
  /// `inner` is the match's own shape, known by construction and passed by the caller.
  ///
  /// A run is the maximal whitespace-adjacent sequence of tokens that are each either a lone
  /// ACCEPTABLE marker letter (L) or a maximal group of cardinal words (N). Anything else ends
  /// the run — including "and", which is why "P one and Q two" is two runs and both convert.
  ///
  /// Three conditions, all necessary: the run must STRICTLY ALTERNATE, its length must be EVEN,
  /// and the match must begin on a pair boundary. An odd run has an unmatched endpoint by
  /// construction, and an aligned match cannot straddle two pairs.
  ///
  /// Replaces three separate pairwise checks and subsumes all of them:
  /// ```
  /// "one B two"       N L N     odd              -> refuse
  /// "P one B"         L N L     odd              -> refuse
  /// "P one Q two R"   L N L N L odd              -> refuse
  /// "P one Q two"     L N L N   even, but the direction-1 match "one Q" starts at unit 1
  ///                             -> refuse on ALIGNMENT; direction 2 then pairs it correctly
  /// "fifty M B"       N L L     not alternating  -> refuse (a spelled "MB")
  /// "E G one"         L L N     not alternating  -> refuse (a spelled "EG")
  /// "one D two D"     N L N L   even, aligned    -> convert, which the issue's own example needs
  /// ```
  /// The pairwise version this replaces was not incomplete but WRONG: it could not see an
  /// unmatched endpoint three tokens away, and emitted "P one Q 2R" for the first example.
  /// The next whitespace-adjacent token, WHATEVER characters it carries.
  ///
  /// `adjacentTokenAfter` deliberately rejects a token that is not pure ASCII letters, which is
  /// right for run classification — punctuation ends a run. It is WRONG for asking "is the next
  /// word capitalised", because "Day's", "Day." and "Day," all answered "" and defeated the
  /// title-case guard: "I take One A Day's vitamins" became "I take 1A Day's vitamins" while the
  /// unpunctuated form was correctly preserved (Codex diff review r6). Same whitespace-adjacency
  /// rule, no character filter.
  static func nextRawToken(_ ns: NSString, _ end: Int) -> String {
    let n = ns.length
    guard end < n, isHorizontalWhitespace(ns.character(at: end)) else { return "" }
    var i = end
    while i < n, isHorizontalWhitespace(ns.character(at: i)) { i += 1 }
    var j = i
    while j < n, !isWhitespace(ns.character(at: j)) { j += 1 }
    return ns.substring(with: NSRange(location: i, length: j - i))
  }

  static func runIsCleanlyPaired(
    _ ns: NSString, _ start: Int, _ end: Int, _ inner: [Character]
  ) -> Bool {
    // (kind, word) pairs outward from `pos`. Words are kept so each cardinal GROUP can be
    // VALIDATED, not merely counted.
    func walk(
      _ from: Int, _ step: (NSString, Int) -> (String, Int)
    ) -> [(Character, String)]? {
      var out: [(Character, String)] = []
      var pos = from
      while out.count < runWalkCap {
        let (tok, next) = step(ns, pos)
        if tok == unreadableToken { return nil }  // a run we cannot read must not be half-converted
        if tok.isEmpty { break }
        if isMarkerLetterShape(tok) {
          out.append(("L", tok))
        } else if isCardinalWord(tok) {
          out.append(("N", tok))
        } else if tok.lowercased() == "and", out.last?.0 == "N" {
          // "and" is AMBIGUOUS: a conjunction BETWEEN markers ("P one and Q two", two runs) or a
          // word INSIDE one cardinal ("one hundred and five"). The discriminator is whether the
          // walk is already mid-number. Without this the walk stopped at the internal "and", so
          // "P one hundred and five Q two" left the second marker orphaned and produced
          // "P105 Q two" (Codex diff review r7). `wordsToInt` already ignores "and", so the
          // group still validates.
          out.append(("N", tok))
        } else {
          break
        }
        pos = next
      }
      return out
    }

    guard var left = walk(start, adjacentTokenBefore) else { return false }
    left.reverse()
    guard let right = walk(end, adjacentTokenAfter) else { return false }
    // A capped walk saw a TRUNCATED run, so it must refuse rather than classify what it saw.
    // The TOTAL matters, not each side: checking the sides independently left a hole exactly
    // past the ceiling, where both walks stay under the cap while the run exceeds it. Measured
    // at 33 repetitions of "P one" (66 units): the middle matches passed and the output came
    // back MIXED — 31 converted, 2 left spoken — which is the partial rewrite this ceiling
    // exists to prevent (Codex diff review r8). The test that should have caught it probed 100
    // markers, far past the boundary where both sides are individually over the cap.
    guard left.count + inner.count + right.count <= runWalkCap else { return false }

    /// Collapse consecutive N into ONE unit and validate each group with the same parser the
    /// pass itself uses. Returns nil when a group is not a valid cardinal. The inner span
    /// arrives as bare kinds because its cardinal has ALREADY been parsed by the caller.
    func collapse(_ seq: [(Character, String?)]) -> [Character]? {
      var out: [Character] = []
      var group: [String] = []
      func flush() -> Bool {
        if !group.isEmpty, wordsToInt(group.map { $0.lowercased() }) == nil { return false }
        group.removeAll()
        return true
      }
      for (k, w) in seq {
        if k == "N" {
          if let w { group.append(w) }
          if out.last != "N" { out.append("N") }
        } else {
          if !flush() { return nil }
          out.append(k)
        }
      }
      return flush() ? out : nil
    }

    let leftPairs = left.map { ($0.0, Optional($0.1)) }
    let rightPairs = right.map { ($0.0, Optional($0.1)) }
    let innerPairs: [(Character, String?)] = inner.map { ($0, nil) }
    guard let collapsed = collapse(leftPairs + innerPairs + rightPairs) else {
      return false  // a run group is not a valid cardinal
    }
    guard collapsed.count % 2 == 0 else { return false }
    for i in 0..<max(0, collapsed.count - 1) where collapsed[i] == collapsed[i + 1] {
      return false
    }
    // ALIGNMENT. An even, alternating run is necessary and NOT sufficient: the match must also
    // begin on a pair boundary. "P one Q two" is L N L N — even and alternating — but the
    // direction-1 pattern matches "one Q" starting at unit 1, which straddles two pairs and
    // emitted "P 1Q two". Count the units to the LEFT of the match: even means aligned.
    guard var leftUnits = collapse(leftPairs)?.count else { return false }
    if left.last?.0 == "N", inner.first == "N" { leftUnits -= 1 }
    return leftUnits % 2 == 0
  }

  /// #2496: glue a spoken cardinal and a spoken single letter into a compact tag, in both
  /// orders — "two B"→"2B", "three D"→"3D", "P zero"→"P0", "A one"→"A1".
  ///
  /// Runs after the date pass and BEFORE `ordinals()`/`years()`: `years()`'s
  /// "two thousand <low>" pattern (`:1096-1107`) consumes a valid cardinal magnitude
  /// unconditionally, so a later placement would see "phase 2023 B" with the words gone.
  ///
  /// Declining a match preserves the span AT THIS PASS ONLY — later passes still run, so
  /// "ten a page" becomes "10 a page" under the existing AP rule, never "10a page".
  private func listMarkers(_ t0: String) -> String {
    // Direction 1: cardinal then letter. The trailing lookahead is the dotted-abbreviation
    // guard: without it "three p.m." matches with letter="p" (the \b lands before the period)
    // and emits "3p.m.". Every measured dotted case is lowercase and would be refused by the
    // case rule anyway, but an uppercase "three P.M." would not be, and nothing prevents one.
    var t = reSub(
      #"\b(?<card>"# + Self.numwordRunH + #")[ \t]+(?<letter>[A-Za-z])\b(?!\.[ \t]*[A-Za-z]\b)"#,
      t0
    ) { m in
      guard let letter = m.g("letter"), Self.markerLetterOK(letter) else { return nil }
      let r = m.result.range
      // "ten C++ developers", "twenty C# libraries" — the letter is part of a larger token.
      guard Self.letterEndsHere(m.ns, r.location + r.length) else { return nil }
      let words = Self.splitWords((m.g("card") ?? "").lowercased())
      // "and" sits BETWEEN the number and the letter in this shape ("one and B" reads as two
      // separate things), so the whole match is refused rather than reordered. Direction 2 is
      // deliberately different: there the conjunction follows a COMPLETE marker.
      guard let last = words.last, last != "and" else { return nil }
      guard let n = Self.wordsToInt(words) else { return nil }
      // Title Case: a capitalised cardinal AND a capitalised word right after the marker
      // letter. "I take One A Day vitamins" became "I take 1A Day vitamins" (Codex diff review
      // r2). "One A, two B, three C." is unaffected — the comma is glued to the "A", so there
      // is no adjacent token at all and the list still converts.
      if let head = (m.g("card") ?? "").first, head.isUppercase {
        // RAW token here, not the run-classification one: punctuation attached to the title
        // word ("Day's", "Day.", "Day,") must not hide the capital.
        let next = Self.nextRawToken(m.ns, r.location + r.length)
        if let firstNext = next.first, firstNext.isUppercase { return nil }
      }
      // Run-level pairing: the whole alternating run must split into complete markers, and this
      // match must sit on a pair boundary. See `runIsCleanlyPaired` for why the local
      // neighbour check this replaced was the wrong question rather than an incomplete answer.
      // "version one C sharp" is NOT this shape — see the known limit in the doc comment.
      if Self.cardinalBelongsToAFollowingNoun(m.ns, r.location + r.length) { return nil }
      guard Self.runIsCleanlyPaired(m.ns, r.location, r.location + r.length, ["N", "L"])
      else { return nil }
      return "\(comma(n))\(letter)"
    }

    // Direction 2: letter then cardinal. No dotted guard is needed — the letter comes FIRST,
    // so "P. one" cannot match this pattern at all.
    t = reSub(#"\b(?<letter>[A-Za-z])[ \t]+(?<card>"# + Self.numwordRunH + #")\b"#, t) { m in
      guard let letter = m.g("letter"), Self.markerLetterOK(letter) else { return nil }
      let r = m.result.range
      // Positional-capital refusals. Both close the same hole: a capital that is there for
      // POSITION rather than for meaning, which is the one thing that can turn this rule from
      // a miss into a mangle.
      //
      // (a) Sentence-initial, and for "A" ALONE — it is the only accepted letter that is also
      //     an English word, so it is the only one whose sentence-initial capital carries no
      //     signal. ("I" never reaches here at all.)
      if letter == "A", Self.isPositionalCapital(m.ns, r.location) { return nil }
      // (b) TITLE CASE: a capitalised cardinal right after the letter. In a genuine tag the
      //     number is data and the ASR writes it lowercase ("the tag is A one", "For Q one").
      //     capitalises the FOLLOWING word too, which is the half that carries the signal.
      //     Found by the 2,114-row parity corpus, which turned "I read A Hundred Years of
      //     Solitude" into "I read A100 Years of Solitude" — a MANGLE.
      //
      //     A capitalised cardinal ALONE is not that signal, and testing only that half cost
      //     real tags. The founder's own transcripts contain "A One steak sauce", "a W Two
      //     job", "accomplished in Q One" and "create a beat for that, P Zero" — four genuine
      //     tags this refused — while the shape it defends against occurs ZERO times in 19,738
      //     transcripts. Live Azure TTS → Parakeet confirms why: spoken "A Hundred Years of
      //     Solitude" comes back all lowercase, so the recogniser never produces the Title Case
      //     form at all. So this now asks BOTH halves, exactly as direction 1 above does.
      let card = m.g("card") ?? ""
      if let head = card.first, head.isUppercase,
        let firstNext = Self.nextRawToken(m.ns, r.location + r.length).first,
        firstNext.isUppercase
      {
        return nil
      }
      var words = Self.splitWords(card.lowercased())
      // Strip-and-reappend, and ONLY in this direction: here "and" follows a complete marker
      // ("P one and Q two" is two markers joined by a conjunction), so lifting it off, parsing
      // the number and putting it back is faithful.
      // Keep the ORIGINAL spelling of each stripped conjunction: hard-coding "and" rewrote the
      // user's own text, turning "P one AND Q two" into "P1 and Q2" (confirming review round).
      var original = Self.splitWords(card)
      var tail = ""
      while let last = words.last, last == "and" {
        words.removeLast()
        tail = " " + (original.popLast() ?? "and") + tail
      }
      guard let n = Self.wordsToInt(words) else { return nil }
      guard Self.letterEndsHere(m.ns, r.location + r.length) else { return nil }
      // The reappended conjunction is not part of the tag, so the run ends before it.
      let tagEnd = r.location + r.length - (tail as NSString).length
      // "Plan B one time", "Plan B two years ago".
      if Self.cardinalBelongsToAFollowingNoun(m.ns, tagEnd) { return nil }
      guard Self.runIsCleanlyPaired(m.ns, r.location, tagEnd, ["L", "N"]) else { return nil }
      return "\(letter)\(comma(n))\(tail)"
    }
    return t
  }

  private func years(_ t0: String) -> String {
    var t = t0
    // low part for a century pair: tens[+unit] (20-99) | teen (10-19) | oh/o + unit (01-09).
    let low =
      #"(?:(?:"# + Self.tensAlt + #")(?:\s+(?:"# + Self.unit19Alt + #"))?|(?:"#
      + Self.teenAlt + #")|(?:oh|o)\s+(?:"# + Self.unit19Alt + #"))"#
    let centPat = #"\b(?<c>"# + Self.centuryAlt + #")\s+(?<low>"# + low + #")\b"#
    t = reSub(centPat, t) { m in
      let c = Self.century[(m.g("c") ?? "").lowercased()]!
      let lw = Self.splitWords(m.g("low") ?? "")
      if lw.first == "oh" || lw.first == "o" {
        if lw.count > 1, let u = Self.units[lw[1]] { return " \(c * 100 + u) " }
        return nil
      }
      guard let lv = Self.wordsToInt(lw), (0...99).contains(lv) else { return nil }
      return " \(c * 100 + lv) "
    }
    // 'two thousand <1-99>' -> 2000+low, but NOT when a scale word follows.
    let low2 =
      #"(?:(?:"# + Self.tensAlt + #")(?:\s+(?:"# + Self.unit19Alt + #"))?|(?:"#
      + Self.teenAlt + #")|(?:"# + Self.unit19Alt + #")|(?:oh|o)\s+(?:"# + Self.unit19Alt + #"))"#
    let y2kPat =
      #"\btwo thousand(?:\s+and)?\s+(?<low>"# + low2
      + #")\b(?!\s+(?:hundred|thousand|million|billion))"#
    t = reSub(y2kPat, t) { m in
      guard let lv = Self.wordsToInt(Self.splitWords(m.g("low") ?? "")), (1...99).contains(lv)
      else { return nil }
      return " \(2000 + lv) "
    }
    return t
  }

  // MARK: - Ordinals

  private func ordinals(_ t0: String) -> String {
    var t = t0
    let unitAlt = Self.alt(Array(Self.ordUnit.keys))
    // scale ordinals: 'one thousandth'->1,000th, 'two hundredth'->200th, bare 'thousandth'
    // ->1,000th. Optional cardinal coefficient.
    let scaleCard = [
      "hundredth": "hundred", "thousandth": "thousand", "millionth": "million",
      "billionth": "billion",
    ]
    let scalePat = #"\b(?:(?<lead>"# + Self.cardRun + #")\s+)?(?<s>"# + Self.ordScaleAlt + #")\b"#
    t = reSub(scalePat, t) { m in
      let sword = (m.g("s") ?? "").lowercased()
      // fraction guard: "a thousandth of a second" is 1/1000, not the 1,000th -> leave spelled.
      guard
        let afterScale = Self.tailWindow(m.ns, m.result.range.location + m.result.range.length)
      else { return nil }
      if firstMatch(#"^\s+of\b"#, afterScale) != nil { return nil }
      let n: Int
      if let lead = m.g("lead") {
        // reconstruct the full cardinal phrase ('one thousand one hundredth' -> 'one thousand one
        // hundred' = 1100) instead of multiplying the lead (which overcounts compounds).
        guard
          let v = Self.wordsToInt(Self.splitWords((lead + " " + scaleCard[sword]!).lowercased()))
        else { return nil }
        n = v
      } else {
        n = Self.ordScale[sword]!  // bare 'thousandth' -> 1000th
      }
      return " \(comma(n))\(ordSuffix(n)) "
    }
    // additive compound with a SCALE lead: 'one hundred (and) tenth'->110th, 'hundred and first'
    // ->101st. Lead must end in a scale word so this never touches 'twenty third' (comp owns that).
    let leadScale =
      #"(?:(?:"# + Self.numwordNoAndAlt + #")"# + Self.numberGap
      + #")*(?:hundred|thousand|million|billion)(?:\s+and)?"#
    let addPat =
      #"\b(?<lead>"# + leadScale + #")\s+(?<o>"# + Self.ordTailAlt + #")\b(?:\s+(?<nxt>[a-z]+))?"#
    t = reSub(addPat, t) { m in
      let ow = (m.g("o") ?? "").lowercased()
      let nxt = m.g("nxt") ?? ""
      // duration guard: "one hundred second video" is a 100-SECOND clip, not the 102nd.
      if ow == "second", Self.durationNouns.contains(nxt.lowercased()) { return nil }
      if nxt.lowercased() == "of" { return nil }  // fraction ("a hundred and fiftieth of ...")
      guard let base = Self.wordsToInt(Self.splitWords((m.g("lead") ?? "").lowercased())) else {
        return nil
      }
      let n = base + Self.ordTail[ow]!
      let tail = nxt.isEmpty ? "" : " " + nxt
      return " \(comma(n))\(ordSuffix(n))\(tail) "
    }
    // compound: '<tens> <unit-ordinal>' -> 'Nth' ('seventy third'->73rd), capturing the next word
    // so the 'second' duration guard fires ('thirty second video'->left). Result is always >=21.
    let compPat =
      #"\b(?<t>"# + Self.tensAlt + #")\s+(?<u>"# + unitAlt + #")\b(?:\s+(?<nxt>[a-z]+))?"#
    t = reSub(compPat, t) { m in
      let uw = (m.g("u") ?? "").lowercased()
      let nxt = m.g("nxt") ?? ""
      if uw == "second" && Self.durationNouns.contains(nxt.lowercased()) { return nil }
      let n = Self.tens[(m.g("t") ?? "").lowercased()]! + Self.ordUnit[uw]!
      let tail = nxt.isEmpty ? "" : " " + nxt
      return " \(n)\(ordSuffix(n))\(tail) "
    }
    // standalone: 'tenth'->10th, 'twentieth'->20th. AP: spell first-ninth, so values <10 stay.
    let simpleAlt = Self.alt(Array(Self.ordStandalone.keys))
    t = reSub(#"\b(?:"# + simpleAlt + #")\b"#, t) { m in
      let n = Self.ordStandalone[m.whole.lowercased()]!
      if n < Self.apThreshold { return nil }  // first-ninth stay spelled under AP
      return "\(n)\(ordSuffix(n))"
    }
    // contextual first/second/third are all <10 under AP -> stay spelled (no conversion pass).
    return t
  }

  // MARK: - Keep-magnitude (house style)

  private func keepMagnitude(_ t: String) -> String {
    // ONLY comma-grouped numbers: everything WE render >=1000 carries commas, so a bare digit
    // run (8000000, an ID/phone/account/serial) is passthrough input and must NOT collapse.
    // (?!\.\d) so '$5,000,000.00' is not split into '$5 million.00'.
    // (?!,\d) so a backtracked PARTIAL comma group never rewrites: a complete comma-grouped
    // number is never followed by ",digit" (greedy match would have consumed it), so this only
    // fires where \b failed on the full figure — ordinal suffixes ('1,000,000,000th' #1201),
    // decimals past the (?!\.\d) block ('$5,000,000,000.00'), plurals ('1,000,000,000s').
    return reSub(
      // A compact alphanumeric tag is never split: "P one million" renders "P1,000,000" and
      // must stay that way, matching the reverse form "one million P" -> "1,000,000P". Without
      // a guard the two directions of #2496 disagreed — "P1 million" against "1,000,000P"
      // (Codex diff review r1).
      //
      // The guard exempts EXACTLY the shape `listMarkers` emits and nothing wider: ONE
      // uppercase ASCII letter (`markerLetterOK`) that sat at a word boundary
      // (`\b(?<letter>[A-Za-z])`), i.e. a single capital preceded by the start of the text or a
      // non-word character. Anything else in front of the figure — "$", a space, or a run of
      // two or more letters — is not a tag and keeps house style: "USD1,000,000" ->
      // "USD1 million", as it always had. The first cut of this guard was a bare
      // `(?<![A-Za-z])`, which exempted EVERY letter-prefixed figure and silently froze
      // code-prefixed currency (#2583).
      //
      // Spelled as an alternation of two single-level lookbehinds rather than the equivalent
      // nested `(?<!(?<!\w)[A-Z])`, so it leans only on bounded, un-nested lookbehind in ICU.
      // Read it as: the previous character is NOT a capital, OR it is a capital that itself
      // follows a word character (so it is the tail of a longer token, not a lone marker).
      #"(?:(?<=\w[A-Z])|(?<![A-Z]))(?<cur>\$)?(?<n>\d{1,3}(?:,\d{3})+)\b(?!\.\d)(?!,\d)"#, t,
      caseInsensitive: false
    ) {
      m in
      let cur = m.g("cur") ?? ""
      guard let n = Int((m.g("n") ?? "").replacingOccurrences(of: ",", with: "")) else {
        return nil
      }
      for (word, val) in [
        ("trillion", 1_000_000_000_000), ("billion", 1_000_000_000),
        ("million", 1_000_000),
      ] {
        if n >= val && n % (val / 1000) == 0 {
          let xm = n / (val / 1000)  // value in thousandths of the magnitude
          if xm >= 1_000_000 { continue }  // coefficient >= 1000 -> not a clean "X mag"
          let coeff: String
          if xm % 1000 == 0 {
            coeff = String(xm / 1000)
          } else {
            coeff = stripTrailingZeros(String(format: "%.3f", Double(xm) / 1000.0))
          }
          return "\(cur)\(coeff) \(word)"
        }
      }
      return nil
    }
  }

  // MARK: - Punctuation

  /// The bare spoken-punctuation commands, gated by the user setting (#1794). One tuple can
  /// yield more than one spoken phrase: `exclamation (mark|point)` and the two-word "back slash"
  /// alias (#2955). The spoken SLASH is no longer gated (#3038): it is read by `slashReading`
  /// below in both switch positions; only backslash still needs the setting.
  ///
  /// Matching is case-INSENSITIVE (`reSub` defaults `caseInsensitive: true` and the
  /// loop below does not override it), so "Period" at a sentence start converts too.
  ///
  /// The user-facing word list is the Help Center article `spoken-punctuation-and-emoji`
  /// (`website/src/content/help/`), kept by hand. The app lists no phrases of its own (#2450).
  /// Change this table, change that article.
  ///
  /// Spoken symbol words in CONTEXTUAL conversions (email at/dot, URL dot/slash,
  /// numeric slash, percent, decimal dot) are NOT here and are never gated.
  private static let punct: [(String, String)] = [
    // The optional `[.,]?` eats the mark the recogniser wrote after a phrase that stands on its own
    // ("Hello there. New line. World" -> "Hello there. \n World"): left in, the tighten pass would
    // pull it back over the line break and double the previous period (#3041). "On its own" means
    // it follows a sentence end (a closing quote or bracket may sit between); "Add a new line."
    // keeps its period.
    // #4149: the break rows also eat the spaces or tabs on both sides of the phrase, so the next
    // line never starts with a space ("Hello. \n\n World"). After a sentence end the phrase must
    // still follow a space, or a line break an earlier break row wrote ("new line new line").
    // Spaces next to a line break the user did not dictate are left alone.
    (
      #"(?:(?<=[.!?…][”’"')\]}»]{0,3})[ \t]+|(?<=[.!?…][”’"')\]}»]{0,3}[\r\n]))new paragraph\b[.,]?[ \t]*"#,
      "\n\n"
    ),
    (
      #"(?:(?<=[.!?…][”’"')\]}»]{0,3})[ \t]+|(?<=[.!?…][”’"')\]}»]{0,3}[\r\n]))new line\b[.,]?[ \t]*"#,
      "\n"
    ),
    (#"[ \t]*\bnew paragraph\b[ \t]*"#, "\n\n"), (#"[ \t]*\bnew line\b[ \t]*"#, "\n"),
    (#"\s+comma\b"#, ","), (periodRow, "."), (fullStopRow, "."),
    (#"\s+question mark\b"#, "?"), (#"\s+exclamation (mark|point)\b"#, "!"),
    (#"\s+colon\b"#, ":"), (#"\s+semicolon\b"#, ";"),
  ]

  /// #3737: the two full-stop rows of `punct`, named so `spokenFinalFullStopPattern` reports exactly
  /// what the table converts.
  static let periodRow = #"\s+period\b"#
  static let fullStopRow = #"\s+full stop\b"#

  /// #3737: a full-stop row at the very end of the text, followed only by line or paragraph break
  /// commands and whitespace. Strict: a mark left after a break (reconciliation absorbs only the
  /// glued marks it owns) makes it false. A later period command is matched by this same pattern, so
  /// the LAST full-stop command decides.
  static let spokenFinalFullStopPattern =
    "(?:" + periodRow + "|" + fullStopRow + #")(?:\s+new (?:paragraph|line)\b)*\s*\z"#
  /// #4216: the same report with the English period switch off, where only "full stop" is a command.
  static let spokenFinalFullStopOnlyPattern =
    "(?:" + fullStopRow + #")(?:\s+new (?:paragraph|line)\b)*\s*\z"#

  /// #2955 / #3038: the joiner pattern for "slash" / "forward slash" and "backslash" / "back slash",
  /// matched in ONE pass because a joiner that follows another joiner has already lost its
  /// separating whitespace once the first is rewritten ("backslash slash" must read `\/`, local
  /// review r2). Horizontal whitespace on BOTH sides is consumed, plus a comma the recogniser glued
  /// to the previous word (#3038 R2: Parakeet writes "apples, slash bananas, slash strawberries");
  /// only horizontal whitespace, so a line break "new line" just inserted survives (CR and LF;
  /// other Unicode line separators are ordinary whitespace to this class; neither recogniser has
  /// been observed emitting one). The star, not `\s+`, is what lets "slash slash" match twice
  /// ("://"); the alias gap is a run (not one character) for the same reason (second-pass review).
  ///
  /// The word must be a SPOKEN word, and that is a closed question about its two neighbours
  /// (cloud review PR #2960, two rounds, one on each side): on the LEFT only whitespace, the
  /// start, or an opening quote or bracket (`(?<![^\s"'(\[{“‘«])`: `"slash clear"` and
  /// `(slash clear)`, cloud review PR #3040); on the RIGHT only whitespace, the end, or sentence
  /// punctuation that is itself followed by whitespace or the end
  /// (`(?![^\s.,;:!?])(?![.,;:!?]\S)`). Every other neighbour means the letters are part of a
  /// written token, so "example.com/slash/docs", "C:\backslash\Users", "slash.com" and
  /// "backslash.txt" are left alone and the pass stays idempotent, while "and slash." and
  /// "slash, then" still MATCH (the slash reading then keeps the word: a marker carrying its own
  /// punctuation has no right neighbour, row 0). "slashing" and "slasher" fail the right-hand
  /// check. The backslash alternative is listed first so "back slash" is one command, never
  /// "back" + `/`.
  ///
  /// WHAT EACH MATCH BECOMES is not decided here. Backslash: `\` when the setting is on, the span
  /// kept verbatim (comma included) when it is off. Slash: `slashReading` decides, in both switch
  /// positions, whether the word stays, glues, or takes a space before it. User-facing copy for
  /// the gated rows lives in the Help Center article; the always-on slash is described in
  /// `SpokenPunctuationCopy.helpFootnote` too.
  static let joinerCommands =
    #"[^\S\r\n]*(?:(?<=\S),)?[^\S\r\n]*(?<![^\s"'(\[{“‘«])(back[^\S\r\n]*slash|(?:forward[^\S\r\n]+)?slash)(?![^\s.,;:!?])(?![.,;:!?]\S)[^\S\r\n]*"#

  // MARK: - Spoken slash reading (#3038)

  /// What a spoken "slash" means in this position, decided BEFORE anything is written. Owner of
  /// the table: `docs/feature-requests/issue-3038-2026-09-18-spoken-slash-always-on.md` §3 R1;
  /// research and the 264-case benchmark that shaped it: `docs/audits/2026-09-18-3038-*`.
  ///
  /// Written English has three outcomes for the word, not two (CMOS 6.106; Woo 2019): glued
  /// between two single words (`pros/cons`), a SPACE before a name that starts with `/`
  /// (`command is /wfp`), and the word itself (the verb "slash the budget", the noun "a slash",
  /// the clause connector "essay slash I really want"). `.unresolved` is the explicit "not
  /// enough evidence" answer and keeps the word, which is today's behaviour, never a guess.
  enum SlashReading: Equatable {
    case word, pair, prefix, glue, unresolved
  }

  /// Everything `slashReading` may look at. Neighbours are read from the ORIGINAL string of the
  /// pass, never from text already rewritten, so two markers in one utterance are decided
  /// independently ("We slash costs using slash audit" -> "We slash costs using /audit").
  struct SlashContext {
    /// Core of the token before the marker: quotes/brackets and sentence punctuation stripped
    /// from both ends, cut to the sub-token after the last `/` or `\` (so `alpha/to` reads `to`
    /// on a second pass and the pass stays idempotent), U+2019 folded to `'`, lower-cased.
    /// Empty when the marker starts the utterance.
    var left: String = ""
    /// The raw left token, untouched (for its trailing comma, a lone capital letter, or a
    /// punctuation-only neighbour such as `..` or `<`).
    var leftRaw: String = ""
    /// Core of the token after the marker; empty at the end of the utterance or when sentence
    /// punctuation is glued to the marker itself ("a missing slash.").
    var right: String = ""
    /// The single-letter tokens before the left neighbour spell a scheme ("h t t p" before "p:"),
    /// or before the token before it (for the second marker of "slash slash").
    var leftSpellsScheme: Bool = false
    var beforeLeftSpellsScheme: Bool = false
    /// Core of the token BEFORE the left neighbour (a scheme before "slash slash", or the
    /// previous marker of a chain).
    var beforeLeft: String = ""
    /// Core of the token AFTER the right neighbour (the next marker of a chain, or the "the"
    /// that turns a path segment back into prose).
    var afterRight: String = ""
    /// The marker itself is capitalised and does not start a sentence: a proper noun.
    var capitalisedMidSentence: Bool = false
    /// The reading the previous marker in this pass received, if any.
    var previous: SlashReading? = nil
  }

  /// Rows are applied in order; the first match wins. Row names follow the plan table (B rows
  /// were added from the external benchmark). Every set below is an English closed class except
  /// `slashCommandVerbs`, which is a curated list of verbs that introduce a command name and is
  /// the one open-ended member: a verb missing from it degrades to `.glue`, never to a lost word.
  static func slashReading(_ c: SlashContext) -> SlashReading {
    // A left neighbour that ends the previous sentence ("you." in "I agree with you. Slash
    // clear.") is no neighbour at all for the reading: the marker starts fresh, the raw text
    // still keeps its space in the render. `slashSentenceBreak` decides, so "Dr." is not an end.
    // A punctuation-only neighbour (`..`, row B3) is a written token, not a sentence end.
    let leftEndsSentence =
      !c.left.isEmpty
      && firstMatch(slashSentenceBreak, c.leftRaw + " ", caseInsensitive: false) != nil
    let l = leftEndsSentence ? "" : c.left
    let r = c.right
    // The previous marker is adjacent when the token before the left neighbour is "slash", or
    // when the left neighbour IS the previous marker ("backslash slash" -> `\/`, #2955).
    let leftIsMarker = l == "backslash" || (l == "slash" && c.beforeLeft == "back")
    let leftEndsClause = [",", ";", ":", ".", "!", "?"].contains { c.leftRaw.hasSuffix($0) }
    // A path continues after a leading command-shaped segment too ("slash run slash app.log"
    // -> `/run/app.log`); a clause end after a `.prefix` is a command list instead (B5), and a
    // sentence end never continues a chain.
    let previousAdjacentGlued =
      !leftEndsSentence && (c.beforeLeft == "slash" || leftIsMarker)
      && (c.previous == .glue || c.previous == .pair || (c.previous == .prefix && !leftEndsClause))
    // Row 0: nothing after the marker keeps the word ("a missing slash.", "tea slash coffee
    // slash.", and a trailing "docs slash" at the end of a spoken path: the approved table has
    // no trailing-slash reading; polish may still write one). The one shape that still glues is
    // a marker whose LEFT neighbour is the previous marker and glued ("backslash slash" -> `\/`,
    // the #2955 mixed-joiner row): there is no word between them to keep.
    if r.isEmpty { return leftIsMarker && c.previous == .glue ? .glue : .unresolved }
    // Row B1: "I liked Slash on that live recording" (EN027, EN064).
    if c.capitalisedMidSentence { return .word }
    // Row B2: the first marker of "https colon slash slash" -> the pair glues into `://`. The
    // scheme is either a known word or whatever carries the spoken colon ("p:" in a spelled-out
    // "h t t p colon slash slash").
    // A scheme is the word itself ("https", "https:") or its complete spelling as single letters
    // ("h t t p colon" -> "p:" with "h t t" before it); a word carrying a colon ("says:") is not.
    // The pair glues only when a WRITTEN domain follows ("https colon slash slash example.com");
    // a spoken domain ("example dot com") stays words, because the URL passes ran before this
    // reading and refused the domain after the word "slash" (#2315 boundary), and writing `://`
    // now would make the second pass convert the domain (a non-idempotent output).
    let leftIsScheme = slashSchemes.contains(l) || c.leftSpellsScheme
    if r == "slash" {
      // A spelled-out scheme is followed by a spelled-out host ("w w w"), so the letters decide.
      if leftIsScheme {
        return c.afterRight.contains(".") || c.leftSpellsScheme ? .glue : .unresolved
      }
      // "use slash slash" names the command `/slash` when a command is expected here;
      // "the variable H slash slash is malformed" is nonsense and keeps its words.
      return l.isEmpty || isSlashPrefixLeft(l) ? .prefix : .unresolved
    }
    // Row B2': the previous token is itself a marker: a scheme before it means `://`; after a
    // `.prefix` this marker IS the command name and stays the word ("/slash", EN088); anything
    // else stays unresolved with its predecessor.
    if l == "slash" {
      if (slashSchemes.contains(c.beforeLeft) || c.beforeLeftSpellsScheme) && c.previous == .glue {
        return .glue
      }
      return c.previous == .prefix ? .word : .unresolved
    }
    // A chain CONTINUING after this marker; a chain arriving from before it is B6 below.
    let chain = c.afterRight == "slash"
    // Row 1: listed function-word pairs, subject-or-object pronoun pairs, possessive pairs. A
    // pair is one phrase, so a clause end before the marker breaks it ("at the top, slash down
    // the middle" is the verb) unless the recogniser's list comma sits inside a chain ("on,
    // slash off, slash auto" -> `on/off/auto`, R2).
    if isSlashPair(l, r) && (!leftEndsClause || chain) { return .pair }
    // Row B3: a written, punctuation-only neighbour (`..`, `<`) or the spoken letter "A".
    if !c.leftRaw.isEmpty && l.isEmpty && !leftEndsSentence { return .glue }
    if c.leftRaw == "A" { return .glue }
    // Row 3: "will slash prices", "we slash costs"; "back" keeps "back slash" for the toggle.
    if slashModalsAndNegators.contains(l) || slashSubjectPronouns.contains(l) || l == "back" {
      return .word
    }
    // Row 4: "slash the budget", "slash it", "essay slash I really", "slash and burn".
    if slashDeterminers.contains(r) || slashObjectPronouns.contains(r)
      || slashSubjectPronouns.contains(r) || slashAuxiliaries.contains(r)
      || slashModalsAndNegators.contains(r) || slashConjunctions.contains(r)
      || slashIndefinites.contains(r)
    {
      return .word
    }
    // Row 4': a preposition after the marker is prose ("the words forward slash in the
    // instructions") unless it ends a glued path chain (`settings/general/about`); a determiner
    // or pronoun after the preposition makes it prose again ("docs slash next slash for the team").
    let proseAfter =
      slashDeterminers.contains(c.afterRight) || slashSubjectPronouns.contains(c.afterRight)
      || slashObjectPronouns.contains(c.afterRight)
    if slashPrepositions.contains(r) && (!previousAdjacentGlued || proseAfter) { return .word }
    // "slash off" and "slash down" are the verb with its particle ("Gardeners slash off dead
    // branches", "then slash down."): the pairs that end in these words are listed in
    // `slashFunctionPairs` (on/off, auto/off, up/down, top/down) and were read above, and no
    // command named /off or /down exists to compete.
    if slashParticles.contains(r) { return .word }
    // Row B8: the word after the command names it as one ("the slash compact command", "run a
    // slash wfp skill"), so a determiner before the marker is not about the character. After the
    // verb refusals above, so "should not slash the skills budget" keeps its verb.
    if slashCommandNouns.contains(c.afterRight) { return .prefix }
    // Row 2: "put a slash between", "the slash commands".
    if slashDeterminers.contains(l) { return .word }
    // Row B6: a glued chain continues (`apples/bananas/strawberries`, `/tmp/wispr`).
    if previousAdjacentGlued { return .glue }
    // Row 5: "need to slash costs" is an infinitive, so after "to" only a path chain ("output to
    // slash tmp slash wispr" -> `/tmp/wispr`) or a destination verb before it ("switched to slash
    // compact", "go back to slash plan") reads as a command.
    if l == "to" {
      return chain || slashDestinationWords.contains(c.beforeLeft) ? .prefix : .unresolved
    }
    // Row B4: a command after a conjunction only when an earlier command set the pattern
    // ("are slash build and slash test" -> `/build and /test`) or the conjunction is the "go
    // ahead and" idiom; otherwise the verb reading is as likely ("trim the packaging and slash
    // shipping costs") and the word stays.
    if slashConjunctions.contains(l) {
      return c.previous == .prefix || c.beforeLeft == "ahead" ? .prefix : .unresolved
    }
    // Row B5: a comma-separated command list ("slash list, slash inspect, and slash resume";
    // "slash list, sorry, slash inspect" too: an earlier command and a clause boundary suffice).
    if c.previous == .prefix && leftEndsClause { return .prefix }
    // Row B7: a clause boundary before the marker is a command ("sorry, slash inspect"); a comma
    // before a CHAIN is the recogniser's list comma and the chain glues (R2).
    if leftEndsClause && !chain { return .prefix }
    // "kick off slash wfp": the particle is a command context only after its verb; "off" is not
    // a preposition here, so "auto slash off" (row 7) still glues.
    if l == "off" && slashParticleVerbs.contains(c.beforeLeft) { return .prefix }
    // A discourse marker opens an instruction only at the start ("okay slash compact"); mid-
    // sentence it is an adjective and glues ("was okay slash mediocre").
    if slashDiscourse.contains(l) { return c.beforeLeft.isEmpty ? .prefix : .glue }
    // A command verb after a determiner is a noun ("the launch slash abort button") and glues.
    if slashCommandVerbs.contains(l) && slashDeterminers.contains(c.beforeLeft) { return .glue }
    // Row 6: no left neighbour, or a copula/preposition/adverb/subordinator/command verb.
    if l.isEmpty || isSlashPrefixLeft(l) { return .prefix }
    // Row 7: two content words.
    return .glue
  }

  static let slashSubjectPronouns: Set<String> = ["i", "you", "he", "she", "it", "we", "they"]
  static let slashObjectPronouns: Set<String> = ["me", "you", "him", "her", "it", "us", "them"]
  static let slashPossessives: Set<String> = [
    "my", "your", "his", "her", "its", "our", "their", "mine", "yours", "hers", "ours", "theirs",
  ]
  /// Explicit pairs, both orders, so "and slash down" (a verb with a particle) is not a pair.
  static let slashFunctionPairs: Set<String> = [
    "and/or", "or/and", "on/off", "off/on", "in/out", "out/in", "up/down", "down/up",
    "yes/no", "no/yes", "before/after", "after/before", "auto/off", "top/down", "bottom/up",
  ]
  static let slashDeterminers: Set<String> = [
    "a", "an", "the", "this", "that", "these", "those", "another", "one", "any", "each",
    "every", "some", "all", "both", "either", "neither", "my", "your", "his", "her", "its",
    "our", "their",
  ]
  static let slashModalsAndNegators: Set<String> = [
    "will", "would", "can", "could", "should", "must", "may", "might", "shall", "gonna",
    "wanna", "let's", "not", "never", "don't", "doesn't", "didn't", "won't", "wouldn't",
    "can't", "couldn't", "shouldn't", "cannot",
  ]
  static let slashAuxiliaries: Set<String> = [
    "is", "are", "am", "was", "were", "be", "been", "being", "do", "does", "did", "have",
    "has", "had",
  ]
  static let slashConjunctions: Set<String> = ["and", "or", "but", "so", "if"]
  static let slashPrepositions: Set<String> = [
    "with", "in", "on", "at", "for", "of", "by", "from", "into", "about", "via", "like", "as",
    "than", "between", "after", "before", "until", "under", "over", "through", "to",
  ]
  /// Interjections and discourse markers that open a spoken instruction ("okay slash compact")
  /// when they start the utterance. "right", "good" and "fine" are absent: they pair.
  static let slashDiscourse: Set<String> = [
    "okay", "ok", "alright", "yes", "yeah", "yep", "sure", "hey", "oh", "anyway", "cool", "great",
    "thanks",
  ]
  /// Particles the verb "slash" takes ("slash off the", "slash down"). "away" is absent: "I use
  /// slash away a lot" is the Slack command (T35).
  static let slashParticles: Set<String> = ["off", "down"]
  /// Verbs whose "off" particle precedes a command ("kick off slash wfp").
  static let slashParticleVerbs: Set<String> = [
    "kick", "kicked", "kicking", "fire", "fired", "firing",
  ]
  /// Words before "to" that make it a destination and never an infinitive marker: "switched to
  /// slash compact", "go back to slash plan", "straight to slash plan". Motion verbs ("moved to",
  /// "went to") are absent: "the company moved to slash costs" is a purpose.
  static let slashDestinationWords: Set<String> = [
    "switch", "switched", "switching", "back", "over", "straight", "directly",
  ]
  /// A word after the command that names it as a command ("the slash compact command").
  static let slashCommandNouns: Set<String> = [
    "command", "commands", "skill", "skills", "shortcut", "shortcuts",
  ]
  static let slashIndefinites: Set<String> = [
    "everything", "something", "anything", "nothing", "everyone", "someone", "anyone",
    "everybody", "somebody", "anybody",
  ]
  static let slashAdverbs: Set<String> = [
    "then", "just", "now", "also", "always", "simply", "first", "next", "please", "maybe",
    "probably", "perhaps", "usually", "often", "sometimes",
  ]
  static let slashSubordinators: Set<String> = [
    "after", "before", "until", "when", "once", "while", "whenever",
  ]
  /// The one open-ended member of the table (see `slashReading`).
  static let slashCommandVerbs: Set<String> = [
    "use", "using", "used", "type", "typed", "typing", "run", "ran", "running", "try", "tried",
    "say", "said", "says", "hit", "send", "sent", "press", "pressed", "enter", "entered", "call",
    "called", "invoke", "invoked", "add", "added", "remember", "forget", "forgot", "forgetting",
    "document", "documented", "mention", "mentioned", "prefix", "replace", "replaced", "show",
    "showed", "shows", "see", "saw", "recommend", "suggest", "prefer", "need", "needs", "want",
    "wants", "know", "learn", "learned", "teach", "taught", "explain", "explained", "define",
    "defined", "insert", "put", "choose", "chose", "pick", "picked", "select", "selected",
    "execute", "executed", "write", "wrote", "means", "meaning", "launch", "launched", "trigger",
    "triggered", "fire", "fired", "kick", "kicked", "issue", "issued", "apply", "applied",
    "perform", "performed",
  ]
  /// URL schemes whose spoken "slash slash" is `//`. The reader strips a glued colon, so
  /// "https:" and "https" read alike.
  static let slashSchemes: Set<String> = ["http", "https", "ftp"]

  static func isSlashPair(_ l: String, _ r: String) -> Bool {
    if slashFunctionPairs.contains(l + "/" + r) { return true }
    let subjectOrObject = slashSubjectPronouns.union(slashObjectPronouns)
    if subjectOrObject.contains(l) && subjectOrObject.contains(r) { return true }
    return slashPossessives.contains(l) && slashPossessives.contains(r)
  }

  static func isSlashPrefixLeft(_ l: String) -> Bool {
    slashAuxiliaries.contains(l) || (slashPrepositions.contains(l) && l != "to")
      || slashAdverbs.contains(l) || slashSubordinators.contains(l)
      || slashCommandVerbs.contains(l)
  }

  /// The neighbour reader `slashReading` relies on. Not `tokenCore`: that helper returns "" for
  /// any token that is not pure ASCII letters, which would silently drop every contraction and
  /// every path. Returns the raw whitespace-delimited token and its core (see `SlashContext`).
  /// `edge` is where the token starts (`before`) or ends (`after`), so a caller can read the
  /// next token out from it.
  static func slashNeighbour(_ ns: NSString, before start: Int) -> (
    raw: String, core: String, edge: Int
  ) {
    var end = start
    while end > 0, isHorizontalWhitespace(ns.character(at: end - 1)) { end -= 1 }
    var begin = end
    while begin > 0, !isWhitespace(ns.character(at: begin - 1)) { begin -= 1 }
    let raw = ns.substring(with: NSRange(location: begin, length: end - begin))
    return (raw, slashCore(raw, keepAfterLastSlash: true), begin)
  }

  static func slashNeighbour(_ ns: NSString, after end: Int) -> (
    raw: String, core: String, edge: Int
  ) {
    let n = ns.length
    var begin = end
    if begin < n, !isWhitespace(ns.character(at: begin)) {
      // Punctuation glued to the marker itself ("slash." / "slash,"): no right neighbour.
      var k = begin
      while k < n, !isWhitespace(ns.character(at: k)) { k += 1 }
      let glued = ns.substring(with: NSRange(location: begin, length: k - begin))
      let core = slashCore(glued, keepAfterLastSlash: false)
      // A punctuation-only run keeps its raw form (the reading knows the marker carries it).
      return (glued, core, k)
    }
    while begin < n, isHorizontalWhitespace(ns.character(at: begin)) { begin += 1 }
    var finish = begin
    while finish < n, !isWhitespace(ns.character(at: finish)) { finish += 1 }
    let raw = ns.substring(with: NSRange(location: begin, length: finish - begin))
    return (raw, slashCore(raw, keepAfterLastSlash: false), finish)
  }

  static func slashCore(_ raw: String, keepAfterLastSlash: Bool) -> String {
    var core = raw.trimmingCharacters(in: tokenStripSet)
    if keepAfterLastSlash {
      if let cut = core.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
        core = String(core[core.index(after: cut)...])
      }
    } else if let cut = core.firstIndex(where: { $0 == "/" || $0 == "\\" }) {
      core = String(core[..<cut])
    }
    return core.replacingOccurrences(of: "\u{2019}", with: "'").lowercased()
  }

  /// Do the single-letter tokens ending at `end` (the letter carrying the spoken colon included)
  /// spell a scheme? "h t t p:" -> true. Reads at most five letters back and stops at any token
  /// that is not one ASCII letter, so "says:" and "the p:" are not schemes.
  static func slashSpelledScheme(_ ns: NSString, endingAt end: Int) -> Bool {
    var letters: [Character] = []
    var cursor = end
    while letters.count < 5 {
      let token = slashNeighbour(ns, before: cursor)
      guard token.raw.isEmpty == false else { break }
      let core = token.core
      guard core.count == 1, let ch = core.first, ch.isASCII, ch.isLetter else { break }
      letters.insert(ch, at: 0)
      cursor = token.edge
      if slashSchemes.contains(String(letters)) { return true }
    }
    return false
  }

  /// A marker that starts a sentence is written capitalised by the recogniser ("Slash exit.");
  /// one capitalised mid-sentence is a name. Sentence start: only whitespace before it back to
  /// the beginning, or the previous non-blank character ends a sentence.
  /// Every word starts with a capital and continues in lower case ("Slash", "Forward Slash").
  static func isTitleCase(_ words: String) -> Bool {
    let parts = words.split(whereSeparator: { $0.isWhitespace })
    return !parts.isEmpty
      && parts.allSatisfy { w in
        (w.first?.isUppercase ?? false) && w.dropFirst().allSatisfy { !$0.isUppercase }
      }
  }

  static func slashStartsSentence(_ ns: NSString, at start: Int) -> Bool {
    var i = start
    while i > 0, isWhitespace(ns.character(at: i - 1)) {
      // A line break starts a sentence ("Run slash help\nSlash exit").
      if ns.character(at: i - 1) == 10 || ns.character(at: i - 1) == 13 { return true }
      i -= 1
    }
    if i == 0 { return true }
    // The same boundary the reading uses: a closing quote or an ellipsis ends a sentence too,
    // an abbreviation does not. A bare terminal mark is one as well: with the setting on,
    // "Run slash help. New line. Slash exit." puts the recogniser's period at the start of the
    // new line, so the token before "Slash" is "." on its own (whole-branch review, PR #3040).
    let before = slashNeighbour(ns, before: start)
    if before.core.isEmpty {
      return [".", "!", "?", "…"].contains { before.raw.hasSuffix($0) }
    }
    return firstMatch(slashSentenceBreak, before.raw + " ", caseInsensitive: false) != nil
  }

  /// A lone spoken command, with or without the recogniser's sentence period, is lower-cased
  /// and loses the period: "Slash exit." -> `/exit`, "Slash Clear" -> `/clear` (#3038 R3; the
  /// recogniser capitalised the command name in a live take, and command names are lower-case).
  /// A lone `/Users` is not a shape anyone dictates. `\s*` before the period tolerates the
  /// spacing the joiner leaves; the character class spells Python's Unicode `\w` (letters,
  /// numbers, underscore) so the oracle mirror and this pass agree, and both leave a decomposed
  /// combining mark alone.
  static let loneCommandPeriod = #"^\s*(/[\p{L}\p{N}_][\p{L}\p{N}_-]*)\s*\.?\s*$"#

  /// A sentence end (terminal mark, optional closing quotes or brackets, then whitespace) or a
  /// line break: the boundary past which one marker's reading no longer informs the next. A
  /// period after a single letter ("e.g.", "i.e.", "p.m.") or after a title or Latin
  /// abbreviation from `slashAbbreviations` ("Dr. Smith", "vs. them") is not an end, so
  /// "use slash help (e.g. in chat) and slash exit" keeps its command list; the cost is a
  /// sentence ending in a lone letter or in "etc." ("plan B. Then ..."), which does not reset.
  /// Letters are `\p{L}` with combining marks, so "Anaïs." ends a sentence in either
  /// normalisation form. Matched through `firstMatch` (NSRegularExpression):
  /// `String.range(of:options:)` misses a bare `\n` for the class `[\r\n]` (measured 2026-09-18).
  static let slashSentenceBreak =
    #"(?:(?<![^\p{L}\p{M}][\p{L}\p{M}])(?<!^[\p{L}\p{M}])(?<!\b(?i:"#
    + slashAbbreviations.joined(separator: "|") + #"))\.|[!?…])["'”’»)\]}]*\s|\R"#

  /// Titles and Latin abbreviations a recogniser writes with a period mid-sentence. Closed
  /// list; the single-letter rule in `slashSentenceBreak` covers "e.g.", "i.e." and "p.m.".
  static let slashAbbreviations = [
    "mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "mt", "vs", "etc",
  ]

  /// - Parameter spokenPunctuation: when false, the nine mark commands and backslash are skipped
  ///   and their trigger words survive as ordinary text. The spoken SLASH is read regardless
  ///   (#3038). Sentence capitalization below runs REGARDLESS: it keys off `.!?` whoever produced
  ///   them, including the marks the speech recognizer adds on its own, so it is general
  ///   formatting rather than part of the spoken-command feature.
  private func applyPunct(_ t0: String, spokenPunctuation: Bool, periodWord: Bool) -> String {
    var t = t0
    // #3738: spoken symbols FIRST, as on the start-word route, so the only commas the symbol pass can
    // drop inside a pair are the engine's: a spoken "comma" is still the word here and converts below
    // ("open paren x comma close paren" -> `(x,)`). The joiner pass below still reads a spoken slash
    // inside brackets (its left neighbour class accepts `(`), and beside any other symbol through the
    // gap the symbol pass leaves (`joinerGapCharacter`), removed once the joiner pass has run.
    let joinerGap = spokenPunctuation && !t0.contains(Self.joinerGapCharacter)
    if spokenPunctuation {
      t = Self.applyEnglishSymbolCommands(t, joinerGap: joinerGap, periodWord: periodWord)
    }
    if spokenPunctuation {
      // #4216: with the English period switch off, "period" is an ordinary word; "full stop" stays.
      for (pat, rep) in Self.punct where periodWord || pat != Self.periodRow {
        t = reSub(pat, t) { _ in rep }
      }
    }
    var previous: SlashReading? = nil
    var previousMarkerEnd = 0
    var wroteCommand = false
    t = reSub(Self.joinerCommands, t) { m in
      guard let command = m.g(1) else { return nil }
      // A reading carries only within a sentence: "Run slash help. They trim packaging and slash
      // shipping costs." must not let the first command's `.prefix` turn the verb after "and"
      // into `/shipping` (row B4). A sentence end or a line break between two markers forgets
      // the earlier reading; a comma keeps it (row B5, "slash list, sorry, slash inspect").
      let markerSpan = m.result.range(at: 1)
      let gap = m.ns.substring(
        with: NSRange(location: previousMarkerEnd, length: markerSpan.location - previousMarkerEnd))
      if firstMatch(Self.slashSentenceBreak, gap, caseInsensitive: false) != nil { previous = nil }
      previousMarkerEnd = NSMaxRange(markerSpan)
      if command.lowercased().hasPrefix("back") {
        // Backslash stays toggle-gated (#2955 decision; "backslash" is the snippet keyword).
        // ON keeps the comma the pattern consumed: "docs, back slash A one" -> "docs,\A1".
        guard spokenPunctuation else {
          previous = .word
          return nil
        }
        previous = .glue
        return m.whole.contains(",") ? ",\\" : "\\"
      }
      let span = m.result.range(at: 1)
      let ns = m.ns
      let left = Self.slashNeighbour(ns, before: span.location)
      var right = Self.slashNeighbour(ns, after: NSMaxRange(span))
      // A neighbouring marker spoken as "forward slash" is the single word "slash" to the table
      // ("https: forward slash forward slash example.com" -> `https://example.com`).
      if right.core == "forward", Self.slashNeighbour(ns, after: right.edge).core == "slash" {
        right = Self.slashNeighbour(ns, after: right.edge)
      }
      var ctx = SlashContext()
      ctx.left = left.core
      ctx.leftRaw = left.raw
      ctx.right = right.core
      if !left.raw.isEmpty {
        var beforeLeft = Self.slashNeighbour(ns, before: left.edge)
        if left.core == "slash", beforeLeft.core == "forward" {
          beforeLeft = Self.slashNeighbour(ns, before: beforeLeft.edge)
        }
        ctx.beforeLeft = beforeLeft.core
        ctx.leftSpellsScheme = Self.slashSpelledScheme(
          ns, endingAt: left.edge + left.raw.utf16.count)
        if !beforeLeft.raw.isEmpty {
          ctx.beforeLeftSpellsScheme = Self.slashSpelledScheme(
            ns, endingAt: beforeLeft.edge + beforeLeft.raw.utf16.count)
        }
      }
      if !right.raw.isEmpty {
        let next = Self.slashNeighbour(ns, after: right.edge)
        ctx.afterRight = next.core
        // The next marker may be spoken as two words ("output to forward slash tmp forward slash
        // wispr"); the table reads a chain as the single word "slash".
        if next.core == "forward", Self.slashNeighbour(ns, after: next.edge).core == "slash" {
          ctx.afterRight = "slash"
        }
      }
      // "Slash" or "Forward Slash" in title case mid-sentence is a name (the guitarist, a band);
      // an all-caps transcript ("USE SLASH CLEAR") is not.
      ctx.capitalisedMidSentence =
        Self.isTitleCase(command) && !Self.slashStartsSentence(ns, at: span.location)
      ctx.previous = previous
      let reading = Self.slashReading(ctx)
      previous = reading
      switch reading {
      case .word, .unresolved:
        return nil
      case .pair, .glue:
        // A scheme word spoken without its colon ("https slash slash") still writes `://`.
        if right.core == "slash", Self.slashSchemes.contains(left.core), !left.raw.hasSuffix(":") {
          return ":/"
        }
        return "/"
      case .prefix:
        wroteCommand = true
        // At the start of the utterance or of a line there is nothing to keep a space from.
        if left.raw.isEmpty { return "/" }
        let leading = NSRange(
          location: m.result.range.location, length: span.location - m.result.range.location)
        return ns.substring(with: leading) + "/"
      }
    }
    if joinerGap { t.removeAll { $0 == Self.joinerGapCharacter } }
    // Only a command this pass wrote from a spoken marker; a written `/Users` alone is left as is.
    if wroteCommand {
      t = reSub(Self.loneCommandPeriod, t, caseInsensitive: false) { m in
        guard let command = m.g(1) else { return nil }
        return " \(command.lowercased()) "
      }
    }
    // capitalize sentence starts crudely (no case-insensitivity: targets lowercase only)
    t = reSub(#"(^|[.!?]\s+)([a-z])"#, t, caseInsensitive: false) { m in
      (m.g(1) ?? "") + (m.g(2) ?? "").uppercased()
    }
    return t
  }
}
