import Foundation

/// #5620: a spoken email whose website part already has its dot ("priya at northwind.com") is
/// written as an address, on the English route only.
///
/// The shape is a name, "at" (or "at the rate"), and a host with a written dot and a listed ending.
/// The shape alone cannot tell an address from a sentence about a website (#2770), so an ordered
/// list of checks decides, and the first one that answers wins. The order is part of the behaviour:
/// moving a check changes what joins.
extension InverseTextNormalizer {
  static func wordSet(_ list: String) -> Set<String> { Set(splitWords(list)) }

  // MARK: - Sets another language can reuse

  /// Endings read on a host that already has its dot. Wider than the spoken email list, because the
  /// recogniser committed to the dot. The order is the order of the regex alternation.
  static let joinedAddressEndings: [String] = splitWords(
    """
    com org net io co dev me ai app edu gov uk de fr es it pl nl br pt eu ch at be ca au us in nz za
    jp cn kr mx ar se no dk fi cz ru ua info biz tech studio xyz company online shop store site
    website agency email cloud design group team live life world pro blog news media space digital
    solutions software systems services global health finance law academy education school church
    foundation gov int cat eus gal il tr th vn ph id my sg hk tw ae sa eg gr ro hu bg hr si sk ee
    lv lt is ie lu li mt cy rs by kz ge am az cl pe uy ec ve cr pa tv fm gg vc so sh gl la to im
    """)

  /// Words that are everyday mailbox names at a company's own host.
  static let mailboxWords = wordSet(
    """
    hello info support help contact sales billing jobs careers press admin office team orders
    enquiries inquiries feedback
    """)

  /// Departments. Everyday words in a sentence, so they count only when the phrase stands alone.
  private static let departmentWords = wordSet(
    """
    service marketing management privacy security legal finance media events editor admissions
    training recruitment booking bookings reservations commercial
    """)

  /// Mailboxes a system writes from.
  static let systemMailboxWords = wordSet("noreply no-reply webmaster postmaster")

  /// Whether the host or the text right after it says this is not a whole address: a `www.` or
  /// glued "therate" host, a path, query or port, an apostrophe, or a further spoken "slash",
  /// "dot" or "underscore" word. `tail` is the text after the host.
  static func refusesJoinedHost(_ host: String, tail: String) -> Bool {
    let first = host.lowercased().prefix(while: { $0 != "." })
    return first == "www" || first.hasPrefix("therate")
      || firstMatch(
        #"\A(?:/|[?#:]\w|['’]\w|\s+slash\s+\w|\s+(?:dot|underscore)\s+\w)"#, tail,
        caseInsensitive: false) != nil
  }

  // MARK: - English sets

