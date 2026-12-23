import Foundation

/// #5632: "John Smith at gmail.com" is `johnsmith@gmail.com`.
///
/// Runs before every other address pass, on every route. Those passes read one word before the
/// at-word, so for a full name they refuse, or write only the surname. A spelling that is wrong
/// (`john.smith`) is fixed once by the user: a saved address with the same two names wins, and the
/// learned-word check brings back any other fix (`LearnedWordCandidates`).
///
/// A company host joins too. People say "John Smith at Northwind" for a person, and say the ending
/// only for an address or a website. What stays as said is a phrase about a website or a work
/// ("Watch Harry Potter at netflix.com", "a book by Clara Penwick at northwind.com").
extension InverseTextNormalizer {
  /// Words before a full name that make it a work or a subject, at a host that is not a mail
  /// service.
  private static let fullNameRefusedBefore = webVerbs.union(
    wordSet(
      """
      by about starring featuring watched watching streamed streaming bought buying ordered reading
      """))
  /// The same, where the first name is on no list ("free returns on Nike Jordans at …").
  private static let unlistedNameRefusedBefore = wordSet("on in into")
  /// First names that open a sentence as a verb ("Mark Priya at northwind.com as done").
  private static let nameVerbs = wordSet("mark bill will may grant chase sue rob skip pat")
  /// The last word of an address cue after which "will" and "may" are names.
  private static let cueEnds = wordSet("is to at on")
  /// Function words that are surnames when written with a capital ("David He", "Priya May").
  private static let functionSurnames = wordSet("he may will do so no can must back")
  /// The first word of a place.
  private static let placeWords = wordSet("san santa saint sao são los las")

  private static let fullNameWord = #"\p{L}[\p{L}\p{M}]*(?:['’-]\p{L}[\p{L}\p{M}]*)*"#
  private static let fullNamePattern =
    #"(?<![\p{L}\p{M}\p{N}_.@+'’/-])(?<first>"# + fullNameWord
    + #")(?:(?<=[^\p{L}\p{M}]\p{L})\.)?\s+(?<last>"#
    + fullNameWord + #")\s+(?<atw>at(?:\s+the\s+rate(?:\s+of)?)?|"# + addressAtAlt
    + #")\s+(?<host>(?:"# + uLabel
    + #"(?:\.|\s+(?:"# + addressDotAlt + #")\s+)){1,6}(?<tld>"# + neutralDottedTLDAlt
    + #"))(?![\p{L}\p{M}\p{N}_@-]|\.[\p{L}\p{N}])"#

  /// - Parameters:
  ///   - english: the take is on the English route, where a word that is not ordinary English may
  ///     be a name too. On the others a name must be on the list, because German writes every noun
  ///     with a capital.
  ///   - german: the take is on the German route, so "ü" in a mailbox is "ue".
  ///   - savedAddresses: whole addresses the user saved, lower case.
  /// - Returns: the text. A full name left as said carries `keptNameMark` after its surname, so no
  ///   later address pass gives the address to the surname alone ("Watch Harry
  ///   Potter@netflix.com"). The caller removes the marks after its last address pass.
  func fullNameAddresses(
    _ t: String, english: Bool, german: Bool = false, savedAddresses: Set<String>,
    words: OrdinaryEnglishWords? = .shared
  ) -> String {
    let matches = reMatches(Self.fullNamePattern, t)
    guard let ns = matches.first?.ns else { return t }
    var out = ""
    var copied = 0
    for m in matches {
      switch readFullName(
        m, english: english, german: german, saved: savedAddresses, words: words)
      {
      case .notAName: continue
      case .refused:
        let surname = m.result.range(withName: "last")
        let end = surname.location + surname.length
        out +=
          ns.substring(with: NSRange(location: copied, length: end - copied)) + Self.keptNameMark
        copied = end
      case .address(let address, let start):
        guard start >= copied else { continue }
        out += ns.substring(with: NSRange(location: copied, length: start - copied)) + address
        copied = m.result.range.location + m.result.range.length
      }
    }
    return out + ns.substring(from: copied)
  }

  /// A control character, so no dictation holds it. Every address pattern needs white space
  /// between the name and the at-word, so none matches across it.
  private static let keptNameMark = "\u{1}"

  static func withoutKeptNameMarks(_ t: String) -> String {
    t.contains(keptNameMark) ? t.replacingOccurrences(of: keptNameMark, with: "") : t
  }

  private enum FullNameReading {
    /// The two words are not a first name and a surname: the other passes decide.
    case notAName
    /// A full name, and not an address that this pass can write.
    case refused
    /// `start` is where the name starts: a middle name stands before the match.
    case address(String, start: Int)
  }

