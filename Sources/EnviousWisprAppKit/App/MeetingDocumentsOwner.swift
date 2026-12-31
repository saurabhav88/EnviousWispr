import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprNoteApps
import EnviousWisprStorage
import Foundation
import Observation

/// The one owner of each meeting's notes and summary in memory (#3972 R46, R53), held by
/// `MeetingCoordinator`. Drafts live here, not in a view, so closing the detail view never
/// loses typing. Every write goes through the coordinator's `MeetingFileWriter`, in order with
/// the meeting's other file operations, and the store refuses a meeting that is gone, being
/// deleted, or newer, so a late write never brings a deleted meeting back.
///
/// **Never over unseen notes.** A draft is saved over the file only once this session read
/// and reconciled it (`loaded`); before that, or after a read failed, the draft is saved by
/// `saveDraftNotes`, which reads and saves in one file operation. **A deletion fences.**
/// `forget` moves the meeting's generation, and every step after an await checks it, so a
/// read or a save that finishes after a deletion never brings the entry back.
///
/// Notes save one debounce interval after the last change; `flush` saves at once and says
/// whether the notes are durable; `flushForQuit` saves inside the quit's shared deadline
/// (best effort). `hasPendingWork` is true from a change until its save was answered, so a
/// relaunch waits for typed notes.
///
/// **Notes v2 (#3147 PR4).** The draft is a `MeetingNotesDocument` of blocks; `notes(_:)` is its
/// Markdown, what the summary, Save, Share and search read. The block editor edits it through
/// `MeetingNotesAccessing` (one edit at a time, over the draft revision it drew); the plain notes
/// box replaces the whole Markdown (`setNotes`), and unchanged lines keep their blocks. Both are
/// the same draft, saved by the same debounce, chain and fences.
@MainActor
@Observable
final class MeetingDocumentsOwner {
  struct Dependencies {
    /// Waits one debounce interval: one second in the app, a gate in tests.
    var debounce: @Sendable () async -> Void = {
      try? await Task.sleep(for: .seconds(1))
    }
    var log: @MainActor (String) -> Void
    /// Runs after a generated summary's store write and before its result is applied here.
    /// Nothing in the app; a test parks it to order a newer edit's save in between.
    var afterGeneratedWrite: @MainActor () async -> Void = {}
    /// Nothing in the app; tests park an edit-save result before it updates the draft.
    var afterEditWrite: @MainActor () async -> Void = {}
    /// Nothing in the app; tests park a documents read's result before it is applied, so a
    /// fact save can finish in between (#4286).
    var afterDocumentsRead: @MainActor () async -> Void = {}
  }

  enum LoadState: Equatable {
    case notLoaded
    case loading
    case loaded
    /// The read failed; the draft is kept and saved only by a read-and-save operation.
    case failed
  }

  /// One meeting's documents as this session knows them.
  struct Entry: Equatable {
    /// The notes as typed (the draft), saved or not. Never without a block, so an empty meeting
    /// still has one block to type into.
    var document = MeetingDocumentsOwner.editable(MeetingNotesDocument(blocks: []))
    /// Counts every change to the draft (an accepted edit, a read that replaced it), so an edit
    /// made over an older draft is refused.
    var revision = 0
    var summary: String?
    /// The manifest as last read or written.
    var manifest = MeetingDocumentsManifest()
    /// Changes typed since the notes were last read or saved.
    var unsavedEdits = 0
    /// Changes typed into the summary since it was last read or saved.
    var unsavedSummaryEdits = 0
    /// Counts every summary change the user typed this session, never reset: a generated
    /// result started before the newest typing never replaces it, saved or not.
    var summaryEditRevision = 0
    var load = LoadState.notLoaded
    /// A notes save failed; stays true until the current draft is fully saved (#4075 G3).
    var notesSaveFailed = false
    /// A summary-edit save failed; stays true until the current draft is fully saved (#4075 G3).
    var summarySaveFailed = false
    /// The meeting's saved facts (#4286), as last read or written; nil when none were read.
    var context: MeetingContext?
    /// #5652: facts were captured, and not all of them can be read. A meeting without a facts
    /// file has none, which is known.
    var hasUnknownFacts = false
    /// #3147 PR4A (D5): the summary's reference document as last read or written; nil when
    /// there is none or it cannot be read. Never trusted alone: the reference validator checks
    /// it against the summary shown.
    var summaryReferences: MeetingSummaryDocument?
    /// #5747: baseline hash for a pending checkbox-only edit; cleared on any regular text edit.
    var pendingCheckboxBaselineSHA256: String?
    /// #5747: authoritative per-template cache when present on disk.
    var summaryTemplateCache: MeetingSummaryTemplateCache?
    /// #5747: originating template key for unsaved summary edits; cleared when saved/switched.
    var pendingSummaryTemplateKey: String?
  }

  /// What `ensureNotesDurable` found.
  enum Durability: Equatable {
    /// No notes, in the draft or on disk.
    case none
    /// Notes exist and are saved.
    case saved
    /// Notes exist, and the newest of them could not be saved.
    case failed
    /// The notes file could not be read and nothing was typed: notes may exist on disk.
    case unknown
  }

  private(set) var entries: [UUID: Entry] = [:]
  /// #5652: the mail domains of the user's own invitations, over all meetings read so far.
  /// Changes only when the set does, so typing a note redraws nothing that shows it.
  private(set) var ownDomains: Set<String> = []
  private let writer: MeetingFileWriter
  private let deps: Dependencies
  private var generations: [UUID: Int] = [:]
  /// Meetings deleted this session: nothing creates an entry for them again (ids are never
  /// reused), so a Stop or a late caller after the deletion does nothing.
  private var forgotten: Set<UUID> = []
  /// Fences `fenceEmptyForRemoval` set and `reopen` may still undo, by token. A deletion
  /// (`forget`) removes the token, so a late `reopen` never undoes it (Codex C7 r3).
  private var temporaryFences: [UUID: UUID] = [:]
  private var debounceTasks: [UUID: Task<Void, Never>] = [:]
  private var summaryDebounceTasks: [UUID: Task<Void, Never>] = [:]
  private var loadTasks: [UUID: Task<Void, Never>] = [:]
  /// Reads and saves on their way, per meeting.
  private var operations: [UUID: Int] = [:]
  /// Each meeting's saves run one after another, each reading the entry fresh.
  private var saveChains: [UUID: Task<Void, Never>] = [:]

