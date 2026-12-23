import Foundation

/// #5620: "name at host.tld" on a take that is not English, where the host already has its dot.
///
/// "at" is an everyday word in some of these languages (Danish and Norwegian "jeg tror at
/// gmail.com er nede"), so it joins only on the name's own shape or when the whole dictation is the
/// address. A German take is the exception: German names a website with "auf" or "unter", so "at"
/// (or "ät") is the sign and joins unless something refuses it. A saved address joins on every
/// take. The English route has its own rule (`joinedAddresses`).
extension InverseTextNormalizer {
  /// Function words of the other languages that stand where the name was not heard.
  private static let neutralFunctionWords =
    neutralNameRefusedWords
    .union(russianNameRefusedWords)
    .union(portugueseNameRefusedWords)
    .union(italianNameRefusedWords)

  private static let germanFunctionWords = neutralNameRefusedWords.union(
    wordSet(
      """
      ist sind war nicht mehr mich dich uns euch mir dir ihn ihm sie er es wir ihr auf unter von
      vom zum zur im am hier da dort dann auch noch nur jetzt heute morgen gibt den dem des einen
      einem einer kein keine mein meine dein deine sein seine bin bist hat habe haben steht stehen
      läuft laufen liegt finde findest findet arbeite arbeitet arbeiten mal dazu
      """))

  /// German words that make the next word a thing and not a mailbox ("Das Team at birkwald.de").
  private static let germanDeterminers = wordSet(
    """
    der die das den dem des ein eine einen einem einer kein keine mein meine dein deine sein seine
    ihr ihre euer eure unser unsere
    """)

  private static let germanCommandWords = wordSet(
    """
    schreib schreibe schreiben tippe gib setz setze füge nimm nutze benutze lösche erst zuerst
    danach besuche besuch öffne lies schau kauf bestell e-mail email mail adresse website
    webseite seite konto zeichen symbol
    """)

  /// Nouns that open an address cue, so a capital on them is not half a name.
  private static let germanCueNouns = wordSet(
    "e-mail email mail mailadresse emailadresse e-mailadresse mail-adresse e-mail-adresse adresse")

  private static let germanCuePattern =
    #"(?<![\p{L}\p{N}])(?:an|unter|(?:(?:e-?mail|mail)(?:-?adresse)?|adresse)(?:\s+(?:ist|lautet))?)"#
    + #"\s*:?\s*\z"#

  private static let neutralJoinedPattern =
    #"(?<![\p{L}\p{M}\p{N}_.@+'’/-])(?<name>"# + uLabel + #"(?:(?:\.|\s+"# + neutralAddressDotAlt
    + #"\s+)"# + uLabel + #"){0,5})\s+(?<atw>at|ät)\s+(?<host>(?:"# + uLabel + #"\.)+(?:"#
    + joinedAddressEndings.joined(separator: "|")
    + #"))(?![\p{L}\p{M}\p{N}_@-]|\.[\p{L}\p{N}])"#

  /// - Parameters:
  ///   - german: the take is on the German language route.
  ///   - savedAddresses: lower-cased whole addresses the user saved.
  ///   - words: the ordinary-word list; without it every name counts as ordinary.
  func joinedNeutralAddresses(
    _ t: String, german: Bool, savedAddresses: Set<String>,
    words: OrdinaryEnglishWords? = .shared
  ) -> String {
    reSub(Self.neutralJoinedPattern, t) { m in
      let atWord = (m.g("atw") ?? "").lowercased()
      // "ät" is read as the sign only in German.
      guard german || atWord == "at" else { return nil }
      let host = (m.g("host") ?? "").lowercased()
      guard !refusesNeutralJoinedHost(host, m) else { return nil }
      let spoken = m.g("name") ?? ""
      let name = reSub(#"\s+"# + Self.neutralAddressDotAlt + #"\s+"#, spoken) { _ in "." }
        .lowercased()
      let address = name + "@" + host
      if Self.isSavedAddress(name, host: host, savedAddresses) { return address }
      guard !isHalfNeutralName(m, name: name, german: german),
        !Self.isFileOrVersionName(name)
      else { return nil }
      if german {
        if Self.germanFunctionWords.contains(name) || Self.germanCommandWords.contains(name) {
          return nil
        }
        if Self.germanCueStands(m, before: m.result.range.location) { return address }
        let ordinary = words?.contains(name) ?? true
        let previous = Self.word(m.ns, endingBefore: m.result.range.location)
          .map { m.ns.substring(with: $0).lowercased() }
        if !ordinary || Self.mailboxWords.contains(name) || Self.systemMailboxWords.contains(name),
          !Self.germanDeterminers.contains(previous ?? "")
        {
          return address
        }
      }
      // The name's own shape says mailbox: a dot, an underscore, or letters then digits.
      if name.contains(".") || name.contains("_")
        || firstMatch(#"\A\p{L}+\d{1,4}\z"#, name) != nil
      {
        return address
      }
      let end = m.result.range.location + m.result.range.length
      let rest = m.ns.substring(with: NSRange(location: end, length: min(60, m.ns.length - end)))
      let alone =
        Self.word(m.ns, endingBefore: m.result.range.location) == nil
        && firstMatch(#"[\p{L}\p{N}]"#, rest) == nil
      return alone && !Self.neutralFunctionWords.contains(name)
        && !Self.notMailboxWords.contains(name) ? address : nil
    }
  }

  /// The name began before what was matched.
  private func isHalfNeutralName(_ m: Match, name: String, german: Bool) -> Bool {
    if name.unicodeScalars.count == 1 || Self.startsAfterSpokenDot(m)
      || Self.startsAfterSpokenDash(m)
    {
      return true
    }
    guard let range = Self.word(m.ns, endingBefore: m.result.range.location) else { return false }
    let token = m.ns.substring(with: range)
    let previous = token.lowercased().trimmingCharacters(in: Self.previousWordTrim)
    let functionWords = german ? Self.germanFunctionWords : Self.neutralFunctionWords
    // A dash or bracket standing alone is not a word of the name.
    guard previous.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
    if Self.symbolWords.contains(previous) || Self.isAllDigits(previous)
      || (previous.count == 1 && !functionWords.contains(previous))
    {
      return true
    }
    // Punctuation ends what was before the name. Only for the check below: an initial written
    // with its period ("J. maria.lopez at") is still part of the name.
    if token.unicodeScalars.last.map({ ".!?:;,–—".unicodeScalars.contains($0) }) ?? true {
      return false
    }
    // German: "E-Mail ist Lena Weber at", or two capitalised words in a row.
    guard german, !functionWords.contains(previous), previous != "lautet" else { return false }
    if Self.germanCueStands(m, before: range.location) { return true }
    return !Self.germanCueNouns.contains(previous) && Self.startsUppercase(token)
      && Self.startsUppercase(m.g("name") ?? "")
  }

  /// Whether a German address cue stands right before `end`.
  private static func germanCueStands(_ m: Match, before end: Int) -> Bool {
    let lead = min(end, 40)
    let before = m.ns.substring(with: NSRange(location: end - lead, length: lead))
    return firstMatch(germanCuePattern, before) != nil
  }

  /// A file name, a version or a clock form, refused as in the English rule.
  private static func isFileOrVersionName(_ name: String) -> Bool {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    if parts.count > 1, let last = parts.last, nameRefusedSuffixes.contains(String(last)) {
      return true
    }
    return name.contains(where: { $0.isNumber || $0 == "." })
      && firstMatch(#"\A(?:v?\d+(?:\.\d+)*|(?:[a-z]\.)+[a-z])\z"#, name) != nil
  }
}
