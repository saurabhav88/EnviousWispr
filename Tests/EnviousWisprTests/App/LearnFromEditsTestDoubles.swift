import EnviousWisprCore
import EnviousWisprServices
import Foundation

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport
@testable import EnviousWisprLLM
@testable import EnviousWisprPostProcessing

// MARK: - Test doubles shared by the watcher, wiring and composition suites (#996)

extension LearnMemory {
  /// A learning memory on its own empty temporary file (#3975), never the
  /// live Application Support store.
  @MainActor
  static func forTests() -> LearnMemory {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-learn-memory-\(UUID().uuidString)", isDirectory: true)
    return LearnMemory(fileURL: dir.appendingPathComponent(LearnMemory.fileName))
  }

  // The memory has one ordered path (#4930 phase 6); tests ask through it and wait for the
  // receipt, which completes after the memory published.
  @discardableResult
  func recordJudgeRefusal(_ key: String) async -> LearnMemoryMutation<Bool> {
    await admitJudgeRefusal(key).result()
  }
  @discardableResult
  func recordUndo(_ key: String, display: (heard: String, fixed: String)? = nil) async
    -> LearnMemoryMutation<LearnUserNoResult>
  {
    await admitUndo(key, display: display).result()
  }
  @discardableResult
  func removeBlocked(_ key: String) async -> LearnMemoryMutation<UnblockToken?> {
    await admitRemoveBlocked(key).result()
  }
  @discardableResult
  func restoreBlocked(_ token: UnblockToken) async -> LearnMemoryMutation<Bool> {
    await admitRestoreBlocked(token).result()
  }
  @discardableResult
  func forgetAll() async -> Bool { await admitForgetAll().result() }
  /// A fresh read in queue order: what a relaunch, or another app copy's change, shows.
  func reload() async { _ = await admitRefresh().result() }
  /// The set-aside copies on disk, listed directly (the memory itself never lists on main).
  func corruptedCopies() throws -> [URL] {
    let dir = fileURL.deletingLastPathComponent()
    return try FileManager.default.contentsOfDirectory(atPath: dir.path)
      .filter { $0.hasPrefix(LearnMemory.fileName + ".corrupted-") }
      .map { dir.appendingPathComponent($0) }
  }
}

/// Parks the memory's worker thread inside a seam until the test opens it (#4930 phase 6); it
/// opens itself after 10 s, so a test that forgets cannot hang the lane.
final class WorkerHold: @unchecked Sendable {
  let reached = BoundedWait.Signal()
  private let condition = NSCondition()
  private var isOpen = false

  func park() {
    reached.fire()
    condition.lock()
    defer { condition.unlock() }
    let deadline = Date().addingTimeInterval(10)
    while !isOpen, condition.wait(until: deadline) {}
  }

  func open() {
    condition.lock()
    isOpen = true
    condition.broadcast()
    condition.unlock()
  }
}

/// The dictionary model's answer, typed in by the test: one raw learn score for every edit.
struct LearnScoreFake: DictionaryScoring {
  let learn: Double
  func scores(_ question: LearnedWordCheckQuestion) async throws -> DictionaryScores {
    DictionaryScores(learn: learn, meant: 0)
  }
}

/// Records every learn-from-edits emission the watcher and the learned
/// coordinator make: the runtime sink's nine events, nothing else.
@MainActor
final class LearnTelemetrySpy: LearnFromEditsRuntimeTelemetrySink {
  enum Event: Equatable {
    // The watcher's four (`LearnFromEditsTelemetrySink`).
    case skipped(T.SkipReason)
    case observationEnded(PastedRegionEndReason, Int, T.AppClass)
    case judged(T.Arm, T.JudgeOutcome, Int, Int)
    case blockedSeen(String?)
    // The learned coordinator's five (`LearnedCorrectionTelemetrySink`).
    case saveFailed(T.SaveFailure)
    case added(T.AddedState, T.LearnVia)
    case undoShown
    case undone(T.UndoKind, T.UndoOutcome, T.LearnVia, T.UndoMemory?)
    case refusedByUser(T.RefusalSource, T.UndoMemory)
  }
  private(set) var events: [Event] = []

  /// The take id of every watcher emission, in order (#3105).
  private(set) var takeIDs: [String?] = []
  /// #3101: the completion evidence each judge call reported.
  private(set) var judgedEvidence: [SettleEvidence] = []
  private(set) var judgeRevisions: [String] = []
  /// The loss detail of every ended observation, in order (#3105).
  private(set) var regionDetails: [PastedRegionEndDetail?] = []
  func learnSkipped(reason: T.SkipReason, takeID: String?) {
    takeIDs.append(takeID)
    events.append(.skipped(reason))
  }
  /// `unfinished_edits` per ended observation, in order (#3105).
  private(set) var unfinishedEditCounts: [Int] = []
  func learnObservationEnded(
    reason: PastedRegionEndReason, settledBursts: Int, appClass: T.AppClass, durationMs: Int,
    unfinishedEdits: Int, takeID: String?, regionDetail: PastedRegionEndDetail?
  ) {
    takeIDs.append(takeID)
    regionDetails.append(regionDetail)
    unfinishedEditCounts.append(unfinishedEdits)
    events.append(.observationEnded(reason, settledBursts, appClass))
  }
  func learnJudged(
    arm: T.Arm, outcome: T.JudgeOutcome, candidates: Int, accepted: Int, latencyMs: Int,
    takeID: String?, evidence: SettleEvidence, judgeRevision: String
  ) {
    takeIDs.append(takeID)
    judgedEvidence.append(evidence)
    judgeRevisions.append(judgeRevision)
    events.append(.judged(arm, outcome, candidates, accepted))
  }
  func learnBlockedSeen(takeID: String?) { events.append(.blockedSeen(takeID)) }
  func learnSaveFailed(reason: T.SaveFailure) { events.append(.saveFailed(reason)) }
  func learnAdded(state: T.AddedState, via: T.LearnVia) { events.append(.added(state, via)) }
  func learnUndoShown() { events.append(.undoShown) }
  func learnUndone(kind: T.UndoKind, outcome: T.UndoOutcome, via: T.LearnVia, memory: T.UndoMemory?) {
    events.append(.undone(kind, outcome, via, memory))
  }
  func learnRefusedByUser(source: T.RefusalSource, result: T.UndoMemory) {
    events.append(.refusedByUser(source, result))
  }
}
