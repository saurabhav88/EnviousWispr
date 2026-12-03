import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import Observation

/// The progress card's word-transform display (#1701 Chunk 2): the most
/// recently checkpointed word plus its freshly generated aliases. The
/// checkpoint batch itself never carries canonical text (only id +
/// generatedAliases, keeping persistence minimal) — `CustomWordsCoordinator`
/// synthesizes this by matching the batch's last result against the
/// just-reloaded snapshot, which does have it.
struct CustomWordEnrichmentDisplay: Sendable, Equatable {
  let canonical: String
  let generatedAliases: [String]
}

/// Manages custom word state, CRUD operations, and persistence.
@MainActor @Observable
final class CustomWordsCoordinator {
  var customWords: [CustomWord] = [] {
    didSet { customWordsRevision &+= 1 }
  }
  /// Bumped on every write to `customWords`, including in-place `inout` mutation
  /// (#4086). The Your Words list keys its prepared result on this instead of
  /// comparing the whole word array on every read.
  private(set) var customWordsRevision = 0
  var customWordError: String?
  /// Optional per-instance timing sink; ordinary application wiring leaves it nil.
  package var probe: CustomWordsProbe?
  /// Set when the launch-time load failed (#1646) so Your Words can show an
  /// honest banner instead of a silent empty list. `.unreadable`: the file is
  /// intact, nothing was changed. `.corrupted`: it was archived for recovery.
  private(set) var wordsLoadFailureAtLaunch: CustomWordsInitialLoadFailure?
  /// Set when a load DURING the session found the file corrupt and archived it
  /// aside. Separate from the launch flag because corruption does not only
  /// happen at startup, and the archive makes the next read look clean.
  private(set) var didDiscoverCorruptionThisSession = false
  /// Durable bulk-import-enrichment total (#1701 Chunk 2) — the progress
  /// card's denominator. `nil` = no run in progress. Initialized alongside
  /// `customWords` from ONE `loadSnapshot()` call, never loaded separately,
  /// so the two can never disagree; every checkpoint/Cancel wrapper below
  /// atomically adopts both together too.
  private(set) var pendingEnrichmentBatchTotal: Int?
  /// Progress card's word-transform display (#1701 Chunk 2). Best-effort:
  /// set from the last APPLIED result in each checkpoint batch (never the
  /// caller's raw input, which can include results that were skipped,
  /// sanitized away, or lost first-terminal-action-wins — Codex Chunk 2
  /// review finding 6), cleared on Cancel and at the start of a genuinely new
  /// run. Purely a delight/progress cue, never load-bearing for correctness.
  private(set) var mostRecentEnrichment: CustomWordEnrichmentDisplay?

  /// Live in-memory pending count (#1701 Chunk 2, Codex Chunk 2 review
  /// finding 5) — the load-bearing signal for "is a background enrichment
  /// run in progress," derived from the already-observable `customWords`.
  /// NEVER touches disk: safe to read from a SwiftUI `body` on every render,
  /// unlike `pendingEnrichmentWords()` (a real locked file read). Progress
  /// card / sidebar badge visibility and the progress numerator both read
  /// this, never `pendingEnrichmentBatchTotal`'s mere presence — the total
  /// can theoretically lag behind live state during the brief self-heal
  /// window `repairPendingEnrichmentTotalIfNeeded` exists for.
  var pendingEnrichmentCount: Int {
    customWords.reduce(into: 0) { if $1.enrichmentPending { $0 += 1 } }
  }

  let suggestionService = WordSuggestionService()
  /// The reused on-device alias generator, exposed as the narrow protocol so the
  /// composition root can wire it into the contacts-import coordinator without
  /// naming a PostProcessing type (keeps the root's import surface minimal).
  var aliasSuggester: any AliasSuggesting { suggestionService }

  /// Called after any mutation so the former root state can sync words to pipelines.
  var onWordsChanged: (([CustomWord]) -> Void)?
  /// Fires after a successful, NONEMPTY import commit (#1701 Chunk 2) —
  /// additive alongside `onWordsChanged`, never instead of it; never fires
  /// for an empty/all-Skip, stale, or failed commit. `WisprBootstrapper`
  /// wires this to `BulkImportEnrichmentCoordinator.requestDrain()` so a
  /// commit that lands while the coordinator is idle wakes it, and one that
  /// lands mid-drain still reaches it (no lost wakeup).
  var onImportCommitted: (@MainActor () -> Void)?
  /// Routes Your Words' progress-card Cancel action to
  /// `BulkImportEnrichmentCoordinator.cancel()` (#1701 Chunk 2) — a narrow
  /// closure rather than injecting that coordinator into the SwiftUI
  /// environment, since this is the only interaction the view needs with it.
  var cancelBulkImportEnrichment: (@MainActor () -> Void)?
  /// #3975: a user "no" the learning memory committed, for
  /// `learn_refused_by_user`. `LearnFromEditsWiring` sets it to its telemetry sink.
  var onLearnRefusedByUser:
    (
      @MainActor (
        TelemetryService.LearnFromEditsTelemetry.RefusalSource,
        TelemetryService.LearnFromEditsTelemetry.UndoMemory
      ) -> Void
    )?

  private let manager: CustomWordsManager
  /// The one per-pair learning memory (#3975), beside the dictionary file.
  /// The learn wiring reads it from here so every user "no" lands in one store.
  let learnMemory: LearnMemory

  init() {
    self.manager = CustomWordsManager()
    self.learnMemory = LearnMemory(
      fileURL: manager.learnMemoryURL, report: LearnMemoryDiagnostics.forward)
    let snapshot = manager.loadSnapshot()
    observeLearnMemory()
    customWords = snapshot?.words ?? []
    pendingEnrichmentBatchTotal = snapshot?.pendingEnrichmentBatchTotal
    wordsLoadFailureAtLaunch = manager.lastLoadFailure
    admitUsageFlushes()
  }

  /// Test seam (#636): inject a temp-file-backed manager so hermetic tests of
  /// the contacts-import flow never touch the production custom-words file.
  // periphery:ignore - test seam
  package init(manager: CustomWordsManager) {
    self.manager = manager
    self.learnMemory = LearnMemory(
      fileURL: manager.learnMemoryURL, report: LearnMemoryDiagnostics.forward)
    let snapshot = manager.loadSnapshot()
    observeLearnMemory()
    customWords = snapshot?.words ?? []
    pendingEnrichmentBatchTotal = snapshot?.pendingEnrichmentBatchTotal
    wordsLoadFailureAtLaunch = manager.lastLoadFailure
    admitUsageFlushes()
  }

  // MARK: - Command queue (#4086)

