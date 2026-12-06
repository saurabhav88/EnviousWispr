import EnviousWisprContacts
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import Observation

/// Orchestrates a user-initiated import of contact names into the custom-word
/// list, and tracks what was imported (#636).
///
/// Limb, not heart: raw dictation never depends on this. It cross-cuts the
/// Contacts framework (via `ContactNameProvider`), the import log
/// (`ImportedContactsStateStore`), and custom-word mutation (via
/// `CustomWordsCoordinator`) — genuine top-level orchestration, so it lives at
/// the App layer and is injected by `WisprBootstrapper`.
///
/// Counts shown to the user are in PEOPLE, not correction terms: one contact
/// yields its distinctive first and/or last name as separate tokens (0-2 terms),
/// but the confirm sheet and the pill speak in contacts ("42 names").
@MainActor @Observable
final class ContactsImportCoordinator {
  enum ImportPhase: Equatable {
    case idle
    case requesting
    case importing
    case imported(count: Int)  // contacts added this round (transient green-check feedback)
    case denied
    case failed(String)
  }

  /// Honest preview surfaced to the confirm sheet before any write. Identifiable
  /// so the sheet is presented BY the preview (`.sheet(item:)`): each scan's
  /// preview is its own presentation and travels with it (#5007 §3.3).
  struct ImportPreview: Equatable, Identifiable {
    let id = UUID()
    let newWords: [CustomWord]  // distinctive first/last tokens to add
    let newContactIDs: [String]  // distinct contacts contributing those terms
    let newContactCount: Int  // = newContactIDs.count, the "N names" shown
    let alreadyPresentCount: Int  // contacts already in the list / already imported
  }

  /// Background alias-generation progress. `done` counts words attempted (some
  /// yield no usable aliases), `total` the words targeted at job start. UI-only.
  struct EnrichmentProgress: Equatable {
    var done: Int
    var total: Int
  }

  private(set) var phase: ImportPhase = .idle
  /// Distinct contacts imported so far — drives the persistent "N imported" pill.
  private(set) var importedCount: Int
  /// Non-nil while the confirm sheet should be shown.
  private(set) var pendingPreview: ImportPreview?
  /// Live background alias-generation progress (nil when idle). Drives the
  /// "Finding spoken variants…" line. UI-only, never persisted.
  private(set) var enrichmentProgress: EnrichmentProgress?

  private let provider: any ContactNameProvider
  private let customWords: CustomWordsCoordinator
  private let stateStore: ImportedContactsStateStore
  /// On-device alias generator, reused from the custom-words coordinator at the
  /// composition root. nil in tests that don't exercise enrichment; production
  /// always injects it. nil here means enrichment is disabled (clean no-op).
  private let aliasSuggester: (any AliasSuggesting)?
  /// A remove-imported save in progress.
  private var isRemovingImported = false
  private var enrichmentTask: Task<Void, Never>?
  /// Identity token: a superseded task whose generation no longer matches must
  /// not clear a newer task's state. Bumped by every start and every cancel.
  private var enrichmentGeneration = 0

  /// Priority for imported names: sorts AFTER user-typed terms (priority 0) in
  /// the 50-term polish cap, so a large import never crowds out hand-typed
  /// vocabulary (§3.5). `WordCorrector` ignores priority, so this is a
  /// polish-prompt quality lever only, never a correction lever.
  private let importedPriority = 10

  /// Flush generated aliases to disk every N words so the corrector rebuilds at
  /// most ceil(count/N) times rather than once per word (heart-path mitigation).
  private static let enrichmentFlushChunk = 25

  init(
    provider: any ContactNameProvider = CNContactStoreProvider(),
    customWords: CustomWordsCoordinator,
    stateStore: ImportedContactsStateStore = ImportedContactsStateStore(),
    aliasSuggester: (any AliasSuggesting)? = nil
  ) {
    self.provider = provider
    self.customWords = customWords
    self.stateStore = stateStore
    self.aliasSuggester = aliasSuggester
    self.importedCount = stateStore.load().importedContactIDs.count
  }

