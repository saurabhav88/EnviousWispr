import Foundation

/// Binds an engine's timed words onto positions in `ASRResult.text` (#2809).
///
/// Neither ASR engine gives a character offset into `text` alongside a word's time — only a
/// word string and a start/end. This maps ONLY the correspondence that every valid
/// order-preserving alignment between the engine's words and `text`'s own words would agree
/// on: a text word that could equally be either of two identical engine words (or vice versa)
/// stays untimed rather than guessed. `text` itself is never touched.
public enum WordTimingRangeMapper {

  /// Above this many candidate (engine word × text word) pairs, the exact forced-alignment
  /// search is skipped in favor of returning no bound words for the mismatched region. The
  /// cap bounds the O(m × n) tables; it is never meant to decide a real file. #2919: Whisper's
  /// words are its own tokens, which split differently from whitespace runs on a few words per
  /// window, so the identity fast path fails and one 18,351-word file put the WHOLE transcript
  /// (m × n ≈ 337 M) over this cap, leaving every word untimed and the speaker labels lost.
  /// Callers with a natural seam (Whisper's one result per decode window) bind PER PIECE
  /// through `map(text:audioDurationMs:pieces:)`, so a piece is a few hundred words and the
  /// cap is out of reach; a whole-transcript call is the one-piece case.
  static let forcedAlignmentSearchCap = 4_000_000

  /// One engine result's share of `text`: the UTF-16 span its words may bind into, and the
  /// words the engine reported for it (#2919). Spans are ascending and non-overlapping; a
  /// text run whose start falls in no span is untimed.
  public struct Piece {
    public let span: Range<Int>
    public let words: [(word: String, startMs: Int?, endMs: Int?)]
    /// Optional per-word indicator parallel to `words` marking whether the decoder estimated
    /// `endMs` from the following token's onset (#5044).
    public let endEstimatedFromNextOnset: [Bool]?
    /// Optional per-word onset (ms) of the final subword whose `endMs` was estimated (#5044).
    public let estimatedEndAnchorStartMs: [Int?]?

    public init(
      span: Range<Int>, words: [(word: String, startMs: Int?, endMs: Int?)],
      endEstimatedFromNextOnset: [Bool]? = nil,
      estimatedEndAnchorStartMs: [Int?]? = nil
    ) {
      self.span = span
      self.words = words
      self.endEstimatedFromNextOnset = endEstimatedFromNextOnset
      self.estimatedEndAnchorStartMs = estimatedEndAnchorStartMs
    }
  }

  /// One text run with its UTF-16 range in the source `text`.
  struct TextWord {
    let range: Range<Int>
    let text: Substring
  }

  public static func map(
    text: String,
    audioDurationMs: Int,
    words: [(word: String, startMs: Int?, endMs: Int?)]
  ) -> (words: [ASRWordTiming], coverage: ASRWordTimingCoverage) {
    map(
      text: text, audioDurationMs: audioDurationMs,
      pieces: [Piece(span: 0..<text.utf16.count, words: words)])
  }

  /// Maps timed words with per-word end-time provenance (#5044).
  public static func mapWithEndProvenance(
    text: String,
    audioDurationMs: Int,
    words: [(
      word: String, startMs: Int?, endMs: Int?, endEstimatedFromNextOnset: Bool?,
      estimatedEndAnchorStartMs: Int?
    )]
  ) -> (words: [ASRWordTiming], coverage: ASRWordTimingCoverage) {
    let flags = words.map { $0.endEstimatedFromNextOnset == true }
    let anchors = words.map { $0.estimatedEndAnchorStartMs }
    let hasAnyEstimated = flags.contains(true)
    return map(
      text: text, audioDurationMs: audioDurationMs,
      pieces: [
        Piece(
          span: 0..<text.utf16.count,
          words: words.map { ($0.word, $0.startMs, $0.endMs) },
          endEstimatedFromNextOnset: hasAnyEstimated ? flags : nil,
          estimatedEndAnchorStartMs: hasAnyEstimated ? anchors : nil)
      ])
  }

