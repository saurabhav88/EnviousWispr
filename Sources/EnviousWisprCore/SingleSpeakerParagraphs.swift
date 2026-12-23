import Foundation

/// Paragraph turns for an imported transcript with one voice (#4611 T4, founder 2026-11-16;
/// rule replaced in #5613): a one-speaker transcript keeps a start time per natural paragraph,
/// never one per sentence, so its page can play from a paragraph the way a meeting plays from a
/// turn.
///
/// A paragraph ends only at the end of a sentence, never mid-sentence or beside text the timings
/// do not place. Which sentence ends is decided for the whole recording at once: a break is worth
/// how far its pause stands out from this speaker's usual pause between sentences, and a
/// paragraph costs how far it is from `usualLength`. So a fluent speaker, who never pauses for a
/// second, still gets paragraphs at the longer pauses, and timings that hold no pauses give
/// paragraphs of an even length. A silence of `breakPauseMs` outweighs both. No model is asked.
///
/// Every paragraph is one `Turn` with `speakerID`, so storage, cleanup, Marked up and export
/// treat it like any speaker turn. Returns nil when the timings cannot place the text (mostly
/// untimed words, an untimed segment, out-of-order ranges): such a transcript stays one plain
/// document, as before.
public enum SingleSpeakerParagraphs {
  /// The one speaker of a single-voice transcript. Not a diarizer id; readers that draw
  /// speakers leave it unnamed.
  public static let speakerID = "single"

  /// A silence this long at a sentence end ends the paragraph, unless that would leave one under
  /// the minimum length.
  public static let breakPauseMs = 2_500
  /// Lengths are in words, or in seconds when that is more: a script without spaces has no words
  /// to count. A recording under two minimum lengths stays one paragraph.
  private static let minimumLength = 40.0
  private static let usualLength = 120.0
  /// The last paragraph may be this short after a silence of `breakPauseMs`; anything less joins
  /// the one before it.
  private static let minimumLastLength = 20.0
  /// A paragraph passes these only when no sentence ends in time.
  private static let maximumWords = 150.0
  private static let maximumMs = 75_000.0
  /// Pauses that differ by less than one step of Parakeet's clock are the same pause.
  private static let clockStepMs = 80.0
  /// How long the word before a pause takes, roughly. Parakeet's word times run each word up
  /// to the next one, so a silence shows only as a late next start (measured 2026-11-17 on two
  /// 3.2 s pauses: the longest end-to-start gap was 160 ms, and start-to-next-start less 600 ms
  /// read 2,840 and 2,760 ms, so the word itself took about 250 ms). A word pause is therefore
  /// the time from the last spoken word's start to the next start, less this.
  package static let spokenWordMs = 300

  /// One stretch of the text: a word (word timings) or a segment (segment timings). An untimed
  /// word has no times and never sits on either side of a paragraph break.
  struct Unit: Equatable {
    let range: Range<Int>
    let startMs: Int?
    let endMs: Int?
  }

  /// From word timings (Parakeet).
  public static func paragraphs(words: [ASRWordTiming], rawText: String) -> [Turn]? {
    // A transcript whose words are mostly untimed (a space-free script maps to one untimed
    // entry) has no paragraph times to give.
    let timed = words.filter { $0.startMs != nil && $0.endMs != nil }.count
    guard !words.isEmpty, timed * 5 >= words.count * 4 else { return nil }
    let units = words.map { word -> Unit in
      guard let start = word.startMs, let end = word.endMs else {
        return Unit(range: word.range, startMs: nil, endMs: nil)
      }
      return Unit(range: word.range, startMs: start, endMs: max(start, end))
    }
    return paragraphs(units: units, rawText: rawText, granularity: .word)
  }

  /// From segment timings (an engine with no word timing).
  public static func paragraphs(segments: [ASRSegmentTiming], rawText: String) -> [Turn]? {
    var units: [Unit] = []
    for segment in segments {
      guard segment.hasUsableBounds, let start = segment.startMs, let end = segment.endMs else {
        return nil
      }
      units.append(Unit(range: segment.range, startMs: start, endMs: max(start, end)))
    }
    return paragraphs(units: units, rawText: rawText, granularity: .segment)
  }

