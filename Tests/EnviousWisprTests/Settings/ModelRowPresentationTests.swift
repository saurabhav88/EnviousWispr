import Testing

@testable import EnviousWisprAppKit

/// Controls item 04: what the AI Polish Model row shows. **When this fails, a saved key with no
/// list shows a disabled menu competing with Refresh, a saved model vanishes while the list
/// reloads, or Refresh stays loud after the list has arrived.**
@Suite("AI Polish model row (controls 04)", .tags(.productOutcome))
struct ModelRowPresentationTests {
  typealias P = ProviderSetupSection.ModelRowPresentation

  @Test("a saved key, no list and no saved model: one primary Refresh models, no menu")
  func emptyListWithKey() {
    let p = P.make(
      usesSavedKey: true, keySaved: true, hasModels: false, savedModel: "", isRefreshing: false)
    #expect(p.showsMenu == false)
    #expect(p.refreshIsPrimary == true)
    #expect(p.isRefreshing == false)
    #expect(p.showsLine == false, "no helper line competes with the one Refresh models action")
  }

  @Test("refreshing with no saved model keeps the single action, busy")
  func refreshingEmpty() {
    let p = P.make(
      usesSavedKey: true, keySaved: true, hasModels: false, savedModel: "", isRefreshing: true)
    #expect(p.showsMenu == false)
    #expect(p.isRefreshing == true)
    #expect(p.refreshIsPrimary == false, "a busy button is not the call to action")
    #expect(p.showsLine == false)
  }

  @Test("refreshing with a saved model keeps the saved model visible")
  func refreshingWithSavedModel() {
    let p = P.make(
      usesSavedKey: true, keySaved: true, hasModels: false, savedModel: "gpt-4.1-mini",
      isRefreshing: true)
    #expect(p.showsMenu == true)
    #expect(p.isRefreshing == true)
  }

  @Test("an empty list with a saved model still shows that model, Refresh primary")
  func emptyListWithSavedModel() {
    let p = P.make(
      usesSavedKey: true, keySaved: true, hasModels: false, savedModel: "gemini-2.5-flash",
      isRefreshing: false)
    #expect(p.showsMenu == true)
    #expect(p.refreshIsPrimary == true)
    #expect(p.showsLine == true, "the normal line, not a key-saved status line")
  }

  @Test("a loaded list shows the menu with Refresh as the secondary action")
  func loaded() {
    for saved in ["", "gpt-4.1-mini"] {
      let p = P.make(
        usesSavedKey: true, keySaved: true, hasModels: true, savedModel: saved, isRefreshing: false)
      #expect(p.showsMenu == true)
      #expect(p.refreshIsPrimary == false)
      #expect(p.showsLine == true)
    }
  }

  @Test("a failed refresh leaves the single Refresh action ready to retry")
  func errorAfterRefresh() {
    // A failed discovery ends with no list and no refresh running; the error itself is the
    // notice under the row, which this layout never hides.
    let p = P.make(
      usesSavedKey: true, keySaved: true, hasModels: false, savedModel: "", isRefreshing: false)
    #expect(p.showsMenu == false)
    #expect(p.refreshIsPrimary == true)
    #expect(p.isRefreshing == false)
  }

  @Test("no saved key, a ChatGPT plan or Ollama keep the menu as before")
  func otherPaths() {
    let noKey = P.make(
      usesSavedKey: true, keySaved: false, hasModels: false, savedModel: "", isRefreshing: false)
    let plan = P.make(
      usesSavedKey: false, keySaved: false, hasModels: false, savedModel: "", isRefreshing: false)
    for p in [noKey, plan] {
      #expect(p.showsMenu == true)
      #expect(p.refreshIsPrimary == false)
      #expect(p.showsLine == true)
    }
  }

  @Test("raw ids read in monospace; friendly names and prompts do not")
  func rawIDs() {
    #expect(P.labelIsRawID(label: "gpt-4.1-mini", chosen: "gpt-4.1-mini"))
    #expect(!P.labelIsRawID(label: "GPT-4.1 mini", chosen: "gpt-4.1-mini"))
    #expect(!P.labelIsRawID(label: "Choose a model", chosen: ""))
  }
}