  /// Binds each piece's words into the text runs that start inside that piece's span, so the
  /// forced alignment runs on one decode window at a time (#2919). Ranges, ordering and the
  /// coverage arithmetic are exactly the one-piece `map`'s; only the search is partitioned.
  public static func map(
    text: String,
    audioDurationMs: Int,
    pieces: [Piece]
  ) -> (words: [ASRWordTiming], coverage: ASRWordTimingCoverage) {
    let textWords = tokenize(text)
    let total = textWords.reduce(0) { $0 + ($1.range.upperBound - $1.range.lowerBound) }

    guard !textWords.isEmpty else {
      return ([], ASRWordTimingCoverage(timed: 0, total: 0))
    }

    // Text word index → (piece index, engine word index within that piece). A text run
    // belongs to the first piece whose span contains its start; runs before the first span or
    // between spans belong to none and stay untimed. A run a space-free piece SPLITS (#2838)
    // is recorded in `splitRuns` instead: several entries carved from one run.
    var boundEngineWord: [Int: (piece: Int, word: Int)] = [:]
    var splitRuns: [Int: [(range: Range<Int>, piece: Int, word: Int)]] = [:]
    var pieceStart = 0
    for (pieceIndex, piece) in pieces.enumerated() where !piece.words.isEmpty {
      while pieceStart < textWords.count, textWords[pieceStart].range.lowerBound < piece.span.lowerBound {
        pieceStart += 1
      }
      var pieceEnd = pieceStart
      while pieceEnd < textWords.count, textWords[pieceEnd].range.lowerBound < piece.span.upperBound {
        pieceEnd += 1
      }
      guard pieceEnd > pieceStart else { continue }
      let engineWords = piece.words.map { $0.word.trimmingCharacters(in: .whitespaces) }
      let runs = textWords[pieceStart..<pieceEnd]
      if runs.count == 1, engineWords.count > 1,
        isSpaceFreeScript(runs[runs.startIndex].text),
        let carved = spaceFreeWalk(engineWords: engineWords, run: runs[runs.startIndex])
      {
        splitRuns[pieceStart] = carved.map { (range: $0.range, piece: pieceIndex, word: $0.word) }
      } else {
        let bound = forcedBinding(engineWords: engineWords, textWords: runs.map(\.text))
        for (localJ, i) in bound {
          boundEngineWord[pieceStart + localJ] = (pieceIndex, i)
        }
      }
      pieceStart = pieceEnd
    }

    var result: [ASRWordTiming] = []
    result.reserveCapacity(textWords.count)
    var timed = 0
    func append(
      word: String, range: Range<Int>,
      engineWord: (word: String, startMs: Int?, endMs: Int?)?,
      endEstimated: Bool,
      estimatedEndAnchorStartMs: Int?
    ) {
      let length = range.upperBound - range.lowerBound
      if let engineWord, let startMs = engineWord.startMs, let endMs = engineWord.endMs,
        startMs >= 0, endMs >= startMs, endMs <= audioDurationMs
      {
        let sanitizedAnchor =
          endEstimated
          ? estimatedEndAnchorStartMs.flatMap { $0 >= startMs && $0 <= endMs ? $0 : nil }
          : nil
        result.append(
          ASRWordTiming(
            word: word, range: range, startMs: startMs, endMs: endMs,
            endEstimatedFromNextOnset: endEstimated ? true : nil,
            estimatedEndAnchorStartMs: sanitizedAnchor))
        timed += length
      } else {
        result.append(ASRWordTiming(word: word, range: range, startMs: nil, endMs: nil))
      }
    }
    for (j, textWord) in textWords.enumerated() {
      if let carved = splitRuns[j] {
        for entry in carved {
          let lower = text.utf16.index(text.utf16.startIndex, offsetBy: entry.range.lowerBound)
          let upper = text.utf16.index(text.utf16.startIndex, offsetBy: entry.range.upperBound)
          let piece = pieces[entry.piece]
          let estimated = piece.endEstimatedFromNextOnset.flatMap {
            entry.word < $0.count ? $0[entry.word] : nil
          } ?? false
          let anchorStartMs = piece.estimatedEndAnchorStartMs.flatMap {
            entry.word < $0.count ? $0[entry.word] : nil
          }
          append(
            word: String(text[lower..<upper]), range: entry.range,
            engineWord: piece.words[entry.word], endEstimated: estimated,
            estimatedEndAnchorStartMs: anchorStartMs)
        }
        continue
      }
      guard let hit = boundEngineWord[j] else {
        append(
          word: String(textWord.text), range: textWord.range, engineWord: nil, endEstimated: false,
          estimatedEndAnchorStartMs: nil)
        continue
      }
      let piece = pieces[hit.piece]
      let estimated = piece.endEstimatedFromNextOnset.flatMap {
        hit.word < $0.count ? $0[hit.word] : nil
      } ?? false
      let anchorStartMs = piece.estimatedEndAnchorStartMs.flatMap {
        hit.word < $0.count ? $0[hit.word] : nil
      }
      append(
        word: String(textWord.text), range: textWord.range,
        engineWord: piece.words[hit.word], endEstimated: estimated,
        estimatedEndAnchorStartMs: anchorStartMs)
    }
    return (result, ASRWordTimingCoverage(timed: timed, total: total))
  }

