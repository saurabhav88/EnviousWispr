import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5005: the History notice names the translation language mid-sentence, where French and
/// Spanish write it in lower case ("Votre langue, anglais, ..."), not as the list's "Anglais".
/// The test host runs in English, so each case runs the banner's call on a bundle holding the
/// shipping String Catalog's table for one language.
@Suite(
  "Translation notice writes the language name in sentence case (#5005)", .tags(.productOutcome))
struct TranslationMovedNoticeLanguageCaseTests {

  @Test("every target reads in sentence case: lower in French and Spanish, as listed in German")
  func everyTarget() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("Sources/EnviousWispr/Resources/Localizable.xcstrings")
    let strings = try #require(
      (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["strings"]
        as? [String: Any])
    let key =
      "Your normal record key no longer translates. To translate one dictation, set a key for Record and translate in Keybinds. Your language, %@, is already chosen."
    let anchors = [
      "fr": ["en": "anglais", "az": "azéri"], "es": ["en": "inglés", "az": "azerí"],
      "de": ["en": "Englisch"],
    ]
    for (language, lowers) in [("fr", true), ("es", true), ("de", false)] {
      let table = strings.compactMapValues {
        ((($0 as? [String: Any])?["localizations"] as? [String: Any])?[language]
          as? [String: Any]).flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
      }
      let lproj = TestTemporaryDirectory.url
        .appendingPathComponent("ew-5005-\(UUID().uuidString).bundle/\(language).lproj")
      defer { try? FileManager.default.removeItem(at: lproj.deletingLastPathComponent()) }
      try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
      try PropertyListSerialization.data(fromPropertyList: table, format: .binary, options: 0)
        .write(to: lproj.appendingPathComponent("Localizable.strings"))
      let bundle = try #require(Bundle(url: lproj.deletingLastPathComponent()))
      try #require(bundle.preferredLocalizations.first == language)
      let sentence = try #require(table[key])
      for entry in LanguageCatalog.all {
        guard let target = DictationTranslationTarget(rawValue: entry.code) else { continue }
        let listed = table[entry.englishName] ?? entry.englishName
        let name = lowers ? listed.prefix(1).lowercased() + listed.dropFirst() : listed
        let notice = TranslationMovedCopy.body(target: target, bundle: bundle)
        #expect(
          notice == sentence.replacingOccurrences(of: "%@", with: name), "\(language) \(entry.code)"
        )
        if let anchor = anchors[language]?[entry.code] {
          #expect(notice.contains(", \(anchor),"), "\(language) \(entry.code)")
        }
      }
    }
    #expect(TranslationMovedCopy.body(target: .english).contains(", English,"))
  }
}
