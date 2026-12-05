import EnviousWisprCore
import EnviousWisprStorage
import Foundation
import Observation

/// The one owner of each meeting's record in memory and of the writes that make it durable
/// (#4008 F11), held by `MeetingCoordinator`. Moved out of the coordinator unchanged.
///
/// **Two copies, one truth.** `live` is each meeting's latest intended state: every change is
/// built on it and written through `MeetingFileWriter`. `records` is what is on disk, as last
/// written successfully: the coordinator's `meetings` and `record(id:)` show it, so nothing is
/// visible before its write succeeded.
///
/// **Answers can arrive in any order.** A bounded write answers on the main actor before an
/// earlier async write's continuation runs, so each write carries a sequence number: only a
/// write newer than the one already shown replaces it, and every answer, success or failure,
/// recomputes `live` from the writes still unanswered. A meeting removed meanwhile is not
/// brought back.
@MainActor
@Observable
final class MeetingRecordPersistence {
  /// What the coordinator does on each outcome: show the new records, tell the user a save
  /// failed, log a bounded save still running at its deadline, and look again at a meeting whose
  /// write was answered. Set once at construction; none runs inside a state change of this type.
  struct Events {
    var published: @MainActor () -> Void
    var failed: @MainActor (Error) -> Void
    var stillRunning: @MainActor () -> Void
    /// #5232: one write of `id` was answered, success or failure, and both copies are settled.
    /// `before` holds the two copies as they were just before that answer was applied.
    var settled: @MainActor (_ id: UUID, _ before: Copies) -> Void
  }

  /// One meeting's shown and intended copies at one moment.
  struct Copies {
    var shown: MeetingRecord?
    var live: MeetingRecord?
  }

  /// Each meeting as last written successfully.
  private(set) var records: [UUID: MeetingRecord] = [:]
  /// Each meeting's latest intended state: what every next change is built on (a pending write
  /// included), so two steps in flight never lose each other's change.
  private(set) var live: [UUID: MeetingRecord] = [:]

  /// Committed compacted-audio inventories this session knows (loaded at launch or committed
  /// here). Every record copy and write carries a meeting's entry, so no later save drops the
  /// meeting's audio authority (#3147 PR4B).
  private(set) var committedAudio: [UUID: MeetingCompressedInventory] = [:]

  /// Per meeting, the number of the latest write asked for, and of the newest one shown.
  @ObservationIgnored private var writeSequence: [UUID: Int] = [:]
  @ObservationIgnored private var durableSequence: [UUID: Int] = [:]
  /// Per meeting, writes asked for and not yet answered, oldest first: what a failed newer
  /// write rolls the live copy back to, so an earlier change still on its way is kept.
  @ObservationIgnored private var unansweredWrites:
    [UUID: [(sequence: Int, record: MeetingRecord)]] =
      [:]
  @ObservationIgnored private var lastSaveErrors: [UUID: any Error] = [:]

  func lastSaveError(for meetingID: UUID) -> (any Error)? {
    lastSaveErrors[meetingID]
  }

  @ObservationIgnored private let writer: MeetingFileWriter
  @ObservationIgnored private let events: Events

  #if DEBUG
    /// Runs after an ordinary write landed and before its answer is applied, so a test can
    /// hold that answer behind later writes in a chosen order (#4102).
    @ObservationIgnored var writeWillAnswerForTesting: (@MainActor (MeetingRecord) async -> Void)?
  #endif

  init(writer: MeetingFileWriter, events: Events) {
    self.writer = writer
    self.events = events
  }

  // MARK: - State the coordinator sets directly

  /// A meeting that exists on disk and is not yet known here (launch listing, a created
  /// start): both copies become `record`, the intended one first.
  func adopt(_ record: MeetingRecord) {
    live[record.id] = record
    records[record.id] = record
    if let inventory = record.compressedAudio { committedAudio[record.id] = inventory }
  }

  /// A commit settled from disk (barrier recovery): the shown copy is set first, then the
  /// intended one, the order the coordinator always used there.
  func adoptSettled(_ record: MeetingRecord, for meetingID: UUID) {
    records[meetingID] = record
    live[meetingID] = record
  }

  /// Only the intended copy changes: a record whose write failed twice and that the coordinator
  /// keeps as its intention.
  func adoptLive(_ record: MeetingRecord) {
    live[record.id] = record
  }

