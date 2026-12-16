import Foundation
import Testing
import os

@testable import EnviousWisprASR
@testable import EnviousWisprTranscribeCpp

/// #3735 plan §3.2a: the executor that owns every transcribe.cpp call.
///
/// **What the user sees when this fails:** two engine runs overlap on the GPU (garbled text or
/// a native crash), the preview delays or corrupts the final dictation, a cancelled take still
/// pastes text, or a model is freed while it is still decoding (crash).
///
/// The native boundary is a controlled fake: every run blocks inside the fake until the test
/// releases it or the executor aborts it, and the fake records how many runs are inside at once
/// across ALL its sessions (the occupancy the executor must keep at 1).
@Suite("transcribe.cpp executor ownership (#3735)", .serialized, .tags(.productOutcome))
struct TranscribeCppExecutorTests {

  // MARK: - Tests

  @Test("two models' heart requests never run at once and both complete once")
  func crossModelSerialization() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let a = try await executor.load(modelPath: "a", lane: .heart)
    let b = try await executor.load(modelPath: "b", lane: .heart)

    let first = Task {
      try await executor.transcribe(a, samples: [1], language: "en", lane: .heart)
    }
    await native.waitForArrivals(1)
    let second = Task {
      try await executor.transcribe(b, samples: [2], language: "en", lane: .heart)
    }
    // The second request is queued, not inside native code.
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    #expect(native.inside == 1)
    native.release("a")
    #expect(try await native.bounded(first).text == "a")
    await native.waitForArrivals(2)
    native.release("b")
    #expect(try await native.bounded(second).text == "b")
    #expect(native.peakInside == 1)
    #expect(native.log == ["enter a", "exit a", "enter b", "exit b"])
    let counters = await executor.counters
    #expect(counters.completed >= 2)
  }

  @Test("heart requests run in submission order")
  func heartFIFO() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let t1 = Task { try await executor.transcribe(m, samples: [1], language: nil, lane: .heart) }
    await native.waitForArrivals(1)
    let t2 = Task { try await executor.transcribe(m, samples: [2], language: nil, lane: .heart) }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    let t3 = Task { try await executor.transcribe(m, samples: [3], language: nil, lane: .heart) }
    await native.waitForSubmitted(executor: executor, heartQueued: 2)
    for _ in 1...3 {
      await native.waitForInside()
      native.release("m")
    }
    _ = try await (native.bounded(t1), native.bounded(t2), native.bounded(t3))
    #expect(native.samplesSeen == [[1], [2], [3]])
    #expect(native.peakInside == 1)
  }

  @Test(
    "a heart request drops queued previews, aborts the running preview, and runs after it returns")
  func heartPreemptsPreview() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let preview = try await executor.load(modelPath: "small", lane: .preview)

    let p1 = Task {
      try await executor.transcribe(preview, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(1)
    let p2 = Task {
      try await executor.transcribe(preview, samples: [2], language: nil, lane: .preview)
    }
    await native.waitForSubmitted(executor: executor, previewQueued: 1)

    let h = Task {
      try await executor.transcribe(heart, samples: [9], language: "en", lane: .heart)
    }
    // The queued preview ends at once, without ever entering native code.
    await #expect(throws: TranscribeCppExecutor.ExecutorError.preempted) {
      try await native.bounded(p2)
    }
    // The running preview was aborted out of band and returns; only then does the heart run.
    await #expect(throws: TranscribeCppExecutor.ExecutorError.preempted) {
      try await native.bounded(p1)
    }
    await native.waitForArrivals(2)
    native.release("turbo")
    #expect(try await native.bounded(h).text == "turbo")
    #expect(
      native.log == ["enter small", "abort small", "exit small", "enter turbo", "exit turbo"])
    #expect(native.peakInside == 1)
  }

  @Test("a preview is refused while heart work is queued or running")
  func previewRefusedDuringHeart() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let preview = try await executor.load(modelPath: "small", lane: .preview)
    let h = Task { try await executor.transcribe(heart, samples: [1], language: nil, lane: .heart) }
    await native.waitForArrivals(1)
    await #expect(throws: TranscribeCppExecutor.ExecutorError.heartBusy) {
      _ = try await executor.transcribe(preview, samples: [1], language: nil, lane: .preview)
    }
    native.release("turbo")
    _ = try await native.bounded(h)
    #expect(native.log == ["enter turbo", "exit turbo"])
  }

  @Test("a preempted preview that still returns success publishes nothing")
  func preemptedSuccessIsDiscarded() async throws {
    let native = FakeNative(ignoresAbort: ["small"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let preview = try await executor.load(modelPath: "small", lane: .preview)
    let p = Task {
      try await executor.transcribe(preview, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(1)
    let h = Task { try await executor.transcribe(heart, samples: [1], language: nil, lane: .heart) }
    await native.waitForAbort("small")
    native.release("small")  // the native call returns SUCCESS despite the abort
    await #expect(throws: TranscribeCppExecutor.ExecutorError.preempted) {
      try await native.bounded(p)
    }
    await native.waitForArrivals(2)
    native.release("turbo")
    _ = try await native.bounded(h)
    #expect(await executor.counters.discardedResults == 1)
  }

  @Test("cancelling a queued request ends it at once and leaves the running one alone")
  func cancelQueued() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let queued = Task {
      try await executor.transcribe(m, samples: [2], language: nil, lane: .heart)
    }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    queued.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(queued)
    }
    #expect(native.abortCount("m") == 0)
    native.release("m")
    #expect(try await native.bounded(running).text == "m")
    #expect(native.samplesSeen == [[1]], "the cancelled request never reached native code")
  }

  @Test(
    "cancelling a running request releases the caller now but holds occupancy until the native return"
  )
  func cancelRunningHoldsOccupancy() async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    running.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(running)
    }
    #expect(native.abortCount("m") == 1)
    // Native code is still inside; the next request must wait for it.
    let next = Task { try await executor.transcribe(m, samples: [2], language: nil, lane: .heart) }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    #expect(native.inside == 1)
    native.release("m")  // the abandoned run returns (late result discarded)
    await native.waitForArrivals(2)
    native.release("m")
    #expect(try await native.bounded(next).text == "m")
    #expect(await executor.counters.discardedResults == 1)
    #expect(native.peakInside == 1)
  }

  @Test("an aborted run leaves no abort behind: the next request on the same model runs clean")
  func abortResetBeforeReuse() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let first = Task { try await executor.transcribe(m, samples: [1], language: nil, lane: .heart) }
    await native.waitForArrivals(1)
    first.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(first)
    }
    // The fake aborted (it honours abort), so the native call has returned.
    await native.waitForExits(1)
    let second = Task {
      try await executor.transcribe(m, samples: [2], language: nil, lane: .heart)
    }
    await native.waitForArrivals(2)
    #expect(native.abortPending("m") == false, "a stale abort would kill this run")
    native.release("m")
    #expect(try await native.bounded(second).text == "m")
  }

  @Test("unload aborts and drains running work, frees once, coalesces, and refuses later work")
  func unloadDrainsAndCoalesces() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let u1 = Task { await executor.unload(m) }
    let u2 = Task { await executor.unload(m) }
    try await native.bounded(u1)
    try await native.bounded(u2)
    // The run was aborted and returned BEFORE the free.
    await #expect(throws: (any Error).self) { try await native.bounded(running) }
    #expect(native.log == ["enter m", "abort m", "exit m", "close m"])
    #expect(native.closeCount("m") == 1)
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      _ = try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    #expect(await executor.counters.freed == 1)
  }

  @Test("an unload with nothing running frees the model once")
  func unloadIdle() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    try await native.bounded(Task { await executor.unload(m) })
    #expect(native.log == ["close m"])
    #expect(await executor.counters.freed == 1)
    try await native.bounded(Task { await executor.unload(m) })  // already freed: returns at once
    #expect(native.closeCount("m") == 1)
  }

  @Test(
    "an unload never loses its free when the running work returns during unload setup",
    arguments: 0..<40)
  func unloadRacingCompletion(round: Int) async throws {
    // The fake honours the abort at once, so the aborted run's completion races the
    // unload's free installation on every round.
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let a = try await executor.load(modelPath: "a", lane: .heart)
    let b = try await executor.load(modelPath: "b", lane: .heart)
    let running = Task {
      try await executor.transcribe(a, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let unload = Task { await executor.unload(a) }
    await native.waitForAbort("a")
    // Work for another model submitted while the teardown is in progress runs after it.
    let other = Task { try await executor.transcribe(b, samples: [2], language: nil, lane: .heart) }
    try await native.bounded(unload)
    await #expect(throws: (any Error).self) { try await native.bounded(running) }
    await native.waitForArrivals(2)
    native.release("b")
    #expect(try await native.bounded(other).text == "b")
    #expect(native.closeCount("a") == 1)
    #expect(native.log == ["enter a", "abort a", "exit a", "close a", "enter b", "exit b"])
    #expect(native.peakInside == 1)
  }

  @Test("a cancelled unload caller still gets a complete teardown")
  func cancelledUnloadCaller() async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let unload = Task { await executor.unload(m) }
    await native.waitForAbort("m")
    unload.cancel()
    native.release("m")  // the aborted run returns; only then may the free run
    try await native.bounded(unload)
    _ = try? await native.bounded(running)
    #expect(native.log == ["enter m", "abort m", "exit m", "close m"])
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      _ = try await executor.transcribe(m, samples: [2], language: nil, lane: .heart)
    }
  }

  @Test("an already-cancelled heart request ends at once and never interrupts the preview")
  func alreadyCancelledHeartDoesNotPreempt() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let preview = try await executor.load(modelPath: "small", lane: .preview)
    let p = Task {
      try await executor.transcribe(preview, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(1)
    let h = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await executor.transcribe(heart, samples: [9], language: "en", lane: .heart)
    }
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(h)
    }
    #expect(native.abortCount("small") == 0)
    native.release("small")
    #expect(try await native.bounded(p).text == "small")
    #expect(native.log == ["enter small", "exit small"])
  }

  @Test(
    "a cancellation racing a successful return ends the request exactly once and frees the lane",
    arguments: 0..<40)
  func cancellationRacesSuccess(round: Int) async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let racing = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    native.release("m")
    racing.cancel()
    do {
      #expect(try await native.bounded(racing).text == "m")
    } catch let error as TranscribeCppExecutor.ExecutorError {
      #expect(error == .cancelled)
    }
    let next = Task { try await executor.transcribe(m, samples: [2], language: nil, lane: .heart) }
    await native.waitForArrivals(2)
    native.release("m")
    #expect(try await native.bounded(next).text == "m")
    #expect(native.peakInside == 1)
  }

  @Test("a cancelled load that returns late closes its orphan session exactly once")
  func cancelledLoadClosesOrphan() async throws {
    let native = FakeNative(blocksLoad: ["x"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let load = Task { try await executor.load(modelPath: "x", lane: .heart) }
    await native.waitForLog("load x")
    load.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(load)
    }
    native.releaseLoad("x")
    await native.waitForLog("close x")
    // The lane is free again and the orphan was closed once, before any later work.
    let m = try await executor.load(modelPath: "m", lane: .heart)
    try await native.bounded(Task { await executor.unload(m) })
    #expect(native.log == ["load x", "close x", "close m"])
  }

  @Test("a preempted preview load that returns late closes its orphan before the heart runs")
  func preemptedLoadClosesOrphan() async throws {
    let native = FakeNative(blocksLoad: ["small"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let load = Task { try await executor.load(modelPath: "small", lane: .preview) }
    await native.waitForLog("load small")
    let h = Task { try await executor.transcribe(heart, samples: [1], language: nil, lane: .heart) }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    native.releaseLoad("small")
    await #expect(throws: TranscribeCppExecutor.ExecutorError.preempted) {
      try await native.bounded(load)
    }
    await native.waitForArrivals(1)
    native.release("turbo")
    #expect(try await native.bounded(h).text == "turbo")
    #expect(native.log == ["load small", "close small", "enter turbo", "exit turbo"])
  }

  @Test("the waiter gives up when the signal never comes (deadline control)")
  func waiterDeadlineControl() async {
    let native = FakeNative()
    await withKnownIssue("no request is ever submitted, so the arrival wait must time out") {
      await native.waitForArrivals(1, deadline: .milliseconds(200))
    }
  }

  @Test("the bounded wait gives up on a task that never completes (deadline control)")
  func boundedDeadlineControl() async {
    let native = FakeNative()
    let never = Task<Int, any Error> {
      try await Task.sleep(for: .seconds(600))  // deadline-fallback: a subject that never finishes
      return 1
    }
    defer { never.cancel() }
    await withKnownIssue("the task never completes, so the bounded wait must expire") {
      await #expect(throws: DeadlineExpired.self) {
        _ = try await native.bounded(never, deadline: .milliseconds(200))
      }
    }
  }

  // MARK: - #5414: completion state and model capabilities

  @Test(
    "#5414: a truncated or repeated run returns its partial text and segments with its state",
    arguments: [TranscribeCppCompletion.truncated, .repetition])
  func incompleteRunCarriesItsState(_ completion: TranscribeCppCompletion) async throws {
    let partial = TranscribeCppRunResult(
      text: " co-", detectedLanguage: "en",
      segments: [TranscribeCppSegment(startMs: 0, endMs: 900, text: " co-")],
      completion: completion)
    let native = FakeNative(results: ["cohere": partial])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let model = try await executor.load(modelPath: "cohere", lane: .heart)
    let run = Task {
      try await executor.transcribe(model, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    native.release("cohere")
    let result = try await native.bounded(run)
    #expect(result == partial, "text, segments and state pass through the executor unchanged")
    #expect(result.completion == completion)
    // The executor treats it as a finished run: nothing discarded, occupancy released.
    let counters = await executor.counters
    #expect(counters.completed >= 2)
    #expect(counters.discardedResults == 0)
    #expect(native.violations.isEmpty)
  }

  @Test("#5414: a complete run reports .complete, and requireComplete passes it through")
  func completeRunIsComplete() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let model = try await executor.load(modelPath: "turbo", lane: .heart)
    let run = Task {
      try await executor.transcribe(model, samples: [1], language: "en", lane: .heart)
    }
    await native.waitForArrivals(1)
    native.release("turbo")
    let result = try await native.bounded(run)
    #expect(result.completion == .complete)
    #expect(try result.requireComplete() == result)
  }

  @Test(
    "#5414: requireComplete throws exactly the error a run with that status threw before",
    arguments: [(TranscribeCppCompletion.truncated, Int32(18)), (.repetition, Int32(19))])
  func requireCompleteRestoresTheOldError(_ completion: TranscribeCppCompletion, status: Int32) {
    let partial = TranscribeCppRunResult(
      text: " words", detectedLanguage: nil, segments: [], completion: completion)
    #expect(throws: TranscribeCppError(rawStatus: status)) { try partial.requireComplete() }
    #expect(TranscribeCppError(rawStatus: status).isAborted == false)
  }

  @Test("#5414: only statuses 0, 18 and 19 bear a result; every other status still throws")
  func completionStatusMapping() {
    // Literal native values from transcribe.h (0 OK, 18 OUTPUT_TRUNCATED, 19 OUTPUT_REPETITION).
    #expect(TranscribeCppCompletion(rawStatus: 0) == .complete)
    #expect(TranscribeCppCompletion(rawStatus: 18) == .truncated)
    #expect(TranscribeCppCompletion(rawStatus: 19) == .repetition)
    let throwing = (Int32(-1)...Int32(25)).filter { ![0, 18, 19].contains($0) }
    #expect(throwing.allSatisfy { TranscribeCppCompletion(rawStatus: $0) == nil })
    #expect(TranscribeCppCompletion(rawStatus: TranscribeCppError.abortedStatus) == nil)
    #expect(TranscribeCppCompletion.complete.incompleteStatus == nil)
    #expect(TranscribeCppCompletion.truncated.incompleteStatus == 18)
    #expect(TranscribeCppCompletion.repetition.incompleteStatus == 19)
  }

  @Test("#5414: capabilities follow the family the library reports, never the file name")
  func capabilitiesFollowTheFamily() {
    let whisper = TranscribeCppModelCapabilities(
      family: TranscribeCppModelFamily(architecture: "whisper"))
    let cohere = TranscribeCppModelCapabilities(
      family: TranscribeCppModelFamily(architecture: "cohere_v2"))
    let older = TranscribeCppModelCapabilities(
      family: TranscribeCppModelFamily(architecture: "cohere_asr"))
    #expect(whisper.family == .whisper)
    #expect(whisper.detectsLanguage && whisper.reportsProgress)
    #expect(cohere.family == .cohereV2)
    #expect(!cohere.detectsLanguage && cohere.reportsProgress)
    #expect(older.family == .other("cohere_asr"))
    #expect(!older.detectsLanguage && !older.reportsProgress)
    #expect(TranscribeCppModelFamily(architecture: "") == .other(""))
  }

  @Test("#5414: only a Cohere run names the times it wants; a Whisper run keeps the library default")
  func timestampRequestFollowsTheFamily() {
    let cohere = TranscribeCppModelCapabilities(family: .cohereV2)
    #expect(cohere.timestampRequest(wordTimes: true) == .words)
    #expect(cohere.timestampRequest(wordTimes: false) == .segments)
    for family in [TranscribeCppModelFamily.whisper, .other("cohere_asr")] {
      let model = TranscribeCppModelCapabilities(family: family)
      #expect(model.timestampRequest(wordTimes: true) == nil)
      #expect(model.timestampRequest(wordTimes: false) == nil)
    }
  }

  @Test("#5414: the word-time request reaches the session, and is off unless asked")
  func wordTimeRequestReachesTheSession() async throws {
    let native = FakeNative(families: ["cohere": .cohereV2])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let model = try await executor.load(modelPath: "cohere", lane: .preview)
    let asked = Task {
      try await executor.transcribe(
        model, samples: [1], language: nil, lane: .preview, wordTimes: true)
    }
    await native.waitForArrivals(1)
    native.release("cohere")
    _ = try await native.bounded(asked)
    let plain = Task {
      try await executor.transcribe(model, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(2)
    native.release("cohere")
    _ = try await native.bounded(plain)
    #expect(
      native.log.filter { $0.hasPrefix("word times ") } == ["word times true", "word times false"])
  }

  @Test("#5414: the load handle carries the loaded session's capabilities")
  func handleCarriesCapabilities() async throws {
    let native = FakeNative(families: ["cohere": .cohereV2])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let cohere = try await executor.load(modelPath: "cohere", lane: .heart)
    let turbo = try await executor.load(modelPath: "turbo", lane: .heart)
    #expect(cohere.capabilities == TranscribeCppModelCapabilities(family: .cohereV2))
    #expect(turbo.capabilities == TranscribeCppModelCapabilities(family: .whisper))
  }

  @Test(
    "#5414: detection on a model without it is a typed error, with no native call and no preemption"
  )
  func detectionWithoutCapabilityIsTyped() async throws {
    let native = FakeNative(families: ["cohere": .cohereV2])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let cohere = try await executor.load(modelPath: "cohere", lane: .heart)
    let preview = try await executor.load(modelPath: "small", lane: .preview)
    let p = Task {
      try await executor.transcribe(preview, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(1)
    let admittedBefore = await executor.counters.admitted
    await #expect(throws: TranscribeCppCapabilityError.languageDetectionUnsupported) {
      _ = try await native.bounded(
        Task {
          try await executor.detectLanguage(cohere, samples: [1], lane: .heart)
        })
    }
    #expect(await executor.counters.admitted == admittedBefore, "never admitted")
    #expect(native.abortCount("small") == 0, "a refused detection preempts nothing")
    native.release("small")
    #expect(try await native.bounded(p).text == "small")
    #expect(!native.log.contains("enter cohere"), "no native call on the Cohere model")
    // Control: the same call on a Whisper model reaches native detection.
    let turbo = try await executor.load(modelPath: "turbo", lane: .heart)
    let detect = Task { try await executor.detectLanguage(turbo, samples: [1], lane: .heart) }
    await native.waitForArrivals(2)
    native.release("turbo")
    #expect(try await native.bounded(detect).code == "en")
  }

  // MARK: - #5414: the session's own run path (`TranscribeCppSession.performRun`)

  /// The exact control flow `TranscribeCppSession.run` executes, with its three native steps
  /// (install or clear the progress hook, the decode, the result copy) recorded here.
  private final class NativeSteps {
    var installs: [(hook: TranscribeCppModelCapabilities.ProgressHook, installs: Bool)] = []
    var userData: UnsafeMutableRawPointer?
    var decodes = 0
    var copies: [TranscribeCppCompletion] = []
    var progress: [(Int64, Int64)] = []

    func run(
      _ family: TranscribeCppModelFamily, observing: Bool, installStatus: Int32 = 0,
      decodeStatus: Int32 = 0, callsBack: Bool = true
    ) throws -> TranscribeCppRunResult {
      try TranscribeCppSession.performRun(
        capabilities: TranscribeCppModelCapabilities(family: family),
        onProgress: observing ? { [self] done, total in progress.append((done, total)) } : nil,
        installProgress: { hook, userData in
          installs.append((hook, userData != nil))
          if userData != nil { self.userData = userData }
          return userData != nil ? installStatus : 0
        },
        decode: {
          decodes += 1
          // As the native library does: report progress through the installed hook.
          if callsBack, let userData {
            Unmanaged<TranscribeCppProgressBox>.fromOpaque(userData).takeUnretainedValue()
              .handler(7, 7)
          }
          return decodeStatus
        },
        copyResult: { completion in
          copies.append(completion)
          return TranscribeCppRunResult(
            text: " kept words", detectedLanguage: "en",
            segments: [TranscribeCppSegment(startMs: 0, endMs: 800, text: " kept words")],
            completion: completion)
        })
    }
  }

  @Test("#5414: a model whose family has no progress hook still decodes with an observer")
  func familyWithoutProgressHookDecodes() throws {
    let other = NativeSteps()
    // Even an installer that would refuse is never asked: the run goes ahead without progress.
    let result = try other.run(.other("cohere_asr"), observing: true, installStatus: 1)
    #expect(result.text == " kept words")
    #expect(result.completion == .complete)
    #expect(other.installs.isEmpty, "no hook installed or cleared for a family without one")
    #expect(other.decodes == 1)
    #expect(other.progress.isEmpty)

    // Control: a Whisper model installs its hook, receives progress, and clears it after.
    let whisper = NativeSteps()
    _ = try whisper.run(.whisper, observing: true)
    #expect(whisper.installs.map(\.hook) == [.whisper, .whisper])
    #expect(whisper.installs.map(\.installs) == [true, false])
    #expect(whisper.progress.map { [$0.0, $0.1] } == [[7, 7]])
    // Cohere Transcribe 2 uses its own hook.
    let cohere = NativeSteps()
    _ = try cohere.run(.cohereV2, observing: true)
    #expect(cohere.installs.map(\.hook) == [.cohereV2, .cohereV2])
    #expect(cohere.progress.count == 1)
    // No observer: no hook touched on any family.
    let quiet = NativeSteps()
    _ = try quiet.run(.whisper, observing: false)
    #expect(quiet.installs.isEmpty && quiet.decodes == 1)
  }

  @Test("#5414: a family's refused progress hook still fails the run before decoding")
  func refusedProgressHookStillThrows() {
    let steps = NativeSteps()
    #expect(throws: TranscribeCppError(rawStatus: 1)) {
      _ = try steps.run(.whisper, observing: true, installStatus: 1)
    }
    #expect(steps.decodes == 0)
    #expect(steps.copies.isEmpty)
  }

  @Test(
    "#5414: the session returns the kept text and segments with the state of status 0, 18 or 19",
    arguments: [
      (Int32(0), TranscribeCppCompletion.complete), (Int32(18), .truncated),
      (Int32(19), .repetition),
    ])
  func sessionRunReturnsKeptResult(status: Int32, completion: TranscribeCppCompletion) throws {
    let steps = NativeSteps()
    let result = try steps.run(.whisper, observing: true, decodeStatus: status)
    #expect(steps.copies == [completion], "the result is copied once, with the run's state")
    #expect(result.completion == completion)
    #expect(result.text == " kept words")
    #expect(result.segments.map(\.text) == [" kept words"])
    #expect(steps.installs.last?.installs == false, "the hook is cleared after the run")
  }

  @Test("#5414: an aborted run and every other failing status still throw and copy nothing")
  func sessionRunStillThrowsOtherStatuses() {
    let failing = [TranscribeCppError.abortedStatus] + [1, 2, 17, 20].map { Int32($0) }
    for status in failing {
      let steps = NativeSteps()
      #expect(throws: TranscribeCppError(rawStatus: status)) {
        _ = try steps.run(.whisper, observing: true, decodeStatus: status)
      }
      #expect(steps.copies.isEmpty, "status \(status) copied a result")
      #expect(steps.installs.last?.installs == false, "status \(status) left the hook installed")
    }
  }
}

// MARK: - #3849: quit release and physical lifetime

/// The executor's quit release and its lane settlement, over controlled fake sessions.
///
/// **What the user sees when this fails:** quitting with Whisper or Universal Live Preview
/// loaded shows a "quit unexpectedly" crash dialog (a session survived to `exit()`), quitting
/// hangs, a model is freed while it is still decoding (crash), or switching from Whisper to
/// Parakeet reports Whisper freed while its memory is still held.
@Suite("transcribe.cpp quit release and settle (#3849)", .serialized, .tags(.productOutcome))
struct TranscribeCppExecutorLifetimeTests {

  /// Runs the synchronous release on a plain thread, as the quit path's main thread would,
  /// so it never blocks a cooperative-pool thread the executor itself needs.
  private static func release(
    _ executor: TranscribeCppExecutor, timeout: Duration = .seconds(2)
  ) async -> TranscribeCppExecutor.TerminationRelease {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(returning: executor.releaseAllForTermination(timeout: timeout))
      }
    }
  }

  private static func released(_ result: TranscribeCppExecutor.TerminationRelease) -> Int? {
    if case .released(let sessions, _) = result { return sessions }
    return nil
  }

  // MARK: The quit step over a private executor

  /// Records the quit step's immediate-exit request instead of ending the test host.
  private final class ExitRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func request() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  /// Runs the production quit step on a plain thread (it blocks up to its bound), over this
  /// test's executor and a temporary note directory.
  private static func quitStep(
    _ executor: TranscribeCppExecutor, noteDirectory: URL, timeout: Duration = .seconds(2),
    exits: ExitRequests
  ) async -> TranscribeCppProcessExit.Outcome {
    await withCheckedContinuation { continuation in
      DispatchQueue.global().async {
        continuation.resume(
          returning: TranscribeCppProcessExit.releaseBeforeExit(
            release: { executor.releaseAllForTermination(timeout: $0) },
            noteDirectory: noteDirectory, timeout: timeout, exitNow: { exits.request() }))
      }
    }
  }

  private static func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("ew-3849-quit-\(UUID().uuidString)", isDirectory: true)
  }

  /// The note as written, read as plain JSON (independent of the type that wrote it).
  private static func noteJSON(in directory: URL) throws -> [String: Any] {
    let data = try Data(contentsOf: directory.appendingPathComponent("model-release-timeout.json"))
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  @Test("the quit step returns normally, with no note, when every model is freed")
  func quitStepReturnsWithoutNoteWhenReleased() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    _ = try await executor.load(modelPath: "turbo", lane: .heart)
    let directory = Self.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let exits = ExitRequests()
    let outcome = await Self.quitStep(executor, noteDirectory: directory, exits: exits)
    guard case .released(let sessions, _) = outcome else {
      Issue.record("expected a normal return, got \(outcome)")
      return
    }
    #expect(sessions == 1)
    #expect(exits.value == 0, "a clean release never ends the process early")
    #expect(!FileManager.default.fileExists(atPath: directory.path), "no note is written")
    #expect(native.closeCount("turbo") == 1)
  }

  @Test("a decode stuck past the bound leaves a note, then the quit step ends the process")
  func quitStepWritesNoteAndExitsOnStuckDecode() async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let directory = Self.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let exits = ExitRequests()
    let outcome = await Self.quitStep(
      executor, noteDirectory: directory, timeout: .milliseconds(200), exits: exits)
    #expect(outcome == .exited(noteWritten: true))
    #expect(exits.value == 1)
    let note = try Self.noteJSON(in: directory)
    #expect(note["sessions"] as? Int == 1)
    #expect(note["boundMs"] as? Int == 200)
    #expect(native.closeCount("m") == 0, "the running call still owns its session")
    // Unblock and join the native work before the fixture ends.
    native.release("m")
    _ = try? await native.bounded(running)
    await native.waitForLog("close m")
    #expect(native.violations.isEmpty)
  }

  /// #3849 plan §11 item 3: the production fallback in a child process, ending it for real. The
  /// child records the release's actual outcome and the exit request on stdout as they happen;
  /// the parent requires both, a status-zero termination (`_exit(0)`) and the note on disk.
  @Test(
    "a stuck decode at quit writes the note, then the production fallback ends the process",
    .timeLimit(.minutes(1)))
  func fallbackProducerWritesNoteAndExits() async throws {
    let token = UUID().uuidString
    let directory = Self.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.path
    let observed = await #expect(
      processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]
    ) { [token = token as String, path = path as String] in
      await Self.fallbackChild(token: token, noteDirectory: path)
    }
    let result = try #require(observed)
    let lines = String(decoding: result.standardOutputContent, as: UTF8.self)
      .split(separator: "\n").map(String.init).filter { $0.hasPrefix("fallback-") }
    #expect(
      lines == [
        "fallback-release timedOut(sessions: 1) \(token)", "fallback-exit \(token)",
      ], "stderr: \(String(decoding: result.standardErrorContent, as: UTF8.self))")
    let note = try Self.noteJSON(in: directory)
    #expect(
      Set(note.keys) == [
        "bundleIdentifier", "environment", "appVersion", "timestamp", "sessions", "boundMs",
      ])
    #expect(note["sessions"] as? Int == 1)
    #expect(note["boundMs"] as? Int == 200)
    // The child is this same test host, so it stamps this build's identity.
    let bundle = Bundle.main.bundleIdentifier ?? "com.enviouswispr.app"
    #expect(note["bundleIdentifier"] as? String == bundle)
    #expect(
      note["environment"] as? String == (bundle.hasSuffix(".dev") ? "development" : "production"))
  }

  /// The fallback child body: an abort-ignoring decode holds the session, then the PRODUCTION
  /// quit step runs with `_exit(0)`. Records no test issues; a failed step ends with status 1.
  private static func fallbackChild(token: String, noteDirectory: String) async {
    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { childFail("watchdog") }
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    guard let m = try? await executor.load(modelPath: "m", lane: .heart) else { childFail("load") }
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    guard native.inside == 1 else { childFail("native entry") }
    TranscribeCppProcessExit.releaseBeforeExit(
      release: { timeout in
        let outcome = executor.releaseAllForTermination(timeout: timeout)
        FileHandle.standardOutput.write(Data("fallback-release \(outcome) \(token)\n".utf8))
        return outcome
      },
      noteDirectory: URL(filePath: noteDirectory), timeout: .milliseconds(200),
      exitNow: {
        FileHandle.standardOutput.write(Data("fallback-exit \(token)\n".utf8))
        _exit(0)
      })
    running.cancel()
    childFail("the quit step returned normally")
  }

  @Test("a release already under way is unconfirmed: note without a count, then exit")
  func quitStepTreatsRepeatAsUnconfirmed() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    _ = try await executor.load(modelPath: "turbo", lane: .heart)
    #expect(Self.released(await Self.release(executor)) == 1)
    let directory = Self.temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let exits = ExitRequests()
    let outcome = await Self.quitStep(executor, noteDirectory: directory, exits: exits)
    #expect(outcome == .exited(noteWritten: true))
    #expect(exits.value == 1)
    let note = try Self.noteJSON(in: directory)
    #expect(note["sessions"] == nil, "the count is not observable on this branch")
  }

  @Test("an idle release frees every session on both lanes and nothing native runs after it")
  func idleReleaseFreesAll() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    _ = try await executor.load(modelPath: "small", lane: .preview)
    let result = await Self.release(executor)
    #expect(Self.released(result) == 2)
    #expect(native.closeCount("turbo") == 1)
    #expect(native.closeCount("small") == 1)
    #expect(try await native.bounded(Task { await executor.awaitSettled(openedOn: .heart) }) == 0)
    #expect(try await native.bounded(Task { await executor.awaitSettled(openedOn: .preview) }) == 0)
    // Bounded: if work runs after the release, a call can park in native code; it must fail
    // the test, not hang the suite (#3865 row 2 hung the battery lane for 1800 s).
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      _ = try await native.bounded(
        Task {
          try await executor.transcribe(heart, samples: [1], language: nil, lane: .heart)
        })
    }
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      _ = try await native.bounded(
        Task {
          try await executor.detectLanguage(heart, samples: [1], lane: .heart)
        })
    }
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      _ = try await native.bounded(
        Task { try await executor.load(modelPath: "late", lane: .heart) })
    }
    #expect(!native.log.contains { $0.hasPrefix("enter") }, "no native run after the release")
    #expect(native.violations.isEmpty)
  }

  @Test("a running decode is aborted, returns, and only then is its session freed")
  func releaseAbortsRunningDecode() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let result = await Self.release(executor)
    #expect(Self.released(result) == 1)
    #expect(native.log == ["enter m", "abort m", "exit m", "close m"])
    await #expect(throws: (any Error).self) { try await native.bounded(running) }
    #expect(native.violations.isEmpty)
  }

  @Test("a decode that never stops times out and is never freed underneath")
  func releaseTimesOutOnStuckDecode() async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let result = await Self.release(executor, timeout: .milliseconds(200))
    #expect(result == .timedOut(sessions: 1))
    #expect(native.closeCount("m") == 0, "the running call still owns its session")
    // Unblock and join the native work before the fixture ends.
    native.release("m")
    _ = try? await native.bounded(running)
    await native.waitForLog("close m")
    #expect(try await native.bounded(Task { await executor.awaitSettled(openedOn: .heart) }) == 0)
    #expect(native.closeCount("m") == 1)
    #expect(native.violations.isEmpty)
  }

  @Test("a load that returns after the release began is freed at once and never published")
  func lateLoadIsFreedAtRegistration() async throws {
    let native = FakeNative(blocksLoad: ["x"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let load = Task { try await executor.load(modelPath: "x", lane: .heart) }
    await native.waitForLog("load x")
    let result = await Self.release(executor, timeout: .milliseconds(200))
    #expect(result == .timedOut(sessions: 0), "an open in flight cannot be aborted")
    native.releaseLoad("x")
    await #expect(throws: TranscribeCppExecutor.ExecutorError.modelUnavailable) {
      try await native.bounded(load)
    }
    await native.waitForLog("close x")
    #expect(try await native.bounded(Task { await executor.awaitSettled(openedOn: .heart) }) == 0)
    #expect(native.closeCount("x") == 1)
    #expect(native.violations.isEmpty)
  }

  @Test("a second release while the first waits reports only that one started")
  func secondReleaseIsAlreadyStarted() async throws {
    let native = FakeNative(ignoresAbort: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    async let first = Self.release(executor)
    await native.waitForAbort("m")  // the first release has set its latch
    #expect(executor.releaseAllForTermination(timeout: .seconds(2)) == .alreadyStarted)
    native.release("m")
    #expect(Self.released(await first) == 1)
    _ = try? await native.bounded(running)
    #expect(native.violations.isEmpty)
  }

  @Test("an unload after the release frees nothing twice")
  func unloadAfterReleaseIsSafe() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    #expect(Self.released(await Self.release(executor)) == 1)
    try await native.bounded(Task { await executor.unload(m) })
    #expect(native.closeCount("m") == 1)
    #expect(native.violations.isEmpty)
  }

  @Test("a release behind a free already running waits for it and frees nothing twice")
  func releaseWaitsForRunningFree() async throws {
    let native = FakeNative(blocksClose: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let unload = Task { await executor.unload(m) }
    await native.waitForLog("closing m")
    async let result = Self.release(executor)
    // The release began while the free was still inside native code: it saw `m` alive.
    await native.waitForAbort("m")
    native.releaseClose("m")
    #expect(Self.released(await result) == 0, "the free in progress already freed it")
    try await native.bounded(unload)
    #expect(native.closeCount("m") == 1)
    #expect(native.violations.isEmpty)
  }

  @Test("a language detection that ignores the abort returns before its session is freed")
  func releaseWaitsForDetection() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let m = try await executor.load(modelPath: "m", lane: .heart)
    let detect = Task { try await executor.detectLanguage(m, samples: [1], lane: .heart) }
    await native.waitForArrivals(1)
    async let result = Self.release(executor)
    await native.waitForAbort("m")
    #expect(native.closeCount("m") == 0, "detection is still inside native code")
    native.release("m")
    #expect(Self.released(await result) == 1)
    #expect(native.log == ["enter m", "abort m", "exit m", "close m"])
    _ = try? await native.bounded(detect)
    #expect(native.violations.isEmpty)
  }

  @Test(
    "heart settle waits for a cancelled open and its orphan free; a preview model does not hold it")
  func settleWaitsForOrphan() async throws {
    let native = FakeNative(blocksLoad: ["x"], blocksClose: ["x"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    _ = try await executor.load(modelPath: "small", lane: .preview)
    let load = Task { try await executor.load(modelPath: "x", lane: .heart) }
    await native.waitForLog("load x")
    load.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(load)
    }
    let settle = Task { await executor.awaitSettled(openedOn: .heart) }
    await native.waitForSettleWaiters(1)
    #expect(native.closeCount("x") == 0, "control: the open is still inside native code")
    native.releaseLoad("x")
    // The open returned and its orphan free is inside native code: settle is still parked.
    await native.waitForLog("closing x")
    #expect(await executor.queueDepths.settleWaiting == 1)
    native.releaseClose("x")
    #expect(try await native.bounded(settle) == 0)
    #expect(native.closeCount("x") == 1, "settle returned only after the orphan free")
    // The orphan left the registry: the quit release finds only the preview model.
    #expect(Self.released(await Self.release(executor)) == 1)
    #expect(native.violations.isEmpty)
  }

  /// #5414: Remove on the Whisper row while the person dictates with Cohere. Both engines load
  /// on the heart lane, through the production drivers.
  @Test("one engine's settle waits for its own cancelled open, never for the other engine's model")
  func settleIsPerOwner() async throws {
    let native = FakeNative(blocksLoad: ["whisper"], blocksClose: ["whisper"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let cohere = LiveCohereExecutorDriver(executor: executor)
    let whisper = LiveWhisperExecutorDriver(executor: executor)
    _ = try await cohere.load(modelPath: "cohere", lane: .heart)
    #expect(try await native.bounded(Task { await whisper.awaitSettled(openedOn: .heart) }) == 0)

    let load = Task { try await whisper.load(modelPath: "whisper", lane: .heart) }
    await native.waitForLog("load whisper")
    load.cancel()
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(load)
    }
    let settle = Task { await whisper.awaitSettled(openedOn: .heart) }
    await native.waitForSettleWaiters(1)
    native.releaseLoad("whisper")
    await native.waitForLog("closing whisper")
    #expect(await executor.queueDepths.settleWaiting == 1, "its own orphan still holds it")
    native.releaseClose("whisper")
    #expect(try await native.bounded(settle) == 0)
    #expect(native.closeCount("cohere") == 0, "the Cohere model stays loaded")
    #expect(native.violations.isEmpty)
  }

  @Test("settle stays parked while the quit release is inside a free and completes after it")
  func settleWaitsForTerminationFree() async throws {
    let native = FakeNative(blocksClose: ["m"])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    _ = try await executor.load(modelPath: "m", lane: .heart)
    async let result = Self.release(executor)
    await native.waitForLog("closing m")
    let settle = Task { await executor.awaitSettled(openedOn: .heart) }
    await native.waitForSettleWaiters(1)
    native.releaseClose("m")
    #expect(Self.released(await result) == 1)
    #expect(try await native.bounded(settle) == 0)
    #expect(native.violations.isEmpty)
  }

  @Test("a cancelled queued load that pump discards wakes heart settle with no later work")
  func pumpDiscardWakesSettle() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    let queuedLoad = OSAllocatedUnfairLock<Task<TranscribeCppExecutor.ModelHandle, any Error>?>(
      initialState: nil)
    let armed = OSAllocatedUnfairLock(initialState: false)
    // Runs on the actor inside `complete`'s announce: the decode has just ended and the load
    // is still queued. Cancelling here latches the request before `pump` looks at it, while
    // the cancellation handler's hop to the actor cannot run yet, so `pump` must discard it.
    await native.observe(executor) { depths in
      guard depths.heart == 1, !depths.running else { return }
      guard
        armed.withLock({ armed in
          defer { armed = false }
          return armed
        })
      else { return }
      queuedLoad.withLock { $0 }?.cancel()
    }
    let m = try await executor.load(modelPath: "m", lane: .preview)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let load = Task { try await executor.load(modelPath: "x", lane: .heart) }
    queuedLoad.withLock { $0 = load }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    let settle = Task { await executor.awaitSettled(openedOn: .heart) }
    await native.waitForSettleWaiters(1)
    armed.withLock { $0 = true }
    native.release("m")
    #expect(try await native.bounded(settle) == 0)
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(load)
    }
    #expect(try await native.bounded(running).text == "m")
    #expect(native.log == ["enter m", "exit m"], "the discarded load never reached native code")
    #expect(native.violations.isEmpty)
  }

  @Test("a queued load removed by its cancellation handler wakes heart settle with no later work")
  func cancelledQueuedLoadWakesSettle() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    // Loaded on the preview lane, decoding on the heart lane: it never holds heart settle.
    let m = try await executor.load(modelPath: "m", lane: .preview)
    let running = Task {
      try await executor.transcribe(m, samples: [1], language: nil, lane: .heart)
    }
    await native.waitForArrivals(1)
    let load = Task { try await executor.load(modelPath: "x", lane: .heart) }
    await native.waitForSubmitted(executor: executor, heartQueued: 1)
    let settle = Task { await executor.awaitSettled(openedOn: .heart) }
    await native.waitForSettleWaiters(1)
    // The decode is still running, so `pump` cannot run: the cancellation handler removes it.
    load.cancel()
    #expect(try await native.bounded(settle) == 0)
    native.release("m")
    #expect(try await native.bounded(running).text == "m")
    await #expect(throws: TranscribeCppExecutor.ExecutorError.cancelled) {
      try await native.bounded(load)
    }
    #expect(native.violations.isEmpty)
  }

  @Test("heart preemption dropping a queued preview load wakes preview settle")
  func preemptedPreviewLoadWakesSettle() async throws {
    let native = FakeNative()
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let p = try await executor.load(modelPath: "p", lane: .heart)
    let previewRun = Task {
      try await executor.transcribe(p, samples: [1], language: nil, lane: .preview)
    }
    await native.waitForArrivals(1)
    let previewLoad = Task { try await executor.load(modelPath: "small", lane: .preview) }
    await native.waitForSubmitted(executor: executor, previewQueued: 1)
    let settle = Task { await executor.awaitSettled(openedOn: .preview) }
    await native.waitForSettleWaiters(1)
    let h = Task { try await executor.transcribe(heart, samples: [2], language: nil, lane: .heart) }
    #expect(try await native.bounded(settle) == 0)
    await #expect(throws: TranscribeCppExecutor.ExecutorError.preempted) {
      try await native.bounded(previewLoad)
    }
    _ = try? await native.bounded(previewRun)
    await native.waitForArrivals(2)
    native.release("turbo")
    #expect(try await native.bounded(h).text == "turbo")
    #expect(native.violations.isEmpty)
  }
}