  static func paragraphs(units: [Unit], rawText: String, granularity: TurnGranularity) -> [Turn]? {
    let text = Array(rawText.utf16)
    guard !units.isEmpty else { return nil }
    // Units must be in order and inside the text; anything else cannot be placed safely.
    var cursor = 0
    for unit in units {
      guard unit.range.lowerBound >= cursor, unit.range.upperBound <= text.count,
        !unit.range.isEmpty
      else { return nil }
      cursor = unit.range.upperBound
    }

    let starts = [0] + breaks(at: sentenceEnds(units: units, text: text, granularity: granularity))

    // Paragraph ranges partition the text so no words are dropped; each is then trimmed.
    var turns: [Turn] = []
    for (n, first) in starts.enumerated() {
      let last = n + 1 < starts.count ? starts[n + 1] - 1 : units.count - 1
      let lower = n == 0 ? 0 : units[first].range.lowerBound
      let upper = n + 1 < starts.count ? units[starts[n + 1]].range.lowerBound : text.count
      guard let range = trimmed(text, lower, upper) else { continue }
      let members = units[first...last]
      turns.append(
        Turn(
          id: "\(range.lowerBound)-\(range.upperBound)", speakerId: speakerID,
          startMs: members.compactMap(\.startMs).min(), endMs: members.compactMap(\.endMs).max(),
          originalTextRange: range, granularity: granularity))
    }
    return turns.isEmpty ? nil : turns
  }

  /// A place a paragraph may end, or the edge of the recording (`pauseMs` nil).
  private struct Edge {
    /// The unit the next paragraph would start with.
    let unit: Int
    let pauseMs: Int?
    /// Words from the start of the text up to here.
    let words: Int
    let endMs: Int
    let nextStartMs: Int
  }

  /// The recording's start, every sentence end a paragraph may break at, and its end. A break
  /// needs both neighbours timed and nothing but whitespace between them, so it never lands
  /// inside text the timings do not place (an untimed word, or text no segment covered).
  private static func sentenceEnds(units: [Unit], text: [UInt16], granularity: TurnGranularity)
    -> [Edge]
  {
    let startMs = units.lazy.compactMap(\.startMs).first ?? 0
    var edges = [Edge(unit: 0, pauseMs: nil, words: 0, endMs: startMs, nextStartMs: startMs)]
    var words = 0
    // The pause is measured from the end of the last unit with speech in it: Parakeet times a
    // sentence's closing punctuation as its own token, which can stretch over the silence.
    var lastSpeechEndMs: Int?
    var lastSpeechStartMs: Int?
    for index in units.indices {
      let unit = units[index]
      if index > 0, let previousEnd = units[index - 1].endMs, let start = unit.startMs,
        onlyWhitespace(text, units[index - 1].range.upperBound, unit.range.lowerBound),
        endsSentence(text, units[index - 1].range),
        // With the last spoken word untimed, the silence before this unit is unknown.
        granularity == .segment || lastSpeechEndMs != nil
      {
        var pause = start - (lastSpeechEndMs ?? previousEnd)
        if granularity == .word, let spokenStart = lastSpeechStartMs {
          pause = max(pause, start - spokenStart - spokenWordMs)
        }
        edges.append(
          Edge(unit: index, pauseMs: pause, words: words, endMs: previousEnd, nextStartMs: start))
      }
      words += wordCount(text, unit.range)
      if hasSpeech(text, unit.range) {
        // Untimed speech leaves no known silence after the last timed word: forget it, so no
        // pause is inferred across words whose times are unknown.
        lastSpeechEndMs = unit.endMs
        lastSpeechStartMs = unit.startMs
      }
    }
    let endMs = units.lazy.reversed().compactMap(\.endMs).first ?? startMs
    edges.append(
      Edge(unit: units.count, pauseMs: nil, words: words, endMs: endMs, nextStartMs: endMs))
    return edges
  }