  init(writer: MeetingFileWriter, dependencies: Dependencies) {
    self.writer = writer
    self.deps = dependencies
  }

  // MARK: - Reads

  /// The notes as Markdown (the draft's projection).
  func notes(_ meetingID: UUID) -> String { entries[meetingID]?.document.markdown ?? "" }

  /// A draft with at least one block: an empty one gets a single empty text block.
  nonisolated static func editable(_ document: MeetingNotesDocument) -> MeetingNotesDocument {
    guard document.blocks.isEmpty else { return document }
    return MeetingNotesDocument(version: document.version, blocks: [MeetingNoteBlock(text: "")])
  }
  func summary(_ meetingID: UUID) -> String? { entries[meetingID]?.summary }
  /// #3147 PR4A (D5): the saved reference document, unchecked (see `Entry.summaryReferences`).
  func summaryReferences(_ meetingID: UUID) -> MeetingSummaryDocument? {
    entries[meetingID]?.summaryReferences
  }
  func summaryTemplateCache(_ meetingID: UUID) -> MeetingSummaryTemplateCache? {
    entries[meetingID]?.summaryTemplateCache
  }
  func activeSummaryTemplateKey(_ meetingID: UUID) -> String {
    entries[meetingID]?.pendingSummaryTemplateKey
      ?? entries[meetingID]?.summaryTemplateCache?.activeTemplateKey
      ?? entries[meetingID]?.manifest.summary?.inputs?.templateKey
      ?? MeetingSummaryTemplateBuiltIn.auto.rawValue
  }
  func manifest(_ meetingID: UUID) -> MeetingDocumentsManifest? { entries[meetingID]?.manifest }
  func loadState(_ meetingID: UUID) -> LoadState { entries[meetingID]?.load ?? .notLoaded }

  /// The meeting's saved facts as this session holds them (#4286); nil when none were read yet,
  /// the file is absent or unreadable, or the meeting was deleted. Never starts a read.
  func context(_ meetingID: UUID) -> MeetingContext? {
    guard !forgotten.contains(meetingID) else { return nil }
    return entries[meetingID]?.context
  }

  /// #5652: some of the meeting's saved facts cannot be read, so `context` does not say who was
  /// invited. Asked once the documents are loaded.
  func hasUnknownFacts(_ meetingID: UUID) -> Bool {
    entries[meetingID]?.hasUnknownFacts ?? false
  }

  /// Takes the facts that a read or a save found.
  private func adopt(_ found: MeetingStore.MeetingContextLoad, into entry: inout Entry) {
    switch found {
    case .loaded(let context):
      entry.context = context
      // Stays set after a failed save: the file does not have those facts.
      if context.formatVersion > MeetingContext.currentFormatVersion {
        entry.hasUnknownFacts = true
      }
      let own = MeetingParticipants.resolve(attendees: context.attendees)
        .filter(\.isSelf).compactMap { ClientMatch.Invitee($0).domain }
      if !ownDomains.isSuperset(of: own) { ownDomains.formUnion(own) }
    case .absent: break
    case .unreadable: entry.hasUnknownFacts = true
    }
  }

  /// What History search matches a meeting's people by (`MeetingContext.searchTerms`), from the
  /// held facts only. Empty before the facts are read and for a deleted meeting.
  func invitedSearchTerms(_ meetingID: UUID) -> [String] {
    context(meetingID)?.searchTerms ?? []
  }

  /// Whether the notes box may take typing: only once the saved notes are read and shown, so
  /// nobody types into an apparently empty box over notes not yet on screen (Codex C8 r1).
  func canEdit(_ meetingID: UUID) -> Bool { entries[meetingID]?.load == .loaded }

  var historyDrafts: [UUID: String] {
    entries.compactMapValues { entry in
      entry.unsavedEdits > 0 ? entry.document.markdown : nil
    }
  }

  /// Notes typed and not yet saved.
  func hasUnsavedNotes(_ meetingID: UUID) -> Bool { (entries[meetingID]?.unsavedEdits ?? 0) > 0 }

  /// Typed notes or summary edits are not yet saved, or a save is on its way: a relaunch must
  /// wait. A draft whose save failed keeps it waiting until a save succeeds (Codex C7 r2); a
  /// draft typed before its first read counts from the keystroke. A plain read with nothing
  /// typed (the launch read for notes search) does not hold a relaunch: losing it loses nothing.
  var hasPendingWork: Bool {
    entries.values.contains { $0.unsavedEdits > 0 || $0.unsavedSummaryEdits > 0 }
      || !debounceTasks.isEmpty || !summaryDebounceTasks.isEmpty
      || !saveChains.isEmpty || operations.values.contains { $0 > 0 }
  }

  /// Summary edits typed and not yet saved.
  func hasUnsavedSummary(_ meetingID: UUID) -> Bool {
    (entries[meetingID]?.unsavedSummaryEdits ?? 0) > 0
  }

  /// A notes save failed and the current draft is not yet fully saved (#4075 G3).
  func notesSaveFailed(_ meetingID: UUID) -> Bool { entries[meetingID]?.notesSaveFailed ?? false }

  /// A summary-edit save failed and the current draft is not yet fully saved (#4075 G3).
  func summarySaveFailed(_ meetingID: UUID) -> Bool {
    entries[meetingID]?.summarySaveFailed ?? false
  }

  private func generation(_ meetingID: UUID) -> Int { generations[meetingID] ?? 0 }

  /// The meeting was deleted this session.
  func isForgotten(_ meetingID: UUID) -> Bool { forgotten.contains(meetingID) }

  // MARK: - Load

