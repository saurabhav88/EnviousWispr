import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import Observation
import Testing

@testable import EnviousWisprAppKit

/// #3438. Which setup warnings may show, and what each one remembers. When this is wrong, a
/// person is nagged after choosing "Leave anyway", sees the card again for the same problem,
/// is warned while AI Polish is off, or is never told.
@MainActor
@Suite("AI polish setup warnings: when each one shows (#3438)", .tags(.productOutcome))
struct PolishSetupMonitorTests {

  // MARK: - Fixtures

  private static let openAI = PolishSetupConfiguration(
    provider: .openAI, model: "gpt-test", credentialRevision: 1)
  private static let egOne = PolishSetupConfiguration(
    provider: .egOne, model: "eg-1", credentialRevision: nil)
  private static let ollama = PolishSetupConfiguration(
    provider: .ollama, model: "qwen3:4b", credentialRevision: nil)

  private static func facts(
    egOneInstall: EGOneInstallState = .installed(version: "1.2"),
    openAIKeySaved: Bool? = true,
    ollamaSetup: OllamaSetupState = .ready,
    appleStatus: AIAvailabilityStatus? = .available,
    appleFailureReasons: [AIFailureReason] = [],
    openAIRevision: UInt64 = 1
  ) -> PolishSetupFacts {
    PolishSetupFacts(
      egOneInstall: egOneInstall, egOneHealth: .green,
      s1MiniInstall: .installed(version: "1"), s1MiniHealth: .green,
      appleStatus: appleStatus, appleFailureReasons: appleFailureReasons, appleIsChecking: false,
      validationProvider: nil, cloudValidation: .idle,
      credentialRevisions: [.openAI: openAIRevision], cloudVerdicts: [:],
      openAIKeySaved: openAIKeySaved, geminiKeySaved: true, claudeKeySaved: true,
      ollamaSetup: ollamaSetup, ollamaModel: .installed)
  }

  /// The live world the monitor reads, observable so the monitor sees changes on its own.
  /// The configuration and eligibility call the monitor synchronously when they change, as
  /// the settings hook and the saved-key owner do in the app.
  @MainActor @Observable
  final class World {
    var onboardingComplete = true { didSet { onTransition?() } }
    var configuration = PolishSetupMonitorTests.openAI { didSet { onTransition?() } }
    var facts = PolishSetupMonitorTests.facts(openAIKeySaved: false)
    var ollamaLastCommitAt: ContinuousClock.Instant?
    @ObservationIgnored var onTransition: (() -> Void)?

    var inputs: PolishSetupInputs {
      PolishSetupInputs(
        onboardingComplete: onboardingComplete, configuration: configuration, facts: facts,
        ollamaLastCommitAt: ollamaLastCommitAt)
    }
  }

  @MainActor
  private final class RefreshLog {
    var requests = 0
    var cancels = 0
  }

  private static func monitor(_ world: World, refresh: RefreshLog = RefreshLog())
    -> PolishSetupMonitor
  {
    let monitor = PolishSetupMonitor(
      readInputs: { world.inputs },
      ollamaRefresh: OllamaOffPageRefresh(
        requestOnce: { refresh.requests += 1 }, cancel: { refresh.cancels += 1 }))
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    return monitor
  }

  // MARK: - The episode rules (pure)

  @Test("a confirmed problem shows every surface; each acknowledgement is its own")
  func surfacesAndAcknowledgements() throws {
    var e = PolishSetupEpisodes()
    e.reconcile(
      readiness: .problem(.cloudKeyMissing(.openAI)), configuration: Self.openAI, eligible: true)
    for surface in PolishSetupSurface.allCases { #expect(e.shows(surface), "\(surface)") }
    let token = try #require(e.episode?.token)

    e.acknowledge(.leaveDialog, in: token)
    #expect(e.shows(.leaveDialog) == false)
    #expect(e.shows(.banner))
    #expect(e.shows(.card))

    e.acknowledge(.banner, in: token)
    #expect(e.shows(.banner) == false)
    #expect(e.shows(.card))

    // The menu line and the sidebar tag have no dismissal.
    e.acknowledge(.menu, in: token)
    e.acknowledge(.sidebarTag, in: token)
    #expect(e.shows(.menu))
    #expect(e.shows(.sidebarTag))
  }

  @Test("the card is spent only by a matching receipt, once")
  func cardTickets() throws {
    var e = PolishSetupEpisodes()
    e.reconcile(
      readiness: .problem(.cloudKeyMissing(.openAI)), configuration: Self.openAI, eligible: true)
    let ticket = try #require(e.cardTicket())
    // Asking again spends nothing.
    #expect(e.cardTicket() == ticket)
    e.cardPresented(ticket)
    #expect(e.shows(.card) == false)
    #expect(e.cardTicket() == nil)
    // A duplicate receipt changes nothing; the banner is untouched by the card.
    e.cardPresented(ticket)
    #expect(e.shows(.banner))
  }

  @Test("polish off or onboarding incomplete hides everything and voids an issued ticket")
  func suppressionVoidsTickets() throws {
    var e = PolishSetupEpisodes()
    let problem = PolishSetupReadiness.problem(.localEngineNotDownloaded(.egOne))
    e.reconcile(readiness: problem, configuration: Self.egOne, eligible: true)
    let ticket = try #require(e.cardTicket())
    let token = try #require(e.episode?.token)
    e.acknowledge(.banner, in: token)

    e.reconcile(readiness: problem, configuration: Self.egOne, eligible: false)
    for surface in PolishSetupSurface.allCases { #expect(e.shows(surface) == false) }

    // Eligible again: the episode and its answers are kept, but the old ticket is void.
    e.reconcile(readiness: problem, configuration: Self.egOne, eligible: true)
    #expect(e.episode?.token == token)
    #expect(e.shows(.banner) == false)
    e.cardPresented(ticket)
    #expect(e.shows(.card), "a ticket issued before suppression spent the card")
  }

  @Test("repair ends the episode; the same problem again starts a fresh one")
  func repairThenRecurrence() throws {
    var e = PolishSetupEpisodes()
    let missing = PolishSetupReadiness.problem(.cloudKeyMissing(.openAI))
    e.reconcile(readiness: missing, configuration: Self.openAI, eligible: true)
    let first = try #require(e.episode?.token)
    e.acknowledge(.banner, in: first)

    e.reconcile(readiness: .noProblem, configuration: Self.openAI, eligible: true)
    #expect(e.episode == nil)
    #expect(e.shows(.menu) == false)

    e.reconcile(readiness: missing, configuration: Self.openAI, eligible: true)
    #expect(e.episode?.token != first)
    #expect(e.shows(.banner), "an answer from the repaired episode carried over")
  }

  @Test("unknown or checking pauses the warnings and keeps what was answered")
  func unknownKeepsMemory() throws {
    var e = PolishSetupEpisodes()
    let missing = PolishSetupReadiness.problem(.cloudKeyMissing(.openAI))
    e.reconcile(readiness: missing, configuration: Self.openAI, eligible: true)
    let token = try #require(e.episode?.token)
    e.acknowledge(.banner, in: token)

    for pause in [PolishSetupReadiness.unknown, .checking] {
      e.reconcile(readiness: pause, configuration: Self.openAI, eligible: true)
      #expect(e.shows(.menu) == false)
      #expect(e.episode?.token == token)
    }
    e.reconcile(readiness: missing, configuration: Self.openAI, eligible: true)
    #expect(e.episode?.token == token)
    #expect(e.shows(.banner) == false)
    #expect(e.shows(.menu))
  }

  @Test("a new provider, model or saved key starts over; the problem moving does not")
  func configurationChanges() throws {
    var e = PolishSetupEpisodes()
    let missing = PolishSetupReadiness.problem(.cloudKeyMissing(.openAI))
    e.reconcile(readiness: missing, configuration: Self.openAI, eligible: true)
    let token = try #require(e.episode?.token)
    e.acknowledge(.leaveDialog, in: token)

    let newModel = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-other", credentialRevision: 1)
    e.reconcile(readiness: missing, configuration: newModel, eligible: true)
    #expect(e.episode?.token != token)
    #expect(e.shows(.leaveDialog))

    let afterModel = try #require(e.episode?.token)
    let newKey = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-other", credentialRevision: 2)
    e.reconcile(readiness: missing, configuration: newKey, eligible: true)
    #expect(e.episode?.token != afterModel)

    // EG-1 not downloaded, then downloading, then paused: one unfinished setup.
    var local = PolishSetupEpisodes()
    local.reconcile(
      readiness: .problem(.localEngineNotDownloaded(.egOne)), configuration: Self.egOne,
      eligible: true)
    let localToken = try #require(local.episode?.token)
    local.acknowledge(.leaveDialog, in: localToken)
    local.reconcile(
      readiness: .problem(.localEngineDownloading(.egOne)), configuration: Self.egOne,
      eligible: true)
    local.reconcile(
      readiness: .problem(.localEngineDownloadPaused(.egOne)), configuration: Self.egOne,
      eligible: true)
    #expect(local.episode?.token == localToken)
    #expect(local.shows(.leaveDialog) == false)
    #expect(local.episode?.problem == .localEngineDownloadPaused(.egOne))
  }

  // A user who switches EG-1 size would be shown the old size's warning state for the new size.
  @Test("an EG-1 size is part of the configuration; other providers ignore a size")
  func egOneSizeIsConfigurationIdentity() {
    let mini = PolishSetupConfiguration(
      provider: .egOne, model: "eg-1", credentialRevision: nil, egOneSize: .mini)
    let micro = PolishSetupConfiguration(
      provider: .egOne, model: "eg-1", credentialRevision: nil, egOneSize: .micro)
    #expect(mini != micro)
    #expect(mini == mini)
    let cloud = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-test", credentialRevision: 1, egOneSize: .mini)
    #expect(cloud.egOneSize == nil)
    #expect(cloud == Self.openAI)
  }

  // A user who moved from Mini to Micro would keep Mini's answers and never be warned about Micro.
  @Test("switching EG-1 size ends the episode; the problem moving on one size does not")
  func egOneSizeChangeEndsTheEpisode() throws {
    let mini = PolishSetupConfiguration(
      provider: .egOne, model: "eg-1", credentialRevision: nil, egOneSize: .mini)
    let micro = PolishSetupConfiguration(
      provider: .egOne, model: "eg-1", credentialRevision: nil, egOneSize: .micro)
    var e = PolishSetupEpisodes()
    e.reconcile(
      readiness: .problem(.localEngineNotDownloaded(.egOne)), configuration: mini, eligible: true)
    let token = try #require(e.episode?.token)
    e.reconcile(
      readiness: .problem(.localEngineDownloading(.egOne)), configuration: mini, eligible: true)
    #expect(e.episode?.token == token)
    #expect(e.episode?.problem == .localEngineDownloading(.egOne))

    // Micro is fine: the Mini episode ends and nothing shows.
    e.reconcile(readiness: .noProblem, configuration: micro, eligible: true)
    #expect(e.episode == nil)
    #expect(e.shows(.banner) == false)

    // Micro has its own problem: a new episode, not Mini's.
    var again = PolishSetupEpisodes()
    again.reconcile(
      readiness: .problem(.localEngineNotDownloaded(.egOne)), configuration: mini, eligible: true)
    let miniToken = try #require(again.episode?.token)
    again.reconcile(
      readiness: .problem(.localEngineNotDownloaded(.egOne)), configuration: micro, eligible: true)
    #expect(again.episode?.token != miniToken)
    #expect(again.episode?.configuration == micro)
  }

  @Test("an informational problem gets the leave notice only")
  func informationalSurfaces() {
    var e = PolishSetupEpisodes()
    e.reconcile(
      readiness: .problem(.localEngineDownloading(.egOne)), configuration: Self.egOne,
      eligible: true)
    #expect(e.shows(.leaveDialog))
    for surface in [PolishSetupSurface.card, .banner, .menu, .sidebarTag] {
      #expect(e.shows(surface) == false, "\(surface)")
    }
  }

  // MARK: - The live monitor

  @Test("the monitor follows the live owners without Settings open")
  func followsLiveOwners() async {
    let world = World()
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == .cloudKeyMissing(.openAI))

    world.facts = Self.facts(openAIKeySaved: true)
    #expect(await waitUntil { monitor.eligibleProblem == nil }, "repair did not reach the monitor")

    world.facts = Self.facts(openAIKeySaved: nil)
    world.onboardingComplete = false
    world.facts = Self.facts(openAIKeySaved: false)
    #expect(await waitUntil { monitor.episodes.episode != nil })
    #expect(monitor.eligibleProblem == nil, "a warning showed before onboarding finished")

    world.onboardingComplete = true
    #expect(await waitUntil { monitor.eligibleProblem == .cloudKeyMissing(.openAI) })

    // Polish off.
    world.configuration = PolishSetupConfiguration(
      provider: .none, model: "", credentialRevision: nil)
    #expect(await waitUntil { monitor.eligibleProblem == nil })
  }

  @Test("the context for a starting take is read live, never from a lagging copy")
  func contextIsLive() {
    let world = World()
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    world.configuration = Self.egOne
    world.facts = Self.facts(egOneInstall: .notInstalled)
    // No wait: the context must already describe the new configuration.
    let context = monitor.currentContext()
    #expect(context.configuration == Self.egOne)
    #expect(context.episode != nil)
  }

  @Test("whichever of a take and the Ollama service observed last is believed")
  func ollamaOrdering() {
    let t0 = ContinuousClock.now
    let world = World()
    world.configuration = Self.ollama
    world.facts = Self.facts(ollamaSetup: .ready)
    world.ollamaLastCommitAt = t0
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == nil)
    let take = monitor.currentContext()

    // A take observed Ollama not running after the service's last commit: believed.
    monitor.recordOllamaTakeObservation(
      .ollamaNotRunning, context: take, observedAt: t0 + .milliseconds(10))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)

