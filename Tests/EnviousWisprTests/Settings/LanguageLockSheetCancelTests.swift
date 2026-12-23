import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414 live review: choosing a language the model does not know opened the "needs another
/// model" box in place of the list, and Cancel returned to a list rebuilt at the top. The fix
/// keeps the list in the view tree (hidden and disabled) while the box is open, so its scroll
/// place and search text survive. These scan the SOURCE, like `TranscribeFileDoneLayoutTests`:
/// the suite has no scroll-offset instrument. The live check (scroll down, pick an unknown
/// language, Cancel, same place) is the behaviour proof.
@Suite("Language window keeps its place on Cancel (#5414)", .tags(.driftGuard))
struct LanguageLockSheetCancelTests {
  private static func source(_ name: String) -> String? {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Settings
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
      .appendingPathComponent("Sources/EnviousWisprAppKit/Views/Settings/\(name)")
    return try? String(contentsOf: url, encoding: .utf8)
  }

  @Test("the list is never swapped out for the box")
  func listStaysInTheTree() throws {
    let sheet = try #require(Self.source("LanguageLockSheet.swift"))
    let start = try #require(sheet.range(of: "  var body: some View {"))
    let end = try #require(sheet.range(of: "private var canAskModel", range: start.upperBound..<sheet.endIndex))
    let body = String(sheet[start.lowerBound..<end.lowerBound])
    #expect(body.contains("ZStack {"), "the box must sit over the list, not replace it")
    #expect(body.contains("list\n"), "the list must be drawn in every state")
    #expect(!body.contains("} else {\n      list"), "an if/else around the list rebuilds it at the top")
    #expect(body.contains(".disabled(prompt != nil)"), "a hidden list must not take clicks or the Cancel key")
  }

  @Test("the list stays visible, dimmed, behind the question")
  func listIsDimmedNotHidden() {
    #expect(LanguageLockSheet.dimmedListOpacity > 0 && LanguageLockSheet.dimmedListOpacity < 1)
  }

  @Test("Transcribe a File uses the same window, with no sheet of its own for the box")
  func fileListUsesTheSameBox() throws {
    let file = try #require(Self.source("TranscribeFileSpeechPage.swift"))
    #expect(!file.contains("fileLanguagePrompt"), "a second sheet for the box reopens the list at the top")
    #expect(file.contains("askAnotherModel: ask)"))
  }
}
