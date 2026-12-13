import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #5281: two DIFFERENT misheard spellings of one word count as the same
/// mishearing only when they look and sound alike. Wrong here means a word the
/// user fixed twice ("Visparize", then "Vesperize" -> WisprEyes) is never
/// learned, or an everyday rewrite ("he", then "him" -> John) is.
/// Class: `.productOutcome`.
@Suite(.tags(.productOutcome)) struct LookAlikeMisheardTests {

  private func isLookAlike(_ a: String, _ b: String) -> Bool {
    guard let pa = LookAlikeMisheard.Prepared(a), let pb = LookAlikeMisheard.Prepared(b) else {
      return false
    }
    var scratch = WordCorrector.LevenshteinScratch()
    return LookAlikeMisheard.isLookAlike(pa, pb, scratch: &scratch)
  }

  @Test("the founder's two garbles of WisprEyes look alike")
  func founderPairLooksAlike() {
    #expect(isLookAlike("Visparize", "Vesperize"))
  }

  @Test("everyday words rewritten to one name do not look alike")
  func everydayRewritesDoNot() {
    for (a, b) in [("he", "him"), ("she", "her"), ("it", "that"), ("our", "my"), ("this", "that")] {
      #expect(!isLookAlike(a, b), "\(a) / \(b)")
    }
  }

  @Test("the same word, empty, non-Latin or over-long sides are never look-alikes")
  func rejects() {
    #expect(!isLookAlike("Visparize", "visparize"))
    #expect(!isLookAlike("Visparize", "Vis-parize"))
    #expect(!isLookAlike("", "Vesperize"))
    #expect(!isLookAlike("...", "Vesperize"))
    #expect(!isLookAlike("Суки", "Суке"))
    let long = String(repeating: "visparize ", count: 30)
    #expect(!isLookAlike(long, long + "x"))
    let atLimit = String(repeating: "v", count: LookAlikeMisheard.maxLength)
    #expect(LookAlikeMisheard.Prepared(atLimit) != nil)
    #expect(LookAlikeMisheard.Prepared(atLimit + "v") == nil)
    // Within the cap before casefolding, over it after.
    let sharp = String(repeating: "ß", count: LookAlikeMisheard.maxLength)
    #expect(LookAlikeMisheard.normalise(sharp).count > LookAlikeMisheard.maxLength)
    #expect(LookAlikeMisheard.Prepared(sharp) == nil)
  }

  @Test("accented spellings are different words that still score")
  func accentsAreKept() throws {
    #expect(LookAlikeMisheard.normalise("Café") == "café")
    var scratch = WordCorrector.LevenshteinScratch()
    let a = try #require(LookAlikeMisheard.Prepared("Renée"))
    let b = try #require(LookAlikeMisheard.Prepared("Renee"))
    #expect(LookAlikeMisheard.score(a, b, scratch: &scratch) != nil)
  }

  @Test("a short misheard word needs the stricter bar")
  func shortWordsUseTheStricterBar() throws {
    var scratch = WordCorrector.LevenshteinScratch()
    func score(_ x: String, _ y: String) throws -> Double {
      let a = try #require(LookAlikeMisheard.Prepared(x))
      let b = try #require(LookAlikeMisheard.Prepared(y))
      return try #require(LookAlikeMisheard.score(a, b, scratch: &scratch))
    }
    // Above the ordinary bar, below the short bar: refused.
    for (x, y) in [("Jo", "Joe"), ("Su", "Sue")] {
      let value = try score(x, y)
      #expect(value >= LookAlikeMisheard.bar && value < LookAlikeMisheard.shortBar, "\(x) / \(y)")
      #expect(!isLookAlike(x, y), "\(x) / \(y)")
    }
    // At or above the short bar with a four-letter side: accepted.
    #expect(try score("Bret", "Brett") >= LookAlikeMisheard.shortBar)
    #expect(isLookAlike("Bret", "Brett"))
  }
}
