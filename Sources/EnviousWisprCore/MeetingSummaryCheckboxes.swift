import Foundation

/// Pure Markdown task-checkbox helpers for interactive AI summary checkboxes (#5747).
///
/// Maps rendered task items to their exact 0-based raw line index in `summary.md` so toggling
/// flips only one `[ ]` / `[x]` / `[X]` marker in place while preserving indentation, bullet
/// character, inline formatting, line endings, and every other line byte-for-byte.
public enum MeetingSummaryCheckboxes {
  public struct TaskLine: Equatable, Sendable {
    public let lineIndex: Int
    public let done: Bool
    /// The text after the bullet and task marker (trimmed of trailing whitespace).
    public let text: String

    public init(lineIndex: Int, done: Bool, text: String) {
      self.lineIndex = lineIndex
      self.done = done
      self.text = text
    }
  }

  /// Finds the character offset range of the marker character (` `, `x`, `X`) inside a single
  /// task line (`^(\s*[-*+]\s+)\[([ xX])\]\s+`). Returns nil for any non-task line.
  private static func markerMatch(in line: Substring) -> (
    stateIndex: String.Index, done: Bool, text: String
  )? {
    var i = line.startIndex
    while i < line.endIndex, line[i] == " " || line[i] == "\t" {
      i = line.index(after: i)
    }
    guard i < line.endIndex, line[i] == "-" || line[i] == "*" || line[i] == "+" else {
      return nil
    }
    i = line.index(after: i)
    var sawSpace = false
    while i < line.endIndex, line[i] == " " || line[i] == "\t" {
      sawSpace = true
      i = line.index(after: i)
    }
    guard sawSpace, i < line.endIndex, line[i] == "[" else { return nil }
    let stateIdx = line.index(after: i)
    guard stateIdx < line.endIndex else { return nil }
    let ch = line[stateIdx]
    guard ch == " " || ch == "x" || ch == "X" else { return nil }
    let closeIdx = line.index(after: stateIdx)
    guard closeIdx < line.endIndex, line[closeIdx] == "]" else { return nil }
    let afterClose = line.index(after: closeIdx)
    guard afterClose < line.endIndex, line[afterClose] == " " else { return nil }
    let textStart = line.index(after: afterClose)
    return (stateIdx, ch == "x" || ch == "X", String(line[textStart...]))
  }

  /// Splits `markdown` on LF (`U+000A`) scalar boundaries so CRLF (`\r\n`) lines are separated
  /// accurately while preserving each line's trailing `\r` byte-for-byte.
  private static func splitLines(_ markdown: String) -> [String] {
    var lines: [String] = []
    var current = String.UnicodeScalarView()
    for scalar in markdown.unicodeScalars {
      if scalar.value == 0x0A {
        lines.append(String(current))
        current = String.UnicodeScalarView()
      } else {
        current.append(scalar)
      }
    }
    lines.append(String(current))
    return lines
  }

  /// Toggles `[ ]` <-> `[x]` on the exact 0-based raw line index in `markdown`.
  /// Returns nil when `lineIndex` is out of bounds or does not refer to a Markdown task line.
  public static func toggle(in markdown: String, lineIndex: Int) -> String? {
    guard lineIndex >= 0 else { return nil }
    let parts = splitLines(markdown)
    guard lineIndex < parts.count else { return nil }
    var raw = String(parts[lineIndex])
    let hasCR = raw.hasSuffix("\r")
    let body = hasCR ? raw.dropLast() : raw[...]
    guard let match = markerMatch(in: body) else { return nil }
    let replacement = match.done ? " " : "x"
    raw.replaceSubrange(match.stateIndex...match.stateIndex, with: replacement)
    var lines = parts
    lines[lineIndex] = raw
    return lines.joined(separator: "\n")
  }

  /// Lists every task line in `markdown` in document order with its exact 0-based raw line index.
  public static func taskLines(in markdown: String) -> [TaskLine] {
    let parts = splitLines(markdown)
    var result: [TaskLine] = []
    for (idx, part) in parts.enumerated() {
      let body = part.hasSuffix("\r") ? part.dropLast() : part[...]
      if let match = markerMatch(in: body) {
        result.append(TaskLine(lineIndex: idx, done: match.done, text: match.text))
      }
    }
    return result
  }

  /// Normalizes ONLY task-marker state (`[x]`/`[X]` -> `[ ]`) on Markdown task lines, leaving
  /// headings, bullet chars, indentation, inline formatting, claim text, and line endings exact.
  public static func normalizingTaskMarkers(_ markdown: String) -> String {
    let parts = splitLines(markdown)
    var changed = false
    let normalized = parts.map { part -> String in
      var copy = String(part)
      let body = copy.hasSuffix("\r") ? copy.dropLast() : copy[...]
      guard let match = markerMatch(in: body), match.done else {
        return copy
      }
      changed = true
      copy.replaceSubrange(match.stateIndex...match.stateIndex, with: " ")
      return copy
    }
    return changed ? normalized.joined(separator: "\n") : markdown
  }

  /// Strips a leading strict task marker (`[ ] `, `[x] `, `[X] `) from a structured item's text
  /// and normalizes it to `[ ] ` for marker-insensitive claim equality checks.
  public static func normalizingItemTaskMarker(_ itemText: String) -> String {
    if itemText.hasPrefix("[x] ") || itemText.hasPrefix("[X] ") {
      return "[ ] " + itemText.dropFirst(4)
    }
    return itemText
  }

  /// Parses a leading strict task marker (`[ ] `, `[x] `, `[X] `) from an item string.
  public static func parseItemTaskMarker(_ itemText: String) -> (done: Bool, text: String)? {
    if itemText.hasPrefix("[ ] ") { return (false, String(itemText.dropFirst(4))) }
    if itemText.hasPrefix("[x] ") || itemText.hasPrefix("[X] ") {
      return (true, String(itemText.dropFirst(4)))
    }
    return nil
  }

  /// Returns the current checked state of a task line at `lineIndex`, or nil if not a task line.
  public static func isDone(in markdown: String, lineIndex: Int) -> Bool? {
    guard lineIndex >= 0 else { return nil }
    let parts = splitLines(markdown)
    guard lineIndex < parts.count else { return nil }
    let body =
      parts[lineIndex].hasSuffix("\r") ? parts[lineIndex].dropLast() : parts[lineIndex][...]
    return markerMatch(in: body)?.done
  }
}