  private func readFullName(
    _ m: Match, english: Bool, german: Bool, saved: Set<String>, words: OrdinaryEnglishWords?
  ) -> FullNameReading {
    let ns = m.ns
    let first = m.g("first") ?? ""
    let last = m.g("last") ?? ""
    let atWord = (m.g("atw") ?? "").lowercased()
    func isOrdinary(_ word: String) -> Bool { words?.contains(word) ?? true }
    func isListed(_ word: String) -> Bool { Self.firstNames.contains(word.lowercased()) }

    let isCapitalised = Self.startsUppercase(first) && Self.startsUppercase(last)
    // "John Q. Smith at", "Vincent van Gogh at": not read, and never the surname alone.
    if Self.isInsideName(first), Self.startsUppercase(last),
      let given = Self.givenName(ns, before: m.result.range.location),
      isListed(given) || (english && !isOrdinary(given))
    {
      return .refused
    }
    // Two words that are a first name and a surname.
    let lower = last.lowercased()
    var start = m.result.range.location
    var isCued = english && Self.cueStands(ns, before: start)
    // "Cc Priya at", "meine E-Mail ist Sorb at": the first word is the end of the cue.
    func firstEndsCue() -> Bool {
      english && !isListed(first)
        && Self.cueStands(ns, before: m.result.range(withName: "last").location)
    }
    // A name right after an address cue that this pass cannot read ("my email: al taylor at"). The
    // other passes would write only its surname.
    let isNameLeftWhole =
      isCued && !Self.mailboxWords.contains(lower)
      && (isListed(first) || !isOrdinary(first)
        || Self.nameParticles.contains(first.lowercased()))
      && !firstEndsCue()
    guard first.count > 1, last.count > 1, !Self.nameParticles.contains(lower),
      !Self.nameParticles.contains(first.lowercased()),
      !Self.functionWords.contains(lower)
        || (isCapitalised && isListed(first) && Self.functionSurnames.contains(lower)
          && !Self.nameVerbs.contains(first.lowercased())),
      !Self.notMailboxWords.contains(lower), !Self.mailboxWords.contains(lower),
      !Self.placeWords.contains(first.lowercased()), !first.contains("'"), !first.contains("’"),
      isListed(first) || !Self.isAllCapitals(first)
    else { return isNameLeftWhole ? .refused : .notAName }
    var names = [first, last]
    var previous = Self.wordBeforeName(ns, start)
    if isCapitalised {
      // Not on the list. These languages write no noun with a capital, so a capital inside the
      // sentence is a name. German does, so there an address cue must stand before it.
      let isNameByCapital =
        !english && !Self.refusedNames(atWord: atWord).contains(first.lowercased())
        && !Self.isAddressWord(first)
        && (Self.atWordsNeverNamingAWebsite.contains(atWord)
          ? previous?.endsSentence == false : Self.germanCueStands(m, before: start))
      // After an address cue the two words are the mailbox, whatever they are ("email Sunny
      // Vostrik at", "email Customer Care at").
      guard isListed(first) || isNameByCapital || (english && (isCued || !isOrdinary(first)))
      else { return .notAName }
      if firstEndsCue() { return .notAName }
      // "Venmo Priya at gmail.com": the first word of the sentence is no name here.
      if english, !isCued, !isListed(first), isListed(last), previous?.isAfterPunctuation ?? true {
        return .refused
      }
      // "Mark Priya at northwind.com as done": the first word is a verb here.
      if english, !isCued, previous?.isAfterPunctuation ?? true, isListed(last), lower != "smith",
        Self.nameVerbs.contains(first.lowercased()),
        previous != nil || !nothingFollows(m)
      {
        return .refused
      }
      if let word = previous, !word.isAfterPunctuation, Self.startsUppercase(word.text),
        // "the CEO John Smith"
        !Self.isAllCapitals(word.text)
      {
        // "Will John Smith at …", but "Mary Jane Watson at …".
        let isWordOfTheSentence =
          word.opensSentence && isOrdinary(word.text)
          && (!isListed(word.text) || Self.namesAfterCue.contains(word.text.lowercased()))
        if isListed(word.text), isListed(first), !isWordOfTheSentence {
          // A middle name.
          start = word.location
          names.insert(word.text, at: 0)
          previous = Self.wordBeforeName(ns, start)
          isCued = english && Self.cueStands(ns, before: start)
        } else if english, isListed(word.text) || !isOrdinary(word.text), !isWordOfTheSentence {
          // A longer name than this pass reads ("John Dodd Smith").
          return .refused
        }
      }
    } else {
      // Small letters say little: only right after an address cue ("my email is john smith at").
      guard isCued, isListed(first) else { return isNameLeftWhole ? .refused : .notAName }
      // "my email: will taylor at …", but "my email will stay at …".
      if Self.functionWords.contains(first.lowercased()), let word = previous,
        !word.isAfterPunctuation, !Self.cueEnds.contains(word.text.lowercased())
      {
        return .refused
      }
    }

    guard let host = fullNameHost(m, atWord: atWord) else { return .refused }
    let mailbox = Self.plainLetters(
      names.joined().lowercased().filter { $0 != "'" && $0 != "’" }, german: german)
    if let known = Self.savedSpelling(of: mailbox, host: host, saved) {
      return .address(known, start: start)
    }
    if english, !isCued, !SavedEmailAddress.personalMailHosts.contains(host) {
      // A company host: not the person's own website, a work or a brand.
      let labels = host.split(separator: ".").map(String.init)
      let hasLongEnding = SavedEmailAddress.twoLabelEndings.contains(
        labels.suffix(2).joined(separator: "."))
      let isCompanyHost = labels.count == (hasLongEnding ? 3 : 2)
      let word = previous?.text.lowercased() ?? ""
      guard !labels[0].filter({ $0 != "-" }).contains((first + last).lowercased()),
        !Self.fullNameRefusedBefore.contains(word),
        isListed(first)
          || (isCompanyHost && !isOrdinary(last) && !Self.unlistedNameRefusedBefore.contains(word))
      else { return .refused }
    }
    return .address(mailbox + "@" + host, start: start)
  }

