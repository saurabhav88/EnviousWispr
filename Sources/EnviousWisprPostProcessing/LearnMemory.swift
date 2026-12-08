import EnviousWisprCore
import Foundation

// MARK: - Learn memory (#3975)
//
// What the Self-Learning Dictionary remembers about the user's fixes, per
// ordered correction pair (`CorrectionPairKey`), in its own file next to the
// dictionary: `learn-memory.json`. Two facts per pair:
//
// - the judge refused it on a finished edit (a later identical fix may then be
//   learned without asking the judge again), and
// - how many times the user said no to it (Undo, deleting the learned word,
//   removing the learned sound-alike); the second no blocks the pair for good.
//
// It is not part of the dictionary: the memory must outlive a deleted word,
// and keeping it out of `custom-words.json` leaves the dictionary's
// transactions, backups, imports and exports exactly as they were.
//
// Concurrency: one main-actor owner per process. Every mutation takes the
// store's companion-file lock, RELOADS the file, applies the one event and
// writes, so a second app instance (dev and release side by side) never loses
// the other's committed change. A busy lock or a failed write returns
// `.notRemembered`: the event is dropped, never queued or replayed, so a Forget
// in one instance can never be resurrected by another. A dropped event only
// means the app behaves for it exactly as it did before #3975.
//
// One ordered path (#4930 phase 6): every disk step (directory preparation,
// stat, listing, lock, decode, repair, write, verification) runs on a private
// serial worker, in admission order, through the `admit...` methods. Each is
// admitted synchronously on the main actor and returns a typed receipt; the
// command publishes a coherent snapshot and its diagnostics on the main actor
// before the receipt completes. The reads below answer from that published
// snapshot only, never from the disk; a caller that needs a fresh one admits a
// refresh and reads after its receipt. An unverified snapshot (a check that
// could not confirm the file) never authorizes learning.

/// The result of a mutation that may not be remembered.
package enum LearnMemoryMutation<Value: Equatable & Sendable>: Equatable, Sendable {
  case committed(Value)
  /// The lock was busy, the write failed, or a cap refused the event. Nothing
  /// changed on disk or in memory.
  case notRemembered
}

/// What a user "no" did to its pair.
package enum LearnUserNoResult: String, Equatable, Sendable {
  /// First no: remembered, the pair may still be learned again.
  case watching
  /// Second no: the pair is never learned again until the memory is forgotten.
  case blocked
}

/// Text-free signals for diagnostics; production forwards them to the debug
/// log and a breadcrumb (wiring), tests read them directly.
package enum LearnMemoryDiagnostic: Equatable, Sendable {
  /// An unreadable or wrong-version file was set aside; the memory restarted
  /// empty.
  case memoryReset
  case notRemembered(Reason)

  package enum Reason: String, Equatable, Sendable {
    case lockBusy
    case lockUnavailable
    case writeFailed
    case blockCap
  }
}