  // MARK: - Spans without words (#5414)

  /// `words` with every entry inside a span of `spans` replaced by ONE entry: the span's text
  /// with the span's own time. For a stretch the engine timed only as a whole, among words it
  /// timed one by one. The time is the engine's, never spread over the words, and the caller's
  /// coverage still counts that stretch as untimed. `words` and `spans` are each ascending and
  /// non-overlapping; spans lie inside `text`.
  package static func replacing(
    _ words: [ASRWordTiming], in text: String, with spans: [ASRSegmentTiming]
  ) -> [ASRWordTiming] {
    guard !spans.isEmpty else { return words }
    let utf16 = text.utf16
    var result: [ASRWordTiming] = []
    result.reserveCapacity(words.count + spans.count)
    var next = 0
    for span in spans {
      while next < words.count, words[next].range.lowerBound < span.range.lowerBound {
        result.append(words[next])
        next += 1
      }
      while next < words.count, words[next].range.lowerBound < span.range.upperBound { next += 1 }
      let lower = utf16.index(utf16.startIndex, offsetBy: span.range.lowerBound)
      let upper = utf16.index(utf16.startIndex, offsetBy: span.range.upperBound)
      result.append(
        ASRWordTiming(
          word: String(text[lower..<upper]), range: span.range,
          startMs: span.startMs, endMs: span.endMs))
    }
    result.append(contentsOf: words[next...])
    return result
  }

  // MARK: - Space-free scripts (#2838)

  /// A script with no spaces (Chinese, Japanese, Thai) tokenizes into ONE run per piece, so
  /// no run can equal an engine word and `forcedBinding` times nothing. Whisper splits
  /// such text into token groups of one to five characters (its own `splitTokensOnUnicode`).
  /// When those groups, laid end to end, ARE the run, the run is carved into one range per
  /// group; each carries that group's timing. Any mismatch aborts the walk and returns `nil`,
  /// so the run falls through to the forced binding exactly as before. Only reached for a
  /// single-run piece with several engine words, never for a spaced script.
  /// Whether a run holds at least one scalar from a script written without word spaces: the
  /// languages Whisper splits on Unicode rather than on spaces (zh, ja, th, lo, my, yue).
  /// A spaced-language window that happens to hold ONE word ("don't" alone) is not carved:
  /// its engine groups are sub-word pieces of a spaced word, and the forced binding is the
  /// right reader (cloud review of PR #2930).
  package static func isSpaceFreeScript(_ text: Substring) -> Bool {
    text.unicodeScalars.contains { scalar in
      switch scalar.value {
      case 0x0E00...0x0E7F,  // Thai
        0x0E80...0x0EFF,  // Lao
        0x1000...0x109F,  // Myanmar
        0x1780...0x17FF,  // Khmer
        0x3040...0x309F,  // Hiragana
        0x30A0...0x30FF,  // Katakana
        0x3400...0x4DBF,  // CJK Extension A
        0x4E00...0x9FFF,  // CJK Unified Ideographs
        0xF900...0xFAFF,  // CJK Compatibility Ideographs
        0x20000...0x2FA1F:  // CJK Extensions B and beyond
        return true
      default:
        return false
      }
    }
  }

  static func spaceFreeWalk(engineWords: [String], run: TextWord) -> [(range: Range<Int>, word: Int)]? {
    let runText = run.text.unicodeScalars.filter { !$0.properties.isWhitespace }
    let joined = engineWords.flatMap { $0.unicodeScalars.filter { !$0.properties.isWhitespace } }
    guard !joined.isEmpty, runText.elementsEqual(joined) else { return nil }

    // Walk by grapheme cluster, never by scalar: a group boundary that falls INSIDE a
    // cluster (a base kana and its combining dakuten in separate groups) would carve a range
    // that bisects a Character, so such a boundary aborts the walk (cloud review of PR #2930).
    var carved: [(range: Range<Int>, word: Int)] = []
    carved.reserveCapacity(engineWords.count)
    var cursor = run.range.lowerBound
    var clusters = run.text.makeIterator()
    for (i, engineWord) in engineWords.enumerated() {
      let needed = engineWord.unicodeScalars.filter { !$0.properties.isWhitespace }.count
      guard needed > 0 else { continue }
      var consumed = 0
      var units = 0
      while consumed < needed, let cluster = clusters.next() {
        units += cluster.utf16.count
        consumed += cluster.unicodeScalars.filter { !$0.properties.isWhitespace }.count
      }
      guard consumed == needed else { return nil }
      carved.append((range: cursor..<cursor + units, word: i))
      cursor += units
    }
    guard cursor == run.range.upperBound else { return nil }
    return carved
  }