// MARK: - Fake native boundary

/// Shared state for every fake session: occupancy is measured ACROSS sessions, because the
/// executor's promise is one native call at a time for all models.
private final class FakeNative: @unchecked Sendable {
  private let lock = NSLock()
  private var _inside = 0
  private var _peak = 0
  private var _arrivals = 0
  private var _exits = 0
  private var _log: [String] = []
  private var _samples: [[Float]] = []
  private var sessions: [String: FakeSession] = [:]
  private var waiters: [(id: UUID, met: () -> Bool, resume: CheckedContinuation<Void, Never>)] = []
  let ignoresAbort: Set<String>
  /// Loads that block inside native code until `releaseLoad` (or a deadline) frees them.
  private let loadGates: [String: DispatchSemaphore]
  /// What a model's successful run returns; by default its name as text, with no segments.
  let results: [String: TranscribeCppRunResult]
  /// #3849: frees that block inside native code until `releaseClose` (or a deadline).
  private let closeGates: [String: DispatchSemaphore]
  /// #5414: the family a model's session reports; Whisper unless named.
  let families: [String: TranscribeCppModelFamily]

  init(
    ignoresAbort: Set<String> = [], blocksLoad: Set<String> = [],
    blocksClose: Set<String> = [], results: [String: TranscribeCppRunResult] = [:],
    families: [String: TranscribeCppModelFamily] = [:]
  ) {
    self.ignoresAbort = ignoresAbort
    self.results = results
    self.families = families
    self.loadGates = Dictionary(
      uniqueKeysWithValues: blocksLoad.map { ($0, DispatchSemaphore(value: 0)) })
    self.closeGates = Dictionary(
      uniqueKeysWithValues: blocksClose.map { ($0, DispatchSemaphore(value: 0)) })
  }

