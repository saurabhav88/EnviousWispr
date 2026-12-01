import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation
import Observation

/// Owns the user's snippets for the UI, and publishes each change to the pipeline (#628).
///
/// One writer, by design. Custom words are written from several places — the settings list,
/// import, auto-learn, the debounced usage counter — which is why `CustomWordsCoordinator` is
/// large. Snippets are written only from the Snippets screen, so this stays a thin observable
/// wrapper over `SnippetsManager` and gains nothing from mirroring that machinery.
///
/// One ordered path (#4930 phase 6): every disk step (folder preparation, the startup load and
/// seed, a refresh, a save, a delete, the keyword, an import) runs on one private serial worker,
/// in admission order. A command is admitted synchronously on the main actor, where it returns
/// a typed receipt at once; its result is published on the main actor (the list, the
/// unreadable banner, the drivers) BEFORE its receipt completes. Everything the screen reads
/// answers from that published state, never from the disk. Startup is the first command, and
/// `startup` is marked ready only after its result reached Settings and both live drivers.
@MainActor @Observable
final class SnippetsCoordinator {
  /// The live vocabulary. The single source the list, the sheet and the pipeline all read, so
  /// no two of them can disagree about what is saved.
  private(set) var vocabulary: SnippetVocabulary = .empty

  /// The last failure, in the user's words, or nil. Shown in the screen rather than logged and
  /// swallowed: these snippets are typed by hand and exist nowhere else, so a save that did not
  /// happen must say so.
  var errorMessage: String?

  /// True when a file exists that could not be read. Published with the list; the screen
  /// shows a banner instead of an empty list, because an empty list is a lie the user would
  /// act on by adding snippets over the top of ones that still exist.
  private(set) var storeUnreadable = false

  /// True after a write that could not be verified left the last verified list published. The
  /// next verified publication or refresh clears it.
  private(set) var isPublicationStale = false

  /// Called after every successful change, with the new vocabulary.
  ///
  /// A closure rather than a propagator with weak boxes: snippets have exactly ONE live
  /// consumer (the expansion step on the live driver), and a registration mechanism built for
  /// four consumers would be four-fifths ceremony. The bootstrapper owns the wiring.
  var onVocabularyChanged: ((SnippetVocabulary) -> Void)?

  /// Whether startup's result is published; the live drivers and recovery wait on it, bounded.
  @ObservationIgnored let startup: SnippetStartupGate

  @ObservationIgnored private let manager: SnippetsManager
  @ObservationIgnored private let commands = SerialCommandDrain()
  @ObservationIgnored private let worker = DispatchQueue(
    label: "com.enviouswispr.snippets", qos: .userInitiated)
  /// Quit closes admission; a refused command completes at once with its failure answer.
  @ObservationIgnored private var isAdmissionOpen = true
  /// Observes the newest accepted command, nil when none is pending (see `observeAcceptedTail`).
  @ObservationIgnored
  private var tail: (@MainActor (@escaping @MainActor () -> Void) -> @MainActor () -> Void)?
  @ObservationIgnored private var lastAdmitted = 0
  /// Startup's publication, once it ran, and what is waiting on it (telemetry snapshots).
  @ObservationIgnored private(set) var hasPublishedStartup = false
  /// The newest keyword submission still waiting for its receipt (see `submitKeyword`).
  @ObservationIgnored private var pendingKeyword: String?
  @ObservationIgnored private var pendingKeywordSerial = 0
  @ObservationIgnored private var startupActions: [@MainActor () -> Void] = []
  /// #4930 phase 6: when startup was admitted, for the launch-to-published timing line.
  @ObservationIgnored private let startupBegan = ContinuousClock.now