    // The service commits later still: the service is believed.
    world.ollamaLastCommitAt = t0 + .milliseconds(20)
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == nil)

    // A take that observed BEFORE that commit but reports late does not overrule it.
    monitor.recordOllamaTakeObservation(
      .ollamaNotRunning, context: take, observedAt: t0 + .milliseconds(15))
    #expect(monitor.eligibleProblem == nil)

    // A probe committed after a take STARTED but before it observed the failure: the take's
    // observation is the newer one.
    monitor.recordOllamaTakeObservation(
      .ollamaModelNotInstalled, context: take, observedAt: t0 + .milliseconds(30))
    #expect(monitor.eligibleProblem == .ollamaModelNotInstalled)

    // Two takes: the older one, delivered last, does not replace the newer one.
    monitor.recordOllamaTakeObservation(
      .ollamaNotRunning, context: take, observedAt: t0 + .milliseconds(25))
    #expect(monitor.eligibleProblem == .ollamaModelNotInstalled)
  }

  @Test("a take from A says nothing after A, then B, then A, with no read in between")
  func ollamaStaleConfigurations() {
    let world = World()
    world.configuration = Self.ollama
    world.facts = Self.facts(ollamaSetup: .ready)
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    let firstA = monitor.currentContext()

    // Both changes land before any observer runs; the settings hook still sees each one.
    world.configuration = PolishSetupConfiguration(
      provider: .ollama, model: "llama3", credentialRevision: nil)
    world.configuration = Self.ollama
    monitor.recordOllamaTakeObservation(
      .ollamaNotRunning, context: firstA, observedAt: .now)
    #expect(monitor.eligibleProblem == nil)
  }

  @Test("an answer about an episode that already ended changes nothing")
  func staleAcknowledgement() throws {
    let world = World()
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    let old = try #require(monitor.currentEpisode)
    // Repaired, then broken again: a new episode.
    world.facts = Self.facts(openAIKeySaved: true)
    _ = monitor.currentContext()
    world.facts = Self.facts(openAIKeySaved: false)
    _ = monitor.currentContext()
    #expect(monitor.currentEpisode != old)
    // The banner answered for the old episode is not taken as an answer for the new one.
    monitor.acknowledge(.banner, in: old)
    #expect(monitor.shows(.banner))
  }

  @Test("a card receipt after onboarding was reset and finished again spends nothing")
  func receiptAfterSuppression() throws {
    let world = World()
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    let ticket = try #require(monitor.cardTicket())
    // Off and back on with no yield and no read in between.
    world.onboardingComplete = false
    world.onboardingComplete = true
    monitor.cardPresented(ticket)
    #expect(monitor.cardTicket() != nil, "a ticket from before the reset spent the card")
  }

  private static let appleConfig = PolishSetupConfiguration(
    provider: .appleIntelligence, model: "apple", credentialRevision: nil)

  private static func appleOutcome(
    _ monitor: PolishSetupMonitor, id: String, evidence: PolishSetupEvidence,
    tag: PolishSetupProblemTag?
  ) -> PolishTakeOutcome {
    PolishTakeOutcome(
      takeID: id, context: monitor.freezeTakeContext(),
      result: evidence == .appleModelNotReady ? .failed : .skippedSilently,
      evidence: evidence, setupProblem: tag, observedAt: .now)
  }

  /// #1454: a clipboard-only take gets no card, so the clipboard notice reads its reason from the
  /// take; both Apple tags must give one, and an Apple take with no confirmed tag still gives none.
  @Test("#1454: a clipboard-only Apple take carries its reason in the clipboard notice")
  func appleClipboardReason() {
    let take = PolishSetupTakeContext(
      provider: .appleIntelligence, model: "apple", configurationRevision: 1, episode: nil)
    func reason(_ tag: PolishSetupProblemTag?) -> String? {
      PolishSetupSurfaceCopy.shortReason(
        for: PolishTakeOutcome(
          takeID: "take-1", context: take, result: .skippedSilently, evidence: .appleUnavailable,
          setupProblem: tag, observedAt: .now))
    }
    #expect(reason(.appleUnavailable)?.contains("Apple Intelligence") == true)
    #expect(reason(.appleModelNotReady)?.contains("Apple Intelligence") == true)
    #expect(reason(nil) == nil, "an unconfirmed Apple miss must not invent a reason")
  }

  @Test("#1454: Apple Intelligence unavailable gets a dictation card once per episode")
  func appleCardEligibility() throws {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.unsupportedOS])
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == .appleUnavailable(.unsupportedOS))
    for surface in [PolishSetupSurface.leaveDialog, .banner, .menu, .sidebarTag] {
      #expect(monitor.shows(surface), "\(surface)")
    }
    let ticket = try #require(monitor.cardTicket())
    #expect(monitor.cardStillApplies(ticket))
    #expect(monitor.cardPresented(ticket))
    // One card per episode.
    #expect(monitor.cardTicket() == nil)
    // A repair ends the episode; a new problem is a new episode with a new ticket.
    world.facts = Self.facts(appleStatus: .available)
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.eligibleProblem == nil)
    world.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.cardTicket() != nil)
  }

  @Test("#1454: Apple model not ready gets a card but never a banner, menu line or sidebar tag")
  func appleModelNotReadyIsCardOnly() throws {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.modelNotReady])
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == .appleModelNotReady)
    #expect(monitor.cardTicket() != nil)
    #expect(monitor.shows(.card))
    for surface in [PolishSetupSurface.banner, .menu, .sidebarTag] {
      #expect(monitor.shows(surface) == false, "\(surface)")
    }
  }

  /// #1454: turned off, card shown, the person turns it on, the model is now not ready. The
  /// not-ready take's pill is suppressed by its tag, so the card must get one more showing; a
  /// move within the same kind (or back) does not.
  @Test("#1454: an Apple problem that changes kind gets one more card in the same episode")
  func appleProblemKindChangeRearmsTheCard() throws {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    let first = try #require(monitor.cardTicket())
    #expect(monitor.cardPresented(first))
    #expect(monitor.cardTicket() == nil)
    // Same kind, different reason: no new card.
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.deviceNotEligible])
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.cardTicket() == nil, "a move within the same Apple kind re-armed the card")
    // Kind changes to not ready: one more card.
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.modelNotReady])
    monitor.configurationOrEligibilityChanged()
    let second = try #require(monitor.cardTicket(), "the not-ready state got no card")
    #expect(monitor.cardPresented(second))
    #expect(monitor.cardTicket() == nil)

    // Dismissing the card via acknowledge(.card) is also cleared when the Apple kind changes.
    let ackWorld = World()
    ackWorld.configuration = Self.appleConfig
    ackWorld.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    let ackMonitor = Self.monitor(ackWorld)
    ackMonitor.start()
    defer { ackMonitor.stop() }
    let episode = try #require(ackMonitor.currentEpisode)
    let ackTicket = try #require(ackMonitor.cardTicket())
    #expect(ackMonitor.cardPresented(ackTicket))
    #expect(ackMonitor.cardTicket() == nil)
    ackMonitor.acknowledge(.card, in: episode)
    #expect(ackMonitor.episodes.episode?.acknowledged.contains(.card) == true)
    #expect(ackMonitor.cardTicket() == nil)
    ackWorld.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.modelNotReady])
    ackMonitor.configurationOrEligibilityChanged()
    #expect(ackMonitor.episodes.episode?.acknowledged.contains(.card) == false)
    #expect(
      ackMonitor.cardTicket() != nil,
      "dismissing the first Apple kind kept the new kind silenced")
  }

  /// #1454: off (card shown), not ready (card shown), off again: the off card does not return.
  @Test("#1454: an Apple kind that returns in the same episode does not show its card twice")
  func returningAppleKindStaysQuiet() throws {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    func set(_ reason: AIFailureReason) {
      world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [reason])
      monitor.configurationOrEligibilityChanged()
    }
    #expect(monitor.cardPresented(try #require(monitor.cardTicket())))
    set(.modelNotReady)
    #expect(monitor.cardPresented(try #require(monitor.cardTicket())))
    set(.appleIntelligenceDisabled)
    #expect(monitor.cardTicket() == nil, "the off card showed twice in one episode")
  }

  /// #1454: a card admitted for the old kind but drawn only after the kind changed must not spend
  /// the new kind's showing.
  @Test("#1454: a ticket from before an Apple kind change cannot spend the new card")
  func staleTicketAcrossAppleKindChange() throws {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    let monitor = Self.monitor(world)
    monitor.start()
    defer { monitor.stop() }
    let stale = try #require(monitor.cardTicket())
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.modelNotReady])
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.cardStillApplies(stale) == false, "the old kind's ticket still applies")
    #expect(monitor.cardPresented(stale) == false, "the old kind's card spent the new showing")
    #expect(monitor.cardTicket() != nil, "the not-ready state lost its card")
  }

  @Test("#1454: an Apple miss is confirmed only by the matching stored report; else appleMissed")
  func appleMissConfirmationAndRecheck() {
    let world = World()
    world.configuration = Self.appleConfig
    world.facts = Self.facts(appleStatus: .available)
    var missed = 0
    let monitor = PolishSetupMonitor(readInputs: { world.inputs }, appleMissed: { missed += 1 })
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    monitor.start()
    defer { monitor.stop() }

    // Report says available: nothing confirms the miss, so the recheck is requested.
    let take = monitor.freezeTakeContext()
    #expect(monitor.confirmedSetupProblem(.appleUnavailable, for: take) == nil)
    monitor.ingest(Self.appleOutcome(monitor, id: "m1", evidence: .appleUnavailable, tag: nil))
    #expect(missed == 1)

    // A mismatching report (not ready, evidence unavailable) does not confirm either.
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.modelNotReady])
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.confirmedSetupProblem(.appleUnavailable, for: monitor.freezeTakeContext()) == nil)
    #expect(
      monitor.confirmedSetupProblem(.appleModelNotReady, for: monitor.freezeTakeContext())
        == .appleModelNotReady)
    monitor.ingest(Self.appleOutcome(monitor, id: "m2", evidence: .appleUnavailable, tag: nil))
    #expect(missed == 2)

    // A matching report confirms: no recheck.
    world.facts = Self.facts(appleStatus: .unavailable, appleFailureReasons: [.unsupportedOS])
    monitor.configurationOrEligibilityChanged()
    let confirmed = monitor.confirmedSetupProblem(
      .appleUnavailable, for: monitor.freezeTakeContext())
    #expect(confirmed == .appleUnavailable)
    monitor.ingest(
      Self.appleOutcome(monitor, id: "m3", evidence: .appleUnavailable, tag: confirmed))
    #expect(missed == 2)

    // Another provider's take with Apple evidence never confirms for it.
    world.configuration = Self.ollama
    monitor.configurationOrEligibilityChanged()
    #expect(monitor.confirmedSetupProblem(.appleUnavailable, for: monitor.freezeTakeContext()) == nil)
  }

  @Test("activation asks for one off-page Ollama refresh only when it can matter")
  func activationRefresh() {
    let world = World()
    let refresh = RefreshLog()
    let monitor = Self.monitor(world, refresh: refresh)

    // Not started yet.
    world.configuration = Self.ollama
    monitor.applicationDidBecomeActive()
    #expect(refresh.requests == 0)

    monitor.start()
    monitor.applicationDidBecomeActive()
    #expect(refresh.requests == 1)

    // Not Ollama, or onboarding not finished: nothing.
    world.configuration = Self.openAI
    monitor.applicationDidBecomeActive()
    world.configuration = Self.ollama
    world.onboardingComplete = false
    monitor.applicationDidBecomeActive()
    #expect(refresh.requests == 1)
    monitor.stop()
  }

  @Test("a pending refresh is cancelled by a configuration change, onboarding reset, or stop")
  func refreshCancellation() {
    let world = World()
    world.configuration = Self.ollama
    let refresh = RefreshLog()
    let monitor = Self.monitor(world, refresh: refresh)
    monitor.start()
    let atStart = refresh.cancels

    world.configuration = PolishSetupConfiguration(
      provider: .ollama, model: "llama3", credentialRevision: nil)
    #expect(refresh.cancels == atStart + 1)

    world.onboardingComplete = false
    #expect(refresh.cancels == atStart + 2)

    monitor.stop()
    #expect(refresh.cancels == atStart + 3)
  }

  @Test("after stop, changes no longer move the monitor")
  func stopEndsObservation() async {
    let world = World()
    let monitor = Self.monitor(world)
    monitor.start()
    #expect(monitor.eligibleProblem == .cloudKeyMissing(.openAI))
    monitor.stop()
    world.facts = Self.facts(openAIKeySaved: true)
    // Give a queued callback every chance to run; it must not revive observation.
    for _ in 0..<50 { await Task.yield() }
    #expect(monitor.eligibleProblem == .cloudKeyMissing(.openAI))
  }
}

