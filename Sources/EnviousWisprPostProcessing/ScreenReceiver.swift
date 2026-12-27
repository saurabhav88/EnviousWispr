import Foundation

/// One text of the focused window and where it came from (#5556).
package struct ScreenItem: Sendable, Equatable {
  package enum Part: String, Sendable, Equatable {
    /// The window title.
    case title
    /// The label of the message box.
    case boxLabel = "box_label"
    /// A receiver field of an email.
    case to
    /// The name at the top of a chat.
    case header
    case text
  }
  package let part: Part
  package let text: String

  package init(_ part: Part, _ text: String) {
    self.part = part
    self.text = text
  }
}

/// Who the message goes to, and the name that the user greets or speaks to in it (#5556).
///
/// A greeted name that sounds a little like a receiver's first name IS that receiver, so it takes the
/// receiver's spelling ("Hi Daniela" to Danielle). Another real name stays as said when the speech engine
/// can write the receiver's name by itself. Everything uncertain leaves the text as spoken.
struct ScreenReceiver: Sendable {
  private struct Person: Sendable {
    let first: String
    let plain: String
    let readings: [ScreenNameSound.Reading]

    init?(_ name: String) {
      let first = name.split(separator: " ").map(String.init).first {
        !ScreenNames.titles.contains($0.lowercased().filter(\.isLetter))
          && ScreenNameSound.plain($0).count >= 2
      }
      guard let first else { return nil }
      self.first = first
      plain = ScreenNameSound.plain(first)
      readings = ScreenNameSound.readings(first)
    }
  }

  /// A greeted name sounds at least this much like the receiver's first name.
  private static let alike = 0.55
  /// The same for a word that is no real first name: then it is hardly somebody else.
  private static let alikeForStrangeWord = 0.5
  /// The same for a real name that the speech engine writes right by itself: it was probably said.
  private static let alikeForWritableName = 0.8
  /// The same for the people who wrote in a chat. They are a weaker sign than one receiver.
  private static let alikeForWriter = 0.75
  /// The same for two or three words between two marks. Nothing else says that they are a name.
  private static let alikeForPieces = 0.85
  /// A match below `alike` also loses against another visible first name that fits this much less.
  private static let marginForWeakMatch = 0.1

  /// Full names. Empty when the window does not say who the message goes to.
  let names: [String]
  private let receivers: [Person]
  /// The people who wrote in a chat that has no person in its title.
  private let writers: [Person]
  /// Every word of the window with a capital, as written.
  private let visible: Set<String>
  private let words: ScreenNames.WordKnowledge

  var isEmpty: Bool { receivers.isEmpty && writers.isEmpty }

  /// First names that replace a word with another sound only in a greeting. A mail can go to several people,
  /// and its text speaks about them too, so it has none.
  let onlyWhenGreeted: Set<String>
  let isMail: Bool

  init(items: [ScreenItem], words: ScreenNames.WordKnowledge) {
    self.words = words
    isMail = items.contains { $0.part == .to }
    let found = Self.names(in: items)
    names = isMail ? found : found.filter { !Self.isGroupName($0, words) }
    let isChat = items.contains {
      $0.part == .header
        || ($0.part == .title
          && (Self.isChannel($0.text) || $0.text.hasPrefix("Chat | ")
            || $0.text.hasSuffix(" - Discord")))
    }
    receivers = names.compactMap(Person.init)
    writers =
      isChat && !isMail && names.isEmpty
      ? Self.writers(in: items, words).compactMap(Person.init) : []
    visible =
      receivers.isEmpty && writers.isEmpty
      ? []
      : Set(
        items.flatMap { ScreenNames.pieces($0.text) }.map(\.bare)
          .filter { $0.first?.isUppercase == true })
    onlyWhenGreeted = isMail ? [] : Set(receivers.map(\.first))
  }

  // MARK: - Reading the window

  /// The title of a Slack channel.
  private static func isChannel(_ title: String) -> Bool { title.contains(" (Channel) - ") }

