import EnviousWisprCore
import Foundation

/// Finds the words of a finished text that could mean a code name in the window (#5556): "retry count"
/// beside `retryCount`. The same words are often normal words, so each place becomes a question for a small
/// model, and `finish` turns its answers into edits.
///
/// The model learned with exactly these places, numbers and lines. A change here needs a new training.
package struct ScreenCodeNames: Sendable {
  package struct Draft: Sendable {
    package let questions: [LearnedWordCheckQuestion]
    /// Changes that need no question.
    fileprivate let sure: [ScreenSpelling.Edit]
  }

  private typealias Bytes = [UInt8]

  /// Small letters and digits, and one bit for each kind of them.
  private struct Word: Sendable {
    let letters: Bytes
    let kinds: UInt64

    init(_ letters: Bytes) {
      self.letters = letters
      kinds = letters.reduce(0) { $0 | 1 << UInt64($1 < 58 ? $1 - 48 : $1 & 63) }
    }

    /// How alike two words are at most. It costs far less than to compare them letter by letter.
    func mostAlike(_ other: Word) -> Double {
      let changes = max(
        abs(letters.count - other.letters.count), (kinds & ~other.kinds).nonzeroBitCount,
        (other.kinds & ~kinds).nonzeroBitCount)
      return 1 - Double(changes) / Double(max(letters.count, other.letters.count, 1))
    }
  }

  /// A visible name with all that a comparison needs. It is made while the user talks, not at the paste.
  private struct Name: Sendable {
    let shown: String
    let form: String
    let line: String
    /// "retry count"
    let words: String
    /// The words as a speech engine writes them, the same in one piece, and how that sounds.
    let parts: [Bytes]
    let key: Word
    let sound: Word
  }

  private let names: [Name]

  /// True when the window shows no code name.
  package var isEmpty: Bool { names.isEmpty }

  package init(items: [ScreenItem]) {
    var places: [String: (marks: Int, line: String)] = [:]
    for line in items.flatMap({ $0.text.split(whereSeparator: \.isNewline) }).map(String.init) {
      let marks = line.utf8.count { "(){}=;:<>[]_.`".utf8.contains($0) }
      for range in Self.find(Self.name, in: line) where Self.isCode(range, in: line) {
        let name = String(line[range])
        // The line that looks most like code tells the model most.
        if marks > places[name]?.marks ?? -1 { places[name] = (marks, line) }
      }
    }
    names = places.map { shown, place in
      let words = Self.find(Self.part, in: shown).map { shown[$0].lowercased() }
      let parts = words.map(Self.heard)
      let key = Word(Bytes(parts.joined()))
      return Name(
        shown: shown, form: Self.form(of: shown), line: Self.excerpt(place.line, around: shown),
        words: words.joined(separator: " "), parts: parts, key: key, sound: Self.sound(of: key))
    }
  }

  // MARK: - The names in the window

  private static let name = regex("[A-Za-z][A-Za-z0-9]*(?:[_-][A-Za-z0-9]+)*|_[A-Za-z0-9_]+")
  /// `parseJSONFile2` is parse, JSON, File and 2.
  private static let part = regex("[A-Z]+(?=[A-Z][a-z])|[A-Z]?[a-z]+|[A-Z]+|[0-9]+")
  /// A spoken word with its "'s" or "’ll", or a part of a written one: "drainQ" has two.
  private static let piece = regex(
    "(?=[A-Za-z0-9])(?:[A-Z0-9]|[a-z](?![A-Z]))*(?:[a-z](?=[A-Z])|['’](?:s|re|ve|ll|d|t|m)\\b)?")

  private static func regex(_ pattern: String) -> NSRegularExpression? {
    try? NSRegularExpression(pattern: pattern)
  }

  private static func find(
    _ regex: NSRegularExpression?, in text: String
  ) -> [Range<String.Index>] {
    let all = NSRange(text.startIndex..., in: text)
    return regex?.matches(in: text, range: all).compactMap { Range($0.range, in: text) } ?? []
  }

  /// Two to six parts, written in a way that nobody writes in a normal sentence.
  private static func isCode(_ range: Range<String.Index>, in line: String) -> Bool {
    let name = String(line[range])
    let signs = "[A-Za-z0-9]_+[A-Za-z0-9]|[a-z0-9][A-Z]|[A-Z]{2}[a-z]|-"
    guard name.utf8.count >= 5, name.range(of: signs, options: .regularExpression) != nil
    else { return false }
    let parts = find(part, in: name)
    guard parts.count <= 6, parts.count(where: { name[$0].first?.isLetter == true }) >= 2
    else { return false }
    guard form(of: name) == "kebab" else { return true }
    // "well-known" is a normal word, but `retry-count` between code marks is a name.
    let (before, after) = (line[..<range.lowerBound], line[range.upperBound...])
    return name == name.lowercased()
      && (before.suffix(1).contains { "`'\"$<@#=:(){}[]/.\\".contains($0) }
        || after.prefix(1).contains { "`$<@#=({}[]/\\".contains($0) }
        || before.hasSuffix("--")
        || before.allSatisfy(\.isWhitespace) && after.allSatisfy(\.isWhitespace))
  }

  private static func form(of name: String) -> String {
    if name.contains("_") { return name == name.uppercased() ? "upper snake" : "snake" }
    return name.contains("-") ? "kebab" : name.first?.isUppercase == true ? "pascal" : "camel"
  }

  /// The model reads at most 110 letters of a window line.
  private static func excerpt(_ line: String, around name: String) -> String {
    let all = line.unicodeScalars
    let before = line.range(of: name, options: .literal).map { all[..<$0.lowerBound].count } ?? 0
    let start = max(0, min(before - (110 - name.count) >> 1, all.count - 110))
    return String(all.dropFirst(start).prefix(110))
  }

  // MARK: - The places in a text

  private struct Piece {
    let range: Range<String.Index>
    let heard: Bytes
    let hasEnding: Bool
    /// What stands between this piece and the one before.
    let isNewWord: Bool
    let isNewSentence: Bool
    let isAfterComma: Bool
  }

  private struct Place {
    let name: Name
    let pieces: ArraySlice<Piece>
    let range: Range<String.Index>
    let likeness: Double
    let length: Int
  }

  /// - Parameters:
  ///   - before: the same words before the AI polish, which can write a name in its own way.
  ///   - protected: places that somebody else already changes (file names).
  package func draft(
    _ text: String, before: String? = nil, saved: [String], protected: [Range<String.Index>] = []
  ) -> Draft {
    let places = names.isEmpty ? [] : places(in: text)
    guard !places.isEmpty else { return Draft(questions: [], sure: []) }
    let before = (before ?? text).lowercased()
    var kept =
      protected + ScreenNames.places(of: Set(saved.map(ScreenNameSound.plain)), in: text)
    // "Caf" in "Café" is no word.
    kept += text.split { !$0.isLetter && !$0.isNumber }.filter { $0.contains { !$0.isASCII } }
      .map { $0.startIndex..<$0.endIndex }
    // One spoken word never changes: "retrycount" may be what the user wants.
    let open = places.filter { place in
      place.pieces.dropFirst().contains(where: \.isNewWord)
        && !kept.contains { $0.overlaps(place.range) } && !isWritten(place.range, in: text)
    }
    return Draft(
      questions: open.enumerated().map { id, place in
        LearnedWordCheckQuestion(
          id: id, sentence: text, range: place.range,
          contextRange: LearnedWordCandidates.contextRange(in: text, around: place.range),
          word: place.name.shown, code: Self.facts(of: place, in: text))
      },
      sure: places.filter { place in
        isRewritten(place, in: text, before: before) && !kept.contains { $0.overlaps(place.range) }
      }.map {
        ScreenSpelling.Edit(
          range: $0.range, heard: String(text[$0.range]), shown: $0.name.shown)
      })
  }

  private static func pieces(_ text: String) -> [Piece] {
    var end = text.startIndex
    return find(piece, in: text).map { range in
      defer { end = range.upperBound }
      let gap = text[end..<range.lowerBound]
      let word = text[range].prefix { $0 != "'" && $0 != "’" }
      return Piece(
        range: range, heard: heard(word.lowercased()), hasEnding: word.endIndex < range.upperBound,
        isNewWord: !gap.isEmpty,
        isNewSentence: gap.contains { ".?!;".contains($0) || $0.isNewline },
        isAfterComma: gap.contains { ",:".contains($0) })
    }
  }

  /// For each name the places that are most like it, from left to right.
  private func places(in text: String) -> [Place] {
    let pieces = Self.pieces(text)
    var best: [Place] = []
    for first in pieces.indices {
      var (letters, hasComma) = (Bytes(), false)
      for last in first..<min(first + 8, pieces.count) {
        if last > first, pieces[last].isNewSentence { break }
        hasComma = hasComma || last > first && pieces[last].isAfterComma
        letters += pieces[last].heard
        let heard = Word(letters)
        var sound: Word?
        for n in names.indices {
          guard abs(last - first + 1 - names[n].parts.count) <= 3,
            let likeness = Self.likeness(heard, names[n], &sound),
            !hasComma || likeness >= 0.97
          else { continue }
          let range = pieces[first].range.lowerBound..<pieces[last].range.upperBound
          let place = Place(
            name: names[n], pieces: pieces[first...last], range: range,
            likeness: Self.rounded(likeness, 3), length: text[range].unicodeScalars.count)
          let isRival = { (other: Place) in
            other.name.shown == place.name.shown && other.range.overlaps(range)
          }
          // The shorter one of two that are as much alike.
          if best.filter(isRival).allSatisfy({
            (place.likeness, -place.length) > ($0.likeness, -$0.length)
          }) {
            best.removeAll(where: isRival)
            best.append(place)
          }
        }
      }
    }
    return best.sorted {
      ($0.range.lowerBound, $0.range.upperBound, $0.name.shown)
        < ($1.range.lowerBound, $1.range.upperBound, $1.name.shown)
    }
  }

  /// The text already has the name, or the place stands inside a piece of code.
  private func isWritten(_ range: Range<String.Index>, in text: String) -> Bool {
    let code = "_|[a-z][A-Z]\\w*[a-z]|=|\\w/\\w|\\w\\.\\w|\\(\\)|`|--"
    return names.contains { $0.shown == text[range] }
      || Self.word(around: range, in: text).range(of: code, options: .regularExpression) != nil
  }

  /// The user said "start upload", the window has `startUpload`, and the AI polish made `StartUpload` of it.
  /// A word that was heard as one ("YouTube") stays, and so does one that the window shows too.
  private func isRewritten(_ place: Place, in text: String, before: String) -> Bool {
    let said = text[place.range]
    return place.likeness == 1 && place.pieces.count > 1 && place.name.shown != said
      && !said.contains { $0.isWhitespace || $0 == "-" }
      && Self.word(around: place.range, in: text).trimmingCharacters(in: ["`"]) == said
      && names.count { $0.key.letters == place.name.key.letters } == 1
      && !before.contains(said.lowercased())
  }

  /// All that stands around a place up to the next space, without the marks of a sentence.
  private static func word(around range: Range<String.Index>, in text: String) -> String {
    let space = text[..<range.lowerBound].lastIndex(where: \.isWhitespace)
    let start = space.map(text.index(after:)) ?? text.startIndex
    let end = text[range.upperBound...].firstIndex(where: \.isWhitespace) ?? text.endIndex
    return text[start..<end]
      .replacingOccurrences(of: "['’]s\\b", with: "", options: .regularExpression)
      .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()"))
  }

  private static func facts(of place: Place, in text: String) -> CodeNameFacts {
    let (name, said) = (place.name, text[place.range])
    let before = text[..<place.range.lowerBound].last { !$0.isWhitespace }
    let isInside =
      before.map { $0.isASCII && $0.isLetter || "0123456789,:;)\"'".contains($0) } ?? false
    let isCapital = said.first?.isUppercase == true
    let others = place.pieces.dropFirst().filter(\.isNewWord)
    let isTitle =
      others.allSatisfy { text[$0.range.lowerBound].isUppercase } && (isCapital || !isInside)
    let (heard, shown) = (plain(said), plain(name.words))
    var note = name.form
    var sound = (likeness: 1.0, sameConsonants: true)
    if place.likeness < 0.97 {
      let near = ScreenNameSound.compare(heard: String(said), shown: name.words)
      sound = (near.likeness, near.sameConsonants)
      for text in [near.heard, near.shown] {
        note += " | " + text.map(String.init).joined(separator: " ")
      }
    }
    let flag = { (fact: Bool) in fact ? 1.0 : 0.0 }
    let isPlural = place.likeness == plural
    return CodeNameFacts(
      words: name.words, line: name.line, note: note,
      numbers: [
        place.likeness, flag(place.pieces.map(\.heard) == name.parts), flag(isPlural),
        flag(!isPlural && place.pieces.last?.hasEnding == true), flag(isInside && isCapital),
        Double(name.parts.count) / 4, flag(said.contains("-")),
        flag(others.count + 1 != name.parts.count), flag(isTitle),
        rounded(alike(heard, shown), 3),
        rounded(alike(Self.sound(of: heard), Self.sound(of: shown)), 3),
        flag(heard.letters.first == shown.letters.first), sound.likeness,
        flag(sound.sameConsonants),
      ])
  }

  // MARK: - How alike

  /// How alike a name and its plural are. No other place gets this number.
  private static let plural = 0.99

  /// 1 for the same letters, nil for another word. `sound` is the one of `heard`, made at the first need.
  private static func likeness(_ heard: Word, _ name: Name, _ sound: inout Word?) -> Double? {
    let (said, key, s) = (heard.letters, name.key.letters, UInt8(ascii: "s"))
    guard Double(min(said.count, key.count)) / Double(max(said.count, key.count)) >= 0.6,
      (heard.kinds & name.key.kinds).nonzeroBitCount * 2
        >= (heard.kinds | name.key.kinds).nonzeroBitCount
    else { return nil }
    if said == key { return 1 }
    if said.last == s, said.dropLast() == key[...] { return plural }
    if key.last == s, key.dropLast() == said[...] { return 0.97 }
    let likeness = { (letters: Double, sounds: Double) in (letters + sounds) / 2 * 0.97 }
    let most = heard.mostAlike(name.key)
    let own = sound ?? Self.sound(of: heard)
    sound = own
    guard likeness(most, own.mostAlike(name.sound)) >= 0.66 else { return nil }
    let sounds = alike(own, name.sound)
    guard likeness(most, sounds) >= 0.66 else { return nil }
    let letters = alike(heard, name.key)
    let all = likeness(letters, sounds)
    guard letters >= 0.5, all >= 0.66 else { return nil }
    if sounds >= 0.85 { return all }
    // Each word of the name was heard at least in part, and no whole other word stands between them.
    let way = way(from: said, to: key)
    var start = 0
    let isWhole = name.parts.allSatisfy { part in
      defer { start += part.count }
      let letters = way.heard >> start & (1 << part.count &- 1)
      return Double(letters.nonzeroBitCount) >= max(1, 0.4 * Double(part.count))
    }
    return isWhole && way.mostExtra < 4 ? all : nil
  }

  /// How alike two words are: 1 less the part of the letters that change.
  private static func alike(_ one: Word, _ other: Word) -> Double {
    var row = Array(0...other.letters.count)
    for letter in one.letters {
      var corner = row[0]
      row[0] += 1
      for at in other.letters.indices {
        let above = row[at + 1]
        row[at + 1] = min(above + 1, row[at] + 1, corner + (letter == other.letters[at] ? 0 : 1))
        corner = above
      }
    }
    return 1 - Double(row[row.count - 1]) / Double(max(one.letters.count, row.count - 1, 1))
  }

  /// The cheapest way to make the name from the heard letters, up to one letter of each.
  private struct Way {
    var cost = 0
    /// One bit for each letter of the name that was heard.
    var heard: UInt64 = 0
    /// How many letters in a row are too many, now and at most.
    var extra = 0
    var mostExtra = 0

    func step(cost: Int = 1, heard: UInt64 = 0, isExtra: Bool = false) -> Way {
      let extra = isExtra ? self.extra + 1 : 0
      return Way(
        cost: self.cost + cost, heard: self.heard | heard, extra: extra,
        mostExtra: max(mostExtra, extra))
    }
  }

  private static func way(from said: Bytes, to name: Bytes) -> Way {
    var row = (0...name.count).map { Way(cost: $0) }
    for letter in said {
      var corner = row[0]
      row[0] = corner.step(isExtra: true)
      for (at, other) in name.enumerated() {
        var best = letter == other ? corner.step(cost: 0, heard: 1 << UInt64(at)) : corner.step()
        corner = row[at + 1]
        // Of equal ways the first one counts.
        for way in [corner.step(isExtra: true), row[at].step()] where way.cost < best.cost {
          best = way
        }
        row[at + 1] = best
      }
    }
    return row[name.count]
  }

  /// A speech engine and a name can write the same word in two ways.
  private static let saidAs = [
    "q": "queue", "okay": "ok", "colour": "color", "jason": "json", "zero": "0", "one": "1",
    "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8",
    "nine": "9", "ten": "10",
  ]

  private static func heard(_ word: String) -> Bytes { Bytes((saidAs[word] ?? word).utf8) }

  private static func plain(_ text: some StringProtocol) -> Word {
    Word(text.lowercased().utf8.filter { 48...57 ~= $0 || 97...122 ~= $0 })
  }

  /// Letters that sound alike become one letter. The order counts.
  private static let sounds = [
    ("ph", "f"), ("ck", "k"), ("sch", "sk"), ("tch", "C"), ("ch", "C"), ("sh", "S"), ("th", "T"),
    ("gh", ""), ("kn", "n"), ("wr", "r"), ("qu", "kw"), ("x", "ks"), ("dge", "J"), ("ce", "se"),
    ("ci", "si"), ("cy", "sy"), ("c", "k"), ("q", "k"), ("z", "s"), ("ge", "Je"), ("gi", "Ji"),
    ("v", "f"), ("d", "t"), ("b", "p"),
  ].map { (Bytes($0.utf8), Bytes($1.utf8)) }

  /// The first sound of a word and the consonants behind it.
  private static func sound(of word: Word) -> Word {
    var word = word.letters
    for (letters, sound) in sounds {
      var at = 0
      while let place = word[at...].firstIndex(of: letters[0]) {
        let isHere = word[place...].starts(with: letters)
        if isHere { word.replaceSubrange(place..<(place + letters.count), with: sound) }
        at = place + (isHere ? sound.count : 1)
      }
    }
    return Word(
      word.indices.filter { at in
        at == 0 || word[at] != word[at - 1] && !"aeiouywh".utf8.contains(word[at])
      }.map { word[$0] })
  }

  /// As Python rounds: 0.985 is a little less than it looks, so it becomes 0.98.
  private static func rounded(_ value: Double, _ digits: Int) -> Double {
    Double(String(format: "%.\(digits)f", value)) ?? value
  }

  // MARK: - The answers

  /// The edits from left to right, never overlapping.
  package func finish(
    _ draft: Draft, _ decisions: [LearnedWordCheckDecision]
  ) -> [ScreenSpelling.Edit] {
    typealias Answer = (
      question: LearnedWordCheckQuestion, likeness: Double, rank: (Double, Int, Double, Int)
    )
    let answers = decisions.compactMap { decision -> Answer? in
      guard decision.approved, let score = decision.score,
        let question = draft.questions.first(where: { $0.id == decision.questionID }),
        let likeness = question.code?.numbers.first
      else { return nil }
      let length = question.sentence[question.range].unicodeScalars.count
      return (question, likeness, (Self.rounded(likeness, 2), length, score, -question.id))
    }
    var edits = draft.sure
    for (question, likeness, _) in answers.sorted(by: { $0.rank > $1.rank })
    where !edits.contains(where: { $0.range.overlaps(question.range) }) {
      let heard = String(question.sentence[question.range])
      let ending = heard.range(of: "['’]\\w+$", options: .regularExpression).map { heard[$0] }
      let plural = likeness == Self.plural ? "s" : ""
      edits.append(
        ScreenSpelling.Edit(
          range: question.range, heard: heard, shown: question.word + (ending ?? plural[...])))
    }
    // "build-caches" beside `build-cache` was written well already.
    return edits.filter { $0.heard != $0.shown }
      .sorted { $0.range.lowerBound < $1.range.lowerBound }
  }
}
