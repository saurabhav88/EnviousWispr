import EnviousWisprCore
import Foundation

/// A note as Notion Markdown (#5652). The title is the page's own, so the text does not repeat it.
enum NotionNoteText {
  /// Date, people, the note, then our marker as the last line: a page that ends with it is whole.
  static func text(
    of note: MeetingNote, marker: UUID, locale: Locale, timeZone: TimeZone
  ) -> String {
    var style = Date.FormatStyle(date: .long, time: .omitted, locale: locale)
    style.timeZone = timeZone
    var sections = [escaped(note.date.formatted(style))]
    if let people = note.people {
      let names = people.names.map(escaped).filter { !$0.isEmpty }
      if !names.isEmpty {
        sections.append("\(escaped(people.heading)): \(names.joined(separator: ", "))")
      }
    }
    var body = Body()
    for block in note.blocks { body.add(block) }
    body.closeCode()
    if !body.text.isEmpty { sections.append(body.text) }
    sections.append(NoteMarker.line(marker))
    return sections.joined(separator: "\n\n")
  }

  /// Text to show exactly as it is, on one line: a backslash goes before what Notion would read
  /// as a mark.
  static func escaped(_ text: String) -> String {
    let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    let scalars = Array(line.unicodeScalars)

    /// `&amp;` or `:smile:`: a word from `index` on that ends with `end`.
    func isName(at index: Int, endingWith end: Unicode.Scalar) -> Bool {
      let word = scalars[(index + 1)...].prefix {
        $0.isASCII && ($0.properties.isAlphabetic || "0123456789_+-#".unicodeScalars.contains($0))
      }
      return word.contains { $0 == "#" || $0.properties.isAlphabetic }
        && word.endIndex < scalars.count && scalars[word.endIndex] == end
    }

    let digits = scalars.prefix { ("0"..."9").contains($0) }.count
    var result = ""
    for (index, scalar) in scalars.enumerated() {
      let isMark =
        switch scalar {
        case "\\", "`", "*", "_", "[", "]", "<", ">", "#", "~", "$", "|": true
        case "-", "+": index == 0
        case ".", ")": index > 0 && index == digits
        case "&": isName(at: index, endingWith: ";")
        case ":": isName(at: index, endingWith: ":")
        default: false
        }
      if isMark { result += "\\" }
      result.unicodeScalars.append(scalar)
    }
    return result
  }

  // MARK: - Blocks

  private struct Body {
    private(set) var text = ""
    /// The line that opened a code block which is still open.
    private var fence: Fence?
    /// The level of the list item before this block. Nil after anything else.
    private var itemDepth: Int?

    mutating func add(_ block: MeetingNote.Block) {
      switch block {
      case .heading(let level, let text):
        // Notion has four heading sizes.
        append(String(repeating: "#", count: min(max(level, 1), 4)) + " ", text)
      case .paragraph(.markdown(let markdown)):
        let lines = paragraph(markdown)
        append("", rendered: lines, depth: nil)
      case .paragraph(let text): append("", text)
      case .bullet(let depth, let text): append("- ", text, depth: depth)
      case .numbered(let depth, let number, let text): append("\(number). ", text, depth: depth)
      case .task(let depth, let done, let text):
        append("- [\(done ? "x" : " ")] ", text, depth: depth)
      }
    }

    /// An open code block would swallow everything after it, our marker included.
    mutating func closeCode() {
      guard let open = fence else { return }
      text += "\n" + open.closing
      fence = nil
    }

    private mutating func append(_ mark: String, _ content: MeetingNote.Text, depth: Int? = nil) {
      switch content {
      case .plain(let plain):
        closeCode()
        append(mark, rendered: escaped(plain), depth: depth)
      case .markdown(let markdown):
        let isCode = fence != nil
        append(mark, rendered: isCode ? markdown : inline(markdown, isLayout: true), depth: depth)
      }
    }

    private mutating func append(_ mark: String, rendered: String, depth: Int?) {
      // A list that starts deep, or skips a level, would read as code.
      let level = depth.map { min(max($0, 0), (itemDepth ?? -1) + 1) }
      if !text.isEmpty { text += itemDepth != nil && level != nil ? "\n" : "\n\n" }
      text += String(repeating: "\t", count: level ?? 0) + mark + rendered
      itemDepth = level
    }

    private mutating func paragraph(_ markdown: String) -> String {
      var result: [String] = []
      var prose: [String] = []
      func endProse() {
        guard !prose.isEmpty else { return }
        result.append(
          inline(prose.joined(separator: "\n"), isLayout: prose.contains(where: isTableOrRule)))
        prose = []
      }
      for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
        if let open = fence {
          result.append(String(line))
          if open.isClosed(by: line) { fence = nil }
        } else if let opened = Fence(line) {
          endProse()
          result.append(String(line))
          fence = opened
        } else {
          prose.append(String(line))
        }
      }
      endProse()
      return result.joined(separator: "\n")
    }
  }

  /// The three or more backticks or tildes around a code block.
  private struct Fence {
    let closing: String

    init?(_ line: Substring) {
      let content = line.drop { $0 == " " }
      guard line.count - content.count < 4, let mark = content.first, mark == "`" || mark == "~"
      else { return nil }
      let run = content.prefix { $0 == mark }
      guard run.count >= 3, mark == "~" || !content.dropFirst(run.count).contains("`") else {
        return nil
      }
      closing = String(run)
    }

    func isClosed(by line: Substring) -> Bool {
      let content = line.trimmingCharacters(in: .whitespaces)
      return content.count >= closing.count && content.allSatisfy { $0 == closing.first }
    }
  }

  /// A row of a table, or a line such as `---`: such lines mean something only as they stand.
  private static func isTableOrRule(_ line: String) -> Bool {
    let content = line.trimmingCharacters(in: .whitespaces)
    return content.hasPrefix("|") || (content.count > 1 && content.allSatisfy("-=:| ".contains))
  }

  // MARK: - Markdown

  /// Keeps the writer's marks and escapes what only Notion reads: tags, `$` as mathematics and
  /// `[^` as a citation. Code stays as it is. Unless the lines are a layout, each keeps its end.
  private static func inline(_ markdown: String, isLayout: Bool) -> String {
    var result = String.UnicodeScalarView()
    var rest = markdown.unicodeScalars[...]
    while let scalar = rest.first {
      var taken = 1
      switch scalar {
      case "\\":
        taken = min(2, rest.count)
      case "`":
        taken = codeLength(rest)
      case "\n":
        if !isLayout { result.append("\\") }
      case "<", "$":
        result.append("\\")
      case "[":
        if rest.dropFirst().first == "^" { result.append("\\") }
      default: break
      }
      result.append(contentsOf: rest.prefix(taken))
      rest = rest.dropFirst(taken)
    }
    return String(result)
  }

  /// The length of the code that starts here, or of its backticks when nothing closes them.
  private static func codeLength(_ text: Substring.UnicodeScalarView) -> Int {
    let ticks = text.prefix { $0 == "`" }.count
    var rest = text.dropFirst(ticks)
    while let start = rest.firstIndex(of: "`") {
      let run = rest[start...].prefix { $0 == "`" }
      if run.count == ticks { return text.distance(from: text.startIndex, to: run.endIndex) }
      rest = rest[run.endIndex...]
    }
    return ticks
  }
}
