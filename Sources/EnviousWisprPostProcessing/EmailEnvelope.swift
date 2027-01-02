import Foundation

/// #5556: puts a spoken greeting and a spoken sign-off of an email on their own lines.
///
/// It never adds, drops or reorders a word. It changes white space, the punctuation at the two joins,
/// and the first letter of the body and of the sign-off, which now start a line. When a greeting or a
/// sign-off is not certain, that end of the text stays as it was. A sign-off is certain when it is a
/// sentence of its own. AI cleanup often glues it to the last sentence ("before Friday thanks Owen"),
/// so a glued one counts too, unless the words before it make it part of the sentence ("tell them
/// thanks"). A greeting ends with a mark or is followed by words that open a message.
/// Behaviour contract: `docs/eval-policy/POLICY-EMAIL-v1.md` E1 to E4.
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
    let signOff =
      endsLine
      ? signOff(
        in: body,
        to: Reader(
          isGreeted: greeted != nil, name: greeted?.name ?? addressee(in: body, words)), words)
      : nil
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
        line: line, rest: rest.drop(while: \.isWhitespace), name: name.map(String.init),
        isAlreadySet: rest.prefix(while: \.isWhitespace).filter(\.isNewline).count > 1)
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
      guard end.first.map(marks.contains) == true || words.openGroups.contains(group) else {
        return nil
      }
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

  private struct Reader {
    let isGreeted: Bool
    let name: String?
    var isKnown: Bool { isGreeted || name != nil }
  }

  /// "Selma, we will leave at eight": the email is for Selma.
  private static func addressee(in text: Substring, _ words: Phrases) -> String? {
    guard let run = nameRun(in: text, words), run.count == 1, run.rest.first == "," else {
      return nil
    }
    return String(text[..<run.rest.startIndex])
  }

  private static func signOff(in text: Substring, to reader: Reader, _ words: Phrases) -> SignOff? {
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
    // "Send my kind regards": when "kind regards" is refused, "regards" is not tried.
    var refusedUpTo = text.startIndex
    for start in starts.reversed() where start >= refusedUpTo {
      for phrase in words.signOffs {
        guard let after = words.closing(phrase, atStartOf: text[start...]) else { continue }
        refusedUpTo = max(refusedUpTo, after.startIndex)
        if let signOff = signOff(phrase, start: start, after: after, in: text, to: reader, words) {
          return signOff
        }
      }
    }
    return nil
  }

  private static func signOff(
    _ phrase: Phrases.SignOff, start: Substring.Index, after: Substring, in text: Substring,
    to reader: Reader, _ words: Phrases
  ) -> SignOff? {
    var tail = after
    var name: Substring?
    let pauseAfter = tail.first.flatMap { ",.!".contains($0) ? $0 : nil }
    if tail.contains(where: \.isLetter) {
      if pauseAfter != nil { tail = tail.dropFirst() }
      tail = tail.drop(while: \.isWhitespace)
      guard let run = nameRun(in: tail, words),
        ["", ".", "!", "?"].contains(run.rest.trimmingCharacters(in: .whitespaces))
      else { return nil }
      let signature = tail[..<run.rest.startIndex]
      // "Best Buy", "Love Island", "Goodbye Yellow Brick Road".
      if pauseAfter != ",", phrase.kind == .ordinaryWord || phrase.kind == .goodbye,
        run.count > 2
      {
        return nil
      }
      if pauseAfter != ",", !words.brands.isDisjoint(with: Self.words(in: signature)) {
        return nil
      }
      // "Hi Maria Lopez ... thanks, Maria": still speaking to Maria, not signed by her.
      if let to = reader.name, sharesWord(to, String(signature)) { return nil }
      // "See you tomorrow, Maria" says goodbye to Maria, unless someone else was greeted.
      if phrase.kind == .goodbye, reader.name == nil { return nil }
      name = signature
    } else {
      guard tail.allSatisfy({ ".!,?".contains($0) || $0.isWhitespace }),
        phrase.kind != .ordinaryWord
      else { return nil }
    }

    let lead = text[..<start]
    guard let end = lead.lastIndex(where: { !$0.isWhitespace }) else { return nil }
    // Already on its own line.
    let breaks = lead[end...].filter(\.isNewline).count
    guard breaks < 2 else { return nil }
    // "Thanks,\nBye": the line above is the sign-off already.
    if breaks == 1, let line = lead[...end].split(whereSeparator: \.isNewline).last,
      line.split(whereSeparator: \.isWhitespace).count <= 4,
      words.signOffs.contains(where: { matching($0.text, atStartOf: line) != nil })
    {
      return nil
    }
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
    let hasNoStop = breaks == 0 && (lead[end] == "," || lead[end].isLetter || lead[end].isNumber)
    // "Could you send it, thanks?": the question mark belongs to the sentence.
    let wasAsked = text.last { !$0.isWhitespace } == "?"
    guard hasNoStop || !wasAsked else { return nil }
    // "Pueden enviar los cambios, hasta mañana": a deadline, unless it stands alone or is signed.
    if name == nil, words.deadlines.contains(phrase.text), !".!?…".contains(lead[end]) {
      return nil
    }
    // "Omar fixed it, thanks Omar" thanks Omar.
    if let name, phrase.kind == .thanks || phrase.kind == .goodbye,
      !".!?…".contains(lead[end]), sharesWord(before, String(name))
    {
      return nil
    }
    switch lead[end] {
    case "!", "?", "…": break
    case ".":
      // "the report to Dr. Best, Elena": the stop belongs to a title or an initial.
      let last = before.dropLast().split(whereSeparator: { !$0.isLetter }).last ?? ""
      guard last.count != 1 || last.first?.isUppercase != true,
        !words.titles.contains(last.lowercased())
      else { return nil }
    case _ where breaks == 1:
      if "-•*".contains(lead[end]) { return nil }
    case _ where hasNoStop:
      let hasPause = lead[end] == ","
      guard
        isGlued(
          phrase, to: sentences.last ?? "", hasPause: hasPause, name: name.map(String.init),
          pauseAfter: pauseAfter, reader: reader, words)
      else { return nil }
      if hasPause { before.removeLast() }
      before += wasAsked || words.asks(sentences.last ?? "") ? "?" : "."
    default: return nil
    }

    var lines = capitalized(text[start..<after.startIndex])
    if let name {
      let keepsBare = words.noCommaAfterSignOff && after.first.map { !",.!".contains($0) } ?? true
      lines += (keepsBare ? "" : ",") + "\n" + name
      if lines.hasPrefix("¡"), tail.contains("!") { lines += "!" }
    } else {
      let mark = after.trimmingCharacters(in: .whitespaces)
      lines += mark == "," || mark == "?" ? "" : mark
    }
    return SignOff(before: before[...], lines: lines)
  }

  /// The closing words follow the last sentence with only a comma or with no pause at all: is it a
  /// sign-off, or the end of that sentence?
  private static func isGlued(
    _ phrase: Phrases.SignOff, to sentence: Substring, hasPause: Bool, name: String?,
    pauseAfter: Character?, reader: Reader, _ words: Phrases
  ) -> Bool {
    let spoken = Self.words(in: sentence)
    guard let last = spoken.last, spoken.count >= (reader.isKnown ? 4 : 5),
      !words.refusals.contains(last),
      !words.quotesClosing(spoken, within: hasPause ? 2 : 8),
      phrase.kind != .regards || words.sends.isDisjoint(with: spoken.suffix(3))
    else { return false }
    if !hasPause {
      // "Everyone's best wishes" are not the writer's.
      guard words.splitsWithoutPause, !words.ownsClosing.contains(last), !last.hasSuffix("'s")
      else { return false }
      switch phrase.kind {
      case .thanks: guard reader.isKnown else { return false }
      // "The other template uses kind regards" is as likely as a sign-off.
      case .regards:
        guard name != nil, words.signs.isDisjoint(with: spoken.suffix(4)) else { return false }
      case .goodbye, .formal: guard reader.name != nil, name != nil else { return false }
      case .ordinaryWord:
        // "On Monday best Elena" is signed, "whatever works best, Elena" is not.
        guard phrase.text == "best", reader.name != nil, name != nil,
          words.takesBest.isDisjoint(with: spoken.suffix(5))
        else { return false }
      }
    }
    guard name != nil else {
      return phrase.kind == .thanks || phrase.kind == .regards || reader.isKnown
    }
    // "That works for me, thanks Maria" thanks Maria. It is a sign-off when someone else is the
    // reader, or when a group is ("Hi team, ... by three, thanks, Glenn").
    return phrase.kind != .thanks || reader.name != nil || (reader.isGreeted && pauseAfter == ",")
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
    // Letters only: "Maya's notes" name Maya.
    func letters(_ text: String) -> Set<Substring> {
      Set(text.lowercased().split(whereSeparator: { !$0.isLetter }))
    }
    return !letters(lhs).isDisjoint(with: letters(rhs))
  }

  private static func words(in text: some StringProtocol) -> [String] {
    text.lowercased().replacingOccurrences(of: "’", with: "'")
      .split(whereSeparator: { !$0.isLetter && $0 != "'" }).map(String.init)
  }

  /// Same words in the same order, ignoring case. Punctuation inside a word counts.
  private static func sameWords(_ lhs: String, _ rhs: String) -> Bool {
    wordTokenMap(from: lhs, to: rhs) != nil
  }

  /// Maps each non-empty normalized word's whitespace-split token index in `lhs` to its
  /// matching token index in `rhs` when both hold the same words in order, or nil otherwise.
  /// Punctuation inside a word stays part of the token while outer `,.;?` marks are trimmed,
  /// so standalone punctuation tokens do not disrupt 1-to-1 projection on long emails (#5791).
  package static func wordTokenMap(from lhs: String, to rhs: String) -> [Int: Int]? {
    let trimSet = CharacterSet(charactersIn: ",.;?")
    func normalizedWords(_ text: String) -> [(index: Int, word: String)] {
      text.split(whereSeparator: \.isWhitespace).enumerated().compactMap { index, token in
        let word = token.lowercased().trimmingCharacters(in: trimSet)
        return word.isEmpty ? nil : (index, word)
      }
    }
    let left = normalizedWords(lhs)
    let right = normalizedWords(rhs)
    guard left.count == right.count,
      zip(left, right).allSatisfy({ $0.word == $1.word })
    else { return nil }
    var map: [Int: Int] = [:]
    map.reserveCapacity(left.count)
    for (l, r) in zip(left, right) {
      map[l.index] = r.index
    }
    return map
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
      enum Kind: Sendable {
        /// "Thanks", "cheers": can also be said to the person who is named after it.
        case thanks
        /// "Kind regards": only the writer's name can follow.
        case regards
        /// "Sincerely", "much appreciated": also ends an ordinary sentence, so a pause is needed.
        case formal
        /// "Best", "love": a pause and a name are needed.
        case ordinaryWord
        /// "See you tomorrow, Maria" can be said to Maria.
        case goodbye
      }
      let text: String
      let kind: Kind
    }

    let greetings: [Greeting]
    /// Lowercase ways to address several people.
    let groups: [String]
    let titles: [String]
    let signOffs: [SignOff]
    /// Capitalised words that are never a name here.
    let notNames: Set<String>
    let and: String
    /// "It is late, so could you send it".
    let joins: [String]
    /// "No, thanks" is an answer, "regards, and best regards" is a list.
    let refusals: Set<String>
    /// A few words before "thanks" these make it a part of the sentence: "tell the team thanks".
    var quotes: Set<String> = []
    /// The same right before it: "a big thank you", "the note reads thanks".
    var ownsClosing: Set<String> = []
    /// Goodbyes that also mean "until then".
    var deadlines: Set<String> = []
    /// "She signed the letter kind regards Omar".
    var signs: Set<String> = []
    /// "What suits the team best".
    var takesBest: Set<String> = []
    /// "Send her kind regards".
    var sends: Set<String> = []
    /// "Best Buy", "Love Actually".
    var brands: Set<String> = []
    /// After a name with no pause, these start the message. "Will" and "is" are missing on purpose:
    /// "Hi Tom will join us" is news about Tom.
    var openings: [String] { questions + statements }
    let questions: [String]
    let statements: [String]
    /// More ways to start a question. After "Hi Tom" these can also be news about Tom.
    var otherQuestions: [String] = []
    /// "Hi team please join": groups that need no pause before the message.
    var openGroups: Set<String> = []
    /// Only English has the words to tell "before Friday thanks" from "she said thanks".
    var splitsWithoutPause: Bool { !quotes.isEmpty }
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
    private static func signOffs(_ kind: SignOff.Kind, _ texts: [String]) -> [SignOff] {
      texts.map { SignOff(text: $0, kind: kind) }
    }

    func opensMessage(_ text: Substring) -> Bool {
      let text = text.drop(while: \.isInlineSpace)
      return text.first == "¿" || openings.contains { matching($0, atStartOf: text) != nil }
    }

    /// "Can you send it", "it is late, so could you send it".
    func asks(_ sentence: Substring) -> Bool {
      sentence.split(separator: ",").contains { part in
        let text = part.drop(while: \.isInlineSpace)
        let joined = joins.lazy.compactMap { matching($0, atStartOf: text) }.first
        let start = joined?.drop(while: \.isInlineSpace) ?? text
        return (questions + otherQuestions).contains { matching($0, atStartOf: start) != nil }
      }
    }

    /// "Tell the rest of the crew" makes "thanks" a part of the sentence. "Give me a call" does not.
    func quotesClosing(_ spoken: [String], within reach: Int) -> Bool {
      spoken.indices.suffix(reach).contains { index in
        quotes.contains(spoken[index])
          && (index >= spoken.count - 2 || !["me", "us"].contains(spoken[index + 1]))
      }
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
      return signOffs.lazy.filter { $0.kind != .ordinaryWord }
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
      signOffs: signOffs(
        .thanks,
        [
          "thank you so much", "thank you very much", "thank you again", "thank you in advance",
          "thank you, bye", "thank you bye", "thank you, goodbye", "thank you", "thanks so much",
          "thanks very much", "thanks a lot", "thanks again", "thanks in advance", "thanks, bye",
          "thanks bye", "thanks, goodbye", "many thanks", "with thanks", "thanks", "cheers",
        ])
        + signOffs(
          .regards,
          [
            "with best regards", "with kind regards", "best regards", "kind regards",
            "warm regards", "kindest regards", "warmest regards", "best wishes", "warm wishes",
            "regards",
          ])
        + signOffs(
          .formal,
          [
            "yours sincerely", "yours truly", "sincerely", "all the best", "much appreciated",
            "respectfully",
          ])
        + signOffs(.ordinaryWord, ["best", "love", "lots of love", "warmly", "yours"])
        + signOffs(
          .goodbye,
          [
            "take care", "talk soon", "speak soon", "see you soon", "see you then", "see you there",
            "see you tomorrow", "see you tonight", "see you later", "see you", "talk to you later",
            "bye for now", "goodbye", "bye",
          ]),
      notNames: [
        "i", "a", "an", "the", "this", "that", "these", "those", "it", "it's", "we", "you", "he",
        "she", "they", "my", "our", "your", "can", "could", "would", "will", "should", "do", "does",
        "did", "is", "are", "was", "were", "have", "has", "had", "what", "when", "where", "why",
        "how", "who", "if", "in", "on", "at", "for", "from", "to", "and", "but", "or", "so", "as",
        "just", "please", "thanks", "thank", "yes", "no", "not", "there", "here", "bye", "goodbye",
        "again", "me", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
      ],
      and: "and", joins: ["so", "and", "but"],
      refusals: ["no", "yes", "and", "or", "just"],
      quotes: [
        "say", "says", "said", "saying", "tell", "tells", "told", "telling", "reply", "replies",
        "replied", "wrote", "shout", "shouted", "whisper", "whispered", "yell", "yelled", "answer",
        "answered", "give", "gives", "gave", "giving", "wish", "wished", "wishes", "waved", "toast",
        "called", "titled", "named", "labelled", "labeled", "caption", "song", "film", "movie",
        "word", "words", "phrase", "means", "spells", "repeat", "repeats", "repeated", "repeating",
      ],
      ownsClosing: [
        "a", "an", "the", "my", "our", "your", "his", "her", "its", "their", "this", "that",
        "these", "of", "with", "to", "for", "from", "at", "in", "on", "by", "but", "than", "as",
        "not", "nor", "only", "even", "is", "are", "was", "were", "be", "been", "big", "simple",
        "quick", "warm", "huge", "sincere", "heartfelt", "three", "we", "i", "they", "read",
        "reads", "text", "type", "typed", "write", "writes", "written", "sign", "signs", "signed",
        "sing", "sang", "name", "send", "sends", "sent", "pick", "picked", "choose", "chose",
        "chosen", "use", "used", "add", "added", "everyone", "everybody", "can", "could",
        "will", "would", "should", "may", "might", "must", "i'll", "we'll", "you'll", "they'll",
        "he'll", "she'll", "we'd", "i'd", "let's", "please", "always", "also", "really", "very",
        "quite", "so", "most", "then", "we've", "i've", "apologized", "apologised", "spoke",
        "under", "into", "onto", "upon", "without", "between", "against", "during", "behind",
        "toward", "towards", "via", "per", "both", "either", "neither", "each", "every", "any",
        "some", "no", "another", "such", "own", "much", "many", "more", "several", "two", "actual",
        "real", "proper", "special", "genuine", "public", "formal", "official", "massive", "brief",
        "separate", "extra", "little", "usual", "customary", "through", "about", "handwritten",
      ],
      signs: ["sign", "signs", "signed", "signing", "ends", "ended", "closes", "closed"],
      takesBest: [
        "work", "works", "worked", "fit", "fits", "suit", "suits", "suited", "like", "likes",
        "liked", "know", "knows", "do", "does", "did", "perform", "performs", "performed", "look",
        "looks", "looked", "sound", "sounds", "feel", "feels", "second", "next", "personal", "all",
        "prefer", "love", "loves", "enjoyed", "remember", "sell", "sells", "sold", "taste",
        "tastes", "try", "trying", "whichever", "whatever",
      ],
      sends: ["send", "sends", "sent", "sending", "pass", "extend"],
      brands: ["buy", "western", "island", "actually", "story", "boston", "beacon", "capital"],
      questions: [
        "can you", "can we", "can i", "could you", "could we", "could i", "would you", "will you",
        "do you", "did you", "have you", "are you",
      ],
      statements: [
        "i", "i'm", "i've", "i'd", "i'll", "we", "we're", "we've", "please", "thanks for",
        "thank you for", "just wanted", "the", "for the", "for our", "for your", "there is",
        "there are", "this is", "here is", "here are", "here's", "it's", "sorry", "let me", "let's",
      ],
      otherQuestions: [
        "is the", "is there", "is it", "is this", "is that", "is your", "is our", "are the",
        "are there", "are they", "are these", "are those", "are we", "has the", "has anyone",
        "have we", "have they", "do we", "do they", "do i", "does the", "does that", "does this",
        "does it", "does anyone", "did the", "did we", "did they", "will the", "will we",
        "will they", "will it", "would it", "should i", "should we", "what is", "what's",
        "what are",
        "what time", "which one", "how many", "how much", "how do", "how is", "how are", "when is",
        "when are", "when does", "when do", "when can", "when will", "when should", "where is",
        "where are", "where can", "where should", "who is", "who's", "why is", "why are",
      ],
      openGroups: ["everyone", "everybody", "team", "folks", "guys"])

    private static let german = Phrases(
      greetings: plain([
        "guten morgen", "guten tag", "guten abend", "hallo", "hi", "hey", "moin", "servus",
      ]) + formal(["sehr geehrte", "sehr geehrter", "liebe", "lieber"]),
      groups: ["zusammen", "alle", "ihr lieben", "ihr"],
      titles: ["herr dr", "frau dr", "herr", "frau", "dr", "prof"],
      signOffs: signOffs(
        .thanks,
        [
          "mit freundlichen grüßen", "mit besten grüßen", "freundliche grüße", "viele grüße",
          "liebe grüße", "beste grüße", "herzliche grüße", "schöne grüße", "lg", "vg", "mfg",
          "ganz liebe grüße", "viele liebe grüße", "gruß", "vielen dank im voraus", "vielen dank",
          "danke dir", "danke schön", "danke",
        ])
        + signOffs(.goodbye, ["bis bald", "bis dann", "alles gute"]),
      notNames: [
        "ich", "wir", "du", "sie", "er", "es", "der", "die", "das", "ein", "eine", "kannst",
        "können", "könntest", "könnten", "ist", "sind", "was", "wann", "wo", "wie", "warum", "wer",
        "wenn", "in", "am", "im", "an", "auf", "für", "und", "aber", "oder", "bitte", "danke", "ja",
        "nein", "nicht", "hier", "heute", "morgen", "grüße", "tschüss", "montag", "dienstag",
        "mittwoch", "donnerstag", "freitag", "samstag", "sonntag",
      ],
      and: "und", joins: ["und", "aber", "also"],
      refusals: [
        "nein", "ja", "sagt", "sagte", "gesagt", "und", "oder", "nur", "ein", "eine", "einen",
      ],
      deadlines: ["bis dann"],
      questions: [
        "kannst du", "können wir", "können sie", "könntest du", "könnten wir", "könnten sie",
        "hast du", "haben sie",
      ],
      statements: ["ich", "wir", "bitte", "danke für", "vielen dank für"],
      lowercasesAfterGreeting: true, noCommaAfterSignOff: true)

    private static let french = Phrases(
      greetings: plain(["bonjour", "bonsoir", "salut", "coucou"])
        + formal(["cher", "chère", "chers", "chères"]),
      groups: ["à toutes et à tous", "à tous", "à toutes", "tout le monde", "l'équipe"],
      titles: ["m", "mme", "mlle", "monsieur", "madame", "mademoiselle", "docteur", "dr"],
      signOffs: signOffs(
        .thanks,
        [
          "merci beaucoup", "merci d'avance", "merci encore", "encore merci", "merci",
          "bien cordialement", "cordialement", "sincères salutations", "amicalement", "bien à vous",
          "bien à toi",
        ])
        + signOffs(.goodbye, ["à bientôt", "à demain", "bonne journée", "bonne soirée", "bises"]),
      notNames: [
        "je", "j'ai", "tu", "il", "elle", "on", "nous", "vous", "ils", "elles", "le", "la", "les",
        "un", "une", "des", "ce", "cette", "c'est", "est", "peux", "peut", "pouvez", "pourrais",
        "pourriez", "que", "quoi", "quand", "où", "comment", "pourquoi", "qui", "si", "dans", "en",
        "pour", "et", "mais", "ou", "merci", "oui", "non", "ici", "lundi", "mardi", "mercredi",
        "jeudi", "vendredi", "samedi", "dimanche",
      ],
      and: "et", joins: ["et", "mais", "donc"],
      refusals: [
        "non", "oui", "dit", "et", "ou", "un", "mon", "mes", "nos", "juste",
      ],
      deadlines: ["à demain"],
      questions: [
        "peux-tu", "pouvez-vous", "peut-on", "pourrais-tu", "pourriez-vous", "est-ce que",
      ],
      statements: ["je", "j'ai", "nous", "merci pour"])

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
      signOffs: signOffs(
        .thanks,
        [
          "muchas gracias de antemano", "muchas gracias", "mil gracias", "gracias de antemano",
          "gracias",
          "saludos cordiales", "un cordial saludo", "un saludo", "saludos", "atentamente",
          "cordialmente",
        ])
        + signOffs(
          .goodbye, ["un abrazo", "abrazos", "hasta pronto", "hasta luego", "hasta mañana"]),
      notNames: [
        "yo", "tú", "él", "ella", "nosotros", "ellos", "ellas", "usted", "ustedes", "el", "la",
        "los", "las", "un", "una", "esto", "esta", "este", "es", "son", "está", "puedes", "puede",
        "podrías", "podría", "podemos", "qué", "cuándo", "dónde", "cómo", "por", "quién", "si",
        "en", "para", "y", "pero", "o", "gracias", "sí", "no", "aquí", "te", "me", "lunes",
        "martes", "miércoles", "jueves", "viernes", "sábado", "domingo",
      ],
      and: "y", joins: ["y", "pero"],
      refusals: [
        "no", "sí", "dijo", "dice", "dicho", "y", "o", "un", "mis", "nuestros", "solo", "las",
        "los",
      ],
      deadlines: ["hasta mañana"],
      questions: ["puedes", "podemos", "podrías"],
      statements: ["quería", "necesito", "gracias por"])
  }
}