// MARK: - A take's polish outcome (#3438 chunk 4)

extension PolishSetupMonitorTests {

  @MainActor
  private final class KeyLog {
    var reads: [(LLMProvider, SavedKeyState)] = []
    /// #4721: each take's answer about its key, as handed to the key verdict store.
    var keyOutcomes: [(provider: LLMProvider, revision: UInt64, rejected: Bool)] = []
  }

  private static func takeMonitor(_ world: World, keys: KeyLog) -> PolishSetupMonitor {
    let monitor = PolishSetupMonitor(
      readInputs: { world.inputs },
      recordKeyEvidence: { provider, state, _ in keys.reads.append((provider, state)) },
      recordCloudKeyOutcome: { provider, revision, rejected, _ in
        keys.keyOutcomes.append((provider, revision, rejected))
      })
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    return monitor
  }

  private static func outcome(
    _ take: PolishSetupTakeContext, id: String = "take-1",
    evidence: PolishSetupEvidence?, tag: PolishSetupProblemTag? = nil,
    at observedAt: ContinuousClock.Instant = .now
  ) -> PolishTakeOutcome {
    PolishTakeOutcome(
      takeID: id, context: take, result: .skippedWithNotice, evidence: evidence,
      setupProblem: tag, observedAt: observedAt)
  }

  private static func withVerdict(
    _ facts: PolishSetupFacts, _ verdict: PolishCloudVerdict?
  ) -> PolishSetupFacts {
    PolishSetupFacts(
      egOneInstall: facts.egOneInstall, egOneHealth: facts.egOneHealth,
      s1MiniInstall: facts.s1MiniInstall, s1MiniHealth: facts.s1MiniHealth,
      appleStatus: facts.appleStatus, appleFailureReasons: facts.appleFailureReasons,
      appleIsChecking: facts.appleIsChecking, validationProvider: facts.validationProvider,
      cloudValidation: facts.cloudValidation, credentialRevisions: facts.credentialRevisions,
      cloudVerdicts: verdict.map { [$0.provider: $0] } ?? [:],
      openAIKeySaved: facts.openAIKeySaved,
      geminiKeySaved: facts.geminiKeySaved, claudeKeySaved: facts.claudeKeySaved,
      ollamaSetup: facts.ollamaSetup, ollamaModel: facts.ollamaModel)
  }

  @Test("a take freezes the configuration, revision and episode it starts under")
  func freezesTheTakeContext() throws {
    let world = World()
    let monitor = Self.monitor(world)
    let take = monitor.freezeTakeContext()
    #expect(take.provider == .openAI)
    #expect(take.model == "gpt-test")
    #expect(take.episode == monitor.currentEpisode?.rawValue)
    #expect(take.episode != nil)
    world.configuration = Self.egOne
    #expect(monitor.freezeTakeContext().configurationRevision > take.configurationRevision)
  }

