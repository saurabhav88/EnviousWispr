import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprWordCheck
@preconcurrency import FluidAudio
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio

/// Proves heavy model, encoder, and VAD resources are destroyed off the main thread
/// even when `@MainActor` owners drop the last strong reference (#4927, #4972, #5099, #5165).
/// **When this fails, ARC destructors for Qwen3.5/MLX, Core ML models, and tokenizers run
/// synchronously on the main thread and cause 2s+ app hangs.**
@Suite("Off-main model & tokenizer teardown (#4927)", .tags(.productOutcome))
struct OffMainModelTeardownTests {

  private final class DeinitSignal: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<CheckedContinuation<Bool?, Never>?>(initialState: nil)
    private let recorded = OSAllocatedUnfairLock<Bool?>(initialState: nil)

    func fire(isMainThread: Bool) {
      let waiter = lock.withLock { slot -> CheckedContinuation<Bool?, Never>? in
        recorded.withLock { $0 = isMainThread }
        let c = slot
        slot = nil
        return c
      }
      waiter?.resume(returning: isMainThread)
    }

    func waitForDeinitThread(
      named event: String = "deinit", timeout: Duration = .seconds(5)
    ) async -> Bool {
      if let already = recorded.withLock({ $0 }) { return already }
      let result: Bool? = await withCheckedContinuation { continuation in
        let early = lock.withLock { slot -> Bool? in
          if let done = recorded.withLock({ $0 }) { return done }
          slot = continuation
          return nil
        }
        if let early {
          continuation.resume(returning: early)
          return
        }
        Task {
          // deadline-fallback: fail loudly naming missing event instead of hanging on leak.
          try? await Task.sleep(for: timeout)
          let timedOut = lock.withLock { slot -> CheckedContinuation<Bool?, Never>? in
            let c = slot
            slot = nil
            return c
          }
          timedOut?.resume(returning: nil)
        }
      }
      guard let result else {
        Issue.record("Timed out after \(timeout) waiting for \(event) off-main teardown signal")
        return true
      }
      return result
    }
  }

  private static func awaitFirst<T: Sendable>(
    _ stream: AsyncStream<T>,
    named event: String,
    timeout: Duration = .seconds(5)
  ) async -> T? {
    await withTaskGroup(of: T?.self) { group in
      group.addTask {
        for await value in stream { return value }
        return nil
      }
      group.addTask {
        // deadline-fallback: fail loudly naming missing event instead of hanging.
        try? await Task.sleep(for: timeout)
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      if first == nil {
        Issue.record("Timed out after \(timeout) waiting for \(event)")
      }
      return first
    }
  }

  private final class ProbeClassifier: OutputClassifierProtocol, @unchecked Sendable {
    private let signal: DeinitSignal
    init(signal: DeinitSignal) { self.signal = signal }
    func score(input: String, polished: String) async throws -> Double { 0.0 }
    deinit { signal.fire(isMainThread: Thread.isMainThread) }
  }

  private final class ProbeEncoder: SettingsSearchQueryEncoding {
    private let signal: DeinitSignal
    init(signal: DeinitSignal) { self.signal = signal }
    func encode(_ text: String) throws -> [Float] { [1, 0, 0] }
    deinit { signal.fire(isMainThread: Thread.isMainThread) }
  }

  private final class ProbeStreamingVad: StreamingVad, @unchecked Sendable {
    struct UnusedError: Error {}
    private let signal: DeinitSignal
    init(signal: DeinitSignal) { self.signal = signal }
    func processStreamingChunk(
      _ audioChunk: [Float],
      state: VadStreamState,
      config: VadSegmentationConfig,
      returnSeconds: Bool,
      timeResolution: Int
    ) async throws -> VadStreamResult {
      throw UnusedError()
    }
    deinit { signal.fire(isMainThread: Thread.isMainThread) }
  }

  @Test("OutputClassifierHolder.release() destroys classifier off the main thread")
  @MainActor
  func outputClassifierReleasedOffMainThread() async {
    let signal = DeinitSignal()
    let holder = OutputClassifierHolder()
    let outcome = await holder.beginLoadIfNeeded { ProbeClassifier(signal: signal) }
    #expect(outcome == .succeeded)
    #expect(holder.release())
    let ranOnMain = await signal.waitForDeinitThread()
    #expect(!ranOnMain)
  }

  @Test("SettingsSearchMeaningWorker dropped on MainActor destroys encoder off the main thread")
  @MainActor
  func settingsSearchWorkerDroppedOnMainDestroysOffMain() async {
    let signal = DeinitSignal()
    let places = SettingsSearchPlaceVectors(
      dimension: 3, rowCount: 1, textsSHA256: "t",
      entries: ["a": .init(main: ["en": 0], languages: [:])], rows: [1, 0, 0])
    var worker: SettingsSearchMeaningWorker? = SettingsSearchMeaningWorker {
      .init(
        encoder: ProbeEncoder(signal: signal),
        placeVectors: places,
        selfTest: [.init(query: "reference", vector: [1, 0, 0])])
    }
    _ = await worker?.ensureLoaded()
    worker = nil
    let ranOnMain = await signal.waitForDeinitThread()
    #expect(!ranOnMain)
  }

  @Test("SilenceDetector dropped on MainActor destroys StreamingVad off the main thread")
  @MainActor
  func silenceDetectorDroppedOnMainDestroysVadOffMain() async throws {
    let signal = DeinitSignal()
    var detector: SilenceDetector? = SilenceDetector(makeStreamingVad: {
      ProbeStreamingVad(signal: signal)
    })
    try await detector?.prepare()
    detector = nil
    let ranOnMain = await signal.waitForDeinitThread()
    #expect(!ranOnMain)
  }

  @Test("OffMainModelTeardown.release clears slot synchronously and awaits worker destruction")
  @MainActor
  func offMainReleaseClearsSlotAndWaitsForWorkerDestruction() async {
    let signal = DeinitSignal()
    var slot: ProbeEncoder? = ProbeEncoder(signal: signal)
    let events = OSAllocatedUnfairLock<[String]>(initialState: [])
    let handle = OffMainModelTeardown.release(&slot) { drop in
      events.withLock { $0.append("before_drop:\(Thread.isMainThread)") }
      drop()
      events.withLock { $0.append("after_drop:\(Thread.isMainThread)") }
    }
    #expect(slot == nil, "originating slot must be cleared before returning ReleaseHandle")
    await handle.wait()
    let ranOnMain = await signal.waitForDeinitThread()
    #expect(!ranOnMain)
    #expect(events.withLock { $0 } == ["before_drop:false", "after_drop:false"])
  }

  @Test("OutputClassifierHolder stale load discards classifier off the main thread")
  @MainActor
  func outputClassifierStaleLoadDiscardsOffMain() async {
    let signal = DeinitSignal()
    let holder = OutputClassifierHolder()
    let entered = AsyncStream<Void>.makeStream()
    let proceed = AsyncStream<Void>.makeStream()
    let task = Task { @MainActor in
      await holder.beginLoadIfNeeded {
        entered.continuation.yield()
        entered.continuation.finish()
        _ = await Self.awaitFirst(proceed.stream, named: "classifier_proceed")
        return ProbeClassifier(signal: signal)
      }
    }
    #expect(
      await Self.awaitFirst(entered.stream, named: "classifier_loader_entry") != nil,
      "classifier loader did not enter before timeout")
    #expect(holder.release())
    proceed.continuation.yield()
    proceed.continuation.finish()
    let outcome = await task.value
    #expect(outcome == .discardedAfterRelease)
    let ranOnMain = await signal.waitForDeinitThread(named: "stale_classifier_deinit")
    #expect(!ranOnMain)
  }

  @Test("KevWordCheckModel failure before MLX admission performs no MLX cleanup")
  func kevFailureBeforeMLXAdmissionPerformsNoMLXCleanup() async throws {
    let child = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
      // deadline-fallback: hung child fails instead of stranding the suite
      DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
        _exit(1)
      }
      let childDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ew-kev-preadmit-\(UUID().uuidString)", isDirectory: true)
      try? FileManager.default.createDirectory(at: childDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: childDir) }
      var threw = false
      do {
        _ = try await KevWordCheckModel(folder: childDir)
      } catch {
        threw = true
      }
      let cleared = KevWordCheckModel.releaseCachedBuffers()
      let line = "kev-preadmit threw=\(threw) mlx_cleared=\(cleared)\n"
      FileHandle.standardOutput.write(Data(line.utf8))
      exit(0)
    }
    let childResult = try #require(child)
    let output = try #require(String(bytes: childResult.standardOutputContent, encoding: .utf8))
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    #expect(lines.contains("kev-preadmit threw=true mlx_cleared=false"))
  }

  @Test("ModelDeliveryHome keeps edit-judge removal fenced while file deletion is pending")
  @MainActor
  func modelDeliveryHomeEditJudgeRemovalFence() async throws {
    let home = ModelDeliveryHome(
      engineMutationScope: .live(
        tryBegin: { true }, end: { true }, wake: {}, onRefused: { _ in }),
      manifestBundle: try ModelDeliveryHomeTests.manifestBundle(),
      appSupportOverride: try ModelDeliveryHomeTests.tempAppSupport()
    )
    guard let handle = home.editJudgeHandle, handle.isEnabled() else { return }
    let deleteStarted = AsyncStream<Void>.makeStream()
    let resumeDelete = AsyncStream<Void>.makeStream()
    home.deleteEditJudgeOverrideForTests = {
      deleteStarted.continuation.yield()
      deleteStarted.continuation.finish()
      _ = await Self.awaitFirst(resumeDelete.stream, named: "resume_judge_delete")
      return false
    }
    let removalTask = Task { @MainActor in
      await home.removeEditJudge()
    }
    let started = await Self.awaitFirst(deleteStarted.stream, named: "edit_judge_delete_start")
    #expect(started != nil, "expected delete override to start")
    #expect(home.isRemovingEditJudge, "reload fence must stay up while file deletion is pending")
    resumeDelete.continuation.yield()
    resumeDelete.continuation.finish()
    let outcome = await removalTask.value
    #expect(outcome == .deliveryRemovalFailed)
    #expect(!home.isRemovingEditJudge, "reload fence clears once removal reports its outcome")
  }
}