  /// The units that start a new paragraph: the cheapest way from the first edge to the last, the
  /// way a typesetter breaks lines. Each edge looks back one paragraph length, so the time grows
  /// with the recording and no faster.
  private static func breaks(at edges: [Edge]) -> [Int] {
    let last = edges.count - 1
    let pauses = edges.compactMap(\.pauseMs).sorted()
    guard !pauses.isEmpty, length(edges[0], edges[last]) >= 2 * minimumLength else { return [] }
    let usual = Double(pauses[pauses.count / 2])
    let standsOutBy = max(Double(pauses[pauses.count * 9 / 10]) - usual, clockStepMs)

    var cost = [Double](repeating: .infinity, count: edges.count)
    var from = [Int](repeating: 0, count: edges.count)
    cost[0] = 0
    for end in 1...last {
      for start in stride(from: end - 1, through: 0, by: -1) where cost[start] < .infinity {
        let size = length(edges[start], edges[end])
        let afterSilence = (edges[start].pauseMs ?? 0) >= breakPauseMs
        let least = end == last && afterSilence ? minimumLastLength : minimumLength
        guard size >= least || (start == 0 && end == last) else { continue }
        let overLimit = max(
          Double(edges[end].words - edges[start].words) / maximumWords,
          Double(edges[end].endMs - edges[start].nextStartMs) / maximumMs)
        let off = (size - usualLength) / usualLength
        var total = cost[start] + 3 * off * off
        if overLimit > 1 { total += 10 * overLimit }
        if let pause = edges[end].pauseMs {
          total -= pause >= breakPauseMs ? 100 : min(3, (Double(pause) - usual) / standsOutBy)
        }
        if total < cost[end] {
          cost[end] = total
          from[end] = start
        }
        // Any earlier start only makes this paragraph longer.
        if overLimit > 1 { break }
      }
    }
    var starts: [Int] = []
    var edge = from[last]
    while edge > 0 {
      starts.append(edges[edge].unit)
      edge = from[edge]
    }
    return starts.reversed()
  }

  private static func length(_ start: Edge, _ end: Edge) -> Double {
    max(Double(end.words - start.words), Double(end.endMs - start.nextStartMs) / 1_000)
  }

  /// Numbers only, for the local log: the five longest pauses between timed units (measured as
  /// the paragraph rule measures a word pause), each with
  /// whether the unit before it ends a sentence and holds speech. No text.
  public static func gapSummary(words: [ASRWordTiming], rawText: String) -> String {
    let text = Array(rawText.utf16)
    var gaps: [(ms: Int, end: Bool, speech: Bool)] = []
    for index in 1..<max(1, words.count) {
      let a = words[index - 1]
      let b = words[index]
      guard let end = a.endMs, let start = b.startMs, a.range.upperBound <= text.count else {
        continue
      }
      let fromStart = a.startMs.map { start - $0 - spokenWordMs } ?? 0
      gaps.append((max(start - end, fromStart), endsSentence(text, a.range), hasSpeech(text, a.range)))
    }
    let top = gaps.sorted { $0.ms > $1.ms }.prefix(5)
    return top.map { "\($0.ms)\($0.end ? "E" : "")\($0.speech ? "" : "P")" }.joined(separator: ",")
  }

  /// Whether the unit holds a letter or digit (not only punctuation or space).
  static func hasSpeech(_ text: [UInt16], _ range: Range<Int>) -> Bool {
    String(decoding: text[range], as: UTF16.self).unicodeScalars.contains {
      CharacterSet.alphanumerics.contains($0)
    }
  }

  static func onlyWhitespace(_ text: [UInt16], _ lower: Int, _ upper: Int) -> Bool {
    guard lower < upper else { return true }
    return text[lower..<upper].allSatisfy(isWhitespace)
  }

  private static let sentenceEnders: Set<UInt16> = Set(".?!…。？！".utf16)
  private static let closers: Set<UInt16> = Set("\"'”’)]»」』".utf16)

  /// Whether the unit's text ends a sentence (closing quotes and brackets are skipped).
  static func endsSentence(_ text: [UInt16], _ range: Range<Int>) -> Bool {
    var index = range.upperBound - 1
    while index >= range.lowerBound {
      let unit = text[index]
      if isWhitespace(unit) || closers.contains(unit) {
        index -= 1
        continue
      }
      return sentenceEnders.contains(unit)
    }
    return false
  }

  /// Words that start inside the range. A unit can be part of a word (Parakeet times sub-word
  /// tokens), so a range that continues the word before it adds nothing.
  static func wordCount(_ text: [UInt16], _ range: Range<Int>) -> Int {
    var count = 0
    var inWord = range.lowerBound > 0 && !isWhitespace(text[range.lowerBound - 1])
    for index in range {
      if isWhitespace(text[index]) {
        inWord = false
      } else if !inWord {
        inWord = true
        count += 1
      }
    }
    return count
  }

  private static func trimmed(_ text: [UInt16], _ lower: Int, _ upper: Int) -> Range<Int>? {
    var low = lower
    var high = upper
    while low < high, isWhitespace(text[low]) { low += 1 }
    while high > low, isWhitespace(text[high - 1]) { high -= 1 }
    return low < high ? low..<high : nil
  }

  private static func isWhitespace(_ unit: UInt16) -> Bool {
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0xA0 || unit == 0x3000
  }
}
