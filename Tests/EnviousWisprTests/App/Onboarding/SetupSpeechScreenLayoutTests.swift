import AppKit
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: Setup's Compare in its own 460-point window shows the model table's columns. Founder
/// 2026-12-17: time, languages and size if they stay readable; if not, drop Size.
///
/// When this fails, a model's name, its line, a heading or a value is cut in English, German,
/// Spanish or French in Setup's Compare, or Size came back where it does not fit.
@MainActor
@Suite("Setup Compare columns fit (#5414)", .tags(.productOutcome))
struct SetupSpeechScreenLayoutTests {
  typealias Layout = SetupSpeechScreen.Layout

  /// The room the name and its line get beside `columns` value columns: the window less its
  /// margins, the row's padding, the radio, the icon tile and the gaps.
  static func nameRoom(columns: Int) -> CGFloat {
    let content = SetupLayout.windowWidth - 2 * SetupLayout.contentPadding
    let row = content - Layout.leadingPadding - Layout.trailingPadding
    let gaps = CGFloat(2 + columns) * DesignSpacing.lg
    return row - SetupMetrics.radio - SetupMetrics.tileSize - gaps
      - CGFloat(columns) * Layout.numberColumn
  }

  static func width(_ text: String, _ font: NSFont) -> CGFloat {
    (text as NSString).size(withAttributes: [.font: font]).width
  }

  /// Every line a Compare row can show under a name, in the four languages.
  static func lines() throws -> [String] {
    let catalog = try SpeechModelPickTableTests.catalog()
    let keys =
      SpeechModelTable.rows().map(\.strength.key) + [
        "Recommended", "Not enough space", "May slow down this Mac",
      ]
    var lines: [String] = []
    for key in keys {
      lines.append(key)
      for language in ["de", "es", "fr"] {
        lines.append(try #require(catalog[key]?[language], "\(language) \(key)"))
      }
    }
    return lines
  }

  @Test("Wait time and Languages fit beside every name and line, in four languages")
  func twoColumnsFit() throws {
    let room = Self.nameRoom(columns: SetupSpeech.compareColumns.count)
    // The name and its line may shrink to 80% (`minimumScaleFactor(0.8)`), never cut.
    let label = NSFont.systemFont(ofSize: 15, weight: .semibold)
    let caption = NSFont.systemFont(ofSize: 13)
    for row in SpeechModelTable.rows() {
      #expect(Self.width(row.name, label) * 0.8 <= room, "\(row.name) in \(room)")
    }
    for line in try Self.lines() {
      #expect(Self.width(line, caption) * 0.8 <= room, "\(line) in \(room)")
    }
    // Headings may take two lines and shrink to 90% (`minimumScaleFactor(0.9)`), never cut a
    // word; values fit at full size.
    let catalog = try SpeechModelPickTableTests.catalog()
    for column in SetupSpeech.compareColumns {
      let key = SpeechModelTable.heading(column, time: .wait).key
      for language in ["en", "de", "es", "fr"] {
        let text = language == "en" ? key : try #require(catalog[key]?[language])
        for word in text.split(separator: " ") {
          #expect(
            Self.width(String(word), caption) * 0.9 <= Layout.numberColumn, "\(language) \(word)")
        }
      }
    }
    let value = NSFont.systemFont(ofSize: 17, weight: .semibold)
    let rows = SpeechModelTable.rows()
    let cells = SpeechModelTable.cells(rows, time: .wait, timed: Set(rows.map(\.model)))
    for column in SetupSpeech.compareColumns {
      for row in rows {
        let text = try #require(cells[row.model]?[column]?.text)
        #expect(Self.width(text, value) <= Layout.numberColumn, "\(text)")
      }
    }
  }

  /// Why Size is not in Setup's Compare: with a third column some line under a name no longer
  /// fits even at 80%.
  @Test("a third column would cut a line under a name")
  func sizeDoesNotFit() throws {
    let room = Self.nameRoom(columns: 3)
    let caption = NSFont.systemFont(ofSize: 13)
    let cut = try Self.lines().filter { Self.width($0, caption) * 0.8 > room }
    #expect(!cut.isEmpty, "every line fits at \(room): Size could come back")
  }
}
