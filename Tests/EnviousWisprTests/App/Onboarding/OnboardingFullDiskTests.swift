import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: Setup's full-disk way out ("Choose another speech model") and checkpoints saved before
/// Setup knew the Cohere models.
///
/// **Product Outcome.** When this fails, a person with a full disk picks a smaller model and
/// nothing downloads, loses their AI polish pick, is offered a model that does not fit either, or
/// a person who quit Setup on an older version starts over.
@MainActor
@Suite(.tags(.productOutcome))
struct OnboardingFullDiskTests {
  /// Walks to Downloads with Parakeet and EG-1 Mini on a disk too small for Parakeet.
  private static func fullDisk() -> (OnboardingCoordinatorTests.World, OnboardingCoordinator) {
    let world = OnboardingCoordinatorTests.World()
    world.free = 1000
    world.bytes = [.speech(.parakeet): 900, .speech(.cohereSmall): 100, .speech(.whisper): 950]
    let coordinator = world.coordinator()
    coordinator.begin()
    let events: [OnboardingEvent] = [
      .next, .next, .chooseSpeech(.parakeet), .next, .choosePolish("eg1.mini"),
    ]
    for event in events { coordinator.send(event) }
    return (world, coordinator)
  }

  @Test("the disk check names which other models fit, with the current polish pick")
  func fitsUsesTheLiveCheck() {
    let (_, coordinator) = Self.fullDisk()
    #expect(coordinator.state.step == .downloads)
    #expect(coordinator.block == .insufficientDisk(neededBytes: 1080, freeBytes: 1000))
    #expect(coordinator.fitsOnDisk(.cohereSmall))
    #expect(!coordinator.fitsOnDisk(.whisper) && !coordinator.fitsOnDisk(.parakeet))
  }

  @Test("Setup asks for the space the speech download itself asks for, not only its size")
  func usesTheDownloadsOwnRequirement() {
    let (world, coordinator) = Self.fullDisk()
    world.speechRequired = [.cohereSmall: 1001, .whisper: 1000]
    #expect(!coordinator.fitsOnDisk(.cohereSmall), "Setup offered a download that is refused")
    #expect(coordinator.fitsOnDisk(.whisper))
  }

  @Test("choosing a smaller model from the full-disk screen starts it and keeps the polish pick")
  func pickThatFitsStartsItsDownload() async {
    let (world, coordinator) = Self.fullDisk()
    #expect(!world.log.contains("request(parakeet)"), "the refused download started")
    coordinator.send(.chooseAnotherSpeech)
    #expect(coordinator.state.step == .speechCompare && coordinator.state.choosingForSpace)
    coordinator.send(.chooseSpeech(.cohereSmall))
    await coordinator.settle()
    #expect(coordinator.state.step == .downloads, "the pick did not return to Downloads")
    #expect(!coordinator.state.choosingForSpace)
    #expect(coordinator.state.choices.speech == .cohereSmall)
    #expect(coordinator.state.choices.polish == "eg1.mini", "the polish pick was lost")
    #expect(coordinator.block == nil)
    #expect(world.log.contains("request(cohereSmall)"))
  }

  @Test("a paused download is judged by what it still asks for, both ways")
  func pausedDownloadUsesItsOwnRequirement() {
    let (world, coordinator) = Self.fullDisk()
    world.speechPhase[.whisper] = .paused
    world.speechPhase[.cohereSmall] = .paused
    world.speechRequired = [.whisper: 900, .cohereSmall: 1001]
    #expect(coordinator.fitsOnDisk(.whisper), "Setup blocked a download that would resume")
    #expect(!coordinator.fitsOnDisk(.cohereSmall), "Setup offered a resume that is refused")
  }

  @Test("the polish start the full disk refused is taken up again once a smaller model fits")
  func polishStartsAfterSmallerPick() async {
    let (world, coordinator) = Self.fullDisk()
    #expect(
      coordinator.queuedPolishID == nil && !world.log.contains { $0.hasPrefix("requestPolish") })
    coordinator.send(.chooseAnotherSpeech)
    coordinator.send(.chooseSpeech(.cohereSmall))
    await coordinator.settle()
    #expect(
      coordinator.queuedPolishID == "eg1.mini"
        || world.log.contains { $0.hasPrefix("requestPolish") }, "AI polish stayed idle")
  }

  @Test("Back from the full-disk Compare returns to Downloads with the pick unchanged")
  func backReturnsToDownloads() {
    let (_, coordinator) = Self.fullDisk()
    coordinator.send(.chooseAnotherSpeech)
    coordinator.send(.back)
    #expect(coordinator.state.step == .downloads && !coordinator.state.choosingForSpace)
    #expect(coordinator.state.choices.speech == .parakeet)
  }

  @Test("an ordinary Compare visit never turns into the full-disk mode")
  func ordinaryCompareIsNotForSpace() {
    var state = OnboardingFlowState()
    state.step = .speechPick
    state = OnboardingFlow.reduce(state, .compareSpeech).state
    #expect(state.step == .speechCompare && !state.choosingForSpace)
  }

  @Test(
    "a checkpoint saved with an old speech name still opens, and full-disk mode survives a restart")
  func legacyCheckpointsDecode() throws {
    var state = OnboardingFlowState()
    state.step = .downloads
    state.choices.speech = .whisper
    state.choices.polish = "eg1.mini"
    let data = try OnboardingCheckpoint(
      state: state, startedAt: Date(timeIntervalSince1970: 100),
      savedAt: Date(timeIntervalSince1970: 200)
    ).encoded()
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json.contains("\"whisper\""))
    for (stored, expected): (String, SpeechModelID?) in [
      ("whisper", .whisper), ("whisperKit", .whisper), ("parakeet", .parakeet),
      ("cohere-small", .cohereSmall), ("something-new", nil),
    ] {
      let old = json.replacingOccurrences(of: "\"whisper\"", with: "\"\(stored)\"")
      let decoded = try #require(OnboardingCheckpoint.decode(Data(old.utf8)), "\(stored)")
      #expect(decoded.choices.speech == expected, "\(stored)")
      #expect(decoded.choices.polish == "eg1.mini")
    }

    var forSpace = OnboardingFlowState()
    forSpace.step = .speechCompare
    forSpace.choosingForSpace = true
    let saved = try OnboardingCheckpoint(
      state: forSpace, startedAt: Date(timeIntervalSince1970: 100),
      savedAt: Date(timeIntervalSince1970: 200)
    ).encoded()
    let restored = try #require(OnboardingCheckpoint.decode(saved))
    #expect(restored.choosingForSpace == true)
  }
}
