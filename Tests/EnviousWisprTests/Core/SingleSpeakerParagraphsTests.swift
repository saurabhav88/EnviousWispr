import Foundation
import Testing

@testable import EnviousWisprCore

/// #4611 T4: a one-voice transcript gets a time per natural paragraph, never per sentence, and
/// no words are lost between paragraphs. A failure here is a wrong or missing time on the page,
/// or words missing from a paragraph.
@Suite("SingleSpeakerParagraphs", .tags(.productOutcome))
struct SingleSpeakerParagraphsTests {

  /// Builds a text and its word timings from sentences, each with the pause (ms) after it.
  private func build(_ sentences: [(text: String, pauseAfterMs: Int)], msPerWord: Int = 300)
    -> (text: String, words: [ASRWordTiming])
  {
    var text = ""
    var words: [ASRWordTiming] = []
    var clock = 0
    for (index, sentence) in sentences.enumerated() {
      if index > 0 { text += " " }
      let parts = sentence.text.split(separator: " ")
      for (n, part) in parts.enumerated() {
        if n > 0 { text += " " }
        let lower = text.utf16.count
        text += part
        words.append(
          ASRWordTiming(
            word: String(part), range: lower..<text.utf16.count, startMs: clock,
            endMs: clock + msPerWord - 50))
        clock += msPerWord
      }
      clock += sentence.pauseAfterMs
    }
    return (text, words)
  }

  private func sentence(_ words: Int, end: String = ".") -> String {
    (0..<words).map { "w\($0)" }.joined(separator: " ") + end
  }

  private func slice(_ range: Range<Int>, of text: String) -> String {
    let units = Array(text.utf16)
    return String(decoding: units[range], as: UTF16.self)
  }

