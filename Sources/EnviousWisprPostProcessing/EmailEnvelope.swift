import Foundation

/// #5556: puts a spoken greeting and a spoken sign-off of an email on their own lines.
///
/// It never adds, drops or reorders a word. It changes white space, the punctuation at the two joins,
/// and the first letter of the body and of the sign-off, which now start a line. When a greeting or a
/// sign-off is not certain, that end of the text stays as it was. Behaviour contract:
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
    let greeting = startsLine ? greeting(in: body, words) : nil
    if let greeting { body = greeting.rest }
    let signOff = endsLine ? signOff(in: body, greeting: greeting, words) : nil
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
      // What follows on the next line is already laid out.
      guard let rest = body(after: end) else { return nil }
      var line = String(text[..<end.startIndex])
      if let last = line.last, last.isLetter { line += "," }
      return Greeting(line: line, rest: rest, name: name.map(String.init))
    }

    var rest = after
    var pausedBeforeName = false
    if let mark = rest.first, marks.contains(mark) {
      let next = rest.dropFirst()
      let candidate = nameRun(in: next.drop(while: \.isInlineSpace), words)
      let closesName = candidate.map { $0.rest.first.map(marks.contains) == true } ?? false
      if mark != ",", !(closesName && candidate?.count == 1) {
        // "Hi. The meeting moved": the capital only starts a sentence.
        return phrase.needsName ? nil : made(next, name: nil)
      }
      if !closesName {
        // "Hi, Oscar finished": a greeting to Oscar, or news about Oscar.
        guard candidate == nil, !phrase.needsName else { return nil }
        return made(next, name: nil)
      }
      rest = next
      pausedBeforeName = true
    }
    rest = rest.drop(while: \.isInlineSpace)

    for group in words.groups {
      guard let end = matching(group, atStartOf: rest) else { continue }
      if let mark = end.first, marks.contains(mark) { return made(end.dropFirst(), name: nil) }
      return phrase.needsMark ? nil : made(end, name: nil)
    }
    if phrase.formal, let comma = rest.firstIndex(of: ",") {
      let addressee = rest[..<comma]
      let count = addressee.split(whereSeparator: \.isWhitespace).count
      let first = addressee.prefix(while: \.isLetter).lowercased()
      if (1...5).contains(count), !words.notNames.contains(first),
        !addressee.contains(where: { ".!?:\n".contains($0) })
      {
        return made(rest[rest.index(after: comma)...], name: addressee)
      }
    }
    guard var run = nameRun(in: rest, words) else { return nil }
    var joined = false
    // "Hi Maria and Tom,": both are greeted.
    if let after = matching(words.and, atStartOf: run.rest.drop(while: \.isInlineSpace)),
      let second = nameRun(in: after.drop(while: \.isInlineSpace), words)
    {
      run = second
      joined = true
    }
    let name = rest[..<run.rest.startIndex]
    if let mark = run.rest.first, marks.contains(mark) {
      let end = run.rest.dropFirst()
      // "Hi Maria, Tom, can you": two people. Leave it.
      if mark == ",", let second = nameRun(in: end.drop(while: \.isInlineSpace), words),
        second.rest.first == ","
      {
        return nil
      }
      return made(end, name: name)
    }
    // No pause was heard. One capitalised word is a name; two can be a name and the next sentence.
    guard !phrase.needsMark, !pausedBeforeName, !joined, run.rest.first?.isInlineSpace == true
    else { return nil }
    if run.count == 2 {
      // "Hi Oscar Petra finished it": the second name does something, so it starts the message.
      let first = rest.prefix { !$0.isWhitespace }
      guard first.allSatisfy(\.isLetter), words.isAboutSomeone(run.rest) else { return nil }
      return made(rest[first.endIndex...], name: first)
    }
    let next = run.rest.drop(while: \.isInlineSpace).prefix(while: \.isLetter)
    // A capital here starts the message when the word is never a name: "Hi Maria The plan is ready".
    guard run.count == 1, let initial = next.first,
      initial.isLowercase || words.notNames.contains(next.lowercased()),
      next != words.and, !words.verbsAboutName.contains(String(next))
    else { return nil }
    return made(run.rest, name: name)
  }

  /// Nil when nothing follows, or when a line break already follows.
  private static func body(after end: Substring) -> Substring? {
    let rest = end.drop(while: \.isInlineSpace)
    guard let first = rest.first, !first.isNewline else { return nil }
    return rest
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
    // The longest one wins: "Best regards, Elena", not "regards, Elena".
    for start in starts.reversed() {
      for phrase in words.signOffs {
        guard let after = matching(phrase.text, atStartOf: text[start...]) else { continue }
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
    let spoken = text[start..<after.startIndex]
    var name: Substring?
    if tail.contains(where: \.isLetter) {
      var pause = tail.first
      if let mark = tail.first, ",.!".contains(mark) {
        tail = tail.dropFirst()
      } else {
        pause = nil
      }
      tail = tail.drop(while: \.isInlineSpace)
      guard let run = nameRun(in: tail, words),
        run.rest.allSatisfy({ $0 == "." || $0 == "!" || $0.isWhitespace })
      else { return nil }
      name = tail[..<run.rest.startIndex]
      // "Hi Julia ... thanks, Julia": still speaking to Julia, not signed by her.
      if let to = greeting?.name, let name, to.caseInsensitiveCompare(String(name)) == .orderedSame
      {
        return nil
      }
      // "I told him many thanks. Tom": the stop ends that sentence, so one must end before it too.
      if pause == ".", phrase.needsName || !text[..<start].hasSentenceEnd { return nil }
    } else {
      guard tail.allSatisfy({ ".!,".contains($0) || $0.isWhitespace }) else { return nil }
      // "Take care" and "best" alone need a sentence of their own, or a greeting before them.
      guard !phrase.needsName || greeting != nil || text[..<start].hasSentenceEnd else {
        return nil
      }
    }

    let lead = text[..<start]
    guard let end = lead.lastIndex(where: { !$0.isWhitespace }) else { return nil }
    // Already on its own line.
    guard !lead[end...].contains(where: \.isNewline) else { return nil }
    var before = String(lead[...end])
    switch lead[end] {
    case ".", "!", "?", "…": break
    case ",", ";":
      // "No, thanks" is an answer. A name, or a greeting and a real sentence, make it a sign-off.
      let sentence = before.split(whereSeparator: { ".!?\n".contains($0) }).last ?? ""
      let said = sentence.split(whereSeparator: \.isWhitespace)
      guard said.count >= (name != nil ? 3 : greeting != nil ? 5 : 8),
        // "If you walk home, take care" and "I said no, thanks" are whole sentences.
        name != nil
          || !phrase.needsName && (greeting != nil || phrase.isThanks)
            && !words.keeps(said.last, with: phrase, named: false)
      else { return nil }
      before.removeLast()
      before += "."
    default:
      // No pause was heard. With no name, only thanks after a greeting is clear enough.
      let said = before.split(whereSeparator: \.isWhitespace)
      guard lead[end].isLetter || lead[end].isNumber,
        name != nil
          ? phrase.allowsNoPause(as: spoken, afterGreeting: greeting != nil)
          : greeting != nil && phrase.isThanks && said.count >= 4,
        !words.keeps(said.last, with: phrase, named: name != nil)
      else { return nil }
      before += "."
    }

    var lines = capitalized(spoken)
    if let name {
      let keepsBare = words.noCommaAfterSignOff && after.first.map { !",.!".contains($0) } ?? true
      lines += (keepsBare ? "" : ",") + "\n" + name
    } else if let mark = after.first(where: { ".!".contains($0) }) {
      lines.append(mark)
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
    for title in words.titles {
      guard let after = matching(title, atStartOf: rest) else { continue }
      rest = (after.first == "." ? after.dropFirst() : after).drop(while: \.isInlineSpace)
      break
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
  private static func matching(_ phrase: String, atStartOf text: Substring) -> Substring? {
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
    return lead + rest.prefix(1).uppercased() + rest.dropFirst()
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

extension Substring {
  fileprivate var hasSentenceEnd: Bool {
    last { !$0.isWhitespace }.map { ".!?…".contains($0) } ?? false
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
      var formal = false
    }
    struct SignOff: Sendable {
      let text: String
      /// "Take care" and "best" end ordinary sentences too.
      var needsName = false
      /// When it is safe to read as a sign-off although no pause was heard before it.
      var withoutPause = Pause.always

      enum Pause { case always, afterGreeting, never }

      /// "Thanks" ends a message without a name. "Regards" with no name can be the last word of a
      /// sentence: "give them my regards".
      var isThanks = false

      /// A capital in the middle of a sentence is a name: "at Best Buy".
      func allowsNoPause(as spoken: Substring, afterGreeting: Bool) -> Bool {
        switch withoutPause {
        case .always: true
        case .afterGreeting: afterGreeting && spoken.first?.isLowercase == true
        case .never: false
        }
      }
    }

    let greetings: [Greeting]
    /// Lowercase ways to address several people.
    let groups: [String]
    let titles: [String]
    let signOffs: [SignOff]
    /// Capitalised words that are never a name here.
    let notNames: Set<String>
    /// Words before "thanks" that make it part of the sentence.
    let carriesOn: Set<String>
    /// More of them, for "best Tom" and for thanks with no name: "it works best", "I'm fine, thanks".
    var carriesOnUnlessSigned: Set<String> = []
    let and: String
    /// After a name with no pause, these make it a sentence about the name: "Hello world is".
    let verbsAboutName: Set<String>
    /// "Petra can bring it" is about Petra. "Mary Jane can the team" asks Mary Jane, because one of
    /// `determiners` follows the helper. Empty: two names stay together.
    var helpers: Set<String> = []
    var determiners: Set<String> = []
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
    private static func formal(_ texts: [String]) -> [Greeting] {
      texts.map { Greeting(text: $0, needsName: true, needsMark: true, formal: true) }
    }
    private static func clear(_ texts: [String]) -> [SignOff] { texts.map { SignOff(text: $0) } }
    private static func named(
      _ texts: [String], withoutPause: SignOff.Pause = .never
    ) -> [SignOff] {
      texts.map { SignOff(text: $0, needsName: true, withoutPause: withoutPause) }
    }

    private static func thanks(_ texts: [String]) -> [SignOff] {
      texts.map { SignOff(text: $0, isThanks: true) }
    }

    /// Whether `word`, just before the closing, makes the closing part of the sentence.
    func keeps(_ word: Substring?, with phrase: SignOff, named: Bool) -> Bool {
      let word = word.map { $0.trimmingCharacters(in: .punctuationCharacters).lowercased() } ?? ""
      let isClear = named && phrase.withoutPause == .always
      return carriesOn.contains(word) || (!isClear && carriesOnUnlessSigned.contains(word))
    }

    /// Whether `text` says what the person named just before it does: "finished the report".
    func isAboutSomeone(_ text: Substring) -> Bool {
      let next = text.split(whereSeparator: \.isWhitespace).prefix(2).map(String.init)
      guard next.count == 2, !helpers.isEmpty else { return false }
      let pointsAt = determiners.contains(next[1].lowercased())
      if helpers.contains(next[0]) { return !pointsAt && next[1].first?.isLowercase == true }
      if next[0].hasSuffix("ed") { return pointsAt && !["attached", "enclosed"].contains(next[0]) }
      return verbsAboutName.contains(next[0])
    }

    private static let english = Phrases(
      greetings: plain([
        "good morning", "good afternoon", "good evening", "hi", "hello", "hey",
      ]) + formal(["dear"]),
      groups: ["everyone", "everybody", "all", "team", "folks", "guys", "there", "both"],
      titles: ["dr", "mr", "mrs", "ms", "miss", "prof", "professor"],
      signOffs: thanks([
        "thank you so much", "thank you very much", "thank you again", "thank you bye",
        "thank you", "thanks so much", "thanks very much", "thanks a lot", "thanks again",
        "thanks bye", "many thanks", "thanks", "cheers",
      ])
        + clear([
          "best regards", "kind regards", "warm regards", "best wishes", "regards",
          "yours sincerely", "yours truly", "sincerely", "talk soon", "speak soon",
        ])
        + named(
          [
            "all the best", "best", "take care", "see you soon", "see you then", "see you there",
            "see you tomorrow", "see you tonight",
          ], withoutPause: .afterGreeting)
        + named(["much appreciated", "warmly", "respectfully", "love"]),
      notNames: [
        "i", "a", "an", "the", "this", "that", "these", "those", "it", "it's", "we", "you", "he",
        "she", "they", "my", "our", "your", "can", "could", "would", "will", "should", "do", "does",
        "did", "is", "are", "was", "were", "have", "has", "had", "what", "when", "where", "why",
        "how", "who", "if", "in", "on", "at", "for", "from", "to", "and", "but", "or", "so", "as",
        "just", "please", "thanks", "thank", "yes", "no", "not", "there", "here", "bye", "goodbye",
        "again", "me", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
      ],
      carriesOn: [
        "say", "says", "said", "saying", "my", "our", "his", "her", "their", "your", "a", "the",
        "of", "to", "with", "and", "or", "for", "no", "many", "big", "send", "sends", "give",
        "gives", "get", "got", "is", "was", "be", "as", "that", "in", "not", "but", "warmest",
        "kindest", "sincere", "deepest", "heartfelt", "special", "huge",
      ],
      carriesOnUnlessSigned: [
        "are", "were", "at", "it's", "that's", "very", "next", "second", "work", "works", "worked",
        "look", "looks", "sound", "sounds", "fit", "fits", "do", "does", "did", "know", "knows",
        "like", "likes", "what", "please", "will", "can", "i'll", "we'll", "i", "we", "him", "them",
        "you", "us", "me", "owe", "gave", "from", "by", "new", "called", "yes", "fine", "good",
        "okay", "ok",
      ],
      and: "and", verbsAboutName: ["is", "was", "has", "had", "says", "said", "needs", "wants"],
      helpers: ["can", "could", "will", "would", "should", "is", "was", "has", "had"],
      determiners: [
        "i", "you", "we", "he", "she", "it", "they", "this", "that", "these", "those", "there",
        "the", "a", "an", "my", "your", "our", "his", "her", "their", "someone", "somebody",
        "anyone", "anybody", "everyone", "everybody", "anything", "something", "everything", "all",
        "any", "some", "one", "people",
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
      ]) + thanks(["vielen dank", "danke dir", "danke schön", "danke"])
        + named(["bis bald", "bis dann", "gruß", "alles gute"]),
      notNames: [
        "ich", "wir", "du", "sie", "er", "es", "der", "die", "das", "ein", "eine", "kannst",
        "können", "könntest", "könnten", "ist", "sind", "was", "wann", "wo", "wie", "warum", "wer",
        "wenn", "in", "am", "im", "an", "auf", "für", "und", "aber", "oder", "bitte", "danke", "ja",
        "nein", "nicht", "hier", "heute", "morgen", "grüße", "tschüss", "montag", "dienstag",
        "mittwoch", "donnerstag", "freitag", "samstag", "sonntag",
      ],
      carriesOn: [
        "sagen", "sagt", "sagte", "mein", "meinen", "unser", "unseren", "ein", "einen", "der",
        "den", "die", "und", "oder", "mit", "für", "zu", "nein", "ist", "war", "als", "nicht",
      ],
      and: "und", verbsAboutName: ["ist", "war", "hat", "hatte", "sagt", "sagte"],
      lowercasesAfterGreeting: true, noCommaAfterSignOff: true)

    private static let french = Phrases(
      greetings: plain(["bonjour", "bonsoir", "salut", "coucou"])
        + formal(["cher", "chère", "chers", "chères"]),
      groups: ["à toutes et à tous", "à tous", "à toutes", "tout le monde", "l'équipe"],
      titles: ["monsieur", "madame", "mademoiselle", "docteur", "dr"],
      signOffs: thanks(["merci beaucoup", "merci d'avance", "merci encore", "merci"])
        + clear([
          "bien cordialement", "cordialement", "sincères salutations", "amicalement", "bien à vous",
          "bien à toi",
        ]) + named(["à bientôt", "à demain", "bonne journée", "bonne soirée", "bises"]),
      notNames: [
        "je", "j'ai", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles", "le", "la", "les",
        "un", "une", "des", "ce", "cette", "c'est", "est", "peux", "peut", "pouvez", "pourrais",
        "pourriez", "que", "quoi", "quand", "où", "comment", "pourquoi", "qui", "si", "dans", "en",
        "pour", "et", "mais", "ou", "merci", "oui", "non", "ici", "lundi", "mardi", "mercredi",
        "jeudi", "vendredi", "samedi", "dimanche",
      ],
      carriesOn: [
        "dire", "dit", "dis", "un", "le", "la", "les", "de", "et", "ou", "avec", "pour", "à", "mon",
        "mes", "grand", "non", "est", "plus", "très",
      ],
      and: "et", verbsAboutName: ["est", "était", "a", "avait", "dit"])

    private static let spanish = Phrases(
      greetings: plain(["buenos días", "buenas tardes", "buenas noches", "hola", "buenas"])
        + formal([
          "estimado", "estimada", "estimados", "estimadas", "querido", "querida", "queridos",
          "queridas",
        ]),
      groups: ["a todos", "a todas", "a todos y todas", "equipo", "todos"],
      titles: ["señor", "señora", "sr", "sra", "doctor", "doctora", "dr", "dra", "don", "doña"],
      signOffs: thanks(["muchas gracias", "mil gracias", "gracias de antemano", "gracias"])
        + clear([
          "saludos cordiales", "un cordial saludo", "un saludo", "saludos", "atentamente",
          "cordialmente",
        ]) + named(["un abrazo", "abrazos", "hasta pronto", "hasta luego", "hasta mañana"]),
      notNames: [
        "yo", "tú", "él", "ella", "nosotros", "ellos", "ellas", "usted", "ustedes", "el", "la",
        "los", "las", "un", "una", "esto", "esta", "este", "es", "son", "está", "puedes", "puede",
        "podrías", "podría", "podemos", "qué", "cuándo", "dónde", "cómo", "por", "quién", "si",
        "en", "para", "y", "pero", "o", "gracias", "sí", "no", "aquí", "te", "me", "lunes",
        "martes", "miércoles", "jueves", "viernes", "sábado", "domingo",
      ],
      carriesOn: [
        "decir", "dice", "digo", "dar", "darte", "darle", "darles", "daros", "da", "doy", "un",
        "una", "el", "la", "los", "las", "de",
        "y", "o", "con", "para", "mis", "sus", "tus", "no", "es", "muy", "más", "a",
      ],
      and: "y", verbsAboutName: ["es", "era", "está", "ha", "tiene", "dice", "dijo"])
  }
}