  /// A meeting whose folder is gone.
  func remove(_ meetingID: UUID) {
    live.removeValue(forKey: meetingID)
    records.removeValue(forKey: meetingID)
    committedAudio.removeValue(forKey: meetingID)
  }

  /// A committed inventory becomes part of every copy of the record held here, pending writes
  /// included. The caller publishes.
  func adoptCommittedAudio(_ inventory: MeetingCompressedInventory, for meetingID: UUID) {
    committedAudio[meetingID] = inventory
    if let record = live[meetingID] { live[meetingID] = withCommittedAudio(record) }
    if let record = records[meetingID] { records[meetingID] = withCommittedAudio(record) }
    if var pending = unansweredWrites[meetingID] {
      for i in pending.indices { pending[i].record = withCommittedAudio(pending[i].record) }
      unansweredWrites[meetingID] = pending
    }
  }

  /// Whether a write for this meeting is asked for and not yet answered.
  func hasUnansweredWrites(_ meetingID: UUID) -> Bool { unansweredWrites[meetingID] != nil }

  /// `record` with the meeting's committed inventory when it lacks one.
  func withCommittedAudio(_ record: MeetingRecord) -> MeetingRecord {
    guard record.compressedAudio == nil, let inventory = committedAudio[record.id] else {
      return record
    }
    var carried = record
    carried.commitCompressedAudio(inventory)
    return carried
  }

  // MARK: - Writes

  /// Makes `record` the live copy, writes it off the main actor in order, and shows it only
  /// once the write succeeded. False (and `events.failed`) when it could not be saved; the live
  /// copy then returns to what is on disk, unless a newer change was asked for since.
  func save(_ record: MeetingRecord, notifyFailure: Bool = true) async -> Bool {
    let sequence = beginWrite(record)
    do {
      try await writer.save(record)
      #if DEBUG
        await writeWillAnswerForTesting?(record)
      #endif
      writeSucceeded(record, sequence: sequence)
      return true
    } catch {
      lastSaveErrors[record.id] = error
      writeFailed(error, record: record, sequence: sequence, notifyFailure: notifyFailure)
      return false
    }
  }

  func reportFailure(_ error: Error) {
    events.failed(error)
  }

  /// `save` bounded by `deadline` on the caller's thread, for the quit path, which cannot
  /// suspend. True only when it landed in time. A write withdrawn before it started counts as
  /// failed and rolls back. A write still running at the deadline keeps the live copy and
  /// reports once when it ends: a success is then shown (and `lateSuccess` runs), a failure
  /// rolls back.
  func saveBounded(
    _ record: MeetingRecord, until deadline: DispatchTime,
    lateSuccess: (@MainActor () -> Void)? = nil
  ) -> Bool {
    let sequence = beginWrite(record)
    let outcome = writer.saveBounded(
      record, until: deadline,
      late: lateSettlement(record, sequence: sequence, lateSuccess: lateSuccess))
    return settle(outcome, record: record, sequence: sequence)
  }

  enum BoundedSaveStatus: Sendable, Equatable {
    case saved
    case inFlight
    case failed
  }

  /// `saveBounded` for Delete All, which suspends instead of blocking (#4102): the same
  /// deadline, answers and late report.
  func saveWithin(
    _ record: MeetingRecord, until deadline: DispatchTime,
    lateSuccess: (@MainActor () -> Void)? = nil
  ) async -> Bool {
    await saveWithinStatus(
      record, until: deadline,
      lateOutcome: { ok in if ok { lateSuccess?() } }) == .saved
  }

  /// `saveWithin` reporting whether the write landed in time, remained in flight at the deadline
  /// (`lateOutcome` runs once when it finishes), or failed/withdrew.
  func saveWithinStatus(
    _ record: MeetingRecord, until deadline: DispatchTime,
    lateOutcome: (@MainActor (Bool) -> Void)? = nil
  ) async -> BoundedSaveStatus {
    let sequence = beginWrite(record)
    let outcome = await writer.saveWithin(
      record, until: deadline,
      late: lateSettlement(record, sequence: sequence, lateOutcome: lateOutcome))
    return settleStatus(outcome, record: record, sequence: sequence)
  }

