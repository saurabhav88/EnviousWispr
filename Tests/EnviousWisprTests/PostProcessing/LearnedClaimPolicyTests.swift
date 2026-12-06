import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// #3105: a learned word never swaps text by itself.
///
/// A learned sound-alike (`learnedAliases`) and every claim of a word the app
/// created from an edit (`learnedAt`) keep OWNING their keys, so learning and
/// import still refuse a collision against them, but they leave every
/// deterministic swap map. Manual aliases swap exactly as before. Expected
/// outcomes are written out by hand, never derived from the index.
@Suite("Learned claims own but never swap (#3105)", .tags(.productOutcome))
struct LearnedClaimPolicyTests {
  private let learnedAt = Date(timeIntervalSince1970: 1_790_000_000)

  private func correct(_ text: String, _ words: [CustomWord]) -> String {
    WordCorrector().correct(text, using: WordCorrector.buildLookups(words: words)).corrected
  }

  @Test("a born-learned word changes nothing: its alias, casing and fuzzy forms all stay")
  func bornLearnedWordNeverSwaps() {
    let tuist = CustomWord(
      canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"], learnedAt: learnedAt)
    #expect(correct("the day toast regenerated", [tuist]) == "the day toast regenerated")
    #expect(correct("tuist regenerated it", [tuist]) == "tuist regenerated it")
    #expect(correct("tuistt regenerated it", [tuist]) == "tuistt regenerated it")
  }

  @Test("a manual word keeps swapping its alias and fixing its casing")
  func manualWordStillSwaps() {
    let tuist = CustomWord(canonical: "Tuist", aliases: ["toast"])
    #expect(correct("the day toast regenerated", [tuist]) == "the day Tuist regenerated")
    #expect(correct("tuist regenerated it", [tuist]) == "Tuist regenerated it")
  }

  @Test("a manual word's learned alias does not swap; its manual alias still does")
  func learnedAliasOnManualWordIsCheckerOnly() {
    let qwen = CustomWord(canonical: "Qwen", aliases: ["kwen", "queen"], learnedAliases: ["queen"])
    #expect(correct("ask kwen please", [qwen]) == "ask Qwen please")
    #expect(correct("the queen spoke", [qwen]) == "the queen spoke")
  }

  @Test("a learned alias still owns its key for learning and import")
  func learnedAliasStillOwnsItsKey() {
    let tuist = CustomWord(
      canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"], learnedAt: learnedAt)
    let index = WordCorrector.buildExactTriggerIndex(words: [tuist])
    let owner = index.owner(of: WordCorrector.ExactTriggerClaim(key: "toast", namespace: .single))
    #expect(owner?.wordID == tuist.id)
    #expect(owner?.checkerOnly == true)
    guard case .blocked(let by) = index.resolveAliasOwnership(for: "toast", excludingOwnerID: nil)
    else {
      Issue.record("a learned alias must still block another word claiming it")
      return
    }
    #expect(by.wordID == tuist.id)
  }

  @Test("a learned claim that wins a key never swaps; the manual word keeps only its own claims")
  func learnedWinnerNeverSwaps() {
    // Both words claim "toast". In the ordinary single namespace the later
    // (learned) claim wins the key, and filtering happens after resolution, so
    // that key swaps to nothing: the learned word is never written. The manual
    // word keeps its OWN no-space claim on "toast" (first-wins there), which a
    // user-authored swap is entitled to (G1).
    let toaster = CustomWord(canonical: "Toastmasters", aliases: ["toast"])
    let tuist = CustomWord(
      canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"], learnedAt: learnedAt)
    let lookups = WordCorrector.buildLookups(words: [toaster, tuist])
    #expect(lookups.singleAliasMap["toast"] == nil)
    #expect(lookups.nospaceCanonicalMap["toast"] == "Toastmasters")
    #expect(!correct("a toast to that", [toaster, tuist]).contains("Tuist"))
  }

  @Test("a learned key still shields its surface from the pack fuzzy tier")
  func learnedKeyShieldsPackFuzzy() {
    let tuist = CustomWord(
      canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"], learnedAt: learnedAt)
    let lookups = WordCorrector.buildLookups(words: [tuist])
    #expect(lookups.nonPackExactKeys.contains("toast"))
    #expect(lookups.nonPackExactKeys.contains("tuist"))
  }

  @Test("a born-learned multi-word word leaves the compound pass")
  func bornLearnedCompoundDoesNotJoin() {
    let hackClub = CustomWord(canonical: "HackClub", aliases: [], learnedAt: learnedAt)
    #expect(correct("go to hack club now", [hackClub]) == "go to hack club now")
    let manual = CustomWord(canonical: "HackClub")
    #expect(correct("go to hack club now", [manual]) == "go to HackClub now")
  }

  @Test("a learned surface is not fuzzy-swapped to a nearby manual alias (Codex PR-1 review P1)")
  func learnedSurfaceNeverFuzzySwaps() {
    let mic = CustomWord(
      canonical: "Microphone X", aliases: ["microphone", "microphones"],
      learnedAliases: ["microphones"])
    #expect(correct("two microphones on the desk", [mic]) == "two microphones on the desk")
    #expect(correct("one microphone on the desk", [mic]) == "one Microphone X on the desk")
    let multi = CustomWord(
      canonical: "Hack Club", aliases: ["hack clubs", "hack club"], learnedAliases: ["hack clubs"])
    #expect(correct("the hack clubs met", [multi]) == "the hack clubs met")
  }

  private func expectCorrection(
    _ input: String, _ expected: String, words: [CustomWord], owner: CustomWord? = nil, owners: [CustomWord] = [],
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let result = WordCorrector().correct(input, against: words)
    #expect(result.corrected.utf8.elementsEqual(expected.utf8), sourceLocation: sourceLocation)
    #expect(result.replacements.map(\.sourceID) == (owner.map { [$0.id] } ?? owners.map(\.id)), sourceLocation: sourceLocation)
  }
  @Test("Hard swaps win both directions of learned overlap",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5107"))
  func hardSwapBeatsLearnedOverlap() {
    let actions = CustomWord(
      canonical: "GitHub Actions", aliases: ["axons", "GitHub axons", "emoji axons"], learnedAliases: ["axons"])
    expectCorrection("¿GitHub axons? then ¿Emoji axons?", "¿GitHub Actions? then ¿Emoji axons?", words: [actions], owner: actions)
    let learned = CustomWord(canonical: "Design Tool", aliases: ["ai design tool"], learnedAliases: ["ai design tool"])
    let ai = CustomWord(canonical: "AI", aliases: ["ai"])
    expectCorrection("try the ai design tool", "try the AI design tool", words: [learned, ai], owner: ai)
  }

  @Test("the longest valid Hard swap outranks a shorter compound at the same start")
  func longestHardSwapWins() {
    let short = CustomWord(canonical: "GitHub", aliases: ["get hub", "githib", "blue"])
    let long = CustomWord(canonical: "Actions Dashboard", aliases: ["get hub axons dashboard", "hub memo", "memo", "github actions", "blue lantern"], learnedAliases: ["memo"])
    expectCorrection("blue lantern", "Actions Dashboard", words: [CustomWord(canonical: "BlueLantern"), short, long], owner: long)
    expectCorrection("get hub, axons dashboard", "GitHub, axons dashboard", words: [short, long], owner: short)
    expectCorrection("get hub memo", "GitHub memo", words: [short, long], owner: short)
    expectCorrection("githib actions", "Actions Dashboard", words: [short, long], owners: [short, long])
  }
  @Test("the same-span literal owner keeps its claim inside a learned phrase", arguments: [
    WordSource.user, .builtin,
  ])
  func sameSpellingKeepsItsOwner(_ source: WordSource) {
    let first = CustomWord(canonical: "GitHub", aliases: ["get hub"], source: source)
    let second = CustomWord(canonical: "Other", aliases: ["get hub"])
    let learned = CustomWord(canonical: "Release", aliases: ["hub"], learnedAliases: ["hub"])
    expectCorrection("get hub was installed", "GitHub was installed", words: [first, second, learned], owner: first)
    expectCorrection("get hub  today", "GitHub  today", words: [first, second, learned], owner: first)
  }

  @Test("a domain-derived match does not gain literal Hard swap priority")
  func peeledAliasRemainsInFallback() {
    let literal = CustomWord(canonical: "Trip", aliases: ["twoer"])
    let derived = CustomWord(canonical: "Tour", aliases: ["twoer group"])
    expectCorrection("twoer group.com", "Trip group.com", words: [literal, derived], owner: literal)
  }
  @Test("inferred compounds preserve their earlier or complete span and remain eligible for learning", arguments: [
    ("GrandDevTools", [], "grand dev", "grand dev tools meeting", "GrandDevTools meeting", 1),
    ("DevTools", [], "dev tools", "grand dev tools meeting", "grand DevTools meeting", 1),
    ("North Star.com", [], "north star", "north star.com", "North Star.com", 2),
    ("GitHub", ["git hub"], "git", "Git Hub", "GitHub", 1),
  ])
  func inferredCompoundKeepsItsSpan(_ row: (canonical: String, aliases: [String], alias: String, input: String, output: String, credits: Int)) {
    let owner = CustomWord(canonical: row.canonical, aliases: row.aliases, source: .builtin)
    let hard = CustomWord(canonical: "Other", aliases: [row.alias, "tools meeting"] + (row.alias == "grand dev" ? ["grand", "dev tools"] : []))
    let result = WordCorrector().correctProtectingHardSwaps(row.input, using: WordCorrector.buildLookups(words: [owner, hard]))
    #expect(result.corrected == row.output)
    #expect(result.replacements.map(\.sourceID) == Array(repeating: owner.id, count: row.credits))
    #expect(result.hardSwapRanges.isEmpty)
  }

  @Test("equivalent spellings and invisible boundaries keep their original authority")
  func hardSwapPreservesTextAndOwner() {
    let learned = CustomWord(canonical: "Coffee", aliases: ["café"], learnedAliases: ["café"])
    let other = CustomWord(canonical: "Cafeteria", aliases: ["cafe\u{301}"])
    let marker = "\u{E000}\u{E100}\u{E001}"
    expectCorrection("\(marker) café", "\(marker) Cafeteria", words: [learned, other], owner: other)
    let actions = CustomWord(
      canonical: "GitHub Actions", aliases: ["GitHub axons", "axons"], learnedAliases: ["axons"])
    expectCorrection("GitHub\u{200B}axons", "GitHub\u{200B}axons", words: [actions])
    let domain = CustomWord(canonical: "Deploy", aliases: ["nightly build", "nightly build.com"], learnedAliases: ["nightly build.com"])
    expectCorrection("nightly build.com", "nightly build.com", words: [domain])
    let builtin = CustomWord(canonical: "GitHub", aliases: ["get hub"], source: .builtin)
    expectCorrection("please\u{200B}get hub", "please GitHub", words: [builtin], owner: builtin)
  }

  @Test("a born-learned multi-word word is not fuzzy-rewritten to another word (r2 P1)")
  func bornLearnedMultiWordIsProtected() {
    let club = CustomWord(canonical: "Hack Club", learnedAt: learnedAt)
    let other = CustomWord(canonical: "HackClubs", aliases: ["hack clubs", "club"])
    #expect(correct("the hack club met", [club, other]) == "the hack club met")
  }
  @Test("the domain-peeled form of a learned surface is protected too (r2 P2)")
  func peeledLearnedSurfaceIsProtected() {
    let mic = CustomWord(
      canonical: "Microphone X", aliases: ["microphone", "microphones"],
      learnedAliases: ["microphones"])
    #expect(correct("see microphones.com today", [mic]) == "see microphones.com today")
  }

  @Test("masking restores every learned token byte for byte, punctuation included")
  func maskRoundTrip() {
    let tuist = CustomWord(
      canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"], learnedAt: learnedAt)
    let text = "\"Toast,\" she said, toast! (toast)"
    #expect(correct(text, [tuist]) == text)
  }
}
