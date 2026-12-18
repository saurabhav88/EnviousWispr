import Foundation

/// A label a calling site's in-call panel prints for the other party (#5466): a contact name or
/// a phone number, kept as the panel showed it. Google Voice wraps numbers in Unicode direction
/// marks (observed 2026-12-18: U+202A ... U+202C around "(203) 954-8879"); they are dropped.
public enum CallerLabel {
  public enum Kind: Sendable, Equatable {
    case name
    case number
  }

  /// The fewest and most digits a phone number has (E.164 allows 15).
  static let minimumNumberDigits = 7
  static let maximumNumberDigits = 15

  /// The label without direction marks and surrounding white space.
  public static func cleaned(_ text: String) -> String {
    let marks: Set<Unicode.Scalar> = [
      "\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
      "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
    ]
    var scalars = String.UnicodeScalarView()
    scalars.append(contentsOf: text.unicodeScalars.filter { !marks.contains($0) })
    return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// A number when the cleaned label holds only digits and the characters numbers are written
  /// with (space, `+`, `(`, `)`, `-`, `.`), with 7 to 15 digits; anything else is a name, so a
  /// short code or "Suite 200 Desk" stays a name.
  public static func kind(_ text: String) -> Kind {
    let label = cleaned(text)
    let allowed = Set("0123456789 +()-.")
    guard !label.isEmpty, label.allSatisfy({ allowed.contains($0) }) else { return .name }
    let count = digits(label).count
    return (minimumNumberDigits...maximumNumberDigits).contains(count) ? .number : .name
  }

  /// The ASCII digits of a label, for search ("2039548879" finds "(203) 954-8879").
  public static func digits(_ text: String) -> String {
    String(text.filter { $0.isASCII && $0.isNumber })
  }
}