  /// Usage counts are a dictionary change like any other (#4086): their flush queues as a
  /// command and Quit waits for it.
  private func admitUsageFlushes() {
    manager.admitUsageFlush = { [weak self] write in
      guard let self else { return false }
      return await command(.usageFlush, closing: false) { _ in
        await write()
        return true
      }
    }
  }

  /// Every dictionary command runs through this FIFO, one at a time, in the order it was
  /// asked for. A command covers its whole action: storage on the manager's file worker,
  /// adopting the saved library, telling consumers, and any learning-memory effect. The
  /// next command starts only after that, so it always prepares against the library the
  /// previous one left. Mechanism and reasons: `SerialCommandDrain`.
  private let commands = SerialCommandDrain()
  /// Numbers each admitted command, so its probe events can be matched up.
  private var lastCommandNumber = 0

  /// The command now running, and the task running it. Only that task (the drain, and
  /// whatever it awaits) may join the command. A task started while the command runs is a
  /// different task, so it queues like any other caller and Quit waits for it. A marker a
  /// task could inherit (a task-local) would let such a task skip the queue and Quit.
  private var running: (number: Int, task: Int)?

  /// Identity of the current task, compared only for equality while it is running.
  private static func currentTaskID() -> Int? {
    withUnsafeCurrentTask { $0?.hashValue }
  }

  /// The running command the caller may join, or nil when it must queue.
  private var joinableCommand: Int? {
    guard let running, let task = Self.currentTaskID(), task == running.task else { return nil }
    return running.number
  }

  /// Admits one complete command and returns its result when it has fully finished.
  ///
  /// Called from inside a running command (a `performAction` step), `body` runs at once
  /// as part of that command instead of queuing behind it, which would wait on itself.
  /// While Quit waits for admitted commands, a new one is not admitted: it returns
  /// `closing` at once, so it can never keep the app from quitting.
  private func command<Value: Sendable>(
    _ operation: CustomWordsProbe.Operation,
    closing: @autoclosure () -> Value,
    _ body: @escaping @MainActor (_ number: Int) async -> Value
  ) async -> Value {
    if let number = joinableCommand { return await body(number) }
    guard !isQuitClosed else { return closing() }
    lastCommandNumber += 1
    let number = lastCommandNumber
    probe?.emit(.admitted(command: number, operation: operation))
    return await commands.admit { [self] in
      running = (number, Self.currentTaskID() ?? 0)
      let value = await body(number)
      running = nil
      probe?.emit(.completed(command: number, operation: operation))
      return value
    }
  }

  /// Runs several dictionary steps as ONE command (#4086): for example a learn or its Undo
  /// checks the learning memory, chooses its target, writes and proves the result, and no
  /// other command runs in between. Each public method `action` calls joins this command.
  /// A task `action` starts does not belong to the command: it queues behind it.
  /// While Quit waits, `action` does not run and the result is `closing`.
  func performAction<Value: Sendable>(
    closing: @autoclosure () -> Value, _ action: @escaping @MainActor () async -> Value
  ) async -> Value {
    await command(.action, closing: closing()) { _ in await action() }
  }

  // MARK: - Quit (#4086)

  /// What a dictionary change asked for while Quit waits says. Nothing was changed, and
  /// the sentence already says so.
  static var quittingMessage: String {
    CustomWordsPersistenceError.coordinationUnavailable.localizedDescription
  }
  static let quittingError = CustomWordsPersistenceError.coordinationUnavailable

  /// The one answer AppKit is owed while Quit waits for admitted commands; nil otherwise.
  private var quitReply: (@MainActor (Bool) -> Void)?
  /// Quit was asked: new commands are refused and a change that did not happen is tracked.
  /// Set at the first request, before Quit waits for History or the learning memory (#4930
  /// phase 6), and cleared by a denial (`reopenAfterDeniedQuit`).
  private var isQuitClosed = false
  /// An admitted command failed while Quit waited: that save was not made, so Quit stops
  /// and the person sees the error where they made the change.
  private var failedWhileQuitting = false

  /// Quit's first step: stops admitting commands and starts tracking failures, so a save that
  /// fails while Quit waits elsewhere still stops Quit. Idempotent.
  func closeForQuit() {
    guard !isQuitClosed else { return }
    isQuitClosed = true
    failedWhileQuitting = false
  }

  /// Quit was denied: the dictionary takes commands again.
  func reopenAfterDeniedQuit() {
    isQuitClosed = false
    failedWhileQuitting = false
  }

  /// Asked once per Quit (`applicationShouldTerminate`). Returns true when nothing is
  /// queued, and the app may quit now. Otherwise stops admitting new commands, lets every
  /// admitted one finish, then calls `reply` once: true when all of them were saved,
  /// false when one failed. After a false reply the dictionary takes commands again, and
  /// a later Quit asks again. A second Quit while one waits joins it and is answered by
  /// the same reply. Never blocks the main actor.
  func requestQuit(reply: @escaping @MainActor (Bool) -> Void) -> Bool {
    guard quitReply == nil else { return false }
    // A save that failed since the first request (while Quit waited for History or the learning
    // memory) still vetoes, so it is answered through the same wait.
    guard commands.isBusy || failedWhileQuitting else { return true }
    // Closed by the first Quit request already (the bootstrapper): stays closed through the
    // answer. A request that closed it itself reopens once answered.
    let closedEarlier = isQuitClosed
    closeForQuit()
    quitReply = reply
    Task { @MainActor [self] in
      await commands.untilIdle()
      let proceed = !failedWhileQuitting
      let answer = quitReply
      quitReply = nil
      if !proceed || !closedEarlier { reopenAfterDeniedQuit() }
      answer?(proceed)
    }
    return false
  }

  /// The storage step of a command, between its probe events. `storageReturned` is sent
  /// only after the file worker finished the transaction, and says whether it wrote.
  private func storage<T: Sendable>(
    _ number: Int, _ operation: CustomWordsProbe.Operation,
    _ work: () async throws -> CustomWordsStoreReceipt<T>
  ) async throws -> CustomWordsStoreReceipt<T> {
    probe?.emit(.storageStarted(command: number, operation: operation))
    do {
      let receipt = try await work()
      probe?.emit(
        .storageReturned(
          command: number, operation: operation,
          outcome: receipt.committed ? .committed : .unchanged))
      return receipt
    } catch {
      probe?.emit(.storageReturned(command: number, operation: operation, outcome: .failed))
      throw error
    }
  }

  /// Adopts the saved library and tells consumers, once. A transaction that wrote nothing
  /// and returned the same library publishes nothing, so consumers do not rebuild for it.
  private func publish(
    _ words: [CustomWord], committed: Bool, _ number: Int,
    _ operation: CustomWordsProbe.Operation
  ) {
    guard committed || words != customWords else { return }
    customWords = words
    onWordsChanged?(customWords)
    probe?.emit(.published(command: number, operation: operation))
  }

