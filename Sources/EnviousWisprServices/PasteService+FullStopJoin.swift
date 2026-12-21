import ApplicationServices
import Foundation

extension PasteService {
  /// #5556: a payload that puts back the full stop Casual mode left off the previous dictation.
  ///
  /// It REPLACES the last word of that dictation and the space after it with the same word, the mark and
  /// the new sentence. Replacing only the space is not enough: Messages puts a space of its own in front
  /// of a pasted full stop ("one . Two"), and Slack has no space to replace. Measured 2026-12-21 with
  /// Cmd+V in TextEdit, Chrome, Safari, Messages and Slack.
  package struct FullStopJoin: Equatable, Sendable {
    /// The whole replacement, trailing space included.
    package let text: String
    /// UTF-16 units before the caret that `text` replaces. Zero inserts at the caret.
    package let replacedLength: Int

    package init(text: String, replacedLength: Int) {
      self.text = text
      self.replacedLength = replacedLength
    }
  }

  /// The range a join selected, so a paste that is refused later can put the caret back.
  package struct JoinSelection {
    package let element: AXUIElement
    package let selected: CFRange
    package let caret: Int
  }

  /// How long a new selection may take to read back. Chrome still reports the old one on the first read;
  /// the slowest measured answer was 8.5 ms (Slack).
  private static let joinSelectionDeadlineMs = 60

  /// Select what `join` replaces, or return nil with the caret where it was.
  ///
  /// The caret must still be exactly where `context` was read. A selection that does not read back is
  /// undone.
  @MainActor
  package static func selectForFullStopJoin(
    _ join: FullStopJoin, context: CaretContext, element: AXUIElement
  ) async -> JoinSelection? {
    guard join.replacedLength >= 0, join.replacedLength <= context.selectionLocation,
      caretUnchanged(element: element, since: context)
    else { return nil }
    let caret = context.selectionLocation
    let selection = JoinSelection(
      element: element,
      selected: CFRange(location: caret - join.replacedLength, length: join.replacedLength),
      caret: caret)
    if join.replacedLength == 0 { return selection }
    guard setSelectedRange(selection.selected, on: element) else { return nil }
    let clock = ContinuousClock()
    let deadline = clock.now + .milliseconds(joinSelectionDeadlineMs)
    while true {
      if joinSelectionHolds(selection) { return selection }
      guard clock.now < deadline, !Task.isCancelled else { break }
      try? await Task.sleep(for: .milliseconds(2))
    }
    // Our request may still land late, so put the caret back without asking what is selected now.
    _ = setSelectedRange(CFRange(location: caret, length: 0), on: element)
    return nil
  }

  /// Whether the field still has focus and exactly our selection.
  @MainActor
  private static func joinSelectionHolds(_ selection: JoinSelection) -> Bool {
    freshFocusedElement(matching: selection.element) != nil && rangeIsOurs(selection) == true
  }

  /// Whether the join payload may still be pasted after the paste route suspended.
  ///
  /// False only once the selection is known to be gone: moved by the user, or put back here because
  /// another field has focus. A range that cannot be read keeps the join, because today's payload over
  /// a selection that is still there would delete the user's last word.
  @MainActor
  package static func keepJoinSelection(_ selection: JoinSelection) -> Bool {
    switch rangeIsOurs(selection) {
    case nil: return true
    case false?: return false
    case true?:
      if freshFocusedElement(matching: selection.element) != nil { return true }
      abandonJoinSelection(selection)
      return false
    }
  }

  /// Put the caret back after a join that was never pasted. Leaves a selection the user made alone.
  @MainActor
  package static func abandonJoinSelection(_ selection: JoinSelection) {
    guard selection.selected.length > 0, rangeIsOurs(selection) == true else { return }
    _ = setSelectedRange(CFRange(location: selection.caret, length: 0), on: selection.element)
  }

  /// Nil when the range cannot be read.
  private static func rangeIsOurs(_ selection: JoinSelection) -> Bool? {
    selectedRange(of: selection.element).map {
      $0.location == selection.selected.location && $0.length == selection.selected.length
    }
  }

  private static func selectedRange(of element: AXUIElement) -> CFRange? {
    var ref: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref)
        == .success,
      let ref, CFGetTypeID(ref) == AXValueGetTypeID()
    else { return nil }
    var range = CFRange()
    // swift-format-ignore: NeverForceUnwrap (guarded by the CFGetTypeID check)
    return AXValueGetValue(ref as! AXValue, .cfRange, &range) ? range : nil
  }

  private static func setSelectedRange(_ range: CFRange, on element: AXUIElement) -> Bool {
    var range = range
    guard let value = AXValueCreate(.cfRange, &range) else { return false }
    return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
      == .success
  }
}
