import Foundation

/// A string that is exactly ONE email address, written with `@` or with a spoken "at" (#5620).
package struct SavedEmailAddress: Sendable, Equatable {
  /// Lower-case.
  package let mailbox: String
  /// Lower-case, with at least one dot.
  package let host: String

  /// Endings made of two labels, so `name.co.uk` is as short a host as `name.com`.
  package static let twoLabelEndings: Set<String> = Set(
    ("co.uk org.uk ac.uk gov.uk com.au net.au org.au co.nz co.in com.br co.za com.mx com.ar "
      + "co.jp com.sg com.pl co.il com.tr co.kr com.cn com.hk com.tw")
      .split(separator: " ").map(String.init))

  /// Mail services where people hold personal mailboxes, so a name before one is a mailbox far
  /// more often than not.
  package static let personalMailHosts: Set<String> = Set(
    ("gmail.com googlemail.com yahoo.com yahoo.co.uk ymail.com hotmail.com hotmail.co.uk "
      + "outlook.com live.com msn.com icloud.com me.com mac.com aol.com proton.me "
      + "protonmail.com pm.me fastmail.com hey.com gmx.com gmx.de gmx.net web.de t-online.de "
      + "mail.com zoho.com comcast.net verizon.net btinternet.com orange.fr wanadoo.fr "
      + "laposte.net sfr.fr libero.it uol.com.br bol.com.br terra.com.br wp.pl o2.pl onet.pl "
      + "interia.pl mail.ru yandex.ru qq.com 163.com naver.com rediffmail.com")
      .split(separator: " ").map(String.init))

  /// What stands between the mailbox and the host. A longer form comes before the one inside it;
  /// "at the rate" is how the sign is said in Indian English.
  private static let separators = ["@", " at the rate of ", " at the rate ", " at "]

  package init?(_ text: String) {
    // ASCII first: lowercasing turns some other letters (the Kelvin sign) into ASCII ones.
    guard text.utf8.allSatisfy({ $0 < 128 }) else { return nil }
    let lowered = text.lowercased()
    guard let separator = Self.separators.first(where: { lowered.contains($0) }) else { return nil }
    let parts = lowered.components(separatedBy: separator)
    guard parts.count == 2 else { return nil }
    let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
    func isMade(of extra: String, _ part: some StringProtocol) -> Bool {
      !part.isEmpty && part.allSatisfy { $0.isLetter || $0.isNumber || extra.contains($0) }
    }
    guard isMade(of: "._-+", parts[0]), labels.count > 1,
      labels.allSatisfy({ isMade(of: "-", $0) })
    else { return nil }
    mailbox = parts[0]
    host = parts[1]
  }

  private init(mailbox: String, host: String) {
    self.mailbox = mailbox
    self.host = host
  }

  package var address: String { "\(mailbox)@\(host)" }

  package var writtenForms: [String] {
    let forms = Self.separators.map { mailbox + $0 + host }
    // At any other host this can be a website (`support.verbena.com`).
    let isMailbox =
      Self.personalMailHosts.contains(host) && !InverseTextNormalizer.mailboxWords.contains(mailbox)
    return isMailbox ? forms + formsWithoutSign : forms
  }

  /// This address as an engine writes it when it loses the at-word (#5643).
  private var formsWithoutSign: [String] { [".", "-"].map { mailbox + $0 + host } }

  /// Whether `text` is this address without its sign, also with an accent the engine wrote
  /// (`lucía.verbena.com`).
  package func isWrittenWithoutSign(_ text: String) -> Bool {
    let lower = text.lowercased()
    return [lower, InverseTextNormalizer.plainLetters(lower, german: false)]
      .contains(where: formsWithoutSign.contains)
  }

  /// This address as an engine writes it when its mailbox is said as a name of one to four words,
  /// in any language ("John O'Brien at gmail.com", "José Núñez arroba gmail punto com", #5632).
  package var spacedPattern: String {
    let word = #"[\p{L}\p{M}\p{N}'’.-]+"#
    let at = "(?:at(?: the rate(?: of)?)?|" + InverseTextNormalizer.addressAtAlt + ")"
    let labels = host.split(separator: ".").map {
      NSRegularExpression.escapedPattern(for: String($0))
    }
    return #"(?<![\p{L}\p{N}_.@+'’-])(?="# + word + "(?: " + word + "){0,3} " + at + " )"
      + Self.accentedPattern(mailbox.filter { $0.isLetter || $0.isNumber }) + " " + at + " "
      + labels.joined(separator: #"(?:\.| (?:"# + InverseTextNormalizer.addressDotAlt + ") )")
      + #"(?![\p{L}\p{N}_@-]|\.[\p{L}\p{N}])"#
  }

  /// `letters` with any accents, and with one space or mark between two letters.
  private static func accentedPattern(_ letters: String) -> String {
    let digraphs = ["ae": "[äæ]", "oe": "[öœ]", "ue": "ü", "ss": "ß"]
    let between = #"[ '’._-]?"#
    let characters = Array(letters)
    var pieces: [String] = []
    var index = 0
    while index < characters.count {
      let single = { (letter: Character) in accentedForms[letter] ?? String(letter) }
      if index + 1 < characters.count,
        let joined = digraphs[String(characters[index...index + 1])]
      {
        pieces.append(
          "(?:" + single(characters[index]) + between + single(characters[index + 1]) + "|" + joined
            + ")")
        index += 2
      } else {
        pieces.append(single(characters[index]))
        index += 1
      }
    }
    return pieces.joined(separator: between)
  }

  /// Each plain letter with its accented Latin forms, as a character class.
  private static let accentedForms: [Character: String] = {
    var forms: [Character: String] = ["o": "ø", "l": "ł"]
    for value in UInt32(0xDF)...0x17F {
      guard let scalar = Unicode.Scalar(value) else { continue }
      let letter = String(scalar)
      let plain = letter.folding(options: .diacriticInsensitive, locale: nil)
      if letter == letter.lowercased(), plain != letter, let base = plain.first, base.isASCII {
        forms[base, default: ""] += letter
      }
    }
    return forms.reduce(into: [:]) { $0[$1.key] = "[" + String($1.key) + $1.value + "]" }
  }()

  /// This address with only the initial of the first name, for its name as `spacedPattern` found it
  /// ("Priya Shaw at northwind.com" gives `pshaw@northwind.com`).
  package func withInitial(asSaid spoken: String) -> SavedEmailAddress? {
    // The at-word is looked up with its accents ("zavináč").
    let name = spoken.lowercased().split(separator: " ")
      .prefix { InverseTextNormalizer.addressWordPairs[String($0)] == nil }
      .map { $0.folding(options: .diacriticInsensitive, locale: nil) }
    guard name.count > 1, let initial = name.first?.first else { return nil }
    let surname = name.dropFirst().joined().filter { $0.isLetter || $0.isNumber }
    return SavedEmailAddress(mailbox: String(initial) + surname, host: host)
  }

  /// Whether this older address can be a mishearing of `other`, not a different receiver: in
  /// each half that changed, at most half of the letters differ. The host is compared without
  /// its ending, and a changed host is never a mishearing of a personal mail service.
  package func looksLikeMishearing(of other: SavedEmailAddress) -> Bool {
    if host != other.host, Self.personalMailHosts.contains(host) { return false }
    func isClose(_ a: String, _ b: String) -> Bool {
      CustomWordsImportCompareEngine.editDistance(a, b, cap: max(a.count, b.count) / 2) != nil
    }
    return isClose(mailbox, other.mailbox)
      && isClose(Self.withoutEnding(host), Self.withoutEnding(other.host))
  }

  private static func withoutEnding(_ host: String) -> String {
    let labels = host.split(separator: ".")
    let ending = twoLabelEndings.contains(labels.suffix(2).joined(separator: ".")) ? 2 : 1
    return labels.dropLast(ending).joined(separator: ".")
  }
}
