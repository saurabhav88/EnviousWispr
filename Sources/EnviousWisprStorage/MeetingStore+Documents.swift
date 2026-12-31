import EnviousWisprCore
import Foundation

/// The meeting's notes and summary files (#3972 R46, R53). They sit at the folder root, so
/// Delete audio (which removes the segment files and `work/`) keeps them and Delete meeting
/// removes them with the folder.
///
/// Every write checks first that the meeting still exists, is not being deleted, and was not
/// written by a newer build, so a late write never recreates a deleted meeting.
///
/// **Notes v2 (#3147 PR4).** `notes.json` (a `MeetingNotesDocument`) is the notes' authority;
/// `notes.md` is its Markdown projection, rewritten from it. A notes save writes, in order:
/// `documents.json` at the current format when the file on disk is older or absent (so a build
/// from before notes v2 refuses this meeting's documents before any block exists), `notes.json`,
/// `notes.md`, then `documents.json` with the notes' revision and the projection's hash. A crash
/// at any point leaves a projection whose hash disagrees, and `loadDocuments` repairs it from
/// `notes.json`, raising the revision once. A meeting with `notes.md` and no `notes.json` (notes
/// written before v2) is migrated on load: one block per line, no times, the same Markdown, so
/// its revision does not move. An unreadable or newer `notes.json` is never replaced: the read
/// and every notes save fail until it reads. The summary keeps its rules: its Markdown file is
/// the text, and a disagreement is settled in favour of the file.
extension MeetingStore {
  public static let notesFileName = "notes.md"
  public static let notesDocumentFileName = "notes.json"
  public static let summaryFileName = "summary.md"
  public static let documentsFileName = "documents.json"
  /// #3147 PR4A (D5): the summary's reference document, beside `summary.md`. Delete audio keeps
  /// it; Delete meeting removes it with the folder.
  public static let summaryReferencesFileName = "summary-references.json"
  /// #5747: authoritative per-template summary cache, created only when a meeting saves or
  /// switches to a non-Auto template.
  public static let summaryTemplatesFileName = "summary-templates.json"

  public enum DocumentError: Error, Equatable {
    /// The meeting's folder or `meeting.json` is gone.
    case meetingMissing
    /// The meeting is marked for deletion.
    case meetingDeleting
    /// A newer build wrote the meeting, its `documents.json` or its `notes.json`.
    case newerFormat
    /// `notes.json` exists and cannot be read; it is kept as it is.
    case notesUnreadable
  }

  /// What is on disk, settled: the notes document, its Markdown, the summary as written, and a
  /// manifest that agrees with them. `repaired` is true when a file had to change to agree
  /// (manifest, projection or a migration); `loadDocuments` has then already written it, in the
  /// same call.
  public struct LoadedDocuments: Sendable, Equatable {
    /// The notes' Markdown projection (`notesDocument.markdown`).
    public var notes: String
    public var notesDocument: MeetingNotesDocument
    public var summary: String?
    public var manifest: MeetingDocumentsManifest
    public var repaired: Bool
  }

