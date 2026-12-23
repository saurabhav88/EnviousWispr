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
  private static let germanWordsBeforeName = germanCommandWords.union(germanFunctionWords)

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
      if joinsSavedAddress(name, host: host, savedAddresses, m) { return address }
      guard !isHalfNeutralName(m, name: name, german: german),
        !Self.isFileOrVersionName(name)
      else { return nil }
      let ordinary = words?.contains(name) ?? true
      if german {
        if Self.germanFunctionWords.contains(name) || Self.germanCommandWords.contains(name) {
          return nil
        }
        if Self.germanCueStands(m, before: m.result.range.location) { return address }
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
        && Self.joinsAlone(name, host: host, ordinary: ordinary) ? address : nil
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
    // German: "E-Mail ist Lena Weber at", or a full name.
    guard german else { return false }
    return Self.endsFullName(m, notAfter: Self.germanWordsBeforeName)
      || (!functionWords.contains(previous) && previous != "lautet"
        && Self.germanCueStands(m, before: range.location))
  }

  /// Two capitalised words before an at-word, in a row or around a surname's particles: a full
  /// name, of which only the last word was matched ("Scrivi a Mario Rossi chiocciola gmail.com",
  /// "Mario di Rossi chiocciola gmail.com"). A name with its dot is whole.
  /// `words` are the refused names of the language: one of them, or an address word, is not a
  /// first name ("Escribe Juan arroba").
  static func endsFullName(_ m: Match, notAfter words: Set<String>) -> Bool {
    let name = m.g("name") ?? ""
    guard startsUppercase(name), !name.contains(".") else { return false }
    var token = ""
    var end = m.result.range.location
    // At most two particles stand in a row ("van der Berg", "de la Cruz").
    for _ in 0..<3 {
      guard let range = word(m.ns, endingBefore: end) else { return false }
      token = m.ns.substring(with: range)
      end = range.location
      if !nameParticles.contains(token.lowercased()) { break }
    }
    let previous = token.lowercased()
    guard startsUppercase(token), previous.unicodeScalars.last?.properties.isAlphabetic == true,
      !words.contains(previous), !neutralNameRefusedWords.contains(previous)
    else { return false }
    return !isAddressWord(previous)
  }

  /// "Correo", "Mailadresse", "Indirizzo": a word for the address and not a name.
  static func isAddressWord(_ word: String) -> Bool {
    let lower = word.lowercased()
    return ["mail", "adres", "indiriz", "corre", "conta", "konta", "почт", "пошт"]
      .contains { lower.contains($0) }
  }

  /// Whether a German address cue stands right before `end`.
  static func germanCueStands(_ m: Match, before end: Int) -> Bool {
    let lead = min(end, 40)
    let before = m.ns.substring(with: NSRange(location: end - lead, length: lead))
    return firstMatch(germanCuePattern, before) != nil
  }
}