  func releaseLoad(_ name: String) { loadGates[name]?.signal() }
  func releaseClose(_ name: String) { closeGates[name]?.signal() }

  /// Called on the native queue by `FakeSession.close()`: a gated free parks here.
  func waitForCloseGate(_ name: String) {
    guard let gate = closeGates[name] else { return }
    record("closing \(name)")
    if !releasedAll { gate.wait() }
  }

  /// Misuse the executor must never cause: a call on a freed session, a second free, or a
  /// free while a native call is inside.
  var violations: [String] {
    lock.withLock {
      _log.filter {
        $0.hasPrefix("use after close") || $0.hasPrefix("double close")
          || $0.hasPrefix("close during run")
      }
    }
  }

  var makeSession: @Sendable (String) throws -> any TranscribeCppEngineSession {
    { [self] path in
      if let gate = loadGates[path] {
        record("load \(path)")
        if !releasedAll { gate.wait() }
      }
      let session = FakeSession(name: path, native: self)
      lock.withLock { sessions[path] = session }
      return session
    }
  }

  var inside: Int { lock.withLock { _inside } }
  var peakInside: Int { lock.withLock { _peak } }
  var log: [String] { lock.withLock { _log } }
  var samplesSeen: [[Float]] { lock.withLock { _samples } }
  func abortCount(_ name: String) -> Int {
    lock.withLock { _log.filter { $0 == "abort \(name)" }.count }
  }
  func closeCount(_ name: String) -> Int {
    lock.withLock { _log.filter { $0 == "close \(name)" }.count }
  }
  func abortPending(_ name: String) -> Bool { lock.withLock { sessions[name]?.abortFlag ?? false } }

