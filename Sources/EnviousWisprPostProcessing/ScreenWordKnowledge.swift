import AppKit
import CoreServices
import NaturalLanguage
import os

/// What this Mac and the app know about English words, for `ScreenNames` (#5556).
///
/// One value per dictation. It remembers its answers, because each one is a question to another process.
package enum ScreenWordKnowledge {
  /// Nil when the list of ordinary words cannot be read, or when the dictionary does not answer: it then
  /// calls every word correct, and the rules would work with nothing.
  package static func english() -> ScreenNames.WordKnowledge? {
    guard let ordinary = OrdinaryEnglishWords.shared else { return nil }
    let languages = NSSpellChecker.shared.availableLanguages
    guard let language = ["en_US", "en"].first(where: languages.contains) else { return nil }
    let tag = NSSpellChecker.uniqueSpellDocumentTag()
    let known = OSAllocatedUnfairLock(initialState: [String: Bool]())
    // A late answer counts as a yes. A heard word that the dictionary knows is harder to replace.
    let isSpelled: @Sendable (String) -> Bool = { word in
      if let answer = known.withLock({ $0[word] }) { return answer }
      let answer = SpellingGate.ask(orAfter: patience, true) {
        NSSpellChecker.shared.checkSpelling(
          of: word, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: tag,
          wordCount: nil
        ).location == NSNotFound
      }
      known.withLock { $0[word] = answer }
      return answer
    }
    guard isSpelled("table"), !isSpelled("zqxvkjw") else { return nil }
    let tags = Tags()
    let famous = OSAllocatedUnfairLock(initialState: [String: Bool]())
    return ScreenNames.WordKnowledge(
      isOrdinary: ordinary.contains, isKnownSpelling: isSpelled,
      nameWords: { tags.of($0).names }, placeWords: { tags.of($0).places },
      isFamous: { first, last in
        let name = "\(first) \(last)"
        if let answer = famous.withLock({ $0[name] }) { return answer }
        let answer = isFamous(first, last)
        famous.withLock { $0[name] = answer }
        return answer
      },
      isOrdinaryPhrase: { definition(of: $0) != nil })
  }

  /// How long one question waits, in seconds, while the paste asks the same dictionaries.
  private static let patience = 0.25

  /// The names and the places in a text. It reads a text once and remembers the last one: a dictation is
  /// asked about several times, before the polish and at the paste. The lines of the window go through here
  /// too, and none of them stays.
  private final class Tags: Sendable {
    typealias Found = (names: Set<String>, places: Set<String>)
    private let last = OSAllocatedUnfairLock<(text: String, found: Found)?>(initialState: nil)

    func of(_ text: String) -> Found {
      if let last = last.withLock({ $0 }), last.text == text { return last.found }
      let found = Self.read(text)
      last.withLock { $0 = (text, found) }
      return found
    }

    private static func read(_ text: String) -> Found {
      let tagger = NLTagger(tagSchemes: [.nameType])
      tagger.string = text
      var found: Found = ([], [])
      tagger.enumerateTags(
        in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
        options: [.omitWhitespace, .omitPunctuation]
      ) { tag, range in
        let isPlace = tag == .placeName || tag == .organizationName
        if isPlace { found.places.insert(String(text[range])) }
        if isPlace || tag == .personalName { found.names.insert(String(text[range])) }
        return true
      }
      return found
    }
  }

  /// "Claude Monet" has an entry of its own, or the entry of "Monet" names Claude.
  private static func isFamous(_ first: String, _ last: String) -> Bool {
    guard first.count > 1, last.count > 1, first.first?.isUppercase == true,
      last.first?.isUppercase == true
    else { return false }
    if definition(of: "\(first) \(last)") != nil { return true }
    let entry = definition(of: last) ?? ""
    return entry.range(
      of: "\\b\(NSRegularExpression.escapedPattern(for: first))\\b", options: .regularExpression)
      != nil
  }

  private static func definition(of phrase: String) -> String? {
    SpellingGate.ask(orAfter: patience, nil) {
      DCSCopyTextDefinition(nil, phrase as CFString, CFRangeMake(0, phrase.utf16.count))?
        .takeRetainedValue() as String?
    }
  }
}

/// One question at a time to the system dictionaries. `SeamCasingOracleRuntime` may ask at the paste
/// while the screen of the same dictation is still being read, and neither service documents that it
/// takes questions from two threads.
enum SpellingGate {
  private static let lock = NSLock()

  /// Both sides can go without an answer, so a dictionary that hangs in a question of the one never holds
  /// the other.
  static func ask<T>(orAfter seconds: Double, _ fallback: T, _ question: () -> T) -> T {
    guard lock.lock(before: Date(timeIntervalSinceNow: seconds)) else { return fallback }
    defer { lock.unlock() }
    return question()
  }
}