  @Test(
    "evidence is confirmed for the take's frozen provider, from the take's own proof or live facts")
  func confirmsSetupProblems() {
    let world = World()
    world.facts = Self.facts(egOneInstall: .notInstalled, openAIKeySaved: nil)
    let monitor = Self.monitor(world)
    let openAITake = PolishSetupTakeContext(
      provider: .openAI, model: "gpt-test", configurationRevision: 0, episode: nil)
    let egOneTake = PolishSetupTakeContext(
      provider: .egOne, model: "eg-1", configurationRevision: 0, episode: nil)
    let ollamaTake = PolishSetupTakeContext(
      provider: .ollama, model: "qwen3:4b", configurationRevision: 0, episode: nil)

    // No key in the Keychain is its own proof, even while presence was unknown.
    #expect(monitor.confirmedSetupProblem(.cloudKeyMissing, for: openAITake) == .cloudKeyMissing)
    #expect(monitor.confirmedSetupProblem(.cloudKeyMissing, for: egOneTake) == nil)
    // An unreadable Keychain is unknown, never missing.
    #expect(monitor.confirmedSetupProblem(.cloudKeyUnreadable, for: openAITake) == nil)
    // A local engine that was not ready: confirmed by a not-downloaded install, for the
    // frozen provider even though the chosen one is OpenAI now.
    #expect(
      monitor.confirmedSetupProblem(.localEngineNotReady, for: egOneTake) == .localNotDownloaded)
    world.facts = Self.facts(egOneInstall: .paused, openAIKeySaved: nil)
    #expect(
      monitor.confirmedSetupProblem(.localEngineDownloadPending, for: egOneTake)
        == .localDownloadPaused)
    // Installed or still downloading is not an unfinished setup.
    world.facts = Self.facts(egOneInstall: .installed(version: "1.2"))
    #expect(monitor.confirmedSetupProblem(.localEngineNotReady, for: egOneTake) == nil)
    world.facts = Self.facts(egOneInstall: .downloading(fractionCompleted: 0.4, upgrade: nil))
    #expect(monitor.confirmedSetupProblem(.localEngineNotReady, for: egOneTake) == nil)
    // OpenAI's polish request says "rejected" only on HTTP 401: its own typed answer.
    #expect(monitor.confirmedSetupProblem(.cloudKeyRejected, for: openAITake) == .cloudKeyRejected)
    // Gemini's can also come from body text, so it needs the typed verdict for the current key.
    let geminiTake = PolishSetupTakeContext(
      provider: .gemini, model: "gemini-test", configurationRevision: 0, episode: nil)
    #expect(monitor.confirmedSetupProblem(.cloudKeyRejectedClassified, for: geminiTake) == nil)
    var verdictFacts = Self.facts()
    verdictFacts = Self.withVerdict(
      PolishSetupFacts(
        egOneInstall: verdictFacts.egOneInstall, egOneHealth: verdictFacts.egOneHealth,
        s1MiniInstall: verdictFacts.s1MiniInstall, s1MiniHealth: verdictFacts.s1MiniHealth,
        appleStatus: verdictFacts.appleStatus, appleFailureReasons: [], appleIsChecking: false,
        validationProvider: nil, cloudValidation: .idle,
        credentialRevisions: [.openAI: 1, .gemini: 1], cloudVerdicts: [:],
        openAIKeySaved: true, geminiKeySaved: true, claudeKeySaved: true,
        ollamaSetup: .ready, ollamaModel: .installed),
      PolishCloudVerdict(provider: .gemini, credentialRevision: 1, result: .rejected))
    world.facts = verdictFacts
    #expect(
      monitor.confirmedSetupProblem(.cloudKeyRejectedClassified, for: geminiTake)
        == .cloudKeyRejected)
    // Ollama's own check is proof; the service says whether it is installed at all.
    #expect(monitor.confirmedSetupProblem(.ollamaUnreachable, for: ollamaTake) == .ollamaNotRunning)
    world.facts = Self.facts(ollamaSetup: .notInstalled)
    #expect(
      monitor.confirmedSetupProblem(.ollamaUnreachable, for: ollamaTake) == .ollamaNotInstalled)
    #expect(
      monitor.confirmedSetupProblem(.ollamaModelUnavailable, for: ollamaTake)
        == .ollamaModelNotInstalled)
    #expect(monitor.confirmedSetupProblem(.ollamaNoModel, for: ollamaTake) == .ollamaNoModel)
    #expect(monitor.confirmedSetupProblem(.ollamaUnreachable, for: openAITake) == nil)
  }

  @Test("a missing-key take starts the warning when presence was unknown, once, with no new read")
  func missingKeyTakeTeachesPresence() throws {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: nil)
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    // Unknown presence: no warning, and a take starts with no episode.
    #expect(monitor.eligibleProblem == nil)
    let take = monitor.freezeTakeContext()
    #expect(take.episode == nil)
    let missing = Self.outcome(take, evidence: .cloudKeyMissing, tag: .cloudKeyMissing)
    monitor.ingest(missing)
    #expect(keys.reads.count == 1)
    #expect(keys.reads.first?.0 == .openAI)
    #expect(keys.reads.first?.1 == .absent)
    // The same take delivered again changes nothing.
    monitor.ingest(missing)
    #expect(keys.reads.count == 1)
    // An unreadable Keychain publishes unknown, never absent.
    monitor.ingest(Self.outcome(take, id: "take-2", evidence: .cloudKeyUnreadable))
    #expect(keys.reads.last?.1 == .unknown)
  }

  @Test("a take from an older configuration or an ended episode is not taken in")
  func staleTakesAreRejected() throws {
    let world = World()
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    let take = monitor.freezeTakeContext()
    #expect(take.episode != nil)
    // A, then B, then A: the first A's take says nothing.
    world.configuration = Self.egOne
    world.configuration = Self.openAI
    monitor.ingest(Self.outcome(take, evidence: .cloudKeyMissing, tag: .cloudKeyMissing))
    #expect(keys.reads.isEmpty)
    // Repaired, then broken again in the same configuration: a new episode.
    let second = monitor.freezeTakeContext()
    world.facts = Self.facts(openAIKeySaved: true)
    _ = monitor.currentContext()
    #expect(monitor.currentEpisode == nil)
    world.facts = Self.facts(openAIKeySaved: false)
    _ = monitor.currentContext()
    #expect(monitor.currentEpisode?.rawValue != second.episode)
    monitor.ingest(Self.outcome(second, id: "take-2", evidence: .cloudKeyMissing))
    #expect(keys.reads.isEmpty)
  }

  @Test("a take that started with no episode is still rejected after A, then B, then A")
  func episodelessStaleTakeIsRejected() throws {
    let world = World()
    // Unknown presence: no episode, so only the configuration revision can tell this take is old.
    world.facts = Self.facts(openAIKeySaved: nil)
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    let take = monitor.freezeTakeContext()
    #expect(take.episode == nil)
    world.configuration = Self.egOne
    world.configuration = Self.openAI
    monitor.ingest(Self.outcome(take, evidence: .cloudKeyMissing, tag: .cloudKeyMissing))
    #expect(keys.reads.isEmpty)
    // Control: the same evidence from a take of the current configuration is taken in.
    monitor.ingest(
      Self.outcome(monitor.freezeTakeContext(), id: "take-2", evidence: .cloudKeyMissing))
    #expect(keys.reads.count == 1)
  }

  @Test("an Ollama take is believed only if it observed after the service last committed")
  func ollamaTakeOrdering() throws {
    let world = World()
    world.configuration = Self.ollama
    world.facts = Self.facts(ollamaSetup: .ready)
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    let take = monitor.freezeTakeContext()
    let observedAt = ContinuousClock.now
    // The service committed AFTER the take observed: the service wins.
    world.ollamaLastCommitAt = observedAt.advanced(by: .seconds(1))
    monitor.ingest(
      Self.outcome(take, evidence: .ollamaUnreachable, tag: .ollamaNotRunning, at: observedAt))
    #expect(monitor.eligibleProblem == nil)
    // A later take that observed after the commit is believed.
    monitor.ingest(
      Self.outcome(
        take, id: "take-2", evidence: .ollamaUnreachable, tag: .ollamaNotRunning,
        at: observedAt.advanced(by: .seconds(2))))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
    #expect(keys.reads.isEmpty)
  }

  // #5394: a ChatGPT sign-out would mark the person's saved API key as missing or refused.
  @Test("a ChatGPT plan take warns about the sign-in and says nothing about the saved API key")
  func chatGPTPlanTakeLeavesTheKeyAlone() throws {
    let world = World()
    var facts = Self.facts(openAIKeySaved: true)
    facts.chatGPTPlan = ChatGPTPlanFact(session: .present, signedOutByServer: false, revision: 1)
    world.facts = facts
    world.configuration = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-test", credentialRevision: 1, openAIAuth: .chatGPTPlan)
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == nil)
    let start = ContinuousClock.now
    monitor.ingest(
      Self.outcome(monitor.freezeTakeContext(), evidence: .cloudKeyMissing, at: start))
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), id: "take-2", evidence: .cloudKeyRejectedClassified,
        tag: .cloudKeyRejected, at: start.advanced(by: .seconds(1))))
    #expect(monitor.eligibleProblem == .chatGPTSignedOut)
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-3", context: monitor.freezeTakeContext(), result: .polished, evidence: nil,
        setupProblem: nil, observedAt: start.advanced(by: .seconds(2))))
    #expect(monitor.eligibleProblem == nil)
    #expect(keys.reads.isEmpty)
    #expect(keys.keyOutcomes.isEmpty)
  }

  @Test("a key rejected during dictation warns with no Settings visit; a later success repairs it")
  func rejectedKeyLearnedFromDictation() throws {
    let world = World()
    // After relaunch: the key is saved and nothing has checked it.
    world.facts = Self.facts(openAIKeySaved: true)
    let keys = KeyLog()
    let monitor = Self.takeMonitor(world, keys: keys)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.eligibleProblem == nil)
    let take = monitor.freezeTakeContext()
    let start = ContinuousClock.now
    monitor.ingest(
      Self.outcome(take, evidence: .cloudKeyRejected, tag: .cloudKeyRejected, at: start))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // An older success arriving late changes nothing.
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-old", context: take, result: .polished, evidence: nil, setupProblem: nil,
        observedAt: start.advanced(by: .seconds(-1))))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // A newer take that polished: the key works again.
    let next = monitor.freezeTakeContext()
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-2", context: next, result: .polished, evidence: nil, setupProblem: nil,
        observedAt: start.advanced(by: .seconds(1))))
    #expect(monitor.eligibleProblem == nil)
    #expect(keys.reads.isEmpty, "no key read was stamped, so no presence is published")
    // #4721: each newer answer about the key reached the shared verdict store; the late older
    // success did not.
    #expect(keys.keyOutcomes.map(\.rejected) == [true, false])
    #expect(keys.keyOutcomes.allSatisfy { $0.provider == .openAI && $0.revision == 1 })
    // Rejected again later: the warning returns.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), id: "take-3", evidence: .cloudKeyRejected,
        tag: .cloudKeyRejected, at: start.advanced(by: .seconds(2))))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    #expect(keys.keyOutcomes.map(\.rejected) == [true, false, true])
    // A refusal known only from body text renews this monitor's warning but is not shared as
    // a new answer about the key.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), id: "take-4", evidence: .cloudKeyRejectedClassified,
        tag: .cloudKeyRejected, at: start.advanced(by: .seconds(3))))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    #expect(keys.keyOutcomes.map(\.rejected) == [true, false, true])
    // A new key starts clean (the saved key's revision moves in the facts and the
    // configuration together, as `SavedKeyPresence` moves both in the app).
    world.facts = Self.facts(openAIKeySaved: true, openAIRevision: 2)
    world.configuration = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-test", credentialRevision: 2)
    #expect(monitor.eligibleProblem == nil)
  }

  @Test("an Ollama take that polished repairs an old failure; a short take does not")
  func ollamaRepairAndRecurrence() throws {
    let world = World()
    world.configuration = Self.ollama
    // The service's last word (no Settings page watching) says Ollama is not running.
    world.facts = Self.facts(ollamaSetup: .installedNotRunning)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    let take = monitor.freezeTakeContext()
    monitor.ingest(
      Self.outcome(take, evidence: .ollamaUnreachable, tag: .ollamaNotRunning, at: start))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
    // Too short: no model was asked, so it proves nothing.
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-short", context: monitor.freezeTakeContext(), result: .bypassed,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(1))))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
    // Started outside the app, then a dictation polished.
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-2", context: monitor.freezeTakeContext(), result: .polished,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(2))))
    #expect(monitor.eligibleProblem == nil)
    #expect(monitor.currentEpisode == nil, "a repair ends the episode, it does not only pause it")
    // Stopped again.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), id: "take-3", evidence: .ollamaUnreachable,
        tag: .ollamaNotRunning, at: start.advanced(by: .seconds(3))))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
  }

  private static func openAIFacts(verdict: PolishCloudVerdict?) -> PolishSetupFacts {
    withVerdict(facts(openAIKeySaved: true), verdict)
  }

  @Test("the newest of the key check and a dictation's own request decides, both ways")
  func keyCheckAndTakesAreOrdered() throws {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: true)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    // A dictation's request is rejected.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .cloudKeyRejected, tag: .cloudKeyRejected,
        at: start))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // An OLDER key check that accepted the key arrives late: the rejection stands.
    world.facts = Self.openAIFacts(
      verdict: PolishCloudVerdict(
        provider: .openAI, credentialRevision: 1, result: .accepted,
        decidedAt: start.advanced(by: .seconds(-1))))
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // A NEWER key check accepts it: the warning clears.
    world.facts = Self.openAIFacts(
      verdict: PolishCloudVerdict(
        provider: .openAI, credentialRevision: 1, result: .accepted,
        decidedAt: start.advanced(by: .seconds(1))))
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == nil)
    // The key check rejects it; then a NEWER dictation polishes: the warning clears again.
    world.facts = Self.openAIFacts(
      verdict: PolishCloudVerdict(
        provider: .openAI, credentialRevision: 1, result: .rejected,
        decidedAt: start.advanced(by: .seconds(2))))
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-2", context: monitor.freezeTakeContext(), result: .polished,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(3))))
    #expect(monitor.eligibleProblem == nil)
  }

  @Test("Gemini: a typed rejection confirms with no key check; body text alone does not")
  func geminiRejectionNeedsTypedEvidence() {
    let world = World()
    let monitor = Self.monitor(world)
    let gemini = PolishSetupTakeContext(
      provider: .gemini, model: "gemini-test", configurationRevision: 0, episode: nil)
    #expect(monitor.confirmedSetupProblem(.cloudKeyRejected, for: gemini) == .cloudKeyRejected)
    #expect(monitor.confirmedSetupProblem(.cloudKeyRejectedClassified, for: gemini) == nil)
    let openAI = PolishSetupTakeContext(
      provider: .openAI, model: "gpt-test", configurationRevision: 0, episode: nil)
    #expect(
      monitor.confirmedSetupProblem(.cloudKeyRejectedClassified, for: openAI) == .cloudKeyRejected)
  }

  /// The saved-key owner as the app wires it: the monitor's key evidence lands in the facts.
  private static func presenceMonitor(_ world: World) -> PolishSetupMonitor {
    let monitor = PolishSetupMonitor(
      readInputs: { world.inputs },
      recordKeyEvidence: { _, state, _ in
        world.facts = Self.facts(openAIKeySaved: state.asSavedFlag)
      })
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    return monitor
  }

  @Test(
    "unknown presence: a rejection warns, a later success ends that episode, a new rejection starts afresh"
  )
  func unknownPresenceRejectionEpisodes() throws {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: nil)
    let monitor = Self.presenceMonitor(world)
    monitor.start()
    defer { monitor.stop() }
    #expect(monitor.currentEpisode == nil)
    let start = ContinuousClock.now
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-1", context: monitor.freezeTakeContext(), result: .failed,
        evidence: .cloudKeyRejected, setupProblem: .cloudKeyRejected,
        observedAt: start.advanced(by: .milliseconds(5)), keyReadAt: start))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    let first = try #require(monitor.currentEpisode)
    let ticket = try #require(monitor.cardTicket())
    monitor.cardPresented(ticket)
    #expect(monitor.cardTicket() == nil, "the card was spent for this episode")

    // A later dictation polished with the same key: the episode ends.
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-2", context: monitor.freezeTakeContext(), result: .polished,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(1)),
        keyReadAt: start.advanced(by: .milliseconds(900))))
    #expect(monitor.eligibleProblem == nil)
    #expect(monitor.currentEpisode == nil)

    // Rejected again: a NEW episode, with the card allowed again.
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-3", context: monitor.freezeTakeContext(), result: .failed,
        evidence: .cloudKeyRejected, setupProblem: .cloudKeyRejected,
        observedAt: start.advanced(by: .seconds(2)),
        keyReadAt: start.advanced(by: .milliseconds(1900))))
    let second = try #require(monitor.currentEpisode)
    #expect(second != first)
    #expect(monitor.cardTicket() != nil)
  }

  @Test("another model from the same provider keeps a rejected key's warning; a new key clears it")
  func rejectionBelongsToTheKeyNotTheModel() throws {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: true)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .cloudKeyRejected, tag: .cloudKeyRejected))
    let before = try #require(monitor.currentEpisode)
    // Another OpenAI model, same saved key.
    world.configuration = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-other", credentialRevision: 1)
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    #expect(monitor.currentEpisode != before, "a new configuration is a new episode")
    // A new key.
    world.facts = Self.facts(openAIKeySaved: true, openAIRevision: 2)
    world.configuration = PolishSetupConfiguration(
      provider: .openAI, model: "gpt-other", credentialRevision: 2)
    #expect(monitor.eligibleProblem == nil)
  }

  @Test("a key a dictation proved rejected is never offered as the way back")
  func goBackHonorsDictationEvidence() throws {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: true)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .cloudKeyRejected, tag: .cloudKeyRejected))
    // The person picks EG-1, which is not downloaded, then tries to leave AI Polish.
    world.facts = Self.facts(egOneInstall: .notInstalled, openAIKeySaved: true)
    world.configuration = Self.egOne
    #expect(monitor.readiness(for: .openAI) == .problem(.cloudKeyRejected(.openAI)))
    let request = try #require(
      PolishSetupLeaveGuard.request(
        for: .sidebar(.history), from: PolishSetupScope.dictation.guardedState,
        scope: .dictation, monitor: monitor, previousProvider: .openAI,
        currentProvider: .egOne, keyNotSaved: false))
    #expect(request.goBackProvider == nil, "offered a way back to a key known to be rejected")
  }

  // #4473
  @Test("the prompt subject and the leave request carry the EG-1 size being set up")
  func promptSubjectAndLeaveRequestCarryTheEGOneSize() throws {
    let world = World()
    world.facts = Self.facts(egOneInstall: .notInstalled, openAIKeySaved: true)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    world.configuration = PolishSetupConfiguration(
      provider: .egOne, model: "eg-1", credentialRevision: nil, egOneSize: .micro)
    #expect(monitor.eligibleProblem == .localEngineNotDownloaded(.egOne))
    #expect(monitor.promptSubject?.egOneSize == .micro)
    let request = try #require(
      PolishSetupLeaveGuard.request(
        for: .sidebar(.history), from: PolishSetupScope.dictation.guardedState,
        scope: .dictation, monitor: monitor, previousProvider: .openAI,
        currentProvider: .egOne, keyNotSaved: false))
    #expect(request.egOneSize == .micro)
    #expect(request.promptSubject.egOneSize == .micro)
  }

  @Test("each provider keeps its own dictation evidence: Gemini working says nothing about OpenAI")
  func cloudEvidenceIsPerProvider() throws {
    let world = World()
    var facts = Self.facts(openAIKeySaved: true)
    facts = PolishSetupFacts(
      egOneInstall: facts.egOneInstall, egOneHealth: facts.egOneHealth,
      s1MiniInstall: facts.s1MiniInstall, s1MiniHealth: facts.s1MiniHealth,
      appleStatus: facts.appleStatus, appleFailureReasons: [], appleIsChecking: false,
      validationProvider: nil, cloudValidation: .idle,
      credentialRevisions: [.openAI: 1, .gemini: 1], cloudVerdicts: [:],
      openAIKeySaved: true, geminiKeySaved: true, claudeKeySaved: true,
      ollamaSetup: .ready, ollamaModel: .installed)
    world.facts = facts
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .cloudKeyRejected, tag: .cloudKeyRejected,
        at: start))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // Gemini, then a Gemini dictation that polished.
    world.configuration = PolishSetupConfiguration(
      provider: .gemini, model: "gemini-test", credentialRevision: 1)
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-gemini", context: monitor.freezeTakeContext(), result: .polished,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(1))))
    #expect(monitor.readiness(for: .openAI) == .problem(.cloudKeyRejected(.openAI)))
    // Back to OpenAI: its key is still known to be rejected.
    world.configuration = Self.openAI
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
  }

  @Test("Ollama not running holds across a model change; a missing model only for that model")
  func ollamaEvidenceAcrossModels() {
    let world = World()
    world.configuration = Self.ollama
    world.facts = Self.facts(ollamaSetup: .ready)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .ollamaUnreachable, tag: .ollamaNotRunning,
        at: start))
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
    // Another Ollama model: the server is still not running.
    world.configuration = PolishSetupConfiguration(
      provider: .ollama, model: "llama3:8b", credentialRevision: nil)
    #expect(monitor.eligibleProblem == .ollamaNotRunning)
    // A missing model is about that model only.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), id: "take-2", evidence: .ollamaModelUnavailable,
        tag: .ollamaModelNotInstalled, at: start.advanced(by: .seconds(1))))
    #expect(monitor.eligibleProblem == .ollamaModelNotInstalled)
    world.configuration = Self.ollama
    #expect(monitor.eligibleProblem == nil, "another model's missing model was applied")
  }

  @Test("a check that could not tell never erases a newer definitive answer about the key")
  func inconclusiveKeepsTheDefinitiveAnswer() {
    let world = World()
    world.facts = Self.facts(openAIKeySaved: true)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    // T1: a dictation's request was rejected.
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .cloudKeyRejected, tag: .cloudKeyRejected,
        at: start))
    #expect(monitor.eligibleProblem == .cloudKeyRejected(.openAI))
    // T2: the key check accepted it. T3: a later check could not tell (offline).
    let accepted = PolishCloudVerdict(
      provider: .openAI, credentialRevision: 1, result: .accepted,
      decidedAt: start.advanced(by: .seconds(1)))
    world.facts = Self.withVerdict(
      Self.facts(openAIKeySaved: true),
      PolishCloudVerdict(
        provider: .openAI, credentialRevision: 1, result: .inconclusive,
        decidedAt: start.advanced(by: .seconds(2)), definitive: accepted.lastDefinitive))
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == nil, "the T1 rejection came back over the T2 repair")
  }

  @Test("Ollama: a success with model B never erases model A's missing-model answer")
  func ollamaModelEvidenceIsPerModel() {
    let world = World()
    world.configuration = Self.ollama
    world.facts = Self.facts(ollamaSetup: .ready)
    let monitor = Self.takeMonitor(world, keys: KeyLog())
    monitor.start()
    defer { monitor.stop() }
    let start = ContinuousClock.now
    monitor.ingest(
      Self.outcome(
        monitor.freezeTakeContext(), evidence: .ollamaModelUnavailable,
        tag: .ollamaModelNotInstalled, at: start))
    #expect(monitor.eligibleProblem == .ollamaModelNotInstalled)
    world.configuration = PolishSetupConfiguration(
      provider: .ollama, model: "llama3:8b", credentialRevision: nil)
    monitor.ingest(
      PolishTakeOutcome(
        takeID: "take-b", context: monitor.freezeTakeContext(), result: .polished,
        evidence: nil, setupProblem: nil, observedAt: start.advanced(by: .seconds(1))))
    #expect(monitor.eligibleProblem == nil)
    world.configuration = Self.ollama
    #expect(monitor.eligibleProblem == .ollamaModelNotInstalled)
    // Leaving for another provider: Ollama is not offered back while a model is known missing
    // and the way back cannot say which model it would select.
    world.configuration = Self.openAI
    #expect(monitor.readiness(for: .ollama) == .unknown)
  }
}