  func release(_ name: String) {
    let session = lock.withLock { sessions[name] }
    session?.gate.signal()
  }

  // Called on the executor's native queue. Counted inside the lock that also parks, so
  // "arrived" and "releasable" are published together (test-timing.md #3134).
  func enter(_ session: FakeSession, samples: [Float]) {
    lock.withLock {
      _inside += 1
      _peak = max(_peak, _inside)
      _arrivals += 1
      _log.append("enter \(session.name)")
      _samples.append(samples)
    }
    notify()
  }

  func exit(_ session: FakeSession) {
    lock.withLock {
      _inside -= 1
      _exits += 1
      _log.append("exit \(session.name)")
    }
    notify()
  }

  func record(_ line: String) {
    lock.withLock { _log.append(line) }
    notify()
  }

  private func notify() {
    lock.lock()
    let ready = waiters.filter { $0.met() }
    waiters.removeAll { $0.met() }
    lock.unlock()
    for waiter in ready { waiter.resume.resume() }
  }

  func waitForArrivals(
    _ count: Int, deadline: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await waitUntil(deadline: deadline, sourceLocation: sourceLocation) { self._arrivals >= count }
  }

  func waitForExits(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
    await waitUntil(sourceLocation: sourceLocation) { self._exits >= count }
  }