  /// Step 1 (user taps Import): request access if needed, fetch, shape, dedupe,
  /// and stage a preview for the confirm sheet. Writes nothing.
  func prepareImport() async {
    guard phase != .requesting, phase != .importing, pendingPreview == nil else { return }
    phase = .requesting

    switch provider.authorizationStatus() {
    case .denied, .restricted:
      phase = .denied
      return
    case .notDetermined:
      guard await provider.requestAccess() else {
        phase = .denied
        return
      }
    case .authorized:
      break
    }

    do {
      let candidates = try await provider.fetchCandidateNames()
      pendingPreview = buildPreview(ContactNameShaper.shape(candidates))
      phase = .idle  // sheet shows off `pendingPreview`; phase tracks async/terminal only
    } catch {
      phase = .failed(error.localizedDescription)
    }
  }

  /// Step 2 (user confirms): commit the staged preview — batch-add + log. The preview is
  /// taken before the first await, so a second confirm while this one saves does nothing.
  func confirmImport() async {
    guard let preview = pendingPreview else { return }
    pendingPreview = nil
    guard !preview.newWords.isEmpty else {
      // Nothing new to add, but a re-scan should still recover: clean up dead
      // combined entries from earlier builds and fill in any missing aliases on
      // names already imported.
      phase = .idle
      await cleanupLegacyCombinedEntries()
      startEnrichment()
      return
    }
    phase = .importing
    guard let createdIDs = await customWords.addBatch(preview.newWords) else {
      phase = .failed(
        customWords.customWordError
          ?? String(
            localized: "Couldn't save, try again",
            comment: "Your Words, import from Contacts: an error: the names could not be saved."))
      return
    }
    do {
      try persistLog(contactIDs: preview.newContactIDs, wordIDs: createdIDs)
    } catch {
      // Words were added but the import log didn't save. Surface it: the words
      // persist (removable by hand) but the pill can't track them. Telemetry
      // fires only on full success.
      phase = .failed(
        String(
          localized: "Couldn't finish the import, try again",
          comment:
            "Your Words, import from Contacts: an error: the names were added but the import record was not saved."
        ))
      return
    }
    TelemetryService.shared.contactsImported(count: preview.newContactCount, trigger: "manual")
    phase = .imported(count: preview.newContactCount)
    await cleanupLegacyCombinedEntries()
    startEnrichment()
  }

  /// User dismisses the confirm sheet without importing. Also stops any running
  /// enrichment (the user backed out of this import action); a later confirm or
  /// re-scan re-runs it over the import-logged words that still need aliases.
  func cancelImport() {
    pendingPreview = nil
    phase = .idle
    cancelEnrichment()
  }

  /// Opt-in launch sync: add-only, no UI, safe off the launch path. Adds only
  /// contacts not already imported; never updates or deletes.
  func syncNewContacts() async {
    guard provider.authorizationStatus() == .authorized else { return }
    do {
      let candidates = try await provider.fetchCandidateNames()
      let preview = buildPreview(ContactNameShaper.shape(candidates))
      guard !preview.newWords.isEmpty,
        let createdIDs = await customWords.addBatch(preview.newWords), !createdIDs.isEmpty
      else { return }
      try persistLog(contactIDs: preview.newContactIDs, wordIDs: createdIDs)
      TelemetryService.shared.contactsImported(
        count: preview.newContactCount, trigger: "launch_sync")
      await cleanupLegacyCombinedEntries()
      startEnrichment()
    } catch {
      // Limb: stay silent on failure (incl. a log-save failure from persistLog);
      // the existing word list is untouched and telemetry does not fire.
    }
  }

  /// Bulk-remove exactly the import-created words still present, then clear the
  /// log. Manually-deleted words are already absent and skipped silently. A second
  /// request while one is saving does nothing.
  func bulkRemoveImported() async {
    guard !isRemovingImported else { return }
    let state = stateStore.load()
    guard !state.importedWordIDs.isEmpty else { return }
    isRemovingImported = true
    defer { isRemovingImported = false }
    // Stop enriching words we are about to delete; the canceller owns the clear.
    cancelEnrichment()
    // Only erase ownership if BOTH the removal and the log reset succeed —
    // otherwise words could remain while the pill loses track of them.
    // A deliberate user removal (#3975): learned pairs of these words get one "no".
    if let error = await customWords.deleteByUser(ids: state.importedWordIDs) {
      phase = .failed(error)
      return
    }
    // Read the log again after the delete: an import saved while it ran recorded its own
    // contacts and words, which stay tracked (#4086).
    var remaining = stateStore.load()
    let removedWords = Set(state.importedWordIDs)
    let removedContacts = Set(state.importedContactIDs)
    remaining.importedWordIDs.removeAll { removedWords.contains($0) }
    remaining.importedContactIDs.removeAll { removedContacts.contains($0) }
    if remaining.importedWordIDs.isEmpty, remaining.importedContactIDs.isEmpty {
      remaining = .empty
    }
    do {
      try stateStore.save(remaining)
    } catch {
      phase = .failed(
        String(
          localized: "Couldn't update the import list, try again",
          comment:
            "Your Words, import from Contacts: an error: the list of pending names could not be updated."
        ))
      return
    }
    importedCount = remaining.importedContactIDs.count
    phase = .idle
  }

