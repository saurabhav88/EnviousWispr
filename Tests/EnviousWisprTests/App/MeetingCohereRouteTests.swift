import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprCore
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #5414: when these fail, a meeting set to Cohere Large is written by dictation's Small (or the
/// other way round), a dictation during a meeting loses the meeting a stretch of its words, or a
/// meeting loads a model that is being removed.
@MainActor
@Suite("Meeting Cohere route", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingCohereRouteTests {
  /// The two copies a meeting may decode on, recorded.
  @MainActor
  final class Engines {
    var active: SpeechModelID = .parakeet
    /// The sizes whose file may be read now.
    var usable: Set<SpeechModelID> = [.cohereLarge, .cohereSmall]
    var events: [String] = []
    var rearms = 0
    /// Answers the next own decodes first, in order; then every decode hears.
    var ownErrors: [any Error] = []
    /// Runs inside dictation's readiness drive, before it answers.
    var onReady: (() -> Void)?
    /// What dictation's readiness drive answers, in order; then ready.
    var readiness: [MeetingParakeetRoute.Readiness] = []

    var cohere: MeetingWiring.CohereEngine {
      MeetingWiring.CohereEngine(
        installed: { [self] in usable.contains($0) },
        isDeliveryEnabled: { _ in true },
        modelPath: { "/models/\($0.rawValue).gguf" },
        modelIdentity: { "\($0.rawValue):rev" },
        activeModel: { [self] in active },
        transcribeShared: { [self] model, samples, language in
          events.append("shared \(model.rawValue) \(samples.count) \(language ?? "auto")")
          return MeetingWiringTests.DictationSide.heard(samples)
        },
        ownLoad: { [self] model, path in events.append("load \(model.rawValue) \(path)") },
        ownTranscribe: { [self] samples, language in
          events.append("own \(samples.count) \(language ?? "auto")")
          if !ownErrors.isEmpty { throw ownErrors.removeFirst() }
          return MeetingWiringTests.DictationSide.heard(samples)
        },
        ownUnload: { [self] in events.append("unload") },
        isReadyForMenu: { [self] in usable.contains($0) })
    }

    func route(_ model: SpeechModelID, lease: EngineLease = EngineLease()) -> MeetingCohereRoute {
      let cohere = cohere
      return MeetingCohereRoute(
        model: model,
        dependencies: .init(
          isAdmitted: { true }, isDictationIdle: { true }, isSwitchSettled: { true },
          activeModel: cohere.activeModel, wakes: MeetingWakeSignal(),
          admission: .live(lease: lease, as: .meeting),
          ensureDictationReady: { [self] in
            onReady?()
            onReady = nil
            return readiness.isEmpty ? .ready : readiness.removeFirst()
          },
          modelPath: cohere.usablePath, modelIdentity: cohere.modelIdentity,
          transcribeShared: cohere.transcribeShared,
          disarmEngineTimers: {}, rearmEngineTimers: { [self] in rearms += 1 },
          ownLoad: cohere.ownLoad, ownTranscribe: cohere.ownTranscribe,
          ownUnload: cohere.ownUnload, ownResidencyEnded: {}, log: { _ in }))
    }
  }

  @Test(
    "a meeting decodes on dictation's model only when it is the same size",
    arguments: [
      (dictation: SpeechModelID.cohereLarge, meeting: SpeechModelID.cohereLarge, shares: true),
      (dictation: .cohereSmall, meeting: .cohereSmall, shares: true),
      (dictation: .cohereSmall, meeting: .cohereLarge, shares: false),
      (dictation: .cohereLarge, meeting: .cohereSmall, shares: false),
      (dictation: .parakeet, meeting: .cohereLarge, shares: false),
      (dictation: .whisper, meeting: .cohereSmall, shares: false),
    ])
  func sharesOnlyTheSameSize(
    row: (dictation: SpeechModelID, meeting: SpeechModelID, shares: Bool)
  ) async throws {
    let engines = Engines()
    engines.active = row.dictation
    let route = engines.route(row.meeting)
    let name = row.meeting.rawValue
    try await route.acquire()
    #expect(route.route == (row.shares ? .shared : .own))
    #expect(route.isOwnModelResident == !row.shares)
    #expect(route.engineIdentity == "\(name):rev")
    try await route.loadEngine()
    _ = try await route.transcribe([0, 0], language: "de")
    await route.unloadEngine()
    await route.endModelUse()
    #expect(route.isOwnModelResident == false)
    #expect(
      engines.events
        == (row.shares
          ? ["shared \(name) 2 de"]
          : ["load \(name) /models/\(name).gguf", "own 2 de", "unload", "unload"]))
  }

  @Test("dictation changing its size while it gets ready moves the meeting to its own copy")
  func sizeChangeWhileReadying() async throws {
    let engines = Engines()
    engines.active = .cohereLarge
    engines.onReady = { engines.active = .cohereSmall }
    let route = engines.route(.cohereLarge)
    try await route.acquire()
    #expect(route.route == .own)
    await route.endModelUse()
    #expect(engines.rearms == 0, "dictation's timers were never touched")
  }

  /// When this fails, a meeting fails because dictation switched models while the shared one
  /// loaded. Control: the same answer with nothing changed ends the attempt.
  @Test("a load that a dictation switch ended is not the meeting's failure", arguments: [true, false])
  func switchEndsTheSharedLoad(switches: Bool) async throws {
    let engines = Engines()
    engines.active = .cohereSmall
    engines.readiness = [.notReady]
    if switches { engines.onReady = { engines.active = .cohereLarge } }
    let route = engines.route(.cohereSmall)
    if switches {
      try await route.acquire()
      #expect(route.route == .own)
      await route.endModelUse()
    } else {
      await #expect(
        throws: MeetingTranscriptionJob.JobError.engineUnavailable("model_not_ready")
      ) { try await route.acquire() }
    }
  }

  @Test("a size that is missing or being removed starts nothing, whoever else is installed")
  func unusableModel() async throws {
    let engines = Engines()
    engines.usable = [.cohereSmall]
    engines.active = .cohereSmall
    let route = engines.route(.cohereLarge)
    await #expect(
      throws: MeetingTranscriptionJob.JobError.engineUnavailable("model_not_installed")
    ) { try await route.acquire() }

    // Removed between the claim and the load.
    engines.usable = [.cohereLarge]
    try await route.acquire()
    engines.usable = []
    await #expect(
      throws: MeetingTranscriptionJob.JobError.engineUnavailable("model_not_installed")
    ) { try await route.loadEngine() }
    await route.endModelUse()
    #expect(engines.events == ["unload"], "nothing loaded or decoded")
    #expect(route.isOwnModelResident == false)
  }

  @Test("a shared operation re-arms unload timers only when no one took the engine meanwhile")
  func leavesTimersToTheHolder() async throws {
    let lease = EngineLease()
    let engines = Engines()
    engines.active = .cohereLarge
    let route = engines.route(.cohereLarge, lease: lease)
    try await route.acquire()
    await route.endModelUse()
    #expect(engines.rearms == 1)

    try await route.acquire()
    guard case .granted(let token) = lease.admit(.fileImport) else {
      Issue.record("the import could not take the engine")
      return
    }
    await route.endModelUse()
    #expect(engines.rearms == 1, "the import holds the engine; it re-arms the timers itself")
    _ = lease.release(token)
  }

  /// The real job from the real factory. Control: without the yield the stretch is decoded once.
  @Test("a dictation during the meeting's own decode: the same stretch is decoded again")
  func yieldDecodesTheSamePieceAgain() async throws {
    for yields in [0, 1] {
      let rig = try MeetingWiringTests.Rig()
      let engines = Engines()
      engines.active = .cohereSmall
      engines.ownErrors = Array(repeating: MeetingEngineYield(), count: yields)
      rig.inputs.cohere = engines.cohere
      let job = MeetingWiring.makeJob(
        rig.inputs, lane: MeetingLocalModelLane(),
        resolution: MeetingEngineResolution(engine: .cohereLarge))
      let folder = try MeetingAudioFixture.folder("meeting-cohere-yield")
      let url = try MeetingAudioFixture.writeSegment(
        in: folder, index: 1, startMs: 0, frames: 32_000)
      let result = try await job.runTestAttempt(
        tracks: [.microphone: MeetingTrackAudio(files: [(url: url, startMs: 0)])], language: nil,
        checkpoint: nil
      ) { _ in }
      let decodes = engines.events.filter { $0.hasPrefix("own ") }
      #expect(decodes.count == yields + 1)
      #expect(Set(decodes).count == 1, "the same audio each time: \(decodes)")
      #expect(engines.events.contains { $0.hasPrefix("load cohere-large") })
      #expect(!engines.events.contains { $0.hasPrefix("shared") }, "never on dictation's Small")
      #expect(result.failedPieces == 0)
      #expect(result.composition.text.contains("word0"))
      #expect(rig.ownBackends.made.withLock { $0 } == 0, "no Parakeet was built")
      #expect(job.isOwnModelResident == false)
    }
  }
}
