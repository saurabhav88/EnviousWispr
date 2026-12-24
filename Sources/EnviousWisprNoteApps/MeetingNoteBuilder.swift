import EnviousWisprCore
import Foundation

/// Makes the one neutral note that every adapter turns into its own text (#5652).
public enum MeetingNoteBuilder {
  /// Nil when no chosen part has text.
  ///
  /// Order: summary text before its first heading, its Decisions, its Action items, the rest of
  /// the summary, the user's notes, the transcript.
  public static func note(
    from source: MeetingNoteSource, parts: NoteParts, headings: NoteHeadings
  ) -> MeetingNote? {
    var blocks: [MeetingNote.Block] = []
    if parts.summary, let summary = text(source.summary) {
      blocks += decisionsAndActionsFirst(parse(summary))
    }
    if parts.ownNotes, let notes = text(source.ownNotes) {
      blocks.append(.heading(level: 2, .plain(headings.myNotes)))
      blocks += parse(notes).map(\.block)
    }
    if parts.transcript {
      let lines = source.transcript.filter { !isBlank($0.text) }
      if !lines.isEmpty {
        blocks.append(.heading(level: 2, .plain(headings.transcript)))
        blocks += lines.map { .paragraph(.plain(transcriptText($0))) }
      }
    }
    guard !blocks.isEmpty else { return nil }

    let people = shownPeople(of: source).map {
      MeetingNote.People(
        heading: $0.wereInTheCall ? headings.people : headings.invited, names: $0.names,
        wereInTheCall: $0.wereInTheCall)
    }
    return MeetingNote(title: source.title, date: source.date, people: people, blocks: blocks)
  }

  /// A hash of what the note is made from, never of how it is written, so it changes only when
  /// the user's meeting changes. Parts that are not chosen are left out.
  public static func sourceHash(of source: MeetingNoteSource, parts: NoteParts) -> String {
    let people = shownPeople(of: source)
    let input = HashInput(
      parts: parts,
      title: source.title,
      date: source.date.timeIntervalSince1970,
      people: people?.names,
      wereInTheCall: people?.wereInTheCall,
      summary: parts.summary ? text(source.summary) : nil,
      ownNotes: parts.ownNotes ? text(source.ownNotes) : nil,
      transcript: parts.transcript
        ? source.transcript.map {
          HashInput.Line(speaker: $0.speaker, seconds: wholeSeconds($0.seconds), text: $0.text)
        } : nil)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    // Strings, booleans and finite numbers always encode.
    let encoded =
      (try? encoder.encode(input)).map { String(decoding: $0, as: UTF8.self) }
      ?? String(describing: input)
    return MeetingDocumentHash.sha256(encoded)
  }

  private struct HashInput: Encodable {
    struct Line: Encodable {
      let speaker: String
      let seconds: Int
      let text: String
    }

    let parts: NoteParts
    let title: String
    let date: TimeInterval
    let people: [String]?
    let wereInTheCall: Bool?
    let summary: String?
    let ownNotes: String?
    let transcript: [Line]?
  }

  // MARK: - Source

  private static func isBlank(_ text: some StringProtocol) -> Bool {
    text.allSatisfy(\.isWhitespace)
  }

  private static func text(_ text: String?) -> String? {
    guard let text, !isBlank(text) else { return nil }
    return text
  }

  private static func shownPeople(
    of source: MeetingNoteSource
  ) -> (names: [String], wereInTheCall: Bool)? {
    let speakers = source.speakers.filter { !isBlank($0) }
    if !speakers.isEmpty { return (speakers, true) }
    let invited = source.invited.filter { !isBlank($0) }
    return invited.isEmpty ? nil : (invited, false)
  }

  private static func wholeSeconds(_ seconds: TimeInterval) -> Int {
    seconds.isFinite ? Int(min(max(seconds, 0), 1_000_000_000)) : 0
  }

  /// "0:05 Dana: words", or "1:00:05 Dana: words" from the first hour on.
  private static func transcriptText(_ line: MeetingNoteSource.Line) -> String {
    let total = wholeSeconds(line.seconds)
    let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
    let time =
      hours > 0
      ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
      : String(format: "%d:%02d", minutes, seconds)
    let speaker = isBlank(line.speaker) ? "" : " \(line.speaker):"
    return "\(time)\(speaker) \(line.text)"
  }

  // MARK: - Markdown

  /// The headings the summary writer asks for (`MeetingSummary.finalShape`, the EG recipe).
  private static let decisionsTitle = "decisions"
  private static let actionItemsTitle = "action items"

  private struct Parsed {
    var block: MeetingNote.Block
    /// Set for a heading: its level and its title, lowercased.
    var heading: (level: Int, title: String)?
  }

