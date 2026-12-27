import Foundation

/// First names that people have (#5556), read from `given-names.txt`: one name on each line, with ` +`
/// behind it when the speech engine writes that name right by itself.
///
/// The list never supplies a spelling. It only says whether a heard word is a real name, and so perhaps
/// somebody else than the person on screen.
enum ScreenGivenNames {
  static func contains(_ word: String) -> Bool { marks[ScreenNameSound.plain(word)] != nil }

  /// False when the list cannot be read: then no name is known.
  static var isAvailable: Bool { !marks.isEmpty }

  /// Does the speech engine write this name right by itself? No for a name that is not on the list.
  static func isWritable(_ word: String) -> Bool { marks[ScreenNameSound.plain(word)] == true }

  /// Was somebody else named? A real first name was heard, and the engine would have written the visible
  /// one right, so the heard one was really said: "Danielle" is not Daniela. A visible name that the
  /// engine cannot write ("Anaïs") may well come out as another one ("Agnes").
  static func isAnother(_ said: String, than shown: String) -> Bool {
    contains(said) && isWritable(shown) && !soundTheSame(said, shown)
  }

  /// "Lindsay" and "Lindsey", "Kristen" and "Kristin". Not "Caroline" and "Carolyn", or "Ellen" and "Alan".
  static func soundTheSame(_ said: String, _ shown: String) -> Bool {
    if ScreenNameSound.plain(said) == ScreenNameSound.plain(shown) { return true }
    let (heard, visible) = (ScreenNameSound.readings(said), ScreenNameSound.readings(shown))
    if ScreenNameSound.similarity(heard, visible) >= 1 { return true }
    // A real name is said as it is normally said. A visible name that is on no list may be said in any way.
    guard let first = (heard.first?.text).map(withWeakVowels) else { return false }
    return (contains(shown) ? Array(visible.prefix(1)) : visible)
      .contains { withWeakVowels($0.text) == first }
  }

  /// Every short vowel after the first vowel counts as the same weak one.
  private static func withWeakVowels(_ reading: String) -> String {
    var isFirst = true
    return String(
      reading.map { sound in
        guard "aeiouAEIOU@".contains(sound) else { return sound }
        defer { isFirst = false }
        return isFirst || sound.isUppercase ? sound : "@"
      })
  }

  /// Each name, and whether the engine can write it. Empty when the file cannot be read.
  private static let marks: [String: Bool] = {
    guard let url = Bundle.module.url(forResource: "given-names", withExtension: "txt"),
      let text = try? String(contentsOf: url, encoding: .utf8)
    else { return [:] }
    var marks: [String: Bool] = [:]
    for line in text.split(separator: "\n") {
      marks[String(line.prefix { $0 != " " })] = line.hasSuffix("+")
    }
    return marks
  }()
}
