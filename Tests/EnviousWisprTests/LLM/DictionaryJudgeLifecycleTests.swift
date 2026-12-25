import CoreML
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprLLM

/// When the dictionary model (#5673) loads, answers and lets go. **When this fails, a paste can
/// wait for a load that the caller already gave up on, a released model can come back, or a
/// broken model is loaded again for every question.** Every load here ends only when the test
/// says so, so a wait that should not exist hits the time limit.
@Suite(.tags(.productOutcome), .timeLimit(.minutes(1)))
struct DictionaryJudgeLifecycleTests {
  private struct Scorer: DictionaryScoring {
    var learn = 4.0
    var meant = 2.0
    func scores(_ question: LearnedWordCheckQuestion) async throws -> DictionaryScores {
      DictionaryScores(learn: learn, meant: meant)
    }
  }

  /// A load that the test holds open. `started` gets the number of each load that begins.
  private final class Gate: Sendable {
    let started: AsyncStream<Int>
    private let begun: AsyncStream<Int>.Continuation
    private let held: AsyncStream<Void>
    private let opener: AsyncStream<Void>.Continuation
    private let count = OSAllocatedUnfairLock(initialState: 0)

    init() {
      (started, begun) = AsyncStream.makeStream(of: Int.self)
      (held, opener) = AsyncStream.makeStream(of: Void.self)
    }

    var loads: Int { count.withLock { $0 } }
    func open() { opener.finish() }

    func begin() -> Int {
      let number = count.withLock { count in
        count += 1
        return count
      }
      begun.yield(number)
      return number
    }

    func wait() async {
      for await _ in held {}
    }

    func firstStart() async {
      for await _ in started { return }
    }
  }

  private static let question: LearnedWordCheckQuestion = {
    let sentence = "Hi Sersha."
    return LearnedWordCheckQuestion(
      id: 3, sentence: sentence, range: sentence.range(of: "Sersha")!,
      contextRange: sentence.startIndex..<sentence.endIndex, word: "Saoirse")
  }()

  @Test("a question during a load gets its answer")
  func answersAfterTheLoad() async throws {
    let gate = Gate()
    let judge = DictionaryJudge(load: {
      _ = gate.begin()
      await gate.wait()
      return Scorer(meant: DictionaryJudge.meant)
    })
    judge.prepare()
    judge.prepare()
    await gate.firstStart()
    let answer = Task { try await judge.decide([Self.question]) }
    while judge.waiting == 0 { await Task.yield() }
    gate.open()
    let decision = try #require(try await answer.value.first)
    #expect(decision.questionID == 3)
    #expect(decision.approved, "a score at the cutoff is approved")
    #expect(try await judge.learnScores([Self.question]) == [4])
    #expect(gate.loads == 1)
  }

  @Test("a load that ends after release is dropped, and the next question loads again")
  func releaseDropsALateLoad() async throws {
    let gate = Gate()
    let judge = DictionaryJudge(load: {
      guard gate.begin() == 1 else { return Scorer(meant: 2) }
      await gate.wait()
      return Scorer(meant: -2)
    })
    let waiting = Task { try await judge.decide([Self.question]) }
    await gate.firstStart()
    let late = try #require(judge.loading)
    judge.release()
    await #expect(throws: DictionaryJudge.Failure.released) { try await waiting.value }

    #expect(try await judge.decide([Self.question]).first?.approved == true)
    #expect(gate.loads == 2)
    gate.open()
    await late.value
    #expect(try await judge.decide([Self.question]).first?.approved == true)
    #expect(gate.loads == 2)
  }

