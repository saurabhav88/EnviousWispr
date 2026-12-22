import Foundation

/// #5556: puts a spoken greeting and a spoken sign-off of an email on their own lines.
///
/// It never adds, drops or reorders a word. It changes white space, the punctuation at the two joins,
/// and the first letter of the body and of the sign-off, which now start a line. When a greeting or a
/// sign-off is not certain, that end of the text stays as it was. Certain means that a pause was
/// heard: a sign-off is a sentence of its own, and a greeting ends with a mark or is followed by
/// words that open a message. Guessing without a pause split ordinary sentences in three separate
/// checks (#5556, 2026-12-21). Behaviour contract:
/// `docs/eval-policy/POLICY-EMAIL-v1.md` E1 to E4.
package enum EmailEnvelope {
  /// The languages that have a word list. Any other language is never laid out.
  package enum Language: String, CaseIterable, Sendable {
    case english = "en"
    case german = "de"
    case french = "fr"
    case spanish = "es"

    /// Accepts a bare code or a regional one ("en-GB").
    package init?(code: String?) {
      guard let base = code?.split(whereSeparator: { $0 == "-" || $0 == "_" }).first else {
        return nil
      }
      self.init(rawValue: base.lowercased())
    }
  }

  package struct Layout: Equatable, Sendable {
    package let text: String
    /// This text got its sign-off lines from us, so the email is finished.
    package let hasSignOff: Bool
  }

  /// Nil when the text has nothing to lay out.
  ///
  /// `startsLine` / `endsLine`: whether the text goes in at the start / the end of a line. A greeting
  /// or a sign-off in the middle of a line is part of what is already written there.
  package static func layout(
    _ text: String, language: Language, startsLine: Bool = true, endsLine: Bool = true
  ) -> Layout? {
    let words = Phrases.of(language)
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    var body = Substring(trimmed)
    let greeted = startsLine ? greeting(in: body, words) : nil
    let greeting = greeted?.isAlreadySet == true ? nil : greeted
    if let greeting { body = greeting.rest }
    let signOff = endsLine ? signOff(in: body, greeting: greeted, words) : nil
    if let signOff { body = signOff.before }
    guard greeting != nil || signOff != nil, body.contains(where: \.isLetter) else { return nil }

    var result = ""
    if let greeting {
      result = greeting.line + "\n\n"
      result +=
        words.lowercasesAfterGreeting && greeting.line.hasSuffix(",")
        ? String(body) : capitalized(body)
    } else {
      result = String(body)
    }
    if let signOff { result += "\n\n" + signOff.lines }
    guard sameWords(trimmed, result) else { return nil }
    // The seam owns the white space around the text.
    return Layout(
      text: String(text.prefix(while: \.isWhitespace)) + result
        + String(text.reversed().prefix(while: \.isWhitespace).reversed()),
      hasSignOff: signOff != nil)
  }

  // MARK: - Greeting

  private struct Greeting {
    let line: String
    let rest: Substring
    let name: String?
    /// A line break already follows. Who was greeted still matters for the sign-off.
    let isAlreadySet: Bool
  }

  private static func greeting(in text: Substring, _ words: Phrases) -> Greeting? {
    let start = text.drop { $0 == "¡" }
    for phrase in words.greetings {
      guard let after = matching(phrase.text, atStartOf: start) else { continue }
      if let greeting = greeting(phrase, after: after, in: text, words) { return greeting }
      return nil
    }
    return nil
  }

  private static func greeting(
    _ phrase: Phrases.Greeting, after: Substring, in text: Substring, _ words: Phrases
  ) -> Greeting? {
    func made(_ end: Substring, name: Substring?) -> Greeting? {
      let rest = end.drop(while: \.isInlineSpace)
      // "Hi Maria... can you call me": never cut between two marks.
      // "Liebe Maria, lieber Tom", "Hi! Hi Tom": the greeting goes on.
      guard let first = rest.first, !".,!?:;…".contains(first),
        !words.greetings.contains(where: {
          matching($0.text, atStartOf: rest.drop(while: { $0 == "¡" })) != nil
        })
      else { return nil }
      var line = String(text[..<end.startIndex])
      if let last = line.last, last.isLetter { line += "," }
      return Greeting(
        line: line, rest: rest, name: name.map(String.init), isAlreadySet: first.isNewline)
    }
    /// The person or group is known. Nil when the greeting may go on after `end`.
    func closed(_ end: Substring, name: Substring?) -> Greeting? {
      let next = end.dropFirst().drop(while: \.isInlineSpace)
      switch end.first {
      case ",":
        // "Maria, Tom and Priya", "à tous, et à toutes".
        guard matching(words.and, atStartOf: next) == nil else { return nil }
        if let second = nameRun(in: next, words) {
          let more = second.rest.drop(while: \.isInlineSpace)
          if more.first == "," { return nil }
          if let last = matching(words.and, atStartOf: more),
            nameRun(in: last.drop(while: \.isInlineSpace), words) != nil
          {
            return nil
          }
        }
        return made(end.dropFirst(), name: name)
      case ".":
        // "M. Dupont,", "John F. Kennedy": the stop belongs to the name.
        let lastWord = name?.split(whereSeparator: \.isWhitespace).last
        guard lastWord?.count != 1 else { return nil }
        if let second = nameRun(in: next, words),
          second.rest.first.map(marks.contains) == true || words.opensMessage(second.rest)
        {
          return nil
        }
        return made(end.dropFirst(), name: name)
      case "!", ":":
        return made(end.dropFirst(), name: name)
      default:
        // No pause was heard: only words that open a message make the end of the greeting clear.
        guard !phrase.needsMark, words.opensMessage(end) else { return nil }
        return made(end, name: name)
      }
    }

    var rest = after
    let pausesFirst = rest.first == ","
    if let mark = rest.first, mark != ",", marks.contains(mark) {
      // "Hi. Sorry, I missed your call": the capital only starts a sentence.
      return phrase.needsName ? nil : made(rest.dropFirst(), name: nil)
    }
    if pausesFirst { rest = rest.dropFirst() }
    rest = rest.drop(while: \.isInlineSpace)

    for group in words.groups {
      guard let end = matching(group, atStartOf: rest) else { continue }
      // "Hi all I need is the invoice", "Hi, team leads, the office is closed".
      guard end.first.map(marks.contains) == true else { return nil }
      return closed(end, name: nil)
    }
    if phrase.anyAddressee, let comma = rest.firstIndex(of: ",") {
      let addressee = rest[..<comma]
      let count = addressee.split(whereSeparator: \.isWhitespace).count
      let first = addressee.prefix(while: \.isLetter).lowercased()
      if (1...5).contains(count), !words.notNames.contains(first),
        !addressee.contains(where: { ".!?:\n".contains($0) })
      {
        return closed(rest[comma...], name: addressee)
      }
    }
    guard var run = nameRun(in: rest, words) else {
      guard pausesFirst, !phrase.needsName else { return nil }
      return made(after.dropFirst(), name: nil)
    }
    // "Hi Maria and Tom,": both are greeted.
    var joined = false
    if let after = matching(words.and, atStartOf: run.rest.drop(while: \.isInlineSpace)),
      let second = nameRun(in: after.drop(while: \.isInlineSpace), words)
    {
      run = second
      joined = true
    }
    // "Hi, Oscar finished": a greeting to Oscar, or news about Oscar. "Hi Oscar Petra": one or two.
    if run.rest.first.map(marks.contains) != true, pausesFirst || joined || run.count > 1 {
      return nil
    }
    return closed(run.rest, name: rest[..<run.rest.startIndex])
  }

  // MARK: - Sign-off

  private struct SignOff {
    let before: Substring
    let lines: String
  }

  private static func signOff(
    in text: Substring, greeting: Greeting?, _ words: Phrases
  ) -> SignOff? {
    // A sign-off is short, so only the last few words can hold one.
    var starts: [Substring.Index] = []
    var index = text.endIndex
    while index > text.startIndex, starts.count < 9 {
      let previous = text.index(before: index)
      if !text[previous].isWhitespace,
        previous == text.startIndex
          || text[text.index(before: previous)].isWhitespace
      {
        starts.append(previous)
      }
      index = previous
    }
    for start in starts.reversed() {
      for phrase in words.signOffs {
        guard let after = words.closing(phrase, atStartOf: text[start...]) else { continue }
        if let signOff = signOff(
          phrase, start: start, after: after, in: text, greeting: greeting, words)
        {
          return signOff
        }
      }
    }
    return nil
  }

  private static func signOff(
    _ phrase: Phrases.SignOff, start: Substring.Index, after: Substring, in text: Substring,
    greeting: Greeting?, _ words: Phrases
  ) -> SignOff? {
    var tail = after
    var name: Substring?
    if tail.contains(where: \.isLetter) {
      let pause = tail.first.flatMap { ",.!".contains($0) ? $0 : nil }
      if pause != nil { tail = tail.dropFirst() }
      // "Best Buy", "Love Island", "Cheers Boston".
      if phrase.isOrdinaryWord, pause != "," { return nil }
      tail = tail.drop(while: \.isInlineSpace)
      guard let run = nameRun(in: tail, words),
        ["", ".", "!"].contains(run.rest.trimmingCharacters(in: .whitespaces))
      else { return nil }
      let signature = tail[..<run.rest.startIndex]
      // "Hi Maria Lopez ... thanks, Maria": still speaking to Maria, not signed by her.
      if let to = greeting?.name, sharesWord(to, String(signature)) { return nil }
      // "See you tomorrow, Maria" says goodbye to Maria, unless someone else was greeted.
      if phrase.saysGoodbye, greeting?.name == nil { return nil }
      name = signature
    } else {
      guard tail.allSatisfy({ ".!,".contains($0) || $0.isWhitespace }), !phrase.isOrdinaryWord
      else { return nil }
    }

    let lead = text[..<start]
    guard let end = lead.lastIndex(where: { !$0.isWhitespace }) else { return nil }
    // Already on its own line.
    guard !lead[end...].contains(where: \.isNewline) else { return nil }
    // "Tom, could you send it? Thanks, Tom", "Tom and Maria, could you": Tom is the reader.
    let sentences = lead.split(whereSeparator: { ".!?…\n".contains($0) })
    if let name,
      sentences.contains(where: {
        let sentence = $0.drop(while: \.isWhitespace)
        guard let comma = sentence.firstIndex(of: ",") else { return false }
        let opening = sentence[..<comma]
        return opening.split(whereSeparator: \.isWhitespace).count <= 5
          && nameRun(in: opening, words) != nil && sharesWord(String(opening), String(name))
      })
    {
      return nil
    }
    var before = String(lead[...end])
    switch lead[end] {
    case "!", "?", "…": break
    case ".":
      // "the report to Dr. Best, Elena": the stop belongs to a title or an initial.
      let last = before.dropLast().split(whereSeparator: { !$0.isLetter }).last ?? ""
      guard last.count != 1 || last.first?.isUppercase != true,
        !words.titles.contains(last.lowercased())
      else { return nil }
    case ",":
      // "That works for me, thanks Maria" thanks Maria. It is a sign-off when someone else was
      // greeted by name, a real sentence comes first, and Maria is not in the message.
      let sentence = sentences.last ?? ""
      guard let name, greeting?.name != nil, !phrase.isOrdinaryWord, !phrase.saysGoodbye,
        !sharesWord(before, String(name)),
        sentence.split(whereSeparator: \.isWhitespace).count >= 4
      else { return nil }
      before.removeLast()
      before += "."
    default: return nil
    }

    var lines = capitalized(text[start..<after.startIndex])
    if let name {
      let keepsBare = words.noCommaAfterSignOff && after.first.map { !",.!".contains($0) } ?? true
      lines += (keepsBare ? "" : ",") + "\n" + name
      if lines.hasPrefix("¡"), tail.contains("!") { lines += "!" }
    } else {
      let mark = after.trimmingCharacters(in: .whitespaces)
      lines += mark == "," ? "" : mark
    }
    return SignOff(before: before[...], lines: lines)
  }

  // MARK: - Shared

  private static let marks: Set<Character> = [",", ".", "!", ":"]

  /// The capitalised words at the start, one to three, with an optional title before them.
  private static func nameRun(
    in text: Substring, _ words: Phrases
  ) -> (count: Int, rest: Substring)? {
    var rest = text
    var count = 0
    // "Herr Prof. Dr. Müller".
    while let after = words.titles.lazy.compactMap({ matching($0, atStartOf: rest) }).first {
      rest = (after.first == "." ? after.dropFirst() : after).drop(while: \.isInlineSpace)
    }
    while count < 3 {
      let start = count == 0 ? rest : rest.drop(while: \.isInlineSpace)
      if count > 0, start.startIndex == rest.startIndex { break }
      let word = start.prefix { $0.isLetter || $0 == "-" || $0 == "'" || $0 == "’" }
      guard let first = word.first, first.isUppercase, !words.notNames.contains(word.lowercased()),
        !word.lowercased().hasPrefix("i'"), !word.lowercased().hasPrefix("i’"),
        start[word.endIndex...].first?.isNumber != true
      else { break }
      count += 1
      rest = start[word.endIndex...]
    }
    return count == 0 ? nil : (count, rest)
  }

  /// The text after `phrase`, when `text` starts with it as whole words. Ignores case.
  fileprivate static func matching(_ phrase: String, atStartOf text: Substring) -> Substring? {
    var rest = text
    for wanted in phrase {
      guard let got = rest.first else { return nil }
      let same =
        wanted == " "
        ? got.isInlineSpace
        : wanted == "'" ? got == "'" || got == "’" : got.lowercased() == wanted.lowercased()
      guard same else { return nil }
      rest = rest.dropFirst()
    }
    if let next = rest.first, next.isLetter || next.isNumber || "'’-@_".contains(next) {
      return nil
    }
    return rest
  }

  private static func capitalized(_ text: some StringProtocol) -> String {
    let lead = text.prefix { "¿¡\"“«(".contains($0) }
    let rest = text[lead.endIndex...]
    // "iPhone", "example.com", "maria@example.com" keep their own first letter.
    let word = rest.prefix { !$0.isWhitespace }.trimmingCharacters(in: .punctuationCharacters)
    if word.dropFirst().contains(where: { $0.isUppercase || ".@/_".contains($0) }) {
      return String(text)
    }
    return lead + rest.prefix(1).uppercased() + rest.dropFirst()
  }

  private static func sharesWord(_ lhs: String, _ rhs: String) -> Bool {
    func words(_ text: String) -> Set<Substring> {
      Set(text.lowercased().split(whereSeparator: { !$0.isLetter }))
    }
    return !words(lhs).isDisjoint(with: words(rhs))
  }

  /// Same words in the same order, ignoring case. Punctuation inside a word counts.
  private static func sameWords(_ lhs: String, _ rhs: String) -> Bool {
    func words(_ text: String) -> [String] {
      text.lowercased().split(whereSeparator: \.isWhitespace)
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",.;")) }
        .filter { !$0.isEmpty }
    }
    return words(lhs) == words(rhs)
  }
}