  public func notesURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.notesFileName)
  }

  public func summaryURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.summaryFileName)
  }

  public func documentsURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.documentsFileName)
  }

  public func notesDocumentURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.notesDocumentFileName)
  }

  public func summaryTemplatesURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.summaryTemplatesFileName)
  }

  /// Reads the documents and reconciles them (#3972 R53). Notes whose projection's hash
  /// disagrees with the manifest are the newest notes: their revision goes up, which makes a
  /// summary written from older notes out of date. A summary whose hash disagrees counts as the
  /// user's own text. Repairs (the manifest, a stale `notes.md`, a migration's first
  /// `notes.json`) are written in this same call (one file-queue operation), so no other
  /// document write can land between the read and the repair. A meeting that refuses writes
  /// (deleting, gone, newer) is returned as read, unrepaired on disk.
  public func loadDocuments(meeting id: UUID) throws -> LoadedDocuments {
    var read = try readDocuments(meeting: id)
    if read.loaded.repaired {
      historyChanges?.begin()
      defer { historyChanges?.finish(.meeting(id)) }
      do {
        try writeRepairs(read, meeting: id)
      } catch let error as DocumentError where error != .newerFormat {
        read.loaded.repaired = false
      }
    }
    return read.loaded
  }

  /// The same visible document projection as loadDocuments without touching any saved file.
  func historyDocuments(meeting id: UUID) throws -> LoadedDocuments {
    try readDocuments(meeting: id).loaded
  }

  /// A settled read, and which notes files it found out of step.
  private struct DocumentsRead {
    var loaded: LoadedDocuments
    /// `notes.json` is absent and the document was migrated from `notes.md`.
    var migrated: Bool
    /// `notes.md` differs from the document's projection.
    var projectionStale: Bool
    /// `documents.json` on disk is absent or older than this build's format.
    var manifestFormatOld: Bool
    /// #5747: template cache reconciliation state when `summary-templates.json` exists.
    var summaryProjectionText: String? = nil
    var summaryReferencesRepair: (update: Bool, data: Data?) = (false, nil)
    var templateCacheRepair: MeetingSummaryTemplateCache? = nil
    var reconciledTemplateCache: MeetingSummaryTemplateCache? = nil
    var rawSummarySHA256: String? = nil
  }

  private func readDocuments(meeting id: UUID) throws -> DocumentsRead {
    let (base, manifestFormatOld) = try currentManifestAndAge(id)
    var manifest = base
    let markdown = try Self.readText(notesURL(for: id))
    var summary = try Self.readText(summaryURL(for: id))
    let rawSummarySHA256 = summary.map(MeetingDocumentHash.sha256)
    var summaryProjectionText: String? = nil
    var summaryReferencesRepair: (update: Bool, data: Data?) = (false, nil)
    var templateCacheRepair: MeetingSummaryTemplateCache? = nil
    var reconciledTemplateCache: MeetingSummaryTemplateCache? = nil
    let document: MeetingNotesDocument
    let migrated: Bool
    if let data = try Self.readData(notesDocumentURL(for: id)) {
      document = try Self.decodeNotes(data)
      migrated = false
    } else {
      document = MeetingNotesDocument(legacyMarkdown: markdown ?? "")
      migrated = !document.blocks.isEmpty
    }
    let projection = document.markdown
    let projectionStale = !MeetingDocumentHash.sameBytes(markdown ?? "", projection)
    var repaired = migrated || projectionStale

    let notesHash = MeetingDocumentHash.sha256(projection)
    // No notes and no entry agree; anything else that differs is newer notes.
    if manifest.notes?.sha256 != notesHash, !(projection.isEmpty && manifest.notes == nil) {
      manifest.notes = MeetingDocumentsManifest.Notes(
        revision: (manifest.notes?.revision ?? 0) + 1, sha256: notesHash)
      repaired = true
    }

    if var cache = try loadSummaryTemplateCache(meeting: id), let active = cache.activeEntry {
      let activeHash = MeetingDocumentHash.sha256(active.markdown)
      let diskHash = summary.map(MeetingDocumentHash.sha256)
      // Audit Fix 1: only treat priorProjectedSHA256 as interrupted when documents.json has NOT
      // yet recorded activeHash, so a post-commit external edit back to old text is preserved.
      let isInterrupted =
        summary == nil
        || (base.summary?.sha256 != activeHash
          && diskHash == cache.priorProjectedSHA256 && diskHash != activeHash)
      if isInterrupted {
        summary = active.markdown
        summaryProjectionText = active.markdown
        manifest.summary = active.manifestSummary
        let expectedRefs = try active.references.map { try Self.encodeSummaryReferences($0) }
        summaryReferencesRepair = (true, expectedRefs)
        repaired = true
      } else if diskHash == activeHash {
        if manifest.summary != active.manifestSummary {
          manifest.summary = active.manifestSummary
          repaired = true
        }
        let diskRefs = try Self.readData(summaryReferencesURL(for: id))
        let expectedRefs = try active.references.map { try Self.encodeSummaryReferences($0) }
        if diskRefs != expectedRefs {
          summaryReferencesRepair = (true, expectedRefs)
          repaired = true
        }
      } else if let editedText = summary, let editedHash = diskHash {
        let keptSubtitle =
          editedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : active.subtitle
        manifest.summary = MeetingDocumentsManifest.Summary(
          sha256: editedHash, origin: .userEdited, inputs: active.inputs,
          writtenInParts: active.inputs == nil ? nil : active.writtenInParts,
          writer: active.inputs == nil ? nil : active.writer,
          checkboxesBaselineSHA256: nil,
          subtitle: keptSubtitle)
        var updatedActive = active
        updatedActive.markdown = editedText
        updatedActive.origin = .userEdited
        updatedActive.checkboxesBaselineSHA256 = nil
        updatedActive.subtitle = keptSubtitle
        updatedActive.updatedAt = Date()
        cache.entries[cache.activeTemplateKey] = updatedActive
        cache.priorProjectedSHA256 = editedHash
        templateCacheRepair = cache
        repaired = true
      }
      reconciledTemplateCache = cache
    } else if let summary {
      let summaryHash = MeetingDocumentHash.sha256(summary)
      if manifest.summary?.sha256 != summaryHash {
        let keptSubtitle =
          summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? nil : manifest.summary?.subtitle
        manifest.summary = MeetingDocumentsManifest.Summary(
          sha256: summaryHash, origin: .userEdited, inputs: manifest.summary?.inputs,
          writtenInParts: manifest.summary?.writtenInParts, writer: manifest.summary?.writer,
          checkboxesBaselineSHA256: nil,
          subtitle: keptSubtitle)
        repaired = true
      }
    } else if manifest.summary != nil {
      manifest.summary = nil
      repaired = true
    }
    return DocumentsRead(
      loaded: LoadedDocuments(
        notes: projection, notesDocument: document, summary: summary, manifest: manifest,
        repaired: repaired),
      migrated: migrated, projectionStale: projectionStale, manifestFormatOld: manifestFormatOld,
      summaryProjectionText: summaryProjectionText,
      summaryReferencesRepair: summaryReferencesRepair,
      templateCacheRepair: templateCacheRepair,
      reconciledTemplateCache: reconciledTemplateCache,
      rawSummarySHA256: rawSummarySHA256)
  }

  private func writeSummaryRepairs(_ read: DocumentsRead, meeting id: UUID) throws {
    if let cacheRepair = read.templateCacheRepair {
      try Self.atomicWrite(try Self.encoder.encode(cacheRepair), to: summaryTemplatesURL(for: id))
    }
    if let projectionText = read.summaryProjectionText {
      try Self.atomicWrite(Data(projectionText.utf8), to: summaryURL(for: id))
    }
    if read.summaryReferencesRepair.update {
      try writeSummaryReferencesRaw(read.summaryReferencesRepair.data, meeting: id)
    }
  }

  private func reconciledOrSeededTemplateCache(
    from read: DocumentsRead, meeting id: UUID
  ) throws -> MeetingSummaryTemplateCache {
    if let existing = read.reconciledTemplateCache { return existing }
    var cache = MeetingSummaryTemplateCache()
    if let existingText = read.loaded.summary, let existingSummary = read.loaded.manifest.summary {
      let key = existingSummary.inputs?.templateKey ?? MeetingSummaryTemplateBuiltIn.auto.rawValue
      let name = MeetingSummaryTemplateBuiltIn(rawValue: key)?.displayName ?? key
      let keepsRefs =
        existingSummary.origin == .generated || existingSummary.checkboxesBaselineSHA256 != nil
      let refs =
        keepsRefs
        ? (try Self.readData(summaryReferencesURL(for: id))).flatMap { try? JSONDecoder().decode(MeetingSummaryDocument.self, from: $0) }
        : nil
      cache.entries[key] = MeetingSummaryTemplateCache.CachedSummary(
        templateKey: key, templateName: name,
        templateFingerprint: existingSummary.inputs?.templateFingerprint,
        markdown: existingText, origin: existingSummary.origin, inputs: existingSummary.inputs,
        writtenInParts: existingSummary.writtenInParts, writer: existingSummary.writer,
        checkboxesBaselineSHA256: existingSummary.checkboxesBaselineSHA256,
        references: refs, subtitle: existingSummary.subtitle, updatedAt: Date())
      cache.activeTemplateKey = key
    }
    return cache
  }

  private func writeTemplateCacheProjection(
    _ cache: MeetingSummaryTemplateCache, baseManifest: MeetingDocumentsManifest,
    priorProjectedSHA256: String?, meeting id: UUID
  ) throws -> CommittedTemplateCache {
    var stored = cache
    stored.version = MeetingSummaryTemplateCache.currentVersion
    stored.priorProjectedSHA256 = priorProjectedSHA256
    try Self.atomicWrite(try Self.encoder.encode(stored), to: summaryTemplatesURL(for: id))
    var next = baseManifest
    if let active = stored.activeEntry {
      let projected = active.manifestSummary
      if next.summary?.inputs != projected.inputs { next.summaryNoticeDismissed = nil }
      next.summary = projected
      try Self.atomicWrite(Data(active.markdown.utf8), to: summaryURL(for: id))
      let refData = try active.references.map { try Self.encodeSummaryReferences($0) }
      try writeSummaryReferencesRaw(refData, meeting: id)
    } else {
      next.summary = nil
      if FileManager.default.fileExists(atPath: summaryURL(for: id).path) {
        try FileManager.default.removeItem(at: summaryURL(for: id))
      }
      try writeSummaryReferencesRaw(nil, meeting: id)
    }
    try writeManifest(next, meeting: id)
    return CommittedTemplateCache(manifest: next, cache: stored)
  }

  /// Writes what `read` found out of step, in the notes save's order.
  private func writeRepairs(_ read: DocumentsRead, meeting id: UUID) throws {
    try refuseDocumentWrite(id)
    if read.migrated || read.projectionStale {
      if read.manifestFormatOld { try markCurrentFormat(meeting: id) }
      if read.migrated {
        try Self.atomicWrite(
          try Self.encoder.encode(read.loaded.notesDocument), to: notesDocumentURL(for: id))
      }
      try writeProjection(read.loaded.notes, meeting: id)
    }
    try writeSummaryRepairs(read, meeting: id)
    try writeManifest(read.loaded.manifest, meeting: id)
  }

  /// Saves the notes at `revision`: `notes.json`, its projection, then the manifest. The rest
  /// of the manifest is read from disk here, on the one file queue, so a notes save never
  /// overwrites a summary entry written after the caller last read it. Refused while
  /// `notes.json` is unreadable or newer.
  public func saveNotes(_ document: MeetingNotesDocument, revision: Int, meeting id: UUID) throws
    -> MeetingDocumentsManifest
  {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let (base, old) = try currentManifestAndAge(id)
    try refuseUnreadableNotes(id)
    return try writeNotes(document, revision: revision, base: base, formatOld: old, meeting: id)
  }

  /// Saves plain Markdown as the notes: its lines are matched to the saved blocks
  /// (`MeetingNotesDocument.replacingMarkdown`), so unchanged lines keep their id and time.
  public func saveNotes(_ text: String, revision: Int, meeting id: UUID) throws
    -> MeetingDocumentsManifest
  {
    try refuseDocumentWrite(id)
    let current = try readDocuments(meeting: id).loaded.notesDocument
    return try saveNotes(current.replacingMarkdown(text, atMs: nil), revision: revision, meeting: id)
  }

  /// The notes document, its projection, then the manifest built on `base`.
  private func writeNotes(
    _ document: MeetingNotesDocument, revision: Int, base: MeetingDocumentsManifest,
    formatOld: Bool, meeting id: UUID
  ) throws -> MeetingDocumentsManifest {
    try refuseDocumentWrite(id)
    let projection = document.markdown
    var next = base
    next.notes = MeetingDocumentsManifest.Notes(
      revision: revision, sha256: MeetingDocumentHash.sha256(projection))
    if formatOld { try markCurrentFormat(meeting: id) }
    var stored = document
    stored.version = MeetingNotesDocument.currentVersion
    try Self.atomicWrite(try Self.encoder.encode(stored), to: notesDocumentURL(for: id))
    try writeProjection(projection, meeting: id)
    try writeManifest(next, meeting: id)
    return next
  }

  /// `notes.md` as `projection`; empty notes remove it (`notes.json` stays, so the notes read
  /// as empty, never as the older Markdown).
  private func writeProjection(_ projection: String, meeting id: UUID) throws {
    if projection.isEmpty {
      if FileManager.default.fileExists(atPath: notesURL(for: id).path) {
        try FileManager.default.removeItem(at: notesURL(for: id))
      }
    } else {
      try Self.atomicWrite(Data(projection.utf8), to: notesURL(for: id))
    }
  }

  /// Saves notes typed before this session read the meeting's notes (the quit path, or a read
  /// that failed earlier): reads and reconciles first, then saves the draft as `edits` changes
  /// after what was on disk. One file-queue operation, so the revision is never guessed. The
  /// manifest it writes keeps the read's reconciliation (a summary changed outside counts as
  /// the user's), and the result carries the documents as now saved, summary included. A read
  /// that fails (an unreadable or newer `notes.json`) fails the save: the draft never replaces
  /// notes this build cannot read.
  public func saveDraftNotes(_ document: MeetingNotesDocument, edits: Int, meeting id: UUID) throws
    -> LoadedDocuments
  {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    // Notes already on disk (a retry after a save that committed `notes.json` and failed later)
    // were counted by the read's reconciliation: they are not counted again.
    let increment =
      MeetingDocumentHash.sameBytes(read.loaded.notes, document.markdown) ? 0 : max(1, edits)
    try writeSummaryRepairs(read, meeting: id)
    let manifest = try writeNotes(
      document, revision: (read.loaded.manifest.notes?.revision ?? 0) + increment,
      base: read.loaded.manifest, formatOld: read.manifestFormatOld, meeting: id)
    var stored = document
    stored.version = MeetingNotesDocument.currentVersion
    return LoadedDocuments(
      notes: document.markdown, notesDocument: stored, summary: read.loaded.summary,
      manifest: manifest, repaired: read.loaded.repaired)
  }

  /// Saves the summary text with its origin and inputs, then the manifest (its notes entry read
  /// from disk, as `saveNotes` does for the summary). `writtenInParts` and `writer` come from the
  /// caller's draft, not from disk, which may already hold a newer generation (#4044); text
  /// without inputs has no provenance.
  public func saveSummary(
    _ text: String, origin: MeetingDocumentsManifest.Origin, inputs: SummaryInputs?,
    writtenInParts: Bool? = nil, writer: MeetingDocumentsManifest.Writer? = nil,
    checkboxesBaselineSHA256: String? = nil, meeting id: UUID
  ) throws -> MeetingDocumentsManifest {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    if var cache = read.reconciledTemplateCache, var active = cache.activeEntry {
      active.markdown = text
      active.origin = origin
      active.inputs = inputs
      active.writtenInParts = inputs == nil ? nil : writtenInParts
      active.writer = inputs == nil ? nil : writer
      active.checkboxesBaselineSHA256 = checkboxesBaselineSHA256
      if checkboxesBaselineSHA256 == nil { active.references = nil }
      if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { active.subtitle = nil }
      active.updatedAt = Date()
      cache.entries[cache.activeTemplateKey] = active
      return try writeTemplateCacheProjection(
        cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
        meeting: id
      ).manifest
    }
    var next = read.loaded.manifest
    if next.summary?.inputs != inputs { next.summaryNoticeDismissed = nil }
    let keptSubtitle =
      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : next.summary?.subtitle
    next.summary = MeetingDocumentsManifest.Summary(
      sha256: MeetingDocumentHash.sha256(text), origin: origin, inputs: inputs,
      writtenInParts: inputs == nil ? nil : writtenInParts,
      writer: inputs == nil ? nil : writer,
      checkboxesBaselineSHA256: checkboxesBaselineSHA256,
      subtitle: keptSubtitle)
    try Self.atomicWrite(Data(text.utf8), to: summaryURL(for: id))
    try writeManifest(next, meeting: id)
    return next
  }

  public func summaryReferencesURL(for id: UUID) -> URL {
    folder(for: id).appendingPathComponent(Self.summaryReferencesFileName)
  }

  /// #3147 PR4A (D5): the saved reference document's bytes, or nil when there is none.
  public func loadSummaryReferences(meeting id: UUID) throws -> Data? {
    try Self.readData(summaryReferencesURL(for: id))
  }

  /// #3147 PR4A (D5): writes the reference document for the summary just saved, or removes an
  /// older one when `data` is nil. Refused like every document write (meeting gone, being
  /// deleted, newer build). The reader checks the document against the shown summary, so a
  /// document left from an older summary only ever means no links.
  /// #5747: reads `summary-templates.json` when present and decoded at the current version.
  public func loadSummaryTemplateCache(meeting id: UUID) throws -> MeetingSummaryTemplateCache? {
    guard let data = try Self.readData(summaryTemplatesURL(for: id)),
      let cache = try? Self.decoder.decode(MeetingSummaryTemplateCache.self, from: data),
      cache.version == MeetingSummaryTemplateCache.currentVersion
    else { return nil }
    return cache
  }

  /// #5747: single atomic commit point for template-using meetings. Preserves any external
  /// edit to the previous active entry when switching away, records `priorProjectedSHA256`,
  /// writes `summary-templates.json` FIRST, then projects `summary.md`, `summary-references.json`,
  /// and `documents.json`.
  public struct CommittedTemplateCache: Sendable, Equatable {
    public let manifest: MeetingDocumentsManifest
    public let cache: MeetingSummaryTemplateCache
  }

  public enum TemplateSaveResult: Sendable, Equatable {
    case saved(CommittedTemplateCache)
    case userEditKept
    case notesChanged
    case baseChanged
  }

  public func commitSummaryTemplateCache(
    _ cache: MeetingSummaryTemplateCache, meeting id: UUID
  ) throws -> CommittedTemplateCache {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    var stored = cache
    if let existing = read.reconciledTemplateCache,
      stored.activeTemplateKey != existing.activeTemplateKey,
      let prevActive = existing.activeEntry, prevActive.origin == .userEdited
    {
      stored.entries[existing.activeTemplateKey] = prevActive
    }
    return try writeTemplateCacheProjection(
      stored, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
      meeting: id)
  }

  /// #5747: reconciles disk state, switches active template, and returns the committed cache.
  public func switchSummaryTemplate(to templateKey: String, meeting id: UUID) throws
    -> CommittedTemplateCache?
  {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    guard var cache = read.reconciledTemplateCache, cache.entries[templateKey] != nil else {
      return nil
    }
    cache.activeTemplateKey = templateKey
    return try writeTemplateCacheProjection(
      cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
      meeting: id)
  }

  /// #5747: reconciles disk state, seeds Auto-only meetings from disk (never stale memory),
  /// checks user-edit approval and notes revision, then commits via the single projection path.
  public func saveTemplateSummaryEntry(
    _ entry: MeetingSummaryTemplateCache.CachedSummary,
    approvedUserEdit: String?, meeting id: UUID,
    publication: SummaryPublication = .automatic
  ) throws -> TemplateSaveResult {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    if case .replacing(let expected) = publication {
      guard read.loaded.manifest.summary == expected,
        let inputs = entry.inputs,
        try load(id: id).committedTranscriptGeneration
          == (inputs.transcriptAttemptID ?? MeetingRecord.legacyTranscriptAttemptID)
      else { return .baseChanged }
    }
    var cache = try reconciledOrSeededTemplateCache(from: read, meeting: id)
    if let dest = cache.entries[entry.templateKey], dest.origin == .userEdited,
      dest.manifestSummary.sha256 != approvedUserEdit
    {
      if read.loaded.repaired {
        try writeSummaryRepairs(read, meeting: id)
        try writeManifest(read.loaded.manifest, meeting: id)
      }
      return .userEditKept
    }
    if let expectedNotesRev = entry.inputs?.notesRevision,
      (read.loaded.manifest.notes?.revision ?? 0) != expectedNotesRev
    {
      if read.loaded.repaired {
        try writeSummaryRepairs(read, meeting: id)
        try writeManifest(read.loaded.manifest, meeting: id)
      }
      return .notesChanged
    }
    var baseManifest = read.loaded.manifest
    baseManifest.summaryPending = nil
    baseManifest.summaryMissed = nil
    var stored = entry
    if stored.writer == .excerpts { stored.subtitle = nil }
    cache.entries[stored.templateKey] = stored
    cache.activeTemplateKey = stored.templateKey
    return .saved(
      try writeTemplateCacheProjection(
        cache, baseManifest: baseManifest, priorProjectedSHA256: read.rawSummarySHA256,
        meeting: id))
  }

  /// #5747: updates an edited template entry from reconciled disk cache and activates it.
  public func saveEditedTemplateSummary(
    _ text: String, templateKey: String, checkboxesBaselineSHA256: String?,
    provenance: (inputs: SummaryInputs?, writtenInParts: Bool?, writer: MeetingDocumentsManifest.Writer?)? = nil,
    meeting id: UUID
  ) throws -> CommittedTemplateCache? {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    guard var cache = read.reconciledTemplateCache, var target = cache.entries[templateKey] else {
      return nil
    }
    target.markdown = text
    target.origin = .userEdited
    if let provenance {
      target.inputs = provenance.inputs
      target.templateFingerprint = provenance.inputs?.templateFingerprint
      target.writtenInParts = provenance.inputs == nil ? nil : provenance.writtenInParts
      target.writer = provenance.inputs == nil ? nil : provenance.writer
    }
    target.checkboxesBaselineSHA256 = checkboxesBaselineSHA256
    if checkboxesBaselineSHA256 == nil { target.references = nil }
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { target.subtitle = nil }
    target.updatedAt = Date()
    cache.entries[templateKey] = target
    cache.activeTemplateKey = templateKey
    return try writeTemplateCacheProjection(
      cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
      meeting: id)
  }

  private static func encodeSummaryReferences(_ document: MeetingSummaryDocument) throws -> Data {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    return try enc.encode(document)
  }

  private func writeSummaryReferencesRaw(_ data: Data?, meeting id: UUID) throws {
    let url = summaryReferencesURL(for: id)
    if let data {
      try Self.atomicWrite(data, to: url)
    } else if FileManager.default.fileExists(atPath: url.path) {
      try FileManager.default.removeItem(at: url)
    }
  }

  public func saveSummaryReferences(
    _ data: Data?, expectedSummarySHA256: String? = nil, meeting id: UUID
  ) throws {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    let decoded = data.flatMap { try? JSONDecoder().decode(MeetingSummaryDocument.self, from: $0) }
    if var cache = read.reconciledTemplateCache {
      let targetSHA = expectedSummarySHA256 ?? decoded?.renderedMarkdownSHA256
      if let targetSHA {
        if var active = cache.activeEntry,
          MeetingDocumentHash.sameBytes(MeetingDocumentHash.sha256(active.markdown), targetSHA)
        {
          active.references = decoded
          cache.entries[cache.activeTemplateKey] = active
          _ = try writeTemplateCacheProjection(
            cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
            meeting: id)
        } else if let matchKey = cache.entries.first(where: {
          MeetingDocumentHash.sameBytes(MeetingDocumentHash.sha256($0.value.markdown), targetSHA)
        })?.key, var entry = cache.entries[matchKey] {
          entry.references = decoded
          cache.entries[matchKey] = entry
          _ = try writeTemplateCacheProjection(
            cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
            meeting: id)
        }
      } else if var active = cache.activeEntry {
        active.references = decoded
        cache.entries[cache.activeTemplateKey] = active
        _ = try writeTemplateCacheProjection(
          cache, baseManifest: read.loaded.manifest, priorProjectedSHA256: read.rawSummarySHA256,
          meeting: id)
      }
      return
    }
    if let expectedSummarySHA256 {
      guard let current = read.loaded.summary,
        MeetingDocumentHash.sameBytes(MeetingDocumentHash.sha256(current), expectedSummarySHA256)
      else { return }
    }
    try writeSummaryReferencesRaw(data, meeting: id)
  }

  /// What `saveGeneratedSummary` did.
  public enum GeneratedSummarySave: Sendable, Equatable {
    /// The summary is saved and no longer owed.
    case saved(MeetingDocumentsManifest)
    /// The summary on disk is the user's (edited, or changed outside the app): kept.
    case userEditKept(MeetingDocumentsManifest)
    /// The notes changed since the summary's inputs were read: not saved.
    case notesChanged(MeetingDocumentsManifest)
    /// Another save or an external edit changed the summary shown by a manual preview.
    case baseChanged(MeetingDocumentsManifest)
  }

  public enum SummaryPublication: Sendable {
    case automatic
    case replacing(MeetingDocumentsManifest.Summary?)
  }

  /// Saves a generated summary only if it may replace what is there, checked in the same file
  /// operation as the write (#3972 R46): never over the user's own summary unless it is exactly
  /// the text the user confirmed replacing ("Write again": `approvedUserEdit` is its SHA-256, so
  /// an edit made after the confirmation is kept), never from notes older than those on disk. Every outcome clears `summaryPending`: the attempt is over. The files are
  /// reconciled first, as a load does, so a summary or notes changed outside the app count.
  public func saveGeneratedSummary(
    _ text: String, inputs: SummaryInputs, writtenInParts: Bool,
    writer: MeetingDocumentsManifest.Writer, approvedUserEdit: String?, meeting id: UUID,
    publication: SummaryPublication = .automatic,
    subtitle: String? = nil
  ) throws -> GeneratedSummarySave {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    let read = try readDocuments(meeting: id)
    var manifest = read.loaded.manifest
    if case .replacing(let expected) = publication {
      guard manifest.summary == expected,
        try load(id: id).committedTranscriptGeneration
          == (inputs.transcriptAttemptID ?? MeetingRecord.legacyTranscriptAttemptID)
      else { return .baseChanged(manifest) }
    } else {
      manifest.summaryPending = nil
    }
    let existingCache = read.reconciledTemplateCache
    let targetKey = inputs.templateKey ?? MeetingSummaryTemplateBuiltIn.auto.rawValue
    if let existingCache, let dest = existingCache.entries[targetKey],
      dest.origin == .userEdited,
      targetKey != existingCache.activeTemplateKey || dest.manifestSummary.sha256 != approvedUserEdit
    {
      if case .automatic = publication {
        try writeSummaryRepairs(read, meeting: id)
        try writeManifest(manifest, meeting: id)
      }
      return .userEditKept(manifest)
    }
    if let current = manifest.summary, current.origin == .userEdited,
      current.sha256 != approvedUserEdit
    {
      if case .automatic = publication {
        try writeSummaryRepairs(read, meeting: id)
        try writeManifest(manifest, meeting: id)
      }
      return .userEditKept(manifest)
    }
    if (manifest.notes?.revision ?? 0) != inputs.notesRevision {
      if case .automatic = publication {
        manifest.summaryMissed = true
        try writeSummaryRepairs(read, meeting: id)
        try writeManifest(manifest, meeting: id)
      }
      return .notesChanged(manifest)
    }
    manifest.summaryPending = nil
    manifest.summaryMissed = nil
    if manifest.summary?.inputs != inputs { manifest.summaryNoticeDismissed = nil }
    let savedSubtitle = writer == .excerpts ? nil : subtitle
    if var cache = existingCache {
      let name =
        cache.entries[targetKey]?.templateName
        ?? MeetingSummaryTemplateBuiltIn(rawValue: targetKey)?.displayName
        ?? targetKey
      cache.activeTemplateKey = targetKey
      cache.entries[targetKey] = MeetingSummaryTemplateCache.CachedSummary(
        templateKey: targetKey, templateName: name, templateFingerprint: inputs.templateFingerprint,
        markdown: text, origin: .generated, inputs: inputs, writtenInParts: writtenInParts,
        writer: writer, checkboxesBaselineSHA256: nil, references: nil, subtitle: savedSubtitle,
        updatedAt: Date())
      return .saved(
        try writeTemplateCacheProjection(
          cache, baseManifest: manifest, priorProjectedSHA256: read.rawSummarySHA256, meeting: id
        ).manifest)
    }
    manifest.summary = MeetingDocumentsManifest.Summary(
      sha256: MeetingDocumentHash.sha256(text), origin: .generated, inputs: inputs,
      writtenInParts: writtenInParts, writer: writer, subtitle: savedSubtitle)
    try Self.atomicWrite(Data(text.utf8), to: summaryURL(for: id))
    try writeManifest(manifest, meeting: id)
    return .saved(manifest)
  }

  /// Marks a summary as owed, or no longer owed (#3972 R50), keeping the rest of the manifest
  /// as on disk. `missed`: the one that was owed ended without a summary (#5652).
  public func setSummaryPending(_ pending: Bool, missed: Bool = false, meeting id: UUID) throws
    -> MeetingDocumentsManifest
  {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    var next = try currentManifest(id)
    next.summaryPending = pending ? true : nil
    next.summaryMissed = missed ? true : nil
    try writeManifest(next, meeting: id)
    return next
  }

  /// #4611: records the meeting state (`current`, its summary inputs now) at which the person
  /// dismissed the out-of-date notice, or clears it (nil), keeping the rest of the manifest as
  /// on disk.
  public func setSummaryNoticeDismissed(_ current: SummaryInputs?, meeting id: UUID) throws
    -> MeetingDocumentsManifest
  {
    historyChanges?.begin()
    defer { historyChanges?.finish(.meeting(id)) }
    try refuseDocumentWrite(id)
    var next = try currentManifest(id)
    next.summaryNoticeDismissed = current
    try writeManifest(next, meeting: id)
    return next
  }

  /// `documents.json` as on disk, or an empty manifest when there is none.
  private func currentManifest(_ id: UUID) throws -> MeetingDocumentsManifest {
    try currentManifestAndAge(id).0
  }

  /// `documents.json` as on disk (an empty manifest when there is none), and whether it is
  /// absent or older than this build's format.
  private func currentManifestAndAge(_ id: UUID) throws -> (MeetingDocumentsManifest, Bool) {
    guard FileManager.default.fileExists(atPath: documentsURL(for: id).path) else {
      return (MeetingDocumentsManifest(), true)
    }
    let manifest = try Self.decoder.decode(
      MeetingDocumentsManifest.self, from: Data(contentsOf: documentsURL(for: id)))
    guard manifest.formatVersion <= MeetingDocumentsManifest.currentFormatVersion else {
      throw DocumentError.newerFormat
    }
    return (manifest, manifest.formatVersion < MeetingDocumentsManifest.currentFormatVersion)
  }

  /// Every manifest write: refuses a meeting that is gone, deleting or newer, and a
  /// `documents.json` a newer build wrote. Always written at this build's format.
  private func writeManifest(_ manifest: MeetingDocumentsManifest, meeting id: UUID) throws {
    try refuseDocumentWrite(id)
    _ = try currentManifest(id)
    var current = manifest
    current.formatVersion = MeetingDocumentsManifest.currentFormatVersion
    try Self.atomicWrite(try Self.encoder.encode(current), to: documentsURL(for: id))
  }

  /// Rewrites `documents.json` unchanged at this build's format, before the first `notes.json`:
  /// a build from before notes v2 then refuses the meeting's documents instead of writing
  /// `notes.md` beside blocks it cannot see.
  private func markCurrentFormat(meeting id: UUID) throws {
    try writeManifest(try currentManifest(id), meeting: id)
  }

  /// Refuses a notes write while `notes.json` exists and does not read.
  private func refuseUnreadableNotes(_ id: UUID) throws {
    if let data = try Self.readData(notesDocumentURL(for: id)) {
      _ = try Self.decodeNotes(data)
    }
  }

  /// `notes.json`'s document: `newerFormat` for a version this build does not know,
  /// `notesUnreadable` when it does not decode.
  private static func decodeNotes(_ data: Data) throws -> MeetingNotesDocument {
    struct Version: Decodable { var version: Int }
    guard let version = try? decoder.decode(Version.self, from: data) else {
      throw DocumentError.notesUnreadable
    }
    guard version.version <= MeetingNotesDocument.currentVersion else {
      throw DocumentError.newerFormat
    }
    guard let document = try? decoder.decode(MeetingNotesDocument.self, from: data) else {
      throw DocumentError.notesUnreadable
    }
    return document
  }

  private func refuseDocumentWrite(_ id: UUID) throws {
    guard FileManager.default.fileExists(atPath: recordURL(for: id).path) else {
      throw DocumentError.meetingMissing
    }
    if let header = try? header(id: id), header.formatVersion > MeetingRecord.currentFormatVersion {
      throw DocumentError.newerFormat
    }
    let record: MeetingRecord
    do {
      record = try load(id: id)
    } catch {
      throw DocumentError.meetingMissing
    }
    guard !record.deletionRequested else { throw DocumentError.meetingDeleting }
  }

  /// The file's UTF-8 text, or nil when it does not exist.
  private static func readText(_ url: URL) throws -> String? {
    try readData(url).map { String(decoding: $0, as: UTF8.self) }
  }

  /// The file's bytes, or nil when it does not exist.
  private static func readData(_ url: URL) throws -> Data? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    return try Data(contentsOf: url)
  }
}
