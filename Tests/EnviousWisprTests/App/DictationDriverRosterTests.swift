import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline

/// #5414 §3.2: the roster is the one place a family becomes a driver. These rows walk every
/// family and prove each resolves to its own driver, the fan-out list reaches each driver once in
/// family order, and a session active on ANY driver is seen.
@MainActor
@Suite("DictationDriverRoster", .tags(.productOutcome))
struct DictationDriverRosterTests {

  /// Every `ASRBackendType` case, written out because the enum is not `CaseIterable`. The switch in
  /// `expectedDriver` is exhaustive, so a new family fails to compile there until it is handled;
  /// `familiesMatchTheExplicitList` then fails until it is listed here too.
  nonisolated static let everyFamily: [ASRBackendType] = [.parakeet, .whisper, .cohere]

  private struct Fixture {
    let parakeet: KernelDictationDriver
    let whisper: KernelDictationDriver
    let cohere: KernelDictationDriver
    let roster: DictationDriverRoster

    func expectedDriver(for family: ASRBackendType) -> KernelDictationDriver {
      switch family {
      case .parakeet: return parakeet
      case .whisper: return whisper
      case .cohere: return cohere
      }
    }
  }

  private static func makeFixture() -> Fixture {
    let audio = RouterTestAudioCapture()
    let asr = RouterTestASRManager()
    let store = DictationRuntimeFixtures.tempStore()
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisper = DictationRuntimeFixtures.makeWhisperPipeline(audioCapture: audio, store: store)
    let cohere = DictationRuntimeFixtures.makeCohereDriver(audioCapture: audio, store: store)
    return Fixture(
      parakeet: parakeet, whisper: whisper, cohere: cohere,
      roster: DictationDriverRoster(parakeet: parakeet, whisper: whisper, cohere: cohere))
  }

  @Test("the roster lists exactly the families that have a driver, in model order")
  func familiesMatchTheExplicitList() {
    let fx = Self.makeFixture()
    #expect(fx.roster.families == Self.everyFamily)
    #expect(SpeechModelID.families == Self.everyFamily)
  }

  /// Built without a Cohere driver, its family is absent, so nothing can ask for its driver.
  @Test("a roster without a Cohere driver does not list Cohere")
  func rosterWithoutCohere() {
    let fx = Self.makeFixture()
    let roster = DictationDriverRoster(parakeet: fx.parakeet, whisper: fx.whisper)
    #expect(roster.families == [.parakeet, .whisper])
    #expect(roster.all.count == 2)
  }

  @Test("each family resolves to its own driver, and no two families share one")
  func eachFamilyResolvesToItsOwnDriver() {
    let fx = Self.makeFixture()
    for family in Self.everyFamily {
      #expect(
        fx.roster.driver(for: family) === fx.expectedDriver(for: family),
        "\(family.rawValue) must resolve to its own driver")
    }
    let identities = Set(Self.everyFamily.map { ObjectIdentifier(fx.roster.driver(for: $0)) })
    #expect(identities.count == Self.everyFamily.count)
  }

  @Test("the fan-out list reaches every driver once, in family order")
  func allListsEveryDriverInFamilyOrder() {
    let fx = Self.makeFixture()
    let expected = Self.everyFamily.map { ObjectIdentifier(fx.expectedDriver(for: $0)) }
    #expect(fx.roster.all.map(ObjectIdentifier.init) == expected)
  }

  @Test("no session is active while every driver is idle")
  func idleDriversAreNotActive() {
    let fx = Self.makeFixture()
    for family in Self.everyFamily {
      #expect(fx.roster.driver(for: family).state == .idle)
    }
    #expect(fx.roster.isAnySessionActive == false)
  }

  #if DEBUG
    /// A recording on ANY one driver is seen, whichever family it is, and only while it lasts.
    /// Before the roster, each caller named the two drivers by hand; a third family left out
    /// of one such list was invisible to a switch, an unload or Remove.
    @Test("a recording on any one driver is seen", arguments: everyFamily)
    func recordingOnAnyDriverIsSeen(family: ASRBackendType) {
      let fx = Self.makeFixture()
      let recording = fx.roster.driver(for: family)
      recording.kernelForTesting.testForceState(.live)
      #expect(recording.state == .recording)
      for other in Self.everyFamily where other != family {
        #expect(fx.roster.driver(for: other).state.isActive == false)
      }
      #expect(fx.roster.isAnySessionActive)

      recording.kernelForTesting.testForceState(.idle)
      #expect(fx.roster.isAnySessionActive == false)
    }
  #endif
}
