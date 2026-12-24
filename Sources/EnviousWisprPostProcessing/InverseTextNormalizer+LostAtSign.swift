import EnviousWisprCore
import Foundation

/// #5643: puts back the "@" that the engine wrote as a dot or a hyphen: "Julie Martin arobase gmail
/// point com" arrives as `juliemartin.gmail.com`, "Laura chiocciola verbena punto com" as
/// `laura-verbena.com`.
///
/// Runs after the passes that read an at-word, on every route. No at-word is left to say that this
/// is an address, so something else must: the user's saved addresses, a personal mail service, or
/// an email cue right before it. Without one the text stays: `mail.google.com` and `info.wiara.pl`
/// are websites.
///
/// Known limit: a company address with a single name (`lucia.verbena.com`) stays until the user
/// fixes it once. Whisper drops the mail service of some addresses (`maria.lopez.com` for
/// "maria.lopez@gmail.com"), and `maria@lopez.com` is a finished address of someone else.
extension InverseTextNormalizer {

  // MARK: - Word lists

  /// Host names of a mail service's own machines and pages, never a mailbox there.
  private static let serviceHostWords = wordSet(
    """
    www web webmail mail email mx smtp imap pop pop3 ftp api app login signin signup accounts auth
    sso autodiscover autoconfig caldav carddav protection cdn static
    """)

  /// `mailboxWords` in the languages of `emailCuePattern`.
  private static let neutralMailboxWords = mailboxWords.union(
    wordSet(
      """
      contacto contato contatto contatti kontakt ventas vendas vendite ventes verkauf verkoop
      sprzedaż sprzedaz soporte suporte supporto atendimento atención atencion reservas reservations
      réservations prenotazioni reservierung reserveringen rezerwacje büro buero bureau oficina
      escritorio escritório ufficio biuro kantoor service accueil recepción recepcion receção
      rezeption receptie recepcja réception reception administración administracion amministrazione
      administration sekretariat secretaría secretaria segreteria secrétariat secretariat facturación
      facturacion facturation rechnung fatture facturen pedidos commandes ordini bestellung
      bestellingen zamówienia zamowienia hola bonjour hallo ciao empleo bewerbung
      """))

  /// "Write to", or an email word with or without "is", right before the address, in Spanish,
  /// Portuguese, French, Italian, German, Dutch and Polish. "The address is" is no cue: it names a
  /// website as often.
  private static let emailCuePattern: String = {
    let between = #"(?:\s+[^\s.!?;:]+)"#
    let writeTo = [
      #"(?:escr[ií]b|escrev|escrit|scriv|[ée]cri|mand|env[ií](?!ron)|envo[iy]|invi[ao])\p{L}*(?:-\p{L}+)*"#
        + between + #"{0,5}?\s+(?:a|al|ao|para|à|ad)"#,
      #"(?:schreib|schick|send|mail)\p{L}*"# + between + #"{0,5}?\s+an"#,
      #"(?:mail|schrij[fv]|stuur|stur)\p{L}*"# + between + #"{0,5}?\s+(?:naar|aan)"#,
      #"(?:(?:na|od)?pis|wyśl|wysł|wysył|prześl)\p{L}*"# + between
        + #"{0,5}?\s+(?:na|do)(?:\s+adres)?"#,
    ]
    let emailIs =
      #"[\p{L}'’-]*(?:mail|correo|courriel|mejl)[\p{L}-]*(?:"# + between
      + #"{0,4}?\s+(?:es|é|è|est|ist|is|to|jest|lautet))?"#
    return #"(?<![\p{L}\p{N}-])(?:"# + (writeTo + [emailIs]).joined(separator: "|")
      + #")\s*:?\s*\z"#
  }()

  /// "An lena.winter.web.de schreiben": the verb stands after the address.
  private static let verbAfterAddressPattern =
    #"\A(?:\s+[^\s.!?;:]+){0,3}?\s+(?:schreib|schick|send|mail|schrijv|stur)\p{L}*"#

  /// A word that makes the cue one for a website ("el correo dice que la web es").
  private static let websiteWordPattern =
    #"(?<!\p{L})(?:sit(?:e|es|io|o)|web\p{L}*|p[áa]gin\p{L}*|\p{L}*seite|page|stron\p{L}*|url|liens?|enlace|link)(?!\p{L})"#

  private static let lostAtPattern =
    #"(?<![\p{L}\p{M}\p{N}_.@+/:'’\\-])"# + uLabel + #"(?:\."# + uLabel + #"){0,4}\.(?:"#
    + neutralDottedTLDAlt + #")(?![\p{L}\p{M}\p{N}_@-]|\.[\p{L}\p{N}])"#