  func waitForInside(sourceLocation: SourceLocation = #_sourceLocation) async {
    await waitUntil(sourceLocation: sourceLocation) { self._inside == 1 }
  }

  func waitForAbort(_ name: String, sourceLocation: SourceLocation = #_sourceLocation) async {
    await waitUntil(sourceLocation: sourceLocation) { self._log.contains("abort \(name)") }
  }

  func waitForLog(_ line: String, sourceLocation: SourceLocation = #_sourceLocation) async {
    await waitUntil(sourceLocation: sourceLocation) { self._log.contains(line) }
  }

  private var _depths = TranscribeCppExecutor.QueueDepths(heart: 0, preview: 0, running: false)

  /// #3849: waits for the executor to announce `count` parked settle callers.
  func waitForSettleWaiters(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async {
    await waitUntil(sourceLocation: sourceLocation) { self._depths.settleWaiting >= count }
  }

  /// Subscribes to the executor's synchronous state announcements (its test seam). `also`
  /// runs on the actor inside the same announcement, after the fake has recorded it.
  func observe(
    _ executor: TranscribeCppExecutor,
    also: (@Sendable (TranscribeCppExecutor.QueueDepths) -> Void)? = nil
  ) async {
    await executor.setStateObserver { [self] depths in
      lock.withLock { _depths = depths }
      notify()
      also?(depths)
    }
  }

  /// Waits for the executor's own queue state, announced by the executor itself.
  func waitForSubmitted(
    executor: TranscribeCppExecutor, heartQueued: Int = 0, previewQueued: Int = 0,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await waitUntil(sourceLocation: sourceLocation) {
      self._depths.heart >= heartQueued && self._depths.preview >= previewQueued
    }
  }

  private func waitUntil(
    deadline: Duration = .seconds(5), sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping () -> Bool
  ) async {
    let id = UUID()
    let timeout = Task {
      try? await Task.sleep(for: deadline)  // deadline-fallback: bounds the signal wait
      self.giveUp(id, sourceLocation: sourceLocation)
    }
    await withCheckedContinuation { continuation in
      lock.lock()
      if condition() {
        lock.unlock()
        continuation.resume()
      } else {
        waiters.append((id, condition, continuation))
        lock.unlock()
      }
    }
    timeout.cancel()
  }

  /// Awaits a task's result with a deadline that does not depend on the task finishing: the
  /// first of the result and the deadline wins a one-shot waiter. On expiry it records an
  /// issue, releases every blocked native call and throws `DeadlineExpired`, so a broken
  /// executor makes the test fail, never hang.
  func bounded<T: Sendable, F: Error>(
    _ task: Task<T, F>, deadline: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> T {
    let waiter = OneShot<Result<T, any Error>>()
    let watch = Task { waiter.fulfil(await task.result.mapError { $0 as any Error }) }
    let timeout = Task {
      try? await Task.sleep(for: deadline)  // deadline-fallback: bounds the request's own completion
      waiter.fulfil(.failure(DeadlineExpired()))
    }
    let result = await waiter.value()
    watch.cancel()
    timeout.cancel()
    if case .failure(let error) = result, error is DeadlineExpired {
      Issue.record("the task never completed", sourceLocation: sourceLocation)
      releaseEverything()
    }
    return try result.get()
  }

  /// Unblocks every native call, now and later: used only when a deadline expired.
  func releaseEverything() {
    let all = lock.withLock { () -> [FakeSession] in
      _released = true
      return Array(sessions.values)
    }
    for session in all { for _ in 0..<64 { session.gate.signal() } }
    for gate in loadGates.values { for _ in 0..<64 { gate.signal() } }
    for gate in closeGates.values { for _ in 0..<64 { gate.signal() } }
  }

  private var _released = false
  var releasedAll: Bool { lock.withLock { _released } }

  private func giveUp(_ id: UUID, sourceLocation: SourceLocation) {
    lock.lock()
    let pending = waiters.filter { $0.id == id }
    waiters.removeAll { $0.id == id }
    lock.unlock()
    guard !pending.isEmpty else { return }
    Issue.record("the expected native signal never arrived", sourceLocation: sourceLocation)
    for waiter in pending { waiter.resume.resume() }
    releaseEverything()
  }
}

private final class FakeSession: TranscribeCppEngineSession, @unchecked Sendable {
  let name: String
  unowned let native: FakeNative
  let capabilities: TranscribeCppModelCapabilities
  let gate = DispatchSemaphore(value: 0)
  private let lock = NSLock()
  private var _abort = false
  /// #3849: freed sessions stay freed; the executor must never use or free one again.
  private var _closed = false
  /// #3849: the real language detection does not poll the abort flag (plan P7).
  private var _inDetection = false
  var abortFlag: Bool { lock.withLock { _abort } }

  init(name: String, native: FakeNative) {
    self.name = name
    self.native = native
    self.capabilities = TranscribeCppModelCapabilities(family: native.families[name] ?? .whisper)
  }

  func requestAbort() {
    lock.withLock { _abort = true }
    native.record("abort \(name)")
    // An honouring native call stops at its next poll: wake it. Detection never polls.
    if !native.ignoresAbort.contains(name), !lock.withLock({ _inDetection }) { gate.signal() }
  }

  func clearAbort() { lock.withLock { _abort = false } }

  /// Blocks like a run but ignores aborts, as `transcribe_whisper_detect_language` does.
  func detectLanguage(samples: [Float]) throws -> TranscribeCppLanguageObservation {
    checkOpen()
    lock.withLock { _inDetection = true }
    native.enter(self, samples: samples)
    if !native.releasedAll { gate.wait() }
    native.exit(self)
    lock.withLock { _inDetection = false }
    return TranscribeCppLanguageObservation(code: "en", logProb: -0.01)
  }

  private func checkOpen() {
    if lock.withLock({ _closed }) { native.record("use after close \(name)") }
  }

  func run(
    samples: [Float], language: String?, wordTimes: Bool, onProgress: ((Int64, Int64) -> Void)?,
    onInferenceEntered: (() -> Void)?, shouldStop: (() -> Bool)?
  ) throws -> TranscribeCppRunResult {
    checkOpen()
    if shouldStop?() == true { throw FakeAbort() }
    if capabilities.family == .cohereV2 { native.record("word times \(wordTimes)") }
    onInferenceEntered?()
    native.enter(self, samples: samples)
    if !native.releasedAll { gate.wait() }
    let aborted = abortFlag && !native.ignoresAbort.contains(name)
    native.exit(self)
    if aborted { throw FakeAbort() }
    return native.results[name]
      ?? TranscribeCppRunResult(text: name, detectedLanguage: nil, segments: [])
  }

  func close() {
    if lock.withLock({ _closed }) {
      native.record("double close \(name)")
      return
    }
    if native.inside > 0 { native.record("close during run \(name)") }
    native.waitForCloseGate(name)
    lock.withLock { _closed = true }
    native.record("close \(name)")
  }
}

private struct FakeAbort: Error {}

private struct DeadlineExpired: Error {}

/// A value set at most once; `value()` waits for it. The first `fulfil` wins.
private final class OneShot<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value?
  private var waiter: CheckedContinuation<Value, Never>?

  func fulfil(_ value: Value) {
    lock.lock()
    guard stored == nil else {
      lock.unlock()
      return
    }
    stored = value
    let waiting = waiter
    waiter = nil
    lock.unlock()
    waiting?.resume(returning: value)
  }

  func value() async -> Value {
    await withCheckedContinuation { continuation in
      lock.lock()
      if let stored {
        lock.unlock()
        continuation.resume(returning: stored)
      } else {
        waiter = continuation
        lock.unlock()
      }
    }
  }
}

// MARK: - #3735 Chunk 9: the Universal preview yields to the heart

/// The Universal Live Preview's rolling session and runtime over a REAL executor (fake native
/// sessions): live-preview.md RULE: universal-preview-engine-safety invariant 4.
///
/// **What the user sees when this fails:** with the on-screen preview running, the final
/// dictation waits behind a preview decode (slower text after Stop), two models run on the GPU
/// at once, or the pill shows words from a decode the heart interrupted.
@Suite("Universal preview yields to the heart (#3735)", .serialized, .tags(.productOutcome))
struct TranscribeCppPreviewPriorityTests {

