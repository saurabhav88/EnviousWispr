import AppKit
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5414: the open model table on Dictation Settings > Engine (founder's pictures, 2026-12-17).
///
/// When these fail, a row offers the wrong control or a press does the wrong step, the table
/// shows Accuracy again, a column's best value is marked on the wrong row, or a column is cut
/// off or squeezed at the narrowest window.
@MainActor
@Suite("Speech model table (#5414)", .tags(.productOutcome))
struct SpeechModelPickTableTests {
  typealias Install = SpeechModelChoice.Install
  typealias Layout = SpeechModelPick.Layout

  /// The narrowest real window is 750 points; its card is the 508 point page minus two margins.
  static let narrowest: CGFloat = 508 - 2 * SettingsLayout.contentH

  @Test(
    "each install: its radio or download mark, its right-hand control and what a row press does")
  func rowsByInstall() {
    let cases: [(Install, SpeechModelPick.Lead, SpeechModelPick.Right, SpeechModelChoice.Action?)] =
      [
        (.ready, .radio(selected: false), .nothing, .use),
        (.inUse, .radio(selected: true), .nothing, nil),
        (.notDownloaded, .download, .button(.download), .download),
        (.downloading(percent: 42), .radio(selected: false), .progress(percent: 42), nil),
        (.paused(percent: 30), .download, .button(.resume), .resume),
        (.failed(.noInternet, saved: 30), .download, .button(.resume), .resume),
        (.failed(.needsSpace(bytes: 1), saved: nil), .download, .button(.tryAgain), .tryAgain),
      ]
    for (install, lead, right, press) in cases {
      #expect(SpeechModelPick.lead(for: install) == lead, "\(install)")
      #expect(SpeechModelPick.right(for: install) == right, "\(install)")
      #expect(SpeechModelPick.rowAction(for: install) == press, "\(install)")
    }
  }

  @Test("best values: shortest wait, most languages, smallest download; no Accuracy is read out")
  func bestsAndVoiceOver() throws {
    let facts = SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(), selected: .cohereLarge,
      installs: [.parakeet: .ready, .cohereLarge: .ready, .cohereSmall: .downloading(percent: 42)])
    let items = SpeechModelPage.items(facts, mode: .choose)
    #expect(
      SpeechModelPick.bests(items)
        == .init(wait: .parakeet, languages: .whisper, size: .cohereSmall))
    #expect(items.map { SpeechModelPick.languagesText($0.row) } == ["25", "14", "14", "99+"])
    let values = items.map {
      SpeechModelPick.accessibilityValue(for: $0, offersRemoveAModel: false)
    }
    #expect(values.allSatisfy { !$0.contains(String(localized: SpeechModelTable.accuracyHeading)) })
    // The row in use is read as selected (its trait), not as a button to press.
    #expect(!values[1].contains(String(localized: SpeechModelChoice.Action.use.title)))
    #expect(values[0].hasSuffix(String(localized: SpeechModelChoice.Action.use.title)))
    #expect(values[2].hasPrefix(SpeechModelPick.downloadingText(42)))
    #expect(SpeechModelPick.needsRight(items))
    let allHere = items.map { SpeechModelChoice.Item(row: $0.row, install: .ready) }
    #expect(!SpeechModelPick.needsRight(allHere))
  }

  @Test("the columns spread evenly at every width and fill the row exactly")
  func columnsSpread() {
    let inner = { (width: CGFloat) in width - 2 * SettingsLayout.rowPaddingH }
    for width in stride(from: Self.narrowest, through: 2_000, by: 10) {
      for needsRight in [false, true] {
        let c = Layout.columns(forListWidth: width, needsRight: needsRight)
        let used =
          c.lead + c.name + Layout.gap + 3 * c.value + (c.right > 0 ? c.right + Layout.gap : 0)
        #expect(used <= inner(width) && used > inner(width) - 4, "\(width) \(needsRight)")
        // The icon shows at every real window width, the narrowest included.
        #expect(c.showsIcon, "\(width)")
        #expect(c.rightBelow == (needsRight && width < 681), "\(width) \(needsRight)")
        #expect(c.right == (needsRight && width >= 681 ? Layout.rightWidth : 0))
        #expect(
          c.name <= Layout.maximumName && c.name >= 120 && c.value >= 72,
          "\(width): \(c.name) / \(c.value)")
      }
    }
  }

  /// The icon and the button under the row are decided apart: a window about two thirds of the
  /// screen wide (about 1,000 points, a 710 point card) keeps both icon and button beside the
  /// values; the button goes under the row first, the icon only when it cannot fit at all.
  @Test("icons stay whenever they fit; the button goes under the row on its own")
  func iconAndButtonByRoom() {
    let twoThirds = Layout.columns(forListWidth: 710, needsRight: true)
    #expect(twoThirds.showsIcon && !twoThirds.rightBelow && twoThirds.right == Layout.rightWidth)
    #expect(twoThirds.name == 142 && twoThirds.value == 78)
    let lastBeside = Layout.columns(forListWidth: 681, needsRight: true)
    #expect(lastBeside.showsIcon && !lastBeside.rightBelow)
    #expect(lastBeside.name == 131 && lastBeside.value == 72)
    let firstBelow = Layout.columns(forListWidth: 680, needsRight: true)
    #expect(firstBelow.showsIcon && firstBelow.rightBelow && firstBelow.right == 0)
    let narrowest = Layout.columns(forListWidth: Self.narrowest, needsRight: false)
    #expect(narrowest == .init(
      showsIcon: true, lead: 72, name: 132, value: 72, right: 0, rightBelow: false))
    let tooNarrow = Layout.columns(forListWidth: 400, needsRight: true)
    #expect(!tooNarrow.showsIcon && tooNarrow.rightBelow && tooNarrow.lead == 34)
  }

  /// Every heading word and every value in English, German, Spanish and French fits its column
  /// at the narrowest window: headings may take two lines, never cut a word.
  @Test("nothing is cut at the narrowest window, in English, German, Spanish and French")
  func narrowestFits() throws {
    let c = Layout.columns(forListWidth: Self.narrowest, needsRight: true)
    let catalog = try Self.catalog()
    func width(_ text: String, _ font: NSFont) -> CGFloat {
      (text as NSString).size(withAttributes: [.font: font]).width
    }
    let helper = NSFont.systemFont(ofSize: 14)
    let value = NSFont.systemFont(ofSize: 16, weight: .semibold)
    let label = NSFont.systemFont(ofSize: 14, weight: .semibold)
    for key in ["Wait time", "Languages", "Size"] {
      for language in ["en", "de", "es", "fr"] {
        // A text not translated yet shows in English.
        let text = catalog[key]?[language] ?? key
        for word in text.split(separator: " ") {
          #expect(width(String(word), helper) <= c.value, "\(language) \(key): \(word)")
        }
      }
    }
    #expect(c.showsIcon && c.rightBelow)
    for row in SpeechModelTable.rows() {
      #expect(width(row.name, label) <= c.name, "\(row.name)")
      // The line under the name may wrap, never cut a word.
      let key = row.strength.key
      for language in ["en", "de", "es", "fr"] {
        let text = catalog[key]?[language] ?? key
        for word in text.split(separator: " ") {
          #expect(width(String(word), helper) <= c.name, "\(language) \(key): \(word)")
        }
      }
      for text in [
        SpeechModelTable.sizeText(bytes: row.downloadBytes), SpeechModelPick.languagesText(row),
        "2.6 s",
      ] {
        #expect(width(text, value) <= c.value, "\(text)")
      }
    }
  }

  @Test("the open table fits the narrowest page in every row state")
  func cardFits() {
    _ = NSApplication.shared
    let facts = SpeechModelPage.Facts(
      rows: SpeechModelTable.rows(), selected: .cohereLarge,
      installs: [
        .parakeet: .downloading(percent: 7), .cohereLarge: .ready,
        .cohereSmall: .failed(.needsSpace(bytes: 400_000_000), saved: nil),
        .whisper: .paused(percent: 30),
      ], language: "de", languageName: "German", memoryGiB: 8)
    let card = SpeechModelCard(
      facts: facts, shown: .open(.choose), open: {}, close: {}, enterRemove: {},
      press: { _, _ in })
    let size = NSHostingController(rootView: card).sizeThatFits(
      in: CGSize(width: Self.narrowest, height: .greatestFiniteMagnitude))
    #expect(size.width <= Self.narrowest + 0.5, "\(size)")
    #expect(size.height > 200 && size.height < 1_200, "\(size)")
  }

  /// The source catalog's translations, key to language to value.
  static func catalog() throws -> [String: [String: String]] {
    let url = RepoRoot.sourceURL("Sources/EnviousWispr/Resources/Localizable.xcstrings")
    let root = try #require(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let strings = try #require(root["strings"] as? [String: Any])
    var result: [String: [String: String]] = [:]
    for (key, entry) in strings {
      let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
      for (language, unit) in localizations {
        if let value = ((unit as? [String: Any])?["stringUnit"] as? [String: Any])?["value"]
          as? String
        {
          result[key, default: [:]][language] = value
        }
      }
    }
    return result
  }
}