  @Test("a long pause at a sentence end after enough words starts a new paragraph")
  func breaksAtNaturalParagraph() throws {
    let (text, words) = build([
      (sentence(25), 300), (sentence(20), 3_000), (sentence(10), 300), (sentence(35), 0),
    ])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.count == 2)
    #expect(turns.allSatisfy { $0.speakerId == SingleSpeakerParagraphs.speakerID })
    #expect(turns[0].startMs == 0)
    #expect(turns[1].startMs == words[45].startMs)
  }

  @Test("a long pause in the middle of a sentence, or before 40 words, does not break")
  func noBreakMidSentenceOrTooShort() throws {
    let (text, words) = build([
      (sentence(30, end: ""), 3_000), (sentence(30), 300),
      (sentence(5), 3_000), (sentence(45), 0),
    ])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    // The first long pause follows no sentence end, so it does not break. The second follows
    // a sentence end once the paragraph holds 65 words, so it breaks.
    #expect(turns.count == 2)
    #expect(turns[1].startMs == words[65].startMs)
  }

  @Test("a long pause at a sentence end before 40 words does not break")
  func noBreakBeforeFortyWords() throws {
    let (text, words) = build([(sentence(20), 5_000), (sentence(20), 0)])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.count == 1)
  }

  /// A 5 minute video with no pause over a second used to show three walls of text (#5613).
  @Test("fluent speech with short pauses gets readable paragraphs that start at its longer pauses")
  func fluentSpeechGetsParagraphs() throws {
    // Nine thoughts of 7 sentences, 105 words each, 5 minutes in all. Sentences end with a pause
    // of 200 to 440 ms, and a thought with one of 620 to 820 ms.
    let lengths = [8, 22, 15, 11, 19, 12, 18]
    let sentences = (0..<63).map { n in
      (
        text: sentence(lengths[n % 7]),
        pauseAfterMs: n % 7 == 6 ? 620 + (n * 37) % 200 : 200 + (n * 53) % 240
      )
    }
    let (text, words) = build(sentences)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.map(\.startMs) == (0..<9).map { words[$0 * 105].startMs })
    let rebuilt = turns.map { slice($0.originalTextRange, of: text) }.joined(separator: " ")
    #expect(rebuilt == text)
  }

  @Test("the longest pause wins over the first sentence end that is far enough")
  func longestPauseWins() throws {
    var sentences = Array(repeating: (text: sentence(10), pauseAfterMs: 300), count: 20)
    sentences[11].pauseAfterMs = 700
    let (text, words) = build(sentences)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.map(\.startMs) == [0, words[120].startMs])
  }

  @Test("speech with no difference between its pauses still breaks before 75 seconds")
  func evenPausesBreakByLength() throws {
    // 100 words a minute, so the time is what limits a paragraph.
    let (text, words) = build(Array(repeating: (sentence(10), 300), count: 50), msPerWord: 600)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.count >= 5)
    for turn in turns {
      #expect(try #require(turn.endMs) - (try #require(turn.startMs)) <= 75_000)
      #expect(slice(turn.originalTextRange, of: text).hasSuffix("."))
    }
  }

  @Test("a few last words after a long pause join the paragraph before; a short file stays whole")
  func noTinyRest() throws {
    let (text, words) = build([(sentence(45), 3_000), (sentence(45), 3_000), (sentence(5), 0)])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.map(\.startMs) == [0, words[45].startMs])

    let short = build([(sentence(45), 3_000), (sentence(30), 0)])
    #expect(SingleSpeakerParagraphs.paragraphs(words: short.words, rawText: short.text)?.count == 1)
  }

  @Test("segment times with no pauses, and a script without spaces, still get paragraphs")
  func segmentTimesWithoutSpaces() throws {
    // Five minutes of 6 s segments, end to end, one Japanese sentence each.
    let piece = "これはとても長い話の中の一つの文です。"
    let size = piece.utf16.count
    let segments = (0..<50).map {
      ASRSegmentTiming(
        range: ($0 * size)..<(($0 + 1) * size), startMs: $0 * 6_000, endMs: ($0 + 1) * 6_000)
    }
    let text = String(repeating: piece, count: 50)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(segments: segments, rawText: text))
    #expect((4...8).contains(turns.count))
    #expect(turns.allSatisfy { $0.originalTextRange.count % size == 0 })
    #expect(turns.map { slice($0.originalTextRange, of: text) }.joined() == text)
  }

  @Test("no break beside words that no segment covers")
  func noBreakBesideUncoveredText() throws {
    let first = sentence(60)
    let text = first + " Not timed. " + sentence(60)
    let size = first.utf16.count
    let segments = [
      ASRSegmentTiming(range: 0..<size, startMs: 0, endMs: 18_000),
      ASRSegmentTiming(
        range: (size + 12)..<text.utf16.count, startMs: 22_000, endMs: 40_000),
    ]
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(segments: segments, rawText: text))
    #expect(turns.map(\.originalTextRange) == [0..<text.utf16.count])
  }

  @Test("the paragraphs hold every word of the text, in order")
  func noWordsLost() throws {
    let (text, words) = build([
      (sentence(45), 3_000), (sentence(45), 3_000), (sentence(45), 0),
    ])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.count == 3)
    let rebuilt = turns.map { slice($0.originalTextRange, of: text) }.joined(separator: " ")
    #expect(rebuilt == text)
  }

  @Test("an untimed word beside a pause never becomes a paragraph edge")
  func noBreakBesideUntimedWord() throws {
    let (text, words) = build([(sentence(45), 3_000), (sentence(45), 0)])
    // The first word after the long pause has no time: no break may land before or after it.
    let patched = words.enumerated().map { index, word in
      index == 45
        ? ASRWordTiming(word: word.word, range: word.range, startMs: nil, endMs: nil) : word
    }
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: patched, rawText: text))
    #expect(turns.count == 1)
  }

  @Test("a punctuation token that runs over the silence still leaves the pause, and sub-word tokens count as one word")
  func parakeetStyleTokens() throws {
    // 45 words, each timed as two tokens ("w" + "N"), then "." timed across a 3 s silence.
    var text = ""
    var tokens: [ASRWordTiming] = []
    var clock = 0
    func add(_ piece: String, _ start: Int, _ end: Int, space: Bool) {
      if space, !text.isEmpty { text += " " }
      let lower = text.utf16.count
      text += piece
      tokens.append(ASRWordTiming(word: piece, range: lower..<text.utf16.count, startMs: start, endMs: end))
    }
    func sentence(words: Int) {
      for n in 0..<words {
        add("w", clock, clock + 100, space: true)
        add("\(n)", clock + 100, clock + 250, space: false)
        clock += 300
      }
      add(".", clock, clock + 3_000, space: false)
      clock += 3_000
    }
    sentence(words: 45)
    sentence(words: 45)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: tokens, rawText: text))
    #expect(turns.count == 2)
  }

  @Test("a pause hidden in a word that runs up to the next start still breaks (Parakeet word times)")
  func pauseInsideWordDuration() throws {
    var (text, words) = build([(sentence(45), 3_000), (sentence(45), 0)])
    // Each word ends where the next starts, as Parakeet's mapped word times do.
    words = words.indices.map { i in
      let w = words[i]
      let end = i + 1 < words.count ? words[i + 1].startMs : w.endMs
      return ASRWordTiming(word: w.word, range: w.range, startMs: w.startMs, endMs: end)
    }
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    #expect(turns.count == 2)
  }

  @Test("untimed spoken words before a timed full stop are never read as silence")
  func noPauseAcrossUntimedSpeech() throws {
    // 45 words; the last ten (3 s of speech) are untimed; then "." as its own timed token.
    var text = ""
    var tokens: [ASRWordTiming] = []
    var clock = 0
    func add(_ piece: String, _ start: Int?, _ end: Int?, space: Bool) {
      if space, !text.isEmpty { text += " " }
      let lower = text.utf16.count
      text += piece
      tokens.append(ASRWordTiming(word: piece, range: lower..<text.utf16.count, startMs: start, endMs: end))
    }
    for n in 0..<45 {
      if n >= 35 { add("u\(n)", nil, nil, space: true) } else { add("w\(n)", clock, clock + 250, space: true) }
      clock += 300
    }
    add(".", clock, clock + 100, space: false)
    clock += 400
    for n in 0..<45 {
      add("v\(n)", clock, clock + 250, space: true)
      clock += 300
    }
    add(".", clock, clock + 100, space: false)
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: tokens, rawText: text))
    #expect(turns.count == 1)
  }

  @Test("mostly untimed words give no paragraph times")
  func mostlyUntimedGivesNil() {
    let (text, words) = build([(sentence(50), 0)])
    let untimed = words.enumerated().map { index, word in
      index % 2 == 0
        ? ASRWordTiming(word: word.word, range: word.range, startMs: nil, endMs: nil) : word
    }
    #expect(SingleSpeakerParagraphs.paragraphs(words: untimed, rawText: text) == nil)
  }

  @Test("one-voice paragraph turns are stored with no speaker names")
  func storedWithoutNames() throws {
    let (text, words) = build([(sentence(45), 3_000), (sentence(45), 0)])
    let turns = try #require(SingleSpeakerParagraphs.paragraphs(words: words, rawText: text))
    let row = Transcript(text: text).mergingSpeakerFields(analysis: .single, turns: turns)
    #expect(row.turns == turns)
    #expect(row.speakerNames == nil)
    #expect(row.speakerAnalysis == .single)
  }
}
