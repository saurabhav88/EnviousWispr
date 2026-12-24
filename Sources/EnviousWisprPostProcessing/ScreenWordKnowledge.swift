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
    return ScreenNames.WordKnowledge(
      isOrdinary: ordinary.contains, isKnownSpelling: isSpelled,
      nameWords: { words(in: $0, tagged: [.personalName, .placeName, .organizationName]) },
      placeWords: { words(in: $0, tagged: [.placeName, .organizationName]) },
      isFamous: isFamous,
      isOrdinaryPhrase: { definition(of: $0) != nil })
  }

  /// How long one question waits, in seconds, while the paste asks the same dictionaries.
  private static let patience = 0.25

  private static func words(in text: String, tagged wanted: Set<NLTag>) -> Set<String> {
    let tagger = NLTagger(tagSchemes: [.nameType])
    tagger.string = text
    var found: Set<String> = []
    tagger.enumerateTags(
      in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
      options: [.omitWhitespace, .omitPunctuation]
    ) { tag, range in
      if let tag, wanted.contains(tag) { found.insert(String(text[range])) }
      return true
    }
    return found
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

  static func ask<T>(_ question: () -> T) -> T {
    lock.withLock(question)
  }

  /// The screen can go without an answer, so a dictionary that hangs in another question never holds it.
  static func ask<T>(orAfter seconds: Double, _ fallback: T, _ question: () -> T) -> T {
    guard lock.lock(before: Date(timeIntervalSinceNow: seconds)) else { return fallback }
    defer { lock.unlock() }
    return question()
  }
}
