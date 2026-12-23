import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2772 finding 9 — "buttons need to look like this everywhere".
///
/// The founder said that about the Transcribe a File wizard's Back / Continue pair, and the
/// note scopes it: "Applies to EVERY step and to Choose a file / Choose a different file."
/// The shipped wizard used the settings-wide capsule with a purple border, which is the pill
/// he rejected by name.
///
/// **What this checks.** The wizard's secondary button asks for the quiet, rounded-rectangle
/// treatment, never the purple-bordered pill. It reads source text and renders no pixel;
/// styling is verified by screenshot. (The construction count that used to sit here was
/// retired in #3505.)
@Suite("Transcribe a File button treatment (#2772)", .tags(.driftGuard))
struct TranscribeFileButtonTreatmentTests {
  /// Derived from this file rather than the working directory: a relative path would scan
  /// whichever checkout happens to be current, and this repo routinely has four open.
  static func source(_ file: String) -> String? {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Views
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
      .appendingPathComponent("Sources/EnviousWisprAppKit/Views/Settings/\(file)")
    return try? String(contentsOf: url, encoding: .utf8)
  }

  /// The secondary must not be the purple-bordered pill. `outlined` is that pill and it
  /// stays available for the rest of Settings, so this pins which one the wizard asks for.
  @Test("the wizard's secondary is the quiet treatment, never the purple pill")
  func theSecondaryIsQuiet() throws {
    let source = try #require(
      Self.source("TranscribeFilePageShell.swift"), "unreadable, so this check would prove nothing")
    guard let helper = source.range(of: "func wizardSecondary") else {
      Issue.record("wizardSecondary is gone")
      return
    }
    let body = source[helper.lowerBound...].prefix(600)
    // #4506: the emphasis is the first argument of `.settingsButton(...)`.
    #expect(body.contains(".settingsButton(.quiet"), "the wizard's secondary is not the quiet one")
    #expect(body.contains("shape: .roundedRect"), "the wizard's secondary is still a capsule")
  }

  /// Controls 15: the whole boundary lights for a pointer or a drag, and only for those.
  @Test("the drop boundary lights for hover or drag-over, never for anything else")
  func dropAreaLightMapping() {
    #expect(!TranscribeFileView.dropAreaIsLit(hovered: false, dragTargeted: false))
    #expect(TranscribeFileView.dropAreaIsLit(hovered: true, dragTargeted: false))
    #expect(TranscribeFileView.dropAreaIsLit(hovered: false, dragTargeted: true))
    #expect(TranscribeFileView.dropAreaIsLit(hovered: true, dragTargeted: true))
  }

  /// #5613: Back from Set up after a refusal once showed the empty box, and the only way on was
  /// to read the same file again.
  @Test("a refused file that can run again keeps its card; one that cannot gives the empty box")
  @MainActor
  func refusedFilePanel() {
    let file = FileImportCoordinator.ChosenFile(
      name: "talk.m4a", seconds: 60, byteCount: 1, codec: "AAC", sampleRate: 44_100, channelCount: 1
    )
    let refused = FileImportCoordinator.State.rejected(.noSpeechFound)
    #expect(TranscribeFileView.startPanel(refused, file: file, canRetry: true) == .chosen(file))
    #expect(TranscribeFileView.startPanel(refused, file: file, canRetry: false) == .drop)
    #expect(TranscribeFileView.startPanel(.finished, file: file, canRetry: false) == .chosen(file))
    #expect(TranscribeFileView.startPanel(.stopped, file: file, canRetry: false) == .drop)
    #expect(TranscribeFileView.startPanel(.idle, file: nil, canRetry: false) == .drop)
    #expect(
      TranscribeFileView.startPanel(.reading(fileName: "a"), file: nil, canRetry: false)
        == .reading("a"))
  }

  /// Controls 15: in a narrow window the types take two lines, and none may drop out.
  @Test("the two lines of file types are balanced and together hold every type once")
  @MainActor
  func formatLinesHoldEveryType() {
    for formats in [TranscribeFileView.supportedFormats, ["m4a", "mp3", "wav"]] {
      let halves = TranscribeFileView.formatHalves(formats)
      #expect(Array(halves.first) + Array(halves.second) == formats)
      #expect(abs(halves.first.count - halves.second.count) <= 1, "one line is much longer")
    }
  }

  /// Controls 15: drag entry is tracked through `onDrop`'s `isTargeted`, the formats are one
  /// quiet run of text (no chip outlines), and the area stays ONE button with one label.
  @Test("the drop area tracks drag entry, shows formats as quiet text, and stays one button")
  func dropAreaShape() throws {
    let source = try #require(Self.source("TranscribeFileStartPage.swift"))
    let start = try #require(source.range(of: "private var dropZone: some View"))
    let end = try #require(source.range(of: "static let supportedFormats"))
    let body = String(source[start.lowerBound..<end.lowerBound])
    #expect(body.contains("isTargeted: $dropAreaTargeted"))
    #expect(body.contains(".onHover"))
    #expect(!body.contains("Capsule()"), "formats are quiet text, not chips")
    // Whitespace-insensitive, so harmless reformatting does not break the pin.
    let flat = body.split(whereSeparator: \.isWhitespace).joined()
    #expect(
      flat.contains(
        ".strokeBorder(Self.dropAreaIsLit(hovered:dropAreaHovered,dragTargeted:dropAreaTargeted)"),
      "the border is not driven by dropAreaIsLit")
    #expect(flat.contains(".onHover{dropAreaHovered=$0}"), "hover does not set the state")
    #expect(body.contains("formatRow(Self.supportedFormats"), "the file types are not listed")
    #expect(body.components(separatedBy: "Button(action:").count - 1 == 1, "one Button")
    #expect(body.components(separatedBy: ".accessibilityLabel(\"Choose a file\")").count - 1 == 1)
  }
}