  /// The report of a bounded write that was still running at its deadline. It may reach the
  /// main actor before or after the caller's own answer; `settle` leaves a still-running write
  /// unanswered, so either order settles it once.
  private func lateSettlement(
    _ record: MeetingRecord, sequence: Int,
    lateSuccess: (@MainActor () -> Void)? = nil,
    lateOutcome: (@MainActor (Bool) -> Void)? = nil
  ) -> @Sendable (Result<Void, Error>) -> Void {
    { [weak self] result in
      Task { @MainActor in
        guard let self else {
          if case .success = result { lateOutcome?(true) } else { lateOutcome?(false) }
          return
        }
        switch result {
        case .success:
          self.writeSucceeded(record, sequence: sequence)
          lateSuccess?()
          lateOutcome?(true)
        case .failure(let error):
          self.writeFailed(error, record: record, sequence: sequence)
          lateOutcome?(false)
        }
      }
    }
  }

  /// A bounded write's answer to its caller: true only when it landed in time.
  private func settle(
    _ outcome: MeetingFileWriter.BoundedOutcome, record: MeetingRecord, sequence: Int
  ) -> Bool {
    settleStatus(outcome, record: record, sequence: sequence) == .saved
  }

  private func settleStatus(
    _ outcome: MeetingFileWriter.BoundedOutcome, record: MeetingRecord, sequence: Int
  ) -> BoundedSaveStatus {
    switch outcome {
    case .finished(.success):
      writeSucceeded(record, sequence: sequence)
      return .saved
    case .finished(.failure(let error)):
      writeFailed(error, record: record, sequence: sequence)
      return .failed
    case .withdrawn:
      writeFailed(MeetingFileWriter.WriterError.withdrawn, record: record, sequence: sequence)
      return .failed
    case .stillRunning:
      events.stillRunning()
      return .inFlight
    }
  }

  private func beginWrite(_ record: MeetingRecord) -> Int {
    lastSaveErrors.removeValue(forKey: record.id)
    let record = withCommittedAudio(record)
    live[record.id] = record
    let sequence = (writeSequence[record.id] ?? 0) + 1
    writeSequence[record.id] = sequence
    unansweredWrites[record.id, default: []].append((sequence, record))
    return sequence
  }

  /// Settles one write's answer and recomputes the live copy from what is left: the newest
  /// write still unanswered (its change is still on its way) when it is newer than the newest
  /// durable success, else that durable success. Run on
  /// every answer, success or failure, newest or not, so an earlier write that fails after a
  /// newer one was withdrawn rolls back too. A meeting already removed is not brought back.
  private func answered(_ meetingID: UUID, sequence: Int, before: Copies) {
    defer { events.settled(meetingID, before) }
    unansweredWrites[meetingID]?.removeAll { $0.sequence == sequence }
    if unansweredWrites[meetingID]?.isEmpty == true { unansweredWrites[meetingID] = nil }
    guard live[meetingID] != nil else { return }
    // The newer of the two: an unanswered intention older than what is already durable (a
    // bounded write that succeeded first) must not replace it.
    if let pending = unansweredWrites[meetingID]?.last,
      pending.sequence > (durableSequence[meetingID] ?? 0)
    {
      live[meetingID] = withCommittedAudio(pending.record)
    } else {
      live[meetingID] = records[meetingID].map(withCommittedAudio)
    }
  }

  /// Acknowledgements can resume out of order (a bounded write answers on the main actor
  /// before an earlier async write's continuation runs), so only a write newer than the one
  /// already shown may replace it. The disk holds the newest anyway (FIFO).
  private func writeSucceeded(_ record: MeetingRecord, sequence: Int) {
    let before = Copies(shown: records[record.id], live: live[record.id])
    // A meeting removed meanwhile (its folder deleted) is not brought back.
    if live[record.id] != nil, sequence > (durableSequence[record.id] ?? 0) {
      durableSequence[record.id] = sequence
      records[record.id] = withCommittedAudio(record)
      events.published()
    }
    answered(record.id, sequence: sequence, before: before)
  }

  private func writeFailed(
    _ error: Error, record: MeetingRecord, sequence: Int, notifyFailure: Bool = true
  ) {
    let before = Copies(shown: records[record.id], live: live[record.id])
    if notifyFailure { events.failed(error) }
    answered(record.id, sequence: sequence, before: before)
  }
}