  /// An initial, or a word such as "van": the name started before it.
  private static func isInsideName(_ word: String) -> Bool {
    word.trimmingCharacters(in: ["."]).count == 1 || nameParticles.contains(word.lowercased())
  }

  /// The capitalised word that starts a name whose next words are initials or words such as "van".
  private static func givenName(_ ns: NSString, before start: Int) -> String? {
    var word = wordBeforeName(ns, start)
    for _ in 0..<2 {
      guard let inside = word, isInsideName(inside.text) else { break }
      word = wordBeforeName(ns, inside.location)
    }
    guard let word, !word.isAfterPunctuation, startsUppercase(word.text) else { return nil }
    return word.text
  }

  /// Without accents: a mailbox almost never has one ("josenunez@gmail.com"). Text that is not in
  /// Latin letters stays.
  private static func plainLetters(_ mailbox: String, german: Bool) -> String {
    var text = mailbox.precomposedStringWithCanonicalMapping
    let umlauts = german ? [("ä", "ae"), ("ö", "oe"), ("ü", "ue")] : []
    for (letter, plain) in umlauts + [
      ("ß", "ss"), ("ø", "o"), ("æ", "ae"), ("œ", "oe"), ("ł", "l"),
    ] {
      text = text.replacingOccurrences(of: letter, with: plain)
    }
    text = text.folding(options: .diacriticInsensitive, locale: nil)
    return text.utf8.allSatisfy { $0 < 128 } ? text : mailbox
  }

  private struct WordBeforeName {
    let text: String
    let location: Int
    let opensSentence: Bool
    /// The word ends in a mark, so the name does not go on from it.
    let isAfterPunctuation: Bool
    let endsSentence: Bool
  }

  private static func wordBeforeName(_ ns: NSString, _ start: Int) -> WordBeforeName? {
    guard let range = word(ns, endingBefore: start) else { return nil }
    let text = ns.substring(with: range)
    let earlier = word(ns, endingBefore: range.location).map { ns.substring(with: $0) }
    return WordBeforeName(
      text: text, location: range.location,
      opensSentence: earlier?.last.map { ".!?:".contains($0) } ?? true,
      isAfterPunctuation: text.unicodeScalars.last?.properties.isAlphabetic != true,
      endsSentence: text.last.map { ".!?".contains($0) } ?? true)
  }

  private static func isAllCapitals(_ word: String) -> Bool {
    word.count > 1 && word == word.uppercased()
  }

  /// The host as written, or nil when this is not a whole address of one language.
  private func fullNameHost(_ m: Match, atWord: String) -> String? {
    let spoken = m.g("host") ?? ""
    let tld = (m.g("tld") ?? "").lowercased()
    let sign = atWord.hasPrefix("at ") ? "at" : atWord
    let dots = allMatches(#"\s("# + Self.addressDotAlt + #")(?=\s)"#, spoken)
    guard dots.allSatisfy({ Self.isPairedAddressWording(sign, $0) }) else { return nil }
    let host =
      reSub(#"\s+(?:"# + Self.addressDotAlt + #")\s+"#, String(spoken.dropLast(tld.count))) { _ in
        "."
      }.lowercased() + Self.writtenTLD(tld)
    let label = host.prefix { $0 != "." }
    guard !Self.proseHostWords.contains(String(label)), !refusesNeutralJoinedHost(host, m) else {
      return nil
    }
    return host
  }

  private func nothingFollows(_ m: Match) -> Bool {
    let end = m.result.range.location + m.result.range.length
    let rest = m.ns.substring(with: NSRange(location: end, length: min(30, m.ns.length - end)))
    return firstMatch(#"[\p{L}\p{N}]"#, rest) == nil
  }

  /// The one saved address at `host` with the same letters as `mailbox` in the same order, written
  /// apart ("john.smith" for "johnsmith") or without accents. Any other saved mailbox can be a
  /// different person, so it is not a match here.
  private static func savedSpelling(
    of mailbox: String, host: String, _ saved: Set<String>
  ) -> String? {
    guard !saved.isEmpty else { return nil }
    func letters(_ text: some StringProtocol) -> String {
      text.folding(options: .diacriticInsensitive, locale: nil).filter { !"._-".contains($0) }
    }
    let wanted = letters(mailbox)
    let fitting = saved.filter {
      $0.hasSuffix("@" + host) && letters($0.dropLast(host.count + 1)) == wanted
    }
    return fitting.count == 1 ? fitting.first : nil
  }
}
