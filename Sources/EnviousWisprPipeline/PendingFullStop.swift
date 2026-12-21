import ApplicationServices
import CryptoKit
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// #5556: the full stop Casual mode left off the last delivered dictation, kept so the next dictation
/// in the same text box can put it back before the new sentence.
///
/// In memory only, one per engine, replaced or cleared by every delivery attempt. It never says that
/// the text landed: `lastWord(in:element:)` does, by finding our own ending at the caret. A sent
/// message, a moved caret, a new draft or an edit makes that check fail, and the dictation is delivered
/// as before.
/// Holds a digest, never the words.
struct PendingFullStop {
  /// The mark Casual mode removed (`.`, `。` or `।`).
  let mark: Character
  private let element: AXUIElement
  /// Where the caret belongs after the paste, in the field's UTF-16 units. The words alone are not
  /// enough: after "Pro", a new draft "MacBookPro" ends the same way.
  private let end: Int
  /// UTF-16 length of our last word, so a longer word that ends the same way ("GoPro" after "Pro") is
  /// never taken for it.
  private let lastWordLength: Int
  private let tailLength: Int
  private let tailDigest: SHA256Digest

  /// One less than the caret window, which also has to hold the space that follows our text.
  private static let maxTailLength = PasteService.caretContextWindow - 1

  /// How far the caret may be from `end`: Slack drops the space at the end of a paste, and Messages
  /// can add one in front.
  private static let endTolerance = 1

  /// - Parameters:
  ///   - deliveredText: the text that was pasted, with or without its trailing space.
  ///   - start: the UTF-16 offset in the field where it was pasted.
  init?(mark: Character, deliveredText: String, start: Int, element: AXUIElement) {
    let body = deliveredText.trimmingTrailingSpaces()
    let tail = Self.units(body).suffix(Self.maxTailLength)
    guard !tail.isEmpty else { return nil }
    self.mark = mark
    self.element = element
    self.end = start + deliveredText.utf16.count
    self.lastWordLength =
      (body.lastIndex(where: \.isWhitespace).map { body[body.index(after: $0)...] } ?? body[...])
      .utf16.count
    self.tailLength = tail.count
    self.tailDigest = Self.digest(tail)
  }

  /// What sits right before the caret when our last dictation is still there, untouched.
  struct LastWord: Equatable {
    /// The word that ends our text, read from the field. Nil when no word boundary is in view, as in a
    /// script written without spaces, or when the word there is not ours alone.
    let word: String?
    /// The one separator after it (a space or a no-break space), or "" where the app dropped it
    /// (Slack trims the end of a paste).
    let separator: String
  }

  /// The last word of our previous dictation, or nil when this is not the place to put the mark back.
  func lastWord(in context: PasteService.CaretContext, element current: AXUIElement) -> LastWord? {
    guard CFEqual(current, element), !context.isScreenDerived, !context.isBrowserAddressBar,
      context.selectionLength == 0, context.rightWindow.allSatisfy(\.isWhitespace),
      abs(context.selectionLocation - end) <= Self.endTolerance
    else { return nil }
    var body = Substring(context.leftWindow)
    var separator = ""
    if let last = body.last, last == " " || last == "\u{A0}" {
      separator = String(last)
      body = body.dropLast()
    }
    let tail = Self.units(String(body)).suffix(tailLength)
    guard tail.count == tailLength, Self.digest(tail) == tailDigest else { return nil }

    let word: Substring
    if let boundary = body.lastIndex(where: \.isWhitespace) {
      word = body[body.index(after: boundary)...]
    } else if context.leftReachesDocumentStart {
      word = body
    } else {
      return LastWord(word: nil, separator: separator)
    }
    // U+FFFC stands for an attachment or a mention: never paste over one.
    guard word.utf16.count == lastWordLength, !word.isEmpty, !word.contains("\u{FFFC}") else {
      return LastWord(word: nil, separator: separator)
    }
    return LastWord(word: String(word), separator: separator)
  }

  /// UTF-16, with a no-break space read as a space: apps swap one for the other.
  private static func units(_ text: String) -> [UInt16] {
    text.utf16.map { $0 == 0xA0 ? 0x20 : $0 }
  }

  private static func digest(_ units: ArraySlice<UInt16>) -> SHA256Digest {
    var hasher = SHA256()
    for unit in units { withUnsafeBytes(of: unit) { hasher.update(bufferPointer: $0) } }
    return hasher.finalize()
  }
}

extension String {
  fileprivate func trimmingTrailingSpaces() -> String {
    var end = Substring(self)
    while let last = end.last, last == " " || last == "\u{A0}" { end = end.dropLast() }
    return String(end)
  }
}