  private static let functionWords = wordSet(
    """
    a an the this that these those i me you he him she her it we us they them my your his its our
    their mine yours ours who which what whom whose and or but nor so if as than then there here in
    on at to of for from by with about over under up out off down into onto only just also now today
    online available free more less most is am are was were be been being do does did have has had
    will would can could may might must shall should not no yes when where while because one two
    three four five six seven eight nine ten back all any some each every both either live again
    once instead directly please too like
    """)
  /// Function words that are also names once an address cue stands before them.
  private static let namesAfterCue = wordSet("will may mark bill april june august")
  /// Words inside a surname ("Vincent van Gogh"). Shared with the other languages.
  static let nameParticles = wordSet(
    """
    de di da del della dello dei degli du des do dos das van von zu der den dem la las los le el al
    bin ibn af av
    """)
  /// Words in the first host label that make the phrase prose.
  private static let proseHostWords =
    englishProseDomainWords
    .subtracting(wordSet("three four five six seven eight nine ten"))
    .union(wordSet("any every each some no another"))
  /// Words after which the next word is a thing, not a mailbox ("is there storage at gmail.com").
  private static let determiners = proseHostWords.subtracting(["one", "two"])
    .union(wordSet("there more less most free enough extra"))
  private static let personWords = wordSet(
    """
    met meet meeting saw see seeing with from know knows knew interviewed hired ask asked tell told
    give gave remind pay paid call called visit visited join joined joining by work worked
    """)
  private static let webVerbs = wordSet(
    """
    watch download buy get order shop stream find read play book browse check see try search view
    install purchase sell grab rent hear follow explore discover use learn configure deploy run
    build host open visit print scan
    """)
  static let symbolWords = wordSet(
    "dot dash hyphen underscore plus minus point period slash dat punkt punto ponto punt kropka")
  private static let numberWordsBeforeName = wordSet(
    """
    zero oh eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty
    thirty forty fifty sixty seventy eighty ninety hundred thousand
    """)
  private static let dayWords = wordSet(
    """
    monday tuesday wednesday thursday friday saturday sunday january february march april june july
    august september october november december tonight tomorrow yesterday midnight noon
    """)
  /// Words that are not a mailbox even after an address cue.
  static let notMailboxWords = wordSet(
    """
    people everyone anyone someone customers users folks addresses address account accounts
    everybody inbox mail email emails website site page listed registered available shown found
    hosted posted located published register look looking check webmail login signup password
    settings messages calendar drive chat sold visit shop details tickets order orders sign log
    signed logged checkout launch scale cost work home school lunch dinner
    """)
  private static let firstNames = wordSet(
    """
    john mark bill will sue tom sam mike jack rose grace may april june frank rob pat jerry ruth
    jimmy bob nick drew grant dean chase hope faith joy dawn eve iris ivy lily daisy violet heather
    holly penny ginger pearl ruby amber jade crystal victor max rich art gene ray jay guy lance
    miles wade glen dale brad chip clay cliff colt dick don ernest harry jean josh ken lee louis
    martin mason parker peter porter robin rusty sandy scott skip smith stew stu terry tony wally
    warren woody amir anna ariel barney ben benjamin beth billy bobby bonnie brandy brent carl carol
    carter charlie christian christie chuck clarence cole curt deb donna earl eddy fletcher franklin
    fritz ginny graham hank hazel hector henry herb hunter jane jess jill johnny kelly kelvin kent
    kitty kris kyle laurel marc marcel maria matt mick mickey milo molly morris nancy patty perry
    randy rick rod roger roman sally sheila sonny spencer tammy ted timothy victoria willie
    """)
  private static let sayWords = wordSet("say says said saying")
  private static let prepositions = wordSet(
    """
    about across against among around before behind between by for in into inside near of on onto
    over than through to toward towards under versus vs within
    """)
  private static let nameRefusedSuffixes = dottedNameRefusedSuffixes.union(
    wordSet("ppt pptx jpeg gif mp3 mp4 mov dmg htm log exe pkg env local"))

  // MARK: - Patterns

  private static let wordClass = #"[\p{L}\p{N}_]"#
  private static let nameSeparator = #"(?:\.|\s+(?:dot\s+|underscore\s*))"#
  private static let joinedAddressPattern =
    #"(?<![\p{L}\p{N}_.@+'’/-])(?<name>[\p{L}\p{N}][\p{L}\p{N}_+-]*(?:"# + nameSeparator
    + #"[\p{L}\p{N}][\p{L}\p{N}_+-]*){0,5})(?<comma>,?)\s+at(?<rate>\s+the\s+rate(?:\s+of)?)?"#
    + #"(?:(?<=rate)\s*|\s+)(?<host>(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+(?:"#
    + joinedAddressEndings.joined(separator: "|") + #"))(?![\p{L}\p{N}_@-]|\."# + wordClass + ")"

  /// An address cue right before the name ("my email is", "send it to").
  private static let cuePattern =
    #"(?:\be-?mail(?:s|ed|ing)?(?: address| id)?(?: is| me| us| him| her| them| to)?(?: at| on)?"#
    + #"|\b(?:my|the|your|his|her|our) mail is|\bmail id(?: is)?|\baddress is"#
    + #"|\b(?:send|sent|forward|cc|bcc|copy)(?: (?:it|this|that|them|me|us|an e-?mail|a copy))?(?: to)?"#
    + #"|\bwrite(?: me| us)? to|\b(?:reach|contact)(?: (?:me|us|him|her|them|out))?(?: at| on| to)"#
    + #"|\be-?mail(?:-adresse)?(?: ist| lautet)"#
    + #"|\b(?:e-?mail|reach|contact|write|message|reply|questions|line|note)(?: [\p{L}\p{N}_'’]+){1,4} at"#
    + #"|\b(?:send|sent|forward|submit|submitted|e-?mail|e-?mailed|directed|questions|comments|copy|reply|replies|replied|write|wrote)"#
    + #"(?: [\p{L}\p{N}_'’]+){0,5} to)\s*[:,-]?\s*\z"#

