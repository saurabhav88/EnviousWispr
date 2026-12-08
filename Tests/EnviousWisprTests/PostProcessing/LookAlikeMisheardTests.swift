import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPostProcessing

/// #5281: two DIFFERENT misheard spellings of one word count as the same
/// mishearing only when they look and sound alike. Wrong here means a word the
/// user fixed twice ("Visparize", then "Vesperize" -> WisprEyes) is never
/// learned, or an everyday rewrite ("he", then "him" -> John) is.
/// Class: `.productOutcome`.
@Suite(.tags(.productOutcome)) struct LookAlikeMisheardTests {

  @Test("the founder's two garbles of WisprEyes look alike")
  func founderPairLooksAlike() {
    #expect(LookAlikeMisheard.isLookAlike("Visparize", "Vesperize"))
  }

  @Test("everyday words rewritten to one name do not look alike")
  func everydayRewritesDoNot() {
    for (a, b) in [("he", "him"), ("she", "her"), ("it", "that"), ("our", "my"), ("this", "that")] {
      #expect(!LookAlikeMisheard.isLookAlike(a, b), "\(a) / \(b)")
    }
  }

  @Test("the same word, empty, non-Latin or over-long sides are never look-alikes")
  func rejects() {
    #expect(!LookAlikeMisheard.isLookAlike("Visparize", "visparize"))
    #expect(!LookAlikeMisheard.isLookAlike("Visparize", "Vis-parize"))
    #expect(!LookAlikeMisheard.isLookAlike("", "Vesperize"))
    #expect(!LookAlikeMisheard.isLookAlike("...", "Vesperize"))
    #expect(!LookAlikeMisheard.isLookAlike("Суки", "Суке"))
    let long = String(repeating: "visparize ", count: 30)
    #expect(!LookAlikeMisheard.isLookAlike(long, long + "x"))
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
      #expect(!LookAlikeMisheard.isLookAlike(x, y), "\(x) / \(y)")
    }
    // At or above the short bar with a four-letter side: accepted.
    #expect(try score("Bret", "Brett") >= LookAlikeMisheard.shortBar)
    #expect(LookAlikeMisheard.isLookAlike("Bret", "Brett"))
  }
}

/// #5281 chunk 1 measurement: replays ordered two-fix histories from real
/// recogniser output through the real filter, shape guard and `LearnMemory`
/// lookup. Opt-in: runs only with `--real-boundary` and
/// `TEST_RUNNER_EW_5281_HISTORIES` naming the histories file; writes one
/// decision per history to `TEST_RUNNER_EW_5281_OUT`. Not a gate by itself:
/// the gate is computed from its output (plan §3 Chunk 1).
/// Class: `.harnessContract` (a measurement instrument; `.realBoundary` only gates when it runs).
@MainActor
@Suite(
  .tags(.harnessContract, .realBoundary), .realBoundaryRun,
  .enabled(if: ProcessInfo.processInfo.environment["EW_5281_HISTORIES"] != nil))
struct LookAlikeMisheardMeasurement {

  private struct Fix: Decodable {
    let pasted: String
    let edited: String
  }
  private struct History: Decodable {
    let id: String
    let target: String
    let first: Fix
    let second: Fix
  }

  /// The candidate run of `fix` whose corrected side is `target`, with the run.
  private static func candidate(_ fix: Fix, target: String)
    -> CorrectionCandidateFilter.Filtered?
  {
    let alignment = EditAlignment.align(pasted: fix.pasted, edited: fix.edited)
    guard !alignment.limitExceeded else { return nil }
    let filtered = CorrectionCandidateFilter.filter(
      runs: alignment.runs, inputs: .init(userWords: [], packTerms: []))
    return filtered.first {
      guard case .candidate = $0.disposition else { return false }
      return target == "control"
        || CorrectionPairKey.normalise($0.run.coreReplacement) == target
    }
  }

