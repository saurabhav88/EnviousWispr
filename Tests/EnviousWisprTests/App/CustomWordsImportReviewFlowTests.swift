import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// Review & Merge workflow tests (#1669, epic #1619 PR-F2c).
///
/// The v1 contract under test: only a genuinely new word can be added, every
/// match classification is Skip-only, the compare engine is always called with
/// fuzzy matching disabled, and a confirmed plan contains additions only.
///
/// All asynchrony is driven by explicit signals — a gate the test opens and a
/// spy the test reads — never by wall-clock sleeps.
@MainActor
@Suite("CustomWordsImportReviewFlow")
struct CustomWordsImportReviewFlowTests {
  typealias Model = CustomWordsImportFlowModel
  typealias Row = CustomWordsImportReviewRow

  // MARK: - Fakes

  /// Records what the flow asked for and returns what the test scripted.
  ///
  /// `@MainActor`-isolated rather than `@unchecked Sendable` (code review r3).
  /// The compare dependency is a nonisolated `@Sendable async` closure, so it
  /// runs on the generic executor while `settle` reads this spy on the
  /// MainActor — an unsynchronized cross-executor race that `@unchecked` would
  /// only have hidden from the compiler. The closure hops to the MainActor for
  /// every touch instead, which is also what this project's
  /// no-new-unchecked-sendable rule requires.
  @MainActor
  final class CompareSpy {
    var policies: [CustomWordsImportFuzzyPolicy] = []
    var existingSeen: [[CustomWord]] = []
    var results: [[CustomWordsImportComparison]] = []
    var callCount = 0
    /// Incremented after the gated call resumes and returns its result, so a
    /// cancellation test can prove the late completion really happened rather
    /// than passing because the work never ran at all.
    var completedCalls = 0
    /// When set, the compare call suspends until the test opens this gate.
    var gate: AsyncStream<Void>.Continuation?
    var gateStream: AsyncStream<Void>?

    func nextResult() -> [CustomWordsImportComparison] {
      defer { callCount += 1 }
      guard callCount < results.count else { return results.last ?? [] }
      return results[callCount]
    }
  }

  struct StubSource: CustomWordsImportSource {
    let candidates: [CustomWordsImportCandidate]
    var enrichmentEligible = true
    func loadRawCandidates() async throws -> CustomWordsImportBatch {
      CustomWordsImportBatch(
        sourceID: "test", sourceDisplayName: "Test", candidates: candidates,
        enrichmentEligible: enrichmentEligible)
    }
  }

  /// `@MainActor`-isolated: the commit dependency is already a `@MainActor`
  /// closure, so no hop is needed and no unchecked conformance is warranted.
  @MainActor
  final class CommitSpy {
    var plans: [CustomWordsImportCommitPlan] = []
    var outcomes: [CustomWordsCoordinator.CustomWordsImportCommitOutcome] = []
    var callCount = 0

    func record(_ plan: CustomWordsImportCommitPlan)
      -> CustomWordsCoordinator.CustomWordsImportCommitOutcome
    {
      plans.append(plan)
      defer { callCount += 1 }
      guard callCount < outcomes.count else {
        return outcomes.last ?? .failed(message: "unscripted commit")
      }
      return outcomes[callCount]
    }
  }

  /// #2951: records every commit report the flow hands out. `@MainActor`
  /// because the report dependency is a `@MainActor` closure.
  @MainActor
  final class ReportSpy {
    var reports: [CustomWordsImportReport] = []
  }

  // MARK: - Builders

  static func candidate(_ canonical: String) -> CustomWordsImportCandidate {
    CustomWordsImportCandidate(canonical: canonical)
  }

  static func comparison(
    _ canonical: String,
    _ classification: CustomWordsImportClassification,
    collisions: [CustomWordsImportAliasCollision] = []
  ) -> CustomWordsImportComparison {
    CustomWordsImportComparison(
      candidate: candidate(canonical),
      classification: classification,
      collidingAliases: collisions
    )
  }