  @discardableResult
  func add(_ word: CustomWord) async -> String? {
    await command(.add, closing: Self.quittingMessage) { [self] number in
      do {
        try await addWithinCommand(word, number)
        return nil
      } catch {
        return note(error)
      }
    }
  }

  /// The Settings Add sheet's save (#4086): nil only when the transaction wrote the word.
  /// An Add has no base word. A canonical already in the library writes nothing and keeps
  /// the saved word as it is, so the sheet stays open with the reason instead of closing
  /// on a save that did not happen.
  func addByUser(_ word: CustomWord) async -> String? {
    await command(.add, closing: Self.quittingMessage) { [self] number in
      do {
        // Committed is not enough: an Add of a deleted built-in's name restores the
        // built-in, which keeps its own spelling, sound-alikes and settings.
        guard let receipt = try await addWithinCommand(word, number), receipt.committed,
          let stored = receipt.value.first(where: { $0.id == word.id })
            ?? receipt.value.first(where: {
              $0.canonical.caseInsensitiveCompare(word.canonical) == .orderedSame
            }),
          Self.holdsEveryAuthoredField(of: word, stored)
        else { return notSaved(QuickAddPanelCopy.newWordNotSaved) }
        return nil
      } catch {
        return note(error)
      }
    }
  }

  /// An Add has no base, so every field of the draft was authored, defaults included:
  /// the stored word must carry each one as typed. Extra sound-alikes a restored
  /// built-in brings with it are its own.
  private static func holdsEveryAuthoredField(of draft: CustomWord, _ stored: CustomWord) -> Bool {
    let asked = draft.aliases
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
    return stored.canonical == draft.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
      && asked.allSatisfy(stored.aliases.contains)
      && stored.category == draft.category && stored.priority == draft.priority
      && stored.forceReplace == draft.forceReplace && stored.caseSensitive == draft.caseSensitive
      && stored.minSimilarityOverride == draft.minSimilarityOverride
  }

  /// The add step shared by the dictionary editor and Quick Add.
  @discardableResult
  private func addWithinCommand(
    _ word: CustomWord, _ number: Int, restoringDeletedBuiltin: Bool = true
  ) async throws
    -> CustomWordsStoreReceipt<[CustomWord]>?
  {
    probe?.emit(.storageStarted(command: number, operation: .add))
    let receipt: CustomWordsStoreReceipt<[CustomWord]>?
    do {
      receipt = try await manager.add(word: word, restoringDeletedBuiltin: restoringDeletedBuiltin)
    } catch {
      probe?.emit(.storageReturned(command: number, operation: .add, outcome: .failed))
      throw error
    }
    probe?.emit(
      .storageReturned(
        command: number, operation: .add,
        outcome: receipt?.committed == true ? .committed : .unchanged))
    if let receipt { publish(receipt.value, committed: receipt.committed, number, .add) }
    customWordError = nil
    return receipt
  }

  /// What a learn's save really did (#4086), from its own transaction. Only `.saved` makes
  /// the learn this action's change; a save that wrote nothing gives it no Undo.
  enum LearnedSave: Sendable, Equatable {
    /// This save wrote `after`. `before` is the word as the transaction found it under the
    /// lock, or nil when the save created the word.
    case saved(before: CustomWord?, after: CustomWord)
    /// The save wrote nothing: the word changed or vanished meanwhile, or the add was a
    /// duplicate.
    case notApplied
    case refused(String)
  }

  /// The learn path's one write, as one command: an edit of a word the user has (only
  /// while it still equals `expecting`), otherwise an add. The answer comes from the
  /// transaction, never from the list afterwards, which another writer may have changed.
  func saveLearned(_ word: CustomWord, expecting: CustomWord?) async -> LearnedSave {
    await command(
      customWords.contains { $0.id == word.id } ? .update : .add,
      closing: .refused(Self.quittingMessage)
    ) { [self] number in
      do {
        if let live = customWords.first(where: { $0.id == word.id }) {
          let edit = try await updateWithinCommand(word, number, expecting: expecting ?? live)
          guard let after = edit.after else { return .notApplied }
          return .saved(before: edit.before, after: after)
        }
        guard let receipt = try await addWithinCommand(word, number), receipt.committed,
          let after = receipt.value.first(where: { $0.id == word.id })
        else { return .notApplied }
        return .saved(before: nil, after: after)
      } catch {
        return .refused(note(error))
      }
    }
  }

  /// Write a word and PROVE the spelling is on it afterwards (Quick Add), as ONE command (#4086): the add-or-edit choice, the write and
  /// the check all see the same library, and no other command runs in between.
  ///
  /// An add writes nothing for a duplicate name or a deleted built-in. An edit writes nothing
  /// if its target was removed. The receipt lets the panel report what actually persisted.
  ///
  /// `add` when the word is new to the user library; otherwise an edit that only appends
  /// the spelling to the word as it is now (#4086), so nothing else on `word`, which the
  /// panel copied earlier, can overwrite a change saved meanwhile. A converted pack term is
  /// NEW here even though its id is the pack's, which is why the decision is by membership
  /// rather than by `source`.
  ///
  /// #5075: every answer is read from THIS write's own transaction (the locked edit outcome, or the
  /// committed add receipt naming the word's own id), never from the published list, and the kind
  /// is confirmed from the stored word's explicit mark: Self-Learning needs the spelling in
  /// `learnedAliases`; a hard swap needs it absent there AND a word that can take one.
  func saveConfirmingSpelling(
    _ word: CustomWord, carrying spelling: String, kind: QuickAddPanelModel.SaveKind
  ) async -> QuickAddSaveResult {
    let isEdit = customWords.contains { $0.id == word.id }
    return await command(
      isEdit ? .update : .add, closing: .refused(Self.quittingMessage)
    ) { [self] number in
      let key = CustomWordEditRequest.persistenceKey
      // A function, not a value: `notSaved` records a refusal during Quit, so it runs only on one.
      @MainActor func refused() -> QuickAddSaveResult { .refused(notSaved(QuickAddPanelCopy.newWordNotSaved)) }
      let stored: CustomWord
      do {
        if isEdit {
          let edit = try await editWithinCommand(
            CustomWordEditRequest(appending: spelling, to: word, learned: kind == .selfLearning),
            number)
          switch edit.outcome {
          case .saved(_, let after):
            stored = after
          case .unchanged(let current)
          where current.aliases.contains(where: { key($0) == key(spelling) }):
            // The word already had this spelling: the merge kept its kind and wrote nothing.
            return .alreadyHad
          case .targetGone:
            return .refused(notSaved(QuickAddPanelCopy.wordNoLongerExists))
          case .unchanged, .conflict:
            return refused()
          }
        } else {
          // A converted pack term. Committed is not enough on an add: the stored word must be the
          // one this add wrote, under the id it was given.
          guard let receipt = try await addWithinCommand(word, number, restoringDeletedBuiltin: false),
            receipt.committed, let added = receipt.value.first(where: { $0.id == word.id })
          else { return refused() }
          stored = added
        }
      } catch {
        return .refused(note(error))
      }
      guard QuickAddPanelModel.SaveKind.stored(spelling, on: stored) == kind else { return refused() }
      return .saved(confirmedKind: kind)
    }
  }