  @Test("replay every history and record its decision")
  func replay() async throws {
    let env = ProcessInfo.processInfo.environment
    let input = URL(fileURLWithPath: try #require(env["EW_5281_HISTORIES"]))
    let output = URL(fileURLWithPath: try #require(env["EW_5281_OUT"]))
    let decoder = JSONDecoder()
    let histories = try String(contentsOf: input, encoding: .utf8)
      .split(separator: "\n").map { try decoder.decode(History.self, from: Data($0.utf8)) }
    #expect(histories.count > 0)
    var lines: [String] = []
    var scratch = WordCorrector.LevenshteinScratch()
    for h in histories {
      var row: [String: Any] = ["id": h.id]
      defer {
        if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
          lines.append(String(decoding: data, as: UTF8.self))
        }
      }
      guard let first = Self.candidate(h.first, target: h.target) else {
        row["status"] = "first_not_candidate"
        continue
      }
      let target = CorrectionPairKey.normalise(first.run.coreReplacement)
      guard let second = Self.candidate(h.second, target: h.target == "control" ? target : h.target)
      else {
        row["status"] = "second_not_candidate"
        continue
      }
      guard
        RepeatShapeGuard.passes(
          corrected: second.run.coreReplacement, startToken: second.run.originalRange.lowerBound,
          pasted: h.second.pasted)
      else {
        row["status"] = "shape_fail"
        continue
      }
      if second.pairKey == first.pairKey {
        row["status"] = "exact_repeat"
        continue
      }
      guard let a = LookAlikeMisheard.Prepared(first.run.coreOriginal),
        let b = LookAlikeMisheard.Prepared(second.run.coreOriginal),
        let score = LookAlikeMisheard.score(a, b, scratch: &scratch)
      else {
        row["status"] = "unscorable"
        continue
      }
      row["status"] = "eligible"
      row["score"] = score
      row["short"] =
        a.normalised.count <= LookAlikeMisheard.shortLength
        || b.normalised.count <= LookAlikeMisheard.shortLength
      // The real lookup, with the current bars, on a real memory.
      let dir = TestTemporaryDirectory.url
        .appendingPathComponent("EnviousWispr-5281-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      let memory = LearnMemory(fileURL: dir.appendingPathComponent(LearnMemory.fileName))
      _ = await memory.admitJudgeRefusal(first.pairKey).result()
      _ = await memory.admitRefresh().result()
      let baseline = try #require(memory.witnessBaseline())
      row["shortcut"] =
        memory.lookAlikeWitness(
          original: second.run.coreOriginal, corrected: second.run.coreReplacement,
          baseline: baseline) != nil
      // Decision 5: the first fix blocked by two Undos, with no judge refusal.
      let blocked = LearnMemory(
        fileURL: dir.appendingPathComponent("blocked-" + LearnMemory.fileName))
      _ = await blocked.admitUndo(first.pairKey).result()
      _ = await blocked.admitUndo(first.pairKey).result()
      _ = await blocked.admitRefresh().result()
      let seed = blocked.snapshot.pairs[first.pairKey]
      row["blocked_seed_ok"] = seed?.blocked == true && seed?.judgeRefusals == 0
      let blockedBaseline = try #require(blocked.witnessBaseline())
      row["shortcut_blocked_seed"] =
        blocked.lookAlikeWitness(
          original: second.run.coreOriginal, corrected: second.run.coreReplacement,
          baseline: blockedBaseline) != nil
    }
    try (lines.joined(separator: "\n") + "\n").write(to: output, atomically: true, encoding: .utf8)
  }
}

/// #5281 chunk 1 criterion (c): the worst-case cost of look-alike lookups on
/// the edit path. Fills a real memory to both caps (2,000 unblocked + 10,000
/// blocked fixes), every one fixed to the SAME word, then times the bucket
/// rebuild after one new fix and the first-load rebuild (both reported: they
/// run on the memory's disk worker, founder decision 8) and one settle's worst
/// case (every detection check a paste allows, each with both save re-checks,
/// gated on the slowest run), each a miss on words of the maximum length that
/// inspects the whole comparison budget. A Dev diagnostic:
/// the Release receipt is the run folder's `timing-release-lookups.txt` (lookups=6 rows). Opt-in: runs only with
/// `--real-boundary` and `TEST_RUNNER_EW_5281_TIMING` naming the receipt file.
/// Class: `.productOutcome` (a slow lookup is a slow paste-edit path).
@MainActor
@Suite(
  .tags(.productOutcome, .realBoundary), .realBoundaryRun,
  .enabled(if: ProcessInfo.processInfo.environment["EW_5281_TIMING"] != nil))
struct LookAlikeWitnessTiming {

  /// A distinct misheard word of the maximum comparable length for `index`: a unique
  /// nine-letter head and a varied tail.
  private static func garble(_ index: Int) -> String {
    var value = index
    var letters: [Character] = ["q"]
    for _ in 0..<8 {
      letters.append(Character(UnicodeScalar(UInt8(ascii: "a") + UInt8(value % 26))))
      value /= 26
    }
    var i = 0
    while letters.count < LookAlikeMisheard.maxLength {
      letters.append(Character(UnicodeScalar(UInt8(ascii: "a") + UInt8((index + i * 7) % 26))))
      i += 1
    }
    return String(letters)
  }

  @Test("12,000 fixes to one word stay inside the edit-path budget")
  func worstCase() async throws {
    let receipt = URL(
      fileURLWithPath: try #require(ProcessInfo.processInfo.environment["EW_5281_TIMING"]))
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("EnviousWispr-5281-timing-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent(LearnMemory.fileName)

    let seen = Date()
    var pairs: [String: LearnMemory.Entry] = [:]
    let total = LearnMemory.unblockedCap + LearnMemory.blockedCap
    for index in 0..<total {
      pairs[CorrectionPairKey.make(original: Self.garble(index), corrected: "WisprEyes")] =
        LearnMemory.Entry(
          judgeRefusals: 1, userNos: index < LearnMemory.blockedCap ? 2 : 0,
          blocked: index < LearnMemory.blockedCap, lastSeen: seen, display: nil)
    }
    #expect(pairs.count == total)
    let body: [String: Any] = [
      "version": LearnMemory.currentVersion,
      "pairs": try JSONSerialization.jsonObject(
        with: LearnMemory.encoder().encode(pairs)),
      "fileID": UUID().uuidString,
    ]
    try JSONSerialization.data(withJSONObject: body).write(to: file)

    let memory = LearnMemory(fileURL: file)
    _ = await memory.admitRefresh().result()
    #expect(memory.snapshot.pairs.count == total)
    let baseline = try #require(memory.witnessBaseline())
    #expect(
      baseline.buckets[CorrectionPairKey.normalise("WisprEyes")]?.count
        == LearnMemory.lookAlikeComparisonBudget)

    let clock = ContinuousClock()
    var colds: [Duration] = []
    var rebuilds: [Duration] = []
    var settles: [Duration] = []
    var warm: [String: LearnMemory.WitnessParse] = [:]
    // Every detection check a paste allows, each followed by both save re-checks.
    let lookups = ObservedCorrectionWatcher.maxLookAlikeLookupsPerPaste * 3
    let query = String(Self.garble(999_999).reversed())
    #expect(LookAlikeMisheard.Prepared(query) != nil, "the query is comparable at full length")
    _ = LearnMemory.buckets(pairs, parsed: &warm)
    for round in 0..<15 {
      colds.append(
        clock.measure {
          var empty: [String: LearnMemory.WitnessParse] = [:]
          _ = LearnMemory.buckets(pairs, parsed: &empty)
        })
      // One publication: one new fix added to a full store.
      var next = pairs
      next[CorrectionPairKey.make(original: "Vesperize\(round)", corrected: "WisprEyes")] =
        LearnMemory.Entry(judgeRefusals: 1, userNos: 0, blocked: false, lastSeen: seen, display: nil)
      rebuilds.append(clock.measure { _ = LearnMemory.buckets(next, parsed: &warm) })
      settles.append(
        clock.measure {
          for _ in 0..<lookups {
            let hit = memory.lookAlikeWitness(
              original: query, corrected: "WisprEyes", baseline: baseline)
            precondition(hit == nil)
          }
        })
    }
    func ms(_ d: Duration) -> Double {
      Double(d.components.seconds) * 1_000 + Double(d.components.attoseconds) / 1e15
    }
    let cold = colds.map(ms).sorted()
    let rebuild = rebuilds.map(ms).sorted()
    let settle = settles.map(ms).sorted()
    let line =
      "entries=\(total) lookups=\(lookups) length=\(query.count) budget=\(LearnMemory.lookAlikeComparisonBudget) "
      + "first_load_rebuild_ms median=\(cold[7]) max=\(cold.last!) "
      + "rebuild_ms median=\(rebuild[7]) max=\(rebuild.last!) "
      + "settle_ms median=\(settle[7]) max=\(settle.last!)\n"
    try line.write(to: receipt, atomically: true, encoding: .utf8)
    // Founder decision 8: the settle limit is gated on the slowest run in an optimised build
    // (Release receipt: six 40-character lookups, max 1.03 ms on the M5 Max). A Debug build is
    // unoptimised (about 37 ms here), so it only reports. The rebuild runs on the memory's disk
    // worker and is reported, not gated.
    #if !DEBUG
      #expect(settle.last! <= 2)
    #endif
  }
}
