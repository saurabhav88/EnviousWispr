import EnviousWisprCore
import Foundation

/// #3147 PR4B: compacts finished meetings' audio in the background, one meeting at a time,
/// with no setting, dialog or user-visible step (plan §17 delegated choices).
///
/// It runs only when nothing more important does: dictation is idle, no meeting records or
/// transcribes, and the shared local model lane is free (`mayRun`). Preparation itself runs
/// off the main actor at utility priority (`MeetingAudioCompactor`). Every claim, check and
/// publication belongs to `MeetingCoordinator.compactAudio`; this type only chooses when and
/// which meeting.
///
/// - A meeting whose copy would save nothing is not tried again: the coordinator saves that
///   verdict on the meeting (#4989), so it holds across launches until the meeting's transcript
///   or segment lists change, which makes it a candidate again in the same session.
/// - A meeting playing when its copy was ready, or one that changed meanwhile, is tried again
///   once the meeting list changes (a later pass), never in a tight loop.
/// - A failed preparation or publication keeps the meeting's usable audio and is tried again at
///   the next launch.
/// - Quit stops it; a cancelled preparation removes its own uncommitted files.
///
/// Observation drives every wait (`MeetingWorkAdmission`): no timer and no polling.
@MainActor
final class MeetingAudioCompactionScheduler {
  struct Dependencies {
    /// Whether background work may run now: dictation idle and the local model lane free.
    var mayRun: @MainActor () -> Bool
    /// Poked when an input `mayRun` reads that is not observable changes.
    var wakes: MeetingWakeSignal?
    var log: @MainActor (String) -> Void
  }

  private weak var coordinator: MeetingCoordinator?
  private let compactor: any MeetingAudioCompacting
  private let deps: Dependencies
  private var task: Task<Void, Never>?
  /// Meetings not tried again this session (a failure, including a decline that could not be
  /// saved).
  private var settled: Set<UUID> = []
  /// Meetings tried again only after the meeting list changes (deferred while playing, or
  /// changed under their claim).
  private var deferred: Set<UUID> = []
  /// Meetings whose superseded originals were handled this session (removed, or a failure that
  /// the next launch retries).
  private var retirementSettled: Set<UUID> = []
  /// Retirements refused for now (playing, other work owns the meeting); tried again once the
  /// meeting list changes.
  private var retirementDeferred: Set<UUID> = []

  init(
    coordinator: MeetingCoordinator, compactor: any MeetingAudioCompacting,
    dependencies: Dependencies
  ) {
    self.coordinator = coordinator
    self.compactor = compactor
    self.deps = dependencies
  }

  /// Starts the background owner (after launch recovery). Repeatable.
  func start() {
    guard task == nil else { return }
    task = Task { [weak self] in await self?.run() }
  }

  /// Stops it for good (Quit). The coordinator withdraws any claim and cancels the running
  /// preparation itself.
  func stop() {
    task?.cancel()
    task = nil
  }

  var isRunning: Bool { task != nil }

  private func run() async {
    while !Task.isCancelled {
      await MeetingWorkAdmission.waitUntil(
        { [weak self] in self?.mayWork ?? true }, wakes: deps.wakes)
      guard !Task.isCancelled, let coordinator else { return }
      // Originals a committed copy supersedes go first: a copy committed this session, and the
      // resumed retirement of one a quit or crash cut short (an interrupted swap), once per
      // session. The store re-hashes every file before removing any.
      if let meetingID = nextRetirement(coordinator) {
        switch await coordinator.retireSupersededAudio(meetingID: meetingID) {
        case .removed(let count):
          deps.log("meeting compaction originals removed count=\(count)")
          retirementSettled.insert(meetingID)
        case .failed:
          retirementSettled.insert(meetingID)
        case .refused:
          retirementDeferred.insert(meetingID)
        }
        continue
      }
      guard let meetingID = nextCompaction(coordinator) else {
        // Nothing to do until the meeting list changes (a meeting became ready, or one deferred
        // may be tried again).
        let snapshot = coordinator.meetings
        await MeetingWorkAdmission.waitUntil { [weak coordinator, weak self] in
          guard let coordinator = coordinator else { return true }
          // A meeting list change, or a retirement that became possible without one (launch
          // recovery ending): the candidates read observed state, so this wakes on either.
          guard let self else { return true }
          return coordinator.meetings != snapshot || self.nextRetirement(coordinator) != nil
            || self.nextCompaction(coordinator) != nil
        }
        deferred.removeAll()
        retirementDeferred.removeAll()
        continue
      }
      switch await coordinator.compactAudio(meetingID: meetingID, with: compactor) {
      case .committed:
        deps.log("meeting compaction committed")
      case .noSavings:
        // The saved decline makes the meeting ineligible; not parked here, so a new transcript
        // this session makes it a candidate again (#4989).
        break
      case .failed:
        settled.insert(meetingID)
      case .blocked:
        // Held back by a running Save audio: the candidates read the export (observed), so the
        // meeting is tried again when it ends, not parked until the list changes.
        break
      case .deferred, .stale:
        deferred.insert(meetingID)
      }
    }
  }

  /// The next meeting a compaction may claim now, if any.
  private func nextCompaction(_ coordinator: MeetingCoordinator) -> UUID? {
    coordinator.audioCompactionCandidates().first {
      !settled.contains($0) && !deferred.contains($0)
    }
  }

  /// The next meeting whose originals may be retired now, if any.
  private func nextRetirement(_ coordinator: MeetingCoordinator) -> UUID? {
    coordinator.audioRetirementCandidates().first {
      !retirementSettled.contains($0) && !retirementDeferred.contains($0)
    }
  }

  /// Background work waits for dictation, the local model lane, recording and every pass.
  private var mayWork: Bool {
    guard let coordinator else { return true }
    return !coordinator.isCapturing && !coordinator.hasFinalPassWork && deps.mayRun()
  }
}
