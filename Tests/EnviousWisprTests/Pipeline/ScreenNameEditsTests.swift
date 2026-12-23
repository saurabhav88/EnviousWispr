import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

/// #5556 part 3: when this fails, a file name lands in the wrong place of the pasted text, or slow rules
/// hold the paste.
@Suite("Screen spellings in the pasted text (#5556)", .tags(.productOutcome))
struct ScreenNameEditsTests {
  private static func edits(_ said: String, _ names: [String: String]) -> ScreenNameEdits {
    let edits = names.flatMap { heard, shown in
      said.ranges(of: heard).map { (range: $0, shown: shown) }
    }
    return ScreenNameEdits(
      said: said, edits: edits.sorted { $0.range.lowerBound < $1.range.lowerBound })
  }

  @Test("The spelling goes into each form the paste rules make of the text")
  func everyPayload() {
    let edits = Self.edits(
      "Brian asked for the session store, and Brian left.",
      ["Brian": "Bryan", "session store": "SessionStore"])
    for (payload, shown) in [
      (
        "Brian asked for the session store, and Brian left. ",
        "Bryan asked for the SessionStore, and Bryan left. "
      ),
      (
        " brian asked for the session store, and Brian left",
        " Bryan asked for the SessionStore, and Bryan left"
      ),
      (
        "Brian. Brian asked for the session store, and Brian left",
        "Brian. Bryan asked for the SessionStore, and Bryan left"
      ),
    ] {
      #expect(edits.text(in: payload) == shown)
    }
    #expect(edits.text(in: "Another text. ") == nil)
    // The field already ends with the first word, so the seam rules took it away.
    #expect(
      edits.text(in: "asked for the session store, and Brian left")
        == "asked for the SessionStore, and Bryan left")
    #expect(
      Self.edits("The Brian plan.", ["Brian": "Bryan"]).text(in: "brian plan") == "Bryan plan")
    #expect(Self.edits("Ask Brian.", [:]).text(in: "Ask Brian.") == nil)
    // The AI polish put the last name between code marks.
    #expect(
      Self.edits("Compare it with `package.JSON`.", ["`package.JSON`": "package.json"])
        .text(in: "compare it with `package.JSON`. ") == "compare it with package.json. ")
  }

  @Test("Rules that are not done in time never hold the paste")
  func neverWaits() async {
    // Opened only after the answer: a wait for the stuck rules would never end.
    let gate = DispatchSemaphore(value: 0)
    let said = "Open session store dot swift."
    let names = ScreenFileNames(texts: ["SessionStore.swift"])
    let stuck = await ScreenNameEdits.make(for: said, within: .milliseconds(50)) {
      gate.wait()
      return names.edits(in: said)
    }
    gate.signal()
    #expect(stuck == nil)

    let edits = await ScreenNameEdits.make(for: said, within: .seconds(60)) {
      names.edits(in: said)
    }
    #expect(edits?.count == 1 && edits?.text(in: said) == "Open SessionStore.swift.")
    #expect(edits?.changesLastWord == true)
  }
}