@MainActor
package final class LearnMemory {

  /// Entries without a block that may be kept; past this the oldest go first.
  package nonisolated static let unblockedCap = 2_000
  /// Blocks are deliberate user acts and are never evicted or expired; past
  /// this a new block is refused (`.notRemembered`).
  package nonisolated static let blockedCap = 10_000
  /// An unblocked entry unseen for this long is dropped.
  package nonisolated static let unblockedLifetime: TimeInterval = 90 * 24 * 60 * 60
  package nonisolated static let currentVersion = 1
  package nonisolated static let fileName = "learn-memory.json"
  nonisolated static let corruptedMarker = ".corrupted-"

  package struct Entry: Codable, Equatable, Sendable {
    package var judgeRefusals: Int
    package var userNos: Int
    package var blocked: Bool
    package var lastSeen: Date
    /// How the pair was written when the user last said no to it: [heard,
    /// fixed] (#5006). Display only, never identity; nil in entries written
    /// before #5006, which the Blocked words list shows from the key.
    package var display: [String]?
  }

  /// A blocked pair as the Blocked words list shows it (#5006).
  package struct BlockedPair: Equatable, Sendable, Identifiable {
    package let key: String
    package let heard: String
    package let fixed: String
    package var id: String { key }
  }

  /// What one Remove took away, so Undo can put exactly that back (#5006).
  package struct UnblockToken: Equatable, Sendable {
    package let key: String
    let entry: Entry
    /// The memory the entry was removed from; see `StoreFile.fileID`.
    let fileID: UUID
  }

  fileprivate struct StoreFile: Codable {
    var version: Int
    var pairs: [String: Entry]
    /// Names this memory since the last Forget all or reset (#5006): minted
    /// by the first write that finds none (a new file, a file an older app
    /// wrote, the first write after a Forget all) and carried by every later
    /// write. Undo of a Remove restores only into the same memory.
    var fileID: UUID?
  }

  /// Whether a corrupt copy set aside earlier is on disk. `.unknown` when the
  /// folder could not be listed: "could not look" is never "none".
  package enum ArchiveStatus: Equatable, Sendable {
    case none, present, unknown
  }

  /// What the memory knows, read from memory only (never the disk).
  package struct Snapshot: Equatable, Sendable {
    package let pairs: [String: Entry]
    package let fileID: UUID?
    package let archives: ArchiveStatus
    /// False after a check that could not confirm the file (a failed stat, a
    /// busy lock for a repair, persistent churn): `pairs` are the last
    /// verified ones. An unverified snapshot never authorizes learning.
    package let isVerified: Bool
    /// What "Forget learning memory" would delete; true while that is unknown,
    /// including an unconfirmed primary file.
    package var hasStoredMemory: Bool { !pairs.isEmpty || archives != .none || !isVerified }
  }

  package let fileURL: URL
  private let disk: LearnMemoryDisk
  private let report: (LearnMemoryDiagnostic) -> Void
  /// The ordered queue of the `admit...` commands, and the one worker their
  /// filesystem work runs on.
  private let commands = SerialCommandDrain()
  private let worker = DispatchQueue(label: "com.enviouswispr.learn-memory", qos: .userInitiated)
  private var pairs: [String: Entry] = [:]
  /// #5281: `pairs` grouped by normalised corrected word, newest first, rebuilt
  /// whenever `pairs` is replaced (`adopt`), so a look-alike lookup never
  /// decodes keys on the edit path.
  private var witnessBuckets: [String: [WitnessCandidate]] = [:]
  /// `StoreFile.fileID` of the last successful read; nil when absent or none.
  private var lastReadFileID: UUID?
  private var archives: ArchiveStatus = .none
  /// False until a check could not confirm the file. Before the first read the snapshot is empty
  /// and reports verified; that does not authorize a learn, because the watcher and `learn`
  /// always admit a fresh read before deciding.
  private var isStale = false
  /// Counts Forgets admitted, so work that decided something before one can tell it came first.
  package private(set) var forgetEpoch = 0
  /// Quit closes admission; a refused command completes at once with its failure answer.
  private var isAdmissionOpen = true
  /// Observes the newest accepted command, nil when none is pending (see `observeAcceptedTail`).
  private var tail: (@MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void)?
  private var lastAdmitted = 0
  /// Waits a Quit deadline can release (see `wait(for:)`).
  private var releasers: [Int: @MainActor () -> Void] = [:]
  private var lastWaiter = 0
  private var waitsReleased = false
  /// Quit's absolute deadline once it asked. A wait that is answered or resumed after it ends as
  /// released, whichever receipt it waited on and whether or not the timer has run yet.
  private var quitDeadline: (at: ContinuousClock.Instant, now: @MainActor () -> ContinuousClock.Instant)?
  private var isPastQuitDeadline: Bool { quitDeadline.map { $0.now() >= $0.at } ?? false }
  /// Test seam: runs after a read and before the file is stat-ed again, so a
  /// test can commit from another instance in exactly that window.
  package var afterReadForTesting: (() -> Void)? {
    get { disk.afterReadForTesting }
    set { disk.afterReadForTesting = newValue }
  }
  /// Test seam: runs on the worker after a command's local transaction and
  /// before it is verified, so a test can replace the file in that window.
  package var afterCommitForTesting: (() -> Void)? {
    get { disk.afterCommitForTesting }
    set { disk.afterCommitForTesting = newValue }
  }
  /// Test seam (#5281): runs on the worker right after the look-alike buckets are built and
  /// before the final file check, so a test can change the file while they are built.
  package var afterWitnessBucketsForTesting: (() -> Void)? {
    get { disk.afterWitnessBucketsForTesting }
    set { disk.afterWitnessBucketsForTesting = newValue }
  }
  /// Runs on the main actor after a command published a changed snapshot or wrote (or tried a
  /// Forget), so a screen showing the memory (Settings) takes the new summary (#3975). It reads
  /// `snapshot`, never the disk.
  package var onChange: (() -> Void)?
  /// Test seam: fires synchronously once `wait(for:)` parks a waiter on its receipt.
  package var onWaiterParkedForTesting: (() -> Void)?

  /// Touches no disk: the first admitted command prepares the folder on the worker.
  /// - Parameters:
  ///   - lockSyscall: test seam for the companion-file lock; production
  ///     passes the real `flock`.
  package init(
    fileURL: URL,
    now: @escaping () -> Date = Date.init,
    lockSyscall: @escaping (Int32, Int32) -> Int32 = { flock($0, $1) },
    report: @escaping (LearnMemoryDiagnostic) -> Void = { _ in }
  ) {
    self.fileURL = fileURL
    self.disk = LearnMemoryDisk(fileURL: fileURL, now: now, lockSyscall: lockSyscall)
    self.report = report
  }

  // MARK: Reads (published state only, never the disk)

  /// An entry that is not past its lifetime: expired ones answer as a fresh launch would.
  private func live(_ pairKey: String) -> Entry? {
    guard let entry = pairs[pairKey] else { return nil }
    let cutoff = now().addingTimeInterval(-Self.unblockedLifetime)
    return entry.blocked || entry.lastSeen >= cutoff ? entry : nil
  }

  /// The judge refused this pair on a finished edit, and the user has not
  /// blocked it.
  package func isRepeat(_ pairKey: String) -> Bool {
    guard let entry = live(pairKey) else { return false }
    return entry.judgeRefusals >= 1 && !entry.blocked
  }

  package func isBlocked(_ pairKey: String) -> Bool { live(pairKey)?.blocked ?? false }

  // MARK: Look-alike witnesses (#5281)

  /// One remembered fix as a look-alike lookup reads it.
  package struct WitnessCandidate: Sendable {
    package let key: String
    /// Nil when the misheard side can never be compared (see `LookAlikeMisheard.Prepared`).
    let original: LookAlikeMisheard.Prepared?
  }

  /// The memory as published when a paste was booked (#5281 plan §3.2-3.3).
  /// Only fixes in it can witness a fix in that paste, so nothing written
  /// during the paste, by this or another instance, ever can. A plain value:
  /// the dictionaries are copy-on-write, so capturing it copies nothing.
  package struct WitnessBaseline: Sendable {
    let pairs: [String: Entry]
    let buckets: [String: [WitnessCandidate]]
    let fileID: UUID
    let forgetEpoch: Int
    /// Entries unseen since before this are expired at booking. Expiry only,
    /// never paste identity.
    let expiryCutoff: Date
  }

  /// Bucket entries one lookup may inspect, skipped ones included, so the
  /// cost on the edit path is bounded however many fixes share a word.
  package nonisolated static let lookAlikeComparisonBudget = 32

  /// Nil while the published memory is unverified or has no store identity yet:
  /// that paste takes no look-alike shortcut.
  package func witnessBaseline() -> WitnessBaseline? {
    guard !isStale, let fileID = lastReadFileID else { return nil }
    return WitnessBaseline(
      pairs: pairs, buckets: witnessBuckets, fileID: fileID, forgetEpoch: forgetEpoch,
      expiryCutoff: now().addingTimeInterval(-Self.unblockedLifetime))
  }

  /// The key of an earlier fix that lets `original -> corrected` learn without
  /// the judge, or nil. A witness was in `baseline`, live there, a different
  /// look-alike misheard word fixed to the same word, refused by the judge or
  /// said no to (blocked included), and is still live in current verified
  /// memory of the same store with no Forget since booking.
  package func lookAlikeWitness(
    original: String, corrected: String, baseline: WitnessBaseline
  ) -> String? {
    guard !isStale, baseline.forgetEpoch == forgetEpoch, lastReadFileID == baseline.fileID,
      let bucket = baseline.buckets[CorrectionPairKey.normalise(corrected)],
      let heard = LookAlikeMisheard.Prepared(original)
    else { return nil }
    var scratch = WordCorrector.LevenshteinScratch()
    for candidate in bucket.prefix(Self.lookAlikeComparisonBudget) {
      guard let then = baseline.pairs[candidate.key], Self.canWitness(then),
        then.blocked || then.lastSeen >= baseline.expiryCutoff,
        live(candidate.key) != nil,
        let earlier = candidate.original,
        LookAlikeMisheard.isLookAlike(heard, earlier, scratch: &scratch)
      else { continue }
      return candidate.key
    }
    return nil
  }

  /// A judge refusal or a user "no" (decisions 1, 4, 5: a block counts).
  nonisolated static func canWitness(_ entry: Entry) -> Bool {
    entry.judgeRefusals >= 1 || entry.userNos >= 1 || entry.blocked
  }

  /// One key read for the look-alike buckets: its fixed word and its
  /// misheard side ready to score. Parsed once per key and kept while the key
  /// stays in memory, so a publication re-reads only the keys it added.
  struct WitnessParse: Sendable {
    let corrected: String
    let original: LookAlikeMisheard.Prepared?
  }

  /// Groups `pairs` by fixed word, newest first (key order breaks ties), and
  /// keeps only the `lookAlikeComparisonBudget` entries a lookup may inspect.
  /// `parsed` is the per-key cache; on return it holds exactly the keys of
  /// `pairs` that parse. One pass, no full sort: each word keeps a short
  /// newest-first list, so the cost stays linear in the store.
  nonisolated static func buckets(
    _ pairs: [String: Entry], parsed: inout [String: WitnessParse]
  ) -> [String: [WitnessCandidate]] {
    let budget = lookAlikeComparisonBudget
    var unparsed = 0
    var grouped: [String: [(key: String, seen: Date)]] = [:]
    for (key, entry) in pairs {
      let parse: WitnessParse
      if let cached = parsed[key] {
        parse = cached
      } else if let parts = CorrectionPairKey.parts(key) {
        parse = WitnessParse(
          corrected: parts.corrected, original: LookAlikeMisheard.Prepared(parts.original))
        parsed[key] = parse
      } else {
        unparsed += 1
        continue
      }
      let item = (key: key, seen: entry.lastSeen)
      grouped[parse.corrected, default: []].withNewest(item, keeping: budget)
    }
    // Drop cache entries for keys that left the store (only when some did).
    if parsed.count != pairs.count - unparsed {
      parsed = parsed.filter { pairs[$0.key] != nil }
    }
    return grouped.mapValues { list in
      list.map { WitnessCandidate(key: $0.key, original: parsed[$0.key]?.original) }
    }
  }

  package var blockedKeys: Set<String> { Set(pairs.filter { $0.value.blocked }.keys) }

  /// Every blocked pair the list can name, newest first (#5006). An entry
  /// with no `display` whose key does not parse is left out, so the list and
  /// its count always agree; Forget all still clears it.
  package var blockedPairs: [BlockedPair] {
    pairs.filter(\.value.blocked)
      .sorted { ($0.value.lastSeen, $1.key) > ($1.value.lastSeen, $0.key) }
      .compactMap { key, entry in
        if let shown = entry.display, shown.count == 2 {
          return BlockedPair(key: key, heard: shown[0], fixed: shown[1])
        }
        guard let parts = CorrectionPairKey.parts(key) else { return nil }
        return BlockedPair(key: key, heard: parts.original, fixed: parts.corrected)
      }
  }

  package var blockedCount: Int { pairs.values.filter(\.blocked).count }

  /// Something is stored that "Forget learning memory" would delete, or that is not known
  /// (see `Snapshot.hasStoredMemory`).
  package var hasStoredMemory: Bool { snapshot.hasStoredMemory }

  package func entry(_ pairKey: String) -> Entry? { live(pairKey) }

  /// False until a check confirmed the file, and after one that could not.
  package var isVerified: Bool { !isStale }
  /// False from Quit's `closeAdmission` until a denied Quit reopens it (#5281: a look-alike save
  /// rejected then is dropped, never held again).
  package var isAcceptingCommands: Bool { isAdmissionOpen }
  /// Counts Quit's `closeAdmission` calls that closed an open memory: a save that sees it change
  /// knows a Quit happened while it waited, even if a denied Quit reopened admission since.
  package private(set) var admissionClosures = 0

  /// The last published state, from memory only: expired entries are left out as they would
  /// be after a fresh launch.
  package var snapshot: Snapshot {
    let cutoff = disk.now().addingTimeInterval(-Self.unblockedLifetime)
    return Snapshot(
      pairs: pairs.filter { $0.value.blocked || $0.value.lastSeen >= cutoff },
      fileID: lastReadFileID, archives: archives, isVerified: !isStale)
  }

  /// Whether Undo of this Remove may still be offered: the current verified publication is the
  /// memory the pair was removed from, and the pair is absent from it.
  package func isRestorable(_ token: UnblockToken) -> Bool {
    isVerified && lastReadFileID == token.fileID && pairs[token.key] == nil
  }

  // MARK: Ordered commands (#4930 phase 6)

  // Each is admitted on the main actor before the caller suspends and returns
  // its receipt at once. The command runs the disk implementation on the worker, in
  // admission order, verifies the result there, publishes the snapshot and diagnostics on
  // the main actor, then completes its receipt. A receipt reports what ITS command did; the
  // reconciled state is `snapshot`. After Quit closed admission each answers at once, as an
  // event that was not remembered.

  /// The judge refused this pair on a finished (strong) edit.
  package func admitJudgeRefusal(_ pairKey: String) -> SerialCommandDrain.Receipt<
    LearnMemoryMutation<Bool>
  > {
    admit(Self.judgeRefusal(pairKey, at: now()))
  }

  /// One user "no" for this pair (Undo, deleting the learned word, removing
  /// the learned sound-alike). The second blocks it. `display` is how the
  /// pair was written (#5006): kept for the Blocked words list, latest wins;
  /// an already blocked pair writes only when its spelling changed.
  package func admitUndo(
    _ pairKey: String, display: (heard: String, fixed: String)? = nil
  ) -> SerialCommandDrain.Receipt<LearnMemoryMutation<LearnUserNoResult>> {
    admit(Self.undo(pairKey, display: display, at: now()))
  }

  /// Removes one blocked pair (#5006): the whole entry goes, so the next "no"
  /// for it counts as the first, as after Forget all. Nil, with nothing
  /// written, when the pair is gone or no longer blocked.
  package func admitRemoveBlocked(_ pairKey: String) -> SerialCommandDrain.Receipt<
    LearnMemoryMutation<UnblockToken?>
  > {
    admit(Self.removal(pairKey))
  }

  /// Undo of `admitRemoveBlocked` (#5006): puts the removed entry back only into
  /// the same memory (no Forget all, reset or older-app rewrite since; see
  /// `StoreFile.fileID`) and only while the pair is absent. Never recovers or
  /// sets aside an unreadable file. False, with nothing written, otherwise.
  package func admitRestoreBlocked(_ token: UnblockToken) -> SerialCommandDrain.Receipt<
    LearnMemoryMutation<Bool>
  > {
    admit(Self.restoration(token))
  }

  /// Deletes the memory file and every corrupt copy. True only when the file and every copy
  /// are proven gone; afterwards the snapshot holds whatever actually survived, including an
  /// unknown archive status.
  package func admitForgetAll() -> SerialCommandDrain.Receipt<Bool> {
    // Counted only when Forget is accepted: one refused during Quit ran nothing.
    if isAdmissionOpen { forgetEpoch &+= 1 }
    return admitWork(refused: false) { $0.reconciled($0.forget()) }
  }

  /// A fresh, verified read (and the repair of an unreadable file, under the
  /// lock) in queue order. True when the file was confirmed.
  package func admitRefresh() -> SerialCommandDrain.Receipt<Bool> {
    admitWork(refused: false) { disk in
      // Verified after the lock is gone, like a mutation: a repair's result is read again if
      // another copy wrote since (the seam runs in that window).
      var executed = disk.reconciled(Executed(outcome: false, effect: .adopt(disk.freshObservation())))
      if case .adopt(let observation) = executed.effect {
        executed.outcome = observation.probe != .indeterminate
      }
      return executed
    }
  }

  private func admit<T: Equatable & Sendable>(_ recipe: Recipe<T>) -> SerialCommandDrain.Receipt<
    LearnMemoryMutation<T>
  > {
    // Restore never sets an unreadable file aside, so neither does its reconciliation.
    admitWork(refused: .notRemembered) {
      $0.reconciled($0.transact(recipe), repairing: recipe.unreadableAnswer == nil)
    }
  }

  private func admitWork<Outcome: Sendable>(
    refused: Outcome, _ work: @escaping @Sendable (LearnMemoryDisk) -> Executed<Outcome>
  ) -> SerialCommandDrain.Receipt<Outcome> {
    guard isAdmissionOpen else {
      let receipt = SerialCommandDrain.Receipt<Outcome>()
      receipt.complete(refused)
      return receipt
    }
    let disk = disk
    let queue = worker
    let receipt = commands.enqueue { [self] in
      let executed = await withUnsafeContinuation {
        (continuation: UnsafeContinuation<Executed<Outcome>, Never>) in
        queue.async {
          disk.prepareOnce()
          #if DEBUG
            // #4930 Live UAT: `EW_FAULT_INJECTION=1 EW_FAULT_STORE_SAVE_DELAY_MS=<ms>` holds this
            // memory command on the worker (capped at 10 s) to stage a slow save at Quit.
            let env = ProcessInfo.processInfo.environment
            if env["EW_FAULT_INJECTION"] == "1",
              let ms = env["EW_FAULT_STORE_SAVE_DELAY_MS"].flatMap(UInt32.init), ms > 0
            {
              usleep(min(ms, 10_000) * 1_000)
            }
          #endif
          continuation.resume(returning: work(disk))
        }
      }
      return publish(executed)
    }
    lastAdmitted &+= 1
    let serial = lastAdmitted
    tail = { handler in receipt.observe { _ in handler() } }
    receipt.observe { [self] _ in if lastAdmitted == serial { tail = nil } }
    return receipt
  }

  // MARK: Quit (#4930 phase 6)

  /// Refuses every command admitted from now on. Accepted ones still run.
  package func closeAdmission(
    deadline: ContinuousClock.Instant? = nil,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
  ) {
    if isAdmissionOpen { admissionClosures &+= 1 }
    isAdmissionOpen = false
    quitDeadline = deadline.map { ($0, now) }
  }

  /// Admission and waits are normal again (a denied Quit).
  package func reopenAdmission() {
    isAdmissionOpen = true
    waitsReleased = false
    quitDeadline = nil
  }

  /// Calls `finished` once when the newest command accepted NOW has completed (a command
  /// admitted later is not waited for; the queue is ordered, so that finishes every earlier
  /// one). Returns a cancel, or nil when nothing is pending.
  package func observeAcceptedTail(_ finished: @escaping @MainActor () -> Void)
    -> (@MainActor () -> Void)?
  {
    tail?(finished)
  }

  /// A wait on `receipt` that Quit's deadline can end: nil when it was released (or released
  /// already), otherwise the receipt's answer. The command itself is untouched and may finish
  /// independently.
  package func wait<Value: Sendable>(for receipt: SerialCommandDrain.Receipt<Value>) async
    -> Value?
  {
    // Prevent waits started after releaseWaiters() or after Quit's deadline from parking;
    // the post-resume check below only runs once the receipt completes.
    guard !waitsReleased, !isPastQuitDeadline else { return nil }
    let value = await withUnsafeContinuation { (continuation: UnsafeContinuation<Value?, Never>) in
      lastWaiter += 1
      let id = lastWaiter
      var resumed = false
      let cancel = receipt.observe { [self] answer in
        guard !resumed else { return }
        resumed = true
        releasers[id] = nil
        continuation.resume(returning: answer)
      }
      guard !resumed else { return }
      releasers[id] = { [self] in
        guard !resumed else { return }
        resumed = true
        releasers[id] = nil
        cancel()
        continuation.resume(returning: nil)
      }
      onWaiterParkedForTesting?()
    }
    // A release that came in the same turn as the answer (the deadline passed) wins.
    return waitsReleased || isPastQuitDeadline ? nil : value
  }

  /// Ends every wait made through `wait(for:)`, now and until `reopenAdmission`.
  package func releaseWaiters() {
    waitsReleased = true
    for release in releasers.values { release() }
  }

  // MARK: Recipes

  private static func judgeRefusal(_ pairKey: String, at: Date) -> Recipe<Bool> {
    Recipe { pairs, _ in
      var entry =
        pairs[pairKey] ?? Entry(judgeRefusals: 0, userNos: 0, blocked: false, lastSeen: at)
      entry.judgeRefusals = 1
      entry.lastSeen = at
      pairs[pairKey] = entry
      return .write(true)
    }
  }

  private static func undo(
    _ pairKey: String, display: (heard: String, fixed: String)?, at: Date
  ) -> Recipe<LearnUserNoResult> {
    let shown = display.map { [$0.heard, $0.fixed] }
    return Recipe { pairs, _ in
      var entry =
        pairs[pairKey] ?? Entry(judgeRefusals: 0, userNos: 0, blocked: false, lastSeen: at)
      if entry.blocked {
        guard let shown, entry.display != shown else { return .keep(.blocked) }
        entry.display = shown
        pairs[pairKey] = entry
        return .write(.blocked)
      }
      entry.userNos += 1
      entry.lastSeen = at
      if let shown { entry.display = shown }
      if entry.userNos >= 2 {
        guard pairs.values.filter(\.blocked).count < Self.blockedCap else {
          return .refuse(.blockCap)
        }
        entry.blocked = true
      }
      pairs[pairKey] = entry
      return .write(entry.blocked ? .blocked : .watching)
    }
  }

  private static func removal(_ pairKey: String) -> Recipe<UnblockToken?> {
    Recipe { pairs, fileID in
      guard let entry = pairs[pairKey], entry.blocked else { return .keep(nil) }
      pairs[pairKey] = nil
      return .write(UnblockToken(key: pairKey, entry: entry, fileID: fileID))
    }
  }

  private static func restoration(_ token: UnblockToken) -> Recipe<Bool> {
    // An unreadable memory means this Undo is no longer available (§3.3),
    // not a retryable failure, and restore never sets the file aside.
    Recipe(unreadableAnswer: false) { pairs, fileID in
      guard fileID == token.fileID, pairs[token.key] == nil else { return .keep(false) }
      guard pairs.values.filter(\.blocked).count < Self.blockedCap else {
        return .refuse(.blockCap)
      }
      pairs[token.key] = token.entry
      return .write(true)
    }
  }

  private var now: () -> Date { disk.now }

  // MARK: Publication

  /// Takes what the disk work found into memory and reports its diagnostics;
  /// `onChange` fires after a write landed (or a Forget was tried) or the published state changed.
  @discardableResult
  private func publish<Outcome: Sendable>(_ executed: Executed<Outcome>) -> Outcome {
    var changed = false
    switch executed.effect {
    case .none: break
    case .adopt(let observation): changed = adopt(observation)
    case .invalidate:
      changed = !isStale
      isStale = true
    }
    executed.diagnostics.forEach(report)
    if executed.wrote || changed { onChange?() }
    return executed.outcome
  }

  /// A stale observation keeps the last verified pairs and marks them stale;
  /// only a confirmed observation (a file, or confirmed absence) replaces them.
  /// Returns whether the published state changed.
  private func adopt(_ observation: Observation) -> Bool {
    let (oldPairs, oldID, oldArchives, oldStale) = (pairs, lastReadFileID, archives, isStale)
    archives = observation.archives
    observation.diagnostics.forEach(report)
    if observation.probe == .indeterminate {
      isStale = true
    } else {
      isStale = false
      // Built on the disk worker before its final file check (`LearnMemoryDisk.verified`); none
      // means no witness.
      witnessBuckets = observation.witnessBuckets ?? [:]
      pairs = observation.pairs
      lastReadFileID = observation.fileID
    }
    return oldPairs != pairs || oldID != lastReadFileID || oldArchives != archives
      || oldStale != isStale
  }


  // MARK: Format

  /// Dates are ISO 8601 (plan §3.1 schema), whole seconds.
  nonisolated static func encoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    return encoder
  }

  nonisolated static func decoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
  }

  // MARK: Bounds

  /// Drops unblocked entries unseen for `unblockedLifetime`, then the oldest
  /// unblocked entries past `unblockedCap`. Blocks are never touched.
  nonisolated static func prune(_ pairs: inout [String: Entry], now: Date) {
    let cutoff = now.addingTimeInterval(-unblockedLifetime)
    pairs = pairs.filter { $0.value.blocked || $0.value.lastSeen >= cutoff }
    let unblocked = pairs.filter { !$0.value.blocked }
    guard unblocked.count > unblockedCap else { return }
    let oldest = unblocked.sorted { $0.value.lastSeen < $1.value.lastSeen }
      .prefix(unblocked.count - unblockedCap)
    for (key, _) in oldest { pairs[key] = nil }
  }
}

