import EnviousWisprCore
import EnviousWisprStorage
import Foundation

/// The meeting facts History needs beside a meeting's row (#3972 R5, R19), read from
/// EnviousMeet's in-memory durable copy through `HistoryMeetingPresenter.meetingInfo`, never
/// from the meeting's files while rendering, searching or exporting.
struct MeetingHistoryInfo: Equatable, Sendable {
  /// #3973 C2: the transcript generation (attempt) these facts belong to. A History row is
  /// paired only with the facts of its own generation (`matching(_:)`).
  let generation: UUID
  /// Ids of the row's turns that repeat the call sound (hidden unless shown).
  let echoTurnIDs: Set<String>
  let title: String?
  let speakerOutcomes: [MeetingTrackKind: MeetingSpeakerOutcome]
  /// #3973 C2: the previously committed generation's facts, while its replacement is
  /// committed but not yet published to History (the History row is still the previous one).
  let previous: Previous?

  struct Previous: Equatable, Sendable {
    let generation: UUID
    let echoTurnIDs: Set<String>
    let speakerOutcomes: [MeetingTrackKind: MeetingSpeakerOutcome]
  }

  /// The facts History may use for `record`'s rows, or nil (History then shows and delivers
  /// nothing). Only the record's COMMITTED generation has facts: the ready barrier changes the
  /// generation and its echo IDs together, and a running, failed or queued attempt changes
  /// neither, so the transcript shown before a Transcribe again stays readable with its own
  /// facts. Pass the durable copy (`MeetingCoordinator.record(id:)`), never the latest intent.
  /// A meeting marked for deletion is nil too: nothing of it may be shown, copied, shared or
  /// pasted while its deletion runs, stalls or failed (Codex C8 r2).
  static func paired(with record: MeetingRecord?, previous: Previous? = nil) -> MeetingHistoryInfo? {
    guard let record, !record.deletionRequested,
      let generation = record.committedTranscriptGeneration
    else { return nil }
    return MeetingHistoryInfo(
      generation: generation, echoTurnIDs: Set(record.echoTurnIDs), title: record.title,
      speakerOutcomes: record.speakerOutcomes, previous: previous)
  }

  init(
    generation: UUID = MeetingRecord.legacyTranscriptAttemptID, echoTurnIDs: Set<String>,
    title: String? = nil, speakerOutcomes: [MeetingTrackKind: MeetingSpeakerOutcome] = [:],
    previous: Previous? = nil
  ) {
    self.generation = generation
    self.echoTurnIDs = echoTurnIDs
    self.title = title
    self.speakerOutcomes = speakerOutcomes
    self.previous = previous
  }

  /// These facts as they apply to `row`: its own generation's, or nil when `row` belongs to
  /// another generation (fails closed: the row shows nothing rather than another pass's
  /// echo lines).
  func matching(_ row: Transcript) -> MeetingHistoryInfo? {
    guard let rowGeneration = row.meetingTranscriptGeneration else { return nil }
    if rowGeneration == generation { return previous == nil ? self : withoutPrevious }
    guard let previous, previous.generation == rowGeneration else { return nil }
    return MeetingHistoryInfo(
      generation: previous.generation, echoTurnIDs: previous.echoTurnIDs, title: title,
      speakerOutcomes: previous.speakerOutcomes)
  }

  private var withoutPrevious: MeetingHistoryInfo {
    MeetingHistoryInfo(
      generation: generation, echoTurnIDs: echoTurnIDs, title: title,
      speakerOutcomes: speakerOutcomes)
  }
}

/// What a meeting row SHOWS in History, from what it STORES (#3972 R5, R19): the one decision
/// the list preview, the detail view, search, Copy, Save, Share and Paste all read, built on
/// `MeetingTranscriptProjection`. It fails closed: a meeting whose facts are not known shows
/// nothing rather than the raw text, which may hold hidden echo lines.
enum MeetingHistoryPresentation {
  enum Projection: Equatable {
    /// The turns to show, and their plain text (speaker-prefixed paragraphs).
    case visible(turns: [Turn], plainText: String)
    /// Turns exist and the echo setting hides every one of them (R19).
    case everythingHidden
    /// The meeting's facts are not available (not listed yet, or gone). Nothing is shown.
    case unavailable
  }

  static func project(
    _ row: Transcript, info: MeetingHistoryInfo?, showEcho: Bool,
    gapForms: MeetingGapPresentation.Forms = .interface
  ) -> Projection {
    guard let info = info?.matching(row) else { return .unavailable }
    let turns = row.turns ?? []
    let visible = MeetingTranscriptProjection.visible(
      turns: turns, echoTurnIDs: info.echoTurnIDs, showEcho: showEcho)
    if visible.everythingHidden { return .everythingHidden }
    let plain = MeetingTranscriptProjection.plainText(
      text: row.text, turns: turns, speakerNames: row.speakerNames ?? [:],
      echoTurnIDs: info.echoTurnIDs, showEcho: showEcho,
      line: { MeetingGapPresentation.localized($0, forms: gapForms) })
    return .visible(turns: visible.turns, plainText: plain)
  }