  /// What Quick Add's compose save did (#5075), read from the add's own receipt under the lock.
  enum QuickAddCreation: Equatable, Sendable {
    /// The add committed and stored the draft under its own id: this add created the word.
    case created(CustomWord)
    /// The add wrote nothing because the canonical was already there; the word as the lock read it.
    case alreadyThere(CustomWord)
    /// The add was refused. Carries the user-facing reason.
    case refused(String)
  }

  /// Quick Add's compose save (#5075): the same add command as `add`, answering from its receipt.
  func addReportingCreation(_ word: CustomWord) async -> QuickAddCreation {
    await command(.add, closing: .refused(Self.quittingMessage)) { [self] number in
      let canonical = word.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
      do {
        guard let receipt = try await addWithinCommand(word, number, restoringDeletedBuiltin: false) else {
          return .refused(notSaved(QuickAddPanelCopy.newWordNotSaved))
        }
        if receipt.committed {
          guard let stored = receipt.value.first(where: { $0.id == word.id }) else {
            return .refused(notSaved(QuickAddPanelCopy.newWordNotSaved))
          }
          return .created(stored)
        }
        guard
          let existing = receipt.value.first(where: {
            $0.canonical.caseInsensitiveCompare(canonical) == .orderedSame
          })
        else { return .refused(notSaved(QuickAddPanelCopy.newWordNotSaved)) }
        return .alreadyThere(existing)
      } catch {
        return .refused(note(error))
      }
    }
  }

  /// Outcome of a reviewed Custom Words import (#1665). `.stale` is not a
  /// failure the user caused — the list changed while Review was open, so the
  /// sheet re-compares against the current list instead of writing.
  enum CustomWordsImportCommitOutcome: Sendable, Equatable {
    case committed(CustomWordsImportCommitReceipt)
    case stale
    case failed(message: String)
  }

  /// Record a failure, latching corruption whichever operation discovered it.
  ///
  /// Corruption has SEVERAL discoverers, not one (cloud review): any mutation
  /// can hit it first, and `loadFileForMutation` archives the damaged file and
  /// throws without touching the launch flag. The next read then sees a
  /// legitimately missing file and looks perfectly healthy — so export would
  /// write an empty file over the user's real one while their words sat in
  /// the archive. Routing every failure through one place means a future
  /// mutation cannot forget to say so.
  private func note(_ error: Error) -> String {
    _ = notSaved(error.localizedDescription)
    if let persistence = error as? CustomWordsPersistenceError,
      persistence == .corruptedExistingFile
    {
      didDiscoverCorruptionThisSession = true
    }
    customWordError = error.localizedDescription
    return error.localizedDescription
  }

  /// A person's change that did not happen (a failure, a conflict, a word gone): while
  /// Quit waits, it stops Quit, so the draft and its reason stay on screen (#4086).
  /// Quick Add's create path decides this itself, inside its command.
  func notSaved(_ message: String) -> String {
    if isQuitClosed { failedWhileQuitting = true }
    return message
  }

  /// Re-read the saved words from disk and adopt them, reporting whether the
  /// list can now be trusted.
  ///
  /// One owner for "reload and adopt", used by both callers that need it: the
  /// stale-commit path (#1679) and the export guard (#1680). Reading without
  /// adopting is the trap — a readability check that discards what it read
  /// leaves the caller believing the list is good while it still holds the
  /// empty launch fallback, which is how export came to overwrite a real
  /// backup with an empty file (cloud review, #1682).
  ///
  /// Fails closed: an unreadable file returns `false` and leaves the current
  /// list untouched rather than substituting an empty one.
  ///
  /// Two refreshes asked for while the same one is still waiting in the queue
  /// share it (#4086): a burst of Quick Add opens reads the file once.
  @discardableResult
  func refreshFromDiskIfPossible() async -> Bool {
    // Inside a running command, never join a queued refresh: it waits behind this command.
    if let number = joinableCommand { return await refreshWithinCommand(number) }
    if let waiting = queuedRefresh { return await waiting.result() }
    let receipt = SerialCommandDrain.Receipt<Bool>()
    queuedRefresh = receipt
    let result = await command(.refresh, closing: false) { [self] number in
      // Taken when this refresh STARTS, not when it ends: a refresh asked for after
      // this point must read the file again, because a write may land in between.
      queuedRefresh = nil
      return await refreshWithinCommand(number)
    }
    // Refused while Quit waited, the refresh never started: never leave its refusal for a
    // later request to join once Quit is cancelled.
    if queuedRefresh === receipt { queuedRefresh = nil }
    receipt.complete(result)
    return result
  }

  /// The refresh still waiting to start, which a new request joins instead of queuing
  /// another read.
  private var queuedRefresh: SerialCommandDrain.Receipt<Bool>?

  /// `refreshFromDiskIfPossible` for code already running inside a command.
  private func refreshWithinCommand(_ number: Int) async -> Bool {
    // `readSnapshot()`, never a words-only read (Codex Chunk 2 review round 2
    // finding 4): words and `pendingEnrichmentBatchTotal` must adopt together
    // here too, the same atomic-pair guarantee every other read/write path
    // already honors — otherwise a stale-commit refresh after another app
    // instance wrote can leave the total pointing at a run that no longer
    // matches the just-refreshed words.
    probe?.emit(.storageStarted(command: number, operation: .refresh))
    let read = await manager.readSnapshot()
    let snapshot: CustomWordsLibrarySnapshot
    switch read {
    case .loaded(let loaded):
      probe?.emit(.storageReturned(command: number, operation: .refresh, outcome: .unchanged))
      snapshot = loaded
    case .failed(let failure):
      probe?.emit(.storageReturned(command: number, operation: .refresh, outcome: .failed))
      // Corruption found DURING the session, not at launch, is still
      // corruption — and it must be remembered (code review r3). The load
      // archives the damaged file aside, so the NEXT attempt sees a
      // legitimately missing file, adopts the built-ins, and reports success.
      // Without latching this, a retry would sail past the export guard, find
      // zero user words, and write an empty file over the user's existing one.
      if failure == .corrupted {
        didDiscoverCorruptionThisSession = true
      }
      return false
    }
    // Codex Chunk 2 review round 3 finding 3: words and total adopt
    // together, but `onWordsChanged` fires ONLY when words actually
    // changed — a total-only change (another instance's run starting or
    // ending) must not republish unchanged words to pipelines. The same
    // nil -> non-nil new-run detection `commitImport` uses clears a stale
    // display here too, since another instance's fresh run is exactly as
    // "new" as a local one.
    let wordsChanged = snapshot.words != customWords
    let isNewRun = pendingEnrichmentBatchTotal == nil && snapshot.pendingEnrichmentBatchTotal != nil
    if wordsChanged || snapshot.pendingEnrichmentBatchTotal != pendingEnrichmentBatchTotal {
      customWords = snapshot.words
      pendingEnrichmentBatchTotal = snapshot.pendingEnrichmentBatchTotal
      if isNewRun { mostRecentEnrichment = nil }
      if wordsChanged {
        onWordsChanged?(customWords)
        probe?.emit(.published(command: number, operation: .refresh))
      }
    }

    // NOTE: the corrupted-library refusal deliberately does NOT live here.
    // An earlier version put it inside this reload and that re-created the
    // stale-import loop it was meant to prevent: the import path stopped
    // adopting the current library, so every re-comparison saw the same old
    // list and Confirm could never succeed. This method answers "can I read
    // it", and must always adopt what it reads; `canExportCurrentWords`
    // answers "is it safe to write out". Two questions, two answers.
    //
    // A rebase reintroduced the old inline refusal alongside the new one, and
    // the export test caught the contradiction immediately.
    return true
  }