  /// Touches no disk: the first admitted command, startup, prepares the folder on the worker.
  init(
    manager: SnippetsManager = SnippetsManager(),
    startup: SnippetStartupGate = SnippetStartupGate()
  ) {
    self.manager = manager
    self.startup = startup
    // The bootstrapper seeds both drivers from `vocabulary` right after construction and sets
    // `onVocabularyChanged` in the same turn, before this command can run, so startup's result
    // reaches them through the same single publisher as every later change.
    _ = enqueue(refused: (), finish: { (_: Void) in }) { manager in
      // Startup reads and seeds, then verifies the result like every other publication; what
      // cannot be verified publishes as the empty default list, never an unverified one.
      Self.uatDelay("EW_FAULT_SNIPPET_STARTUP_DELAY_MS")
      let first = manager.startupReading()
      let observed = manager.verifiedObservation(first: first, blocking: true)
      if case .verified(let reading) = observed { return Ran(outcome: (), reading: .startup(reading)) }
      return Ran(outcome: (), reading: .startup(.indeterminate))
    }
  }

  /// #4930 Live UAT: with `EW_FAULT_INJECTION=1`, `<key>=<ms>` holds this worker step (capped at
  /// 10 s) to stage a slow snippet startup or save. Compiled out of Release.
  private nonisolated static func uatDelay(_ key: String) {
    #if DEBUG
      let env = ProcessInfo.processInfo.environment
      if env["EW_FAULT_INJECTION"] == "1", let ms = env[key].flatMap(UInt32.init), ms > 0 {
        usleep(min(ms, 10_000) * 1_000)
      }
    #endif
  }

  var snippets: [Snippet] { vocabulary.snippets }
  var keyword: String { vocabulary.keyword }