  private static func names(in items: [ScreenItem]) -> [String] {
    var found: [String] = []
    func add(_ text: some StringProtocol) {
      let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if isPersonName(name), !found.contains(name) { found.append(name) }
    }
    let isChannel = items.contains { $0.part == .title && isChannel($0.text) }
    for item in items {
      switch item.part {
      case .to:
        // "Danielle Brooks, danielle@example.com", "Danielle Brooks (danielle@example.com)".
        for piece in item.text.split(whereSeparator: { ",;<>()\n".contains($0) }) { add(piece) }
      case .title:
        // Slack: "Danielle Brooks (DM) - Fernway - Slack". Teams: "Chat | Danielle Brooks". Discord:
        // "@Danielle Brooks - Discord".
        if let end = item.text.range(of: " (DM) - ") {
          for piece in item.text[..<end.lowerBound].split(separator: ",") { add(piece) }
        } else if item.text.hasPrefix("Chat | ") {
          let rest = item.text.dropFirst("Chat | ".count).split(separator: "|").first ?? ""
          for piece in rest.split(separator: ",") { add(piece) }
        } else if item.text.hasPrefix("@"), item.text.hasSuffix(" - Discord") {
          add(item.text.dropFirst().dropLast(" - Discord".count))
        }
      case .boxLabel:
        if item.text.hasPrefix("Message @") { add(item.text.dropFirst("Message @".count)) }
        guard !isChannel, item.text.hasPrefix("Message to ") else { continue }
        for piece in item.text.dropFirst("Message to ".count).split(separator: ",") { add(piece) }
      case .header: add(item.text)
      case .text: break
      }
    }
    return found
  }

  private static func isPersonName(_ name: String) -> Bool {
    let parts = name.split(separator: " ")
    return (1...4).contains(parts.count) && name.first?.isUppercase == true
      && !name.contains { "@/_#0123456789".contains($0) } && name.contains(where: \.isLowercase)
  }

  /// "Launch Team", "Family", "Mia's party", "Chris & Sam": a title that is no person. So is one ordinary
  /// word that is no first name, or a first name with two or more ordinary words after it.
  private static func isGroupName(_ name: String, _ words: ScreenNames.WordKnowledge) -> Bool {
    let parts = name.split(separator: " ").map { ScreenNames.bare(String($0)) }
      .filter { !$0.isEmpty }
    guard let first = parts.first else { return true }
    if name.contains(where: { "&+/".contains($0) }) { return true }
    if parts.contains(where: { groupWords.contains($0.lowercased()) }) { return true }
    if ScreenGivenNames.contains(first) {
      return parts.count > 2
        && parts.dropFirst().allSatisfy {
          $0.first?.isLowercase == true || words.isOrdinary($0.lowercased())
        }
    }
    return words.isOrdinary(first.lowercased())
      || parts.dropFirst().contains { $0.first?.isLowercase == true }
  }
  private static let groupWords: Set<String> = [
    "team", "crew", "group", "club", "family", "chat", "squad", "project", "committee", "class",
    "party", "trip", "wedding",
    "birthday", "planning", "review", "launch", "support", "sales", "marketing", "design",
    "suppliers", "friends", "neighbours",
    "neighbors", "parents", "kids", "house", "flat", "meeting", "standup", "sync", "weekly",
    "daily", "updates", "news", "control",
  ]

  /// "Daniela Reyes: the draft is up", or else a text of its own that is only a person's name.
  private static func writers(in items: [ScreenItem], _ words: ScreenNames.WordKnowledge)
    -> [String]
  {
    func isPerson(_ text: String) -> Bool {
      let parts = text.split(separator: " ").map(String.init)
      return isPersonName(text) && parts.allSatisfy { $0.first?.isUppercase == true }
        && parts.count < 4 && !isGroupName(text, words) && text != "You"
    }
    let texts = items.filter { $0.part == .text }.map(\.text)
    var found: [String] = []
    for text in texts {
      guard let colon = text.firstIndex(of: ":"), text.index(after: colon) < text.endIndex,
        text[text.index(after: colon)] == " "
      else { continue }
      let name = String(text[..<colon])
      if isPerson(name), !found.contains(name) { found.append(name) }
    }
    if found.isEmpty {
      for text in texts where isPerson(text) && !found.contains(text) { found.append(text) }
    }
    return found
  }

  // MARK: - The greeted name

  /// The place of the greeted name and its spelling. `shown` equals the text there when the name stays as
  /// said: nothing else may change it then.
  func greeted(in text: String) -> ScreenNames.Change? {
    let people = receivers.isEmpty ? writers : receivers
    guard !people.isEmpty else { return nil }
    let tokens = ScreenNames.pieces(text)
    guard let place = Self.addressed(text, tokens) ?? Self.cutInPieces(tokens, people) else {
      return nil
    }
    // "Hi Miss Brown" to James Price: the name step decides about the name, and the title stays.
    if tokens[place].contains(where: { ScreenNames.isTitle($0.text) }) { return nil }
    return receivers.isEmpty
      ? greetedWriter(in: text, tokens[place]) : greetedReceiver(in: text, tokens[place])
  }