  /// Forwards to one test executor, so the runtime's real lane choices reach real scheduling.
  private struct ExecutorDriver: WhisperExecutorDriving {
    typealias Handle = TranscribeCppExecutor.ModelHandle
    let executor: TranscribeCppExecutor
    func load(modelPath: String, lane: TranscribeCppExecutor.Lane) async throws -> Handle {
      try await executor.load(modelPath: modelPath, lane: lane)
    }
    func detectLanguage(_ handle: Handle, samples: [Float], lane: TranscribeCppExecutor.Lane)
      async throws -> TranscribeCppLanguageObservation
    {
      try await executor.detectLanguage(handle, samples: samples, lane: lane)
    }
    func transcribe(
      _ handle: Handle, samples: [Float], language: String?, lane: TranscribeCppExecutor.Lane,
      onInferenceEntered: (@Sendable () -> Void)?, onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> TranscribeCppRunResult {
      try await executor.transcribe(
        handle, samples: samples, language: language, lane: lane, onProgress: onProgress,
        onInferenceEntered: onInferenceEntered)
    }
    func waitForDrain(_ handle: Handle) async { await executor.waitForDrain(handle) }
    func unload(_ handle: Handle) async { await executor.unload(handle) }
    func awaitSettled(openedOn lane: TranscribeCppExecutor.Lane) async -> Int {
      await executor.awaitSettled(openedOn: lane)
    }
  }