  private static func decisionsAndActionsFirst(_ parsed: [Parsed]) -> [MeetingNote.Block] {
    func section(_ title: String) -> Range<Int>? {
      let starts = parsed.indices.filter { parsed[$0].heading?.title == title }
      guard starts.count == 1, let start = starts.first, let level = parsed[start].heading?.level
      else { return nil }
      let end =
        parsed.indices.dropFirst(start + 1).first {
          parsed[$0].heading.map { $0.level <= level } ?? false
        } ?? parsed.endIndex
      return start..<end
    }
    guard let decisions = section(decisionsTitle), let actions = section(actionItemsTitle),
      !decisions.overlaps(actions)
    else { return parsed.map(\.block) }
    // Text with no heading of its own stays first, or it would read as part of a moved section.
    let opening = parsed.prefix { $0.heading == nil }.indices
    let rest = parsed.indices.dropFirst(opening.count).filter {
      !decisions.contains($0) && !actions.contains($0)
    }
    return (Array(opening) + Array(decisions) + Array(actions) + rest).map { parsed[$0].block }
  }

  /// Line by line. A line that is nothing else is part of a paragraph, so no text is dropped.
  private static func parse(_ markdown: String) -> [Parsed] {
    var result: [Parsed] = []
    var paragraph: [String] = []
    // The indents of the open list levels.
    var indents: [Int] = []
    var actionLevel: Int?

    func flush() {
      guard !paragraph.isEmpty else { return }
      result.append(Parsed(block: .paragraph(.markdown(paragraph.joined(separator: "\n")))))
      paragraph = []
    }

    func depth(of indent: Int) -> Int {
      while let last = indents.last, last > indent { indents.removeLast() }
      if indents.last.map({ $0 < indent }) ?? true { indents.append(indent) }
      return indents.count - 1
    }

    for raw in markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      var line = raw
      while line.last?.isWhitespace == true { line = line.dropLast() }
      let content = line.drop(while: \.isWhitespace)
      let indent = line.prefix(upTo: content.startIndex).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }

      if content.isEmpty {
        flush()
      } else if let heading = heading(content) {
        flush()
        indents = []
        let title = heading.title.lowercased()
        if title == actionItemsTitle {
          actionLevel = heading.level
        } else if let open = actionLevel, heading.level <= open {
          actionLevel = nil
        }
        result.append(
          Parsed(
            block: .heading(level: heading.level, .markdown(heading.title)),
            heading: (heading.level, title)))
      } else if let item = bullet(content) {
        flush()
        let level = depth(of: indent)
        let block: MeetingNote.Block =
          if let done = item.done {
            .task(depth: level, done: done, .markdown(item.text))
          } else if actionLevel != nil {
            .task(depth: level, done: false, .markdown(item.text))
          } else {
            .bullet(depth: level, .markdown(item.text))
          }
        result.append(Parsed(block: block))
      } else if let item = numbered(content) {
        flush()
        result.append(
          Parsed(
            block: .numbered(
              depth: depth(of: indent), number: item.number, .markdown(item.text))))
      } else {
        if indent == 0 { indents = [] }
        paragraph.append(String(paragraph.isEmpty ? content : line))
      }
    }
    flush()
    return result
  }

  private static func heading(_ content: Substring) -> (level: Int, title: String)? {
    let level = content.prefix(while: { $0 == "#" }).count
    let rest = content.dropFirst(level)
    guard (1...6).contains(level), rest.first?.isWhitespace == true else { return nil }
    let title = rest.trimmingCharacters(in: .whitespaces)
    return title.isEmpty ? nil : (level, title)
  }

  /// `done` is nil for a bullet with no tick box.
  private static func bullet(_ content: Substring) -> (done: Bool?, text: String)? {
    guard let mark = content.first, "-*+".contains(mark),
      content.dropFirst().first?.isWhitespace == true
    else { return nil }
    // "* * *" is a divider, not a list.
    if content.allSatisfy({ $0 == mark || $0.isWhitespace }) { return nil }
    var rest = content.dropFirst().drop(while: \.isWhitespace)
    var done: Bool?
    for (box, ticked) in [("[ ]", false), ("[x]", true), ("[X]", true)] where rest.hasPrefix(box) {
      let after = rest.dropFirst(box.count)
      guard after.first?.isWhitespace ?? true else { continue }
      done = ticked
      rest = after.drop(while: \.isWhitespace)
    }
    return rest.isEmpty ? nil : (done, String(rest))
  }

  private static func numbered(_ content: Substring) -> (number: Int, text: String)? {
    let digits = content.prefix(while: { $0.isASCII && $0.isNumber })
    guard (1...9).contains(digits.count), let number = Int(digits) else { return nil }
    let rest = content.dropFirst(digits.count)
    guard rest.first == "." || rest.first == ")", rest.dropFirst().first?.isWhitespace == true
    else { return nil }
    let text = rest.dropFirst().drop(while: \.isWhitespace)
    return text.isEmpty ? nil : (number, String(text))
  }
}