  /// `said` are the words of the greeted name.
  private func greetedReceiver(
    in text: String, _ said: ArraySlice<ScreenNames.Piece>
  ) -> ScreenNames.Change? {
    // "Hi Daniela Brooks": the last name follows the greeted first name.
    var best: (words: ArraySlice<ScreenNames.Piece>, person: Person, score: Double)?
    var isTie = false
    for count in 1...said.count {
      let words = said.prefix(count)
      let heard = words.map(\.bare).joined()
      let plain = ScreenNameSound.plain(heard)
      let readings = ScreenNameSound.readings(heard)
      for person in receivers {
        let score =
          person.plain == plain
          ? Self.sameLetters : ScreenNameSound.similarity(readings, person.readings)
        if score == best?.score, person.plain != best?.person.plain { isTie = true }
        if score > best?.score ?? 0 { (best, isTie) = ((words, person, score), false) }
      }
    }
    guard let best else { return nil }
    // "Hi Daniela Reyes" to Danielle Brooks is somebody else.
    if best.words.count < said.count {
      let last = ScreenNameSound.readings(said[best.words.endIndex].bare)
      let lastNames = names.flatMap { $0.split(separator: " ").dropFirst() }
      let isKnown = lastNames.contains {
        ScreenNameSound.similarity(last, ScreenNameSound.readings(String($0))) >= Self.alike
      }
      if !lastNames.isEmpty, !isKnown { return nil }
    }
    if best.score < ScreenNames.sameSound, isLastName(said, better: best.score) { return nil }
    let range = ScreenNames.span(best.words, in: text)
    let heard = String(text[range])
    let asSaid = ScreenNames.Change(range: range, shown: heard)
    let shown = best.person.first
    if ScreenGivenNames.isAnother(heard, than: shown) { return asSaid }
    if ScreenGivenNames.contains(heard) {
      guard best.score >= Self.leastLikeness(ofRealName: heard) else { return asSaid }
    } else {
      guard best.score >= Self.alikeForStrangeWord else { return nil }
    }
    // Somebody else with exactly this name is in the window: "Hi Devon" in the chat with Devin.
    if visible.contains(heard) { return asSaid }
    // "Hi Shawn" to Sean Keller and Shaun Reyes. In "Hi Shawn Reyes" the full name decides.
    if isTie { return best.words.count < said.count ? nil : asSaid }
    if best.score < ScreenNames.sameSound {
      if isShortForm(heard) { return asSaid }
      if fitsSomebodyElse(heard, better: best.score) { return nil }
    }
    return ScreenNames.Change(range: range, shown: shown)
  }

  /// "Hi Carmelli" in a mail to Karin Carmeli: the last name was said, so the name step decides.
  private func isLastName(_ said: ArraySlice<ScreenNames.Piece>, better score: Double) -> Bool {
    guard isMail else { return false }
    let heard = ScreenNameSound.readings(said.map(\.bare).joined())
    return names.flatMap { $0.split(separator: " ").dropFirst() }.contains {
      let last = ScreenNameSound.similarity(heard, ScreenNameSound.readings(String($0)))
      return last > score && last >= Self.alikeForWriter
    }
  }

  /// Better than every sound: the same letters.
  private static let sameLetters = 1.01

  /// How much a real first name must sound like the visible one.
  private static func leastLikeness(ofRealName heard: String) -> Double {
    ScreenGivenNames.isWritable(heard) ? alikeForWritableName : alike
  }

  /// "Hi Ali" to Alan, with Allie in the window: the other name fits better.
  private func fitsSomebodyElse(_ heard: String, better score: Double) -> Bool {
    let readings = ScreenNameSound.readings(heard)
    let own = Set(names.flatMap { $0.split(separator: " ").map(String.init) })
    return visible.contains { word in
      guard !own.contains(word), word.count > 3 || ScreenGivenNames.contains(word),
        word.first?.lowercased() == heard.first?.lowercased(), abs(word.count - heard.count) < 4
      else { return false }
      // "Dear Lauren" to Lorena, with Laurent in the window: one letter was not heard.
      if word.count == heard.count + 1, word.lowercased().hasPrefix(heard.lowercased()) {
        return true
      }
      // A weak match also loses against a nearly as good other person.
      let isWeak = score < Self.alike && ScreenGivenNames.contains(word)
      let margin = isWeak ? Self.marginForWeakMatch : 0
      return ScreenNameSound.similarity(readings, ScreenNameSound.readings(word)) >= score - margin
    }
  }