  /// Texts the preview publishes, with a signal for the first one.
  private final class Published: @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String] = []
    private var waiter: CheckedContinuation<Void, Never>?
    var all: [String] { lock.withLock { texts } }
    func append(_ text: String) {
      let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
        texts.append(text)
        defer { waiter = nil }
        return waiter
      }
      w?.resume()
    }
    func first() async {
      await withCheckedContinuation { c in
        let now = lock.withLock { () -> Bool in
          if !texts.isEmpty { return true }
          waiter = c
          return false
        }
        if now { c.resume() }
      }
    }
  }

  private static let small = "small"
  private static let heard = TranscribeCppRunResult(
    text: "Hello there.", detectedLanguage: nil,
    segments: [TranscribeCppSegment(startMs: 0, endMs: 1_100, text: "Hello there.")])
  /// 1.0 s of tone then 0.2 s of silence (19_200 samples). #3801: the preview's results pass the
  /// silent-tail filter, which needs room quieter than the speech to tell voice from silence;
  /// an unbroken tone would classify its own fake segment as unvoiced.
  private static let speech: [Float] = (0..<19_200).map {
    $0 < 16_000 ? Float(sin(Double($0) * 0.05)) * 0.2 : 0
  }

  private static func runtime(
    _ executor: TranscribeCppExecutor, residency: TranscribeCppPreviewResidency = .init()
  ) -> TranscribeCppPreviewRuntime {
    TranscribeCppPreviewRuntime(
      driver: ExecutorDriver(executor: executor), modelPath: small, isAdmitted: { true },
      cadence: .milliseconds(1), residency: residency)
  }

  /// A bounded wait (the rolling tests' deadline helper: expiry fails the test, never hangs).
  /// Expiry releases every native call, so work the expired step left parked returns (#3808).
  private static func within(
    _ what: String, _ native: FakeNative, sourceLocation: SourceLocation = #_sourceLocation,
    _ ready: @escaping @Sendable () async -> Void
  ) async {
    await TranscribeCppRollingSessionTests.within(
      what, sourceLocation: sourceLocation, onExpiry: { native.releaseEverything() }, ready)
  }

  @Test(
    "a heart request aborts the running preview decode, runs after its native return, and the preview shows nothing from it"
  )
  func heartPreemptsThePreview() async throws {
    let native = FakeNative(results: [Self.small: Self.heard])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    let published = Published()
    let session = try await Self.runtime(executor).makeSession(
      language: "en", hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session.start { (Self.speech, Self.speech.count) }
    await native.waitForArrivals(1)
    #expect(native.log == ["enter small"], "control: the preview decode is inside native code")

    let h = Task {
      try await executor.transcribe(heart, samples: [1], language: "en", lane: .heart)
    }
    await native.waitForAbort(Self.small)
    await native.waitForArrivals(2)
    // The aborted preview run returned BEFORE the heart run entered: never two at once.
    #expect(
      Array(native.log.prefix(4)) == ["enter small", "abort small", "exit small", "enter turbo"])
    #expect(published.all.isEmpty, "a preempted decode must publish nothing")
    native.release("turbo")
    #expect(try await native.bounded(h).text == "turbo")

    // The preview resumes on its next cycle and publishes the retried audio.
    await native.waitForArrivals(3)
    native.release(Self.small)
    await Self.within("the retried decode's text", native) { await published.first() }
    #expect(published.all == ["Hello there."])
    await Self.within("the preview's stop", native) { await session.cancel() }
    #expect(native.peakInside == 1)
  }

  @Test(
    "while heart work runs the preview never enters native code; it decodes once the heart is done")
  func previewRefusedWhileTheHeartRuns() async throws {
    let native = FakeNative(results: [Self.small: Self.heard])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let heart = try await executor.load(modelPath: "turbo", lane: .heart)
    // Prepared before the heart works, as the app prepares it before recording: a preview LOAD
    // while heart work runs is refused too (`heartBusy`), which is the same rule.
    let runtime = Self.runtime(executor)
    try await runtime.ensureLoaded()
    let h = Task {
      try await executor.transcribe(heart, samples: [1], language: "en", lane: .heart)
    }
    await native.waitForArrivals(1)

    let published = Published()
    let session = try await runtime.makeSession(
      language: nil, hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session.start { (Self.speech, Self.speech.count) }
    let rolling = try #require(session as? TranscribeCppRollingSession)
    // Three refused cycles: the executor answered `heartBusy` without queueing anything.
    await Self.within("three refused cycles", native) { await rolling.cyclesCompleted(reach: 3) }
    #expect(native.log == ["enter turbo"], "no preview decode while the heart works")
    #expect(published.all.isEmpty)

    native.release("turbo")
    _ = try await native.bounded(h)
    await native.waitForArrivals(2)
    native.release(Self.small)
    await Self.within("the first preview text", native) { await published.first() }
    #expect(published.all == ["Hello there."])
    await Self.within("the preview's stop", native) { await session.cancel() }
  }

  @Test("the preview never shows an invented sentence that sits on the trailing silence (#3801)")
  func previewDropsSilentTail() async throws {
    // 1 s of tone, then 1 s of silence; the fake native result adds "Thank you." over the
    // silence, which the native boundary's silent-tail filter removes before publication.
    let audio: [Float] = (0..<32_000).map { $0 < 16_000 ? Float(sin(Double($0) * 0.05)) * 0.2 : 0 }
    let invented = TranscribeCppRunResult(
      text: "Hello there. Thank you.", detectedLanguage: nil,
      segments: [
        TranscribeCppSegment(startMs: 0, endMs: 1_000, text: "Hello there."),
        TranscribeCppSegment(startMs: 1_500, endMs: 2_000, text: "Thank you."),
      ])
    let native = FakeNative(results: [Self.small: invented])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let published = Published()
    let session = try await Self.runtime(executor).makeSession(
      language: "en", hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session.start { (audio, audio.count) }
    await native.waitForArrivals(1)
    native.release(Self.small)
    await Self.within("the first preview text", native) { await published.first() }
    #expect(published.all.first == "Hello there.")
    await Self.within("the preview's stop", native) { await session.cancel() }
  }

  @Test("stopping the preview aborts its decode and returns only after the native run ended")
  func stopJoinsTheNativeReturn() async throws {
    let native = FakeNative(results: [Self.small: Self.heard])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let published = Published()
    let session = try await Self.runtime(executor).makeSession(
      language: "en", hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session.start { (Self.speech, Self.speech.count) }
    await native.waitForArrivals(1)
    await Self.within("the preview's stop", native) { await session.cancel() }
    // Cancel returned: the aborted run had already exited native code.
    #expect(native.log == ["enter small", "abort small", "exit small"])
    #expect(native.inside == 0)
    #expect(published.all.isEmpty)
  }

  @Test(
    "a meeting release lets the running preview decode return, then frees the model once (#3973)")
  func meetingReleaseWaitsForTheDecode() async throws {
    let native = FakeNative(results: [Self.small: Self.heard])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let residency = TranscribeCppPreviewResidency()
    let runtime = Self.runtime(executor, residency: residency)
    let published = Published()
    let session = try await runtime.makeSession(
      language: "en", hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session.start { (Self.speech, Self.speech.count) }
    await native.waitForArrivals(1)
    let release = await runtime.beginRelease()
    native.release(Self.small)
    await Self.within("the release", native) { await release.value }
    // The run was never aborted: it returned, and only then was its model freed.
    #expect(native.log == ["enter small", "exit small", "close small"])
    #expect(native.violations.isEmpty)
    #expect(residency.loadedCount == 0)
    await Self.within("the preview's stop", native) { await session.cancel() }
    #expect(native.log.filter { $0.hasPrefix("enter") }.count == 1, "no decode after the release")
  }

  @Test(
    "the preview model loads on the preview lane, decodes with padding, and is freed once when released"
  )
  func previewLaneLoadAndRelease() async throws {
    let native = FakeNative(results: [Self.small: Self.heard])
    let executor = TranscribeCppExecutor(makeSession: native.makeSession)
    await native.observe(executor)
    let residency = TranscribeCppPreviewResidency()
    var runtime: TranscribeCppPreviewRuntime?
    do {  // `held` ends with this scope, so `runtime` below is the last strong reference
      let held = Self.runtime(executor, residency: residency)
      async let first: Void = held.ensureLoaded()
      async let second: Void = held.ensureLoaded()
      _ = try await (first, second)
      runtime = held
    }
    #expect(residency.loadedCount == 1, "one load, however often and however concurrently asked")
    let published = Published()
    var session: (any WhisperIncrementalSession)? = try await runtime?.makeSession(
      language: "en", hypothesisRetentionLimit: 2_000, onHypothesis: published.append,
      onAudioReleased: { _ in })
    await session?.start { (Self.speech, Self.speech.count) }
    await native.waitForArrivals(1)
    // The window plus 0.5 s of trailing silence, like the heart's decodes.
    #expect(native.samplesSeen.first?.count == Self.speech.count + 8_000)
    native.release(Self.small)
    await Self.within("the first preview text", native) { await published.first() }
    await Self.within("the preview's stop", native) { [session] in
      await session?.cancel()
    }
    runtime = nil
    #expect(native.closeCount(Self.small) == 0, "a session still holds the runtime and its model")

    session = nil
    await Self.within("the released model's free", native) { await residency.waitUntilNoneLoaded() }
    #expect(native.closeCount(Self.small) == 1)
    #expect(residency.loadedCount == 0)
  }
}