  // MARK: - Private

  private func buildPreview(_ shaped: [ShapedName]) -> ImportPreview {
    let state = stateStore.load()
    let alreadyImportedContacts = Set(state.importedContactIDs)
    let existingCanonicals = Set(customWords.customWords.map { $0.canonical.lowercased() })

    var newWords: [CustomWord] = []
    var newContactIDs = Set<String>()
    var seenCanonical = Set<String>()

    for item in shaped {
      // Idempotent re-scan: a contact we already imported is skipped wholesale.
      if alreadyImportedContacts.contains(item.contactID) { continue }
      let key = item.canonical.lowercased()
      // Canonical already in the list (user-typed, built-in, or another contact).
      if existingCanonicals.contains(key) || seenCanonical.contains(key) { continue }
      seenCanonical.insert(key)
      newWords.append(
        CustomWord(
          canonical: item.canonical,
          category: .person,
          priority: importedPriority,
          source: .user))
      newContactIDs.insert(item.contactID)
    }

    // Contacts present in the address book but contributing no new term (already
    // imported, or every canonical already exists) are "already in your list".
    let allContactIDs = Set(shaped.map { $0.contactID })
    let alreadyPresent = allContactIDs.subtracting(newContactIDs).count

    return ImportPreview(
      newWords: newWords,
      newContactIDs: Array(newContactIDs),
      newContactCount: newContactIDs.count,
      alreadyPresentCount: alreadyPresent)
  }

  private func persistLog(contactIDs: [String], wordIDs: [UUID]) throws {
    var state = stateStore.load()
    state.record(contactIDs: contactIDs, wordIDs: wordIDs, at: Date())
    try stateStore.save(state)
    importedCount = state.importedContactIDs.count
  }

  // MARK: - Alias enrichment (#636 follow-up)

  /// Remove the dead combined "First Last" entries earlier builds wrote. Strictly
  /// ID-scoped: only import-logged word IDs whose current canonical contains a
  /// space are touched, so a user's hand-typed multi-word term is never removed.
  /// Removed IDs are dropped from the log so enrichment never re-targets them.
  /// The contact stays imported (its per-name tokens remain), so `importedCount`
  /// is unchanged. Best-effort: a removal/log-save failure leaves state as-is.
  private func cleanupLegacyCombinedEntries() async {
    var state = stateStore.load()
    guard !state.importedWordIDs.isEmpty else { return }
    let loggedIDs = Set(state.importedWordIDs)
    let staleIDs =
      customWords.customWords
      .filter { loggedIDs.contains($0.id) && $0.canonical.contains(" ") }
      .map(\.id)
    guard !staleIDs.isEmpty else { return }
    guard await customWords.removeBatch(ids: staleIDs) == nil else { return }
    let removed = Set(staleIDs)
    // Read again after the delete, so a log entry saved while it ran is kept (#4086).
    state = stateStore.load()
    state.importedWordIDs.removeAll { removed.contains($0) }
    try? stateStore.save(state)
  }

