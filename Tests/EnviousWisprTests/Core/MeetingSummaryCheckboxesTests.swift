import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprAppKit

@Suite("MeetingSummaryCheckboxes (#5747)", .tags(.productOutcome))
struct MeetingSummaryCheckboxesTests {
  @Test("toggle preserves indentation, bullet marker, inline formatting, and all other lines")
  func togglePreservesExactLineFormatting() {
    let markdown = [
      "## Overview",
      "Short summary.",
      "",
      "## Action items",
      "- [ ] Send **pricing** deck",
      "  * [x] Confirm renewal date",
      "+ [X] Share notes",
      "- [note] Keep this bullet",
    ].joined(separator: "\n")

    let first = MeetingSummaryCheckboxes.toggle(in: markdown, lineIndex: 4)
    #expect(first != nil)
    let firstLines = first!.split(separator: "\n", omittingEmptySubsequences: false).map(
      String.init)
    #expect(firstLines[4] == "- [x] Send **pricing** deck")
    #expect(firstLines[5] == "  * [x] Confirm renewal date")
    #expect(firstLines[6] == "+ [X] Share notes")
    #expect(firstLines[7] == "- [note] Keep this bullet")

    let second = MeetingSummaryCheckboxes.toggle(in: first!, lineIndex: 5)
    #expect(second != nil)
    let secondLines = second!.split(separator: "\n", omittingEmptySubsequences: false).map(
      String.init)
    #expect(secondLines[5] == "  * [ ] Confirm renewal date")

    let third = MeetingSummaryCheckboxes.toggle(in: second!, lineIndex: 6)
    #expect(third != nil)
    let thirdLines = third!.split(separator: "\n", omittingEmptySubsequences: false).map(
      String.init)
    #expect(thirdLines[6] == "+ [ ] Share notes")
  }

  @Test("toggle returns nil for out-of-bounds or non-task lines")
  func toggleInvalidLineReturnsNil() {
    let markdown = "## Action items\n- Plain bullet\n- [ ] Task"
    #expect(MeetingSummaryCheckboxes.toggle(in: markdown, lineIndex: -1) == nil)
    #expect(MeetingSummaryCheckboxes.toggle(in: markdown, lineIndex: 0) == nil)
    #expect(MeetingSummaryCheckboxes.toggle(in: markdown, lineIndex: 1) == nil)
    #expect(MeetingSummaryCheckboxes.toggle(in: markdown, lineIndex: 99) == nil)
  }