  @Test("a failed load answers with its reason and is not tried again")
  func failedLoad() async throws {
    let gate = Gate()
    let told = OSAllocatedUnfairLock(initialState: [OutputClassifierDisabledReason]())
    let judge = DictionaryJudge(
      load: {
        _ = gate.begin()
        throw OutputClassifierError.disabled(.shapeMismatch)
      }, onUnavailable: { reason in told.withLock { $0.append(reason) } })
    let failure = DictionaryJudge.Failure.unavailable(.shapeMismatch)
    await #expect(throws: failure) { try await judge.decide([Self.question]) }
    judge.release()
    judge.prepare()
    #expect(judge.loading == nil)
    await #expect(throws: failure) { try await judge.learnScores([Self.question]) }
    let request = try Self.edit()
    #expect(await judge.judge(request) == .bypass(.unavailable))
    #expect(gate.loads == 1)
    #expect(told.withLock { $0 } == [.shapeMismatch], "its owner is told once")
  }

  /// "Sersha" was changed to "Saoirse": the question the watcher asks about that edit.
  private static func edit() throws -> CorrectionJudgeRequest {
    try CorrectionJudgeRequest(
      candidates: [
        CorrectionCandidate(id: question.id, original: "Sersha", replacement: question.word)
      ], questions: [question])
  }

  @Test(
    "an edit is a word to learn from its learn score alone, at the cutoff or above it",
    arguments: [(3.3651, false, 0.96660), (3.3652, true, 0.96660), (5.5, true, 0.99593)])
  func judgesAnEdit(score: Double, isCorrection: Bool, probability: Double) async throws {
    let judge = DictionaryJudge(load: { Scorer(learn: score, meant: -9) })
    let request = try Self.edit()
    guard case .verdict(let decisions) = await judge.judge(request) else {
      Issue.record("no verdict")
      return
    }
    let decision = try #require(decisions.count == 1 ? decisions.first : nil)
    #expect(decision.id == 3 && decision.isCorrection == isCorrection)
    #expect(abs(decision.probability - probability) < 0.00001)
  }

  @Test("an edit that is cancelled or let go gives no verdict, and its owner is told nothing")
  func judgeWithoutAVerdict() async throws {
    let gate = Gate()
    let judge = DictionaryJudge(
      load: {
        _ = gate.begin()
        await gate.wait()
        return Scorer()
      }, onUnavailable: { Issue.record("told of \($0) with no failed load") })
    let request = try Self.edit()
    let cancelled = Task { await judge.judge(request) }
    let released = Task { await judge.judge(request) }
    while judge.waiting < 2 { await Task.yield() }
    let late = try #require(judge.loading)
    cancelled.cancel()
    #expect(await cancelled.value == .bypass(.cancelled))
    judge.release()
    #expect(await released.value == .bypass(.unavailable))
    gate.open()
    await late.value
  }

  @Test("a cancelled question ends without waiting for the load")
  func cancelledWhileLoading() async throws {
    let gate = Gate()
    let judge = DictionaryJudge(load: {
      _ = gate.begin()
      await gate.wait()
      return Scorer(meant: 2)
    })
    let cancelled = Task { try await judge.decide([Self.question]) }
    await gate.firstStart()
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }

    gate.open()
    #expect(try await judge.decide([Self.question]).first?.approved == true)
    #expect(gate.loads == 1)
  }

  @Test("macOS 14 runs the model neither on the processor alone (#4376) nor on the graphics chip")
  func computeUnits() {
    func units(_ major: Int) -> MLComputeUnits {
      DictionaryJudge.computeUnits(
        OperatingSystemVersion(majorVersion: major, minorVersion: 0, patchVersion: 0))
    }
    #expect(units(14) == .cpuAndNeuralEngine)
    #expect(units(15) == .cpuOnly)
  }

  @Test("no question starts no load, and a missing file makes the judge unavailable")
  func missingFile() async throws {
    let judge = DictionaryJudge(resourceURL: URL(filePath: "/none"))
    #expect(try await judge.decide([]).isEmpty)
    #expect(judge.loading == nil)
    await #expect(throws: DictionaryJudge.Failure.unavailable(.missingFile)) {
      try await judge.decide([Self.question])
    }
  }
}
