import Foundation

/// A note as an Obsidian Markdown file (#5652).
enum ObsidianNoteText {
  private static let markerKey = "enviousmeet-id:"
  private static let maxFileNameBytes = 120

  /// The whole file: properties, title, people, then the note.
  static func text(of note: MeetingNote, marker: UUID, timeZone: TimeZone) -> String {
    var front = ["---", "date: \(day(note.date, timeZone))"]
    var peopleLine: String?
    if let people = note.people {
      let names = people.names.compactMap {
        people.wereInTheCall ? link($0) : nonEmpty(singleLine($0))
      }
      if !names.isEmpty {
        front.append("people:")
        front += names.map { "  - \(yamlQuoted($0))" }
        let shown = people.wereInTheCall ? names : names.map(escaped)
        peopleLine = "\(escaped(people.heading)): \(shown.joined(separator: ", "))"
      }
    }
    front.append("\(markerKey) \(marker.uuidString)")
    front.append("---")

    var sections = [front.joined(separator: "\n")]
    if let title = nonEmpty(singleLine(note.title)) { sections.append("# \(escaped(title))") }
    if let peopleLine { sections.append(peopleLine) }
    if !note.blocks.isEmpty { sections.append(body(note.blocks)) }
    return sections.joined(separator: "\n\n") + "\n"
  }

  /// "2026-12-23 Pricing review with Acme", without an extension. Never empty.
  static func fileName(for note: MeetingNote, timeZone: TimeZone) -> String {
    let forbidden = Set("[]#^|\\/:*?\"<>".unicodeScalars)
    var kept = String.UnicodeScalarView()
    for scalar in note.title.unicodeScalars {
      if scalar.properties.isWhitespace {
        kept.append(" ")
      } else if !forbidden.contains(scalar), scalar.properties.generalCategory != .control {
        kept.append(scalar)
      }
    }
    let title = singleLine(String(kept)).drop(while: { $0 == "." || $0 == " " })

    var name = day(note.date, timeZone)
    var rest = " \(title)"
    var bytes = name.utf8.count
    var end = rest.startIndex
    while end < rest.endIndex {
      let size = String(rest[end]).utf8.count
      if bytes + size > maxFileNameBytes { break }
      bytes += size
      end = rest.index(after: end)
    }
    rest = String(rest[..<end])
    while rest.last == " " || rest.last == "." { rest.removeLast() }
    name += rest
    return name
  }

  /// Our id from the properties at the top of the file, and nowhere else.
  static func marker(in fileText: some StringProtocol) -> UUID? {
    var lines = fileText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .makeIterator()
    guard let first = lines.next(),
      first.drop(while: { $0 == "\u{FEFF}" }).trimmingCharacters(in: .whitespaces) == "---"
    else { return nil }
    var found: UUID?
    while let line = lines.next() {
      let end = line.trimmingCharacters(in: .whitespaces)
      if end == "---" || end == "..." { return found }
      if line.hasPrefix(markerKey) {
        let value = line.dropFirst(markerKey.count)
          .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
        found = UUID(uuidString: value)
      }
    }
    return nil
  }

  // MARK: - Body

  private static func body(_ blocks: [MeetingNote.Block]) -> String {
    var result = ""
    var previousWasItem = false
    for block in blocks {
      let line: String
      var isItem = true
      switch block {
      case .heading(let level, let text):
        line = "\(String(repeating: "#", count: min(max(level, 1), 6))) \(render(text))"
        isItem = false
      case .paragraph(let text):
        line = render(text)
        isItem = false
      case .bullet(let depth, let text):
        line = "\(indent(depth))- \(render(text))"
      case .numbered(let depth, let number, let text):
        line = "\(indent(depth))\(number). \(render(text))"
      case .task(let depth, let done, let text):
        line = "\(indent(depth))- [\(done ? "x" : " ")] \(render(text))"
      }
      if !result.isEmpty { result += previousWasItem && isItem ? "\n" : "\n\n" }
      result += line
      previousWasItem = isItem
    }
    return result
  }

  private static func indent(_ depth: Int) -> String {
    String(repeating: "\t", count: max(depth, 0))
  }

  private static func render(_ text: MeetingNote.Text) -> String {
    switch text {
    case .markdown(let markdown): markdown
    case .plain(let plain): escaped(singleLine(plain))
    }
  }

  // MARK: - Text

  /// Puts a backslash before what Obsidian would read as a mark.
  private static func escaped(_ text: String) -> String {
    var result = ""
    var previous: Unicode.Scalar?
    let scalars = Array(text.unicodeScalars)
    for (index, scalar) in scalars.enumerated() {
      let next = index + 1 < scalars.count ? scalars[index + 1] : nil
      let isMark =
        switch scalar {
        case "\\", "*", "_", "[", "]", "<", "`", "|", "$": true
        case "#": index == 0
        case "%", "=": scalar == previous || scalar == next
        default: false
        }
      if isMark { result += "\\" }
      result.unicodeScalars.append(scalar)
      previous = scalar
    }
    return result
  }

  /// Runs of spaces and line ends become one space.
  private static func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  private static func nonEmpty(_ text: String) -> String? {
    text.isEmpty ? nil : text
  }

  private static func link(_ name: String) -> String? {
    var kept = String.UnicodeScalarView()
    for scalar in name.unicodeScalars where !"[]#^|".unicodeScalars.contains(scalar) {
      kept.append(scalar)
    }
    return nonEmpty(singleLine(String(kept))).map { "[[\($0)]]" }
  }

  /// A YAML double-quoted string.
  private static func yamlQuoted(_ text: String) -> String {
    var result = "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": result += "\\\""
      case "\\": result += "\\\\"
      default:
        if scalar.properties.generalCategory == .control || scalar == "\u{2028}"
          || scalar == "\u{2029}" || scalar == "\u{FEFF}"
        {
          result += String(format: "\\u%04X", scalar.value)
        } else {
          result.unicodeScalars.append(scalar)
        }
      }
    }
    return result + "\""
  }

  private static func day(_ date: Date, _ timeZone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }
}