  /// Every cue holds one of these, so a window without one skips the slower regex.
  private static let cueTriggers = splitWords(
    "mail address send sent forward cc copy write wrote reach contact message repl question line "
      + "note submit directed comment")
  /// How far back a cue is read. The longest spans eight words, so this never cuts one, and it
  /// keeps a long dictation linear.
  private static let cueWindowWords = 12
  static let previousWordTrim = CharacterSet(charactersIn: ".,;:!?\"()“”")

  // MARK: - Pass

  /// - Parameters:
  ///   - savedAddresses: whole addresses the user saved; that exact mailbox is joined.
  ///   - words: the ordinary-word list. Without it the word before a name counts as ordinary and
  ///     "not an ordinary word" joins nothing.
  func joinedAddresses(
    _ t: String, savedAddresses: Set<String>,
    words: OrdinaryEnglishWords? = .shared
  ) -> String {
    let matches = reMatches(Self.joinedAddressPattern, t)
    guard let ns = matches.first?.ns else { return t }
    let saved = Set(savedAddresses.map { $0.lowercased() })
    var out = ""
    var copied = 0
    var previousJoinEnd: Int?
    for m in matches {
      guard joins(m, previousJoinEnd: previousJoinEnd, saved: saved, words: words) else {
        continue
      }
      let range = m.result.range
      out += ns.substring(with: NSRange(location: copied, length: range.location - copied))
      out +=
        (Self.writtenName(m.g("name") ?? "") + "@" + (m.g("host") ?? "")).lowercased()
      copied = range.location + range.length
      previousJoinEnd = copied
    }
    return out + ns.substring(from: copied)
  }

