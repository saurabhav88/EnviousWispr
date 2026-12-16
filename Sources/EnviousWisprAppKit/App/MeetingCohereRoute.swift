import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// Which copy of one Cohere size an EnviousMeet final-pass engine operation decodes on (#5414),
/// and the acquisition and release that choice needs. Built per pass by `MeetingWiring.makeJob`
/// when the pass resolved to `model`. The behaviour is `MeetingWhisperRoute`'s.
///
/// **Same model, one copy.** When dictation's active model is this size, the operation decodes on
/// dictation's loaded model at PREVIEW priority: a dictation meanwhile preempts it at once, and
/// the meeting runs the operation again afterwards (`MeetingEngineYield`). Otherwise it loads the
/// meeting's own copy and unloads it at the end of the operation. The comparison is the model,
/// never the engine family: Large and Small are one family, and a meeting written by one must
/// never decode on the other.
///
/// Every wait runs with nothing held, and a new operation starts only when no dictation runs or
/// waits for its turn (#3973 C1).
@MainActor
final class MeetingCohereRoute: MeetingFinalEngineRoute {
  enum Route: Equatable {
    case shared
    case own
  }

  struct Dependencies {
    /// The final-pass admission (`MeetingWiring.admission`).
    var isAdmitted: @MainActor () -> Bool
    var isDictationIdle: @MainActor () -> Bool
    var isSwitchSettled: @MainActor () -> Bool
    /// The model dictation runs now.
    var activeModel: @MainActor () -> SpeechModelID
    var wakes: MeetingWakeSignal
    /// The shared engine lease, read only: a meeting operation starts when no one holds it and
    /// no dictation waits for its turn.
    var admission: EngineAdmissionAccess
    /// Dictation's readiness drive: loads dictation's model when Cohere is the active engine.
    var ensureDictationReady: @MainActor () async -> MeetingParakeetRoute.Readiness
    /// The size's admitted model file, or nil when it is not downloaded, not admitted or being
    /// removed now (read live, never cached). The pass never downloads.
    var modelPath: @MainActor (SpeechModelID) async -> String?
    /// The size's model name and revision, for checkpoint identity.
    var modelIdentity: @MainActor (SpeechModelID) -> String?
    /// Yields when dictation holds another size by the time it decodes.
    var transcribeShared:
      @MainActor (_ model: SpeechModelID, _ samples: [Float], _ language: String?) async throws ->
        ASRResult
    var disarmEngineTimers: @MainActor () -> Void
    var rearmEngineTimers: @MainActor () -> Void
    var ownLoad: @MainActor (_ model: SpeechModelID, _ modelPath: String) async throws -> Void
    var ownTranscribe:
      @MainActor (_ samples: [Float], _ language: String?) async throws -> ASRResult
    var ownUnload: @MainActor () async -> Void
    /// Told when the own copy is gone, so a switch it held can proceed.
    var ownResidencyEnded: @MainActor () -> Void
    var log: @MainActor (String) -> Void
  }

  let model: SpeechModelID
  private let deps: Dependencies
  private(set) var route: Route?
  /// From the moment this pass chooses its own copy until that copy is unloaded.
  private var ownActive = false
  private var sharedTimersDisarmed = false
  private var meetingID = "-"
  private var reportingDictationWait = false

  var onWaitingForDictation: (@MainActor (Bool) -> Void)?

  init(model: SpeechModelID, dependencies: Dependencies) {
    precondition(model.family == .cohere, "not a Cohere model: \(model)")
    self.model = model
    deps = dependencies
  }

  func beginPass(meetingID: UUID?, meetingSeconds: Int) {
    self.meetingID = meetingID?.uuidString ?? "-"
  }

  var isOwnModelResident: Bool { ownActive }

  var engineIdentity: String? { route == nil ? nil : deps.modelIdentity(model) }

  // MARK: - Job dependencies