  static func makeModel(
    existing: [CustomWord] = [],
    compare: CompareSpy,
    commit: CommitSpy,
    report: ReportSpy = ReportSpy()
  ) -> Model {
    Model(
      dependencies: .init(
        existingWords: { existing },
        commit: { commit.record($0) },
        compare: { _, seen, policy in
          // Every spy touch hops to the MainActor; the gate wait deliberately
          // happens outside it so the test can hold the call mid-flight
          // without blocking the actor it needs to make assertions on.
          let stream = await MainActor.run { () -> AsyncStream<Void>? in
            compare.policies.append(policy)
            compare.existingSeen.append(seen)
            return compare.gateStream
          }
          if let stream {
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
          }
          return await MainActor.run { () -> [CustomWordsImportComparison] in
            let result = compare.nextResult()
            compare.completedCalls += 1
            return result
          }
        },
        report: { report.reports.append($0) }
      )
    )
  }

  /// Drive a source to the review screen. Returns once the flow settles.
  static func runToReview(
    _ model: Model, candidates: [CustomWordsImportCandidate], enrichmentEligible: Bool = true
  ) async {
    model.select(.paste)
    model.begin(
      with: StubSource(candidates: candidates, enrichmentEligible: enrichmentEligible))
    await Self.settle(model, waitingFor: "the review or result screen") {
      $0.step == .review || $0.step.isResult
    }
  }

  /// Signal-based settle: yield until the model reaches the state the caller
  /// is waiting for. No clock is involved, so a slow CI host cannot flake it.
  ///
  /// Giving up is a FAILURE, never a quiet return (code review r2). A helper
  /// that times out silently turns "the flow never got there" into a pass —
  /// the cancellation test in particular would then cancel before the compare
  /// call started and still go green without ever exercising mid-flight
  /// cancellation.
  static func settle(
    _ model: Model,
    waitingFor label: String,
    until condition: (Model) -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    for _ in 0..<1000 {
      if condition(model) { return }
      await Task.yield()
    }
    Issue.record(
      "Timed out waiting for \(label); the model never reached that state.",
      sourceLocation: sourceLocation
    )
  }

  // MARK: - Decision gating

  @Test("a new word offers Add and Skip, and defaults to Add")
  func newClassificationOffersAddAndSkipAndDefaultsToAdd() {
    #expect(Row.allowedDecisions(for: .new) == [.add, .skip])
    #expect(Row.defaultDecision(for: .new) == .add)
  }

  @Test("an exact match is Skip-only and defaults to Skip")
  func exactClassificationOffersOnlySkip() {
    let existing = CustomWord(canonical: "GitHub")
    #expect(Row.allowedDecisions(for: .exact(existing: existing)) == [.skip])
    #expect(Row.defaultDecision(for: .exact(existing: existing)) == .skip)
  }

  @Test("a variant match is Skip-only and defaults to Skip")
  func variantClassificationOffersOnlySkip() {
    let existing = CustomWord(canonical: "GitHub", aliases: ["github"])
    let classification = CustomWordsImportClassification.variant(
      existing: existing, matchedAlias: "github")
    #expect(Row.allowedDecisions(for: classification) == [.skip])
    #expect(Row.defaultDecision(for: classification) == .skip)
  }

  @Test("an ambiguous match is Skip-only and defaults to Skip")
  func ambiguousClassificationOffersOnlySkip() {
    let classification = CustomWordsImportClassification.ambiguous(matches: [
      CustomWordsImportAmbiguousMatch(existing: CustomWord(canonical: "Anand"), kind: .exact),
      CustomWordsImportAmbiguousMatch(existing: CustomWord(canonical: "Ananda"), kind: .exact),
    ])
    #expect(Row.allowedDecisions(for: classification) == [.skip])
    #expect(Row.defaultDecision(for: classification) == .skip)
  }

  @Test("a fuzzy match is handled as Skip-only even though v1 never produces one")
  func fuzzyClassificationOffersOnlySkipEvenThoughV1NeverProducesIt() {
    // Exhaustiveness freeze: v1 disables fuzzy matching, but the row type must
    // still handle the case rather than trap, so a future caller that arms the
    // policy cannot produce an unhandled row.
    let classification = CustomWordsImportClassification.fuzzy(
      existing: CustomWord(canonical: "Anand"), distance: 1)
    #expect(Row.allowedDecisions(for: classification) == [.skip])
    #expect(Row.defaultDecision(for: classification) == .skip)
  }