  /// Reads and reconciles the meeting's documents once per session; true when loaded. A draft
  /// typed before the read finished wins over the file and is saved after it.
  @discardableResult
  func load(_ meetingID: UUID) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    switch entries[meetingID]?.load ?? .notLoaded {
    case .loaded: return true
    case .loading:
      await loadTasks[meetingID]?.value
      return entries[meetingID]?.load == .loaded
    case .notLoaded, .failed:
      break
    }
    let gen = generation(meetingID)
    entries[meetingID, default: Entry()].load = .loading
    let task = Task { await readFromDisk(meetingID, generation: gen) }
    loadTasks[meetingID] = task
    await task.value
    if generation(meetingID) == gen { loadTasks[meetingID] = nil }
    return entries[meetingID]?.load == .loaded
  }

  private func readFromDisk(_ meetingID: UUID, generation gen: Int) async {
    // #4286: the facts are read in the same file operation; an absent or unreadable
    // `context.json` never fails the documents.
    let read = await perform(meetingID, counted: false) {
      store -> (
        Result<MeetingStore.LoadedDocuments, any Error>, MeetingStore.MeetingContextLoad,
        Data?, MeetingSummaryTemplateCache?
      ) in
      let context = store.loadContext(meeting: meetingID)
      let docResult = Result { try store.loadDocuments(meeting: meetingID) }
      let references = (try? store.loadSummaryReferences(meeting: meetingID)) ?? nil
      let templateCache = (try? store.loadSummaryTemplateCache(meeting: meetingID)) ?? nil
      return (docResult, context, references, templateCache)
    }
    await deps.afterDocumentsRead()
    guard generation(meetingID) == gen, var entry = entries[meetingID] else { return }
    let result: Result<MeetingStore.LoadedDocuments, any Error>
    var loadedRefs: MeetingSummaryDocument? = nil
    var loadedCache: MeetingSummaryTemplateCache? = nil
    switch read {
    case .failure(let error):
      result = .failure(error)
    case .success(let (documents, context, references, templateCache)):
      result = documents
      loadedRefs = references.flatMap(MeetingSummaryReferences.decode)
      loadedCache = templateCache
      // A fact save that finished while this read was on its way already holds the newest
      // saved facts (it rereads the file after appending): never replace them with this read.
      if entry.context == nil { adopt(context, into: &entry) }
    }
    switch result {
    case .failure(let error):
      deps.log("meeting documents unreadable error=\(type(of: error))")
      entry.load = .failed
      entries[meetingID] = entry
    case .success(let loaded):
      entry.summaryReferences = loadedRefs
      entry.summaryTemplateCache = loadedCache
      entry.manifest = loaded.manifest
      if entry.unsavedSummaryEdits == 0 { entry.summary = loaded.summary }
      if entry.unsavedEdits == 0 {
        entry.document = Self.editable(loaded.notesDocument)
        entry.revision += 1
      }
      entry.load = .loaded
      entries[meetingID] = entry
      if entry.unsavedEdits > 0 { scheduleSave(meetingID) }
    }
  }

  // MARK: - Notes

  /// The user's typing in the plain notes box, the whole Markdown at once. Lines that did not
  /// change keep their blocks; a new block starts at `atMs`, the meeting time, when known.
  /// Saved one debounce interval after the last change.
  func setNotes(_ meetingID: UUID, _ text: String, atMs: Int? = nil) {
    guard !forgotten.contains(meetingID) else { return }
    var entry = entries[meetingID] ?? Entry()
    guard !MeetingDocumentHash.sameBytes(entry.document.markdown, text) else { return }
    entry.document = Self.editable(entry.document.replacingMarkdown(text, atMs: atMs))
    accept(&entry, meetingID)
  }

  /// Records an accepted change to the draft and schedules its save.
  private func accept(_ entry: inout Entry, _ meetingID: UUID) {
    entry.revision += 1
    entry.unsavedEdits += 1
    entries[meetingID] = entry
    switch entry.load {
    case .loaded, .failed:
      scheduleSave(meetingID)
    case .notLoaded:
      // The file is read first; the read schedules the save.
      Task { await load(meetingID) }
    case .loading:
      break
    }
  }

  private func scheduleSave(_ meetingID: UUID) {
    debounce(meetingID, in: \.debounceTasks) { owner in await owner.saveNotes(meetingID) }
  }

  /// Runs `save` one debounce interval after the last call for this meeting, replacing any
  /// wait still pending in `tasks`; nothing runs once the meeting's generation moved on (it
  /// was forgotten or reloaded). Notes and the summary each keep their own task table.
  private func debounce(
    _ meetingID: UUID,
    in tasks: ReferenceWritableKeyPath<MeetingDocumentsOwner, [UUID: Task<Void, Never>]>,
    then save: @escaping @MainActor (MeetingDocumentsOwner) async -> Void
  ) {
    self[keyPath: tasks][meetingID]?.cancel()
    let debounce = deps.debounce
    let gen = generation(meetingID)
    self[keyPath: tasks][meetingID] = Task { [weak self] in
      await debounce()
      guard let self, !Task.isCancelled, self.generation(meetingID) == gen else { return }
      self[keyPath: tasks][meetingID] = nil
      await save(self)
    }
  }

  /// Queues `save` behind the meeting's previous save (notes or summary), and waits for it.
  private func enqueueSave(
    _ meetingID: UUID, _ save: @escaping @MainActor (MeetingDocumentsOwner) async -> Void
  ) async {
    let previous = saveChains[meetingID]
    let task = Task { [weak self] in
      await previous?.value
      guard let self else { return }
      await save(self)
    }
    saveChains[meetingID] = task
    await task.value
    if saveChains[meetingID] == task { saveChains[meetingID] = nil }
  }

  /// Saves the notes now (Stop, leaving the detail view). True when the notes are durable.
  @discardableResult
  func flush(_ meetingID: UUID) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    debounceTasks.removeValue(forKey: meetingID)?.cancel()
    // A meeting this session never touched is `notLoaded` too: its file is read first. A read
    // that failed with nothing typed is tried again (Try again on unreadable notes).
    let state = entries[meetingID]?.load ?? .notLoaded
    if state == .notLoaded || state == .loading || (state == .failed && !hasUnsavedNotes(meetingID)) {
      await load(meetingID)
      // A draft typed before the read is still unsaved; the read scheduled a debounced save.
      debounceTasks.removeValue(forKey: meetingID)?.cancel()
    }
    await saveNotes(meetingID)
    return !hasUnsavedNotes(meetingID)
  }

  /// Notes the meeting has, made durable first (#3972 R53, Codex C7 r1): the notes-only state
  /// is published only for notes that are saved.
  func ensureNotesDurable(_ meetingID: UUID) async -> Durability {
    guard !forgotten.contains(meetingID) else { return .unknown }
    let durable = await flush(meetingID)
    guard let entry = entries[meetingID] else { return .unknown }
    // A failed save comes first: `.none` means confirmed, saved emptiness (Codex C7 r3), so an
    // emptied draft that could not be saved is `.failed`, never `.none`.
    guard durable else { return .failed }
    if entry.document.markdown.isEmpty {
      return entry.load == .loaded ? .none : .unknown
    }
    return .saved
  }

  /// The notes revision a save of `entry`'s draft writes: `edits` after the saved one, or the
  /// saved one when the draft's Markdown is what was saved (a kind toggled back, an Undo, a
  /// restore): a summary reads only the Markdown, so it stays current.
  private static func revision(after entry: Entry, edits: Int) -> Int {
    let saved = entry.manifest.notes
    let markdown = entry.document.markdown
    let unchanged =
      saved.map { $0.sha256 == MeetingDocumentHash.sha256(markdown) } ?? markdown.isEmpty
    return (saved?.revision ?? 0) + (unchanged ? 0 : edits)
  }

  /// Queues one save behind the meeting's previous one, and waits for it.
  private func saveNotes(_ meetingID: UUID) async {
    await enqueueSave(meetingID) { owner in await owner.saveOnce(meetingID) }
  }

  private func saveOnce(_ meetingID: UUID) async {
    guard let entry = entries[meetingID], entry.unsavedEdits > 0 else { return }
    let document = entry.document
    let edits = entry.unsavedEdits
    let gen = generation(meetingID)
    /// The manifest the save wrote, and the documents as read when the save read them first.
    let result:
      Result<
        (MeetingDocumentsManifest, MeetingStore.LoadedDocuments?, Data?, MeetingSummaryTemplateCache?),
        Error
      >
    switch entry.load {
    case .loaded:
      let revision = Self.revision(after: entry, edits: edits)
      result = await perform(meetingID) {
        (try $0.saveNotes(document, revision: revision, meeting: meetingID), nil, nil, nil)
      }
    case .failed, .notLoaded:
      result = await perform(meetingID) {
        let saved = try $0.saveDraftNotes(document, edits: edits, meeting: meetingID)
        let refs = (try? $0.loadSummaryReferences(meeting: meetingID)) ?? nil
        let cache = (try? $0.loadSummaryTemplateCache(meeting: meetingID)) ?? nil
        return (saved.manifest, saved, refs, cache)
      }
    case .loading:
      return
    }
    await deps.afterEditWrite()
    guard generation(meetingID) == gen, var current = entries[meetingID] else { return }
    switch result {
    case .failure(let error):
      deps.log("meeting notes save failed error=\(type(of: error))")
      current.notesSaveFailed = true
      entries[meetingID] = current
    case .success(let (manifest, read, refs, cache)):
      if let read {
        // The save read the documents: the entry is now fully loaded from that read.
        current.manifest = manifest
        current.summaryReferences = refs.flatMap(MeetingSummaryReferences.decode)
        current.summaryTemplateCache = cache
        if current.unsavedSummaryEdits == 0 { current.summary = read.summary }
        current.load = .loaded
      } else {
        current.manifest.notes = manifest.notes
      }
      // Typing during the save stays unsaved.
      current.unsavedEdits = max(0, current.unsavedEdits - edits)
      current.notesSaveFailed =
        current.notesSaveFailed && current.unsavedEdits > 0
      entries[meetingID] = current
    }
  }

  // MARK: - Summary

  /// The user's edit of the summary (#3972 R46): the summary becomes the user's own text, which
  /// a generated one never replaces without the user's confirmation. Saved one debounce interval
  /// after the last change, only once this session read the documents (`canEdit`).
  func setSummary(_ meetingID: UUID, _ text: String) {
    guard !forgotten.contains(meetingID), var entry = entries[meetingID], entry.load == .loaded,
      entry.summary != text
    else { return }
    if entry.pendingSummaryTemplateKey == nil {
      entry.pendingSummaryTemplateKey =
        entry.summaryTemplateCache?.activeTemplateKey
        ?? entry.manifest.summary?.inputs?.templateKey
        ?? MeetingSummaryTemplateBuiltIn.auto.rawValue
    }
    entry.summary = text
    entry.pendingCheckboxBaselineSHA256 = nil
    entry.unsavedSummaryEdits += 1
    entry.summaryEditRevision += 1
    entries[meetingID] = entry
    debounce(meetingID, in: \.summaryDebounceTasks) { owner in
      await owner.saveSummaryEdit(meetingID)
    }
  }

  /// Saves the summary edit now (leaving the detail view, before Write again). True when
  /// nothing typed into the summary is left unsaved.
  @discardableResult
  func flushSummary(_ meetingID: UUID) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    summaryDebounceTasks.removeValue(forKey: meetingID)?.cancel()
    await saveSummaryEdit(meetingID)
    return !hasUnsavedSummary(meetingID)
  }

  /// #5652: saves the notes and the summary edit, also what the user types while a save runs.
  /// False when a save failed.
  func flushTyping(_ meetingID: UUID) async -> Bool {
    for _ in 0..<10 {
      let notesSaved = await flush(meetingID)
      let summarySaved = await flushSummary(meetingID)
      if notesSaved, summarySaved { return true }
      if notesSaveFailed(meetingID) || summarySaveFailed(meetingID) { break }
    }
    return false
  }

  /// Queues one summary save behind the meeting's previous save (notes or summary), and waits.
  private func saveSummaryEdit(_ meetingID: UUID) async {
    await enqueueSave(meetingID) { owner in await owner.saveSummaryOnce(meetingID) }
  }

  private func saveSummaryOnce(_ meetingID: UUID) async {
    guard let entry = entries[meetingID], entry.unsavedSummaryEdits > 0,
      let text = entry.summary
    else { return }
    let edits = entry.unsavedSummaryEdits
    // The inputs stay: an edited generated summary still shows out of date when the meeting
    // changed (R60). The provenance is the edited text's own, even if a newer generation
    // reached disk before this edit (#4044).
    let inputs = entry.manifest.summary?.inputs
    let writtenInParts = entry.manifest.summary?.writtenInParts
    let summaryWriter = entry.manifest.summary?.writer
    let baselineSHA = entry.pendingCheckboxBaselineSHA256
    let savedTemplateKey =
      entry.pendingSummaryTemplateKey ?? entry.summaryTemplateCache?.activeTemplateKey
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      store -> (MeetingDocumentsManifest, MeetingSummaryTemplateCache?) in
      if let key = savedTemplateKey,
        let committed = try store.saveEditedTemplateSummary(
          text, templateKey: key, checkboxesBaselineSHA256: baselineSHA,
          provenance: (inputs: inputs, writtenInParts: writtenInParts, writer: summaryWriter),
          meeting: meetingID)
      {
        return (committed.manifest, committed.cache)
      }
      let manifest = try store.saveSummary(
        text, origin: .userEdited, inputs: inputs, writtenInParts: writtenInParts,
        writer: summaryWriter, checkboxesBaselineSHA256: baselineSHA, meeting: meetingID)
      return (manifest, nil)
    }
    await deps.afterEditWrite()
    guard generation(meetingID) == gen, var current = entries[meetingID] else { return }
    switch result {
    case .failure(let error):
      deps.log("meeting summary edit save failed error=\(type(of: error))")
      current.summarySaveFailed = true
      entries[meetingID] = current
    case .success(let (manifest, committedCache)):
      current.manifest.summary = manifest.summary
      current.manifest.summaryPending = manifest.summaryPending
      current.manifest.summaryMissed = manifest.summaryMissed
      current.manifest.summaryNoticeDismissed = manifest.summaryNoticeDismissed
      current.unsavedSummaryEdits = max(0, current.unsavedSummaryEdits - edits)
      if let committedCache {
        current.summaryTemplateCache = committedCache
        if current.unsavedSummaryEdits == 0 {
          current.summaryReferences = committedCache.activeEntry?.references
        }
      }
      if current.unsavedSummaryEdits == 0 {
        current.pendingCheckboxBaselineSHA256 = nil
        current.pendingSummaryTemplateKey = nil
      }
      current.summarySaveFailed =
        current.summarySaveFailed && current.unsavedSummaryEdits > 0
      entries[meetingID] = current
    }
  }

  /// #5747: toggles one task checkbox by its exact 0-based raw line index in `summary.md`
  /// and routes the change immediately through the existing summary draft save path so
  /// failure keeps the toggled draft and baseline pending for Try again and quit retry.
  @discardableResult
  func toggleSummaryCheckbox(_ meetingID: UUID, lineIndex: Int) async -> Bool {
    guard !forgotten.contains(meetingID), var entry = entries[meetingID],
      entry.load == .loaded, let current = entry.summary,
      let nextText = MeetingSummaryCheckboxes.toggle(in: current, lineIndex: lineIndex)
    else { return false }
    let baselineSHA: String?
    if let pending = entry.pendingCheckboxBaselineSHA256 {
      baselineSHA = pending
    } else if entry.unsavedSummaryEdits == 0,
      let saved = entry.manifest.summary, saved.origin == .generated,
      let refs = entry.summaryReferences,
      MeetingDocumentHash.sameBytes(saved.sha256, refs.renderedMarkdownSHA256)
    {
      baselineSHA = MeetingDocumentHash.sha256(
        MeetingSummaryCheckboxes.normalizingTaskMarkers(current))
    } else if entry.unsavedSummaryEdits == 0,
      let existingBaseline = entry.manifest.summary?.checkboxesBaselineSHA256
    {
      baselineSHA = existingBaseline
    } else {
      baselineSHA = nil
    }
    if entry.pendingSummaryTemplateKey == nil {
      entry.pendingSummaryTemplateKey =
        entry.summaryTemplateCache?.activeTemplateKey
        ?? entry.manifest.summary?.inputs?.templateKey
        ?? MeetingSummaryTemplateBuiltIn.auto.rawValue
    }
    entry.summary = nextText
    entry.pendingCheckboxBaselineSHA256 = baselineSHA
    entry.summaryEditRevision += 1
    entry.unsavedSummaryEdits += 1
    entries[meetingID] = entry
    return await flushSummary(meetingID)
  }

  /// #5747: atomically switches to an already-cached summary template version.
  @discardableResult
  func switchSummaryTemplate(_ meetingID: UUID, to templateKey: String) async -> Bool {
    guard !forgotten.contains(meetingID), let entry = entries[meetingID], entry.load == .loaded,
      entry.summaryTemplateCache?.entries[templateKey] != nil
    else { return false }
    if hasUnsavedSummary(meetingID) {
      guard await flushSummary(meetingID) else { return false }
    }
    let editRevision = entries[meetingID]?.summaryEditRevision ?? 0
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      try $0.switchSummaryTemplate(to: templateKey, meeting: meetingID)
    }
    await deps.afterGeneratedWrite()
    guard generation(meetingID) == gen, var updated = entries[meetingID] else { return false }
    switch result {
    case .failure(let error):
      deps.log("meeting summary template switch failed error=\(type(of: error))")
      return false
    case .success(let committed):
      guard let committed, let active = committed.cache.activeEntry else { return false }
      updated.summaryTemplateCache = committed.cache
      if updated.summaryEditRevision == editRevision {
        updated.summary = active.markdown
        updated.summaryReferences = active.references
        updated.manifest.summary = committed.manifest.summary
        updated.manifest.summaryNoticeDismissed = committed.manifest.summaryNoticeDismissed
        updated.summaryEditRevision += 1
        updated.pendingCheckboxBaselineSHA256 = nil
        updated.pendingSummaryTemplateKey = nil
        updated.summarySaveFailed = false
      }
      entries[meetingID] = updated
      return true
    }
  }

  /// #5747: commits a generated template summary atomically via `MeetingStore` so disk edits
  /// and user-edit approval are reconciled in one place before adopting the committed cache.
  @discardableResult
  func saveTemplateSummary(
    _ meetingID: UUID, templateKey: String, templateName: String, templateFingerprint: String?,
    text: String, inputs: SummaryInputs, writtenInParts: Bool,
    writer: MeetingDocumentsManifest.Writer, references: MeetingSummaryDocument?,
    approvedUserEdit: String? = nil,
    publication: MeetingStore.SummaryPublication = .automatic,
    subtitle: String? = nil
  ) async -> MeetingStore.TemplateSaveResult? {
    guard !forgotten.contains(meetingID), let entry = entries[meetingID], entry.load == .loaded
    else { return nil }
    if hasUnsavedSummary(meetingID) {
      if case .replacing = publication { return .baseChanged }
      guard await flushSummary(meetingID) else { return nil }
    }
    let savedSubtitle = writer == .excerpts ? nil : subtitle
    let newEntry = MeetingSummaryTemplateCache.CachedSummary(
      templateKey: templateKey, templateName: templateName,
      templateFingerprint: templateFingerprint, markdown: text, origin: .generated,
      inputs: inputs, writtenInParts: writtenInParts, writer: writer,
      checkboxesBaselineSHA256: nil, references: references, subtitle: savedSubtitle,
      updatedAt: Date())
    let editRevision = entries[meetingID]?.summaryEditRevision ?? 0
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      try $0.saveTemplateSummaryEntry(
        newEntry, approvedUserEdit: approvedUserEdit, meeting: meetingID, publication: publication)
    }
    await deps.afterGeneratedWrite()
    guard generation(meetingID) == gen, var updated = entries[meetingID] else { return nil }
    switch result {
    case .failure(let error):
      deps.log("meeting summary template save failed error=\(type(of: error))")
      return nil
    case .success(let outcome):
      if case .saved(let committed) = outcome, let active = committed.cache.activeEntry {
        updated.summaryTemplateCache = committed.cache
        updated.manifest.summaryPending = committed.manifest.summaryPending
        updated.manifest.summaryMissed = committed.manifest.summaryMissed
        if updated.summaryEditRevision == editRevision {
          updated.summary = active.markdown
          updated.summaryReferences = active.references
          updated.manifest.summary = committed.manifest.summary
          updated.manifest.summaryNoticeDismissed = committed.manifest.summaryNoticeDismissed
          updated.summaryEditRevision += 1
          updated.pendingCheckboxBaselineSHA256 = nil
          updated.pendingSummaryTemplateKey = nil
          updated.summarySaveFailed = false
        }
        entries[meetingID] = updated
      }
      return outcome
    }
  }

  /// Saves a generated summary through the store's checked write (#3972 R46): never over the
  /// user's own summary unless it is exactly the text the user approved replacing
  /// (`approvedUserEdit`, its SHA-256), never from older notes, and it ends the owed mark. Nil
  /// when the meeting was deleted or the write failed.
  func publishGeneratedSummary(
    _ meetingID: UUID, text: String, inputs: SummaryInputs, writtenInParts: Bool,
    writer: MeetingDocumentsManifest.Writer, approvedUserEdit: String?,
    publication: MeetingStore.SummaryPublication = .automatic,
    subtitle: String? = nil
  ) async -> MeetingStore.GeneratedSummarySave? {
    guard !forgotten.contains(meetingID) else { return nil }
    // Typing in the summary not yet saved is saved first: it is the user's text, so the
    // checked write below keeps it.
    // If that save fails, nothing is published: the typing stays the newest text.
    if hasUnsavedSummary(meetingID) {
      if case .replacing = publication, let manifest = manifest(meetingID) {
        return .baseChanged(manifest)
      }
      guard await flushSummary(meetingID) else { return nil }
    }
    // The typing this result may follow; anything typed after this is newer than it.
    let editRevision = entries[meetingID]?.summaryEditRevision ?? 0
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      let outcome = try $0.saveGeneratedSummary(
        text, inputs: inputs, writtenInParts: writtenInParts, writer: writer,
        approvedUserEdit: approvedUserEdit, meeting: meetingID, publication: publication,
        subtitle: writer == .excerpts ? nil : subtitle)
      let committedCache = try? $0.loadSummaryTemplateCache(meeting: meetingID)
      return (outcome, committedCache)
    }
    await deps.afterGeneratedWrite()
    guard generation(meetingID) == gen else { return nil }
    switch result {
    case .failure(let error):
      deps.log("meeting summary save failed error=\(type(of: error))")
      return nil
    case .success(let (outcome, committedCache)):
      if var entry = entries[meetingID], entry.load == .loaded {
        switch outcome {
        case .saved(let manifest):
          // Typing newer than this result (typed after it started, saved or not) keeps both
          // its text and its summary metadata: its own save writes, or already wrote, it over
          // the generated text as the user's, and that save sets the metadata. This matters
          // when the generated write lands first and its result is applied only after the
          // newer edit's save (Codex C13b-1 r3).
          if entry.summaryEditRevision == editRevision {
            entry.manifest.summary = manifest.summary
            entry.manifest.summaryNoticeDismissed = manifest.summaryNoticeDismissed
            entry.summary = text
            entry.pendingSummaryTemplateKey = nil
            if let committedCache {
              entry.summaryTemplateCache = committedCache
              entry.summaryReferences = committedCache.activeEntry?.references
            }
          }
          entry.manifest.summaryPending = manifest.summaryPending
          entry.manifest.summaryMissed = manifest.summaryMissed
        case .userEditKept(let manifest), .notesChanged(let manifest), .baseChanged(let manifest):
          entry.manifest.summaryPending = manifest.summaryPending
          entry.manifest.summaryMissed = manifest.summaryMissed
        }
        entries[meetingID] = entry
      }
      return outcome
    }
  }

  /// #3147 PR4A (D5): saves the reference document of the generated summary just saved, or
  /// removes an older one (nil). False when the meeting was deleted or the write failed: the
  /// summary stays readable with no links.
  func saveSummaryReferences(
    _ meetingID: UUID, _ document: MeetingSummaryDocument?,
    expectedSummarySHA256: String? = nil
  ) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    let data: Data?
    if let document {
      guard let encoded = try? MeetingSummaryReferences.encode(document) else { return false }
      data = encoded
    } else {
      data = nil
    }
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      try $0.saveSummaryReferences(
        data, expectedSummarySHA256: expectedSummarySHA256, meeting: meetingID)
      return try? $0.loadSummaryTemplateCache(meeting: meetingID)
    }
    guard generation(meetingID) == gen else { return false }
    switch result {
    case .failure(let error):
      deps.log("meeting summary references save failed error=\(type(of: error))")
      return false
    case .success(let committedCache):
      if var entry = entries[meetingID] {
        if let committedCache {
          entry.summaryTemplateCache = committedCache
          entry.summaryReferences = committedCache.activeEntry?.references
        } else if let expected = expectedSummarySHA256 {
          if let current = entry.summary,
            MeetingDocumentHash.sameBytes(MeetingDocumentHash.sha256(current), expected)
          {
            entry.summaryReferences = document
          }
        } else {
          entry.summaryReferences = document
        }
        entries[meetingID] = entry
      }
      return true
    }
  }

  /// Marks a summary as owed or no longer owed (#3972 R50). `missed`: it ended without one
  /// (#5652). False when the meeting was deleted or the write failed.
  @discardableResult
  func setSummaryPending(_ meetingID: UUID, _ pending: Bool, missed: Bool = false) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      try $0.setSummaryPending(pending, missed: missed, meeting: meetingID)
    }
    guard generation(meetingID) == gen else { return false }
    switch result {
    case .failure(let error):
      deps.log("meeting summary mark failed error=\(type(of: error))")
      return false
    case .success(let manifest):
      if var entry = entries[meetingID], entry.load == .loaded {
        entry.manifest.summaryPending = manifest.summaryPending
        entry.manifest.summaryMissed = manifest.summaryMissed
        entries[meetingID] = entry
      }
      return true
    }
  }

  /// #4611: hides the out-of-date notice for the meeting as it is now (`current`, its summary
  /// inputs now); a newer change shows it again. Saved in the meeting's own `documents.json`,
  /// so it lasts across relaunch. False when the meeting was deleted or the write failed.
  @discardableResult
  func dismissSummaryNotice(_ meetingID: UUID, for current: SummaryInputs) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    let gen = generation(meetingID)
    let result = await perform(meetingID) {
      try $0.setSummaryNoticeDismissed(current, meeting: meetingID)
    }
    guard generation(meetingID) == gen else { return false }
    switch result {
    case .failure(let error):
      deps.log("meeting summary notice dismiss failed error=\(type(of: error))")
      return false
    case .success(let manifest):
      if var entry = entries[meetingID], entry.load == .loaded {
        entry.manifest.summaryNoticeDismissed = manifest.summaryNoticeDismissed
        entries[meetingID] = entry
      }
      return true
    }
  }

  /// The quit path: every unsaved draft is written behind the queued file work, no later than
  /// `deadline`. Best effort within that deadline; a write still running finishes on its own.
  func flushForQuit(deadline: DispatchTime) {
    for task in debounceTasks.values { task.cancel() }
    debounceTasks.removeAll()
    for task in summaryDebounceTasks.values { task.cancel() }
    summaryDebounceTasks.removeAll()
    for (meetingID, entry) in entries where entry.unsavedSummaryEdits > 0 {
      guard let text = entry.summary else { continue }
      let inputs = entry.manifest.summary?.inputs
      let writtenInParts = entry.manifest.summary?.writtenInParts
      let summaryWriter = entry.manifest.summary?.writer
      let baselineSHA = entry.pendingCheckboxBaselineSHA256
      let savedTemplateKey =
        entry.pendingSummaryTemplateKey ?? entry.summaryTemplateCache?.activeTemplateKey
      let outcome = writer.runBounded(
        until: deadline,
        {
          if let key = savedTemplateKey,
            (try $0.saveEditedTemplateSummary(
              text, templateKey: key, checkboxesBaselineSHA256: baselineSHA,
              provenance: (inputs: inputs, writtenInParts: writtenInParts, writer: summaryWriter),
              meeting: meetingID))
              != nil
          {
            return
          }
          _ = try $0.saveSummary(
            text, origin: .userEdited, inputs: inputs, writtenInParts: writtenInParts,
            writer: summaryWriter, checkboxesBaselineSHA256: baselineSHA,
            meeting: meetingID)
        },
        late: { _ in })
      if case .finished(.failure(let error)) = outcome {
        deps.log("meeting summary quit save failed error=\(type(of: error))")
      }
    }
    for (meetingID, entry) in entries where entry.unsavedEdits > 0 {
      let document = entry.document
      let edits = entry.unsavedEdits
      let loaded = entry.load == .loaded
      let revision = Self.revision(after: entry, edits: edits)
      let outcome = writer.runBounded(
        until: deadline,
        {
          if loaded {
            _ = try $0.saveNotes(document, revision: revision, meeting: meetingID)
          } else {
            _ = try $0.saveDraftNotes(document, edits: edits, meeting: meetingID)
          }
        },
        late: { _ in })
      if case .finished(.failure(let error)) = outcome {
        deps.log("meeting notes quit save failed error=\(type(of: error))")
      }
    }
  }

  /// For removing a meeting that recorded nothing (failed Start): true only when its notes are
  /// read, empty, unchanged and nothing is on its way, and then, in the same main-actor step,
  /// no further edit is accepted (Codex C7 r2). False means notes may exist: keep the folder.
  /// The returned token lets `reopen` undo this fence, and only this one, if the removal fails.
  func fenceEmptyForRemoval(_ meetingID: UUID) -> UUID? {
    guard let entry = entries[meetingID], entry.load == .loaded, entry.document.markdown.isEmpty,
      entry.unsavedEdits == 0, debounceTasks[meetingID] == nil, loadTasks[meetingID] == nil,
      saveChains[meetingID] == nil, (operations[meetingID] ?? 0) == 0
    else { return nil }
    forget(meetingID)
    let token = UUID()
    temporaryFences[meetingID] = token
    return token
  }

  /// The removal `fenceEmptyForRemoval` allowed did not happen: the meeting accepts notes
  /// again, unless a deletion fenced it since (its token is then gone).
  func reopen(_ meetingID: UUID, token: UUID) {
    guard temporaryFences[meetingID] == token else { return }
    temporaryFences[meetingID] = nil
    forgotten.remove(meetingID)
  }

  // MARK: - Facts

  /// Saves `facts` after the meeting's existing ones (#4286), through the meeting file queue,
  /// and holds the saved file's facts. True only when this save succeeded and the meeting was
  /// not deleted meanwhile. A deleted meeting is refused before any file work; a save that
  /// finishes after a deletion publishes nothing. Needs no earlier documents read.
  @discardableResult
  func recordFacts(_ meetingID: UUID, _ facts: [MeetingFact]) async -> Bool {
    guard !forgotten.contains(meetingID) else { return false }
    let gen = generation(meetingID)
    let result = await perform(meetingID) { store in
      try store.appendFacts(facts, meeting: meetingID)
      return store.loadContext(meeting: meetingID)
    }
    guard generation(meetingID) == gen, !forgotten.contains(meetingID) else { return false }
    var entry = entries[meetingID] ?? Entry()
    defer { entries[meetingID] = entry }
    switch result {
    case .failure(let error):
      deps.log("meeting facts save failed error=\(type(of: error))")
      entry.hasUnknownFacts = true
      return false
    case .success(.loaded(let saved)):
      adopt(.loaded(saved), into: &entry)
      return true
    case .success(.absent), .success(.unreadable):
      deps.log("meeting facts reread failed")
      entry.hasUnknownFacts = true
      return false
    }
  }

  /// The meeting was deleted: its drafts and pending work go with it, and nothing on its way
  /// may bring them back.
  func forget(_ meetingID: UUID) {
    generations[meetingID] = generation(meetingID) + 1
    forgotten.insert(meetingID)
    // Permanent from here: no earlier temporary fence may be undone.
    temporaryFences[meetingID] = nil
    debounceTasks.removeValue(forKey: meetingID)?.cancel()
    summaryDebounceTasks.removeValue(forKey: meetingID)?.cancel()
    loadTasks.removeValue(forKey: meetingID)
    saveChains.removeValue(forKey: meetingID)
    entries.removeValue(forKey: meetingID)
  }

  /// One file operation, counted in `hasPendingWork` until it answered.
  private func perform<T: Sendable>(
    _ meetingID: UUID, counted: Bool = true,
    _ work: @escaping @Sendable (MeetingStore) throws -> T
  ) async -> Result<T, Error> {
    if counted { operations[meetingID, default: 0] += 1 }
    defer {
      if counted {
        operations[meetingID, default: 1] -= 1
        if operations[meetingID] == 0 { operations[meetingID] = nil }
      }
    }
    do {
      return .success(try await writer.run(work))
    } catch {
      return .failure(error)
    }
  }
}