extension Character {
  fileprivate var isInlineSpace: Bool { isWhitespace && !isNewline }
}

// MARK: - Word lists

extension EmailEnvelope {
  fileprivate struct Phrases: Sendable {
    struct Greeting: Sendable {
      let text: String
      /// "Dear" is not a greeting alone.
      var needsName = false
      /// "Lieber Kaffee als Tee": an ordinary word too, so a pause must follow the name.
      var needsMark = false
      /// "Dear hiring manager,": any few words up to the comma are the person.
      var anyAddressee = false
    }
    struct SignOff: Sendable {
      let text: String
      /// "Best", "love" and "cheers" also start names: "Best Buy". A comma and a name must follow.
      var isOrdinaryWord = false
      /// "See you tomorrow, Maria" can be said to Maria.
      var saysGoodbye = false
    }

    let greetings: [Greeting]
    /// Lowercase ways to address several people.
    let groups: [String]
    let titles: [String]
    let signOffs: [SignOff]
    /// Capitalised words that are never a name here.
    let notNames: Set<String>
    let and: String
    /// After a name with no pause, these start the message. "Will" and "is" are missing on purpose:
    /// "Hi Tom will join us" is news about Tom.
    let openings: [String]
    /// German writes the body after "Hallo Maria," in lower case, and no comma after "Viele Grüße".
    var lowercasesAfterGreeting = false
    var noCommaAfterSignOff = false

    static func of(_ language: Language) -> Phrases {
      switch language {
      case .english: english
      case .german: german
      case .french: french
      case .spanish: spanish
      }
    }

    private static func plain(_ texts: [String]) -> [Greeting] { texts.map { Greeting(text: $0) } }
    private static func formal(_ texts: [String], anyAddressee: Bool = false) -> [Greeting] {
      texts.map {
        Greeting(text: $0, needsName: true, needsMark: true, anyAddressee: anyAddressee)
      }
    }
    private static func clear(_ texts: [String]) -> [SignOff] { texts.map { SignOff(text: $0) } }
    private static func ordinary(_ texts: [String]) -> [SignOff] {
      texts.map { SignOff(text: $0, isOrdinaryWord: true) }
    }
    private static func goodbye(_ texts: [String]) -> [SignOff] {
      texts.map { SignOff(text: $0, saysGoodbye: true) }
    }

    func opensMessage(_ text: Substring) -> Bool {
      let text = text.drop(while: \.isInlineSpace)
      return text.first == "¿" || openings.contains { matching($0, atStartOf: text) != nil }
    }

    /// The text after a closing, also after two in one: "Thanks and best regards".
    func closing(_ phrase: SignOff, atStartOf text: Substring) -> Substring? {
      guard let after = matching(phrase.text, atStartOf: text.drop { $0 == "¡" }) else {
        return nil
      }
      guard let joined = matching(and, atStartOf: after.drop(while: \.isInlineSpace)) else {
        return after
      }
      let second = joined.drop(while: \.isInlineSpace)
      return signOffs.lazy.filter { !$0.isOrdinaryWord }
        .compactMap { matching($0.text, atStartOf: second) }.first ?? after
    }

    private static let english = Phrases(
      greetings: plain([
        "good morning", "good afternoon", "good evening", "hi", "hello", "hey",
      ]) + formal(["dear"], anyAddressee: true),
      groups: [
        "everyone", "everybody", "all", "team", "folks", "guys", "there", "both",
        "ladies and gentlemen",
      ],
      titles: ["dr", "mr", "mrs", "ms", "miss", "prof", "professor", "rev"],
      signOffs: clear([
        "thank you so much", "thank you very much", "thank you again", "thank you bye",
        "thank you", "thanks so much", "thanks very much", "thanks a lot", "thanks again",
        "thanks bye", "many thanks", "thanks", "best regards", "kind regards", "warm regards",
        "with best regards", "with kind regards", "warmest regards", "best wishes", "regards",
        "yours sincerely", "yours truly", "sincerely", "all the best", "much appreciated",
        "respectfully",
      ]) + ordinary(["best", "love", "cheers", "warmly"])
        + goodbye([
          "take care", "talk soon", "speak soon", "see you soon", "see you then", "see you there",
          "see you tomorrow", "see you tonight",
        ]),
      notNames: [
        "i", "a", "an", "the", "this", "that", "these", "those", "it", "it's", "we", "you", "he",
        "she", "they", "my", "our", "your", "can", "could", "would", "will", "should", "do", "does",
        "did", "is", "are", "was", "were", "have", "has", "had", "what", "when", "where", "why",
        "how", "who", "if", "in", "on", "at", "for", "from", "to", "and", "but", "or", "so", "as",
        "just", "please", "thanks", "thank", "yes", "no", "not", "there", "here", "bye", "goodbye",
        "again", "me", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
      ],
      and: "and",
      openings: [
        "i", "i'm", "i've", "i'd", "i'll", "we", "we're", "we've", "can you", "can we", "can i",
        "could you", "could we", "could i", "would you", "will you", "do you", "did you",
        "have you", "are you", "please", "thanks for", "thank you for", "just wanted",
      ])

    private static let german = Phrases(
      greetings: plain([
        "guten morgen", "guten tag", "guten abend", "hallo", "hi", "hey", "moin", "servus",
      ]) + formal(["sehr geehrte", "sehr geehrter", "liebe", "lieber"]),
      groups: ["zusammen", "alle", "ihr lieben", "ihr"],
      titles: ["herr dr", "frau dr", "herr", "frau", "dr", "prof"],
      signOffs: clear([
        "mit freundlichen grüßen", "mit besten grüßen", "freundliche grüße", "viele grüße",
        "liebe grüße", "beste grüße", "herzliche grüße", "schöne grüße", "lg", "vg", "mfg",
        "ganz liebe grüße", "viele liebe grüße", "gruß", "vielen dank im voraus", "vielen dank",
        "danke dir", "danke schön", "danke",
      ]) + goodbye(["bis bald", "bis dann", "alles gute"]),
      notNames: [
        "ich", "wir", "du", "sie", "er", "es", "der", "die", "das", "ein", "eine", "kannst",
        "können", "könntest", "könnten", "ist", "sind", "was", "wann", "wo", "wie", "warum", "wer",
        "wenn", "in", "am", "im", "an", "auf", "für", "und", "aber", "oder", "bitte", "danke", "ja",
        "nein", "nicht", "hier", "heute", "morgen", "grüße", "tschüss", "montag", "dienstag",
        "mittwoch", "donnerstag", "freitag", "samstag", "sonntag",
      ],
      and: "und",
      openings: [
        "ich", "wir", "kannst du", "können wir", "können sie", "könntest du", "könnten wir",
        "könnten sie", "hast du", "haben sie", "bitte", "danke für", "vielen dank für",
      ],
      lowercasesAfterGreeting: true, noCommaAfterSignOff: true)

    private static let french = Phrases(
      greetings: plain(["bonjour", "bonsoir", "salut", "coucou"])
        + formal(["cher", "chère", "chers", "chères"]),
      groups: ["à toutes et à tous", "à tous", "à toutes", "tout le monde", "l'équipe"],
      titles: ["m", "mme", "mlle", "monsieur", "madame", "mademoiselle", "docteur", "dr"],
      signOffs: clear([
        "merci beaucoup", "merci d'avance", "merci encore", "encore merci", "merci",
        "bien cordialement", "cordialement", "sincères salutations", "amicalement", "bien à vous",
        "bien à toi",
      ]) + goodbye(["à bientôt", "à demain", "bonne journée", "bonne soirée", "bises"]),
      notNames: [
        "je", "j'ai", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles", "le", "la", "les",
        "un", "une", "des", "ce", "cette", "c'est", "est", "peux", "peut", "pouvez", "pourrais",
        "pourriez", "que", "quoi", "quand", "où", "comment", "pourquoi", "qui", "si", "dans", "en",
        "pour", "et", "mais", "ou", "merci", "oui", "non", "ici", "lundi", "mardi", "mercredi",
        "jeudi", "vendredi", "samedi", "dimanche",
      ],
      and: "et",
      openings: [
        "je", "j'ai", "nous", "peux-tu", "pouvez-vous", "peut-on", "pourrais-tu", "pourriez-vous",
        "est-ce que", "merci pour",
      ])

    private static let spanish = Phrases(
      greetings: plain(["buenos días", "buenas tardes", "buenas noches", "hola", "buenas"])
        + formal([
          "estimado", "estimada", "estimados", "estimadas", "querido", "querida", "queridos",
          "queridas",
        ]),
      groups: ["a todos", "a todas", "a todos y todas", "equipo", "todos"],
      titles: [
        "señor", "señora", "sr", "sra", "srta", "lic", "ing", "prof", "doctor", "doctora", "dr",
        "dra", "don", "doña",
      ],
      signOffs: clear([
        "muchas gracias de antemano", "muchas gracias", "mil gracias", "gracias de antemano",
        "gracias",
        "saludos cordiales", "un cordial saludo", "un saludo", "saludos", "atentamente",
        "cordialmente",
      ]) + goodbye(["un abrazo", "abrazos", "hasta pronto", "hasta luego", "hasta mañana"]),
      notNames: [
        "yo", "tú", "él", "ella", "nosotros", "ellos", "ellas", "usted", "ustedes", "el", "la",
        "los", "las", "un", "una", "esto", "esta", "este", "es", "son", "está", "puedes", "puede",
        "podrías", "podría", "podemos", "qué", "cuándo", "dónde", "cómo", "por", "quién", "si",
        "en", "para", "y", "pero", "o", "gracias", "sí", "no", "aquí", "te", "me", "lunes",
        "martes", "miércoles", "jueves", "viernes", "sábado", "domingo",
      ],
      and: "y",
      openings: [
        "puedes", "podemos", "podrías", "quería", "necesito", "gracias por",
      ])
  }
}