  @Test("a decision persistence would refuse is never accepted onto a row")
  func setDecisionRejectsADisallowedDecision() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [
      [Self.comparison("GitHub", .exact(existing: CustomWord(canonical: "GitHub")))]
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("GitHub")])

    let rowID = try! #require(model.rows.first).id
    model.setDecision(.add, forRow: rowID)

    #expect(model.rows[0].decision == .skip)
    #expect(model.approvedRows.isEmpty)
  }

  // MARK: - Fuzzy is off

  @Test("the flow always compares with the fuzzy policy disabled")
  func flowPassesDisabledFuzzyPolicyToTheCompareEngine() async {
    // Founder decision 2026-07-18, frozen here against silent re-arming: with
    // Replace gone a similarity match can only withhold Add, so a false
    // positive would refuse a legitimately different word with no recourse.
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [[Self.comparison("Ananda", .new)]]
    let model = Self.makeModel(
      existing: [CustomWord(canonical: "Anand")], compare: compare, commit: commit)

    await Self.runToReview(model, candidates: [Self.candidate("Ananda")])

    #expect(compare.policies == [.disabled])
  }

  // MARK: - Commit shape

  @Test("confirm builds an additions-only plan with no replacements")
  func confirmBuildsAdditionsOnlyPlanWithNoReplacements() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let existingWord = CustomWord(canonical: "GitHub")
    compare.results = [
      [
        Self.comparison("Kubernetes", .new),
        Self.comparison("GitHub", .exact(existing: existingWord)),
      ]
    ]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(existing: [existingWord], compare: compare, commit: commit)
    await Self.runToReview(
      model, candidates: [Self.candidate("Kubernetes"), Self.candidate("GitHub")])

    model.confirm()

    await model.awaitCommitForTesting()

    let plan = try! #require(commit.plans.first)
    #expect(plan.replacements.isEmpty)
    #expect(plan.additions.map(\.canonical) == ["Kubernetes"])
    #expect(model.step == .result(.completed(added: 1, replaced: 0)))
  }

  @Test("confirm's plan carries the loaded batch's enrichmentEligible (#1701 Chunk 2)")
  func confirmPlanCarriesBatchEnrichmentEligible() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [[Self.comparison("Kubernetes", .new)]]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(
      model, candidates: [Self.candidate("Kubernetes")], enrichmentEligible: false)

    model.confirm()

    await model.awaitCommitForTesting()

    #expect(try! #require(commit.plans.first).enrichmentEligible == false)
  }

  @Test("a second, unrelated load never inherits an earlier batch's eligibility")
  func secondLoadReflectsOnlyItsOwnBatchEligibility() async {
    // #1701 Chunk 2: an ineligible batch's flag must never leak into a
    // SUBSEQUENT, unrelated load in the same still-open sheet.
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [[Self.comparison("Kubernetes", .new)], [Self.comparison("Qualtrics", .new)]]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(
      model, candidates: [Self.candidate("Kubernetes")], enrichmentEligible: false)

    // Second, unrelated load — the eligible default this time.
    await Self.runToReview(model, candidates: [Self.candidate("Qualtrics")])
    model.confirm()
    await model.awaitCommitForTesting()

    #expect(try! #require(commit.plans.first).enrichmentEligible == true)
  }

  @Test("confirm when every word is already owned writes nothing and says so")
  func confirmWithEveryWordAlreadyOwnedWritesNothing() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [
      [Self.comparison("GitHub", .exact(existing: CustomWord(canonical: "GitHub")))]
    ]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(addedIDs: [], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("GitHub")])

    model.confirm()

    await model.awaitCommitForTesting()

    // An empty plan, sent only so the stale check runs; it writes nothing.
    #expect(commit.plans.count == 1)
    #expect(commit.plans.first?.isEmpty == true)
    // Nothing could be added, so the person skipped nothing (#5201).
    #expect(model.step == .result(.alreadyHaveAll))
  }

  @Test("when every word is already owned but the list changed, Review is rebuilt")
  func everyWordAlreadyOwnedButListChangedRebuildsReview() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    // Review matched GitHub; meanwhile it was removed (e.g. Undo of a learned
    // word), so the empty plan fails the stale check and GitHub is new again.
    compare.results = [
      [Self.comparison("GitHub", .exact(existing: CustomWord(canonical: "GitHub")))],
      [Self.comparison("GitHub", .new)],
    ]
    commit.outcomes = [.stale]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("GitHub")])

    model.confirm()

    await model.awaitCommitForTesting()
    await Self.settle(model, waitingFor: "the rebuilt review screen") { $0.step == .review }

    #expect(model.step == .review)
    #expect(model.rows.first?.isAddable == true)
    #expect(model.staleNotice != nil)
  }

  @Test("confirm with a new word set to Skip writes nothing and says it was skipped")
  func confirmWithNewWordSkippedWritesNothing() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [
      [
        Self.comparison("GitHub", .exact(existing: CustomWord(canonical: "GitHub"))),
        Self.comparison("Kubernetes", .new),
      ]
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(
      model, candidates: [Self.candidate("GitHub"), Self.candidate("Kubernetes")])
    let newRow = try! #require(model.rows.first { $0.canonical == "Kubernetes" })
    model.setDecision(.skip, forRow: newRow.id)

    model.confirm()

    await model.awaitCommitForTesting()

    #expect(commit.plans.isEmpty)
    #expect(model.step == .result(.nothingApproved))
  }

  @Test("a second confirm while committing is ignored")
  func secondConfirmWhileCommittingIsIgnored() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [[Self.comparison("Kubernetes", .new)]]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])

    model.confirm()
    model.confirm()
    await model.awaitCommitForTesting()

    #expect(commit.plans.count == 1)
  }

  // MARK: - Staleness

  @Test("a stale commit re-compares against the current list and resets decisions")
  func staleCommitRecomparesAndResetsDecisions() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let nowExisting = CustomWord(canonical: "Kubernetes")
    // First run: the word is new. After the stale rejection the library has
    // gained it, so the rebuild must classify it as an existing match.
    compare.results = [
      [Self.comparison("Kubernetes", .new)],
      [Self.comparison("Kubernetes", .exact(existing: nowExisting))],
    ]
    commit.outcomes = [.stale]
    let model = Self.makeModel(
      existing: [nowExisting], compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])
    #expect(model.rows[0].decision == .add)

    model.confirm()

    await model.awaitCommitForTesting()
    await Self.settle(model, waitingFor: "the rebuilt review screen") { $0.step == .review }

    #expect(model.rows.count == 1)
    #expect(model.rows[0].decision == .skip, "the rebuilt row must not inherit the old Add")
    #expect(model.approvedRows.isEmpty)
    #expect(model.staleNotice != nil)
    #expect(compare.callCount == 2)
  }

  // MARK: - Commit report (#2951)

  /// The report carries the batch's source id, the candidate count the review
  /// was built from, and the count the commit wrote. Two candidates, one
  /// already present, one added: found 2, imported 1, skipped 1. The receipt's
  /// `addedIDs` is the imported count, never the approved-row count, so a
  /// commit that wrote fewer than approved reports what actually landed.
  @Test("a landed commit reports the source, the found count and the imported count once")
  func landedCommitReportsOnce() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let report = ReportSpy()
    let existingWord = CustomWord(canonical: "GitHub")
    compare.results = [
      [
        Self.comparison("Kubernetes", .new),
        Self.comparison("GitHub", .exact(existing: existingWord)),
      ]
    ]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: []))
    ]
    let model = Self.makeModel(
      existing: [existingWord], compare: compare, commit: commit, report: report)
    await Self.runToReview(
      model, candidates: [Self.candidate("Kubernetes"), Self.candidate("GitHub")])

    model.confirm()

    await model.awaitCommitForTesting()

    #expect(
      report.reports == [CustomWordsImportReport(sourceID: "test", found: 2, imported: 1)])
    #expect(report.reports.first?.skipped == 1)
  }

  /// `.stale` wrote nothing, so it reports nothing; the recompare returns to
  /// Review and the commit that then lands reports exactly once, still under
  /// the original batch's source and candidate count.
  @Test("a stale commit reports nothing; the commit that lands after it reports once")
  func staleThenLandedReportsOnce() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let report = ReportSpy()
    compare.results = [
      [Self.comparison("Kubernetes", .new)],
      [Self.comparison("Kubernetes", .new)],
    ]
    commit.outcomes = [
      .stale,
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()], replacedIDs: [], droppedAliasCollisions: [])),
    ]
    let model = Self.makeModel(compare: compare, commit: commit, report: report)
    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])

    model.confirm()

    await model.awaitCommitForTesting()
    await Self.settle(model, waitingFor: "the rebuilt review screen") { $0.step == .review }
    #expect(report.reports.isEmpty, "a stale commit wrote nothing and must not report")

    model.setDecision(.add, forRow: model.rows[0].id)
    model.confirm()
    await model.awaitCommitForTesting()

    #expect(
      report.reports == [CustomWordsImportReport(sourceID: "test", found: 1, imported: 1)])
    #expect(model.step == .result(.completed(added: 1, replaced: 0)))
  }

  /// `cancel()` resets the batch metadata; the review it abandons must not be
  /// committable afterwards, or a confirm would write under reset eligibility
  /// and report an empty source. The sheet dismisses on cancel, so this is the
  /// model-level guarantee behind that, not a path the UI drives.
  @Test("confirm after cancel commits nothing and reports nothing")
  func confirmAfterCancelCommitsNothing() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let report = ReportSpy()
    compare.results = [[Self.comparison("Kubernetes", .new)]]
    let model = Self.makeModel(compare: compare, commit: commit, report: report)
    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])
    #expect(model.approvedRows.count == 1)

    model.cancel()
    model.confirm()
    await model.awaitCommitForTesting()

    #expect(commit.plans.isEmpty)
    #expect(report.reports.isEmpty)
    // An empty Review is not "you already have all of these" (#5201).
    #expect(model.step != .result(.alreadyHaveAll))
  }

  @Test("a failed commit and an all-skipped review report nothing")
  func failedAndNothingApprovedReportNothing() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let report = ReportSpy()
    compare.results = [
      [Self.comparison("Kubernetes", .new)],
      [Self.comparison("GitHub", .exact(existing: CustomWord(canonical: "GitHub")))],
    ]
    commit.outcomes = [
      .failed(message: "disk full"),
      .committed(
        CustomWordsImportCommitReceipt(addedIDs: [], replacedIDs: [], droppedAliasCollisions: [])),
    ]
    let model = Self.makeModel(compare: compare, commit: commit, report: report)

    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])
    model.confirm()
    await model.awaitCommitForTesting()
    #expect(model.step == .result(.failed(message: "disk full")))

    // A second import opens a fresh model, as the sheet does; the reporter is shared.
    let second = Self.makeModel(compare: compare, commit: commit, report: report)
    await Self.runToReview(second, candidates: [Self.candidate("GitHub")])
    second.confirm()
    await second.awaitCommitForTesting()
    #expect(second.step == .result(.alreadyHaveAll))

    #expect(report.reports.isEmpty)
  }

  // MARK: - Cancellation

  @Test("dismissing during comparison discards the late completion")
  func dismissDuringComparisonIgnoresLateCompletion() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    compare.gateStream = stream
    compare.gate = continuation
    compare.results = [[Self.comparison("Kubernetes", .new)]]
    let model = Self.makeModel(compare: compare, commit: commit)

    model.select(.paste)
    model.begin(with: StubSource(candidates: [Self.candidate("Kubernetes")]))
    // Wait for the flow to actually reach the gated compare call, so the
    // cancellation lands mid-flight rather than before the work started.
    await Self.settle(model, waitingFor: "the compare call to start") { _ in
      compare.policies.isEmpty == false
    }

    model.cancel()
    continuation.yield()
    continuation.finish()
    // Wait for the gated call to actually finish. Without this the assertions
    // below could pass because the work never ran, which is indistinguishable
    // from working cancellation and would make this test worthless.
    await Self.settle(model, waitingFor: "the gated compare call to finish") { _ in
      compare.completedCalls == 1
    }
    // Then give the completed task every chance to publish; it must not.
    for _ in 0..<50 { await Task.yield() }

    #expect(compare.completedCalls == 1, "the late completion must really have happened")
    #expect(model.rows.isEmpty, "a cancelled run must never publish review rows")
    #expect(model.step != .review)
  }

  // MARK: - Disclosure

  @Test("a row whose aliases collide shows the note naming the owner")
  func rowWithCollidingAliasesShowsNote() {
    let owner = CustomWord(canonical: "Anika", aliases: ["annie"])
    let rows = Row.rows(
      from: [
        Self.comparison(
          "Zed", .new,
          collisions: [CustomWordsImportAliasCollision(alias: "Annie", heldBy: owner.id)])
      ],
      existingWords: [owner]
    )

    let note = try! #require(rows[0].collisionNote)
    #expect(note.contains("Annie"))
    #expect(note.contains("Anika"))
    // Conditional by design: whether the alias actually lands depends on which
    // rows are approved, and the commit receipt reports what was really
    // dropped. Asserting the wording freezes that honesty (code review r1).
    #expect(note.contains("may not be added"))
    // Informational only: it must not change what the user may do.
    #expect(rows[0].allowedDecisions == [.add, .skip])
    #expect(rows[0].decision == .add)
  }

  @Test("a word the user already has shows no spelling note, even when its spellings collide")
  func alreadyOwnedRowHidesCollisionNote() {
    // Re-importing your own export: the file's spellings belong to the word
    // you already have. The row is Skip-only and adds nothing, so a note
    // about its spellings would warn about a change that cannot happen (#5201).
    let owned = CustomWord(canonical: "anand", aliases: ["anan", "annand", "aanand"])
    let collisions = owned.aliases.map {
      CustomWordsImportAliasCollision(alias: $0, heldBy: owned.id)
    }
    let other = CustomWord(canonical: "Anika", aliases: ["annie"])
    let rows = Row.rows(
      from: [
        Self.comparison("anand", .exact(existing: owned), collisions: collisions),
        Self.comparison(
          "Anikah", .variant(existing: other, matchedAlias: "annie"),
          collisions: [CustomWordsImportAliasCollision(alias: "annie", heldBy: other.id)]),
      ],
      existingWords: [owned, other]
    )

    #expect(rows[0].matchSummary == "You already have anand.")
    #expect(rows[0].collisionNote == nil)
    #expect(rows[1].collisionNote == nil)
  }

  @Test("a row with no collision has no note")
  func rowWithoutCollisionHasNoNote() {
    let rows = Row.rows(from: [Self.comparison("Zed", .new)], existingWords: [])
    #expect(rows[0].collisionNote == nil)
  }

  @Test("the result screen surfaces the dropped-collision count")
  func resultScreenSurfacesDroppedAliasCollisionCount() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    compare.results = [[Self.comparison("Kubernetes", .new)]]
    commit.outcomes = [
      .committed(
        CustomWordsImportCommitReceipt(
          addedIDs: [UUID()],
          replacedIDs: [],
          droppedAliasCollisions: [
            CustomWordsImportAliasCollision(alias: "k8s", heldBy: UUID())
          ]))
    ]
    let model = Self.makeModel(compare: compare, commit: commit)
    await Self.runToReview(model, candidates: [Self.candidate("Kubernetes")])

    model.confirm()

    await model.awaitCommitForTesting()

    #expect(model.droppedAliasCollisionCount == 1)
    #expect(
      CustomWordsImportResultCopy.droppedCollisionMessage(count: 1).contains("1 alternate"))
  }

  @Test("the result copy omits the replaced count when nothing was replaced")
  func resultScreenOmitsReplacedCountWhenZero() {
    let v1 = CustomWordsImportResultCopy.message(for: .completed(added: 3, replaced: 0))
    #expect(v1 == "Added 3 words. Your words are ready to use.")
    #expect(!v1.contains("Replaced"))

    // A later flow (backup restore) can replace, and then it is reported.
    let later = CustomWordsImportResultCopy.message(for: .completed(added: 1, replaced: 2))
    #expect(later.contains("Replaced 2"))
  }

  @Test("an all-excluded source is told apart from an empty one, with its count")
  func nothingCompatibleCopyNamesWhatWasRefused() {
    // "No words were found" is a false statement to a Juno user whose 401
    // entries were all built-in seeds, so the two outcomes read differently.
    let empty = CustomWordsImportResultCopy.message(for: .nothingFound)
    #expect(empty == "No words were found, and nothing was changed.")

    let refused = CustomWordsImportResultCopy.message(for: .nothingCompatible(found: 401))
    #expect(refused == "Found 401 entries, but none were compatible. Nothing was changed.")
    #expect(refused != empty)

    // Singular, because "Found 1 entries" reads as a bug to the person seeing it.
    #expect(
      CustomWordsImportResultCopy.message(for: .nothingCompatible(found: 1))
        == "Found 1 entry, but none were compatible. Nothing was changed.")
  }

  @Test("finding no candidates and approving none are different outcomes")
  func nothingFoundAndNothingApprovedAreDistinct() async {
    let compare = CompareSpy()
    let commit = CommitSpy()
    let model = Self.makeModel(compare: compare, commit: commit)

    model.select(.paste)
    model.begin(with: StubSource(candidates: []))
    await Self.settle(model, waitingFor: "a terminal result") { $0.step.isResult }

    #expect(model.step == .result(.nothingFound))
    #expect(compare.callCount == 0, "an empty batch must not reach the compare engine")
  }
}

extension CustomWordsImportFlowModel.Step {
  fileprivate var isResult: Bool {
    if case .result = self { return true }
    return false
  }
}
