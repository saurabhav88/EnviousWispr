import Foundation

/// #5716: a name that differs from what was heard only by letter marks ("Jose" and "José"). The
/// speech model cannot hear a mark, so such a fix is saved, learned and used without the model.
package enum AccentName {
  /// Do the texts differ only by marks (`markedWords`), and is each differing heard word a first
  /// name or no ordinary word? No when a word list cannot be read.
  package static func isPair(heard: String, shown: String) -> Bool {
    // The cheap test first: the lists are read only for an accent pair.
    guard let differing = markedWords(heard: heard, shown: shown),
      let ordinary = OrdinaryEnglishWords.shared, ScreenGivenNames.isAvailable
    else { return false }
    return differing.allSatisfy {
      !ordinary.contains($0.heard) || ScreenGivenNames.contains($0.heard)
    }
  }

  /// `isPair`, and the heard text has the capitals of the saved word.
  package static func isSure(heard: String, saved: String) -> Bool {
    isPair(heard: heard, shown: saved)
      && heard.map(\.isUppercase) == saved.map(\.isUppercase)
  }

  /// Does the saved text only add marks to the heard text? Says nothing about the word itself.
  package static func addsMarks(heard: String, saved: String) -> Bool {
    markedWords(heard: heard, shown: saved) != nil
  }

  /// The words where `shown` adds marks to plain heard letters. Nil when there are none, when the
  /// texts differ in any other way, or when such a word has fewer than 3 letters or no capital as shown.
  static func markedWords(heard: String, shown: String) -> [(heard: String, shown: String)]? {
    let heardWords = heard.split(whereSeparator: \.isWhitespace).map(String.init)
    let shownWords = shown.split(whereSeparator: \.isWhitespace).map(String.init)
    guard heardWords.count == shownWords.count else { return nil }
    var differing: [(heard: String, shown: String)] = []
    for (said, seen) in zip(heardWords, shownWords) where said.lowercased() != seen.lowercased() {
      guard said.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "-" || $0 == "'") }),
        said.count == seen.count, unmarked(said) == unmarked(seen),
        said.filter(\.isLetter).count >= 3, seen.first?.isUppercase == true
      else { return nil }
      differing.append((said, seen))
    }
    return differing.isEmpty ? nil : differing
  }

  /// Lower case, without marks, character by character. The number of letters never changes, so
  /// "ß" and "æ" stay as they are.
  static func unmarked(_ text: String) -> String {
    var out = ""
    for character in text.lowercased() {
      let scalars = String(character).decomposedStringWithCanonicalMapping.unicodeScalars
      let bare = String(
        String.UnicodeScalarView(
          scalars.filter { $0.properties.generalCategory != .nonspacingMark }))
      switch bare {
      case "ø": out += "o"
      case "ł": out += "l"
      case "đ", "ð": out += "d"
      case "ı": out += "i"
      default: out += bare
      }
    }
    return out
  }
}