  /// Start background alias generation for import-logged person names that still
  /// have no aliases (recovers mid-job-quit / model-unavailable stragglers on a
  /// re-scan, not just freshly added words). Low priority, never blocks the heart
  /// path; persists in batches so the corrector rebuilds at most ceil(count/25)
  /// times. Cancels and supersedes any prior run via the generation token.
  private func startEnrichment() {
    enrichmentTask?.cancel()
    enrichmentGeneration += 1
    let gen = enrichmentGeneration
    guard let suggester = aliasSuggester, suggester.isAvailable else {
      enrichmentProgress = nil
      enrichmentTask = nil
      return
    }
    let loggedIDs = Set(stateStore.load().importedWordIDs)
    let targetIDs =
      customWords.customWords
      .filter { loggedIDs.contains($0.id) && $0.category == .person && $0.aliases.isEmpty }
      .map(\.id)
    guard !targetIDs.isEmpty else {
      enrichmentProgress = nil
      enrichmentTask = nil
      return
    }
    enrichmentProgress = EnrichmentProgress(done: 0, total: targetIDs.count)
    enrichmentTask = Task(priority: .utility) { [weak self] in
      await self?.runEnrichment(targetIDs: targetIDs, suggester: suggester, generation: gen)
    }
  }

  /// The enrichment loop. Runs on the main actor (the coordinator is
  /// `@MainActor`); each on-device call hops off and resumes here, so all
  /// custom-word reads/writes stay serialized. Honors cancellation before AND
  /// after every await, and re-reads each word after the await (actor
  /// reentrancy) so a word the user removed or edited mid-job is never clobbered.
  private func runEnrichment(
    targetIDs: [UUID], suggester: any AliasSuggesting, generation gen: Int
  ) async {
    var buffer: [GeneratedAliasProposal] = []
    var attempted = 0

    // Proposals, not edited copies of the words (#4086): the save applies them only
    // to a word that is still unchanged, under the file lock.
    func flush() async {
      guard !buffer.isEmpty else { return }
      let batch = buffer
      buffer.removeAll(keepingCapacity: true)
      _ = await customWords.applyGeneratedAliases(batch)
    }

    defer {
      // Only the current generation clears shared state. A superseded task (a
      // newer start replaced it, or a canceller already cleared) must not null
      // the newer/cleared state.
      if gen == enrichmentGeneration {
        enrichmentProgress = nil
        enrichmentTask = nil
      }
    }

    for id in targetIDs {
      if Task.isCancelled { return }
      // Skip a word that vanished or already gained aliases since job start.
      guard
        let current = customWords.customWords.first(where: { $0.id == id }),
        current.aliases.isEmpty
      else {
        attempted += 1
        enrichmentProgress?.done = attempted
        continue
      }
      // The aliases belong to THIS spelling (#4086): the proposal carries it, so a word
      // renamed while the suggester ran does not receive another name's aliases.
      let requested = current.canonical
      let raw = await suggester.suggestAliases(
        for: requested, category: .person, priority: .background)
      if Task.isCancelled { return }  // post-await: never write for a cancelled job
      attempted += 1
      enrichmentProgress?.done = attempted
      // Re-read after the await: the user may have removed or edited the word. The save
      // checks the same thing again under the file lock.
      guard
        let fresh = customWords.customWords.first(where: { $0.id == id }),
        fresh.canonical == requested, fresh.category == .person, fresh.aliases.isEmpty
      else { continue }
      // Drop any generated alias that is itself a common word — an alias enters
      // WordCorrector's unconditional single-alias self-map, so a common-word
      // alias would rewrite ordinary speech.
      let safe = (raw ?? []).filter { !ContactNameShaper.isCommonWord($0) }
      guard !safe.isEmpty else { continue }
      buffer.append(
        GeneratedAliasProposal(id: fresh.id, canonical: requested, aliases: safe))
      if buffer.count >= Self.enrichmentFlushChunk { await flush() }
    }
    await flush()
  }

  /// Stop any running enrichment and clear its UI state. The canceller owns the
  /// clear: the in-task generation guard blocks a superseded task from nulling
  /// state, so on an explicit cancel (no successor task) the progress line would
  /// otherwise stick. Bumping the generation also makes the cancelled task's own
  /// end-of-run clear a no-op (gen mismatch).
  private func cancelEnrichment() {
    enrichmentTask?.cancel()
    enrichmentGeneration += 1
    enrichmentTask = nil
    enrichmentProgress = nil
  }

  /// Test seam: await the current enrichment task to completion (no sleeps).
  /// Returns immediately when no job is running.
  // periphery:ignore - test seam
  package func awaitEnrichmentForTesting() async {
    await enrichmentTask?.value
  }
}