// MARK: - Apple Intelligence repair input (#3897)

extension PolishSetupMonitorTests {

  /// #3897: a dictation Apple Intelligence polished is the proof a hands-free user gives that
  /// they fixed it; the monitor passes every such take on, whatever the warnings say, and the
  /// availability coordinator decides. When this is wrong, "turned off" outlives the fix.
  @Test("every accepted Apple take that polished is passed on, and nothing else is")
  func applePolishedTakesArePassedOn() {
    let world = World()
    let apple = PolishSetupConfiguration(
      provider: .appleIntelligence, model: "apple", credentialRevision: nil)
    world.configuration = apple
    world.facts = Self.facts(appleStatus: .available)
    var calls = 0
    let monitor = PolishSetupMonitor(
      readInputs: { world.inputs }, appleRefresh: { calls += 1 })
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    monitor.start()
    defer { monitor.stop() }

    func take(_ id: String, _ result: PolishTakeResult) -> PolishTakeOutcome {
      PolishTakeOutcome(
        takeID: id, context: monitor.freezeTakeContext(), result: result, evidence: nil,
        setupProblem: nil, observedAt: .now)
    }
    // Facts already say available: still passed on (no readiness filter here).
    monitor.ingest(take("a1", .polished))
    #expect(calls == 1)
    // The same take delivered twice is taken in once.
    monitor.ingest(take("a1", .polished))
    #expect(calls == 1)
    world.facts = Self.facts(
      appleStatus: .unavailable, appleFailureReasons: [.appleIntelligenceDisabled])
    monitor.ingest(take("a2", .polished))
    #expect(calls == 2)
    // A take that asked no model proves nothing.
    monitor.ingest(take("a3", .bypassed))
    monitor.ingest(take("a4", .skippedWithNotice))
    #expect(calls == 2)

    // Other providers' polished takes are not Apple's.
    world.configuration = Self.ollama
    monitor.ingest(take("o1", .polished))
    world.configuration = Self.egOne
    monitor.ingest(take("e1", .polished))
    #expect(calls == 2)
  }
}