// MARK: - Disk implementation

/// One transaction's decision: write the new pairs, answer without writing,
/// or refuse (a cap; the event is not remembered).
fileprivate enum Step<T> {
  case write(T)
  case keep(T)
  case refuse(LearnMemoryDiagnostic.Reason?)
}

/// One mutation: its answer for an unreadable file (nil: set the file aside as
/// any read does) and the decision. Immutable inputs only; it runs on a worker.
fileprivate struct Recipe<T: Equatable & Sendable>: Sendable {
  var unreadableAnswer: T?
  let apply: @Sendable (inout [String: LearnMemory.Entry], UUID) -> Step<T>

  init(
    unreadableAnswer: T? = nil,
    _ apply: @escaping @Sendable (inout [String: LearnMemory.Entry], UUID) -> Step<T>
  ) {
    self.unreadableAnswer = unreadableAnswer
    self.apply = apply
  }
}

/// What a stat said about the primary file. `.indeterminate` is a stat that
/// failed for any reason but "no such file": it is never "absent", so it never
/// clears a verified snapshot or proves a Forget.
fileprivate enum Probe: Equatable, Sendable {
  case absent
  case file(fileNumber: Int, size: Int, modified: Date)
  case indeterminate
}

/// A coherent view of the disk. `probe == .indeterminate` means it could not be
/// confirmed (a failed stat, a busy lock for a repair, persistent churn): then
/// `pairs` and `fileID` mean nothing and only `archives` is evidence.
fileprivate struct Observation: Sendable {
  var pairs: [String: LearnMemory.Entry] = [:]
  /// #5281: `pairs` grouped for look-alike lookups, built on the disk worker.
  var witnessBuckets: [String: [LearnMemory.WitnessCandidate]]?
  var fileID: UUID?
  var probe: Probe
  var archives: LearnMemory.ArchiveStatus
  var diagnostics: [LearnMemoryDiagnostic] = []
}