  /// Whether the current list is a safe thing to WRITE OUT (cloud review, #1682).
  ///
  /// A corrupted file is ARCHIVED aside, so a reload afterwards sees a
  /// legitimately missing file and reports a clean, empty library. Exporting
  /// then would write an empty file over the one the user picked while their
  /// real words sit in the archive — destroying the copy they still had.
  ///
  /// Deliberately separate from `refreshFromDiskIfPossible`, which answers
  /// "can I read the library" and must always adopt what it reads. Once the
  /// user has authored a word since, they have visibly accepted the fresh
  /// start and the list is theirs again.
  var canExportCurrentWords: Bool {
    // Either origin of corruption counts: at launch, or discovered mid-session
    // (code review r3). Checking only the launch flag meant a file that went
    // bad while the app was open passed the guard on the second attempt and
    // exported nothing over something.
    let sawCorruption =
      wordsLoadFailureAtLaunch == .corrupted || didDiscoverCorruptionThisSession
    guard sawCorruption else { return true }
    return customWords.contains { $0.source == .user }
  }

  /// Apply a reviewed import in one atomic write. Fires `onWordsChanged`
  /// exactly once, and only when something actually changed; `onImportCommitted`
  /// fires alongside it, under the identical `!plan.isEmpty` gate (#1701
  /// Chunk 2) — an all-Skip commit touches neither `customWords` nor
  /// `pendingEnrichmentBatchTotal`, matching `manager.commitImport`'s own
  /// "writes nothing, changes no total" contract for that case.
  func commitImport(_ plan: CustomWordsImportCommitPlan) async -> CustomWordsImportCommitOutcome {
    await command(.importCommit, closing: .failed(message: Self.quittingMessage)) { [self] number in
      do {
        let stored = try await storage(number, .importCommit) {
          try await manager.commitImport(plan)
        }
        let receipt = stored.value.receipt
        if !plan.isEmpty {
          // A genuinely NEW run starting (nil -> non-nil) clears any stale
          // display left over from a previous, already-completed run — an
          // EXTENDING commit (a run already active) must not reset it, since
          // that would flicker away a display mid-drain (Codex Chunk 2 review
          // finding 6).
          let isNewRun =
            pendingEnrichmentBatchTotal == nil && receipt.pendingEnrichmentBatchTotal != nil
          // The total and the display first, then the words: a consumer told about the
          // new words reads the total that belongs with them (the atomic pair, #1701).
          pendingEnrichmentBatchTotal = receipt.pendingEnrichmentBatchTotal
          if isNewRun { mostRecentEnrichment = nil }
          if let words = stored.value.words {
            publish(words, committed: stored.committed, number, .importCommit)
          }
          onImportCommitted?()
        }
        customWordError = nil
        return .committed(receipt)
      } catch CustomWordsImportCommitError.staleLibrary {
        // Stale means the on-disk list no longer matches what Review was built
        // from, and the commit threw WITHOUT touching `customWords` — so the
        // in-memory list is exactly the stale copy that caused this. Refresh it
        // from disk before returning, or the sheet rebuilds its comparison from
        // the same stale data, produces identical rows, and fails stale again on
        // the next confirm: a loop the user cannot escape (cloud review, #1679).
        //
        // Fail closed on an unreadable file: keep the current list rather than
        // clobbering it with an empty one. The commit still reports `.stale`,
        // which is honest either way — nothing was written. Inside this same
        // command (#4086): the sheet re-compares against the refreshed list.
        _ = await refreshWithinCommand(number)
        customWordError = nil
        return .stale
      } catch {
        return .failed(message: note(error))
      }
    }
  }

  /// Bulk-add for the contacts import (#636). Returns the IDs actually created
  /// (for the import log), or nil on failure (check `customWordError`).
  func addBatch(_ words: [CustomWord]) async -> [UUID]? {
    await command(.addBatch, closing: nil) { [self] number in
      do {
        let stored = try await storage(number, .addBatch) { try await manager.addBatch(words) }
        publish(stored.value.words, committed: stored.committed, number, .addBatch)
        customWordError = nil
        return stored.value.created
      } catch {
        _ = note(error)
        return nil
      }
    }
  }

  /// What one of Undo's guarded writes did (#4086), from its own transaction: whether it
  /// really wrote, so a write that found nothing to undo is never counted as an Undo.
  enum UndoWrite: Sendable, Equatable {
    case applied
    /// The word was already gone or changed; nothing was written.
    case notApplied
    case failed(String)

    var failure: String? {
      if case .failed(let message) = self { return message }
      return nil
    }
  }

  /// A plain delete: no learned pair becomes a refusal. Undo, imports and cleanup use it.
  /// With `expecting`, only while the word still equals it (learning's Undo).
  @discardableResult
  func remove(id: UUID, expecting: CustomWord? = nil) async -> UndoWrite {
    await command(.remove, closing: .failed(Self.quittingMessage)) { [self] number in
      do {
        let removal = try await removeWithinCommand(
          [id], number, .remove, expecting: expecting.map { [$0] })
        return removal.removed.isEmpty ? .notApplied : .applied
      } catch {
        return .failed(note(error))
      }
    }
  }

  /// The delete step shared by the plain and the user's doors.
  private func removeWithinCommand(
    _ ids: [UUID], _ number: Int, _ operation: CustomWordsProbe.Operation,
    expecting: [CustomWord]? = nil
  ) async throws -> CustomWordsRemoval {
    let stored = try await storage(number, operation) {
      try await manager.removeBatch(ids: ids, expecting: expecting)
    }
    publish(stored.value.words, committed: stored.committed, number, operation)
    customWordError = nil
    return stored.value
  }