  /// The greeted name against the people who wrote in this chat. Two people who fit leave the text as spoken.
  private func greetedWriter(
    in text: String, _ said: ArraySlice<ScreenNames.Piece>
  ) -> ScreenNames.Change? {
    var best: (words: ArraySlice<ScreenNames.Piece>, person: Person, score: Double)?
    var fits: Set<String> = []
    for count in 1...said.count {
      let words = said.prefix(count)
      let heard = words.map(\.bare).joined()
      let isRealName = count == 1 && ScreenGivenNames.contains(heard)
      let plain = ScreenNameSound.plain(heard)
      let readings = ScreenNameSound.readings(heard)
      for person in writers {
        var score = ScreenNameSound.similarity(readings, person.readings)
        if person.plain == plain
          || (isRealName && ScreenGivenNames.soundTheSame(heard, person.first))
        {
          score = Self.sameLetters
        } else if isRealName,
          ScreenGivenNames.isWritable(person.first) || score < Self.leastLikeness(ofRealName: heard)
        {
          score = 0
        }
        if score >= Self.alikeForWriter { fits.insert(person.first) }
        if score > best?.score ?? 0 { best = (words, person, score) }
      }
    }
    let words = best?.words ?? said.prefix(1)
    let range = ScreenNames.span(words, in: text)
    let heard = String(text[range])
    let asSaid = ScreenNames.Change(range: range, shown: heard)
    guard let best, best.score >= Self.alikeForWriter else {
      return ScreenGivenNames.contains(heard) ? asSaid : nil
    }
    if visible.contains(heard) || fits.count > 1 { return asSaid }
    if words.count == 1, best.score < 1, self.words.isOrdinary(heard) { return nil }
    return ScreenNames.Change(range: range, shown: best.person.first)
  }

  /// "Dan" to Danielle, "Liz" to Elizabeth: people choose short names, so they stay as said.
  private func isShortForm(_ said: String) -> Bool {
    let short = ScreenNameSound.plain(said)
    return receivers.contains { person in
      if ScreenShortNames.areForms(short, person.plain) { return true }
      let (a, b) = (short.count, person.plain.count)
      return !ScreenShortNames.isLongForm(short) && (2...5).contains(min(a, b)) && abs(a - b) >= 3
        && (person.plain.hasPrefix(short.prefix(3)) || short.hasPrefix(person.plain.prefix(3)))
    }
  }

  /// "Happy to, may wish, I'll pick them up" to Mehwish: a name that speech engines do not know comes as two
  /// or three words. Between two marks, and with the sound of the receiver, they are the name.
  private static func cutInPieces(
    _ tokens: [ScreenNames.Piece], _ people: [Person]
  ) -> Range<Int>? {
    for start in tokens.indices where start == 0 || tokens[start - 1].endsPhrase {
      guard let end = tokens[start...].firstIndex(where: \.endsPhrase),
        (1...2).contains(end - start),
        // "My report, 90 page, is with you": a number is no part of a name.
        tokens[start...end].allSatisfy({ !ScreenNameSound.plain($0.bare).isEmpty })
      else { continue }
      let heard = ScreenNameSound.readings(tokens[start...end].map(\.bare).joined())
      if people.contains(where: {
        ScreenNameSound.similarity(heard, $0.readings) >= alikeForPieces
      }) {
        return start..<(end + 1)
      }
    }
    return nil
  }

  private static let hello: [[String]] = [
    ["hi"], ["hey"], ["hello"], ["dear"], ["morning"], ["hiya"], ["good", "morning"],
    ["good", "afternoon"],
    ["good", "evening"], ["good", "night"], ["thanks", "so", "much"],
    ["thank", "you", "so", "much"],
    ["thanks", "a", "lot"], ["many", "thanks"], ["thank", "you"], ["thanks"],
    ["happy", "birthday"],
    ["congratulations"], ["congrats"], ["welcome", "back"], ["sorry"], ["hi", "again"],
    ["hello", "again"],
    ["hi", "there"], ["hey", "there"], ["hello", "there"],
  ]
  /// After these a comma and a name alone are a sign-off: "Thanks, Daniela".
  private static let alsoCloses: [[String]] = [["thanks"], ["many", "thanks"], ["thank", "you"]]
  private static let notNames: Set<String> = [
    "there", "team", "all", "everyone", "everybody", "both", "guys", "folks", "again", "so", "a",
    "the", "you",
    "for", "to", "this", "and", "mom", "mum", "dad", "honey", "love", "buddy", "man", "sir",
    "madam", "yes", "no",
    "ok", "okay", "well", "sorry", "please", "actually", "just", "i", "we", "it", "that", "is",
    "are", "what",
    "how", "when", "can", "could", "did", "do", "as", "in", "on", "at", "of", "with", "but", "if",
    "about",
  ]
  /// Words that speak to the person whose name stands before them.
  private static let speaksToYou: Set<String> = [
    "i", "i'm", "i've", "i'll", "i’m", "i’ve", "i’ll", "we", "we're", "we’re", "can", "could",
    "would", "will",
    "did", "do", "are", "have", "how", "what", "when", "where", "why", "which", "please", "just",
    "thanks",
    "thank", "hope", "any", "quick", "let's", "let’s", "you", "your", "sorry", "it", "it's", "it’s",
    "here",
    "here's", "here’s", "great", "good", "happy", "congrats", "congratulations", "nice", "this",
  ]
  /// Short sentences that answer the person at their end: "Sounds good, Danielle."
  private static let answers: Set<String> = [
    "sounds good", "got it", "will do", "no problem", "no worries", "perfect", "agreed",
    "absolutely", "sure",
    "great work", "nice work", "good work", "great job", "good job", "nice job", "well done",
    "of course",
    "good point", "good idea", "good luck", "take care", "talk soon", "love it", "yes", "no",
    "okay", "ok",
    "good night", "happy birthday", "congratulations", "congrats", "good morning", "thanks again",
    "all good",
    "great news", "good news", "bad news", "yeah", "yep", "nope", "oh", "wow", "cool", "awesome",
    "brilliant", "amazing",
    "great", "nice", "so sorry", "happy anniversary", "happy new year", "merry christmas",
    "see you soon", "see you then",
    "see you later", "see you tomorrow", "good call", "fair enough", "understood", "noted",
    "exactly", "right", "cheers",
  ]
  private static let relations: Set<String> = [
    "friend", "sister", "brother", "boss", "colleague", "manager", "wife", "husband", "partner",
    "daughter",
    "son", "team", "and", "with", "met", "saw", "teammate", "assistant", "cousin", "neighbor",
    "neighbour",
  ]

