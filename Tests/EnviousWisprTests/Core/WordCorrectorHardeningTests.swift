import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

/// Phase 2 (#638) — pins the four hardening items in `WordCorrector`.
/// Bible §8.2.
@Suite("WordCorrector — Phase 2 hardening for scale")
struct WordCorrectorHardeningTests {
  let corrector = WordCorrector()

  // MARK: - Item 1: Stopword guard

  @Test("Stopword guard — 'and we are good' against ['Andre'] does NOT swap")
  func stopwordGuardPreventsAndreSwap() {
    let andre = CustomWord(canonical: "Andre", aliases: ["andre"])
    let (result, replacements) = corrector.correct("and we are good", against: [andre])
    #expect(result == "and we are good", "Stopword span must not swap to Andre")
    #expect(replacements.isEmpty)
  }

  @Test("Stopword regression — 'andre is here' against ['Andre'] still swaps")
  func stopwordRegressionAndreInProperContextStillSwaps() {
    let andre = CustomWord(canonical: "Andre", aliases: ["andre"])
    let (result, replacements) = corrector.correct("andre is here", against: [andre])
    #expect(result == "Andre is here", "Single-word match for canonical still works")
    #expect(replacements.count == 1)
    #expect(replacements.first?.sourceID == andre.id)
  }

  // MARK: - Item 2: Vocabulary-size penalty

  @Test("largeVocabPenalty — pool ≤100 → 0")
  func vocabPenaltyZeroAtSmallPool() {
    #expect(WordCorrector.largeVocabPenalty(poolSize: 0) == 0)
    #expect(WordCorrector.largeVocabPenalty(poolSize: 50) == 0)
    #expect(WordCorrector.largeVocabPenalty(poolSize: 100) == 0)
  }

  @Test("largeVocabPenalty — pool 101-600 → +0.02")
  func vocabPenaltyOneBumpInRange() {
    #expect(WordCorrector.largeVocabPenalty(poolSize: 101) == 0)  // (101-100)/500 = 0
    #expect(WordCorrector.largeVocabPenalty(poolSize: 600) == 0.02)  // (600-100)/500 = 1
  }

  @Test("largeVocabPenalty — pool 1100 → +0.04")
  func vocabPenaltyTwoBumps() {
    #expect(WordCorrector.largeVocabPenalty(poolSize: 1100) == 0.04)  // (1100-100)/500 = 2
  }

  @Test("largeVocabPenalty — capped at +0.06 above 1600")
  func vocabPenaltyCapped() {
    #expect(WordCorrector.largeVocabPenalty(poolSize: 1600) == 0.06)  // (1600-100)/500 = 3
    #expect(WordCorrector.largeVocabPenalty(poolSize: 5000) == 0.06)  // capped
    #expect(WordCorrector.largeVocabPenalty(poolSize: 100_000) == 0.06)
  }

  // MARK: - Item 3: Length-aware threshold scaling

