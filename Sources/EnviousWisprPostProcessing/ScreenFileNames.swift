import Foundation

/// The file names that a window shows, to write a spoken one as it is shown (#5556 part 3):
/// "session store dot swift" becomes `SessionStore.swift`.
///
/// A name counts only when it was said together with its ending, and only when one visible file fits
/// clearly better than every other. Else the words stay as they were spoken.
package struct ScreenFileNames: Sendable {
  struct File: Sendable, Equatable {
    let shown: String
    /// The words and numbers before the ending.
    let stem: [String]
    let ending: String
    /// `stem` in one piece.
    let key: String
    let length: Int

    /// Of two spellings of one name: how much this one looks like the name of a file.
    var likelihood: Int { (shown.contains(" ") ? 0 : 1) + (shown.hasSuffix("." + ending) ? 1 : 0) }
  }

  private(set) var files: [File] = []

  package var isEmpty: Bool { files.isEmpty }

  package init(texts: [String]) {
    var known: Set<String> = []
    for line in texts.flatMap({ $0.split(whereSeparator: \.isNewline) }) where line.contains(".") {
      for shown in Self.names(in: String(line)) where known.insert(shown).inserted { add(shown) }
    }
  }

  private mutating func add(_ shown: String) {
    guard let dot = shown.lastIndex(of: ".") else { return }
    let stem = Self.spoken(Self.parts(String(shown[..<dot])).map { ($0, 0) }).map(\.text)
    let ending = shown[shown.index(after: dot)...]
    let key = stem.joined()
    // "a.m" is no file.
    guard !key.isEmpty, ending.count > 1 || key.count > 1 else { return }
    let file = File(
      shown: shown, stem: stem, ending: ending.lowercased(), key: key, length: key.count)
    // The text box can still hold what was pasted before: "package.JSON" beside the file `package.json`.
    let same = files.filter { $0.key == file.key && $0.ending == file.ending }
    guard same.allSatisfy({ $0.likelihood <= file.likelihood }) else { return }
    if same.contains(where: { $0.likelihood < file.likelihood }) {
      files.removeAll(where: same.contains)
    }
    files.append(file)
  }

  // MARK: - The places in a text

  /// What changes in `text`, from left to right.
  ///
  /// - Parameters:
  ///   - before: the same words before the AI polish, which may take a number or a word out of a name.
  ///   - saved: the words the user added. A name on screen never replaces one.
  package func edits(
    in text: String, before: String? = nil, saved: [String] = []
  ) -> [(range: Range<String.Index>, shown: String)] {
    guard !files.isEmpty else { return [] }
    var found = matches(in: text)
    if let before, before != text {
      let said = matches(in: before).map(\.file)
      for file in said where !found.contains(where: { $0.file == file }) {
        guard let rest = remains(of: file, in: text) else { continue }
        let taken = found.filter { $0.range.overlaps(rest.range) }
        guard !taken.contains(where: { said.contains($0.file) }) else { continue }
        found.removeAll { $0.range.overlaps(rest.range) }
        found.append(rest)
      }
    }
    let own = saved.map { Self.parts($0).joined() }.filter { !$0.isEmpty }
    let phrases = ScreenNames.places(of: Set(saved.map(ScreenNameSound.plain)), in: text)
    return found.sorted { $0.range.lowerBound < $1.range.lowerBound }.compactMap { match in
      let said = Self.words(String(text[match.range])).flatMap(\.parts).joined()
      let shown = Self.parts(match.file.shown).joined()
      guard !own.contains(where: { said.contains($0) && !shown.contains($0) }),
        // "Open Brian Keller dot swift" with `Kellar.swift`: only a part of the saved phrase is said here.
        !phrases.contains(where: {
          $0.overlaps(match.range)
            && !shown.contains(Self.parts(String(text[$0.clamped(to: match.range)])).joined())
        })
      else { return nil }
      let range = Self.withCodeMarks(match.range, in: text)
      return text[range] == match.file.shown ? nil : (range, match.file.shown)
    }
  }

  /// The AI polish puts a file name between backticks now and then. Nobody said them.
  private static func withCodeMarks(
    _ range: Range<String.Index>, in text: String
  ) -> Range<String.Index> {
    guard range.lowerBound > text.startIndex, range.upperBound < text.endIndex,
      text[text.index(before: range.lowerBound)] == "`", text[range.upperBound] == "`"
    else { return range }
    return text.index(before: range.lowerBound)..<text.index(after: range.upperBound)
  }

  private struct Match {
    let file: File
    let range: Range<String.Index>
    /// The first word after it.
    let next: Int
    let isExact: Bool
    let score: Double

    /// Of two names that both fit as they are, the longer one was said.
    var rank: (Int, Double) { (isExact ? file.length : 0, score) }
  }

  private func matches(in text: String) -> [Match] {
    let words = Self.words(text)
    var found: [Match] = []
    var free = 0
    for ending in Self.endings(in: words) where ending.stemEnd >= free {
      guard let match = best(for: ending, in: words, from: free) else { continue }
      // "Node.js" is spoken of far more often than a file of that name is.
      if match.file.ending == "js", ScreenFileEndings.scriptProducts.contains(match.file.key) {
        continue
      }
      found.append(match)
      free = match.next
    }
    return found
  }

  private func best(for ending: Ending, in words: [Word], from free: Int) -> Match? {
    var fits: [String: (reading: Ending.Reading, fit: Double)] = [:]
    for name in Set(files.map(\.ending)) {
      for reading in ending.readings {
        let fit = ScreenFileEndings.fit(reading.said, name, strict: !ending.isMarked)
        if fit > fits[name]?.fit ?? 0 { fits[name] = (reading, fit) }
      }
    }
    guard !fits.isEmpty else { return nil }
    let said = ending.stem(in: words, from: free)
    let texts = said.map(\.text)
    // A name begins with a word: "stringUtils.ts" is not `utils.ts`.
    let begins = said.indices.map { $0 == 0 || said[$0].word != said[$0 - 1].word }
    var top: Match?
    var second: Match?
    for file in files {
      guard let (reading, fit) = fits[file.ending] else { continue }
      if !ending.isMarked,
        !(file.stem.count < 2
          ? ScreenFileEndings.saidWithoutDot : ScreenFileEndings.longSaidWithoutDot)
          .contains(file.ending)
      {
        continue
      }
      guard
        let (count, likeness) = Self.likeness(
          texts, file, begins: begins, exactly: !ending.isMarked)
      else { continue }
      let first = said[said.count - count].word
      if !ending.isMarked, reading.said == "jason", !Self.isSettingsFile(file, at: first, in: words)
      {
        continue
      }
      let match = Match(
        file: file, range: words[first].core.lowerBound..<words[reading.last].core.upperBound,
        next: reading.last + 1, isExact: likeness == 1, score: likeness * fit)
      if match.rank > top?.rank ?? (0, 0) {
        (top, second) = (match, top)
      } else if match.rank > second?.rank ?? (0, 0) {
        second = match
      }
    }
    guard let top, let second, second.rank.0 == top.rank.0 else { return top }
    return top.score - second.score >= 0.05 ? top : nil
  }

  /// Whether "package Jason" is a file and not a person: "contact Jason" and "the package Jason sent" are
  /// about somebody.
  private static func isSettingsFile(_ file: File, at first: Int, in words: [Word]) -> Bool {
    guard ScreenFileEndings.saidAsJason.contains(file.key) else { return false }
    // "The large brown package Jason sent", but "check the version in package Jason".
    let start = words[..<first].last { $0.endsPhrase || $0.isDeterminer || $0.startsPlace }
    return start.map { $0.endsPhrase || !$0.isDeterminer } ?? true
  }

  /// What the AI polish left of a name that was said: "drop flags.SQL" of `0042_drop_flags.sql`.
  private func remains(of file: File, in text: String) -> Match? {
    let words = Self.words(text)
    var top: Match?
    for ending in Self.endings(in: words) where ending.isMarked {
      guard
        let reading = ending.readings.first(where: {
          ScreenFileEndings.fit($0.said, file.ending) > 0
        })
      else { continue }
      let said = ending.stem(in: words, from: 0).reversed().prefix { file.stem.contains($0.text) }
      let score = Double(said.reduce(0) { $0 + $1.text.count }) / Double(file.length)
      guard let first = said.last?.word, score > top?.score ?? 0.4, score < 1 else { continue }
      top = Match(
        file: file, range: words[first].core.lowerBound..<words[reading.last].core.upperBound,
        next: reading.last + 1, isExact: false, score: score)
    }
    return top
  }

  // MARK: - How alike

  /// How many of the last parts of `said` are the name of `file`, and how alike they are: 1 for the same
  /// letters and numbers. Nil when it is another file. `begins` tells where a name may begin.
  ///
  /// The words are laid side by side, and each one must sound like its partner: "rota february" shares
  /// most letters with `rota_january` and is another file. A speech engine may cut one word in two, or
  /// join two.
  static func likeness(
    _ said: [String], _ file: File, begins: [Bool], exactly: Bool
  ) -> (count: Int, likeness: Double)? {
    var letters = 0
    for count in 1..<max(1, said.count + 1) {
      letters += said[said.count - count].count
      if letters == file.length, begins[said.count - count], said.suffix(count).joined() == file.key
      {
        return (count, 1)
      }
      if letters >= file.length { break }
    }
    guard !exactly, file.length >= 5 else { return nil }
    let stem = file.stem
    let most = min(said.count, stem.count * 2 + 1)
    // best[i][j]: the last i said parts are the last j parts of the name.
    var best = [[Double]](repeating: Array(repeating: -1, count: stem.count + 1), count: most + 1)
    best[0][0] = 0
    for i in 0..<most {
      for j in 0..<stem.count where best[i][j] >= 0 {
        for (heard, shown) in [(1, 1), (2, 1), (1, 2), (3, 1)]
        where i + heard <= most && j + shown <= stem.count {
          let (a, b) = (said.count - i, stem.count - j)
          let alike = wordLikeness(said[a - heard..<a], stem[b - shown..<b])
          guard alike > 0 else { continue }
          let score = best[i][j] + alike * Double(stem[b - shown..<b].reduce(0) { $0 + $1.count })
          best[i + heard][j + shown] = max(score, best[i + heard][j + shown])
        }
      }
    }
    let top = (1..<max(1, most + 1)).filter { begins[said.count - $0] }.max {
      best[$0][stem.count] < best[$1][stem.count]
    }
    guard let top else { return nil }
    let likeness = min(0.99, best[top][stem.count] / Double(file.length))
    return likeness >= 0.76 ? (top, likeness) : nil
  }

  private static func wordLikeness(_ said: ArraySlice<String>, _ stem: ArraySlice<String>) -> Double
  {
    let (heard, shown) = (said.joined(), stem.joined())
    if heard == shown { return 1 }
    if (said + stem).contains(where: { $0.first?.isNumber == true }) { return 0 }
    let alike = ScreenFileSound.likeness(heard, shown)
    guard said.count == 1, stem.count == 1 else {
      guard alike >= 0.7 else { return 0 }
      // "runbook old" is not `runbook`: one of the words is the name already.
      let alone =
        said.count > 1
        ? said.map { ScreenFileSound.likeness($0, shown) }
        : stem.map { ScreenFileSound.likeness(heard, $0) }
      return alone.contains { $0 >= max(alike, 0.9) } ? 0 : alike
    }
    // Two words that everybody knows are two words, unless they sound the same.
    let least = ScreenFileWords.isKnown(heard) && ScreenFileWords.isKnown(shown) ? 0.85 : 0.55
    return alike >= least ? alike : 0
  }
}
