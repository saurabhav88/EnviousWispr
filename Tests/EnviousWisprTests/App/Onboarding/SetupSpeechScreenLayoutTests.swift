import AppKit
import SwiftUI
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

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
      let key = SpeechModelTable.heading(column, time: .wait(languageSet: true)).key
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
    // Automatic: Whisper's 11.8 s is the widest value.
    let cells = SpeechModelTable.cells(
      rows, time: .wait(languageSet: false), timed: Set(rows.map(\.model)))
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
/// A picture of Setup's Compare for a person to LOOK at (#5414 design review), light and
/// dark, the pick screen beside it. Not a test of the product: it asserts only that a picture
/// came out. Gated off by default:
///
///     TEST_RUNNER_EW_RENDER_SETUP_COMPARE=1 scripts/xcode-test.sh \
///       --filter EnviousWisprTests/SetupSpeechScreenLayoutTests
///
/// Writes `build/design-render/setup-speech-*.png`.
@Test(
  "render Setup's Compare to pictures",
  .enabled(if: ProcessInfo.processInfo.environment["EW_RENDER_SETUP_COMPARE"] == "1"))
func renderCompare() throws {
  _ = NSApplication.shared
  let folder = RepoRoot.url.appending(path: "build/design-render")
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  for comparing in [false, true] {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("en")))
    coordinator.send(.next)
    if comparing { coordinator.send(.compareSpeech) }
    for dark in [false, true] {
      let screen = SetupSpeechScreen(model: model, epoch: model.routeEpoch, comparing: comparing)
        .padding(.horizontal, SetupLayout.contentPadding)
        .padding(.bottom, SetupLayout.contentPadding)
        .frame(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
        .background(Color.obCardBg)
        .environment(\.overlayReduceMotionOverride, true)
      let size = CGSize(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
      let host = NSHostingView(rootView: screen)
      host.frame = NSRect(origin: .zero, size: size)
      host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.appearance = host.appearance
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      RunLoop.main.run(until: Date().addingTimeInterval(0.1))
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      let png = try #require(rep.representation(using: .png, properties: [:]))
      let name =
        "setup-speech-\(comparing ? "compare" : "pick")-\(dark ? "dark" : "light").png"
      try png.write(to: folder.appending(path: name))
    }
  }
}
}