// MARK: - A local engine stopped outside the app (#3988 chunk 4)

extension PolishSetupMonitorTests {

  private static func stop(
    _ generation: Int, _ provider: LLMProvider = .egOne,
    _ pressure: OutsideStopContext.MemoryPressure? = .warning
  ) -> OutsideStopContext {
    OutsideStopContext(provider: provider, generation: generation, memoryPressure: pressure)
  }

  /// EG-1 and S1-mini installed; `egOneStop` is EG-1's unresolved outside stop, if any.
  private static func localFacts(
    egOneStop: OutsideStopContext? = nil, s1MiniStop: OutsideStopContext? = nil,
    egOneHealth: EGOneHealth = .green
  ) -> PolishSetupFacts {
    var facts = PolishSetupFacts(
      egOneInstall: .installed(version: "1.2"), egOneHealth: egOneHealth,
      s1MiniInstall: .installed(version: "1"), s1MiniHealth: .green,
      appleStatus: .available, appleFailureReasons: [], appleIsChecking: false,
      validationProvider: nil, cloudValidation: .idle, credentialRevisions: [:],
      cloudVerdicts: [:], openAIKeySaved: true, geminiKeySaved: true, claudeKeySaved: true,
      ollamaSetup: .ready, ollamaModel: .installed)
    facts.egOneOutsideStop = egOneStop
    facts.s1MiniOutsideStop = s1MiniStop
    return facts
  }

  private static func stoppedWorld(_ stop: OutsideStopContext? = Self.stop(1)) -> World {
    let world = World()
    world.configuration = Self.egOne
    world.facts = Self.localFacts(egOneStop: stop)
    return world
  }

  /// A take that missed polish because `stop` left no engine.
  private static func missed(
    _ take: PolishSetupTakeContext, id: String, stop: OutsideStopContext?,
    result: PolishTakeResult = .skippedSilently,
    evidence: PolishSetupEvidence? = .localEngineNotReady,
    recovery: OutsideStopContext? = nil
  ) -> PolishTakeOutcome {
    PolishTakeOutcome(
      takeID: id, context: take, result: result, evidence: evidence, setupProblem: nil,
      observedAt: .now, outsideStopMiss: stop, outsideStopMissedAt: Date(),
      outsideStopRecovery: recovery)
  }

  @Test(
    "an installed engine stopped from outside reads informational; a failed restart or no stop does not"
  )
  func stoppedOutsideReadiness() {
    let s1Stop = Self.stop(4, .s1Mini, nil)
    #expect(
      PolishSetupReadiness.evaluate(
        provider: .egOne, facts: Self.localFacts(egOneStop: Self.stop(1)))
        == .problem(.localEngineStoppedOutside(.egOne, Self.stop(1))))
    #expect(
      PolishSetupReadiness.evaluate(provider: .s1Mini, facts: Self.localFacts(s1MiniStop: s1Stop))
        == .problem(.localEngineStoppedOutside(.s1Mini, s1Stop)))
    #expect(PolishSetupReadiness.evaluate(provider: .egOne, facts: Self.localFacts()) == .noProblem)
    // The restart failed: its own red status speaks, not this notice.
    #expect(
      PolishSetupReadiness.evaluate(
        provider: .egOne,
        facts: Self.localFacts(egOneStop: Self.stop(1), egOneHealth: .red(reason: "crashed_twice")))
        == .noProblem)
    #expect(
      PolishSetupProblem.localEngineStoppedOutside(.egOne, Self.stop(1)).isActionable == false)
    #expect(
      PolishSetupProblem.localEngineStoppedOutside(.egOne, Self.stop(1)).telemetryTag
        == "local_stopped_outside")
  }

  @Test("an outside stop raises no leave dialog, banner, menu line, sidebar tag or setup card")
  func stoppedOutsideIsOffEverySetupSurface() {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    _ = monitor.currentContext()
    #expect(monitor.eligibleProblem == .localEngineStoppedOutside(.egOne, Self.stop(1)))
    for surface in PolishSetupSurface.allCases {
      #expect(monitor.shows(surface) == false, "\(surface)")
    }
    #expect(monitor.cardTicket() == nil)
  }

  @Test(
    "a take that missed polish earns one notice, kept when the engine comes back before or after")
  func noticeSurvivesRecovery() throws {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    let take = monitor.freezeTakeContext()
    #expect(take.episode != nil, "the take started inside the stopped-outside episode")
    // The engine came back before the take was taken in: that episode ended.
    world.facts = Self.localFacts()
    let outcome = Self.missed(take, id: "take-1", stop: Self.stop(1))
    #expect(monitor.ingest(outcome))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: outcome))
    #expect(ticket.stop == Self.stop(1), "the frozen stop, pressure included")
    // Asking spends nothing.
    #expect(monitor.outsideStopNoticeTicket(for: outcome) == ticket)
    // Ready again between offering and first render: still presented, once.
    world.facts = Self.localFacts()
    #expect(monitor.outsideStopNoticePresented(ticket))
    #expect(monitor.outsideStopNoticeStillApplies(ticket), "a shown notice stays after ready")
    #expect(
      monitor.outsideStopNoticePresented(ticket) == false, "a duplicate receipt spends nothing")
    #expect(monitor.outsideStopNoticeTicket(for: outcome) == nil)
  }

  @Test("once per stop: a second take for the same stop earns nothing; each new stop earns its own")
  func oncePerStop() throws {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    let first = Self.missed(monitor.freezeTakeContext(), id: "a", stop: Self.stop(1))
    let sameStop = Self.missed(monitor.freezeTakeContext(), id: "b", stop: Self.stop(1))
    #expect(monitor.ingest(first))
    #expect(monitor.ingest(sameStop))
    // Not presented yet: the allowance is kept for this stop, and the newer take owns it now
    // (a recording starting cleared the older take's card).
    #expect(monitor.outsideStopNoticeTicket(for: first) == nil)
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: sameStop))
    #expect(ticket.takeID == "b")
    #expect(monitor.outsideStopNoticePresented(ticket))
    #expect(monitor.outsideStopNoticeTicket(for: sameStop) == nil)

    // A second stop, with no ready the monitor ever saw in between: its own allowance.
    world.facts = Self.localFacts(egOneStop: Self.stop(2))
    let next = Self.missed(monitor.freezeTakeContext(), id: "c", stop: Self.stop(2))
    #expect(monitor.ingest(next))
    let nextTicket = try #require(monitor.outsideStopNoticeTicket(for: next))
    #expect(nextTicket.stop.generation == 2)
    #expect(monitor.outsideStopNoticePresented(nextTicket))
    // A repeated delivery of a take already taken in is refused.
    #expect(monitor.ingest(next) == false)
  }

  @Test(
    "only a frozen miss earns: polished, recovery-only, bypassed and other-engine outcomes do not")
  func onlyAFrozenMissEarns() {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    let take = monitor.freezeTakeContext()
    let notEarning = [
      Self.missed(take, id: "polished", stop: Self.stop(1), result: .polished, evidence: nil),
      Self.missed(take, id: "recovery", stop: nil, recovery: Self.stop(1)),
      Self.missed(take, id: "bypassed", stop: Self.stop(1), result: .bypassed, evidence: nil),
      Self.missed(take, id: "other", stop: Self.stop(1, .s1Mini)),
      Self.missed(take, id: "ordinary", stop: nil),
    ]
    for outcome in notEarning {
      #expect(PolishSetupMonitor.outsideStopMissed(outcome) == nil, "\(outcome.takeID)")
      monitor.ingest(outcome)
      #expect(monitor.outsideStopNoticeTicket(for: outcome) == nil, "\(outcome.takeID)")
    }
    #expect(monitor.outsideStopNotices.earned.isEmpty)
  }

  @Test("a changed setup, onboarding not finished or a failed restart holds the notice back")
  func noticeHeldBack() throws {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    let outcome = Self.missed(monitor.freezeTakeContext(), id: "take-1", stop: Self.stop(1))
    #expect(monitor.ingest(outcome))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: outcome))

    world.onboardingComplete = false
    #expect(monitor.outsideStopNoticeTicket(for: outcome) == nil)
    #expect(monitor.outsideStopNoticePresented(ticket) == false, "a refused receipt spends nothing")
    world.onboardingComplete = true
    #expect(monitor.outsideStopNoticeTicket(for: outcome) == ticket, "the allowance was kept")

    // The restart failed: its red status takes over, the stop's context notwithstanding.
    world.facts = Self.localFacts(
      egOneStop: Self.stop(1), egOneHealth: .red(reason: "crashed_twice"))
    #expect(monitor.outsideStopNoticeTicket(for: outcome) == nil)
    #expect(monitor.outsideStopNoticeStillApplies(ticket) == false)
    world.facts = Self.localFacts()

    // Another model is a different setup: the notice no longer applies, and a take from
    // before the change is not taken in.
    world.configuration = PolishSetupConfiguration(
      provider: .s1Mini, model: "s1-mini", credentialRevision: nil)
    #expect(monitor.outsideStopNoticeStillApplies(ticket) == false)
    #expect(monitor.ingest(Self.missed(outcome.context, id: "late", stop: Self.stop(1))) == false)
  }

  @Test("an unshown notice survives switching away and back; a shown one is never earned again")
  func noticeAcrossConfigurationChanges() throws {
    let world = Self.stoppedWorld()
    let monitor = Self.monitor(world)
    let before = Self.missed(monitor.freezeTakeContext(), id: "a", stop: Self.stop(1))
    #expect(monitor.ingest(before))
    let oldTicket = try #require(monitor.outsideStopNoticeTicket(for: before))

    // Away to S1-mini and back to EG-1 while the stop is still outstanding: a new revision.
    world.configuration = PolishSetupConfiguration(
      provider: .s1Mini, model: "s1-mini", credentialRevision: nil)
    world.configuration = Self.egOne
    #expect(monitor.outsideStopNoticeTicket(for: before) == nil, "the old take's ticket is stale")
    let after = Self.missed(monitor.freezeTakeContext(), id: "b", stop: Self.stop(1))
    #expect(monitor.ingest(after))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: after))
    #expect(ticket.configurationRevision > oldTicket.configurationRevision)
    #expect(
      monitor.outsideStopNoticePresented(oldTicket) == false, "a replaced ticket spends nothing")
    #expect(monitor.outsideStopNoticePresented(ticket))
    #expect(monitor.outsideStopNoticePresented(ticket) == false)

    // Shown, then away and back again: the same stop is never told twice.
    world.configuration = PolishSetupConfiguration(
      provider: .s1Mini, model: "s1-mini", credentialRevision: nil)
    world.configuration = Self.egOne
    let again = Self.missed(monitor.freezeTakeContext(), id: "c", stop: Self.stop(1))
    #expect(monitor.ingest(again))
    #expect(monitor.outsideStopNoticeTicket(for: again) == nil)
  }

  @Test("many later stops never drop a notice still waiting, nor let a spent stop earn again")
  func noTrimmingOfNotices() throws {
    var notices = OutsideStopNotices()
    let earnedFirst = notices.earn(
      Self.stop(1), configurationRevision: 1, missedAt: .distantPast, takeID: "t1")
    #expect(earnedFirst)
    let waiting = try #require(notices.ticket(for: Self.stop(1), ownedBy: "t1"))
    let earnedSecond = notices.earn(
      Self.stop(2), configurationRevision: 1, missedAt: .distantPast, takeID: "t2")
    #expect(earnedSecond)
    let spent = try #require(notices.ticket(for: Self.stop(2), ownedBy: "t2"))
    let spentOnce = notices.presented(spent)
    #expect(spentOnce)
    for generation in 3...40 {
      notices.earn(
        Self.stop(generation), configurationRevision: 1, missedAt: .distantPast,
        takeID: "t\(generation)")
    }
    #expect(notices.ticket(for: Self.stop(1), ownedBy: "t1") == waiting)
    let waitingPresented = notices.presented(waiting)
    #expect(waitingPresented)
    let sameRevision = notices.earn(
      Self.stop(2), configurationRevision: 1, missedAt: .distantPast, takeID: "later")
    #expect(sameRevision == false)
    let newRevision = notices.earn(
      Self.stop(2), configurationRevision: 9, missedAt: .distantPast, takeID: "later-still")
    #expect(newRevision == false, "spent stays spent")
    #expect(notices.ticket(for: Self.stop(2), ownedBy: "later") == nil)
  }

  @Test("the notice has one copy owner: the memory sentence only for warning or critical")
  func noticeCopy() {
    let generic = PolishSetupSurfaceCopy.outsideStopNotice(Self.stop(1, .egOne, .normal))
    let unknown = PolishSetupSurfaceCopy.outsideStopNotice(Self.stop(1, .egOne, nil))
    let low = PolishSetupSurfaceCopy.outsideStopNotice(Self.stop(1, .egOne, .critical))
    #expect(
      generic == "This dictation was pasted without AI polish. We'll try again automatically.")
    #expect(unknown == generic)
    #expect(
      low
        == "This dictation was pasted without AI polish. Your Mac was low on memory at the time. Closing some apps or choosing a lighter polish engine can help. We'll try again automatically."
    )
    #expect(PolishSetupSurfaceCopy.outsideStopTitle == "AI polish skipped")
  }
}

