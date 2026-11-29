import Foundation

/// Canonical matcher and stripper for EnviousMeet `[Could not transcribe ...]` markers
/// (#3972 C5, shared by `MeetingGapPresentation` and `SubtitleExporter` #5044).
public enum MeetingGapMarker {
  /// A clock as `MeetingTranscriptionJob.clock` writes it: `m:ss` (one or more minute digits)
  /// or `h:mm:ss`.
  public static func containsGap(_ text: String) -> Bool {
    guard text.contains("[Could not transcribe ") else { return false }
    return text.firstMatch(of: markerPattern) != nil
  }

  /// Replaces each matched gap marker in `text` with `replacement(boundedStart, boundedEnd)` or
  /// `fromReplacement(start)`, leaving all surrounding speech intact.
  public static func replacingMarkers(
    in text: String,
    bounded: (_ start: String, _ end: String) -> String,
    from: (_ start: String) -> String
  ) -> String {
    guard text.contains("[Could not transcribe ") else { return text }
    return text.replacing(markerPattern) { match in
      if let start = match.output.boundedStart, let end = match.output.boundedEnd {
        return bounded(String(start), String(end))
      }
      if let start = match.output.fromStart {
        return from(String(start))
      }
      return String(match.output.0)
    }
  }

  /// Removes matched gap markers from `slice` (which uses UTF-16 coordinates inside `slice`)
  /// and returns the resulting text along with surviving original UTF-16 ranges and their
  /// shifted offsets in the stripped text.
  public static func stripMarkersPreservingSpeech(in slice: String) -> (
    stripped: String, survivingRanges: [(original: Range<Int>, stripped: Range<Int>)]
  ) {
    guard slice.contains("[Could not transcribe ") else {
      let count = slice.utf16.count
      return (slice, count > 0 ? [(0..<count, 0..<count)] : [])
    }
    var markerUTF16Ranges: [Range<Int>] = []
    for match in slice.matches(of: markerPattern) {
      let lower = slice.utf16.distance(from: slice.startIndex, to: match.range.lowerBound)
      let upper = slice.utf16.distance(from: slice.startIndex, to: match.range.upperBound)
      markerUTF16Ranges.append(lower..<upper)
    }
    guard !markerUTF16Ranges.isEmpty else {
      let count = slice.utf16.count
      return (slice, count > 0 ? [(0..<count, 0..<count)] : [])
    }

    let utf16 = Array(slice.utf16)
    var out = ""
    var map: [(original: Range<Int>, stripped: Range<Int>)] = []
    var cursor = 0
    for marker in markerUTF16Ranges {
      if cursor < marker.lowerBound {
        let segment = String(decoding: utf16[cursor..<marker.lowerBound], as: UTF16.self)
        let strippedLower = out.utf16.count
        out += segment
        let strippedUpper = out.utf16.count
        if strippedLower < strippedUpper {
          map.append((cursor..<marker.lowerBound, strippedLower..<strippedUpper))
        }
      }
      cursor = max(cursor, marker.upperBound)
    }
    if cursor < utf16.count {
      let segment = String(decoding: utf16[cursor..<utf16.count], as: UTF16.self)
      let strippedLower = out.utf16.count
      out += segment
      let strippedUpper = out.utf16.count
      if strippedLower < strippedUpper {
        map.append((cursor..<utf16.count, strippedLower..<strippedUpper))
      }
    }
    return (out, map)
  }

  public enum ParsedGap: Equatable, Sendable {
    case bounded(startMs: Int, endMs: Int, utf16Range: Range<Int>)
    case from(startMs: Int, utf16Range: Range<Int>)

    public var utf16Range: Range<Int> {
      switch self {
      case .bounded(_, _, let range), .from(_, let range):
        return range
      }
    }

    public var startMs: Int {
      switch self {
      case .bounded(let startMs, _, _), .from(let startMs, _):
        return startMs
      }
    }
  }

  /// Parses matched `[Could not transcribe ...]` markers with their millisecond timestamps and
  /// UTF-16 ranges inside `text` (#5044).
  public static func parseMarkers(in text: String) -> [ParsedGap] {
    guard text.contains("[Could not transcribe ") else { return [] }
    var gaps: [ParsedGap] = []
    for match in text.matches(of: markerPattern) {
      let lower = text.utf16.distance(from: text.startIndex, to: match.range.lowerBound)
      let upper = text.utf16.distance(from: text.startIndex, to: match.range.upperBound)
      let range = lower..<upper
      if let startSub = match.output.boundedStart, let endSub = match.output.boundedEnd,
        let startMs = parseClockMs(startSub), let endMs = parseClockMs(endSub)
      {
        gaps.append(.bounded(startMs: startMs, endMs: endMs, utf16Range: range))
      } else if let fromSub = match.output.fromStart, let startMs = parseClockMs(fromSub) {
        gaps.append(.from(startMs: startMs, utf16Range: range))
      }
    }
    return gaps
  }

  private static func parseClockMs(_ slice: Substring) -> Int? {
    let parts = slice.split(separator: ":")
    guard parts.count == 2 || parts.count == 3 else { return nil }
    // Keep safe headroom for `SubtitleExporter`'s `+ 1_000` ms whole-second truncation allowance.
    let maxAllowedMs = Int.max - 60_000
    var totalSeconds = 0
    for (index, part) in parts.enumerated() {
      guard let value = Int(part), value >= 0 else { return nil }
      if index > 0, value >= 60 { return nil }
      let (multiplied, mulOverflow) = totalSeconds.multipliedReportingOverflow(by: 60)
      guard !mulOverflow else { return nil }
      let (sum, addOverflow) = multiplied.addingReportingOverflow(value)
      guard !addOverflow else { return nil }
      totalSeconds = sum
    }
    let (ms, msOverflow) = totalSeconds.multipliedReportingOverflow(by: 1_000)
    guard !msOverflow, ms <= maxAllowedMs else { return nil }
    return ms
  }

  private static var markerPattern: Regex<(
    Substring, boundedStart: Substring?, boundedEnd: Substring?, fromStart: Substring?
  )> {
    /\[Could not transcribe (?:(?<boundedStart>\d+:\d{2}(?::\d{2})?) to (?<boundedEnd>\d+:\d{2}(?::\d{2})?)|from (?<fromStart>\d+:\d{2}(?::\d{2})?))\]/
  }
}