  // MARK: - Auto-learn (#996, 2026-09-21 plan): the learn path's writes

  /// What `restoreBuiltinAndLearn` answered, for the learn coordinator's seam.
  enum BuiltinRestoreOutcome: Sendable {
    case restored(RestoredBuiltinLearnOutcome)
    /// No tombstoned built-in carries that canonical.
    case notFound
    case failed
  }

  /// Bring a deleted built-in back as a user override carrying `alias` as a
  /// learned sound-alike, in one manager transaction; publishes the merged
  /// list like every other write here.
  func restoreBuiltinAndLearn(canonical: String, alias: String) async -> BuiltinRestoreOutcome {
    await command(.restoreBuiltin, closing: .failed) { [self] number in
      do {
        let stored = try await storage(number, .restoreBuiltin) {
          try await manager.restoreBuiltinAndLearn(canonical: canonical, alias: alias)
        }
        publish(stored.value.words, committed: stored.committed, number, .restoreBuiltin)
        customWordError = nil
        return .restored(stored.value)
      } catch CustomWordsPersistenceError.noRestorableBuiltin {
        return .notFound
      } catch {
        _ = note(error)
        return .failed
      }
    }
  }

  /// Exact undo of `restoreBuiltinAndLearn`: the override goes, the tombstone
  /// comes back.
  @discardableResult
  func redeleteRestoredBuiltin(id: UUID, expecting: CustomWord? = nil) async -> UndoWrite {
    await command(.redeleteBuiltin, closing: .failed(Self.quittingMessage)) { [self] number in
      do {
        let stored = try await storage(number, .redeleteBuiltin) {
          try await manager.redeleteRestoredBuiltin(id: id, expecting: expecting)
        }
        publish(stored.value, committed: stored.committed, number, .redeleteBuiltin)
        customWordError = nil
        return stored.committed ? .applied : .notApplied
      } catch {
        return .failed(note(error))
      }
    }
  }

  /// Remove a user override of a built-in WITHOUT tombstoning the built-in
  /// (the learn path's Undo of a live built-in that gained a sound-alike).
  @discardableResult
  func removeUserOverride(id: UUID, expecting: CustomWord? = nil) async -> UndoWrite {
    await command(.removeOverride, closing: .failed(Self.quittingMessage)) { [self] number in
      do {
        let stored = try await storage(number, .removeOverride) {
          try await manager.removeUserOverride(id: id, expecting: expecting)
        }
        publish(stored.value, committed: stored.committed, number, .removeOverride)
        customWordError = nil
        return stored.committed ? .applied : .notApplied
      } catch {
        return .failed(note(error))
      }
    }
  }

  /// Bulk-remove by ID (contacts-import pill, #636).
  @discardableResult
  func removeBatch(ids: [UUID]) async -> String? {
    await command(.removeBatch, closing: Self.quittingMessage) { [self] number in
      do {
        _ = try await removeWithinCommand(ids, number, .removeBatch)
        return nil
      } catch {
        return note(error)
      }
    }
  }

  /// Learning's Undo edit: applies only while the word still equals `expecting`. No removed
  /// learned sound-alike becomes a refusal.
  @discardableResult
  func update(_ word: CustomWord, expecting: CustomWord) async -> UndoWrite {
    await command(.update, closing: .failed(Self.quittingMessage)) { [self] number in
      do {
        let edit = try await updateWithinCommand(word, number, expecting: expecting)
        return edit.after == nil ? .notApplied : .applied
      } catch {
        return .failed(note(error))
      }
    }
  }

  /// Learning's guarded whole-word edit step.
  private func updateWithinCommand(
    _ word: CustomWord, _ number: Int, expecting: CustomWord
  ) async throws -> CustomWordsEdit {
    let stored = try await storage(number, .update) {
      try await manager.update(word: word, expecting: expecting)
    }
    publish(stored.value.words, committed: stored.committed, number, .update)
    customWordError = nil
    return stored.value
  }

  /// The edit step for a person's change: only what they asked for, merged under the lock.
  private func editWithinCommand(
    _ request: CustomWordEditRequest, _ number: Int
  ) async throws -> CustomWordsEditResult {
    let stored = try await storage(number, .update) { try await manager.edit(request) }
    publish(stored.value.words, committed: stored.committed, number, .update)
    customWordError = nil
    return stored.value
  }

  // MARK: - Learning memory in Settings (#3975 §3.4)

  /// What the Learning memory row shows; read by `refreshLearnMemorySummary`.
  private(set) var learnMemoryStored = false
  private(set) var learnMemoryBlockedCount = 0
  /// What the Blocked words list shows (#5006); the count above is its length.
  private(set) var blockedPairs: [LearnMemory.BlockedPair] = []
  /// The last Forget did not delete everything; the row says so.
  private(set) var learnMemoryForgetFailed = false

  /// Every published change (a refusal, Undo, a Settings Remove, Forget, a refresh that found
  /// another app copy's change) updates the row, so an open Settings tab is never stale. The
  /// summary reads the memory's published snapshot only. The first read is queued here, off
  /// the main actor.
  private func observeLearnMemory() {
    learnMemory.onChange = { [weak self] in self?.refreshLearnMemorySummary() }
    _ = learnMemory.admitRefresh()
  }

  /// Disk-free: takes the summary from the published snapshot.
  func refreshLearnMemorySummary() {
    learnMemoryStored = learnMemory.hasStoredMemory
    blockedPairs = learnMemory.blockedPairs
    learnMemoryBlockedCount = blockedPairs.count
  }

  /// Settings appeared or the app became active: an ordered read of the file, which may hold
  /// another app copy's changes. The summary updates when it publishes.
  func requestLearnMemoryRefresh() {
    _ = learnMemory.admitRefresh()
  }

  /// What one Remove in the Blocked words list did (#5006).
  enum UnblockResult: Equatable, Sendable {
    case removed(LearnMemory.UnblockToken)
    case alreadyGone
    case notRemembered
  }

  /// What Undo of a Remove did (#5006).
  enum UndoUnblockResult: Equatable, Sendable {
    case restored
    case expired
    case notRemembered
  }

  /// A receipt that completes with `transform` of `receipt`'s answer, after the memory has
  /// published (and the summary updated).
  private func mapped<A: Sendable, B: Sendable>(
    _ receipt: SerialCommandDrain.Receipt<A>, _ transform: @escaping @MainActor (A) -> B
  ) -> SerialCommandDrain.Receipt<B> {
    let mapped = SerialCommandDrain.Receipt<B>()
    receipt.observe { mapped.complete(transform($0)) }
    return mapped
  }