// MARK: - The repeat notice and the 24-hour quiet (#3988 chunk 6)

extension PolishSetupMonitorTests {

  /// The wall clock the policy reads, moved by hand. No test sleeps for a window.
  @MainActor
  final class Clock {
    var wall = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ seconds: TimeInterval) { wall = wall.addingTimeInterval(seconds) }
  }

  /// A throwaway defaults domain, never the app's or the shared settings suite.
  private static func scratchDefaults() throws -> (UserDefaults, () -> Void) {
    let name = "ew-3988-notice-\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(name))
    return (defaults, { defaults.removePersistentDomain(forName: name) })
  }

  private static func policyMonitor(
    _ world: World, clock: Clock, store: OutsideStopNoticeStore
  ) -> PolishSetupMonitor {
    let monitor = PolishSetupMonitor(
      readInputs: { world.inputs }, noticeStore: store, wallNow: { clock.wall })
    world.onTransition = { [weak monitor] in monitor?.configurationOrEligibilityChanged() }
    return monitor
  }

  /// A miss observed NOW on `clock` for `stop`, taken in (not yet asked about).
  private static func miss(
    _ monitor: PolishSetupMonitor, _ world: World, clock: Clock, stop: OutsideStopContext,
    id: String = UUID().uuidString
  ) -> PolishTakeOutcome {
    if stop.provider == .s1Mini {
      world.configuration = PolishSetupConfiguration(
        provider: .s1Mini, model: "s1-mini", credentialRevision: nil)
      world.facts = Self.localFacts(s1MiniStop: stop)
    } else {
      world.configuration = Self.egOne
      world.facts = Self.localFacts(egOneStop: stop)
    }
    let outcome = PolishTakeOutcome(
      takeID: id, context: monitor.freezeTakeContext(), result: .skippedSilently,
      evidence: .localEngineNotReady, setupProblem: nil, observedAt: .now,
      outsideStopMiss: stop, outsideStopMissedAt: clock.wall)
    return outcome
  }

  @Test("the repeat notice: a different stop missed within a day of the shown first notice")
  func escalationWindow() throws {
    for (offset, expected) in [
      (TimeInterval(-60), PolishSetupCardModel.NoticeVariant.first),
      (60, .escalated), (Self.day - 1, .escalated), (Self.day, .first), (Self.day + 60, .first),
    ] {
      let clock = Clock()
      let world = World()
      let monitor = Self.policyMonitor(
        world, clock: clock, store: OutsideStopNoticeStore(defaults: nil))
      // Stop 2's take misses BEFORE (or after) the first notice appears.
      var early: PolishTakeOutcome?
      if offset < 0 {
        early = Self.miss(monitor, world, clock: clock, stop: Self.stop(2))
        clock.advance(-offset)
      }
      let first = Self.miss(monitor, world, clock: clock, stop: Self.stop(1))
      #expect(monitor.ingest(first))
      let firstTicket = try #require(monitor.outsideStopNoticeTicket(for: first))
      #expect(firstTicket.variant == .first)
      #expect(monitor.outsideStopNoticePresented(firstTicket))
      if let early {
        // Taken in later, but it MISSED before the first notice: still a first notice.
        clock.advance(120)
        #expect(monitor.ingest(early))
        #expect(monitor.outsideStopNoticeTicket(for: early)?.variant == expected, "\(offset)")
        continue
      }
      clock.advance(offset)
      let second = Self.miss(monitor, world, clock: clock, stop: Self.stop(2))
      #expect(monitor.ingest(second))
      #expect(monitor.outsideStopNoticeTicket(for: second)?.variant == expected, "\(offset)")
    }
  }

  @Test("the miss time decides, not when the take was taken in or shown")
  func missTimeDecides() throws {
    let clock = Clock()
    let world = World()
    let monitor = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: nil))
    let first = Self.miss(monitor, world, clock: clock, stop: Self.stop(1))
    #expect(monitor.ingest(first))
    #expect(
      monitor.outsideStopNoticePresented(try #require(monitor.outsideStopNoticeTicket(for: first))))
    clock.advance(Self.day - 60)
    let second = Self.miss(monitor, world, clock: clock, stop: Self.stop(2))
    // Delivered two minutes later, past the day: it missed inside it.
    clock.advance(120)
    #expect(monitor.ingest(second))
    #expect(monitor.outsideStopNoticeTicket(for: second)?.variant == .escalated)
  }

  @Test("only an accepted presentation writes history; asking, refusal and onboarding write none")
  func historyOnlyOnPresentation() throws {
    let clock = Clock()
    let world = World()
    let store = OutsideStopNoticeStore(defaults: nil)
    let monitor = Self.policyMonitor(world, clock: clock, store: store)
    let first = Self.miss(monitor, world, clock: clock, stop: Self.stop(1))
    #expect(monitor.ingest(first))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: first))
    world.onboardingComplete = false
    #expect(monitor.outsideStopNoticePresented(ticket) == false)
    #expect(store.date(OutsideStopNoticeStore.firstShownKey(.egOne)) == nil)
    world.onboardingComplete = true
    #expect(monitor.outsideStopNoticePresented(ticket))
    #expect(store.date(OutsideStopNoticeStore.firstShownKey(.egOne)) == clock.wall)
    #expect(
      store.date(OutsideStopNoticeStore.muteUntilKey) == nil, "a first notice starts no quiet")
  }

  @Test(
    "the repeat notice starts a quiet for every engine; it stays usable; muted misses never replay")
  func quietAfterTheRepeat() throws {
    let clock = Clock()
    let world = World()
    let store = OutsideStopNoticeStore(defaults: nil)
    let monitor = Self.policyMonitor(world, clock: clock, store: store)
    let first = Self.miss(monitor, world, clock: clock, stop: Self.stop(1))
    #expect(monitor.ingest(first))
    #expect(
      monitor.outsideStopNoticePresented(try #require(monitor.outsideStopNoticeTicket(for: first))))
    clock.advance(3600)
    let repeated = Self.miss(monitor, world, clock: clock, stop: Self.stop(2))
    #expect(monitor.ingest(repeated))
    let repeatTicket = try #require(monitor.outsideStopNoticeTicket(for: repeated))
    #expect(repeatTicket.variant == .escalated)
    #expect(monitor.outsideStopNoticePresented(repeatTicket))
    #expect(
      store.date(OutsideStopNoticeStore.muteUntilKey) == clock.wall.addingTimeInterval(Self.day))
    #expect(monitor.outsideStopNoticeStillApplies(repeatTicket), "its own quiet does not end it")

    // S1-mini, an hour later: quiet.
    clock.advance(3600)
    let other = Self.miss(monitor, world, clock: clock, stop: Self.stop(7, .s1Mini))
    #expect(monitor.ingest(other))
    #expect(monitor.outsideStopNoticeTicket(for: other) == nil)
    // After the quiet, that muted take is not shown just because time passed.
    clock.advance(Self.day)
    #expect(monitor.outsideStopNoticeTicket(for: other) == nil)
    // A NEW take missing for the same stop is judged afresh.
    let fresh = Self.miss(monitor, world, clock: clock, stop: Self.stop(7, .s1Mini))
    #expect(monitor.ingest(fresh))
    #expect(monitor.outsideStopNoticeTicket(for: fresh)?.variant == .first)
  }

  @Test(
    "history and the quiet survive a relaunch; missing keys mean none; a clock set back cannot stretch it"
  )
  func persistedPolicy() throws {
    let (defaults, cleanup) = try Self.scratchDefaults()
    defer { cleanup() }
    let clock = Clock()
    // Missing keys: no history, no quiet.
    let empty = OutsideStopNoticeStore(defaults: defaults)
    #expect(empty.date(OutsideStopNoticeStore.firstShownKey(.egOne)) == nil)
    #expect(empty.date(OutsideStopNoticeStore.muteUntilKey) == nil)

    let deadline = clock.wall.addingTimeInterval(3 * Self.day)  // set while the clock read later
    empty.set(deadline, for: OutsideStopNoticeStore.muteUntilKey)
    let world = World()
    let relaunched = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: defaults))
    let take = Self.miss(relaunched, world, clock: clock, stop: Self.stop(1))
    #expect(relaunched.ingest(take))
    #expect(
      relaunched.outsideStopNoticeTicket(for: take) == nil, "the saved quiet holds after relaunch")
    // Cut to a day from now and saved, so reading again cannot push it out.
    let bounded = OutsideStopNoticeStore(defaults: defaults).date(
      OutsideStopNoticeStore.muteUntilKey)
    #expect(bounded == clock.wall.addingTimeInterval(Self.day))
    clock.advance(Self.day + 1)
    let later = Self.miss(relaunched, world, clock: clock, stop: Self.stop(2))
    #expect(relaunched.ingest(later))
    #expect(relaunched.outsideStopNoticeTicket(for: later) != nil)
  }

  @Test("the notice history is per build: separate domains, and never a unified setting")
  func storeIsolation() throws {
    let (devDefaults, cleanDev) = try Self.scratchDefaults()
    let (prodDefaults, cleanProd) = try Self.scratchDefaults()
    defer {
      cleanDev()
      cleanProd()
    }
    OutsideStopNoticeStore(defaults: devDefaults).set(
      Date(timeIntervalSince1970: 5), for: OutsideStopNoticeStore.muteUntilKey)
    #expect(
      OutsideStopNoticeStore(defaults: prodDefaults).date(OutsideStopNoticeStore.muteUntilKey)
        == nil)
    #expect(
      SettingsManager.unifiedDefaultsKeys.contains {
        $0.hasPrefix(OutsideStopNoticeStore.keyPrefix)
      }
        == false)
  }

  private static let day: TimeInterval = 24 * 60 * 60
}