  /// Which words are the addressed name? Lists ("Daniela, Marcus and Priya will join"), "thanks to
  /// Daniela", "this is Daniela" and a sign-off are not addresses.
  private static func addressed(_ text: String, _ tokens: [ScreenNames.Piece]) -> Range<Int>? {
    guard !tokens.isEmpty else { return nil }
    let low = tokens.map { $0.text.lowercased() }
    func opens(_ phrase: [String]) -> Bool {
      phrase.count < tokens.count && Array(low.prefix(phrase.count)) == phrase
        && !tokens.prefix(phrase.count - 1).contains(where: \.endsPhrase)
    }
    func isName(_ i: Int) -> Bool {
      tokens[i].text.first?.isUppercase == true && !notNames.contains(low[i])
        && tokens[i].text.contains(where: \.isLowercase) && !tokens[i].text.hasSuffix("s'")
        && !tokens[i].isPossessive
    }
    // "Sure Emily, let's move it".
    for phrase in answers.map({ $0.split(separator: " ").map(String.init) }) where opens(phrase) {
      let i = phrase.count
      if !tokens[i - 1].endsPhrase, isName(i), tokens[i].endsPhrase, !isList(tokens, low, after: i)
      {
        return i..<(i + 1)
      }
    }
    func hasDash(after i: Int) -> Bool {
      i + 1 < tokens.count
        && text[tokens[i].core.upperBound..<tokens[i + 1].core.lowerBound].contains {
          "-\u{2013}\u{2014}".contains($0)
        }
    }
    if let phrase = hello.filter(opens).max(by: { $0.count < $1.count }) {
      let start = phrase.count
      let afterMark = tokens[start - 1].endsPhrase
      for end in start..<min(start + 3, tokens.count) where !notNames.contains(low[start]) {
        let isLast = end == tokens.count - 1
        let speaks = !isLast && speaksToYou.contains(low[end + 1])
        if end > start, low[end] == "and" { return nil }
        if tokens[end].endsPhrase || isLast || speaks || hasDash(after: end) {
          // "Thanks, Daniela" alone may be the user's own name.
          if afterMark, isLast, alsoCloses.contains(phrase) { return nil }
          if tokens[start...end].contains(where: \.isPossessive) { return nil }
          // "Good morning, Daniela, Marcus and Tom": more than one person.
          return isList(tokens, low, after: end) ? nil : start..<(end + 1)
        }
      }
    }
    // "Daniela, can you send it?"
    let head =
      tokens[0].endsPhrase ? 0 : (tokens.count > 1 && tokens[1].endsPhrase && isName(1) ? 1 : -1)
    if head >= 0, isName(0), head + 1 < tokens.count, !tokens[head].endsSentence,
      isComma(text, tokens[head]), speaksToYou.contains(low[head + 1]) || low[head + 1] == "just"
    {
      return 0..<(head + 1)
    }
    // "Thanks for the draft, Daniela, I will read it tonight."
    for i in tokens.indices.dropFirst(2).dropLast()
    where isName(i) && isComma(text, tokens[i - 1]) && isComma(text, tokens[i]) && !isName(i - 1) {
      let from =
        (tokens[..<i].lastIndex(where: \.endsPhrase).flatMap {
          tokens[..<$0].lastIndex(where: \.endsPhrase)
        }).map { $0 + 1 } ?? 0
      // "Our new lead, Daniela, can help".
      if ScreenNames.determiners.contains(low[from]) || low[from] == "the" { continue }
      let next = low[i + 1]
      let orders =
        next == "and" && i + 2 < low.count
        && ScreenNames.actionWords.union(["bring", "let", "tell", "please"]).contains(low[i + 2])
      if !relations.contains(low[i - 1]),
        orders
          || (speaksToYou.contains(next)
            && !["it", "this", "have", "are", "which", "where", "when"].contains(next))
      {
        return i..<(i + 1)
      }
    }
    // "Let me know by Thursday, thanks Daniela."
    for i in tokens.indices.dropFirst(2)
    where isName(i) && (tokens[i].endsSentence || i == tokens.count - 1) {
      let closing = [["thanks"], ["thank", "you"], ["many", "thanks"], ["cheers"]].first { phrase in
        i > phrase.count && Array(low[(i - phrase.count)..<i]) == phrase
          && tokens[i - phrase.count - 1].endsPhrase
          && !tokens[(i - phrase.count)..<i].contains(where: \.endsPhrase)
      }
      if closing != nil { return i..<(i + 1) }
    }
    // "See you tomorrow, Daniela."
    for end in tokens.indices.dropFirst() where tokens[end].endsSentence || end == tokens.count - 1
    {
      let start = tokens[end - 1].endsPhrase ? end : end - 1
      guard start > 0, isName(end), isName(start), isComma(text, tokens[start - 1]) else {
        continue
      }
      let from = (tokens[..<start].lastIndex(where: \.endsSentence).map { $0 + 1 }) ?? 0
      guard from < start else { continue }
      // "That is great news, thank you for chasing it, Daniela": the last part speaks to the person.
      let clause =
        (tokens[from..<(start - 1)].lastIndex(where: \.endsPhrase).map { $0 + 1 }) ?? from
      let sentence = low[clause..<start]
      // "I met Priya, Marcus, and Daniela": a list has more than this one comma.
      guard
        clause == from
          || (["thanks", "thank", "you", "your", "can", "could", "will", "would", "please", "see"]
            .contains(low[clause]) && !isName(clause - 1))
      else { continue }
      let speaks =
        ["thanks", "thank"].contains(sentence.first ?? "")
        || sentence.contains {
          ["you", "your", "you're", "you’re", "yours", "you'll", "you’ll"].contains($0)
        }
      if sentence.joined(separator: " ").hasPrefix("love you") { continue }
      if answers.contains(sentence.joined(separator: " "))
        || (speaks && !relations.contains(low[start - 1]))
      {
        return start..<(end + 1)
      }
    }
    return nil
  }