  /// The three Settings actions below admit at the click, in the memory's order, and answer
  /// once the memory has published the result.

  /// Removes one blocked fix so it can be learned again.
  func unblock(_ pair: LearnMemory.BlockedPair) -> SerialCommandDrain.Receipt<UnblockResult> {
    mapped(learnMemory.admitRemoveBlocked(pair.key)) {
      switch $0 {
      case .committed(let token?): return .removed(token)
      case .committed(nil): return .alreadyGone
      case .notRemembered: return .notRemembered
      }
    }
  }

  /// Puts back what `unblock` removed, while the memory allows it (§3.3).
  func undoUnblock(_ token: LearnMemory.UnblockToken)
    -> SerialCommandDrain.Receipt<UndoUnblockResult>
  {
    mapped(learnMemory.admitRestoreBlocked(token)) {
      switch $0 {
      case .committed(true): return .restored
      case .committed(false): return .expired
      case .notRemembered: return .notRemembered
      }
    }
  }

  /// Deletes the memory file and every corrupt copy; the row reads the result. True only when
  /// everything is proven gone.
  func forgetLearnMemory() -> SerialCommandDrain.Receipt<Bool> {
    mapped(learnMemory.admitForgetAll()) { [weak self] deleted in
      self?.learnMemoryForgetFailed = !deleted
      return deleted
    }
  }

  // MARK: - User refusals (#3975)
  //
  // The ONLY doors that turn a removal into the user's "no" for a learned
  // pair. Undo, imports, enrichment, cleanup and sanitising go through the
  // plain doors above and record nothing, so one Undo is one no, never two.
  //
  // Each is ONE command (#4086): the delete or edit, then its refusals, before
  // the next command starts. The refusals come from what the transaction really
  // removed, read under the file lock, never from this list's idea of it. The
  // learning memory is a separate file: a refusal it could not remember leaves
  // the saved delete or edit in place, as before.

  /// The person pressed Delete in the word's editor: the word goes only while what they
  /// can see and change is still what the editor showed (`shown`); a usage count saved
  /// meanwhile does not stop it (founder 2026-10-28). Each pair the deleted word learned
  /// gets one "no", after the delete landed. Nil only when the word was deleted.
  func deleteByUser(shownAs shown: CustomWord) async -> String? {
    await command(.remove, closing: Self.quittingMessage) { [self] number in
      do {
        let stored = try await storage(number, .remove) {
          try await manager.remove(id: shown.id, shownAs: shown)
        }
        publish(stored.value.words, committed: stored.committed, number, .remove)
        customWordError = nil
        await recordUserNo(learnedPairs(of: stored.value.removed), source: .deleteWord)
        guard stored.value.removed.isEmpty else { return nil }
        return notSaved(
          stored.value.words.contains { $0.id == shown.id }
            ? CustomWordEditorCopy.deleteConflict : CustomWordEditorCopy.deleteTargetGone)
      } catch {
        return note(error)
      }
    }
  }

  /// Bulk delete from Settings (or the deliberate Contacts "remove imported").
  @discardableResult
  func deleteByUser(ids: [UUID]) async -> String? {
    await command(.removeBatch, closing: Self.quittingMessage) { [self] number in
      do {
        let removal = try await removeWithinCommand(ids, number, .removeBatch)
        await recordUserNo(learnedPairs(of: removal.removed), source: .deleteWord)
        return nil
      } catch {
        return note(error)
      }
    }
  }

  /// The person saved the word's editor: `base` is the word the editor opened on, `draft`
  /// what they made of it. Only the fields they changed are sent (#4086). Each learned
  /// sound-alike the person removed, and the saved edit really took away, gets one "no",
  /// after the save landed. Nil only when the word now holds the edit.
  func updateByUser(base: CustomWord, draft: CustomWord) async -> String? {
    let request = CustomWordEditRequest(base: base, draft: draft)
    return await command(.update, closing: Self.quittingMessage) { [self] number in
      do {
        let edit = try await editWithinCommand(request, number)
        if case .saved(let before, let after) = edit.outcome {
          let asked = Set(request.removedAliases.map(CorrectionPairKey.normalise))
          let kept = Set(after.aliases.map(CorrectionPairKey.normalise))
          let removed = before.learnedAliases
            .filter {
              let key = CorrectionPairKey.normalise($0)
              return asked.contains(key) && !kept.contains(key)
            }
            .map { LearnedPair(original: $0, corrected: before.canonical) }
          await recordUserNo(removed, source: .removeSoundAlike)
        }
        return CustomWordEditorCopy.message(for: edit.outcome).map(notSaved)
      } catch {
        return note(error)
      }
    }
  }

  /// What an edit command answered for a caller that reads the outcome itself.
  enum EditResult: Sendable, Equatable {
    case done(CustomWordEditOutcome)
    case refused(String)
  }

  /// An edit of only the given fields, with no refusal recorded (DEBUG control).
  func edit(_ request: CustomWordEditRequest) async -> EditResult {
    await command(.update, closing: .refused(Self.quittingMessage)) { [self] number in
      do {
        return .done(try await editWithinCommand(request, number).outcome)
      } catch {
        return .refused(note(error))
      }
    }
  }

  /// A learned pair as written, so its "no" keeps the spelling (#5006).
  private struct LearnedPair {
    let original: String
    let corrected: String
    var key: String { CorrectionPairKey.make(original: original, corrected: corrected) }
  }

  private func learnedPairs(of words: [CustomWord]) -> [LearnedPair] {
    words.flatMap { word in
      word.learnedAliases.map { LearnedPair(original: $0, corrected: word.canonical) }
    }
  }

  /// One "no" per pair key; the first spelling seen for a key is kept. Every distinct refusal
  /// of the edit is admitted before the first wait, so none is lost to a Quit that starts
  /// meanwhile; a wait Quit's deadline released counts nothing (the write may still land).
  private func recordUserNo(
    _ pairs: [LearnedPair], source: TelemetryService.LearnFromEditsTelemetry.RefusalSource
  ) async {
    var seen = Set<String>()
    let admitted = pairs.filter { seen.insert($0.key).inserted }.map {
      learnMemory.admitUndo($0.key, display: ($0.original, $0.corrected))
    }
    for receipt in admitted {
      switch await learnMemory.wait(for: receipt) {
      case .committed(.watching)?: onLearnRefusedByUser?(source, .watching)
      case .committed(.blocked)?: onLearnRefusedByUser?(source, .blocked)
      case .notRemembered?, nil: break
      }
    }
  }