// MARK: - Notes v2 block editing (#3147 PR4)

extension MeetingDocumentsOwner: MeetingNotesAccessing {
  /// The draft the block editor draws. Editable only once the saved notes are read and shown
  /// (`canEdit`). "Saved" only when nothing typed is waiting and the notes on disk are the
  /// draft; a failed save (or an unreadable notes file) is `failed` until a save or read works.
  func snapshot(for meetingID: UUID) -> MeetingNotesSnapshot {
    let entry = forgotten.contains(meetingID) ? nil : entries[meetingID]
    let state: MeetingNotesSaveState
    switch entry?.load ?? .notLoaded {
    case .notLoaded, .loading:
      state = .loading
    case .failed:
      state = .failed
    case .loaded:
      if entry?.notesSaveFailed == true {
        state = .failed
      } else if (entry?.unsavedEdits ?? 0) > 0 {
        state = .saving
      } else {
        state = .saved
      }
    }
    return MeetingNotesSnapshot(
      document: entry?.document ?? Self.editable(MeetingNotesDocument(blocks: [])),
      revision: entry?.revision ?? 0, canEdit: canEdit(meetingID) && entry != nil,
      saveState: state)
  }

  /// Applies one block edit over the draft revision the editor drew. A block whose first
  /// character this edit types starts at `atMs` (recording time while recording, the playback
  /// position after Stop, nil when neither is known).
  func apply(
    _ edit: MeetingNotesEdit, to meetingID: UUID, expectedRevision: Int, atMs: Int?
  ) -> Bool {
    guard !forgotten.contains(meetingID), var entry = entries[meetingID],
      entry.load == .loaded, entry.revision == expectedRevision,
      let next = entry.document.applying(edit, atMs: atMs)
    else { return false }
    // `==` alone is not "unchanged": Swift treats canonically equivalent text as equal, and
    // the user's bytes must still be saved (#4001).
    guard next != entry.document
      || !MeetingDocumentHash.sameBytes(next.markdown, entry.document.markdown)
    else { return true }
    entry.document = Self.editable(next)
    accept(&entry, meetingID)
    return true
  }
}