  /// In bytes (RFC 5321). It also bounds the work: a token has one reading per dot and hyphen.
  private static let longestAddress = 254

  /// At-words long enough to be seen inside another word ("marekmałpa", and in a host
  /// "paolo-chiocciolalibero.it").
  private static let longAtWords = addressWordPairs.keys.filter { $0.count > 2 }

  // MARK: - Pass

  private enum MailService {
    /// Every name before the host is a mailbox, except the service's own.
    case mailOnly
    /// The host has news and shop pages too (`sport.interia.pl`).
    case portal
  }

  /// One dot or hyphen of a host read as the sign.
  private struct LostAtReading {
    let name: String
    let host: String
    let isDot: Bool
    var isOneWord: Bool { !name.contains(where: { ".-_".contains($0) }) }
  }

  /// - Parameters:
  ///   - german: the take is on the German language route.
  ///   - savedAddresses: lower-cased whole addresses the user saved.
  func lostAtSignAddresses(
    _ t: String, english: Bool, german: Bool = false, savedAddresses: Set<String>
  ) -> String {
    reSub(Self.lostAtPattern, t) { m in
      let token = m.whole.lowercased()
      guard token.utf8.count <= Self.longestAddress else { return nil }
      let readings = token.indices.filter { token[$0] == "." || token[$0] == "-" }.map {
        LostAtReading(
          name: String(token[..<$0]), host: String(token[token.index(after: $0)...]),
          isDot: token[$0] == ".")
      }.filter { $0.host.contains(".") }
      guard !readings.isEmpty, !refusesNeutralJoinedHost(token, m),
        !Self.startsAfterSpokenDot(m), !Self.startsAfterSpokenDash(m),
        !Self.startsInsideSpokenLink(m), !Self.followsLongAtWord(m),
        !Self.longAtWords.contains(where: { token.contains($0) })
      else { return nil }
      let isSurname = Self.followsFirstName(m)
      let isCued =
        english ? Self.cueStands(m.ns, before: m.result.range.location) : Self.emailCueStands(m)

      for reading in readings where !(isSurname && reading.isOneWord) {
        let mailbox = Self.plainLetters(reading.name, german: german)
        // The last form is the one a hand fix is learned by (`isWrittenWithoutSign`).
        let known = [
          "\(reading.name)@\(reading.host)", "\(mailbox)@\(reading.host)",
          Self.plainLetters(reading.name, german: false) + "@"
            + Self.plainLetters(reading.host, german: false),
        ].first(where: savedAddresses.contains)
        // `support.verbena.com` is a website too.
        let isEverydayWord =
          Self.neutralMailboxWords.contains(reading.name)
          || Self.serviceHostWords.contains(reading.name)
        if let known, isCued || !isEverydayWord { return known }
      }

      let found: LostAtReading?
      if let (reading, service) = Self.mailServiceReading(readings) {
        found = Self.isMailbox(reading, at: service, isCued: isCued) ? reading : nil
      } else {
        found = isCued && !english ? Self.companyReading(readings) : nil
      }
      guard let found, !(isSurname && found.isOneWord) else { return nil }
      return Self.plainLetters(found.name, german: german) + "@" + found.host
    }
  }

  /// Whether this pass can read `text` as an address the user saved. A mailbox with a plus, or a
  /// host with a rare ending or an at-word in it, stays with the learned-word check.
  static func canReadLostSign(_ text: String) -> Bool {
    let lower = text.lowercased()
    return firstMatch(lostAtPattern, lower) == lower && lower.utf8.count <= longestAddress
      && !longAtWords.contains(where: lower.contains)
  }

  // MARK: - Personal mail services

  private static func mailServiceReading(
    _ readings: [LostAtReading]
  ) -> (LostAtReading, MailService)? {
    for reading in readings {
      if let service = mailService(reading.host) { return (reading, service) }
    }
    return nil
  }

  private static func mailService(_ host: String) -> MailService? {
    let labels = host.split(separator: ".").map(String.init)
    let isNational =
      labels.count == 2 || (labels.count == 3 && ["co", "com"].contains(labels[1]))
    switch labels[0] {
    case "gmail", "googlemail", "icloud", "ymail", "protonmail":
      return host == labels[0] + ".com" ? .mailOnly : nil
    case "hotmail", "outlook": return isNational ? .mailOnly : nil
    case "yahoo", "live", "gmx": return isNational ? .portal : nil
    // Engines write "hotmail.com" as `mail.com` when they lose the sign, so a name before it is
    // not proof (#5643, French).
    case "mail": return nil
    default: return PersonalMailHosts.all.contains(host) ? .portal : nil
    }
  }

