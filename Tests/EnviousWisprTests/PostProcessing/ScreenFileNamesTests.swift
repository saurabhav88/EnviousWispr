import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #5556 part 3: when this fails, a file name on screen is pasted with the wrong spelling, or the user's
/// own words turn into the name of a file they did not mean.
@Suite("File names on screen (#5556)", .tags(.productOutcome))
struct ScreenFileNamesTests {
  private static let window = ScreenFileNames(
    texts: [
      "package.json\nREADME.md\nnode.js\nbudget.pdf", "Q3_forecast.xlsx",
      "Meeting notes.docx - Word",
      "src/app/SessionStore.swift:42", "0042_drop_flags.sql", "invoice_march.pdf", "user_guide.pdf",
      "user_guide_v2.pdf", "photo.png", "photo.jpg", "old_sync.rb", "PnL-draft.xlsx",
      "invoice_parser.go",
      "He came at 9 a.m. to see example.com",
    ])

  private func write(_ said: String, before: String? = nil, saved: [String] = []) -> String {
    var text = said
    for edit in Self.window.edits(in: said, before: before, saved: saved).reversed() {
      text.replaceSubrange(edit.range, with: edit.shown)
    }
    return text
  }

  @Test(
    "A visible file name that was said with its ending is written as shown",
    arguments: [
      ("Open session store dot swift.", "Open SessionStore.swift."),
      ("Open session store.swift, please.", "Open SessionStore.swift, please."),
      (
        "Look at zero zero forty two underscore drop flags dot SQL.", "Look at 0042_drop_flags.sql."
      ),
      ("Send the meeting notes dot docx to Ana.", "Send the Meeting notes.docx to Ana."),
      ("Open user guide version two dot P D F.", "Open user_guide_v2.pdf."),
      ("Use photo dot jpeg.", "Use photo.jpg."),
      // What the three speech engines made of a file name, from real recordings.
      ("I think package Jason still pins it.", "I think package.json still pins it."),
      ("Check the version in package Jason.", "Check the version in package.json."),
      ("Update the README MD with it.", "Update the README.md with it."),
      (
        "Attached is invoice March PDF, payable now.", "Attached is invoice_march.pdf, payable now."
      ),
      ("Port the logic from old sync.abi.", "Port the logic from old_sync.rb."),
      ("Write a test for invoice pass at.go first.", "Write a test for invoice_parser.go first."),
      ("Use P&L draft dot xlsx.", "Use PnL-draft.xlsx."),
      // What the AI polish made of one.
      ("Why does `session-store.swift` fail?", "Why does SessionStore.swift fail?"),
    ])
  func writesTheVisibleName(said: String, pasted: String) {
    #expect(write(said) == pasted)
  }

  @Test(
    "A name with marks that make a terminal run something stays as it was spoken",
    arguments: [
      "a * b.txt", "a $(id) b.txt", "a `id` b.txt", "a ; id b.txt", "a | id b.txt", "a > b.txt",
      "a \"id b.txt", "a ~ b.txt", "a !! b.txt", "a [!x] b.txt", "a {,} b.txt", "a \u{1B} b.txt",
      "a ;\u{301} b.txt",
    ])
  func leavesCommandMarksOut(file: String) {
    let said = file.replacing(/[^a-z.]+/, with: " ").replacing(".", with: " dot ")
    let edits = ScreenFileNames(texts: [file]).edits(in: said)
    #expect(!edits.contains { $0.shown == file })
  }

  @Test(
    "An ordinary name with spaces and marks is still written as shown",
    arguments: [
      ("Q&A notes.docx", "Open Q&A notes dot docx.", "Open Q&A notes.docx."),
      ("Ana's plan (final).pdf", "Open Ana's plan final dot PDF.", "Open Ana's plan (final).pdf."),
      ("Invoice #42.pdf", "Open invoice 42 dot PDF.", "Open Invoice #42.pdf."),
      ("Budget [Final].pdf", "Send budget final dot PDF.", "Send Budget [Final].pdf."),
      // The first bracket stands outside the first word, so only the part behind it is a name.
      ("[Draft] Budget.pdf", "Send draft budget dot PDF.", "Send draft Budget.pdf."),
      ("Notes\u{202F}PM.png", "Open notes PM dot PNG.", "Open Notes\u{202F}PM.png."),
    ])
  func keepsOrdinaryMarks(file: String, said: String, pasted: String) throws {
    let edit = try #require(ScreenFileNames(texts: [file]).edits(in: said).first)
    #expect(said.replacingCharacters(in: edit.range, with: edit.shown) == pasted)
  }

  @Test("A number that the AI polish took out of the name comes back")
  func usesWhatWasSaid() {
    #expect(
      write(
        "Add a migration to drop flags.SQL.", before: "Add a migration to 0042 drop flags dot SQL.")
        == "Add a migration to 0042_drop_flags.sql.")
  }

  @Test(
    "Other words stay as they were spoken",
    arguments: [
      "Open invoice_april.pdf, not the other one.", "Create session_store_tests.swift next.",
      "Open the user guide v3.pdf.", "Export the user guide to PDF.", "Send me the budget PDF.",
      "The package Jason sent has arrived.", "Put it in the session store.",
      "We should rebuild this on Node.js.", "Meet me at 9 A.M. at example.com.",
      "Look at stringphoto.png.", "Open meeting photo.gif.",
    ])
  func leavesOtherWordsAlone(said: String) {
    #expect(write(said) == said)
  }

  @Test(
    "A word that the user saved is not replaced, and one that the name also has does not stop it")
  func savedWordsWin() {
    #expect(
      write("Open invoice pass at.go.", saved: ["Invoice Pass"]) == "Open invoice pass at.go.")
    #expect(write("Open session store.swift.", saved: ["Swift"]) == "Open SessionStore.swift.")
    // The saved phrase begins before the place of the file name.
    #expect(
      write("Open my invoice pass at.go.", saved: ["My Invoice Pass"])
        == "Open my invoice pass at.go.")
  }

  @Test("A wrong spelling that is still in the text box does not hide the file")
  func prefersTheFile() {
    for texts in [
      ["package.JSON", "session store.swift", "package.json", "SessionStore.swift"],
      ["package.json", "SessionStore.swift", "package.JSON", "session store.swift"],
    ] {
      let names = ScreenFileNames(texts: texts)
      #expect(names.edits(in: "Open package dot JSON.").map(\.shown) == ["package.json"])
      #expect(names.edits(in: "Open session store.swift.").map(\.shown) == ["SessionStore.swift"])
    }
  }

  @Test(
    "Plain words that sound like a visible file name stay",
    arguments: [
      ("contact.json", "Please contact Jason about it."),
      ("settings.json", "Which settings Jason likes is a mystery."),
      ("package.json", "I got a new package Jason sent."),
      ("package.json", "The large brown package Jason sent arrived yesterday."),
      ("front_door.lock", "The front door lock is broken."),
      ("api_client.go", "Let the API client go first."),
      ("release_notes.pages", "The release notes pages are too long."),
      ("a.pdf", "Add a dot. PDF exports take longer."),
      ("release_notes.pdf", "Please send the release notes\nPDF exports take longer."),
    ])
  func leavesPlainWordsAlone(file: String, said: String) {
    #expect(ScreenFileNames(texts: [file]).edits(in: said).isEmpty)
  }

  @Test("Two names that sound the same change nothing")
  func leavesATieAlone() {
    let names = ScreenFileNames(texts: ["session-store.ts", "SessionStore.ts"])
    #expect(names.edits(in: "Open session store dot ts.").isEmpty)
  }
}