  /// Generated aliases for imported contact names (#636 follow-up). One
  /// `onWordsChanged` for the whole batch so the corrector rebuilds once per flush,
  /// not once per word. A stale proposal is skipped under the file lock.
  @discardableResult
  func applyGeneratedAliases(_ proposals: [GeneratedAliasProposal]) async -> String? {
    await command(.generatedAliases, closing: Self.quittingMessage) { [self] number in
      do {
        let stored = try await storage(number, .generatedAliases) {
          try await manager.applyGeneratedAliases(proposals)
        }
        if let merged = stored.value {
          publish(merged, committed: stored.committed, number, .generatedAliases)
        }
        customWordError = nil
        return nil
      } catch {
        return note(error)
      }
    }
  }

  // MARK: - Bulk-import enrichment (#1701 Chunk 2)
  //
  // `BulkImportEnrichmentCoordinator` never reaches through to
  // `CustomWordsManager` directly — this is the sole AppKit adapter, exactly
  // as it already is for every other Custom Words mutation.

  #if DEBUG
    // periphery:ignore - test seam
    /// Forces the Nth call to `pendingEnrichmentWords()` this session to
    /// return `nil` (a read failure), letting a test deterministically target
    /// ONE specific call — e.g. the drain loop's final re-scan specifically,
    /// distinct from its earlier, successful initial scan — without racing
    /// real file-system timing.
    var forcePendingEnrichmentWordsFailureOnCallForTesting: Int?
    private var pendingEnrichmentWordsCallCountForTesting = 0
  #endif

  /// Word list filtered to `enrichmentPending == true` — the durable queue
  /// itself is this scan over live state, never an in-memory job list. `nil`
  /// only on the same unrecoverable read failure `customWords` itself would
  /// report via `customWordError`.
  func pendingEnrichmentWords() async -> [CustomWord]? {
    #if DEBUG
      pendingEnrichmentWordsCallCountForTesting += 1
      if forcePendingEnrichmentWordsFailureOnCallForTesting
        == pendingEnrichmentWordsCallCountForTesting
      {
        return nil
      }
    #endif
    return await command(.enrichmentRead, closing: nil) { [self] number in
      probe?.emit(.storageStarted(command: number, operation: .enrichmentRead))
      let words = await manager.loadPendingEnrichmentWords()
      probe?.emit(
        .storageReturned(
          command: number, operation: .enrichmentRead,
          outcome: words == nil ? .failed : .unchanged))
      return words
    }
  }

  /// One-time self-heal: repairs a `nil` durable total to the current live
  /// pending count when pending words exist but no total does. Adopts the
  /// (possibly just-repaired) total either way. Called by the background
  /// coordinator before it begins draining. Throws (Phase 3 review finding
  /// B, #1701) rather than silently falling back to the stale total, so a
  /// caller can distinguish a transient `.libraryBusy` from a permanent
  /// failure and retry accordingly.
  @discardableResult
  func repairPendingEnrichmentTotalIfNeeded() async throws -> Int? {
    try await command(.enrichmentRepair, closing: .failure(Self.quittingError)) {
      [self] number -> Result<Int?, any Error> in
      do {
        let stored = try await storage(number, .enrichmentRepair) {
          try await manager.repairPendingEnrichmentTotalIfNeeded()
        }
        pendingEnrichmentBatchTotal = stored.value
        customWordError = nil
        return .success(stored.value)
      } catch {
        _ = note(error)
        return .failure(error)
      }
    }.get()
  }

  /// Merge-safe, pending-gated checkpoint. Atomically adopts both the
  /// returned words and the returned total before notifying observers — never
  /// one without the other. Fires `onWordsChanged` only when something in
  /// this batch actually still needed applying (first-terminal-action-wins:
  /// a checkpoint that only contains already-resolved IDs is a no-op).
  /// Throws (Phase 3 review finding B, #1701) so a caller can distinguish a
  /// transient `.libraryBusy` from a permanent failure and retry accordingly.
  func applyEnrichmentResults(_ results: [CustomWordEnrichmentResult]) async throws {
    try await command(.enrichmentApply, closing: .failure(Self.quittingError)) {
      [self] number -> Result<Void, any Error> in
      do {
        let stored = try await storage(number, .enrichmentApply) {
          try await manager.applyEnrichmentResults(results)
        }
        let outcome = stored.value
        let snapshot = outcome.snapshot
        let changed =
          snapshot.words != customWords
          || snapshot.pendingEnrichmentBatchTotal != pendingEnrichmentBatchTotal
        customWords = snapshot.words
        pendingEnrichmentBatchTotal = snapshot.pendingEnrichmentBatchTotal
        // Only a result that actually applied non-empty aliases — never the
        // caller's raw input, which can include skipped/sanitized/collided
        // results (Codex Chunk 2 review finding 6).
        if let lastApplied = outcome.applied.last(where: { !$0.generatedAliases.isEmpty }),
          let word = snapshot.words.first(where: { $0.id == lastApplied.id })
        {
          mostRecentEnrichment = CustomWordEnrichmentDisplay(
            canonical: word.canonical, generatedAliases: lastApplied.generatedAliases)
        }
        customWordError = nil
        if changed {
          onWordsChanged?(customWords)
          probe?.emit(.published(command: number, operation: .enrichmentApply))
        }
        return .success(())
      } catch {
        _ = note(error)
        return .failure(error)
      }
    }.get()
  }

  /// Durable Cancel: one locked reload-and-sweep, under the manager's own
  /// lock, clearing every word CURRENTLY pending — never this coordinator's
  /// potentially-stale in-memory idea of what was pending — and the durable
  /// total. Atomically adopts both before notifying observers.
  @discardableResult
  func cancelEnrichment() async -> String? {
    await command(.enrichmentCancel, closing: Self.quittingMessage) { [self] number in
      do {
        let stored = try await storage(number, .enrichmentCancel) {
          try await manager.cancelEnrichment()
        }
        let snapshot = stored.value
        let changed =
          snapshot.words != customWords
          || snapshot.pendingEnrichmentBatchTotal != pendingEnrichmentBatchTotal
        customWords = snapshot.words
        pendingEnrichmentBatchTotal = snapshot.pendingEnrichmentBatchTotal
        mostRecentEnrichment = nil
        customWordError = nil
        if changed {
          onWordsChanged?(customWords)
          probe?.emit(.published(command: number, operation: .enrichmentCancel))
        }
        return nil
      } catch {
        return note(error)
      }
    }
  }
}

/// #3975: the learning memory's text-free signals in production. A reset
/// (corrupt file set aside) is a breadcrumb; an event not remembered is a
/// Debug log line only (plan §7).
enum LearnMemoryDiagnostics {
  @MainActor
  static func forward(_ diagnostic: LearnMemoryDiagnostic) {
    if diagnostic == .memoryReset {
      SentryBreadcrumb.add(stage: "learn_memory", message: "learn_memory_reset", level: .warning)
    }
    #if DEBUG
      Task { await AppLogger.shared.log("learn_memory \(diagnostic)", category: "LearnFromEdits") }
    #endif
  }
}
