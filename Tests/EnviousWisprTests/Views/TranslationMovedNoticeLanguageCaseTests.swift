import EnviousWisprCore
import Foundation
import Testing

import EnviousWisprAppKitTestSupport
@testable import EnviousWisprAppKit

/// #5005: the one-time History notice names the user's translation language mid-sentence. The
/// language list starts every name with a capital, so French read "Votre langue, Anglais, est déjà
/// choisie." and Spanish "Tu idioma, Inglés, ya está elegido." Both write language names in lower
/// case there. The sentence checks run the banner's own call on strings tables built from the
/// shipping String Catalog, because the test host itself runs in English.
@Suite(
  "Translation notice writes the language name in sentence case (#5005)", .tags(.productOutcome))
struct TranslationMovedNoticeLanguageCaseTests {

  private static let noticeKey =
    "Your normal record key no longer translates. To translate one dictation, set a key for Record and translate in Keybinds. Your language, %@, is already chosen."

  /// Every string the shipping catalog translates into `language`, keyed as the app looks it up.
  private static func catalogTable(_ language: String) throws -> [String: String] {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources/EnviousWispr/Resources/Localizable.xcstrings")
    let catalog = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let strings = try #require(catalog["strings"] as? [String: Any])
    var table: [String: String] = [:]
    for (key, entry) in strings {
      let unit =
        (((entry as? [String: Any])?["localizations"] as? [String: Any])?[language]
        as? [String: Any])?["stringUnit"] as? [String: Any]
      if let value = unit?["value"] as? String { table[key] = value }
    }
    return table
  }

  /// A bundle whose only localization is `language`, holding the catalog's table for it.
  private static func withCatalogBundle(
    _ language: String, body: (Bundle, [String: String]) throws -> Void
  ) throws {
    let table = try catalogTable(language)
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-5005-notice-\(UUID().uuidString).bundle", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let lproj = root.appendingPathComponent("\(language).lproj", isDirectory: true)
    try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
    let data = try PropertyListSerialization.data(
      fromPropertyList: table, format: .binary, options: 0)
    try data.write(to: lproj.appendingPathComponent("Localizable.strings"))
    let bundle = try #require(Bundle(url: root))
    try #require(bundle.preferredLocalizations.first == language)
    try body(bundle, table)
  }

  @Test("French: the whole notice reads with \"anglais\" in lower case")
  func frenchWholeNotice() throws {
    try Self.withCatalogBundle("fr") { bundle, table in
      let sentence = try #require(table[Self.noticeKey])
      #expect(
        TranslationMovedCopy.body(target: .english, bundle: bundle)
          == sentence.replacingOccurrences(of: "%@", with: "anglais"))
    }
  }

  @Test("Spanish and French lower the first letter of the app's own name for the language")
  func spanishAndFrenchNames() throws {
    let azerbaijani = try #require(DictationTranslationTarget(rawValue: "az"))
    try Self.withCatalogBundle("es") { bundle, _ in
      #expect(TranslationMovedCopy.body(target: .english, bundle: bundle).contains(", inglés,"))
      #expect(TranslationMovedCopy.body(target: azerbaijani, bundle: bundle).contains(", azerí,"))
    }
    try Self.withCatalogBundle("fr") { bundle, _ in
      #expect(TranslationMovedCopy.body(target: azerbaijani, bundle: bundle).contains(", azéri,"))
    }
  }

  @Test("German keeps the capital: \"Englisch\"")
  func germanKeepsTheCapital() throws {
    try Self.withCatalogBundle("de") { bundle, _ in
      #expect(TranslationMovedCopy.body(target: .english, bundle: bundle).contains(", Englisch,"))
    }
  }

  @Test("No French or Spanish target shows its capitalized list name inside the notice")
  func everyTargetInFrenchAndSpanish() throws {
    for language in ["fr", "es"] {
      try Self.withCatalogBundle(language) { bundle, table in
        for entry in LanguageCatalog.all {
          guard let target = DictationTranslationTarget(rawValue: entry.code) else { continue }
          let listName = table[entry.englishName] ?? entry.englishName
          guard listName.first?.isUppercase == true else { continue }
          #expect(
            !TranslationMovedCopy.body(target: target, bundle: bundle).contains(", \(listName),"),
            "\(language) \(entry.code)")
        }
      }
    }
  }

  @Test("English keeps the list name, and an unknown app language keeps it as it is")
  func englishAndUnknownKeepTheListName() {
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "es", listName: "Spanish", appLanguage: "en")
        == "Spanish")
    #expect(
      TranslationMovedCopy.sentenceLanguageName(code: "en", listName: "Anglais", appLanguage: nil)
        == "Anglais")
  }
}
