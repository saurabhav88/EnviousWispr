import EnviousWisprCore
import Foundation

/// A note as the simple HTML that Apple Notes takes (#5652). Notes shows the first line as the
/// note's title, and our marker is the last line.
enum AppleNotesText {
  private static let gap = "<div><br></div>"

  static func html(
    of note: MeetingNote, marker: UUID, locale: Locale, timeZone: TimeZone
  ) -> String {
    var html = ""
    let title = singleLine(note.title)
    if !title.isEmpty { html += "<h1>\(escaped(title))</h1>" }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let day = note.date.formatted(
      Date.FormatStyle(
        date: .long, time: .omitted, locale: locale, calendar: calendar, timeZone: timeZone))
    html += "<div>\(escaped(day))</div>"
    if let people = note.people, !people.names.isEmpty {
      let names = people.names.map { escaped(singleLine($0)) }.joined(separator: ", ")
      html += "<div>\(escaped(people.heading)): \(names)</div>"
    }
    html += body(note.blocks)
    html += gap + "<div>\(escaped(NoteMarker.line(marker)))</div>"
    return html
  }

  // MARK: - Blocks

  private static func body(_ blocks: [MeetingNote.Block]) -> String {
    var html = ""
    // The tags of the open lists, the outermost first. The last item of each is still open.
    var lists: [String] = []

    func closeLists(downTo count: Int) {
      while lists.count > count { html += "</li></\(lists.removeLast())>" }
    }

    func item(depth: Int, tag: String, start: Int, _ text: MeetingNote.Text) {
      // A list cannot skip a level.
      let depth = min(max(depth, 0), lists.count)
      closeLists(downTo: depth + 1)
      if lists.count == depth + 1 {
        if lists[depth] == tag {
          html += "</li>"
        } else {
          closeLists(downTo: depth)
        }
      }
      if lists.count == depth {
        html += start == 1 ? "<\(tag)>" : "<\(tag) start=\"\(start)\">"
        lists.append(tag)
      }
      html += "<li>\(inline(text))"
    }

    for block in blocks {
      switch block {
      case .heading(_, let text):
        closeLists(downTo: 0)
        html += gap + "<div><b>\(inline(text))</b></div>"
      case .paragraph(let text):
        closeLists(downTo: 0)
        html += "<div>\(inline(text))</div>"
      case .bullet(let depth, let text), .task(let depth, _, let text):
        item(depth: depth, tag: "ul", start: 1, text)
      case .numbered(let depth, let number, let text):
        item(depth: depth, tag: "ol", start: number, text)
      }
    }
    closeLists(downTo: 0)
    return html
  }

  // MARK: - Text

  private static func inline(_ text: MeetingNote.Text) -> String {
    switch text {
    case .plain(let plain):
      return lines(plain)
    case .markdown(let markdown):
      guard
        let parsed = try? AttributedString(
          markdown: markdown,
          options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
      else { return lines(markdown) }
      var html = ""
      for run in parsed.runs {
        var piece = lines(String(parsed[run.range].characters))
        let intent = run.inlinePresentationIntent ?? []
        if intent.contains(.code) { piece = "<tt>\(piece)</tt>" }
        if intent.contains(.strikethrough) { piece = "<s>\(piece)</s>" }
        if intent.contains(.emphasized) { piece = "<i>\(piece)</i>" }
        if intent.contains(.stronglyEmphasized) { piece = "<b>\(piece)</b>" }
        if let link = run.link {
          piece = "<a href=\"\(escaped(link.absoluteString))\">\(piece)</a>"
        }
        html += piece
      }
      return html
    }
  }

  private static func lines(_ text: String) -> String {
    text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
      .map { escaped(String($0)) }
      .joined(separator: "<br>")
  }

  private static func escaped(_ text: String) -> String {
    var result = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "&": result += "&amp;"
      case "<": result += "&lt;"
      case ">": result += "&gt;"
      case "\"": result += "&quot;"
      case "'": result += "&#39;"
      default: result.unicodeScalars.append(scalar)
      }
    }
    return result
  }

  private static func singleLine(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }
}