  /// Snippets matching `query` against BOTH the trigger and the expansion.
  ///
  /// The expansion is searched too because that is how a user finds a snippet whose trigger
  /// they have forgotten — they remember the address, not the words they picked for it.
  func filtered(by query: String) -> [Snippet] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !needle.isEmpty else { return snippets }
    return snippets.filter {
      $0.trigger.lowercased().contains(needle) || $0.expansion.lowercased().contains(needle)
    }
  }

  // MARK: - Ordered commands

  /// A mutation's answer: saved, or the sentence the user should read.
  enum MutationOutcome: Sendable, Equatable {
    case saved
    case failed(String)
  }

  /// What the worker found, published on the main actor before the receipt completes.
  private enum Reading: Sendable {
    case none
    /// A write landed: this is the saved list.
    case saved(SnippetVocabulary)
    /// A fresh read: adopt only when it differs from what is published.
    case refreshed(SnippetVocabulary)
    /// The file exists and cannot be read.
    case unreadable
    case startup(SnippetsManager.StoreReading)
    /// A write could not be verified: keep the last verified publication, marked stale.
    case stale
  }

  private struct Ran<Raw: Sendable>: Sendable {
    var outcome: Raw
    var reading: Reading = .none
  }

  /// Admits a save of one snippet (add or edit), behind every earlier command.
  func admitSave(_ snippet: Snippet) -> SerialCommandDrain.Receipt<MutationOutcome> {
    admitMutation {
      Self.uatDelay("EW_FAULT_STORE_SAVE_DELAY_MS")
      return try $0.upsert(snippet)
    }
  }

  func admitDelete(_ snippet: Snippet) -> SerialCommandDrain.Receipt<MutationOutcome> {
    admitMutation { try $0.remove(id: snippet.id) }
  }

  func admitKeyword(_ keyword: String) -> SerialCommandDrain.Receipt<MutationOutcome> {
    admitMutation { try $0.setKeyword(keyword) }
  }

  /// The keyword that will end up saved: the newest pending submission, else the published one.
  var effectiveKeyword: String { pendingKeyword ?? keyword }

  /// The keyword field's submission. Compared with the newest PENDING submission when there is
  /// one, not only with the published keyword, so a later submission that equals the published
  /// value still cancels an earlier one that is waiting (the last submission wins). Nil when it
  /// changes nothing. A failure, including one refused during Quit, reaches `errorMessage`.
  func submitKeyword(_ text: String) -> SerialCommandDrain.Receipt<MutationOutcome>? {
    guard text != (pendingKeyword ?? keyword) else { return nil }
    pendingKeyword = text
    pendingKeywordSerial &+= 1
    let serial = pendingKeywordSerial
    let receipt = admitKeyword(text)
    receipt.observe { [self] outcome in
      if pendingKeywordSerial == serial { pendingKeyword = nil }
      if case .failed(let message) = outcome { errorMessage = message }
    }
    return receipt
  }

  /// What an explicit refresh found, so a caller that needs the CURRENT list (export, import
  /// review) can tell a verified list from a retained one. Settings may keep showing the
  /// carried list in every case.
  enum RefreshResult: Sendable, Equatable {
    /// Two reads in a row agreed: this is the store.
    case verified(SnippetVocabulary)
    /// The file exists and cannot be read; the carried list is the last published one.
    case unreadable(SnippetVocabulary)
    /// The lock could not be taken, the file kept changing, or Quit closed admission; the
    /// carried list is the last published one and is not known to be current.
    case notVerified(SnippetVocabulary)

    var snippets: [Snippet] { vocabulary.snippets }

    /// The list an import Review compares against: only a verified one. An unreadable store
    /// fails the review with the existing unreadable sentence rather than classifying collisions
    /// against cached rows; the store's locked check at Confirm still guards the write.
    @MainActor func snippetsForReview() throws -> [Snippet] {
      switch self {
      case .verified(let list): return list.snippets
      case .unreadable: throw RefreshNotVerified(.existingFileUnreadable)
      case .notVerified: throw RefreshNotVerified()
      }
    }

    /// The list to show, whatever its status.
    var vocabulary: SnippetVocabulary {
      switch self {
      case .verified(let list), .unreadable(let list), .notVerified(let list): return list
      }
    }
  }

  /// Thrown where a review needs the current list and the refresh could not verify it.
  struct RefreshNotVerified: LocalizedError {
    let errorDescription: String?
    @MainActor init(_ reason: SnippetStoreError = .busy) {
      errorDescription = SnippetsCoordinator.message(for: reason)
    }
  }

  private enum RefreshKind: Sendable { case verified, unreadable, notVerified }

  /// A fresh, blocking read in queue order, verified like every publication and adopted when it
  /// differs. The receipt says whether what it carries is verified (see `RefreshResult`). After
  /// Quit closed admission it answers the published list as not verified, without reading.
  func admitRefresh() -> SerialCommandDrain.Receipt<RefreshResult> {
    enqueue(
      refused: .notVerified(vocabulary),
      finish: { [self] (kind: RefreshKind) -> RefreshResult in
        switch kind {
        case .verified: return .verified(vocabulary)
        case .unreadable: return .unreadable(vocabulary)
        case .notVerified: return .notVerified(vocabulary)
        }
      }
    ) { manager -> Ran<RefreshKind> in
      guard case .verified(let reading) = manager.verifiedObservation(
        first: manager.refreshReading(), blocking: true)
      else { return Ran(outcome: .notVerified) }
      switch reading {
      case .vocabulary(let fresh): return Ran(outcome: .verified, reading: .refreshed(fresh))
      case .unreadable: return Ran(outcome: .unreadable, reading: .unreadable)
      case .indeterminate: return Ran(outcome: .notVerified)
      }
    }
  }

  private func admitMutation(
    _ body: @escaping @Sendable (SnippetsManager) throws -> SnippetVocabulary
  ) -> SerialCommandDrain.Receipt<MutationOutcome> {
    enqueue(
      refused: .failed(Self.message(for: SnippetStoreError.coordinationUnavailable)),
      finish: { [self] (failure: SnippetImportCommitError?) -> MutationOutcome in
        errorMessage = failure?.message
        return failure.map { .failed($0.message) } ?? .saved
      }
    ) { manager -> Ran<SnippetImportCommitError?> in
      do {
        let saved = try body(manager)
        return Ran(outcome: nil, reading: Self.reconciled(afterWriting: saved, manager))
      } catch {
        let failure = SnippetImportCommitError(error)
        return Ran(
          outcome: failure,
          reading: failure == .store(.existingFileUnreadable) ? .unreadable : .none)
      }
    }
  }

  /// Admits a reviewed import, behind every earlier command. An empty plan changes nothing,
  /// takes no lock, and answers at once. The page's error slot is never touched: the sheet's
  /// result screen shows an import failure.
  func admitImport(_ plan: SnippetImportCommitPlan)
    -> SerialCommandDrain.Receipt<SnippetImportCommitOutcome>
  {
    guard !plan.isEmpty else {
      let receipt = SerialCommandDrain.Receipt<SnippetImportCommitOutcome>()
      receipt.complete(
        .committed(
          SnippetImportReceipt(
            vocabulary: SnippetVocabulary(
              snippets: plan.baseline, keyword: keyword, generation: vocabulary.generation),
            addedIDs: [])))
      return receipt
    }
    return enqueue(refused: .failed(.store(.coordinationUnavailable)), finish: { $0 }) {
      manager in
      do {
        let receipt = try manager.importSnippets(plan.additions, reviewedAgainst: plan.baseline)
        return Ran(
          outcome: .committed(receipt),
          reading: Self.reconciled(afterWriting: receipt.vocabulary, manager))
      } catch SnippetStoreError.listChangedDuringReview {
        // Nothing was written. The sheet refreshes its list itself.
        return Ran(outcome: .stale)
      } catch {
        let failure = SnippetImportCommitError(error)
        return Ran(
          outcome: .failed(failure),
          reading: failure == .store(.existingFileUnreadable) ? .unreadable : .none)
      }
    }
  }

  /// What to publish after a local write: the disk as verified on the worker, never just the
  /// vocabulary the local write returned, because another app copy may have replaced the file
  /// after the lock was released. The command's own receipt keeps reporting the local outcome.
  private nonisolated static func reconciled(
    afterWriting saved: SnippetVocabulary, _ manager: SnippetsManager
  ) -> Reading {
    // Non-blocking: a lock another copy took after our commit must not hold this queue.
    switch manager.verifiedObservation(first: .vocabulary(saved), blocking: false) {
    case .verified(.vocabulary(let onDisk)): return .saved(onDisk)
    case .verified(.unreadable): return .unreadable
    // Not verifiable (the lock is held, or the file keeps changing): the local write is not
    // published as current, since another copy may have replaced the file. The last verified
    // publication stays, marked stale, and the next refresh reconciles. The receipt still
    // reports the local outcome.
    case .unavailable, .verified(.indeterminate), .changing: return .stale
    }
  }

  /// The one admission point. Synchronous: the command is queued before the caller can
  /// suspend. It runs `work` on the worker, publishes what that found, then completes its
  /// receipt with `finish`'s answer. After Quit closed admission nothing is queued and the
  /// receipt completes at once with `refused`.
  private func enqueue<Raw: Sendable, Outcome: Sendable>(
    refused: Outcome, finish: @escaping @MainActor (Raw) -> Outcome,
    _ work: @escaping @Sendable (SnippetsManager) -> Ran<Raw>
  ) -> SerialCommandDrain.Receipt<Outcome> {
    guard isAdmissionOpen else {
      let receipt = SerialCommandDrain.Receipt<Outcome>()
      receipt.complete(refused)
      return receipt
    }
    let manager = manager
    let queue = worker
    let receipt = commands.enqueue { [self] in
      let ran = await withUnsafeContinuation {
        (continuation: UnsafeContinuation<Ran<Raw>, Never>) in
        queue.async { continuation.resume(returning: work(manager)) }
      }
      publish(ran.reading)
      return finish(ran.outcome)
    }
    lastAdmitted &+= 1
    let serial = lastAdmitted
    tail = { handler in receipt.observe { _ in handler() } }
    receipt.observe { [self] _ in if lastAdmitted == serial { tail = nil } }
    return receipt
  }

  /// Takes what the worker found into memory and publishes it: the list to Settings and both
  /// drivers (one publisher), the unreadable state to the banner. Startup's readiness is
  /// marked last, so a waiter resumed by it sees the published list.
  private func publish(_ reading: Reading) {
    switch reading {
    case .none: break
    case .stale: isPublicationStale = true
    case .saved(let saved):
      isPublicationStale = false
      storeUnreadable = false
      adopt(saved)
    case .refreshed(let fresh):
      isPublicationStale = false
      storeUnreadable = false
      if fresh != vocabulary { adopt(fresh) }
    case .unreadable:
      storeUnreadable = true
    case .startup(let reading):
      // A terminal failure still publishes the empty list WITH the default keyword, so the
      // screen and both drivers never run on the blank keyword of `SnippetVocabulary.empty`.
      let fallback = SnippetVocabulary(
        snippets: [], keyword: SnippetVocabulary.defaultKeyword, generation: 0)
      switch reading {
      case .vocabulary(let loaded): adopt(loaded)
      case .unreadable:
        storeUnreadable = true
        adopt(fallback)
      case .indeterminate: adopt(fallback)
      }
      hasPublishedStartup = true
      startup.markReady()
      let kind: String
      switch reading {
      case .vocabulary: kind = "verified"
      case .unreadable: kind = "unreadable"
      case .indeterminate: kind = "default"
      }
      let publishedMs = Int((ContinuousClock.now - startupBegan) / .milliseconds(1))
      Task {
        await AppLogger.shared.log(
          "Snippet startup published in \(publishedMs)ms (\(kind))", level: .info,
          category: "PipelineTiming")
      }
      // Not in this turn: a snapshot reads the Keychain synchronously, and the publication
      // turn completes the startup receipt. It runs as its own main-actor task after it.
      let waiting = startupActions
      startupActions = []
      if !waiting.isEmpty { Task { @MainActor in for action in waiting { action() } } }
    }
  }

  /// Runs `action` once startup's result is published: at once when it already is, otherwise in
  /// its own main-actor task right after the publication turn. For the launch and onboarding snapshots, which report the
  /// stored count and keyword and must not report the list from before the load. Unbounded on
  /// purpose: telemetry is a limb, and it never delays or alters a dictation.
  func afterStartupPublished(_ action: @escaping @MainActor () -> Void) {
    if hasPublishedStartup { action() } else { startupActions.append(action) }
  }

  /// Adopt a vocabulary and publish it. THE ONLY writer of `vocabulary`.
  ///
  /// A comment asking callers to remember to publish is not a mechanism; a single private
  /// writer is. Nothing else in this type assigns `vocabulary`, and `publish` is the only
  /// caller, so the list on screen and the lists both dictation drivers hold cannot differ.
  private func adopt(_ updated: SnippetVocabulary) {
    vocabulary = updated
    onVocabularyChanged?(updated)
  }

  // MARK: - Quit (#4930 phase 6)

  /// Refuses every command admitted from now on. Accepted ones still run.
  func closeAdmission() { isAdmissionOpen = false }

  /// Admission is normal again (a denied Quit).
  func reopenAdmission() { isAdmissionOpen = true }

  /// Calls `finished` once when the newest command accepted NOW has completed (a command
  /// admitted later is not waited for; the queue is ordered, so that finishes every earlier
  /// one). Returns a cancel, or nil when nothing is pending.
  func observeAcceptedTail(_ finished: @escaping @MainActor () -> Void)
    -> (@MainActor () -> Void)?
  {
    tail?(finished)
  }

  /// One sentence per closed-set case, written for the person who typed the thing.
  static func message(for error: SnippetValidationError) -> String {
    switch error {
    case .triggerEmpty:
      return String(
        localized:
          "Give the snippet something to say. A trigger of only punctuation can never match.",
        comment: "Snippets, edit: error when the trigger is empty.")
    case .expansionEmpty:
      return String(
        localized:
          "Add the text this snippet should paste. An empty snippet would delete the words you said.",
        comment: "Snippets, edit: error when the text to paste is empty.")
    case .duplicateTrigger(let existing):
      return String(
        localized:
          "You already have a snippet for those words: \u{201C}\(existing)\u{201D}. Change one of them.",
        comment:
          "Snippets, edit: error. %@ is the existing trigger; use this language's quotation marks.")
    case .keywordNotOneWord:
      return String(
        localized: "Your keyword has to be a single word. Pick one you would not say by accident.",
        comment: "Snippets: error when the keyword is more than one word.")
    }
  }

  /// The store's own failures, which are not the user's fault and must never read as one.
  ///
  /// `existingFileUnreadable` is the important sentence here. It stands between a temporary read
  /// failure and a saved empty list overwriting snippets that still exist, so it tells the user
  /// their snippets ARE still there rather than implying they are gone.
  static func message(for error: SnippetStoreError) -> String {
    switch error {
    case .existingFileUnreadable:
      return String(
        localized:
          "Your saved snippets could not be read, so nothing was changed. They are still on disk. Restart EnviousWispr, and tell us if it keeps happening.",
        comment: "Snippets: error when the saved list could not be read.")
    case .busy:
      return String(
        localized: "Another copy of EnviousWispr is editing snippets right now. Try that again.",
        comment: "Snippets: error when another copy of the app holds the file.")
    case .coordinationUnavailable:
      return String(
        localized: "Snippets could not be saved just now. Try that again.",
        comment: "Snippets: error when saving is briefly unavailable.")
    case .writeFailed(let reason):
      return String(
        localized: "That could not be saved. \(reason)",
        comment: "Snippets: an error. %@ is the system's reason, already in the user's language.")
    case .listChangedDuringReview:
      // Reached only if an import's stale refusal ever surfaces as a message; `admitImport`
      // maps it to `.stale` and the sheet recompares instead of showing this.
      return String(
        localized:
          "Your snippets changed while you were reviewing. Nothing was imported. Review the updated list and try again.",
        comment: "Snippets, import: error when the list changed during review.")
    }
  }

  // MARK: - Import

  /// A reviewed import, ready to write (#2997): the list the review was built against and the
  /// snippets the user approved, minted with fresh ids, in review order.
  struct SnippetImportCommitPlan: Sendable, Equatable {
    let baseline: [Snippet]
    let additions: [Snippet]

    /// True when the commit would change nothing. Such a commit takes no lock and writes no
    /// file; the flow model already refuses to reach here for it.
    var isEmpty: Bool { additions.isEmpty }
  }

  /// Why a commit failed, typed so the sheet can classify it for telemetry and still render
  /// the coordinator's own sentence.
  enum SnippetImportCommitError: Sendable, Equatable {
    case validation(SnippetValidationError)
    case store(SnippetStoreError)
    case other(String)

    /// Classifies a store error from the worker.
    init(_ error: any Error) {
      switch error {
      case let error as SnippetValidationError: self = .validation(error)
      case let error as SnippetStoreError: self = .store(error)
      default: self = .other(error.localizedDescription)
      }
    }

    @MainActor var message: String {
      switch self {
      case .validation(let error): return SnippetsCoordinator.message(for: error)
      case .store(let error): return SnippetsCoordinator.message(for: error)
      case .other(let description):
        return String(
          localized: "That could not be saved. \(description)",
          comment: "Snippets: an error. %@ is the system's reason, already in the user's language.")
      }
    }
  }

  /// Outcome of a reviewed import. `.stale` is not a failure the user caused: the list changed
  /// while Review was open, so the sheet recompares against the current list instead.
  enum SnippetImportCommitOutcome: Sendable, Equatable {
    case committed(SnippetImportReceipt)
    case stale
    case failed(SnippetImportCommitError)
  }
}
