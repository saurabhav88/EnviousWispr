import Foundation

/// How the recovery seams are bound to the coordinator that answers them.
///
/// **Its own namespace rather than a method on `DictationRuntime`.** The wiring
/// needed to be reachable from a test (#2356) without widening the runtime's
/// surface to get there.
enum RecoveryWiring {

  /// Keep the composition itself reachable from a test (#2356). A coordinator test and a
  /// starter test with separate fakes once both passed when the live Discard wire was cut.
  /// A user then saw the button go away while the recovery kept the engine.
  /// The kernel does not need to know the coordinator or its engine admission.
  static func access(
    binding recoveryCoordinator: RecoveryCoordinator
  ) -> RecordingStarter.RecoveryAccess {
    RecordingStarter.RecoveryAccess(
    // #1063 PR1: arm crash recovery for this start.
    makeDirective: { settings, backend, lid, polishModel, polishWireModel, fixLearnedWords in
      await recoveryCoordinator.makeDirective(
        settings: settings, backendType: backend, supportsLanguageDetection: lid,
        polishModel: polishModel, polishWireModel: polishWireModel, fixLearnedWords: fixLearnedWords)
    },
    // #1063 PR1 (Codex r3): a PTT release or concurrent-toggle stop landing in
    // the arm window mints no session, so the lifecycle coordinator sees no
    // terminal state — the starter cleans the armed spool/key directly. #1464:
    // a pre-start abort has no `RecordingOutcome`, so it routes to the
    // dedicated coordinator entry point (always a discard — nothing was
    // captured).
    cleanupArm: { id in
      recoveryCoordinator.handlePreStartAbort(recoverySessionID: id)
    },
    // #1063 PR2: the recording gate — a press while recovery holds the shared
    // engine mints no session (shows the "recovering" pill).
    isRecovering: { recoveryCoordinator.isRecovering },
    // A blocked recording asks the scan to yield between items (#1707). Capture the
    // particular attempt before giving the presenter a button that can destroy it (#5071).
    offerDiscardForBlockedStart: {
      recoveryCoordinator.pendingLiveStartSignal = true
      guard let offer = recoveryCoordinator.offeredDiscard else { return nil }
      return RecoveryDiscardControl(
        offer: offer,
        isStillWanted: { recoveryCoordinator.offeredDiscard == offer },
        perform: { recoveryCoordinator.discardActiveRecovery(offer) })
    })
  }
}