  private static func isComma(_ text: String, _ token: ScreenNames.Piece) -> Bool {
    token.core.upperBound < text.endIndex && text[token.core.upperBound] == ","
  }

  private static func isList(_ tokens: [ScreenNames.Piece], _ low: [String], after end: Int) -> Bool
  {
    guard !tokens[end].endsSentence, end + 1 < tokens.count else { return false }
    if low[end + 1] == "and" { return true }
    guard tokens[end + 1].text.first?.isUppercase == true, !speaksToYou.contains(low[end + 1])
    else {
      return false
    }
    return tokens[end + 1].endsPhrase || (end + 2 < low.count && low[end + 2] == "and")
  }
}

/// Short names people choose for a first name. They stay as said.
enum ScreenShortNames {
  /// "Dan" and "Danielle", "Kate" and "Katie". Two long forms are two names: "Daniela" and "Danielle".
  static func areForms(_ a: String, _ b: String) -> Bool {
    guard a != b else { return false }
    if !(longs[a] ?? []).isDisjoint(with: shorts[b] ?? []) { return true }
    if !(longs[b] ?? []).isDisjoint(with: shorts[a] ?? []) { return true }
    return !(shorts[a] ?? []).isDisjoint(with: shorts[b] ?? []) && stem(a) == stem(b)
  }

  /// "Danny" and "Dan", "Katie" and "Kate" have one stem.
  private static func stem(_ name: String) -> String {
    var out = name
    for ending in ["ie", "ey", "y", "i", "e"]
    where out.count > ending.count + 1 && out.hasSuffix(ending) {
      out.removeLast(ending.count)
      break
    }
    let last = out.suffix(2)
    if last.count == 2, last.first == last.last { out.removeLast() }
    return out
  }

