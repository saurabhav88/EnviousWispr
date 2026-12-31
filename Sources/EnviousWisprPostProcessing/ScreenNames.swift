import Foundation

/// The names of people, companies and products that a window shows, to write a spoken one as it is shown
/// (#5556).
///
/// Pure text rules, no model. The screen only supplies spellings: every change replaces words that the
/// user said, so nothing that was not said can enter the text. When two visible names fit, or the words
/// read as ordinary speech, the text stays as spoken.
package struct ScreenNames: Sendable {
  /// What the Mac and the app know about words. Injected, so the rules stay pure.
  package struct WordKnowledge: Sendable {
    /// Is this an ordinary English word?
    package let isOrdinary: @Sendable (String) -> Bool
    /// Is this a spelling that the dictionary accepts, as a word or as a well known name?
    package let isKnownSpelling: @Sendable (String) -> Bool
    /// The words of a text that read as a person, place or organisation in that text, and those of them
    /// that read as a place or an organisation ("Milan", "Kroger").
    package let nameWords: @Sendable (String) -> (all: Set<String>, places: Set<String>)
    /// Is this the full name of somebody the dictionary has an entry for ("Claude", "Monet")?
    package let isFamous: @Sendable (_ first: String, _ last: String) -> Bool
    /// Is this phrase of two or more words a dictionary entry of its own ("pull request")?
    package let isOrdinaryPhrase: @Sendable (String) -> Bool
  }

  /// A visible name: one word, or two words side by side.
  private struct Name: Sendable {
    let shown: String
    let plain: String
    let readings: [ScreenNameSound.Reading]
    /// How somebody says it who does not know the name.
    private var misread: ScreenNameSound.Reading?
    /// It has a capital inside: "QuickBooks".
    var isBrand = false
    /// It is a dictionary word with a capital: "Kestrel".
    var isLabel = false

    init(_ shown: String, isBrand: Bool = false, isLabel: Bool = false) {
      self.shown = shown
      plain = ScreenNameSound.plain(shown)
      readings = ScreenNameSound.readings(shown)
      misread = ScreenNameSound.misread(shown)
      self.isBrand = isBrand
      self.isLabel = isLabel
    }

    init(_ first: Name, _ last: Name) {
      shown = first.shown + " " + last.shown
      plain = first.plain + last.plain
      readings = first.readings.prefix(3).flatMap { a in last.readings.prefix(3).map { a + $0 } }
    }

    /// The ways to say it, against the word `said`. A real first name was not misread: "Kemal" is not Cemal.
    func readings(for said: String) -> [ScreenNameSound.Reading] {
      guard let misread, !ScreenGivenNames.contains(said) else { return readings }
      return readings + [misread]
    }

    /// Are the two about as long?
    func isNear(_ said: String) -> Bool {
      abs(plain.count - said.count) <= max(3, plain.count / 2)
    }
  }

  /// A place in a text and the visible spelling for it.
  struct Change: Sendable {
    let range: Range<String.Index>
    let shown: String
  }

  /// Two words sound the same from here on.
  static let sameSound = 0.95

  private var names: [Name] = []
  /// Two visible words side by side, for a name that was heard as one word: "Timecraft" for "Thyme Kraft".
  private var pairs: [Name] = []
  /// Visible dictionary words with a capital. Only a heard word that is no ordinary word can be one of
  /// them, and only the word check can say so.
  private var labels: [Name] = []
  /// Names with a digit, such as "n8n" and "Auth0", and how each one is said.
  private var digitNames: [String: [String]] = [:]
  /// Which words stand next to a word in a visible full name, and which stand right after it.
  private var neighbours: [String: Set<String>] = [:]
  private var followers: [String: Set<String>] = [:]
  /// The two words of each visible full name.
  private var fullNames: [(first: Name, last: Name)] = []
  /// Every visible word in small letters. A spoken spelling that is itself visible stays.
  private var visible: Set<String> = []
  private let words: WordKnowledge
  /// The words of the receivers of a mail, `ScreenNameSound.plain`. Empty in any other window.
  private let receivers: Set<String>

  var isEmpty: Bool {
    names.isEmpty && labels.isEmpty && digitNames.isEmpty && fullNames.isEmpty
  }

  // MARK: - Reading the window

  init(texts: [String], codingApp: Bool, words: WordKnowledge, receivers: [String], isMail: Bool) {
    self.words = words
    // "Dr. Leigh Anne Roby" is Leigh Roby.
    let people = receivers.map { name in
      Self.pieces(name).map(\.bare).filter { !Self.titles.contains($0.lowercased()) }
    }
    self.receivers = isMail ? Set(people.joined().map(ScreenNameSound.plain)) : []
    for line in texts.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
      read(String(line), codingApp: codingApp)
    }
    for person in people where person.count > 1 {
      addFullName(Name(person[0]), Name(person[person.count - 1]))
    }
  }

  private mutating func read(_ line: String, codingApp: Bool) {
    // "Aurélie Fontaine <aurelie@example.com>" is a person, not code.
    let text = line.replacing(/<[^<>\s]+@[^<>\s]+>/, with: "")
    let tokens = Self.pieces(text)
    for token in tokens {
      visible.insert(token.bare.lowercased())
      if !codingApp, digitNames[token.bare] == nil, Self.isDigitName(token.bare) {
        digitNames[token.bare] = Self.spoken(token.bare)
      }
    }
    // Code lines name things, not people. "Mona Feld (mona@example.com)" is a person.
    if text.contains(where: { "{};=<>".contains($0) }) || text.contains(/[\w)]\(|\(\)/) { return }
    let line = Line(
      tagged: words.nameWords(text).all, hasSmallLetters: text.contains(where: \.isLowercase),
      isCode: codingApp)
    var fullName: [Name] = []
    var before: String?
    for token in tokens {
      let kind = kind(of: token.bare, in: line)
      if kind == .name || kind == .brand {
        let name = Name(token.bare, isBrand: kind == .brand)
        // "Thyme Kraft": a dictionary word in front of a name belongs to it. Other words may stand between
        // the two.
        if fullName.isEmpty, let before { addPair(Name(before), name) }
        before = nil
        fullName.append(name)
        if !token.endsPhrase { continue }
      }
      add(fullName)
      fullName = []
      if kind == .label {
        before = token.endsPhrase ? nil : token.bare
        if ScreenNameSound.plain(token.bare).count > Self.shortName,
          !labels.contains(where: { $0.shown == token.bare })
        {
          labels.append(Name(token.bare, isLabel: true))
        }
      }
    }
    add(fullName)
  }

  private struct Line {
    /// The words that read as names in it.
    let tagged: Set<String>
    let hasSmallLetters: Bool
    let isCode: Bool
  }

  private enum Kind { case name, brand, label, other }

  private func kind(of word: String, in line: Line) -> Kind {
    let small = word.lowercased()
    let hasSmallLetters = word.contains(where: \.isLowercase)
    let isBrand = hasSmallLetters && word.dropFirst().contains(where: \.isUppercase)
    // "COROS" among small letters, "n8n": written in a way of its own.
    let isCapitals =
      !line.isCode && line.hasSmallLetters && word.count >= 4 && word.allSatisfy(\.isLetter)
      && !words.isOrdinary(small)
    let hasDigitInside =
      !line.isCode && (3...8).contains(word.count) && word.first?.isLetter == true
      && word.last?.isLetter == true && word.filter(\.isNumber).count == 1
    let plain = ScreenNameSound.plain(word)
    guard plain.count >= 2, !word.contains(where: { "._/".contains($0) }),
      word.first?.isUppercase == true || isBrand || hasDigitInside, hasSmallLetters || isCapitals
    else { return .other }
    if isBrand, isCodeWord(word, in: line) { return .other }
    let isGivenName = ScreenGivenNames.contains(word)
    if !isGivenName, Self.calendar.contains(plain) { return .other }
    if isBrand { return .brand }
    return isGivenName || hasDigitInside || line.tagged.contains(word) || !words.isOrdinary(small)
      ? .name : .label
  }

  /// `retryQueue` is code, "iPhone" and "QuickBooks" are products.
  private func isCodeWord(_ word: String, in line: Line) -> Bool {
    if word.prefix(while: \.isLowercase).count > 1 { return true }
    // "Mei-Ling" is a person in a coding app too: code writes such words in small letters.
    let isDouble =
      word.contains("-") && word.split(separator: "-").allSatisfy { $0.first?.isUppercase == true }
    let parts = Self.parts(word)
    return (parts.count > 2 || line.isCode && !isDouble) && parts.allSatisfy(words.isOrdinary)
  }

  /// Names side by side are one full name.
  private mutating func add(_ fullName: [Name]) {
    for name in fullName where !names.contains(where: { $0.shown == name.shown }) {
      names.append(name)
    }
    for (first, last) in zip(fullName, fullName.dropFirst()) {
      neighbours[first.plain, default: []].insert(last.plain)
      neighbours[last.plain, default: []].insert(first.plain)
      followers[first.plain, default: []].insert(last.plain)
      addFullName(first, last)
      addPair(first, last)
    }
  }

  private mutating func addFullName(_ first: Name, _ last: Name) {
    if !fullNames.contains(where: { ($0.first.shown, $0.last.shown) == (first.shown, last.shown) })
    {
      fullNames.append((first, last))
    }
  }

  private mutating func addPair(_ first: Name, _ last: Name) {
    let pair = Name(first, last)
    if !pairs.contains(where: { $0.shown == pair.shown }) { pairs.append(pair) }
  }

  // MARK: - Saved words

  /// The words the user added. Another name on screen never replaces one, also when it was heard with
  /// another spelling or with its numbers as words. A saved word that is itself on screen is written like
  /// any other visible name (#5772).
  struct Saved: Sendable {
    /// Two words that sound this much alike are the same saved word.
    private static let sameWord = 0.9

    /// `ScreenNameSound.plain` of each word. It holds "" when a saved word has no letters ("1099").
    private let plain: Set<String>
    private let words: [(word: String, spoken: String, readings: [ScreenNameSound.Reading])]

    init(_ words: [String]) {
      plain = Set(words.map(ScreenNameSound.plain))
      self.words = words.map {
        ($0, ScreenNames.spokenKey(ScreenNames.parts($0)), ScreenNameSound.readings($0))
      }
    }

    /// Where `text` has a saved word or phrase. No name changes any part of these places: in "Brian Keller"
    /// the first name is not free.
    func places(in text: String) -> [Range<String.Index>] {
      ScreenNames.places(of: plain, in: text)
    }

    /// Do these words say a saved one that is not `shown`? "K nine s" is the saved "K9s".
    func isSaid(by said: ArraySlice<Piece>, insteadOf shown: String) -> Bool {
      guard !words.isEmpty else { return false }
      let key = ScreenNames.spokenKey(
        said.flatMap { ScreenNames.parts($0.text) }.filter { $0 != "dot" })
      return words.contains { $0.word != shown && $0.spoken == key }
        || sounds(like: said.map(\.bare).joined(), insteadOf: shown)
    }

    /// Does this sound like a saved word that is not `shown`?
    func sounds(like heard: String, insteadOf shown: String) -> Bool {
      guard !words.isEmpty else { return false }
      let heard = ScreenNameSound.readings(heard)
      return words.contains {
        $0.word != shown
          && ScreenNameSound.similarity(heard, $0.readings, atLeast: Self.sameWord)
            >= Self.sameWord
      }
    }
  }

  /// Where `text` has one of `phrases`, also in several pieces ("Work Day" for "Workday"). They are
  /// `ScreenNameSound.plain`.
  static func places(of phrases: Set<String>, in text: String) -> [Range<String.Index>] {
    let longest = phrases.map(\.utf8.count).max() ?? 0
    guard longest > 0 else { return [] }
    let tokens = pieces(text)
    let said = tokens.map { ScreenNameSound.plain($0.bare) }
    var places: [Range<String.Index>] = []
    for first in tokens.indices where !said[first].isEmpty {
      var joined = ""
      for last in first..<tokens.count where !said[last].isEmpty {
        joined += said[last]
        if joined.utf8.count > longest { break }
        if phrases.contains(joined) { places.append(span(tokens[first...last], in: text)) }
      }
    }
    return places
  }

  // MARK: - The sure changes

  /// The changes that need no question, in no order.
  ///
  /// - Parameters:
  ///   - kept: places that stay as they are.
  ///   - onlySameSound: names that replace a word only when it sounds the same.
  func changes(
    in text: String, saved: Saved, kept: [Range<String.Index>], onlySameSound: Set<String>
  ) -> [Change] {
    guard !names.isEmpty || !digitNames.isEmpty else { return [] }
    let tokens = Self.pieces(text)
    let plain = tokens.map { ScreenNameSound.plain($0.bare) }
    let (tagged, places) = words.nameWords(text)
    var taken = tokens.map { token in kept.contains { token.core.overlaps($0) } }
    var changes: [Change] = []

    func change(_ place: Range<Int>, to shown: String) {
      for i in place { taken[i] = true }
      let range = Self.span(tokens[place], in: text)
      let heard = String(text[range])
      guard heard != shown, heard.contains(" ") || !ScreenGivenNames.isAnother(heard, than: shown),
        !onlySameSound.contains(shown)
          || ScreenNameSound.similarity(heard, shown) >= Self.sameSound
      else { return }
      changes.append(Change(range: range, shown: shown))
    }
    func isOpen(_ place: Range<Int>) -> Bool {
      !taken[place].contains(true)
    }
    /// The longest places first.
    func changeAll(upTo longest: Int, _ match: (Range<Int>) -> String?) {
      for count in stride(from: longest, through: 1, by: -1) where count <= tokens.count {
        for start in 0...(tokens.count - count) {
          let place = start..<(start + count)
          guard isOpen(place), let shown = match(place),
            !saved.isSaid(by: tokens[place], insteadOf: shown)
          else { continue }
          change(place, to: shown)
        }
      }
    }

    if !digitNames.isEmpty { changeAll(upTo: 4) { digitName(tokens[$0]) } }
    for first in tokens.indices.dropLast() {
      let place = first..<(first + 2)
      guard isOpen(place), let shown = fullName(tokens[first], tokens[first + 1]),
        !saved.isSaid(by: tokens[place], insteadOf: "\(shown.first) \(shown.last)")
      else { continue }
      change(first..<(first + 1), to: shown.first)
      change((first + 1)..<(first + 2), to: shown.last)
    }
    changeAll(upTo: 3) { place in
      name(tokens, place, plain: plain[place].joined(), tagged: tagged, places: places)
    }
    return changes
  }

  /// Are these only ordinary words? "care of" is, "Kerov" is not.
  func isOrdinary(_ text: String) -> Bool {
    Self.pieces(text).allSatisfy { words.isOrdinary($0.bare.lowercased()) }
  }

  // MARK: - Names with a digit

  private static func isDigitName(_ word: String) -> Bool {
    (3...10).contains(word.count)
      && word.wholeMatch(of: /[A-Za-z]+[0-9][A-Za-z]+|[A-Za-z]{3,}[0-9]/) != nil
  }

  private static let letters: [Character: String] = [
    "a": "ay", "b": "bee", "c": "see", "d": "dee", "e": "ee", "f": "ef", "g": "jee", "h": "aych",
    "i": "eye", "j": "jay", "k": "kay", "l": "el", "m": "em", "n": "en", "o": "oh", "p": "pee",
    "q": "kew", "r": "ar", "s": "es", "t": "tee", "u": "you", "v": "vee", "w": "dubbleyou",
    "x": "ex", "y": "wye", "z": "zee",
  ]
  private static let digits = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
  ]

  /// The sounds of a text, piece by piece. "n8n", "En8N" and "N 8 N" are all "en eight en": letters
  /// without a vowel are said one by one, the others as a word.
  private static func spoken(_ text: String) -> [String] {
    var out: [String] = []
    var run = ""
    func endRun() {
      let isWord = run.count > 1 && run.contains { "aeiouy".contains($0) }
      out += isWord ? [run] : run.map { letters[$0] ?? String($0) }
      run = ""
    }
    for character in text.lowercased() {
      if character.isLetter {
        run.append(character)
        continue
      }
      endRun()
      if character.isASCII, let digit = character.wholeNumberValue { out.append(digits[digit]) }
    }
    endRun()
    return out.map { ScreenNameSound.readings($0).first?.text ?? "" }
  }

  /// The visible name with a digit that these words say. One of them must be a digit, a letter or a word
  /// that is not ordinary.
  private func digitName(_ said: ArraySlice<Piece>) -> String? {
    guard !said.dropLast().contains(where: \.endsPhrase) else { return nil }
    let heard = said.map(\.bare)
    let isOdd = heard.contains { word in
      word.contains(where: \.isNumber) || (word.count == 1 && word != "a" && word != "I")
        || !words.isOrdinary(word.lowercased())
    }
    guard isOdd, !heard.contains(where: { digitNames[$0] != nil }) else { return nil }
    let sounds = Self.spoken(heard.joined(separator: " "))
    let fits = digitNames.filter { $0.value == sounds }
    return fits.count == 1 ? fits.first?.key : nil
  }

  // MARK: - Names to ask about

  /// A place that may be a visible name. Only a question: the word check decides.
  struct Likeness: Sendable {
    let range: Range<String.Index>
    let shown: String
    let score: Double
    /// How sure the word check must be. This replaces the limit of the check, which is set for saved words.
    let sureEnough: Double
  }

  /// The word check is asked about a visible name that sounds at least this much like the heard one. Below
  /// it the two are mostly two people.
  private static let worthAsking = 0.65
  /// The same for a dictionary word, and for a name of two words.
  private static let worthAskingForLabel = 0.75
  private static let worthAskingForPair = 0.8
  /// The most questions for one text.
  private static let mostQuestions = 16
  /// How sure the check must be about a name with the same sound.
  private static let sureForSameSound = 0.7932
  /// How sure it must be about a name with another sound.
  private static let sureForOtherSound = 0.9734
  /// How sure it must be when a second sign says yes: the other half of the full name was said ("North
  /// Mutual" for "Northe Mutual"), or several words together sound like the name ("Zed if I" for "Zedify").
  private static let sureWithSecondSign = 0.5453
  /// How sure it must be about a receiver of the mail that was heard in pieces ("Zek Shaw" for Zeqja).
  private static let sureForReceiverInPieces = 0.95
  private static let alikeForReceiverInPieces = 0.8
  /// How sure it must be about a receiver of the mail when a title stands before an unknown word: "Miss
  /// Zexua".
  private static let sureForReceiverAfterTitle = 0.8

  /// Every place that sounds a little like a visible name, the best sound first. The `kept` places are never
  /// asked about, and a saved word only when it is one of the names: then the others count too, because
  /// two names that fit decide nothing.
  func alike(in text: String, saved: Saved, kept: [Range<String.Index>]) -> [Likeness] {
    let tokens = Self.pieces(text)
    let present = Set(tokens.map(\.bare))
    let forOneWord =
      names + pairs.filter { !text.contains($0.shown) }
      + labels.filter { !present.contains($0.shown) }
    guard !forOneWord.isEmpty else { return [] }
    let plain = tokens.map { ScreenNameSound.plain($0.bare) }
    var all: [Likeness] = []
    for start in tokens.indices {
      // "Hi Yosung" for Hyosung: the greeting is no piece of the name.
      let longest = Self.greetings.contains(tokens[start].text.lowercased()) ? 1 : 3
      for count in 1...longest where start + count <= tokens.count {
        let place = start..<(start + count)
        // "Page 90, so": a yes for "Paige" replaces all these words, so a number is never one of them.
        if tokens[place].dropLast().contains(where: \.endsPhrase) || plain[place].contains("") {
          break
        }
        let range = Self.span(tokens[place], in: text)
        guard !kept.contains(where: { $0.overlaps(range) }),
          count > 1 || canBeName(tokens[start], plain[start])
        else { continue }
        let found = alike(
          to: count == 1 ? forOneWord : names, tokens, place, plain: plain[place], range: range)
        let said = plain[place].joined()
        if found.contains(where: { !saved.sounds(like: said, insteadOf: $0.shown) }) {
          all += found
        }
      }
    }
    // Places of one name that overlap count once.
    var best: [Likeness] = []
    for like in all.sorted(by: {
      ($0.score, $1.range.lowerBound) > ($1.score, $0.range.lowerBound)
    }) where !best.contains(where: { $0.shown == like.shown && $0.range.overlaps(like.range) }) {
      best.append(like)
      if best.count == Self.mostQuestions { break }
    }
    return best
  }

  /// The visible names that the words at `place` sound a little like.
  private func alike(
    to names: [Name], _ tokens: [Piece], _ place: Range<Int>, plain: ArraySlice<String>,
    range: Range<String.Index>
  ) -> [Likeness] {
    let said = plain.joined()
    guard said.count >= 2 else { return [] }
    // "My new Hokas" are more than one HOKA, and "our standard rate" already holds "Standard".
    let near = names.filter {
      $0.isNear(said) && said != $0.plain + "s" && (place.count == 1 || !plain.contains($0.plain))
    }
    guard !near.isEmpty else { return [] }
    let heard = ScreenNameSound.readings(said)
    // Two first names in a row are one name, cut in two: "Anna Lisa" for "Anneliese".
    let givenNames = plain.filter(ScreenGivenNames.contains).count
    let isGivenName = givenNames > 0 && !(place.count == 2 && givenNames == 2)
    let isSpeech = isOrdinarySpeech(tokens[place])
    return near.compactMap { name in
      let score =
        name.plain == said
        ? 1
        : ScreenNameSound.similarity(heard, name.readings(for: said), atLeast: Self.worthAsking)
      let isSame = score >= Self.sameSound
      // A real first name with another sound is somebody else: "Daniela" is not "Danielle".
      guard score >= Self.worthAsking, isSame || !isGivenName else { return nil }
      // "The calendar bridge" is not `CalendarBridge`, but "the torrent shell" may be "Torrentshell".
      if isSpeech, name.isBrand, name.plain == said { return nil }
      if name.shown.contains(" "), score < Self.worthAskingForPair { return nil }
      if name.isLabel {
        guard score >= Self.worthAskingForLabel, !words.isOrdinary(said),
          tokens[place.lowerBound].text.first?.isUppercase == true
        else { return nil }
      }
      return Likeness(
        range: range, shown: name.shown, score: score,
        sureEnough: sureEnough(about: name, score, tokens, place, plain: said))
    }
  }

  /// How sure the word check must be that the words at `place`, which sound `score` like `name`, are it.
  private func sureEnough(
    about name: Name, _ score: Double, _ tokens: [Piece], _ place: Range<Int>, plain said: String
  ) -> Double {
    let isSame = score >= Self.sameSound
    if place.count > 1 && isSame || isBeside(name, tokens, place) { return Self.sureWithSecondSign }
    let limit = isSame ? Self.sureForSameSound : Self.sureForOtherSound
    guard receivers.contains(name.plain) else { return limit }
    if score >= Self.alikeForUnknownWord, !words.isKnownSpelling(said.capitalized),
      onlyTitleAllows(name, tokens, place),
      // "I miss Zexua" has no title.
      tokens[place.lowerBound - 1].text.first?.isUppercase == true
    {
      return min(limit, Self.sureForReceiverAfterTitle)
    }
    if place.count > 1, score >= Self.alikeForReceiverInPieces,
      // "to Kipolina": the first word is no piece of the name.
      !isOrdinarySpeech([tokens[place.lowerBound]])
    {
      return min(limit, Self.sureForReceiverInPieces)
    }
    return limit
  }

  /// Can this one word be a name that was heard wrong? Not when the window shows this very word, and not
  /// when it is a normal word in small letters.
  private func canBeName(_ word: Piece, _ plain: String) -> Bool {
    !(plain.count > 2 && visible.contains(word.bare.lowercased())) && !isOrdinarySpeech([word])
  }

  /// Normal words in small letters.
  private func isOrdinarySpeech(_ said: ArraySlice<Piece>) -> Bool {
    said.allSatisfy { $0.text.first?.isLowercase == true && words.isOrdinary($0.bare.lowercased()) }
  }

  // MARK: - The other half was said right

  /// One half of a full name was said right. The other half sounds at least this much like the visible one.
  private static let alikeBesideOtherHalf = 0.8

  /// Every word that stands next to the right half of a visible full name and sounds like the other half:
  /// "Sean" in "Sean Hervey" for the visible "Shaun Hervey". When two visible people fit, or another saved
  /// word was said, the word stays.
  func otherHalves(in text: String, saved: Saved, kept: [Range<String.Index>]) -> [Change] {
    guard !fullNames.isEmpty else { return [] }
    let tokens = Self.pieces(text)
    var found: [(change: Change, isOtherSaved: Bool)] = []
    for i in tokens.indices.dropLast() {
      let (first, last) = (tokens[i], tokens[i + 1])
      let said = [first, last].map { ScreenNameSound.plain($0.bare) }
      guard text[first.core.upperBound..<last.core.lowerBound] == " ", !first.isPossessive,
        said.allSatisfy({ $0.count >= 2 }),
        [first, last].allSatisfy({ $0.bare.first?.isUppercase == true }),
        !Self.greetings.contains(first.text.lowercased()),
        !Self.titles.contains(last.text.lowercased()),
        // This very name is visible.
        !fullNames.contains(where: { $0.first.plain == said[0] && $0.last.plain == said[1] }),
        !words.isFamous(first.bare, last.bare),
        // "Can Reyes come?", "Will Dada come?": the capital that opens a sentence says nothing.
        !words.isOrdinary(first.bare.lowercased()) || !mayOpenSentence(i, tokens, in: text)
      else { continue }
      func add(_ word: Piece, _ halves: [Name], fullName: (String) -> String) {
        found += otherHalf(word, halves, in: text, kept: kept).map { change in
          (
            change,
            saved.sounds(like: word.bare, insteadOf: change.shown)
              || saved.isSaid(by: tokens[i...(i + 1)], insteadOf: fullName(change.shown))
          )
        }
      }
      add(first, fullNames.filter { $0.last.plain == said[1] }.map(\.first)) {
        "\($0) \(last.bare)"
      }
      add(last, fullNames.filter { $0.first.plain == said[0] }.map(\.last)) {
        "\(first.bare) \($0)"
      }
    }
    return Dictionary(grouping: found, by: \.change.range).values.compactMap { fits in
      let change = fits[0].change
      return fits.allSatisfy { !$0.isOtherSaved && $0.change.shown == change.shown } ? change : nil
    }
  }

  /// A comma, a dash or a new line can come before a sentence too: "Hi Angela, will Dada come?".
  private func mayOpenSentence(_ i: Int, _ tokens: [Piece], in text: String) -> Bool {
    guard i > 0 else { return true }
    let gap = text[tokens[i - 1].core.upperBound..<tokens[i].core.lowerBound]
    return tokens[i - 1].endsPhrase || gap.contains { $0.isNewline || $0.isPunctuation }
  }

  /// The visible `halves` that `word` sounds like.
  private func otherHalf(
    _ word: Piece, _ halves: [Name], in text: String, kept: [Range<String.Index>]
  ) -> [Change] {
    let range = Self.span([word], in: text)
    // The heard spelling is itself on screen: the user may mean exactly that.
    guard !halves.isEmpty, !visible.contains(word.bare.lowercased()),
      !kept.contains(where: { $0.overlaps(range) })
    else { return [] }
    let said = ScreenNameSound.plain(word.bare)
    let heard = ScreenNameSound.readings(word.bare)
    let isRealName = ScreenGivenNames.contains(word.bare)
    return halves.filter {
      // "Shane Keller" is not Shawn Keller.
      !(isRealName && ScreenGivenNames.contains($0.shown)
        && !ScreenGivenNames.soundTheSame(word.bare, $0.shown))
        && !Self.differsByS(said, $0.plain)
        && ScreenNameSound.similarity(
          heard, $0.readings(for: said), atLeast: Self.alikeBesideOtherHalf)
          >= Self.alikeBesideOtherHalf
    }.map { Change(range: range, shown: $0.shown) }
  }

  // MARK: - First and last name together

  /// One heard half of a full name.
  private struct Half {
    let plain: String
    let readings: [ScreenNameSound.Reading]
    let isKnown: Bool

    init(_ word: String, isKnown: Bool) {
      plain = ScreenNameSound.plain(word)
      readings = ScreenNameSound.readings(word)
      self.isKnown = isKnown
    }

    func likeness(to name: Name) -> Double {
      if name.plain == plain { return 1 }
      if ScreenNames.differsByS(plain, name.plain) { return 0 }
      if isKnown, !ScreenNameSound.sameConsonants(Array(readings.prefix(1)), name.readings) {
        return 0
      }
      return ScreenNameSound.similarity(readings, name.readings, atLeast: ScreenNames.alikeForHalf)
    }
  }

  /// Each half of a full name sounds at least this much like the visible half.
  private static let alikeForHalf = 0.7
  /// The two halves together: a weak half needs a nearly perfect other one.
  private static let alikeForBothHalves = 1.7
  /// Another visible full name this near to the best one fits too, so neither is taken.
  private static let marginForFullName = 0.1

  /// "Isabel McLeod" for the visible "Isobel MacLeod". Both halves must fit.
  private func fullName(_ first: Piece, _ last: Piece) -> (first: String, last: String)? {
    // "Anirudh Sir" is not Anirudh Sear.
    guard !first.endsPhrase, !first.isPossessive, !Self.titles.contains(last.text.lowercased()),
      [first.bare, last.bare].allSatisfy({
        $0.first?.isUppercase == true && $0.contains(where: \.isLowercase)
      }), !words.isFamous(first.bare, last.bare)
    else { return nil }
    let start = Half(first.bare, isKnown: words.isKnownSpelling(first.bare))
    let end = Half(last.bare, isKnown: words.isKnownSpelling(last.bare))
    // Two well known words that are both spelled right: "Carrie Fisher", "Greta Thunberg".
    if start.isKnown, end.isKnown { return nil }
    var found: [(score: Double, first: String, last: String)] = []
    for one in names {
      guard let after = followers[one.plain] else { continue }
      let a = start.likeness(to: one)
      guard a >= Self.alikeForHalf else { continue }
      for other in names where after.contains(other.plain) {
        let b = end.likeness(to: other)
        if b >= Self.alikeForHalf, a + b >= Self.alikeForBothHalves {
          found.append((a + b, one.shown, other.shown))
        }
      }
    }
    // Two visible full names fit.
    guard let best = found.max(by: { $0.score < $1.score }),
      !found.contains(where: {
        $0.score >= best.score - Self.marginForFullName
          && ($0.first, $0.last) != (best.first, best.last)
      })
    else { return nil }
    return (best.first, best.last)
  }

  /// "Torvalds" is not "Thorvald", "Roberts" is not "Robert".
  private static func differsByS(_ a: String, _ b: String) -> Bool {
    a.hasSuffix("s") != b.hasSuffix("s")
      && ![a, b].contains { word in ["x", "z", "ce", "se"].contains(where: word.hasSuffix) }
  }

  // MARK: - One name

  /// Another visible name this near to the best one fits too, so neither is taken.
  private static let marginForName = 0.08
  /// How much a word that the dictionary knows must sound like a visible name: it was probably said.
  private static let alikeForKnownWord = 0.94
  /// The same when the other half of the full name was said next to it.
  private static let alikeForKnownWordInFullName = 0.91
  /// How much a word that no dictionary knows must sound like a visible name.
  private static let alikeForUnknownWord = 0.82
  /// The same when the other half of the full name was said next to it: that half is the stronger sign.
  /// The least of these limits.
  private static let alikeForUnknownWordInFullName = 0.7
  /// The same for several words: they may be ordinary speech.
  private static let alikeForUnknownWords = 0.88
  /// The same for a short visible name, which has few sounds to be sure about.
  private static let alikeForShortName = 0.9
  /// The most letters of a short name.
  private static let shortName = 4

  /// The visible name for the words at `place`, which are `joined` together.
  private func name(
    _ tokens: [Piece], _ place: Range<Int>, plain joined: String, tagged: Set<String>,
    places: Set<String>
  ) -> String? {
    guard joined.count >= 2, !tokens[place].dropLast().contains(where: \.endsPhrase) else {
      return nil
    }
    let said = tokens[place].map(\.bare)
    guard said.allSatisfy({ $0.contains(where: \.isLetter) && !$0.contains(".") }) else {
      return nil
    }
    let same = names.filter { $0.plain == joined }
    if !same.isEmpty { return sameLetters(same, tokens, place) }
    // The spoken spelling is itself on screen: the user may mean exactly that.
    if said.contains(where: { visible.contains($0.lowercased()) }) { return nil }
    let standing = standing(of: said, tokens, place, tagged: tagged, places: places)
    guard standing != .noName else { return nil }
    let isKnown = standing == .known
    let readings = ScreenNameSound.readings(joined)
    // A well known name is said as it is normally said, an unknown one may be anything.
    let heard = isKnown ? Array(readings.prefix(1)) : readings
    let fits = names.compactMap { name -> (score: Double, name: Name)? in
      guard name.isNear(joined), !Self.differsByS(joined, name.plain) else { return nil }
      if isKnown, !isBeside(name, tokens, place),
        !ScreenNameSound.sameConsonants(heard, name.readings(for: joined))
      {
        return nil
      }
      return (
        ScreenNameSound.similarity(
          heard, name.readings(for: joined),
          atLeast: Self.alikeForUnknownWordInFullName - Self.marginForName),
        name
      )
    }.sorted { $0.score > $1.score }
    guard let best = fits.first,
      // "Mister Zaina" beside a visible Jinho: a title says that a name follows, not whose.
      best.score >= Self.sameSound || !onlyTitleAllows(best.name, tokens, place),
      let least = leastLikeness(isKnown: isKnown, best.name, tokens, place), best.score >= least,
      // Two visible names fit.
      !fits.contains(where: {
        $0.name.plain != best.name.plain && $0.score >= best.score - Self.marginForName
      })
    else { return nil }
    return best.name.shown
  }

  /// Only spaces, capitals or accents differ from the visible names in `same`.
  private func sameLetters(_ same: [Name], _ tokens: [Piece], _ place: Range<Int>) -> String? {
    let said = tokens[place].map(\.bare)
    guard let shown = same.first?.shown, same.allSatisfy({ $0.shown == shown }),
      said.joined(separator: " ") != shown
    else { return nil }
    // "Joan Miró" is not the visible "Miro": never take accents away.
    func hasAccent(_ word: String) -> Bool { word.contains { $0.isLetter && !$0.isASCII } }
    if said.contains(where: hasAccent), !hasAccent(shown) { return nil }
    let isOrdinary = said.allSatisfy { words.isOrdinary($0.lowercased()) }
    let hasSmallWord = said.contains { $0.first?.isLowercase == true }
    if place.count == 1 {
      // "notion" the idea against "Notion" the app, and "the webhook": such a word stays. "The near-pod
      // lessons": the hyphen says that these two words are one name.
      let isWord =
        !said[0].contains("-") && (isOrdinary || followsDeterminer(tokens, place.lowerBound))
      return hasSmallWord && (isWord || same[0].plain.count < 3) ? nil : shown
    }
    guard isOrdinary else { return shown }
    guard same.contains(where: \.isBrand) else { return nil }
    guard hasSmallWord, let last = said.last?.lowercased() else { return shown }
    // "fresh books", "one drive left", "the service now": ordinary words need capitals or a name's place.
    if last.hasSuffix("s") || Self.particles.contains(last) || Self.connectors.contains(last)
      || Self.adverbs.contains(last) || Self.determiners.contains(said[0].lowercased())
      || followsDeterminer(tokens, place.lowerBound)
      || words.isOrdinaryPhrase(said.joined(separator: " ").lowercased())
    {
      return nil
    }
    return shown
  }

  private enum Standing {
    /// Ordinary speech, or a place or company that was said as itself.
    case noName
    /// A name whose spelling the dictionary has.
    case known
    /// No dictionary has it: the engine may have made it of any name.
    case unknown
  }

  private func standing(
    of said: [String], _ tokens: [Piece], _ place: Range<Int>, tagged: Set<String>,
    places: Set<String>
  ) -> Standing {
    let hasCapitals = said.allSatisfy { $0.first?.isUppercase == true }
    let isOrdinary = said.allSatisfy { words.isOrdinary($0.lowercased()) }
    if isOrdinary {
      // An ordinary word counts only where it reads as a name: "Gale" in "ask Gale".
      let opensSentence = place.lowerBound == 0 || tokens[place.lowerBound - 1].endsSentence
      guard hasCapitals, !opensSentence || said.contains(where: tagged.contains) else {
        return .noName
      }
    } else {
      if said.count > 1, !hasCapitals { return .noName }
      guard hasCapitals, said.allSatisfy(words.isKnownSpelling) else { return .unknown }
    }
    // "in Milan", "the Sydney office", "ends in April": a place or a month, not the person with that sound.
    let before = place.lowerBound > 0 ? tokens[place.lowerBound - 1].text.lowercased() : ""
    let first = said[0].lowercased()
    if said.contains(where: places.contains) || Self.calendar.contains(first)
      || Self.planets.contains(first) || Self.beforePlaces.contains(before)
    {
      return .noName
    }
    // "Kroger", "Target", "Jupiter": a well known word that is no first name was said as itself.
    let isPerson = !isOrdinary && tagged.contains(said[0])
    return said.count > 1 || isPerson || Self.titles.contains(before)
      || ScreenGivenNames.contains(said[0]) ? .known : .noName
  }

  /// Was the other half of the same visible full name said next to it?
  private func isBeside(_ name: Name, _ tokens: [Piece], _ place: Range<Int>) -> Bool {
    guard let near = neighbours[name.plain] else { return false }
    return [place.lowerBound - 1, place.upperBound].contains { i in
      guard tokens.indices.contains(i) else { return false }
      let plain = ScreenNameSound.plain(tokens[i].bare)
      return plain.count >= 3 && near.contains(plain)
    }
  }

  /// How much the heard words must sound like `name`. Nil when somebody else was named.
  private func leastLikeness(
    isKnown: Bool, _ name: Name, _ tokens: [Piece], _ place: Range<Int>
  ) -> Double? {
    if isFamous(tokens, place) { return nil }
    let isBeside = isBeside(name, tokens, place)
    // "Mark Twain" is not the visible "Marc", "Linus Torvalds" is not "Thorvald".
    if isKnown || !isBeside, isInOtherFullName(tokens, place) { return nil }
    if isBeside {
      return isKnown ? Self.alikeForKnownWordInFullName : Self.alikeForUnknownWordInFullName
    }
    if isKnown { return Self.alikeForKnownWord }
    if place.count > 1 { return Self.alikeForUnknownWords }
    return name.plain.count <= Self.shortName ? Self.alikeForShortName : Self.alikeForUnknownWord
  }

  /// Does only the title before these words say that they are a name? "Mr." ends a phrase, as ever.
  private func onlyTitleAllows(_ name: Name, _ tokens: [Piece], _ place: Range<Int>) -> Bool {
    guard place.lowerBound > 0, !tokens[place.lowerBound - 1].endsPhrase else { return false }
    return Self.titles.contains(tokens[place.lowerBound - 1].text.lowercased())
      && !isBeside(name, tokens, place)
  }

  private func isFamous(_ tokens: [Piece], _ place: Range<Int>) -> Bool {
    let around = max(0, place.lowerBound - 1)..<min(tokens.count, place.upperBound + 1)
    return around.dropLast().contains { i in
      !tokens[i].endsPhrase && words.isFamous(tokens[i].bare, tokens[i + 1].bare)
    }
  }

  /// Does another name stand right before or after these words?
  private func isInOtherFullName(_ tokens: [Piece], _ place: Range<Int>) -> Bool {
    let last = tokens[place.upperBound - 1]
    if place.upperBound < tokens.count, !last.endsPhrase, !last.isPossessive {
      let after = tokens[place.upperBound].bare
      if after.count > 1, !Self.calendar.contains(after.lowercased()),
        after.first?.isUppercase == true, after.contains(where: \.isLowercase)
      {
        return true
      }
    }
    guard place.lowerBound > 0, !tokens[place.lowerBound - 1].endsPhrase else { return false }
    let before = tokens[place.lowerBound - 1].text
    // "Miss Zeqja": a title is nobody's first name.
    if Self.titles.contains(before.lowercased()) { return false }
    guard before.first?.isUppercase == true, before.contains(where: \.isLowercase) else {
      return false
    }
    // The first word of a sentence has a capital anyway: "Ask Shivon".
    let opensSentence = place.lowerBound == 1 || tokens[place.lowerBound - 2].endsSentence
    return !opensSentence || ScreenGivenNames.contains(before)
      || !words.isOrdinary(before.lowercased())
  }

  /// "the webhook", "my old notion": a word that speaks of a thing stands before, with at most one word
  /// between.
  private func followsDeterminer(_ tokens: [Piece], _ start: Int) -> Bool {
    for token in tokens[..<start].suffix(2).reversed() {
      if token.endsPhrase { return false }
      let word = token.text.lowercased()
      // "it's Notion": here the "'s" is "is".
      if Self.contractions.contains(word) { return false }
      if word == "the" || Self.determiners.contains(word) || Self.bare(word) != word
        || word.first?.isNumber == true
      {
        return true
      }
      if Self.connectors.contains(word) || Self.isVerb(word) { return false }
    }
    return false
  }

  // MARK: - Words

  /// One word of a text.
  struct Piece: Sendable {
    /// Without the punctuation around it.
    let text: String
    /// `text` without a "'s" at its end.
    let bare: String
    let core: Range<String.Index>
    /// Punctuation follows: a name does not run across it.
    let endsPhrase: Bool
    let endsSentence: Bool

    var isPossessive: Bool { bare != text }
  }

  static func pieces(_ text: String) -> [Piece] {
    var out: [Piece] = []
    var start = text.startIndex
    while start < text.endIndex {
      guard !text[start].isWhitespace else {
        start = text.index(after: start)
        continue
      }
      let end = text[start...].firstIndex(where: \.isWhitespace) ?? text.endIndex
      var (lower, upper) = (start, end)
      while lower < upper, !isWordCharacter(text[lower]) {
        let next = text.index(after: lower)
        // ".zshrc": with its dot this word is no name.
        if text[lower] == ".", next < upper, isWordCharacter(text[next]) { break }
        lower = next
      }
      while upper > lower, !isWordCharacter(text[text.index(before: upper)]) {
        upper = text.index(before: upper)
      }
      if lower < upper {
        let word = String(text[lower..<upper])
        out.append(
          Piece(
            text: word, bare: bare(word), core: lower..<upper, endsPhrase: upper < end,
            endsSentence: text[upper..<end].contains { ".?!:".contains($0) }))
      }
      start = end
    }
    return out
  }

  private static func isWordCharacter(_ character: Character) -> Bool {
    character.isLetter || character.isNumber || character == "_" || character == "$"
  }

  /// Where these words stand, without a "'s" at the end.
  static func span(_ said: ArraySlice<Piece>, in text: String) -> Range<String.Index> {
    let (first, last) = (said[said.startIndex], said[said.endIndex - 1])
    let end = text.index(last.core.upperBound, offsetBy: last.bare.count - last.text.count)
    return first.core.lowerBound..<end
  }

  static func bare(_ word: String) -> String {
    ["'s", "’s"].contains(where: word.hasSuffix) ? String(word.dropLast(2)) : word
  }

  /// The words inside one word, in small letters: "QuickBooks" is "quick" and "books".
  private static func parts(_ word: String) -> [String] {
    var out: [String] = []
    var current = ""
    let characters = Array(word)
    for (i, character) in characters.enumerated() {
      let isPart = character.isLetter || character.isNumber
      if let last = current.last {
        let next = i + 1 < characters.count ? characters[i + 1] : " "
        if !isPart || last.isNumber != character.isNumber
          || (character.isUppercase && (last.isLowercase || (last.isUppercase && next.isLowercase)))
        {
          out.append(current.lowercased())
          current = ""
        }
      }
      if isPart { current.append(character) }
    }
    return current.isEmpty ? out : out + [current.lowercased()]
  }

  private static let units = Dictionary(
    uniqueKeysWithValues: zip(
      digits + [
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen",
      ], 0...))
  private static let tens = Dictionary(
    uniqueKeysWithValues: zip(
      ["twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"],
      stride(from: 20, through: 90, by: 10)))

  /// These parts as one word, with numbers as digits and without the words that only name a mark: "episode
  /// forty one" and "episode-041" are the same.
  private static func spokenKey(_ parts: [String]) -> String {
    func isNumber(_ i: Int) -> Bool {
      guard parts.indices.contains(i) else { return false }
      return units[parts[i]] != nil || tens[parts[i]] != nil || parts[i].first?.isNumber == true
    }
    var key = ""
    var next = 0
    /// The "one" of "forty one", when `next` stands behind the ten.
    func unitAfterTen() -> Int {
      guard next < parts.count, tens[parts[next - 1]] != nil, let unit = units[parts[next]],
        (1...9).contains(unit)
      else { return 0 }
      next += 1
      return unit
    }
    while next < parts.count {
      let part = parts[next]
      next += 1
      if ["dash", "hyphen", "underscore", "dot"].contains(part)
        || (part == "point" && isNumber(next - 2) && isNumber(next))
      {
        continue
      }
      // "oh five".
      if part == "oh", isNumber(next), tens[parts[next]] == nil { continue }
      let isDigits = part.count < 10 && part.allSatisfy { $0.isASCII && $0.isNumber }
      guard var number = units[part] ?? tens[part] ?? (isDigits ? Int(part) : nil) else {
        key += part
        continue
      }
      number += unitAfterTen()
      if next < parts.count, parts[next] == "hundred", number < 100 {
        number *= 100
        next += 1
      }
      // "twenty twenty six" is a year.
      if number == 19 || number == 20, next < parts.count,
        let rest = tens[parts[next]] ?? units[parts[next]], rest >= 10
      {
        next += 1
        number = number * 100 + rest + unitAfterTen()
      }
      key += String(number)
    }
    return key
  }

  /// "drops", "gets", "returned": a form that follows a subject. Rough on purpose; only a hint.
  private static func isVerb(_ word: String) -> Bool {
    verbs.contains(word) || (word.hasSuffix("s") && actionWords.contains(String(word.dropLast())))
  }

  static let determiners: Set<String> = [
    "a", "an", "another", "any", "every", "each", "some", "no", "my", "your", "our", "their", "his",
    "her", "its", "this", "that", "these", "those", "which", "what", "whose", "one", "two", "three",
    "four", "five", "six", "seven", "eight", "nine", "ten", "many", "few", "several", "more",
    "most", "both", "all", "only", "such",
  ]
  private static let contractions: Set<String> = [
    "it's", "that's", "he's", "she's", "there's", "what's", "let's", "it’s", "that’s", "he’s",
    "she’s", "there’s", "what’s", "let’s",
  ]
  private static let connectors: Set<String> = [
    "in", "into", "inside", "from", "of", "to", "on", "at", "by", "for", "with", "and", "or", "but",
    "because", "if", "when", "while", "so", "than", "then", "as", "about", "via", "through",
    "after", "before", "until", "not", "that", "why", "how", "where",
  ]
  /// Verbs that follow a subject, and small words that stand between the two.
  private static let verbs: Set<String> = [
    "is", "was", "are", "were", "isn't", "wasn't", "has", "had", "hasn't", "can", "can't",
    "cannot", "could", "should", "shouldn't", "will", "won't", "would", "does", "doesn't", "did",
    "didn't", "must", "might", "may", "never", "always", "already", "still", "also", "just", "now",
    "sometimes", "gets", "got", "drops", "returns", "return", "runs", "run", "running", "takes",
    "take", "fires", "fails", "fail", "crashes", "crash", "throws", "throw", "calls", "called",
    "breaks", "makes", "keeps", "leaks", "blocks", "needs", "uses", "sets", "reads", "writes",
    "loads", "sends", "shows", "goes", "comes", "holds", "ignores", "skips", "handles", "expects",
    "owns", "waits", "starts", "stops", "hides", "updates", "renders", "resets", "accept",
    "accepts", "contains", "stores", "saves", "creates", "misses", "works", "lives", "belongs",
    "depends", "knows", "checks", "looks", "sits", "counts", "adds", "removes", "deletes", "rounds",
    "swallows", "forgets", "triggers", "receives", "emits", "stays", "ends", "grows", "wraps",
    "parses", "opens", "closes", "duplicates", "times", "retries", "assumes", "treats", "converts",
    "sorts", "filters", "flickers",
  ]
  static let actionWords: Set<String> = [
    "get", "set", "load", "fetch", "make", "build", "create", "add", "remove", "delete", "update",
    "save", "send", "submit", "open", "close", "show", "hide", "start", "stop", "run", "apply",
    "parse", "format", "normalize", "validate", "check", "find", "render", "handle", "reset",
    "refresh", "sync", "write", "read", "move", "copy", "export", "import", "cancel", "compute",
    "calculate", "convert", "sort", "filter", "merge", "split", "clear", "play", "pause", "print",
    "track", "schedule", "upload", "download", "generate", "retry", "resolve", "register", "select",
    "toggle", "enable", "disable", "resize", "draw", "count", "join", "leave", "notify", "charge",
    "refund", "book", "assign", "archive", "restore", "encode", "decode", "hash", "sign", "verify",
    "give", "teach", "cut", "bump", "center", "shrink", "drop", "raise", "lower", "increase",
    "rename", "call", "pass", "put", "keep", "skip", "wire", "expose", "swap", "extract", "inline",
    "document", "test", "fix", "log", "mock", "request", "return", "wrap", "flush", "drain",
    "acquire", "release", "invalidate", "estimate", "publish",
  ]
  private static let adverbs: Set<String> = [
    "now", "here", "there", "today", "again", "soon", "then", "too", "well",
  ]
  private static let particles: Set<String> = [
    "up", "in", "out", "on", "off", "down", "over", "away", "back",
  ]
  private static let planets: Set<String> = ["jupiter", "mercury", "venus", "mars", "saturn"]
  /// Words with a capital that are no names of people or products.
  private static let calendar: Set<String> = [
    "january", "february", "march", "april", "may", "june", "july", "august", "september",
    "october", "november", "december", "monday", "tuesday", "wednesday", "thursday", "friday",
    "saturday", "sunday", "christmas", "easter", "english", "french", "german", "spanish", "god",
  ]
  /// After these a well known name is a place or a thing.
  private static let beforePlaces: Set<String> = [
    "in", "near", "at", "the", "a", "an", "this", "last", "next",
  ]
  static let titles: Set<String> = [
    "mr", "mister", "mrs", "missus", "misses", "ms", "miss", "madam", "dr", "doctor", "prof",
    "professor", "sir",
  ]
  /// A title that stays as it was said. "Sir" is none: "Sir Dar" may be Serdar.
  static func isTitle(_ word: String) -> Bool {
    let word = word.lowercased()
    return word != "sir" && titles.contains(word)
  }
  private static let greetings: Set<String> = ["hi", "hey", "hello", "dear", "hiya", "thanks"]
}