fileprivate enum Effect: Sendable {
  case none
  case adopt(Observation)
  /// The disk may differ from what memory holds: read again.
  case invalidate
}

fileprivate struct Executed<Outcome: Sendable>: Sendable {
  var outcome: Outcome
  var wrote = false
  var effect: Effect = .none
  var diagnostics: [LearnMemoryDiagnostic] = []
}

/// Every filesystem step of the learning memory, run by the ordered commands on the worker.
/// Unchecked Sendable: the clock and lock seams are pure, `prepared` is touched only on the
/// worker, and the test seams are set only before a command is admitted.
fileprivate final class LearnMemoryDisk: @unchecked Sendable {
  let fileURL: URL
  let now: () -> Date
  private let lockSyscall: (Int32, Int32) -> Int32
  var afterReadForTesting: (() -> Void)?
  var afterCommitForTesting: (() -> Void)?
  var afterWitnessBucketsForTesting: (() -> Void)?

  init(fileURL: URL, now: @escaping () -> Date, lockSyscall: @escaping (Int32, Int32) -> Int32) {
    self.fileURL = fileURL
    self.now = now
    self.lockSyscall = lockSyscall
  }

  /// Worker only: the folder is prepared and the file tightened before the first command.
  private var prepared = false
  /// #5281: per-key parse cache for the look-alike buckets (`verified`). Worker-only.
  private var witnessParsed: [String: LearnMemory.WitnessParse] = [:]

  func prepareOnce() {
    guard !prepared else { return }
    prepared = true
    DurableJSONFile.prepareDirectory(at: fileURL.deletingLastPathComponent())
    DurableJSONFile.tightenFileIfPresent(at: fileURL)
  }

  // MARK: Transaction

  /// Lock, reload, prune, apply, write. The effect is what memory should take
  /// in afterwards; nothing is published here.
  func transact<T: Equatable & Sendable>(_ recipe: Recipe<T>) -> Executed<LearnMemoryMutation<T>> {
    var diagnostics: [LearnMemoryDiagnostic] = []
    func notRemembered(
      _ reason: LearnMemoryDiagnostic.Reason?, _ effect: Effect = .none
    ) -> Executed<LearnMemoryMutation<T>> {
      if let reason { diagnostics.append(.notRemembered(reason)) }
      return Executed(outcome: .notRemembered, effect: effect, diagnostics: diagnostics)
    }
    do {
      return try DurableJSONFile.withExclusiveLock(on: fileURL, lockSyscall: lockSyscall) {
        let loaded = loadWhileLocked(repairing: recipe.unreadableAnswer == nil, &diagnostics)
        var fresh: [String: LearnMemory.Entry]
        var readID: UUID?
        switch loaded {
        case .loaded(let pairs, let id): (fresh, readID) = (pairs, id)
        case .unreadable:
          guard let answer = recipe.unreadableAnswer else { return notRemembered(.writeFailed) }
          // The snapshot is now known to be obsolete; the bytes are left as they are.
          let unconfirmed = Observation(probe: .indeterminate, archives: listArchives())
          return Executed(
            outcome: .committed(answer), effect: .adopt(unconfirmed), diagnostics: diagnostics)
        case .indeterminate: return notRemembered(.writeFailed, .invalidate)
        }
        let fileID = readID ?? UUID()
        let value: T
        switch recipe.apply(&fresh, fileID) {
        case .refuse(let reason): return notRemembered(reason)
        case .keep(let kept):
          let seen = Observation(
            pairs: fresh, fileID: readID, probe: probe(), archives: listArchives())
          return Executed(
            outcome: .committed(kept), effect: .adopt(seen), diagnostics: diagnostics)
        case .write(let written): value = written
        }
        LearnMemory.prune(&fresh, now: now())
        do {
          let data = try LearnMemory.encoder().encode(
            LearnMemory.StoreFile(
              version: LearnMemory.currentVersion, pairs: fresh, fileID: fileID))
          try DurableJSONFile.write(data: data, to: fileURL, tempPrefix: ".learn-memory")
        } catch {
          return notRemembered(.writeFailed, .invalidate)
        }
        let seen = Observation(
          pairs: fresh, fileID: fileID, probe: probe(), archives: listArchives())
        return Executed(
          outcome: .committed(value), wrote: true, effect: .adopt(seen),
          diagnostics: diagnostics)
      }
    } catch DurableJSONFile.LockFailure.busy {
      return notRemembered(.lockBusy)
    } catch {
      return notRemembered(.lockUnavailable)
    }
  }

  /// Deletes the memory file and every corrupt copy; the outcome is true only
  /// when all are proven gone. A failed Forget may still have deleted some files.
  func forget() -> Executed<Bool> {
    let fm = FileManager.default
    let proven =
      (try? DurableJSONFile.withExclusiveLock(on: fileURL, lockSyscall: lockSyscall) {
        if probe() != .absent { try fm.removeItem(at: fileURL) }
        for copy in try corruptedCopies() { try fm.removeItem(at: copy) }
        let copiesGone = try corruptedCopies().isEmpty
        return probe() == .absent && copiesGone
      }) ?? false
    return Executed(
      outcome: proven, wrote: true,
      effect: proven ? .adopt(Observation(probe: .absent, archives: .none)) : .invalidate)
  }

  /// Runs on the worker after the local transaction: a result another instance
  /// replaced meanwhile (the primary file or the set-aside copies) is read
  /// again here, not published as is. The outcome still describes the command.
  func reconciled<Outcome: Sendable>(
    _ executed: Executed<Outcome>, repairing: Bool = true
  ) -> Executed<Outcome> {
    var result = executed
    switch executed.effect {
    case .none: afterCommitForTesting?()
    case .adopt(let seen): result.effect = .adopt(verified(seen, repairing: repairing))
    case .invalidate:
      result.effect = .adopt(verified(freshObservation(repairing: repairing), repairing: repairing))
    }
    return result
  }

  /// The ONE exit for every observation a command publishes (refresh, mutation, Forget, and any
  /// reread or repair inside them): it is returned only after a check made with no lock held
  /// found the file and its set-aside copies as the observation saw them. A reread (which may
  /// itself repair, under the lock) is checked the same way, a few times; if the files keep
  /// changing, nothing is confirmed and the snapshot is stale. An observation already
  /// unconfirmed on purpose (Restore found unreadable bytes) stays as it is.
  private func verified(_ first: Observation, repairing: Bool) -> Observation {
    var seen = first
    for _ in 0..<3 {
      afterCommitForTesting?()
      guard seen.probe != .indeterminate else { return seen }
      // #5281: the look-alike buckets are built here on the worker, so the main actor only
      // assigns them, and BEFORE the check below, so a change another copy makes while they are
      // built is read again rather than published as verified. A first load of a full store
      // parses every key once; later publications parse only the keys they added.
      seen.witnessBuckets = LearnMemory.buckets(seen.pairs, parsed: &witnessParsed)
      afterWitnessBucketsForTesting?()
      if probe() == seen.probe, listArchives() == seen.archives { return seen }
      seen = freshObservation(repairing: repairing)
    }
    return Observation(probe: .indeterminate, archives: listArchives())
  }

  // MARK: Loading

  enum LockedLoad {
    case loaded([String: LearnMemory.Entry], UUID?)
    case unreadable
    case indeterminate
  }

  /// Caller holds the lock. An unreadable file is set aside only when `repairing`.
  func loadWhileLocked(
    repairing: Bool, _ diagnostics: inout [LearnMemoryDiagnostic]
  ) -> LockedLoad {
    switch read() {
    case .absent: return .loaded([:], nil)
    case .loaded(var loaded, let id):
      LearnMemory.prune(&loaded, now: now())
      return .loaded(loaded, id)
    case .indeterminate: return .indeterminate
    case .unreadable:
      guard repairing else { return .unreadable }
      // An empty store counts only once the corrupt file is confirmed set aside.
      guard moveAsideCorrupt() else { return .indeterminate }
      diagnostics.append(.memoryReset)
      return .loaded([:], nil)
    }
  }

  /// A verified view of the disk, or nil while the file still has `previous`'s
  /// stamp. The stamp kept is the one taken BEFORE the read, and the read
  /// counts only if the file and its set-aside copies still look the same
  /// after it: a commit from another instance in between makes the read
  /// stale, so it is read again (a few times, then reported unconfirmed).
  func observe(since previous: Probe?, repairing: Bool = true) -> Observation? {
    for _ in 0..<3 {
      let before = probe()
      guard before != .indeterminate else {
        return Observation(probe: .indeterminate, archives: listArchives())
      }
      guard before != previous else { return nil }
      let archivesBefore = listArchives()
      let result = read()
      afterReadForTesting?()
      guard probe() == before, listArchives() == archivesBefore else { continue }
      switch result {
      case .absent:
        return Observation(probe: before, archives: archivesBefore)
      case .loaded(var loaded, let id):
        LearnMemory.prune(&loaded, now: now())
        return Observation(pairs: loaded, fileID: id, probe: before, archives: archivesBefore)
      case .indeterminate:
        return Observation(probe: .indeterminate, archives: archivesBefore)
      case .unreadable:
        guard repairing else { return Observation(probe: .indeterminate, archives: archivesBefore) }
        return repairedUnderLock()
      }
    }
    return Observation(probe: .indeterminate, archives: listArchives())
  }

  func freshObservation(repairing: Bool = true) -> Observation {
    observe(since: nil, repairing: repairing) ?? Observation(probe: .indeterminate, archives: listArchives())
  }

  /// The file read as unreadable: decide again under the lock, where no other
  /// instance can replace it, and set it aside only if it is still unreadable.
  private func repairedUnderLock() -> Observation {
    var diagnostics: [LearnMemoryDiagnostic] = []
    do {
      return try DurableJSONFile.withExclusiveLock(on: fileURL, lockSyscall: lockSyscall) {
        guard case .loaded(let pairs, let id) = loadWhileLocked(repairing: true, &diagnostics)
        else { return Observation(probe: .indeterminate, archives: listArchives()) }
        return Observation(
          pairs: pairs, fileID: id, probe: probe(), archives: listArchives(),
          diagnostics: diagnostics)
      }
    } catch {
      // Busy: no valid memory can be confirmed now; the next call tries again.
      return Observation(probe: .indeterminate, archives: listArchives())
    }
  }

  enum ReadResult {
    case absent
    case loaded([String: LearnMemory.Entry], UUID?)
    case unreadable
    /// The file could not be read for a reason other than being missing.
    case indeterminate
  }

  func read() -> ReadResult {
    let data: Data
    do { data = try Data(contentsOf: fileURL) } catch {
      return Self.isMissing(error) ? .absent : .indeterminate
    }
    guard let file = try? LearnMemory.decoder().decode(LearnMemory.StoreFile.self, from: data),
      file.version == LearnMemory.currentVersion
    else { return .unreadable }
    return .loaded(file.pairs, file.fileID)
  }

  /// Keeps at most one corrupt copy: older copies go before the new one is set
  /// aside.
  private func moveAsideCorrupt() -> Bool {
    let fm = FileManager.default
    for copy in (try? corruptedCopies()) ?? [] { try? fm.removeItem(at: copy) }
    let aside = fileURL.deletingLastPathComponent()
      .appendingPathComponent(
        LearnMemory.fileName + LearnMemory.corruptedMarker + UUID().uuidString)
    do { try fm.moveItem(at: fileURL, to: aside) } catch { return false }
    return true
  }

  /// Throws when the folder cannot be listed: "could not look" is never "none".
  func corruptedCopies() throws -> [URL] {
    let dir = fileURL.deletingLastPathComponent()
    let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
    return names.filter { $0.hasPrefix(LearnMemory.fileName + LearnMemory.corruptedMarker) }
      .map { dir.appendingPathComponent($0) }
  }

  func listArchives() -> LearnMemory.ArchiveStatus {
    guard let copies = try? corruptedCopies() else { return .unknown }
    return copies.isEmpty ? .none : .present
  }

  func probe() -> Probe {
    let attrs: [FileAttributeKey: Any]
    do { attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path) } catch {
      return Self.isMissing(error) ? .absent : .indeterminate
    }
    return .file(
      fileNumber: (attrs[.systemFileNumber] as? NSNumber)?.intValue ?? -1,
      size: (attrs[.size] as? NSNumber)?.intValue ?? -1,
      modified: attrs[.modificationDate] as? Date ?? .distantPast)
  }

  private static func isMissing(_ error: Error) -> Bool {
    let code = (error as? CocoaError)?.code
    return code == .fileNoSuchFile || code == .fileReadNoSuchFile
  }
}

extension Array where Element == (key: String, seen: Date) {
  /// Inserts `item` in newest-first order (key order breaks ties) and keeps
  /// at most `limit` elements (#5281 look-alike buckets).
  fileprivate mutating func withNewest(_ item: Element, keeping limit: Int) {
    func before(_ a: Element, _ b: Element) -> Bool {
      a.seen != b.seen ? a.seen > b.seen : a.key < b.key
    }
    if count == limit {
      guard let last, before(item, last) else { return }
      removeLast()
    }
    var index = endIndex
    while index > startIndex, before(item, self[index - 1]) { index -= 1 }
    insert(item, at: index)
  }
}
