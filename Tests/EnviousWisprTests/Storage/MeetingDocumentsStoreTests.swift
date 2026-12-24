import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport

/// #3972 R46, R53, R56: when these fail, a user's meeting notes are lost, a late save brings a
/// deleted meeting back, a summary written from old notes looks current, or an older build
/// rewrites a meeting it cannot read.
@Suite("Meeting notes and summary files", .tags(.productOutcome))
struct MeetingDocumentsStoreTests {
  private func makeMeeting() throws -> (MeetingStore, MeetingRecord) {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("MeetingDocumentsStoreTests-\(UUID().uuidString)", isDirectory: true)
    let store = MeetingStore(root: root)
    let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try store.create(record)
    return (store, record)
  }

  @Test("notes save and load back; Delete audio keeps them, Delete meeting removes them")
  func notesRoundTrip() throws {
    let (store, record) = try makeMeeting()
    let written = try store.saveNotes("Agenda: budget", revision: 1, meeting: record.id)
    #expect(written.notes?.revision == 1)
    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.notes == "Agenda: budget")
    #expect(loaded.repaired == false)

    try store.deleteAudio(meeting: record.id)
    #expect(try store.loadDocuments(meeting: record.id).notes == "Agenda: budget")

    try store.deleteFolder(meeting: record.id)
    #expect(!FileManager.default.fileExists(atPath: store.notesURL(for: record.id).path))
  }

  /// #3147 PR4A (D5): the summary links' file is written beside the summary, removed by a nil
  /// save, kept by Delete audio, gone with the meeting, and never written for a deleting one.
  @Test("summary references save, load, remove and refuse a deleting meeting")
  func summaryReferencesFile() throws {
    let (store, record) = try makeMeeting()
    #expect(try store.loadSummaryReferences(meeting: record.id) == nil, "none at first")
    let bytes = Data("{\"version\":1}".utf8)
    try store.saveSummaryReferences(bytes, meeting: record.id)
    #expect(try store.loadSummaryReferences(meeting: record.id) == bytes)
    #expect(
      store.summaryReferencesURL(for: record.id).deletingLastPathComponent()
        == store.summaryURL(for: record.id).deletingLastPathComponent(),
      "it sits beside summary.md")

    try store.deleteAudio(meeting: record.id)
    #expect(try store.loadSummaryReferences(meeting: record.id) == bytes, "Delete audio keeps it")

    try store.saveSummaryReferences(nil, meeting: record.id)
    #expect(try store.loadSummaryReferences(meeting: record.id) == nil, "nil removes it")
    try store.saveSummaryReferences(nil, meeting: record.id)  // removing nothing is fine

    var deleting = record
    deleting.deletionRequested = true
    try store.save(deleting)
    #expect(throws: MeetingStore.DocumentError.meetingDeleting) {
      try store.saveSummaryReferences(bytes, meeting: record.id)
    }
    #expect(try store.loadSummaryReferences(meeting: record.id) == nil)
    try store.deleteFolder(meeting: record.id)
    #expect(!FileManager.default.fileExists(atPath: store.summaryReferencesURL(for: record.id).path))
  }

  @Test("a save never recreates a deleted or deleting meeting")
  func refusesGoneMeetings() throws {
    let (store, record) = try makeMeeting()
    var deleting = record
    deleting.deletionRequested = true
    try store.save(deleting)
    #expect(throws: MeetingStore.DocumentError.meetingDeleting) {
      _ = try store.saveNotes("late", revision: 1, meeting: record.id)
    }
    try store.deleteFolder(meeting: record.id)
    #expect(throws: MeetingStore.DocumentError.meetingMissing) {
      _ = try store.saveNotes("late", revision: 2, meeting: record.id)
    }
    #expect(!FileManager.default.fileExists(atPath: store.folder(for: record.id).path))
  }

  @Test("notes changed behind the manifest win, and make the summary out of date")
  func notesNewerThanManifest() throws {
    let (store, record) = try makeMeeting()
    _ = try store.saveNotes("first", revision: 1, meeting: record.id)
    let inputs = SummaryInputs(
      transcriptSHA256: "t", notesRevision: 1, speakerNamesSHA256: "s", promptVersion: 1,
      providerID: "openAI", configurationSHA256: "c")
    _ = try store.saveSummary("A summary", origin: .generated, inputs: inputs, meeting: record.id)
    // A crash after notes.json and before notes.md and documents.json (#3147 PR4: notes.json is
    // the authority): only the notes document changed.
    try MeetingStore.encoder.encode(MeetingNotesDocument(blocks: [MeetingNoteBlock(text: "second")]))
      .write(to: store.notesDocumentURL(for: record.id))

    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.notes == "second")
    #expect(try String(contentsOf: store.notesURL(for: record.id), encoding: .utf8) == "second")
    #expect(loaded.repaired)
    #expect(loaded.manifest.notes?.revision == 2)
    #expect(loaded.manifest.summary?.inputs?.notesRevision == 1, "the summary is now stale")
    #expect(loaded.manifest.summary?.origin == .generated)
  }

  @Test("a summary changed behind the manifest counts as the user's own text")
  func summaryEditedOutside() throws {
    let (store, record) = try makeMeeting()
    _ = try store.saveSummary("Generated", origin: .generated, inputs: nil, meeting: record.id)
    try Data("Mine now".utf8).write(to: store.summaryURL(for: record.id))
    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.summary == "Mine now")
    #expect(loaded.manifest.summary?.origin == .userEdited)
  }

  @Test("a notes save keeps a summary entry written after the caller's last read")
  func notesSaveKeepsSummary() throws {
    let (store, record) = try makeMeeting()
    _ = try store.saveSummary("Summary", origin: .generated, inputs: nil, meeting: record.id)
    _ = try store.saveNotes("notes", revision: 1, meeting: record.id)
    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.summary == "Summary")
    #expect(loaded.manifest.summary?.origin == .generated)
    #expect(loaded.repaired == false)
  }

  @Test("empty notes remove notes.md; a newer documents.json is never rewritten")
  func emptyNotesAndNewerFormat() throws {
    let (store, record) = try makeMeeting()
    _ = try store.saveNotes("x", revision: 1, meeting: record.id)
    _ = try store.saveNotes("", revision: 2, meeting: record.id)
    #expect(!FileManager.default.fileExists(atPath: store.notesURL(for: record.id).path))
    #expect(try store.loadDocuments(meeting: record.id).repaired == false)

    let future = Data(#"{"formatVersion": 9}"#.utf8)
    try future.write(to: store.documentsURL(for: record.id))
    #expect(throws: MeetingStore.DocumentError.newerFormat) {
      _ = try store.loadDocuments(meeting: record.id)
    }
    #expect(throws: MeetingStore.DocumentError.newerFormat) {
      _ = try store.saveNotes("y", revision: 3, meeting: record.id)
    }
    #expect(try Data(contentsOf: store.documentsURL(for: record.id)) == future)
  }

  @Test("a notes-only meeting is written as format 2; a format-1 meeting stays format 1")
  func notesOnlyRaisesFormat() throws {
    // A record as format 1 wrote it: today's encoding with the old version number.
    let fresh = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    var object = try #require(
      try JSONSerialization.jsonObject(with: MeetingStore.encoder.encode(fresh))
        as? [String: Any])
    object["formatVersion"] = 1
    let legacy = try JSONSerialization.data(withJSONObject: object)
    var record = try MeetingStore.decoder.decode(MeetingRecord.self, from: legacy)
    #expect(record.formatVersion == 1)
    record.markNotesOnly()
    #expect(record.state == .notesOnly)
    #expect(record.formatVersion == 2)
  }

  @Test("a manifest written before the configuration fingerprint still loads, and saves notes")
  func manifestWithoutConfigurationFingerprint() throws {
    let (store, record) = try makeMeeting()
    // documents.json as commit fa076081 wrote it: summary inputs with no configurationSHA256.
    let old = """
      {"formatVersion":1,"notes":{"revision":1,"sha256":"\(MeetingDocumentHash.sha256("n"))"},
       "summary":{"origin":"generated","sha256":"\(MeetingDocumentHash.sha256("S"))",
       "inputs":{"notesRevision":1,"promptVersion":1,"providerID":"openAI",
       "speakerNamesSHA256":"s","transcriptSHA256":"t"}}}
      """
    try Data("n".utf8).write(to: store.notesURL(for: record.id))
    try Data("S".utf8).write(to: store.summaryURL(for: record.id))
    try Data(old.utf8).write(to: store.documentsURL(for: record.id))

    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.summary == "S")
    #expect(loaded.manifest.summary?.inputs?.configurationSHA256 == nil, "unknown, so out of date")
    _ = try store.saveNotes("n2", revision: 2, meeting: record.id)
    #expect(try store.loadDocuments(meeting: record.id).notes == "n2")
  }

  @Test("a draft saved after a failed read keeps the read's summary reconciliation")
  func draftSaveKeepsSummaryReconciliation() throws {
    let (store, record) = try makeMeeting()
    _ = try store.saveSummary("Generated", origin: .generated, inputs: nil, meeting: record.id)
    try Data("Edited outside".utf8).write(to: store.summaryURL(for: record.id))

    let saved = try store.saveDraftNotes(
      MeetingNotesDocument(legacyMarkdown: "draft"), edits: 2, meeting: record.id)
    #expect(saved.summary == "Edited outside")
    #expect(saved.manifest.summary?.origin == .userEdited)
    let reread = try store.loadDocuments(meeting: record.id)
    #expect(reread.manifest.summary?.origin == .userEdited)
    #expect(reread.repaired == false, "the draft save wrote the reconciled manifest")
    #expect(reread.notes == "draft")
    #expect(reread.manifest.notes?.revision == 2)
  }

  // MARK: - Written in parts (#4044)

  @Test("parts provenance saves, decodes, follows edits and distinguishes generations")
  func partsProvenance() throws {
    let (store, record) = try makeMeeting()
    let inputs = SummaryInputs(
      transcriptSHA256: "t", notesRevision: 0, speakerNamesSHA256: "s",
      promptVersion: 3, providerID: "appleIntelligence", configurationSHA256: "c")

    let outcome = try store.saveGeneratedSummary(
      "Generated", inputs: inputs, writtenInParts: true, writer: .excerpts,
      approvedUserEdit: nil, meeting: record.id)
    guard case .saved(let saved) = outcome else {
      Issue.record("Generated summary was not saved")
      return
    }
    #expect(saved.summary?.writtenInParts == true)
    #expect(saved.summary?.writer == .excerpts)

    let decoded = try MeetingStore.decoder.decode(
      MeetingDocumentsManifest.self,
      from: Data(contentsOf: store.documentsURL(for: record.id)))
    #expect(decoded.summary?.writtenInParts == true)
    #expect(decoded.summary?.writer == .excerpts)

    _ = try store.saveSummary(
      "Edited", origin: .userEdited, inputs: inputs,
      writtenInParts: decoded.summary?.writtenInParts, writer: decoded.summary?.writer,
      meeting: record.id)
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.writtenInParts == true)
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.writer == .excerpts)

    // Same inputs, another generation: the older edited text keeps its own provenance.
    _ = try store.saveGeneratedSummary(
      "New generation", inputs: inputs, writtenInParts: false, writer: .model,
      approvedUserEdit: MeetingDocumentHash.sha256("Edited"), meeting: record.id)
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.writtenInParts == false)
    _ = try store.saveSummary(
      "Edit of the older generation", origin: .userEdited, inputs: inputs,
      writtenInParts: true, writer: .excerpts, meeting: record.id)
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.writtenInParts == true)
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.writer == .excerpts)

    // An edit made outside the app keeps the record the same way.
    try Data("Edited outside".utf8).write(to: store.summaryURL(for: record.id))
    let repaired = try store.loadDocuments(meeting: record.id)
    #expect(repaired.repaired == true)
    #expect(repaired.manifest.summary?.writtenInParts == true)
    #expect(repaired.manifest.summary?.writer == .excerpts)

    // A summary the user wrote from scratch has no provenance, whatever the caller passes.
    let (emptyStore, emptyRecord) = try makeMeeting()
    _ = try emptyStore.saveSummary(
      "My own summary", origin: .userEdited, inputs: nil, writtenInParts: true,
      writer: .model, meeting: emptyRecord.id)
    let scratch = try emptyStore.loadDocuments(meeting: emptyRecord.id)
    #expect(scratch.manifest.summary?.inputs == nil)
    #expect(scratch.manifest.summary?.writtenInParts == nil)
    #expect(scratch.manifest.summary?.writer == nil)
  }

  @Test("an old documents file without parts provenance loads as unknown")
  func oldFileHasNoPartsRecord() throws {
    let (store, record) = try makeMeeting()
    let text = "Old summary"
    let old = """
      {"formatVersion":1,"summary":{
        "sha256":"\(MeetingDocumentHash.sha256(text))",
        "origin":"generated",
        "inputs":{
          "transcriptSHA256":"t","notesRevision":0,"speakerNamesSHA256":"s",
          "promptVersion":3,"providerID":"appleIntelligence","configurationSHA256":"c"
        }
      }}
      """
    try Data(text.utf8).write(to: store.summaryURL(for: record.id))
    try Data(old.utf8).write(to: store.documentsURL(for: record.id))
    let loaded = try store.loadDocuments(meeting: record.id)
    #expect(loaded.summary == text)
    #expect(loaded.manifest.summary?.inputs?.providerID == "appleIntelligence")
    #expect(loaded.manifest.summary?.writtenInParts == nil)
    #expect(loaded.manifest.summary?.writer == nil)
    #expect(loaded.repaired == false)
    // #4286: a manifest from before the facts fingerprint decodes with none.
    #expect(loaded.manifest.summary?.inputs?.contextSHA256 == nil)
  }

  @Test("#5652: a summary that is not kept because the notes changed is marked as missed")
  func missedSummary() throws {
    let (store, record) = try makeMeeting()
    let notes = try store.saveNotes("Typed meanwhile", revision: 1, meeting: record.id)
    #expect(try store.setSummaryPending(true, meeting: record.id).summaryMissed == nil)
    func save(_ notesRevision: Int) throws {
      _ = try store.saveGeneratedSummary(
        "Generated",
        inputs: SummaryInputs(
          transcriptSHA256: "t", notesRevision: notesRevision, speakerNamesSHA256: "s",
          promptVersion: 3, providerID: "appleIntelligence", configurationSHA256: "c"),
        writtenInParts: false, writer: .model, approvedUserEdit: nil, meeting: record.id)
    }
    try save(0)
    let missed = try store.loadDocuments(meeting: record.id).manifest
    #expect(missed.summary == nil && missed.summaryPending == nil && missed.summaryMissed == true)

    try save(try #require(notes.notes?.revision))
    let saved = try store.loadDocuments(meeting: record.id).manifest
    #expect(saved.summary != nil && saved.summaryMissed == nil)
  }

  @Test("the pre-change summary shape ignores an added parts key")
  func oldReaderIgnoresPartsKey() throws {
    struct OldSummary: Codable {
      var sha256: String
      var origin: MeetingDocumentsManifest.Origin
      var inputs: SummaryInputs?
    }
    struct OldManifest: Codable {
      var formatVersion: Int
      var notes: MeetingDocumentsManifest.Notes?
      var summary: OldSummary?
      var summaryPending: Bool?
    }
    let data = Data(
      """
      {"formatVersion":1,"summary":{
        "sha256":"hash","origin":"generated","writtenInParts":true
      }}
      """.utf8)
    let old = try MeetingStore.decoder.decode(OldManifest.self, from: data)
    #expect(old.summary?.sha256 == "hash")
    let rewritten = try #require(
      JSONSerialization.jsonObject(with: MeetingStore.encoder.encode(old))
        as? [String: Any])
    let summary = try #require(rewritten["summary"] as? [String: Any])
    #expect(summary["writtenInParts"] == nil)
  }

  @Test("#4286: the facts fingerprint saves and loads with the summary's inputs")
  func contextFingerprintRoundTrip() throws {
    let (store, record) = try makeMeeting()
    let inputs = SummaryInputs(
      transcriptSHA256: "t", notesRevision: 0, speakerNamesSHA256: "s", promptVersion: 4,
      providerID: "openAI", configurationSHA256: "c", contextSHA256: "f")
    _ = try store.saveGeneratedSummary(
      "Generated", inputs: inputs, writtenInParts: false, writer: .model, approvedUserEdit: nil,
      meeting: record.id)
    let raw = try JSONSerialization.jsonObject(
      with: Data(contentsOf: store.documentsURL(for: record.id))) as? [String: Any]
    let stored = ((raw?["summary"] as? [String: Any])?["inputs"] as? [String: Any])?["contextSHA256"]
    #expect(stored as? String == "f")
    #expect(try store.loadDocuments(meeting: record.id).manifest.summary?.inputs == inputs)
  }
}