  /// A spoken "underscore" or "dot" between name labels, written.
  private static func writtenName(_ raw: String) -> String {
    guard raw.utf8.contains(where: { $0 == 32 || $0 < 32 || $0 > 127 }) else { return raw }
    return reSub(#"\s+dot\s+"#, reSub(#"\s+underscore\s*"#, raw) { _ in "_" }) { _ in "." }
  }

  private func joins(
    _ m: Match, previousJoinEnd: Int?, saved: Set<String>, words: OrdinaryEnglishWords?
  ) -> Bool {
    let ns = m.ns
    let start = m.result.range.location
    let end = start + m.result.range.length
    let raw = m.g("name") ?? ""
    let host = (m.g("host") ?? "").lowercased()
    let labels = host.split(separator: ".").map(String.init)
    let rest = ns.substring(with: NSRange(location: end, length: min(60, ns.length - end)))
    let tail = String(String.UnicodeScalarView(rest.unicodeScalars.prefix(30)))
    // 1. Host refusals.
    guard let firstLabel = labels.first, !Self.refusesJoinedHost(host, tail: tail) else {
      return false
    }
    let name = Self.writtenName(raw)
    let lower = name.lowercased()
    // The word before the name, and the one before that.
    let previousRange = Self.word(ns, endingBefore: start)
    let secondRange = previousRange.flatMap { Self.word(ns, endingBefore: $0.location) }
    let previousToken = previousRange.map { ns.substring(with: $0) } ?? ""
    let previous = previousToken.lowercased().trimmingCharacters(in: Self.previousWordTrim)
    // 2. A saved address, unless it is the end of a longer one ("john dash rose at").
    if saved.contains(lower + "@" + host) { return !Self.symbolWords.contains(previous) }
    // 3. A comma after the name, or a function word where the host should be.
    if m.g("comma")?.isEmpty == false || Self.proseHostWords.contains(firstLabel) { return false }

    let secondLast = secondRange.map { ns.substring(with: $0) }
    let secondLastEndsSentence =
      secondLast?.unicodeScalars.last.map { ".!?".unicodeScalars.contains($0) } ?? false
    let broke =
      previousToken.unicodeScalars.last.map { ".!?:;,–—-".unicodeScalars.contains($0) } ?? true

    // "Do you want more? dad77 at gmail.com": a new sentence is not the thing the word counts.
    let followsDeterminer = !broke && Self.determiners.contains(previous)

    let nothingFollows = firstMatch(Self.wordClass, tail) == nil

    // Read only by the checks that need it: it is the slow part.
    var knownCue: Bool?
    func hasCue() -> Bool {
      if let knownCue { return knownCue }
      let answer = Self.cueStands(ns, before: start, previousJoinEnd: previousJoinEnd)
      knownCue = answer
      return answer
    }

    let isRate = m.g("rate") != nil
    if isRate && !hasCue() { return false }
    // 4. Half a name: the name began before what was matched.
    let previousScalarCount = previous.unicodeScalars.count
    if lower.unicodeScalars.count == 1 || Self.symbolWords.contains(previous)
      || Self.numberWordsBeforeName.contains(previous)
      || (previousScalarCount == 1 && !["a", "i", "-", "&"].contains(previous) && !hasCue())
      || Self.isAllDigits(previous)
      || (Self.nameParticles.contains(previous) && !Self.functionWords.contains(previous))
    {
      return false
    }
    func isOrdinary(_ word: String) -> Bool { words?.contains(word) ?? true }
    if !previous.isEmpty, !broke, !hasCue() {
      // Two capitals in a row are a full name, but not when the first one opens a sentence, unless
      // the dictation is only that ("Charlie Brown at gmail.com").
      let capitalMeansName =
        secondLast.map { $0.last.map { !".!?:;".contains($0) } ?? false } ?? nothingFollows
      let capitalisedPair =
        capitalMeansName && Self.startsUppercase(previousToken) && Self.startsUppercase(raw)
      // "Will" and "May" are names too ("ask Will Smith at gmail.com").
      if !Self.functionWords.contains(previous)
        || (Self.namesAfterCue.contains(previous) && capitalisedPair)
      {
        if Self.firstNames.contains(previous) || !isOrdinary(previous) || capitalisedPair {
          return false
        }
      }
      // The cue stands before the rest of the name ("my email is grace hope smith at").
      var extra = previousRange
      for _ in 0..<3 {
        guard let range = extra else { break }
        let word = ns.substring(with: range).lowercased()
        guard word.last?.isPunctuation == false,
          !Self.functionWords.contains(word) || Self.namesAfterCue.contains(word)
        else { break }
        if Self.cueStands(ns, before: range.location) { return false }
        extra = Self.word(ns, endingBefore: range.location)
      }
    }
    // 5. Not a name: a function or number word, a day with no cue, a version, a clock form or a
    // file or domain ending.
    if (Self.functionWords.contains(lower) && !(Self.namesAfterCue.contains(lower) && hasCue()))
      || Self.numberWordsBeforeName.contains(lower) || (Self.dayWords.contains(lower) && !hasCue())
      || Self.isFileOrVersionName(lower)
    {
      return false
    }
    // 6. With no cue, the site's own name ("Kubernetes at kubernetes.io").
    let lettersOfName = lower.filter { $0.isLetter || $0.isNumber || $0 == "_" }
    if lettersOfName == firstLabel.replacingOccurrences(of: "-", with: "") && !hasCue() {
      return false
    }
    // 7. Written shape.
    if name.contains(".") || name.contains("_") { return true }
    // 8. Address cue.
    if hasCue() { return !Self.notMailboxWords.contains(lower) }
    // 9. A host with more labels than a company's own.
    let isTwoPart = SavedEmailAddress.twoLabelEndings.contains(
      labels.suffix(2).joined(separator: "."))
    if labels.count != (isTwoPart ? 3 : 2) { return false }
    // 10. The whole dictation is this phrase.
    let ordinary = isOrdinary(lower)
    if previousRange == nil && nothingFollows {
      return Self.joinsAlone(lower, host: host, ordinary: ordinary)
    }
    // 11. A second "at" before the name.
    if previous == "at" && (Self.mailboxWords.contains(lower) || !ordinary) { return true }
    // 12. "hello", unless "say hello".
    if lower == "hello" {
      return
        !(Self.sayWords.contains(previous)
        || (secondLast.map { Self.sayWords.contains($0.lowercased()) } ?? false))
    }
    // 13. Letters then digits.
    if firstMatch(#"\A[a-z]{2,}[a-z_]*\d{1,4}\z"#, lower, caseInsensitive: false) != nil,
      !followsDeterminer,
      firstMatch("[A-Z]{2}", name, caseInsensitive: false) == nil
    {
      return true
    }
    // 14. A system mailbox.
    if Self.systemMailboxWords.contains(lower) { return !followsDeterminer }
    // 15. Person guard.
    if Self.personWords.contains(previous)
      || (["is", "was", "are", "were"].contains(previous)
        && (secondRange == nil || secondLastEndsSentence))
    {
      return false
    }
    // 16. Personal mail host.
    if SavedEmailAddress.personalMailHosts.contains(host) {
      return
        !(followsDeterminer || Self.notMailboxWords.contains(lower)
        || Self.webVerbs.contains(lower) || Self.mailboxWords.contains(lower))
    }
    // 17. Not an ordinary word. 18. Otherwise it stays as said.
    return !name.contains("-") && !ordinary && !followsDeterminer
      && !Self.webVerbs.contains(previous) && !Self.prepositions.contains(previous)
      && name.unicodeScalars.filter({ ("A"..."Z").contains($0) }).count < 2
  }

  /// Whether a dictation that is only "name at host" is an address. An ordinary word needs a reason
  /// to be a mailbox: "Download at northwind.com" is an instruction. Shared with the other languages.
  static func joinsAlone(_ name: String, host: String, ordinary: Bool) -> Bool {
    if notMailboxWords.contains(name) || webVerbs.contains(name) { return false }
    return !ordinary || mailboxWords.contains(name) || systemMailboxWords.contains(name)
      || departmentWords.contains(name) || firstNames.contains(name)
      || SavedEmailAddress.personalMailHosts.contains(host)
  }

  /// A file or domain name ("report.pdf"), a version or a clock form. `name` is lower-case.
  static func isFileOrVersionName(_ name: String) -> Bool {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count > 1, let last = parts.last, nameRefusedSuffixes.contains(String(last)) {
      return true
    }
    return name.contains(where: { $0.isNumber || $0 == "." })
      && firstMatch(
        #"\A(?:v?\d+(?:\.\d+)*|(?:[a-z]\.)+[a-z])\z"#, name, caseInsensitive: false) != nil
  }

  /// Whether an address cue stands right before `end`: a cue phrase, "cc" opening a sentence, or
  /// the address just joined, which passes its cue along a list.
  private static func cueStands(
    _ ns: NSString, before end: Int, previousJoinEnd: Int? = nil
  ) -> Bool {
    var start = end
    for _ in 0..<cueWindowWords {
      guard let range = word(ns, endingBefore: start) else { break }
      start = range.location
    }
    let before = ns.substring(with: NSRange(location: start, length: end - start))
    let lower = before.lowercased()
    // "cc" holds a trigger itself, but "C C" does not.
    if cueTriggers.contains(where: { lower.contains($0) })
      && firstMatch(cuePattern, before) != nil
    {
      return true
    }
    if lower.contains("c"), firstMatch(#"(?:\A\s*|[.!?]\s*)c\s?c\s+\z"#, before) != nil {
      return true
    }
    // "cc priya at northwind.com and kamil at northwind.com".
    guard let previousJoinEnd, previousJoinEnd >= start else { return false }
    let gap = ns.substring(
      with: NSRange(location: previousJoinEnd, length: end - previousJoinEnd))
    return firstMatch(#"\A\s*(?:,|and|or|,\s*and|,\s*or)\s+\z"#, gap) != nil
  }

  /// The run of non-whitespace that ends at or before `end`, or nil when only whitespace is left.
  static func word(_ ns: NSString, endingBefore end: Int) -> NSRange? {
    func isSpace(_ index: Int) -> Bool {
      Unicode.Scalar(ns.character(at: index))?.properties.isWhitespace ?? false
    }
    var upper = end
    while upper > 0, isSpace(upper - 1) { upper -= 1 }
    var lower = upper
    while lower > 0, !isSpace(lower - 1) { lower -= 1 }
    return upper > lower ? NSRange(location: lower, length: upper - lower) : nil
  }

  static func isAllDigits(_ s: String) -> Bool {
    !s.isEmpty
      && s.unicodeScalars.allSatisfy {
        $0.properties.numericType == .decimal || $0.properties.numericType == .digit
      }
  }

  static func startsUppercase(_ s: String) -> Bool {
    s.unicodeScalars.first?.properties.isUppercase ?? false
  }
}