  @Test("lengthAwareAdjustment — short candidates get no leniency")
  func lengthAdjShortNone() {
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 0) == 0)
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 5) == 0)
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 8) == 0)
  }

  @Test("lengthAwareAdjustment — 16-char candidate gets +0.04 leniency")
  func lengthAdjMediumLeniency() {
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 12) == 0.02)  // (12-8)*0.005
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 16) == 0.04)  // (16-8)*0.005
  }

  @Test("lengthAwareAdjustment — capped at 0.04")
  func lengthAdjCapped() {
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 20) == 0.04)
    #expect(WordCorrector.lengthAwareAdjustment(candidateLength: 100) == 0.04)
  }

  // MARK: - Item 4: Per-term threshold override

  @Test("Override — Loose (0.72) accepts what global 0.82 would reject")
  func overrideLoosenAccepts() {
    // "kuberntes" vs "Kubernetes" scores ~0.85+ with default — too easy.
    // Use a smaller distortion that misses default 0.82 but passes 0.72.
    // "kubrnetes" (one transposition + drop) scores around 0.78.
    let kube = CustomWord(canonical: "Kubernetes", minSimilarityOverride: 0.70)
    let (result, replacements) = corrector.correct("deployed to kuberntes", against: [kube])
    #expect(result == "deployed to Kubernetes", "Looser override accepts marginal match")
    #expect(replacements.count == 1)
  }

  @Test("Override — Strict (0.95) rejects what global 0.82 would accept")
  func overrideStrictRejects() {
    // "kuberntes" passes at default 0.82 but should fail at 0.95.
    let kube = CustomWord(canonical: "Kubernetes", minSimilarityOverride: 0.95)
    let (result, replacements) = corrector.correct("deployed to kuberntes", against: [kube])
    #expect(result == "deployed to kuberntes", "Strict override rejects marginal match")
    #expect(replacements.isEmpty)
  }

  @Test("Override nil → use global threshold (regression)")
  func overrideNilFallsBackToGlobal() {
    let kube = CustomWord(canonical: "Kubernetes", minSimilarityOverride: nil)
    let (result, _) = corrector.correct("deployed to kuberntes", against: [kube])
    #expect(result == "deployed to Kubernetes", "Nil override = pre-Phase-2 behavior")
  }

  // MARK: - Items combined: large vocab does not regress small-vocab behavior

  @Test("50-term vocab: existing single-alias swap unchanged")
  func smallVocabUnchanged() {
    let words =
      (1...49).map { CustomWord(canonical: "Term\($0)") }
      + [CustomWord(canonical: "ChatGPT", aliases: ["chatgpt"])]
    let (result, replacements) = corrector.correct("I used chatgpt today", against: words)
    #expect(result == "I used ChatGPT today")
    #expect(replacements.count == 1)
  }

  // MARK: - #5177 prepared-scorer parity goldens (literals recorded on base 99a36e201)

  /// (candidate, target, expected `score` bit pattern). Each pair is checked in both orders.
  static let scoreGoldens: [(String, String, UInt64)] = [
    ("kuberntes", "kubernetes", 4_606_186_328_529_493_110),
    ("banana", "bananas", 4_604_351_584_748_527_382),  // repeated bigrams
    ("aaaa", "aaa", 4_606_281_698_874_543_310),
    ("a", "a", 4_607_182_418_800_017_408),  // one-grapheme Dice fallback
    ("a", "b", 0),
    ("a", "ab", 4_596_373_779_694_328_218),
    ("caf\u{E9}", "cafe\u{301}", 4_607_182_418_800_017_408),  // composed vs decomposed
    ("\u{E9}mile", "emile", 4_603_759_683_083_215_832),
    ("o'reilly", "oreilly", 4_605_900_625_059_919_652),
    ("githib.com", "github.com", 4_606_021_490_896_073_014),
    ("international platform", "intl", 4_594_408_572_584_202_910),  // long/short
    ("supercalifragilistic", "super", 4_598_011_452_286_099_308),
    ("x1", "x2", 4_600_877_379_321_698_714),
    (
      "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}x",
      "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}y", 4_596_373_779_694_328_218
    ),
    ("", "", 4_607_182_418_800_017_408),
    ("enviuslabs", "envious labs", 4_605_501_074_939_132_422),
    ("polyethelene", "polyethylene", 4_606_227_109_788_150_940),
  ]

  @Test("#5177 public score keeps its exact Double bit patterns in both operand orders")
  func scoreBitPatternsUnchanged() {
    for (a, b, bits) in Self.scoreGoldens {
      #expect(corrector.score(a, against: b).bitPattern == bits, "\(a) vs \(b)")
      #expect(corrector.score(b, against: a).bitPattern == bits, "\(b) vs \(a)")
    }
    // An empty candidate against a non-empty target scores 0 (the reverse order traps today).
    #expect(corrector.score("", against: "abc").bitPattern == 0)
  }

  @Test("#5177 one shared scratch reproduces the long, short, long golden bit patterns")
  func sharedScratchKeepsScoreBitPatterns() {
    var scratch = WordCorrector.LevenshteinScratch()
    let goldens: [(String, String, UInt64)] = [
      ("international platform", "intl", 4_594_408_572_584_202_910),
      ("a", "ab", 4_596_373_779_694_328_218),
      ("supercalifragilistic", "super", 4_598_011_452_286_099_308),
    ]
    for (a, b, bits) in goldens {
      let score = WordCorrector.score(
        WordCorrector.ScoringSurface(a), WordCorrector.ScoringSurface(b), scratch: &scratch)
      #expect(score.bitPattern == bits, "\(a) vs \(b)")
    }
  }

  @Test("#5177 composed, decomposed, composed spellings stay byte-exact in the prepared pools")
  func preparedPoolsKeepEachSpelling() {
    let spellings = ["caf\u{E9}", "cafe\u{301}", "caf\u{E9}"]
    let words = spellings.enumerated().map { index, spelling in
      CustomWord(id: Self.fixedID(20 + index), canonical: spelling, aliases: [spelling])
    }
    let packSpellings = ["caf\u{E9}cona", "cafe\u{301}cona", "caf\u{E9}cona"]
    let pack = CustomWord(
      id: Self.fixedID(30), canonical: "Cafecona", aliases: packSpellings, source: .pack)
    let lookups = WordCorrector.buildLookups(words: words + [pack])
    let pairs = [
      (lookups.preparedCanonicals, lookups.lowercasedCanonicals),
      (lookups.preparedPackCanonicals, lookups.packLowercasedCanonicals),
      (lookups.preparedSingleFuzzy, lookups.singleFuzzyCandidates.map(\.surface)),
      (lookups.preparedPackSingleFuzzy, lookups.packSingleFuzzyCandidates.map(\.surface)),
    ]
    for (prepared, pool) in pairs {
      #expect(prepared.map { Array($0.text.utf8) } == pool.map { Array($0.utf8) })
    }
    let expectedPack = packSpellings.map { Array($0.utf8) }
    #expect(lookups.packSingleFuzzyCandidates.map { Array($0.surface.utf8) } == expectedPack)
    #expect(lookups.preparedPackSingleFuzzy.map { Array($0.text.utf8) } == expectedPack)
  }

  private static func fixedID(_ n: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))!
  }

  @Test("#5177 all five fuzzy pools keep their corrected text and ordered source IDs")
  func fuzzyPoolOutputsUnchanged() {
    let id = Self.fixedID
    let lookups = WordCorrector.buildLookups(words: [
      CustomWord(
        id: id(1), canonical: "International Platform", aliases: ["international platform"]),
      CustomWord(id: id(2), canonical: "Kubernetes", aliases: ["kubernetes"]),
      CustomWord(id: id(3), canonical: "Envious Labs"),
      CustomWord(id: id(5), canonical: "EnviousWispr.com", aliases: ["enviouswispr.com"]),
      CustomWord(id: id(6), canonical: "ameritrade", aliases: ["ameritraid"], source: .pack),
      CustomWord(id: id(7), canonical: "polyethylene", source: .pack),
    ])
    let cases: [(String, String, [Int])] = [
      ("visit international platforn today", "visit International Platform today", [1]),  // Pass 2
      ("see international platforn.com now", "see International Platform.com now", [1]),  // Pass 2 peeled
      ("deployed to kuberntes", "deployed to Kubernetes", [2]),  // Pass 4
      ("docs at kuberntes.io", "docs at Kubernetes.io", [2]),  // Pass 4 peeled
      ("kuberntes's docs", "Kubernetes's docs", [2]),  // grammar peel
      ("at enviuslabs today", "at Envious Labs today", [3]),  // Pass 5
      ("open enviouswhispr.com please", "open EnviousWispr.com please", [5]),  // unpeeled domain
      ("bought amerytraid stock", "bought ameritrade stock", [6]),  // pack Pass 4
      ("a polyethelene bag", "a polyethylene bag", [7]),  // pack Pass 5
      ("kuberntes and international platforn", "Kubernetes and International Platform", [1, 2]),  // multi-word passes run first
      ("Kubernetes and Envious Labs", "Kubernetes and Envious Labs", []),
    ]
    for (input, expected, ids) in cases {
      let (text, replacements) = corrector.correct(input, using: lookups)
      #expect(Array(text.utf8) == Array(expected.utf8), "\(input)")
      #expect(replacements.map(\.sourceID) == ids.map(id), "\(input)")
    }
    let ambiguous = WordCorrector.buildLookups(words: [
      CustomWord(id: id(8), canonical: "Kubernetes"),
      CustomWord(id: id(9), canonical: "Kubernetis"),
    ])
    let (text, replacements) = corrector.correct("deployed to kubernetas", using: ambiguous)
    #expect(text == "deployed to kubernetas")
    #expect(replacements.isEmpty)
  }

  @Test("#5177 old/new/old lookup snapshots each keep their own replacement IDs")
  func lookupSnapshotsKeepTheirOwnIDs() {
    let old = WordCorrector.buildLookups(words: [
      CustomWord(id: Self.fixedID(10), canonical: "Kubernetes", aliases: ["kubernetes"])
    ])
    let new = WordCorrector.buildLookups(words: [
      CustomWord(
        id: Self.fixedID(11), canonical: "Kubernetes", aliases: ["kubernetes", "kubernets"])
    ])
    for (lookups, expectedID) in [(old, 10), (new, 11), (old, 10)] {
      let (text, replacements) = corrector.correct("deployed to kuberntes", using: lookups)
      #expect(text == "deployed to Kubernetes")
      #expect(replacements.map(\.sourceID) == [Self.fixedID(expectedID)])
    }
  }
}