  /// The job's `beginModelUse`. Throws only `CancellationError` or `JobError.engineUnavailable`.
  func acquire() async throws {
    while true {
      let ready: @MainActor () -> Bool = {
        [isAdmitted = deps.isAdmitted, holder = deps.admission.currentHolder,
        reserved = deps.admission.hasPendingReservation, settled = deps.isSwitchSettled] in
        isAdmitted() && holder() == nil && !reserved() && settled()
      }
      try await wait(until: ready)
      guard await deps.modelPath(model) != nil else {
        throw MeetingTranscriptionJob.JobError.engineUnavailable("model_not_installed")
      }
      if deps.activeModel() == model {
        let readiness = try await readinessUnlessCancelled()
        try Task.checkCancellation()
        // Re-checked in the same main-actor step that takes the route or gives up: a dictation, or
        // a switch to another model, can end dictation's load, which says nothing about this model.
        guard ready(), deps.activeModel() == model else { continue }
        switch readiness {
        case .ready: break
        case .notInstalled:
          throw MeetingTranscriptionJob.JobError.engineUnavailable("model_not_installed")
        case .notReady:
          throw MeetingTranscriptionJob.JobError.engineUnavailable("model_not_ready")
        }
        route = .shared
        deps.disarmEngineTimers()
        sharedTimersDisarmed = true
        deps.log(
          "meeting engine route=cohere_shared claimed model=\(model.rawValue) meeting=\(meetingID)")
        return
      }
      ownActive = true
      guard ready(), deps.activeModel() != model else {
        ownActive = false
        deps.ownResidencyEnded()
        continue
      }
      route = .own
      deps.log(
        "meeting engine route=cohere_own model=\(model.rawValue) meeting=\(meetingID)")
      return
    }
  }

  func loadEngine() async throws {
    switch route {
    case .shared: break
    case .own:
      guard let path = await deps.modelPath(model) else {
        throw MeetingTranscriptionJob.JobError.engineUnavailable("model_not_installed")
      }
      try await deps.ownLoad(model, path)
    case nil:
      throw MeetingWiringError.noModelClaim
    }
  }

  func transcribe(_ samples: [Float], language: String?) async throws -> ASRResult {
    switch route {
    case .shared: try await deps.transcribeShared(model, samples, language)
    case .own: try await deps.ownTranscribe(samples, language)
    case nil: throw MeetingWiringError.noModelClaim
    }
  }

  func unloadEngine() async {
    switch route {
    case .shared: releaseShared()
    case .own: await deps.ownUnload()
    case nil: break
    }
  }

  /// Idempotent; also reached without `unloadEngine` when a load fails.
  func endModelUse() async {
    switch route {
    case .shared:
      releaseShared()
      deps.log(
        "meeting engine route=cohere_shared released model=\(model.rawValue) meeting=\(meetingID)")
    case .own:
      await deps.ownUnload()
      ownActive = false
      deps.ownResidencyEnded()
      deps.log(
        "meeting engine route=cohere_own released model=\(model.rawValue) meeting=\(meetingID)")
    case nil: break
    }
    route = nil
  }

  /// After a load or decode gave way to dictation: waits, holding nothing, until dictation is
  /// idle.
  func waitForEngineAvailability() async throws {
    let isDictationIdle = deps.isDictationIdle
    try await wait(until: { isDictationIdle() })
  }

  // MARK: - Internals

  private func releaseShared() {
    guard sharedTimersDisarmed else { return }
    sharedTimersDisarmed = false
    // This route holds no lease, so another use (a dictation, Transcribe a File) may have
    // taken the engine during the operation. Whoever holds it, or a dictation waiting for its
    // turn, re-arms the timers itself: re-arming them here could unload the model under it.
    guard deps.admission.currentHolder() == nil, !deps.admission.hasPendingReservation() else {
      return
    }
    deps.rearmEngineTimers()
  }

  /// Dictation's readiness drive, but a cancelled pass stops waiting at once (the drive can be
  /// dictation's own model load, which finishes by itself; its answer is then dropped).
  private func readinessUnlessCancelled() async throws -> MeetingParakeetRoute.Readiness {
    try Task.checkCancellation()
    let ensure = deps.ensureDictationReady
    let slot = OnceSlot<MeetingParakeetRoute.Readiness?>()
    let answer = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        slot.arm(continuation)
        Task { @MainActor in slot.resolve(await ensure()) }
      }
    } onCancel: {
      slot.resolve(nil)
    }
    guard let answer else { throw CancellationError() }
    return answer
  }

  /// Waits, with nothing held, until `condition` holds, reporting "Paused while you dictate"
  /// while the wait is for a dictation.
  private func wait(until condition: @escaping @MainActor () -> Bool) async throws {
    defer { reportDictationWait(false) }
    while !condition() {
      let dictating = !deps.isDictationIdle()
      reportDictationWait(dictating)
      let isDictationIdle = deps.isDictationIdle
      await MeetingWorkAdmission.waitUntil(
        { condition() || isDictationIdle() == dictating }, wakes: deps.wakes)
      try Task.checkCancellation()
    }
    try Task.checkCancellation()
  }

  private func reportDictationWait(_ waiting: Bool) {
    guard waiting != reportingDictationWait else { return }
    reportingDictationWait = waiting
    onWaitingForDictation?(waiting)
  }
}