  private static func isMailbox(
    _ reading: LostAtReading, at service: MailService, isCued: Bool
  ) -> Bool {
    let parts = reading.name.split(whereSeparator: { ".-_".contains($0) }).map(String.init)
    guard !parts.contains(where: serviceHostWords.contains), !isFileOrVersionName(reading.name)
    else { return false }
    if isCued || startsWithFirstName(reading.name) { return true }
    guard case .mailOnly = service else { return false }
    // `calendar.` and `es.` are pages of the service.
    return !reading.isOneWord
      || (reading.name.count > 2 && !neutralMailboxWords.contains(reading.name)
        && OrdinaryEnglishWords.shared?.contains(reading.name) == false)
  }

  // MARK: - Any other host, after a cue

  /// An everyday mailbox (`info.verbena.es`), a name of two words (`eva.sol.verbena.es`), or a
  /// first name with a hyphen (`laura-verbena.com`), before the shortest host.
  private static func companyReading(_ readings: [LostAtReading]) -> LostAtReading? {
    let shortest = readings.filter { reading in
      let labels = reading.host.split(separator: ".")
      let isLong = SavedEmailAddress.twoLabelEndings.contains(
        labels.suffix(2).joined(separator: "."))
      return labels.count == (isLong ? 3 : 2)
    }
    // A dot before the host wins over a hyphen inside it (`info.verbena-sol.com`).
    guard let reading = shortest.first(where: \.isDot) ?? shortest.first,
      reading.host != "mail.com"
    else { return nil }
    if neutralMailboxWords.contains(reading.name) { return reading }
    let words = reading.name.split(separator: ".").map(String.init)
    guard startsWithFirstName(reading.name), !words.contains(where: serviceHostWords.contains)
    else { return nil }
    if reading.isDot { return words.count == 2 ? reading : nil }
    // `marie-claire.fr` is one name.
    let next = String(reading.host.prefix { $0 != "." && $0 != "-" })
    return reading.isOneWord && !firstNames.contains(next) ? reading : nil
  }

  // MARK: - Text around it

  private static func startsWithFirstName(_ name: String) -> Bool {
    let first = String(name.prefix { $0.isLetter })
    return firstNames.contains(first) || firstNames.contains(plainLetters(first, german: false))
  }

  /// "Juan Pérez.gmail.com": the surname alone would be someone else's mailbox.
  private static func followsFirstName(_ m: Match) -> Bool {
    guard let word = wordBeforeName(m.ns, m.result.range.location), !word.isAfterPunctuation else {
      return false
    }
    return startsUppercase(word.text) && firstNames.contains(word.text.lowercased())
  }

  /// "ana arroba silva.gmail.com": the sign was heard, and an earlier pass refused it.
  private static func followsLongAtWord(_ m: Match) -> Bool {
    guard let range = word(m.ns, endingBefore: m.result.range.location) else { return false }
    return longAtWords.contains(m.ns.substring(with: range).lowercased())
  }

  /// The host of a link that the link passes left as said ("https deux points barre oblique barre
  /// oblique lucia.verbena.com deux points 8443").
  private static func startsInsideSpokenLink(_ m: Match) -> Bool {
    let start = m.result.range.location
    let lead = min(start, 24)
    let before = m.ns.substring(with: NSRange(location: start - lead, length: lead))
    return firstMatch(spokenLinkBeforePattern, before) != nil
  }

  private static let spokenLinkBeforePattern =
    #"(?<![\p{L}\p{N}])(?:https?|"# + phraseAlt(["slash"] + spokenURLWords.flatMap(\.slash))
    + #"),?\s+\z"#

  private static func emailCueStands(_ m: Match) -> Bool {
    let start = m.result.range.location
    let lead = min(start, 90)
    let before = m.ns.substring(with: NSRange(location: start - lead, length: lead))
    if let cue = firstMatch(emailCuePattern, before) {
      return firstMatch(websiteWordPattern, cue) == nil
    }
    guard firstMatch(#"(?<!\p{L})(?:an|naar|aan)\s+\z"#, before) != nil else { return false }
    let end = start + m.result.range.length
    let after = m.ns.substring(with: NSRange(location: end, length: min(60, m.ns.length - end)))
    return firstMatch(verbAfterAddressPattern, after) != nil
  }
}