  @Test("normalizingTaskMarkers collapses checked state without touching claim text")
  func normalizingTaskMarkers() {
    let a = "## Action items\n- [ ] Send deck\n* [x] Call Sam\n+ [X] Book room"
    let b = "## Action items\n- [x] Send deck\n* [ ] Call Sam\n+ [ ] Book room"
    #expect(
      MeetingSummaryCheckboxes.normalizingTaskMarkers(a)
        == MeetingSummaryCheckboxes.normalizingTaskMarkers(b))
    #expect(
      MeetingSummaryCheckboxes.taskLines(in: a).map(\.lineIndex) == [1, 2, 3])
    #expect(MeetingSummaryCheckboxes.isDone(in: a, lineIndex: 1) == false)
    #expect(MeetingSummaryCheckboxes.isDone(in: a, lineIndex: 2) == true)
    #expect(MeetingSummaryCheckboxes.isDone(in: a, lineIndex: 3) == true)
  }

  @MainActor
  @Test(
    "validated links survive checkbox toggles even when original summary already has a checked task, and invalidate on claim edit"
  )
  func validatedLinksSurviveToggleAndInvalidateOnClaimEdit() async throws {
    let tempDir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-5747-cb-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = MeetingStore(root: tempDir)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.state = .ready
    try store.create(record)
    let meetingID = record.id

    let turnText = "[x] Send proposal to Diana"
    let turnID = "t1"
    let turnSource = MeetingSummaryTurnSource(id: turnID, speaker: "You", text: turnText)
    let openTurnText = "[ ] Schedule kickoff call"
    let openTurnID = "t2"
    let openTurnSource = MeetingSummaryTurnSource(
      id: openTurnID, speaker: "You", text: openTurnText)
    let sources = MeetingSummaryReferenceSources(turns: [turnSource, openTurnSource], notes: [])

    let inputs = SummaryInputs(
      transcriptSHA256: "tx",
      notesRevision: 0,
      speakerNamesSHA256: "sp",
      promptVersion: MeetingSummaryReferences.promptVersion,
      providerID: "appleIntelligence",
      configurationSHA256: "cfg")

    let tagged = """
      ## Action items
      - [x] Send proposal to Diana [T1]
      - [ ] Schedule kickoff call [T2]
      """
    let summary = """
      ## Action items
      - [x] Send proposal to Diana
      - [ ] Schedule kickoff call
      """
    let refDoc = try #require(
      MeetingSummaryReferences.document(
        taggedSummary: tagged, summary: summary, sources: sources, inputs: inputs))
    let refData = try MeetingSummaryReferences.encode(refDoc)

    _ = try store.saveGeneratedSummary(
      summary, inputs: inputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: meetingID)
    try store.saveSummaryReferences(refData, meeting: meetingID)

    let writer = MeetingFileWriter(store: store, writeRecord: { try $0.save($1) })
    let owner = MeetingDocumentsOwner(
      writer: writer,
      dependencies: .init(debounce: {}, log: { _ in }))
    let loaded = await owner.load(meetingID)
    #expect(loaded)

    let validator = MeetingSummaryReferenceValidator(
      dependencies: .init(
        storedDocument: { owner.summaryReferences($0) },
        savedSummary: { owner.manifest($0)?.summary },
        shownSummary: { owner.summary($0) },
        isOutOfDate: { _ in false },
        sources: { _ in sources }))

    #expect(validator.document(for: meetingID) != nil)
    let item1 = refDoc.sections[0].items[0]
    let item2 = refDoc.sections[0].items[1]
    #expect(validator.validatedSource(for: item1.id, meetingID: meetingID) != nil)
    #expect(validator.validatedSource(for: item2.id, meetingID: meetingID) != nil)

    // Toggle line 2 ([ ] -> [x]) while line 1 was ALREADY [x] in the original.
    let toggled = await owner.toggleSummaryCheckbox(meetingID, lineIndex: 2)
    #expect(toggled)
    #expect(owner.manifest(meetingID)?.summary?.origin == MeetingDocumentsManifest.Origin.userEdited)
    #expect(owner.manifest(meetingID)?.summary?.checkboxesBaselineSHA256 != nil)
    #expect(owner.manifest(meetingID)?.summary?.inputs == inputs)
    #expect(validator.document(for: meetingID) != nil)
    #expect(validator.validatedSource(for: item1.id, meetingID: meetingID) != nil)
    #expect(validator.validatedSource(for: item2.id, meetingID: meetingID) != nil)

    // Reload from disk (relaunch simulation): links stay valid!
    let owner2 = MeetingDocumentsOwner(
      writer: writer,
      dependencies: .init(debounce: {}, log: { _ in }))
    #expect(await owner2.load(meetingID))
    let validator2 = MeetingSummaryReferenceValidator(
      dependencies: .init(
        storedDocument: { owner2.summaryReferences($0) },
        savedSummary: { owner2.manifest($0)?.summary },
        shownSummary: { owner2.summary($0) },
        isOutOfDate: { _ in false },
        sources: { _ in sources }))
    #expect(validator2.document(for: meetingID) != nil)
    #expect(owner2.summary(meetingID)?.contains("- [x] Schedule kickoff call") == true)

    // Regular text edit clears checkboxesOnlyEdit and invalidates links immediately.
    owner2.setSummary(
      meetingID,
      "## Action items\n- [x] Send updated proposal to Diana\n- [x] Schedule kickoff call")
    #expect(await owner2.flushSummary(meetingID))
    #expect(owner2.manifest(meetingID)?.summary?.checkboxesBaselineSHA256 == nil)
    #expect(validator2.document(for: meetingID) == nil)
  }

  @Test("resolvedTaskDone reflects live checked state from summaryMarkdown after toggle")
  func resolvedTaskDoneReflectsLiveMarkdown() throws {
    let original = "## Action items\n- [ ] Send pricing deck\n- [x] Confirm renewal date"
    let toggled = try #require(MeetingSummaryCheckboxes.toggle(in: original, lineIndex: 1))
    #expect(
      MeetingAfterSummarySections.resolvedTaskDone(
        fallbackDone: false, summaryMarkdown: toggled, lineIndex: 1) == true)
    #expect(
      MeetingAfterSummarySections.resolvedTaskDone(
        fallbackDone: true, summaryMarkdown: toggled, lineIndex: 2) == true)
    #expect(
      MeetingAfterSummarySections.resolvedTaskDone(
        fallbackDone: false, summaryMarkdown: nil, lineIndex: 1) == false)
    #expect(
      MeetingAfterSummarySections.resolvedTaskDone(
        fallbackDone: true, summaryMarkdown: toggled, lineIndex: 99) == true)
  }

  @Test("itemLineIndices maps numbered and bulleted lines without ordinal drift (Codex R1 P1)")
  func itemLineIndicesMapsExactRawLines() {
    let markdown = "## Action items\n1. [ ] Send deck\n- [ ] Book room"
    let matrix = MeetingSummaryReferences.itemLineIndices(in: markdown)
    #expect(matrix == [[1, 2]])
    #expect(MeetingSummaryCheckboxes.isDone(in: markdown, lineIndex: 1) == nil)
    #expect(MeetingSummaryCheckboxes.isDone(in: markdown, lineIndex: 2) == false)
  }

  @MainActor
  @Test("failed checkbox save keeps toggled draft and baseline pending for Try again (Codex R1 P2)")
  func failedCheckboxSaveKeepsDraftForRetry() async throws {
    let tempDir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-5747-cb-fail-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let store = MeetingStore(root: tempDir)
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.state = .ready
    try store.create(record)
    let meetingID = record.id

    let turnSource = MeetingSummaryTurnSource(id: "t1", speaker: "You", text: "[ ] Send deck")
    let sources = MeetingSummaryReferenceSources(turns: [turnSource], notes: [])
    let inputs = SummaryInputs(
      transcriptSHA256: "tx", notesRevision: 0, speakerNamesSHA256: "sp",
      promptVersion: MeetingSummaryReferences.promptVersion,
      providerID: "appleIntelligence", configurationSHA256: "cfg")
    let tagged = "## Action items\n- [ ] Send deck [T1]"
    let summary = "## Action items\n- [ ] Send deck"
    let refDoc = try #require(
      MeetingSummaryReferences.document(
        taggedSummary: tagged, summary: summary, sources: sources, inputs: inputs))
    _ = try store.saveGeneratedSummary(
      summary, inputs: inputs, writtenInParts: false, writer: .model,
      approvedUserEdit: nil, meeting: meetingID)
    try store.saveSummaryReferences(try MeetingSummaryReferences.encode(refDoc), meeting: meetingID)

    let writer = MeetingFileWriter(store: store, writeRecord: { try $0.save($1) })
    let owner = MeetingDocumentsOwner(
      writer: writer, dependencies: .init(debounce: {}, log: { _ in }))
    #expect(await owner.load(meetingID))

    // Simulate temporary write failure by marking meeting deleting, then restore for retry.
    var blocked = record
    blocked.deletionRequested = true
    try store.save(blocked)

    let ok1 = await owner.toggleSummaryCheckbox(meetingID, lineIndex: 1)
    #expect(ok1 == false)
    #expect(owner.summary(meetingID)?.contains("- [x] Send deck") == true)
    #expect(owner.hasUnsavedSummary(meetingID) == true)
    #expect(owner.summarySaveFailed(meetingID) == true)

    // Restore folder writability and call Try again (flushSummary).
    try store.save(record)
    let ok2 = await owner.flushSummary(meetingID)
    #expect(ok2 == true)
    #expect(owner.hasUnsavedSummary(meetingID) == false)
    #expect(owner.summarySaveFailed(meetingID) == false)
    #expect(owner.manifest(meetingID)?.summary?.checkboxesBaselineSHA256 != nil)
  }

  @Test("CRLF line endings split accurately and preserve CRLF separators (Cloud Codex P2)")
  func crlfLineEndingsSupported() {
    let crlf = "## Actions\r\n- [ ] Send deck\r\n- [x] Book room"
    #expect(MeetingSummaryCheckboxes.taskLines(in: crlf).map(\.lineIndex) == [1, 2])
    #expect(MeetingSummaryCheckboxes.isDone(in: crlf, lineIndex: 1) == false)
    #expect(MeetingSummaryCheckboxes.isDone(in: crlf, lineIndex: 2) == true)
    let toggled = MeetingSummaryCheckboxes.toggle(in: crlf, lineIndex: 1)
    #expect(toggled == "## Actions\r\n- [x] Send deck\r\n- [x] Book room")
    let norm = MeetingSummaryCheckboxes.normalizingTaskMarkers(crlf)
    #expect(norm == "## Actions\r\n- [ ] Send deck\r\n- [ ] Book room")
  }
}