  static func isLongForm(_ name: String) -> Bool { longs[name] != nil }

  private static let lines = list.split(whereSeparator: \.isNewline).map { line in
    line.split(separator: ":").map { $0.split(separator: " ").map(String.init) }
  }
  private static let longs = index(0)
  private static let shorts = index(1)
  private static func index(_ side: Int) -> [String: Set<Int>] {
    var out: [String: Set<Int>] = [:]
    for (n, line) in lines.enumerated() {
      for name in line[side] { out[name, default: []].insert(n) }
    }
    return out
  }

  /// Long forms, then their short forms.
  private static let list = """
    abigail abbigail: abby abbie abi gail
    abraham: abe bram
    adriana adrianna adrian adrienne: addy adri ade
    agatha: aggie
    aleksandra alexandra alexander alejandro alejandra alessandra alessandro alexandria alexis aleksander: alex alexa lex lexi lexie sandy sandra sasha xander zander alec al ale aleks sacha
    alfred alfredo alfonso: al alf alfie fred freddie
    alice alicia alison allison alyson allyson: ali allie ally
    alan allan allen albert alberto: al bert bertie albie
    amanda: mandy mandi
    amelia amalia emilia emily: amy mia millie milly em emmy emmie
    anastasia: ana stacy stacey nastya tasha
    andrew andrea andreas andrei andre: andy andie drew dre
    angela angelica angelina angelique angelo: angie ang angel
    anna anne annabel annabelle hannah annette: ann annie anya nan belle bella
    anthony antonio antonia anton antoine: tony toni ant
    archibald: archie
    arthur: art artie
    augustus augustin august augusta: gus augie
    barbara: barb barbie babs
    barnaby barnabas: barney
    bartholomew: bart
    beatrice beatriz beatrix: bea bee trixie
    benjamin benedict bennett benson: ben benny benji benjy
    bernard bernadette bernice: bernie
    bradley bradford: brad
    brandon brendan brenda: bren
    caitlin caitlyn kaitlyn katelyn: cait kate katie
    calvin: cal
    cameron camille camila camilla: cam cami cammy milla
    caroline carolyn carolina carol: carrie caro carly lina
    carlos carl carlo charles charlotte charlene: charlie charley chuck chas chaz carlito char lottie
    cassandra: cass cassie sandra
    catherine cathryn catalina caterina katherine katharine kathryn kathleen katarina katrina katerina yekaterina ekaterina: kate katie katy kat kathy cathy cat cate kay kit kitty kati trina katya
    cecilia cecily: cece ceci celia
    chelsea: chels
    christina christine christopher christian kristina kristine kristen kristin kirsten cristina cristian christiana cristiano: chris kris christy christie kristy kristi tina chrissy crissy cris topher kit
    clayton: clay
    clifford clifton: cliff
    clinton: clint
    cornelius: neil corny
    cynthia lucinda: cindy cyndi
    daniel danielle daniela daniella danilo: dan danny dani dannie danni
    david davide: dave davey davy
    deborah debra: deb debbie debby
    dennis denise denis: den denny dee
    derek derrick: rick
    dominic dominique dominick: dom nic nick
    donald donovan donna: don donnie donny
    dorothy dorothea: dot dottie dolly dora thea
    douglas: doug dougie
    edward eduardo edmund edwin edgar: ed eddie eddy ned ted teddy
    eleanor elena eleonora: ellie ella nell nora lena nellie
    elizabeth elisabeth elisabetta: liz lizzie lizzy beth betty betsy bess eliza elsie libby ellie lisa liza elise bette
    emanuel manuel emmanuel manuela emmanuelle: manny manu
    emma: em emmy
    ernest ernesto: ernie
    esther: essie
    eugene eugenia: gene genie
    evelyn evangeline eva: eve evie
    ezekiel: zeke
    felicia felicity: fliss flick
    florence: flo flossie
    frances francis francisco francesca francesco franklin: fran frank frankie paco pancho cisco franny
    frederick frederic federico frederica: fred freddie freddy fede rick
    gabriel gabriela gabriella gabrielle: gabe gabby gabi gaby bella ella
    geoffrey jeffrey: geoff jeff
    georgia georgina george giorgio: georgie gina
    gerald gerard geraldine geronimo: gerry jerry
    gilbert: gil bert
    giovanni giovanna: gio vanni gianni
    gregory grigory: greg gregg
    guadalupe: lupe lupita
    gwendolyn: gwen wendy
    harold harrison henry harriet henrietta: harry hal hank hattie etta
    helen helena elena: nell lena nellie
    herbert: herb bert
    howard: howie
    ignacio: nacho
    isaac: ike
    isabel isabella isabelle: izzy izzie bella belle isa
    jacob jakob: jake jay
    jacqueline jacquelyn: jackie jacqui
    james jameson: jim jimmy jamie jay
    jane janet janice: jan janie
    jason jayden: jay jase
    jean jeanette jeanne: jeannie jenny
    jennifer: jen jenn jenny jenni
    jeremy jeremiah jerome: jerry jem
    jessica jesse: jess jessie jessi
    joan joanna joanne johanna: jo joey joanie
    john jonathan johnathan johannes juan: jon johnny jonny jack jonno nathan
    jose josefina josephine joseph giuseppe: joe joey jo josie pepe pepper fina jojo
    joshua josiah: josh
    joyce: joy
    judith: judy judi jude
    julia julian juliana juliet julie julianne julius: jules jule
    justin justine: jus
    kenneth: ken kenny
    kimberly kimberley: kim kimmy kimmie
    lawrence laurence lorenzo: larry laurie lars
    laura lauren laurel lorraine: laurie lori
    leonard leonardo leo leonel: leo lenny len leon
    leslie lesley: les
    lillian lily liliana: lil lilly lily
    lindsay lindsey: linds
    lucas lucy lucia luciana lucille lucinda: luke lou lulu
    louis louise luis luisa louisa: lou louie lulu
    madeline madeleine madelyn magdalena madison: maddie maddy lena magda mads
    margaret margarita margot marguerite: maggie meg peggy peg margie marge greta daisy rita megan
    maria marie mary miriam mariana marianne: molly polly mimi mari may mia mamie
    marcus marco marcos mark marcel marcelo: marc mark marky
    martin martina martha: marty tina
    matthew mateo matthias mathias matteo: matt matty teo
    maureen: mo
    maximilian maxwell maxine maximus: max maxi
    megan meghan: meg
    melanie melissa melinda: mel mindy lissa missy lindy
    meredith: merry
    michael michaela mikhail miguel mikayla michal: mike mikey mick mickey mischa misha micky
    michelle: shelly shelley mich
    mitchell: mitch
    mohammed muhammad mohamed mohammad: mo
    nancy: nan
    natalie natalia natasha: nat tasha nattie talia
    nathan nathaniel: nate nat
    nicholas nicolas nikolai nicole nicola nikola nicolette: nick nic nik nicky nikki nico niko nicki cole colette
    norman norma: norm
    oliver olivia: ollie olly liv livvy livia
    oscar: ozzie oz
    pamela: pam pammy
    patricia patrick patrice: pat patty patti tricia trish paddy patsy rick
    paul paula paulina pauline: polly pauly
    penelope: penny pen
    peter pedro: pete petey
    philip phillip philippa philippe: phil pip pippa
    priya priyanka: pri piya
    prudence: prue
    rachel rachael raquel: rach rae
    rajesh rajiv rajan rajeev: raj
    randall randolph: randy
    raymond ramona ramon: ray
    rebecca rebekah: becky becca bex beck bec
    reginald regina: reg reggie gina
    richard ricardo riccardo: rick ricky rich richie dick ritchie rico
    robert roberto roberta robin: rob bob bobby robbie robby bert bobbie
    roderick rodrigo rodney: rod roddy
    roger: rog
    ronald veronica: ron ronnie vera nica
    rosemary rosalind rosa rosalie rose roseanne: rosie rose roz
    russell: russ rusty
    samuel samantha samson samir: sam sammy sammie
    sarah sara: sadie sal sally
    sebastian: seb bas bash
    sheldon shelby: shel shelly
    simon simone: si
    sophia sofia sophie: soph
    stanley stanislav: stan
    stephanie stefanie stefan stephen steven: steph steve stevie stef steffi
    sue susan susanna suzanne susannah: susie suzie suzy suki sukie
    sylvia silvia: syl
    tabitha: tabby
    tamara: tammy tam
    terence terrance teresa theresa: terry tess tessa terri tracy reese
    thaddeus: tad thad
    theodore theodora: theo ted teddy dora thea
    thomas tomas tommaso: tom tommy tomo
    tiffany: tiff tiffy
    timothy: tim timmy
    tobias: toby
    valentina valerie valentin valentino: val valya
    vanessa: nessa van
    victor victoria: vic vicky vicki tori vik
    vincent vincenzo: vince vinny vinnie enzo
    virginia: ginny ginger
    walter: walt wally
    wesley: wes
    whitney: whit
    william wilhelmina wilfred wilson: will bill billy willie willy liam mina wilf
    winifred winston: winnie win
    yolanda: yoli
    zachary zachariah: zach zack zac zak
    """
}