// MARK: - Refused offers stay refused; history through a relaunch (#3988 chunk 6 repair)

extension PolishSetupMonitorTests {

  /// First notice for stop 1 shown, then the repeat for stop 2 shown an hour later: the quiet is on.
  private static func quietStarted(
    _ monitor: PolishSetupMonitor, _ world: World, clock: Clock
  ) throws {
    let first = Self.miss(monitor, world, clock: clock, stop: Self.stop(1))
    #expect(monitor.ingest(first))
    #expect(
      monitor.outsideStopNoticePresented(try #require(monitor.outsideStopNoticeTicket(for: first))))
    clock.advance(3600)
    let repeated = Self.miss(monitor, world, clock: clock, stop: Self.stop(2))
    #expect(monitor.ingest(repeated))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: repeated))
    #expect(ticket.variant == .escalated)
    #expect(monitor.outsideStopNoticePresented(ticket))
  }

  @Test("a take that missed during the quiet, never asked about, is not shown after it")
  func missedDuringQuietNeverReplays() throws {
    let clock = Clock()
    let world = World()
    let monitor = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: nil))
    try Self.quietStarted(monitor, world, clock: clock)
    let muted = Self.miss(monitor, world, clock: clock, stop: Self.stop(3, .egOne, .normal))
    #expect(monitor.ingest(muted))
    clock.advance(Self.day + 60)
    #expect(monitor.outsideStopNoticeTicket(for: muted) == nil)
    // A NEW take for that stop is a fresh offer with its own frozen context.
    let fresh = Self.miss(monitor, world, clock: clock, stop: Self.stop(3, .egOne, .critical))
    #expect(monitor.ingest(fresh))
    let ticket = try #require(monitor.outsideStopNoticeTicket(for: fresh))
    #expect(ticket.stop.memoryPressure == .critical)
    #expect(
      monitor.outsideStopNoticeTicket(for: muted) == nil, "the old take never gets the new offer")
    #expect(ticket.takeID == fresh.takeID)
  }

  @Test("a miss inside the quiet whose take concludes after it is not shown")
  func delayedMutedMissNeverReplays() throws {
    let clock = Clock()
    let world = World()
    let monitor = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: nil))
    try Self.quietStarted(monitor, world, clock: clock)
    clock.advance(Self.day - 1)
    let muted = Self.miss(monitor, world, clock: clock, stop: Self.stop(3))
    clock.advance(2)
    #expect(monitor.ingest(muted))
    #expect(monitor.outsideStopNoticeTicket(for: muted) == nil)
  }

  @Test("a ticket offered before the quiet cannot present inside it or after it")
  func ticketAcrossTheQuiet() throws {
    let clock = Clock()
    let world = World()
    let monitor = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: nil))
    // Stop 3's take is offered (its card waiting for a first render); the quiet then starts.
    let early = Self.miss(monitor, world, clock: clock, stop: Self.stop(3))
    #expect(monitor.ingest(early))
    let waiting = try #require(monitor.outsideStopNoticeTicket(for: early))
    try Self.quietStarted(monitor, world, clock: clock)
    #expect(monitor.outsideStopNoticePresented(waiting) == false, "drawn inside the quiet")
    clock.advance(Self.day + 60)
    #expect(monitor.outsideStopNoticePresented(waiting) == false, "the refusal outlived the quiet")
    #expect(monitor.outsideStopNoticeTicket(for: early) == nil)
  }

  @Test(
    "first-notice history and the quiet are written by real presentations and survive recreation")
  func historyThroughRecreation() throws {
    let (defaults, cleanup) = try Self.scratchDefaults()
    defer { cleanup() }
    let clock = Clock()
    let world = World()
    let first = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: defaults))
    let firstTake = Self.miss(first, world, clock: clock, stop: Self.stop(1))
    #expect(first.ingest(firstTake))
    #expect(
      first.outsideStopNoticePresented(try #require(first.outsideStopNoticeTicket(for: firstTake))))

    clock.advance(3600)
    let second = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: defaults))
    let secondTake = Self.miss(second, world, clock: clock, stop: Self.stop(2))
    #expect(second.ingest(secondTake))
    let repeatTicket = try #require(second.outsideStopNoticeTicket(for: secondTake))
    #expect(repeatTicket.variant == .escalated, "the first notice's day survived the relaunch")
    #expect(second.outsideStopNoticePresented(repeatTicket))

    clock.advance(3600)
    let third = Self.policyMonitor(
      world, clock: clock, store: OutsideStopNoticeStore(defaults: defaults))
    let thirdTake = Self.miss(third, world, clock: clock, stop: Self.stop(3))
    #expect(third.ingest(thirdTake))
    #expect(third.outsideStopNoticeTicket(for: thirdTake) == nil, "the quiet survived the relaunch")
  }
}

// MARK: - Offers belong to takes (#3988 chunk 6 repair 2)

extension PolishSetupMonitorTests {

  @Test(
    "an offer belongs to its take: old tickets, callbacks and re-deliveries never touch a newer one"
  )
  func offersBelongToTakes() throws {
    var notices = OutsideStopNotices()
    let missed = Date(timeIntervalSince1970: 1)
    let earnedA = notices.earn(
      Self.stop(1), configurationRevision: 1, missedAt: missed, takeID: "A")
    #expect(earnedA)
    let ticketA = try #require(notices.ticket(for: Self.stop(1), ownedBy: "A"))
    notices.suppress(Self.stop(1), ownedBy: "A")
    // B misses for the same stop: a fresh offer with B's own context.
    let earnedB = notices.earn(
      Self.stop(1, .egOne, .critical), configurationRevision: 1, missedAt: missed, takeID: "B")
    #expect(earnedB)
    let ticketB = try #require(notices.ticket(for: Self.stop(1), ownedBy: "B"))
    #expect(ticketB.stop.memoryPressure == .critical)
    #expect(ticketB.offer != ticketA.offer)
    #expect(notices.ticket(for: Self.stop(1), ownedBy: "A") == nil)
    // A's stale callback neither spends nor refuses B's offer.
    let staleSpend = notices.presented(ticketA)
    #expect(staleSpend == false)
    notices.suppress(Self.stop(1), ownedBy: "A")
    #expect(notices.ticket(for: Self.stop(1), ownedBy: "B") == ticketB)
    // A delivered again cannot take the stop back.
    let reEarnA = notices.earn(
      Self.stop(1), configurationRevision: 1, missedAt: missed, takeID: "A")
    #expect(reEarnA == false)
    let reEarnB = notices.earn(
      Self.stop(1), configurationRevision: 1, missedAt: missed, takeID: "B")
    #expect(reEarnB == false, "the owner re-delivered makes no new offer")
    #expect(notices.ticket(for: Self.stop(1), ownedBy: "B") == ticketB)
    let spentB = notices.presented(ticketB)
    #expect(spentB)
  }
}