  /// The text a meeting row delivers (Copy, Save, Share, Paste), in History's existing export
  /// format (`TranscriptDocumentPresenter.exportText`) over the visible turns only. Nil when
  /// nothing may be delivered: every line hidden, facts unavailable, or no turns.
  ///
  /// The caller chooses which version to deliver. Each turn's words get gap markers in the interface language
  /// (`MeetingGapPresentation`) before the presenter adds names and times, so a speaker name is
  /// never rewritten. The stored row and its ranges are unchanged.
  static func deliveryText(
    _ row: Transcript, projection: Projection, timesOn: Bool,
    mode: FileImportCoordinator.DocumentView = .cleaned,
    gapForms: MeetingGapPresentation.Forms = .interface
  ) -> String? {
    guard case .visible(let turns, _) = projection else { return nil }
    let shown = turns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange,
        processedText: MeetingGapPresentation.localized(
          mode == .original ? TranscriptDocumentPresenter.slice(row.text, turn.originalTextRange)
            : (turn.processedText ?? TranscriptDocumentPresenter.slice(row.text, turn.originalTextRange)),
          forms: gapForms),
        wasPolished: turn.wasPolished, granularity: turn.granularity)
    }
    return TranscriptDocumentPresenter.exportText(
      turns: shown, rawText: row.text, speakerNames: row.speakerNames ?? [:], timesOn: timesOn,
      mode: .cleaned)?.text
  }

  /// The list preview line for a meeting row: visible text only.
  static func previewText(_ projection: Projection) -> String {
    switch projection {
    case .visible(_, let plainText): return plainText
    case .everythingHidden: return everythingHiddenMessage
    case .unavailable: return unavailableMessage
    }
  }

  static var everythingHiddenMessage: String {
    String(
      localized: "Every line was hidden as probable echo. Show probable echo to see them.",
      comment:
        "History: a meeting whose every line repeats the call sound, so all of them are hidden.")
  }

  /// #4013: the recording noted that Accessibility was not allowed, so no speaker names were
  /// read. Shown only on that positive note, never for a missing or older file.
  static var speakerNamesPermissionMessage: String {
    String(
      localized:
        "Speaker names need Accessibility, which was off when this meeting was recorded. Names can't be added to this meeting now, but you can still rename each speaker. Allow Accessibility before your next call.",
      comment:
        "History: a meeting recorded without the Accessibility permission, so no participant names were read from the call app.")
  }

  static var speakerNamesPermissionButton: String {
    String(
      localized: "Open EnviousMeet Settings",
      comment: "History: opens the EnviousMeet settings page's Permissions tab.")
  }

  static var unavailableMessage: String {
    String(
      localized: "This meeting isn't available right now.",
      comment: "History: a meeting row whose meeting details have not loaded or were removed.")
  }
}

extension MeetingHistoryPresentation {
  /// Builds the saved-only projection; live drafts and the optional echo view stay in the
  /// session owner. Use the same admitted/visible text rule as the detail and export viewers.
  nonisolated static func catalogProjection(
    _ source: HistoryCatalogSources.Saved, meeting: MeetingRecord
  ) -> HistoryCatalog.Projection {
    let info = MeetingHistoryInfo.paired(with: meeting)
    let text = source.transcript.map { project($0, info: info, showEcho: false) }
    let preview = source.documents?.summary ?? text.map(previewText) ?? ""
    let subtitle = source.documents?.manifest.summary?.subtitle?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let nonEmptySubtitle = subtitle.flatMap { $0.isEmpty ? nil : $0 }
    var fields: [String] = []
    if let row = source.transcript, meeting.state == .ready {
      if case .visible(_, let visible) = text { fields.append(visible) }
      if let title = info?.title { fields.append(title) }
      if let nonEmptySubtitle { fields.append(nonEmptySubtitle) }
      if let names = row.speakerNames { fields.append(contentsOf: names.values) }
      if let notes = source.documents?.notes { fields.append(notes) }
      if let context = source.context, info?.matching(row) != nil {
        fields.append(contentsOf: context.searchTerms)
      }
    }
    return .init(summary: .init(
      key: .init(tab: .meetings, id: meeting.id), date: meeting.createdAt, appKey: meeting.callApp?.rawValue,
      title: meeting.title, preview: String(preview.prefix(600)), sources: source.versions,
      rowID: source.transcript?.id, backendName: source.transcript?.backendType.displayName,
      meetingAnalysis: source.transcript?.speakerAnalysis,
      summaryProvider: source.documents?.manifest.summary?.inputs?.providerID,
      hasMeetingSummary: source.documents?.summary != nil,
      meetingSubtitle: nonEmptySubtitle),
      searchableFields: fields)
  }
}
