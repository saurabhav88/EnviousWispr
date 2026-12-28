@preconcurrency import ApplicationServices
import Foundation

/// Whether the selection starts and ends a line of its text box (#5556).
package struct LineEdges: Equatable, Sendable {
  package let startsLine: Bool
  package let endsLine: Bool

  package init(startsLine: Bool, endsLine: Bool) {
    self.startsLine = startsLine
    self.endsLine = endsLine
  }

  /// The answer for a selection by character positions, or nil when there is no selection or a
  /// character cannot be read.
  ///
  /// Another app sent these numbers. "No selection" is the largest number or -1, and a plain sum that is
  /// too large would stop the whole app. A place behind the text still counts as an edge, because an app
  /// can report an old length.
  static func at(
    location: Int, length: Int, count: Int, isNewline: (Int) -> Bool?
  ) -> LineEdges? {
    guard location >= 0, length >= 0, location != NSNotFound else { return nil }
    let (after, isTooFar) = location.addingReportingOverflow(length)
    guard !isTooFar else { return nil }
    func isEdge(_ place: Int) -> Bool? {
      place >= 0 && place < count ? isNewline(place) : true
    }
    guard let starts = isEdge(location - 1), let ends = isEdge(after) else { return nil }
    return LineEdges(startsLine: starts, endsLine: ends)
  }

  /// The most one read may take, all questions together. A slower app gives no answer.
  private static let seconds = 0.1

  /// Asks the app, or nil when it does not say. The text next to the cursor is dropped here.
  package static func read(from element: AXUIElement) -> LineEdges? {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(seconds)
    guard
      let box = PasteService.freshFocusedElement(matching: element, messagingTimeout: seconds / 2)
    else { return nil }
    /// Caps the next question at the time that is left, so the last one cannot run over.
    func mayAsk() -> Bool {
      let left = (deadline - clock.now) / .seconds(1)
      guard left > 0.001 else { return false }
      AXUIElementSetMessagingTimeout(box, Float(left))
      return true
    }

    guard mayAsk() else { return nil }
    if let selection = PasteService.selectedRange(of: box) {
      var value: CFTypeRef?
      guard mayAsk(),
        AXUIElementCopyAttributeValue(box, kAXNumberOfCharactersAttribute as CFString, &value)
          == .success,
        let count = value as? Int
      else { return nil }
      return at(location: selection.location, length: selection.length, count: count) { location in
        guard mayAsk() else { return nil }
        return PasteService.string(of: box, at: location, length: 1)?.first?.isNewline
      }
    }

    // Apple Mail's message has text markers and no character positions. Measured 2026-12-21 in an
    // editable WebKit page: right at all eight cursor places, in under 3 ms.
    func ask(_ question: String, _ input: CFTypeRef) -> CFTypeRef? {
      guard mayAsk() else { return nil }
      var value: CFTypeRef?
      return AXUIElementCopyParameterizedAttributeValue(box, question as CFString, input, &value)
        == .success ? value : nil
    }
    func markerRange(_ value: CFTypeRef?) -> AXTextMarkerRange? {
      guard let value, CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { return nil }
      return unsafeDowncast(value, to: AXTextMarkerRange.self)
    }
    func isEmpty(_ range: AXTextMarkerRange) -> Bool? {
      (ask("AXStringForTextMarkerRange", range) as? String)?.isEmpty
    }
    var value: CFTypeRef?
    guard mayAsk(),
      AXUIElementCopyAttributeValue(box, "AXSelectedTextMarkerRange" as CFString, &value)
        == .success,
      let selection = markerRange(value)
    else { return nil }
    let start = AXTextMarkerRangeCopyStartMarker(selection)
    let end = AXTextMarkerRangeCopyEndMarker(selection)
    let paragraph = "AXParagraphTextMarkerRangeForTextMarker"
    guard let first = markerRange(ask(paragraph, start)),
      let last = markerRange(ask(paragraph, end)),
      let starts = isEmpty(
        AXTextMarkerRangeCreate(nil, AXTextMarkerRangeCopyStartMarker(first), start)),
      let ends = isEmpty(AXTextMarkerRangeCreate(nil, end, AXTextMarkerRangeCopyEndMarker(last)))
    else { return nil }
    return LineEdges(startsLine: starts, endsLine: ends)
  }
}