  // MARK: - Text tokenization

  /// Whitespace-separated runs with their UTF-16 ranges. Grapheme-cluster aware (walks
  /// `Character`s, not UTF-16 units directly), so a run never splits a multi-scalar cluster.
  static func tokenize(_ text: String) -> [TextWord] {
    var tokens: [TextWord] = []
    var i = text.startIndex
    while i < text.endIndex {
      if text[i].isWhitespace {
        i = text.index(after: i)
        continue
      }
      var j = i
      while j < text.endIndex, !text[j].isWhitespace {
        j = text.index(after: j)
      }
      let lower = i.utf16Offset(in: text)
      let upper = j.utf16Offset(in: text)
      tokens.append(TextWord(range: lower..<upper, text: text[i..<j]))
      i = j
    }
    return tokens
  }

  // MARK: - Forced alignment

  /// Index into `engineWords` for each `textWords` position that every maximum
  /// order-preserving alignment (matching equal strings, indices increasing on both sides)
  /// agrees on. A position absent from the result has no forced correspondence: either no
  /// engine word matches it in order, or more than one alignment of maximum length would bind
  /// it differently.
  static func forcedBinding(engineWords: [String], textWords: [Substring]) -> [Int: Int] {
    let m = engineWords.count
    let n = textWords.count

    // Fast path: identical sequences, position for position. When both sides have the same
    // length and match everywhere, an order-preserving bijection over two equal-size index
    // sets has exactly one shape (the identity) — nothing to disambiguate, whatever repeats
    // either sequence contains.
    if m == n {
      var identity = true
      for k in 0..<m where engineWords[k] != textWords[k] {
        identity = false
        break
      }
      if identity {
        var bound: [Int: Int] = [:]
        bound.reserveCapacity(n)
        for k in 0..<n { bound[k] = k }
        return bound
      }
    }

    guard m > 0, n > 0, m * n <= forcedAlignmentSearchCap else { return [:] }

    // Forward table: L[i][j] = LCS length of engineWords[0..<i], textWords[0..<j].
    let cols = n + 1
    var forward = [Int](repeating: 0, count: (m + 1) * cols)
    for i in 1...m {
      let row = i * cols
      let prevRow = (i - 1) * cols
      for j in 1...n {
        if engineWords[i - 1] == textWords[j - 1] {
          forward[row + j] = forward[prevRow + (j - 1)] + 1
        } else {
          forward[row + j] = max(forward[prevRow + j], forward[row + (j - 1)])
        }
      }
    }
    let total = forward[m * cols + n]
    guard total > 0 else { return [:] }

    // Backward table: R[i][j] = LCS length of engineWords[i..<m], textWords[j..<n].
    var backward = [Int](repeating: 0, count: (m + 1) * cols)
    for i in stride(from: m - 1, through: 0, by: -1) {
      let row = i * cols
      let nextRow = (i + 1) * cols
      for j in stride(from: n - 1, through: 0, by: -1) {
        if engineWords[i] == textWords[j] {
          backward[row + j] = backward[nextRow + (j + 1)] + 1
        } else {
          backward[row + j] = max(backward[nextRow + j], backward[row + (j + 1)])
        }
      }
    }

    // Every (i, j) with engineWords[i] == textWords[j] that lies on some maximum alignment,
    // grouped by the rank (1-based position in the LCS) it would occupy there. A rank with
    // exactly one candidate is forced in every maximum alignment; a rank with more than one
    // is ambiguous and none of its candidates are bound.
    var candidatesByRank: [Int: [(i: Int, j: Int)]] = [:]
    for i in 0..<m {
      let fRow = i * cols
      let bRow = (i + 1) * cols
      for j in 0..<n where engineWords[i] == textWords[j] {
        let rank = forward[fRow + j] + 1
        guard rank + backward[bRow + (j + 1)] == total else { continue }
        candidatesByRank[rank, default: []].append((i, j))
      }
    }

    var bound: [Int: Int] = [:]
    for (_, candidates) in candidatesByRank where candidates.count == 1 {
      let pair = candidates[0]
      bound[pair.j] = pair.i
    }
    return bound
  }
}
