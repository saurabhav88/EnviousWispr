import AppKit
import Darwin
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprStorage
import SwiftUI
import UniformTypeIdentifiers

/// History's delivery actions in one place (#4586 H8): Copy with its two-second "Copied", Share
/// and Save as…. Every History surface (the transcript page, the meeting page and its panes, the
/// cards) calls these with a closure that reads its text at the moment of delivery, so the
/// surface keeps its own text policy (which view, which Timestamps setting) and this file owns
/// only the mechanics.
@MainActor
enum HistoryDelivery {
  /// Runs synchronous CPU-heavy subtitle preparation or staging off `@MainActor` while inheriting
  /// structured task cancellation from the caller (#5044).
  @concurrent
  nonisolated static func computeOffMain<T: Sendable>(_ work: @Sendable () -> T) async -> T {
    work()
  }
  /// Share: the text is read when the receiving app asks for it (`DeliverableText`), never at
  /// the press, so a picker left open never hands over words deleted or hidden meanwhile. A nil
  /// read refuses the delivery.
  static func share(from anchor: NSView?, text: @escaping @MainActor @Sendable () -> String?) {
    guard let anchor else { return }
    let provider = NSItemProvider()
    provider.register(DeliverableText(resolve: text))
    NSSharingServicePicker(items: [provider]).show(
      relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
  }

  /// Save as… for text read AFTER the panel closes: the row can change or be deleted while it is
  /// open. A failed write reports Foundation's localized sentence (#3908), never the NSError dump.
  static func save(
    defaultName: String, text: @escaping @MainActor () -> String?,
    onError: @escaping @MainActor (String) -> Void
  ) {
    Task { @MainActor in
      guard let url = await chooseSaveURL(defaultName: defaultName, types: [.plainText]),
        let text = text()
      else { return }
      if let message = write(.text(text), to: url) { onError(message) }
    }
  }

  /// What a Save as… whose document is put together after the panel closes has to write.
  enum Document: Equatable {
    /// Write this text.
    case text(String)
    /// Write nothing and tell the user why.
    case refused(String)
    /// Write nothing and say nothing (the item went away).
    case nothing
  }

  /// Save as… for a document assembled after the panel closes (a meeting's notes and
  /// transcript), so a meeting deleted meanwhile saves nothing.
  static func save(
    defaultName: String, document: @escaping @MainActor () async -> Document,
    onError: @escaping @MainActor (String) -> Void
  ) {
    Task { @MainActor in
      guard let url = await chooseSaveURL(defaultName: defaultName, types: [.plainText]) else {
        return
      }
      if let message = write(await document(), to: url) { onError(message) }
    }
  }

  /// Writes the document as UTF-8 plain text. Returns the sentence to show the user, or nil when
  /// it was written or there was nothing to write.
  static func write(_ document: Document, to url: URL) -> String? {
    switch document {
    case .text(let text):
      do {
        try text.write(to: url, atomically: true, encoding: .utf8)
        return nil
      } catch {
        return error.localizedDescription
      }
    case .refused(let message):
      return message
    case .nothing:
      return nil
    }
  }

  private struct StampedSelection<Stamp: Sendable>: Sendable {
    let url: URL
    let stamp: Stamp?
  }

  /// History's save panel, run off the main-queue job, for one kind of file: plain text for
  /// Save as…, M4A audio for Save audio (#4799, #4898). Only those types may be chosen.
  static func chooseSaveURL(defaultName: String, types: [UTType]) async -> URL? {
    await MainRunLoopModal.runPanel {
      let panel = NSSavePanel()
      panel.allowedContentTypes = types
      panel.allowsOtherFileTypes = false
      panel.nameFieldStringValue = defaultName
      return (panel, { response in
        response == .OK ? panel.url : nil
      })
    }
  }

  /// Runs History's save panel off the main-queue job and captures `stampOnOK(url)` on OK
  /// before the modal reservation is released.
  static func chooseSaveDestination<Stamp: Sendable>(
    defaultName: String, types: [UTType],
    stampOnOK: @escaping @MainActor (URL) -> Stamp?
  ) async -> (url: URL, stamp: Stamp?)? {
    let selection: StampedSelection<Stamp>? = await MainRunLoopModal.runPanel {
      let panel = NSSavePanel()
      panel.allowedContentTypes = types
      panel.allowsOtherFileTypes = false
      panel.nameFieldStringValue = defaultName
      return (panel, { response in
        guard response == .OK, let url = panel.url else { return nil }
        return StampedSelection(url: url, stamp: stampOnOK(url))
      })
    }
    return selection.map { ($0.url, $0.stamp) }
  }

  /// Submenu row shared by History Transcript and EnviousMeet More menus (#5044).
  static func subtitleMenuItem(
    isEnabled: Bool, originalFallbackAvailable: Bool = false,
    select: @escaping (SubtitleFormat) -> Void
  )
    -> HistoryMenuItem
  {
    var children: [HistoryMenuItem] = [
      .init(
        id: "export-subtitles-srt",
        title: String(
          localized: "SRT (.srt) · Video editors",
          comment: "Subtitle export submenu option for SRT video editor format."),
        isEnabled: isEnabled,
        kind: .action { select(.srt) }),
      .init(
        id: "export-subtitles-vtt",
        title: String(
          localized: "WebVTT (.vtt) · Web players",
          comment: "Subtitle export submenu option for WebVTT web video player format."),
        isEnabled: isEnabled,
        kind: .action { select(.vtt) }),
    ]
    if !isEnabled, originalFallbackAvailable {
      children.append(.divider("export-subtitles-hint-divider"))
      children.append(
        .init(
          id: "export-subtitles-original-hint",
          title: SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage,
          isEnabled: false,
          kind: .action {}))
    }
    return .init(
      id: "export-subtitles",
      title: String(
        localized: "Export subtitles",
        comment: "More menu: opens subtitle format options (SRT and WebVTT)."),
      systemImage: "captions.bubble",
      isEnabled: isEnabled || originalFallbackAvailable,
      kind: .submenu(children))
  }

  /// Concrete UTType check verifying macOS preserves `.srt` / `.vtt` rather than rewriting to `.txt`.
  static func subtitleUTType(for format: SubtitleFormat) -> UTType? {
    guard let utType = UTType(filenameExtension: format.fileExtension, conformingTo: .plainText),
      utType.preferredFilenameExtension?.lowercased() == format.fileExtension
    else { return nil }
    return utType
  }

  struct SubtitlePanelChoice: Sendable {
    enum StampCapture: Sendable {
      case captured(SubtitleDestinationStamp?)
      case lazy
    }

    let url: URL
    let includeSpeakerNames: Bool
    let stampCapture: StampCapture

    init(
      url: URL, includeSpeakerNames: Bool, stampCapture: StampCapture = .lazy
    ) {
      self.url = url
      self.includeSpeakerNames = includeSpeakerNames
      self.stampCapture = stampCapture
    }

    @MainActor
    var resolvedApprovedStamp: SubtitleDestinationStamp? {
      switch stampCapture {
      case .captured(let stamp): return stamp
      case .lazy: return SubtitleDestinationStamp.read(url)
      }
    }
  }

  private static func chooseSubtitleSaveURL(
    defaultName: String?, fallbackTitle: String, format: SubtitleFormat,
    hasMultipleSpeakers: Bool
  ) async -> SubtitlePanelChoice? {
    guard let utType = subtitleUTType(for: format) else { return nil }
    return await MainRunLoopModal.runPanel {
      let panel = NSSavePanel()
      panel.allowedContentTypes = [utType]
      panel.allowsOtherFileTypes = false
      panel.nameFieldStringValue = SubtitleExporter.defaultFileStem(
        for: defaultName, fallback: fallbackTitle)

      var speakerCheckbox: NSButton?
      if hasMultipleSpeakers {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 34))
        let checkbox = NSButton(
          checkboxWithTitle: String(
            localized: "Include speaker names",
            comment: "Subtitle save panel checkbox: prefix subtitle cues with each speaker's name."),
          target: nil, action: nil)
        checkbox.state = .on
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(checkbox)
        NSLayoutConstraint.activate([
          checkbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
          checkbox.trailingAnchor.constraint(
            lessThanOrEqualTo: container.trailingAnchor, constant: -12),
          checkbox.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        panel.accessoryView = container
        speakerCheckbox = checkbox
      }

      return (panel, { response in
        guard response == .OK, let url = panel.url else { return nil }
        guard url.pathExtension.lowercased() == format.fileExtension else { return nil }
        let includeSpeakerNames = speakerCheckbox.map { $0.state == .on } ?? false
        let approvedStamp = SubtitleDestinationStamp.read(url)
        return SubtitlePanelChoice(
          url: url, includeSpeakerNames: includeSpeakerNames,
          stampCapture: .captured(approvedStamp))
      })
    }
  }

  struct VerifiedSubtitleCapabilities: Sendable, Equatable {
    let versions: [HistoryCatalog.SourceVersion]
    let timingProof: TranscriptTimingStore.FileProof
    let timingReadFailed: Bool
    let mode: SubtitleTextMode?
    let visibleTurnIDs: Set<String>?
    let capabilities: SubtitleCapabilities

    init(
      versions: [HistoryCatalog.SourceVersion], timingProof: TranscriptTimingStore.FileProof,
      timingReadFailed: Bool = false, mode: SubtitleTextMode?, visibleTurnIDs: Set<String>?,
      capabilities: SubtitleCapabilities
    ) {
      self.versions = versions
      self.timingProof = timingProof
      self.timingReadFailed = timingReadFailed
      self.mode = mode
      self.visibleTurnIDs = visibleTurnIDs
      self.capabilities = capabilities
    }
  }

  private struct StagedSubtitle: Sendable {
    let directory: URL
    let file: URL
  }

  enum PublishPrecheck: Equatable, Sendable {
    case allow
    case silentCancel
    case retryMessage(String)
  }

  enum SubtitleSaveResult: @unchecked Sendable {
    case saved(fileName: String)
    case failedMessage(String)
    case failedError(any Error)
    case cancelled
  }

  private enum StageOutcome: @unchecked Sendable {
    case staged(StagedSubtitle)
    case failed(SubtitleSaveResult)
  }

  @MainActor
  final class SubtitlePresentationScope {
    var isActive = true
    func invalidateAndReset() -> SubtitlePresentationScope {
      isActive = false
      return SubtitlePresentationScope()
    }
  }

  private static var transcriptChangedWhilePreparingMessage: String {
    String(
      localized:
        "This transcript changed while subtitles were being prepared, so nothing was saved. Try exporting again.",
      comment:
        "Subtitle export error when the transcript changed while subtitles were being prepared.")
  }

  static func historySubtitlePublishPrecheck(
    rowID: UUID, versions: [HistoryCatalog.SourceVersion],
    timingProof: TranscriptTimingStore.FileProof, transcripts: TranscriptCoordinator,
    isPresentationCurrent: () -> Bool = { true }
  ) -> PublishPrecheck {
    guard isPresentationCurrent() else { return .silentCancel }
    switch transcripts.checkRowAndTimingProof(
      id: rowID, versions: versions, timingProof: timingProof)
    {
    case .unchanged: return .allow
    case .deleted: return .silentCancel
    case .changed: return .retryMessage(transcriptChangedWhilePreparingMessage)
    }
  }

  static func meetingSubtitlePublishPrecheck(
    meetingID: UUID, row: Transcript, visibleTurnIDs: Set<String>,
    versions: [HistoryCatalog.SourceVersion], timingProof: TranscriptTimingStore.FileProof,
    meetingRecordProof: HistoryCatalog.SourceVersion? = nil,
    meetings: MeetingCoordinator, transcripts: TranscriptCoordinator,
    isPresentationCurrent: () -> Bool = { true },
    isCommandAllowed: () -> Bool = { true }
  ) -> PublishPrecheck {
    guard isPresentationCurrent() else { return .silentCancel }
    guard isCommandAllowed() else {
      return .retryMessage(transcriptChangedWhilePreparingMessage)
    }
    guard !meetings.isDeletionRequested(for: meetingID),
      let record = meetings.record(id: meetingID), !record.deletionRequested,
      record.transcriptID == row.id, record.committedTranscriptGeneration != nil
    else { return .silentCancel }
    guard !meetings.isActive(meetingID) else {
      return .retryMessage(transcriptChangedWhilePreparingMessage)
    }
    if let meetingRecordProof {
      guard let liveProof = meetings.meetingRecordFileProof(for: meetingID) else {
        return .retryMessage(transcriptChangedWhilePreparingMessage)
      }
      if liveProof != meetingRecordProof {
        if liveProof.fingerprint.isEmpty {
          return .silentCancel
        }
        if let liveDisk = meetings.verifiedOnDiskMeetingRecord(for: meetingID) {
          guard let diskRecord = liveDisk.record, !diskRecord.deletionRequested,
            diskRecord.transcriptID == row.id, diskRecord.committedTranscriptGeneration != nil
          else { return .silentCancel }
        }
        return .retryMessage(transcriptChangedWhilePreparingMessage)
      }
    } else {
      guard let liveDisk = meetings.verifiedOnDiskMeetingRecord(for: meetingID) else {
        return .retryMessage(transcriptChangedWhilePreparingMessage)
      }
      guard let diskRecord = liveDisk.record, !diskRecord.deletionRequested,
        diskRecord.transcriptID == row.id, diskRecord.committedTranscriptGeneration != nil
      else { return .silentCancel }
      guard diskRecord.committedTranscriptGeneration == record.committedTranscriptGeneration else {
        return .retryMessage(transcriptChangedWhilePreparingMessage)
      }
    }
    switch transcripts.checkRowAndTimingProof(
      id: row.id, versions: versions, timingProof: timingProof)
    {
    case .deleted:
      return .silentCancel
    case .changed:
      return .retryMessage(transcriptChangedWhilePreparingMessage)
    case .unchanged:
      return MeetingExport.visibleSubtitleTurnIDs(
        for: row, meetingID: meetingID, meetings: meetings, transcripts: transcripts)
        == visibleTurnIDs
        ? .allow : .retryMessage(transcriptChangedWhilePreparingMessage)
    }
  }

  enum ExpectedAttemptID: Equatable, Sendable {
    case any
    case exact(UUID?)
  }

  private static func presentSubtitleError(
    _ message: String,
    isPresentationCurrent: @MainActor () -> Bool,
    onError: @MainActor (String) -> Void
  ) async {
    await MainRunLoopModal.waitUntilClosed(reason: "subtitleFeedback")
    guard !Task.isCancelled, isPresentationCurrent() else { return }
    onError(message)
  }

  private static func surfaceSubtitlePrepareFailure(
    reason: SubtitleUnavailableReason, precheck: PublishPrecheck,
    isPresentationCurrent: @MainActor () -> Bool,
    onError: @MainActor (String) -> Void
  ) async {
    switch precheck {
    case .allow:
      await presentSubtitleError(
        reason.userFacingMessage, isPresentationCurrent: isPresentationCurrent, onError: onError)
    case .retryMessage(let message):
      await presentSubtitleError(
        message, isPresentationCurrent: isPresentationCurrent, onError: onError)
    case .silentCancel:
      break
    }
  }

  @discardableResult
  static func saveHistoryTranscriptSubtitles(
    rowID: UUID, defaultName: String, mode: FileImportCoordinator.DocumentView,
    format: SubtitleFormat, capabilities: SubtitleCapabilities,
    verifiedCapabilities: VerifiedSubtitleCapabilities? = nil,
    expectedAttemptID: ExpectedAttemptID = .any,
    transcripts: TranscriptCoordinator,
    isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
    prepareOverride: (
      @Sendable (Transcript, TranscriptTimingSidecar?, SubtitleTextMode) async -> Result<
        SubtitleExporter.PreparedExport, SubtitleUnavailableReason
      >
    )? = nil,
    chooseSaveURL: (@MainActor (Bool) async -> SubtitlePanelChoice?)? = nil,
    onError: @escaping @MainActor (String) -> Void
  ) -> Task<Void, Never>? {
    let textMode: SubtitleTextMode = mode == .original ? .original : .cleaned
    guard subtitleUTType(for: format) != nil else {
      onError(subtitleFormatUnavailableMessage)
      return nil
    }
    _ = capabilities

    return Task { @MainActor in
      guard isPresentationCurrent() else { return }
      let verified: HistoryTransactionExecutor.VerifiedHistoryRowWithTiming
      switch await transcripts.loadVerifiedRowWithTiming(id: rowID) {
      case .loaded(let value):
        verified = value
      case .missing:
        return
      case .changedOrUnreadable:
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      if case .exact(let expectedAttempt) = expectedAttemptID,
        verified.row.importAttemptID != expectedAttempt
      {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      guard isPresentationCurrent(),
        verified.row.isImported, !verified.row.isMeeting, verified.row.escapeRecoveredAt == nil
      else { return }
      let row = verified.row
      let sidecar = verified.timingSidecar
      let resolvedCapabilities: SubtitleCapabilities
      let preparedExport: SubtitleExporter.PreparedExport?
      if let cached = verifiedCapabilities,
        cached.capabilities.canExport,
        cached.mode == textMode,
        cached.versions == verified.versions,
        cached.timingProof == verified.timingProof
      {
        resolvedCapabilities = cached.capabilities
        preparedExport = nil
      } else {
        let preparedResult: Result<SubtitleExporter.PreparedExport, SubtitleUnavailableReason>
        if let prepareOverride {
          preparedResult = await prepareOverride(row, sidecar, textMode)
        } else {
          preparedResult = await computeOffMain {
            SubtitleExporter.prepareImport(row, sidecar: sidecar, mode: textMode)
          }
        }
        switch preparedResult {
        case .success(let prepared):
          resolvedCapabilities = prepared.capabilities
          preparedExport = prepared
        case .failure(let reason):
          await surfaceSubtitlePrepareFailure(
            reason: reason,
            precheck: historySubtitlePublishPrecheck(
              rowID: rowID, versions: verified.versions, timingProof: verified.timingProof,
              transcripts: transcripts, isPresentationCurrent: isPresentationCurrent),
            isPresentationCurrent: isPresentationCurrent,
            onError: onError)
          return
        }
      }
      let openCheck = historySubtitlePublishPrecheck(
        rowID: rowID, versions: verified.versions, timingProof: verified.timingProof,
        transcripts: transcripts, isPresentationCurrent: isPresentationCurrent)
      switch openCheck {
      case .allow:
        break
      case .retryMessage(let message):
        await presentSubtitleError(
          message, isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      case .silentCancel:
        return
      }
      let choice: SubtitlePanelChoice?
      if let chooseSaveURL {
        choice = await chooseSaveURL(resolvedCapabilities.hasMultipleSpeakers)
      } else {
        choice = await chooseSubtitleSaveURL(
          defaultName: defaultName,
          fallbackTitle: String(
            localized: "Transcript", comment: "Default subtitle filename stem."),
          format: format, hasMultipleSpeakers: resolvedCapabilities.hasMultipleSpeakers)
      }
      guard let choice else { return }
      let approvedStamp = choice.resolvedApprovedStamp
      let includeSpeakers = choice.includeSpeakerNames
      let destination = choice.url
      let outcome = await stageAndPublishSubtitle(
        destination: destination, approvedStamp: approvedStamp,
        build: {
          if let preparedExport {
            return SubtitleExporter.render(
              preparedExport, format: format, includeSpeakerNames: includeSpeakers)
          }
          return SubtitleExporter.exportImport(
            row, sidecar: sidecar, mode: textMode, format: format,
            includeSpeakerNames: includeSpeakers)
        },
        checkPublish: {
          historySubtitlePublishPrecheck(
            rowID: rowID, versions: verified.versions, timingProof: verified.timingProof,
            transcripts: transcripts, isPresentationCurrent: isPresentationCurrent)
        })
      await MainRunLoopModal.waitUntilClosed(reason: "subtitleFeedback")
      guard !Task.isCancelled, isPresentationCurrent() else { return }
      surfaceHistorySubtitleOutcome(outcome, onError: onError)
    }
  }

  @discardableResult
  static func saveMeetingSubtitles(
    meetingID: UUID, rowID: UUID, defaultName: String, format: SubtitleFormat,
    capabilities: SubtitleCapabilities, verifiedCapabilities: VerifiedSubtitleCapabilities? = nil,
    expectedAttemptID: ExpectedAttemptID = .any,
    meetings: MeetingCoordinator, transcripts: TranscriptCoordinator,
    isPresentationCurrent: @escaping @MainActor () -> Bool = { true },
    isCommandAllowed: @escaping @MainActor () -> Bool = { true },
    chooseSaveURL: (@MainActor (Bool) async -> SubtitlePanelChoice?)? = nil,
    onError: @escaping @MainActor (String) -> Void
  ) -> Task<Void, Never>? {
    guard subtitleUTType(for: format) != nil else {
      onError(subtitleFormatUnavailableMessage)
      return nil
    }
    _ = capabilities

    return Task { @MainActor in
      guard isPresentationCurrent() else { return }
      guard isCommandAllowed() else {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      await meetings.retryPendingTimingSettlements(only: meetingID)
      guard isPresentationCurrent() else { return }
      guard isCommandAllowed() else {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      let verified: HistoryTransactionExecutor.VerifiedHistoryRowWithTiming
      switch await transcripts.loadVerifiedRowWithTiming(id: rowID) {
      case .loaded(let value):
        verified = value
      case .missing:
        return
      case .changedOrUnreadable:
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      if case .exact(let expectedAttempt) = expectedAttemptID,
        verified.row.meetingTranscriptGeneration != expectedAttempt
      {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      guard let meetingDiskSnapshot = meetings.verifiedOnDiskMeetingRecord(for: meetingID) else {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      let meetingRecordProof = meetingDiskSnapshot.proof
      guard let diskRecord = meetingDiskSnapshot.record, !diskRecord.deletionRequested,
        diskRecord.transcriptID == verified.row.id,
        diskRecord.committedTranscriptGeneration != nil
      else { return }
      if let memoryRecord = meetings.record(id: meetingID),
        diskRecord.committedTranscriptGeneration != memoryRecord.committedTranscriptGeneration
      {
        await presentSubtitleError(
          transcriptChangedWhilePreparingMessage,
          isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      }
      guard isPresentationCurrent(),
        let visibleTurnIDs = MeetingExport.visibleSubtitleTurnIDs(
          for: verified.row, meetingID: meetingID, meetings: meetings, transcripts: transcripts)
      else { return }
      let row = verified.row
      let sidecar = verified.timingSidecar
      let meetingMediaEndMs: Int? = meetings.record(id: meetingID).flatMap {
        $0.recordedDurationMs > 0 ? $0.recordedDurationMs : nil
      }
      let resolvedCapabilities: SubtitleCapabilities
      let preparedExport: SubtitleExporter.PreparedExport?
      if let cached = verifiedCapabilities,
        cached.capabilities.canExport,
        cached.versions == verified.versions,
        cached.timingProof == verified.timingProof,
        cached.visibleTurnIDs == visibleTurnIDs
      {
        resolvedCapabilities = cached.capabilities
        preparedExport = nil
      } else {
        let preparedResult = await computeOffMain {
          SubtitleExporter.prepareMeeting(
            row, visibleTurnIDs: visibleTurnIDs, sidecar: sidecar, mediaEndMs: meetingMediaEndMs)
        }
        switch preparedResult {
        case .success(let prepared):
          resolvedCapabilities = prepared.capabilities
          preparedExport = prepared
        case .failure(let reason):
          await surfaceSubtitlePrepareFailure(
            reason: reason,
            precheck: meetingSubtitlePublishPrecheck(
              meetingID: meetingID, row: row, visibleTurnIDs: visibleTurnIDs,
              versions: verified.versions, timingProof: verified.timingProof,
              meetingRecordProof: meetingRecordProof,
              meetings: meetings, transcripts: transcripts,
              isPresentationCurrent: isPresentationCurrent, isCommandAllowed: isCommandAllowed),
            isPresentationCurrent: isPresentationCurrent,
            onError: onError)
          return
        }
      }
      let openCheck = meetingSubtitlePublishPrecheck(
        meetingID: meetingID, row: row, visibleTurnIDs: visibleTurnIDs,
        versions: verified.versions, timingProof: verified.timingProof,
        meetingRecordProof: meetingRecordProof,
        meetings: meetings, transcripts: transcripts, isPresentationCurrent: isPresentationCurrent,
        isCommandAllowed: isCommandAllowed)
      switch openCheck {
      case .allow:
        break
      case .retryMessage(let message):
        await presentSubtitleError(
          message, isPresentationCurrent: isPresentationCurrent, onError: onError)
        return
      case .silentCancel:
        return
      }
      let choice: SubtitlePanelChoice?
      if let chooseSaveURL {
        choice = await chooseSaveURL(resolvedCapabilities.hasMultipleSpeakers)
      } else {
        choice = await chooseSubtitleSaveURL(
          defaultName: defaultName,
          fallbackTitle: String(
            localized: "Meeting", comment: "Default meeting subtitle filename stem."),
          format: format, hasMultipleSpeakers: resolvedCapabilities.hasMultipleSpeakers)
      }
      guard let choice else { return }
      let approvedStamp = choice.resolvedApprovedStamp
      let includeSpeakers = choice.includeSpeakerNames
      let destination = choice.url
      let outcome = await stageAndPublishSubtitle(
        destination: destination, approvedStamp: approvedStamp,
        build: {
          if let preparedExport {
            return SubtitleExporter.render(
              preparedExport, format: format, includeSpeakerNames: includeSpeakers)
          }
          return SubtitleExporter.exportMeeting(
            row, visibleTurnIDs: visibleTurnIDs, sidecar: sidecar, format: format,
            includeSpeakerNames: includeSpeakers, mediaEndMs: meetingMediaEndMs)
        },
        checkPublish: {
          meetingSubtitlePublishPrecheck(
            meetingID: meetingID, row: row, visibleTurnIDs: visibleTurnIDs,
            versions: verified.versions, timingProof: verified.timingProof,
            meetingRecordProof: meetingRecordProof,
            meetings: meetings, transcripts: transcripts,
            isPresentationCurrent: isPresentationCurrent, isCommandAllowed: isCommandAllowed)
        })
      await MainRunLoopModal.waitUntilClosed(reason: "subtitleFeedback")
      guard !Task.isCancelled, isPresentationCurrent() else { return }
      surfaceHistorySubtitleOutcome(outcome, onError: onError)
    }
  }

  static func surfaceHistorySubtitleOutcome(
    _ outcome: SubtitleSaveResult, onError: @MainActor (String) -> Void
  ) {
    switch outcome {
    case .saved, .cancelled:
      break
    case .failedMessage(let message):
      onError(message)
    case .failedError(let error):
      onError(error.localizedDescription)
    }
  }

  static func saveWizardSubtitles(
    coordinator: FileImportCoordinator, format: SubtitleFormat,
    capabilities: SubtitleCapabilities? = nil
  ) {
    guard let snapshot = coordinator.makeSubtitleExportSnapshot() else { return }
    let resolvedCapabilities = capabilities ?? coordinator.subtitleCapabilities
    guard subtitleUTType(for: format) != nil else {
      coordinator.noteSubtitleSaveFailed(message: subtitleFormatUnavailableMessage)
      return
    }

    Task { @MainActor in
      guard
        let choice = await chooseSubtitleSaveURL(
          defaultName: snapshot.suggestedName,
          fallbackTitle: TranscribeFileExport.defaultName,
          format: format, hasMultipleSpeakers: resolvedCapabilities.hasMultipleSpeakers)
      else { return }
      guard coordinator.subtitleSnapshotPublishState(snapshot) != .dismissedOrReplaced else {
        return
      }
      let approvedStamp = choice.resolvedApprovedStamp
      let includeSpeakers = choice.includeSpeakerNames
      let destination = choice.url

      let outcome = await stageAndPublishSubtitle(
        destination: destination, approvedStamp: approvedStamp,
        build: {
          SubtitleExporter.exportDocument(
            rawText: snapshot.rawText, cleanedText: snapshot.cleanedText, turns: snapshot.turns,
            speakerNames: snapshot.speakerNames, language: snapshot.language,
            sidecar: snapshot.sidecar, mode: snapshot.mode, format: format,
            includeSpeakerNames: includeSpeakers, mediaEndMs: snapshot.mediaEndMs)
        },
        checkPublish: {
          switch coordinator.subtitleSnapshotPublishState(snapshot) {
          case .current: return .allow
          case .dismissedOrReplaced: return .silentCancel
          case .editedInPlace: return .retryMessage(transcriptChangedWhilePreparingMessage)
          }
        })
      await MainRunLoopModal.waitUntilClosed(reason: "subtitleFeedback")
      guard !Task.isCancelled else { return }
      let publishState = coordinator.subtitleSnapshotPublishState(snapshot)
      guard publishState != .dismissedOrReplaced else { return }
      switch outcome {
      case .saved(let fileName):
        guard publishState == .current else { return }
        coordinator.noteSaveSucceeded(fileName: fileName)
      case .failedError(let error):
        guard publishState == .current else { return }
        coordinator.noteSaveFailed(error)
      case .failedMessage(let message):
        coordinator.noteSubtitleSaveFailed(message: message)
      case .cancelled:
        break
      }
    }
  }

  private static var subtitleFormatUnavailableMessage: String {
    String(
      localized: "This subtitle format isn't supported by macOS on this Mac.",
      comment: "Subtitle export error when UniformTypeIdentifiers refuses the file extension.")
  }

  nonisolated private static func existingPosixMetadata(at url: URL) throws -> (
    mode: Int, gid: gid_t
  ) {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return (Int(info.st_mode & 0o777), info.st_gid)
  }

  nonisolated private static func copyExistingACL(from source: URL, to target: URL) throws {
    if copyfile(source.path, target.path, nil, copyfile_flags_t(COPYFILE_ACL)) != 0 {
      let err = errno
      if err != ENOTSUP && err != EOPNOTSUPP {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
      }
    }
  }

  /// Destination file identity frozen at Save-panel OK, including `ctime` so in-place edits
  /// preserving byte count and `mtime` are detected before replacing (#5044).
  struct SubtitleDestinationStamp: Sendable, Equatable {
    let device: UInt64
    let inode: UInt64
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    static func read(_ url: URL) -> SubtitleDestinationStamp? {
      var info = stat()
      guard stat(url.path, &info) == 0 else { return nil }
      return SubtitleDestinationStamp(
        device: UInt64(bitPattern: Int64(info.st_dev)),
        inode: UInt64(info.st_ino),
        size: Int64(info.st_size),
        mtimeSec: info.st_mtimespec.tv_sec,
        mtimeNsec: info.st_mtimespec.tv_nsec,
        ctimeSec: info.st_ctimespec.tv_sec,
        ctimeNsec: info.st_ctimespec.tv_nsec)
    }
  }

  static func stageAndPublishSubtitle(
    destination: URL,
    approvedStamp: SubtitleDestinationStamp?,
    build: @escaping @Sendable () -> Result<SubtitleExportResult, SubtitleUnavailableReason>,
    checkPublish: @escaping @MainActor () -> PublishPrecheck,
    openStagedFile: @escaping @Sendable (String, Int32, mode_t) -> Int32 = {
      Foundation.open($0, $1, $2)
    },
    copyACL: @escaping @Sendable (URL, URL) throws -> Void = {
      try copyExistingACL(from: $0, to: $1)
    }
  ) async -> SubtitleSaveResult {
    let stagedResult: StageOutcome = await computeOffMain {
      // Runs off @MainActor: `SubtitleExporter` runs `WordDiff.alignment` and stages temp
      // bytes into `.itemReplacementDirectory` without blocking UI responsiveness.
      switch build() {
      case .failure(let reason):
        return .failed(.failedMessage(reason.userFacingMessage))
      case .success(let exported):
        let fm = FileManager.default
        do {
          // New exports use 0o666 so the process umask sets default permissions (0o644 under 0o022,
          // 0o600 under restrictive 0o077); replacements stay private while staging (#5044).
          let creationMode: mode_t = approvedStamp == nil ? 0o666 : 0o600
          let dir = try HistoryAudioExport.Effects.stagingDirectory(destination)
          do {
            let file = dir.appendingPathComponent(destination.lastPathComponent)
            let fd = openStagedFile(file.path, O_CREAT | O_WRONLY | O_TRUNC, creationMode)
            guard fd >= 0 else {
              throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var closed = false
            defer {
              if !closed { _ = Foundation.close(fd) }
            }
            try exported.data.withUnsafeBytes { rawBuffer in
              guard let base = rawBuffer.baseAddress else { return }
              var written = 0
              while written < rawBuffer.count {
                let n = Foundation.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                  if errno == EINTR { continue }
                  throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                if n == 0 {
                  throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
                written += n
              }
            }
            closed = true
            if Foundation.close(fd) != 0 {
              throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return .staged(StagedSubtitle(directory: dir, file: file))
          } catch {
            try? fm.removeItem(at: dir)
            return .failed(.failedError(error))
          }
        } catch {
          return .failed(.failedError(error))
        }
      }
    }
    await MainRunLoopModal.waitUntilClosed(reason: "subtitlePublish")
    guard !Task.isCancelled else {
      if case .staged(let cancelledStaged) = stagedResult {
        try? FileManager.default.removeItem(at: cancelledStaged.directory)
      }
      return .cancelled
    }

    // Synchronous pre-publish check with zero `await` suspension before file placement or
    // reporting an async build/stage failure from a stale snapshot/row.
    switch checkPublish() {
    case .allow:
      break
    case .silentCancel:
      if case .staged(let stale) = stagedResult {
        try? FileManager.default.removeItem(at: stale.directory)
      }
      return .cancelled
    case .retryMessage(let message):
      if case .staged(let stale) = stagedResult {
        try? FileManager.default.removeItem(at: stale.directory)
      }
      return .failedMessage(message)
    }

    let staged: StagedSubtitle
    switch stagedResult {
    case .staged(let value): staged = value
    case .failed(let failure): return failure
    }

    var keepStaging = false
    defer { if !keepStaging { try? FileManager.default.removeItem(at: staged.directory) } }

    if let approvedStamp {
      let destinationChangedMessage = String(
        localized:
          "The destination file changed while subtitles were being prepared, so nothing was saved.",
        comment:
          "Subtitle export error when an existing file at the destination changed before save."
      )
      guard SubtitleDestinationStamp.read(destination) == approvedStamp else {
        return .failedMessage(destinationChangedMessage)
      }
      do {
        let existing = try existingPosixMetadata(at: destination)
        let stagedMeta = try existingPosixMetadata(at: staged.file)
        if stagedMeta.gid != existing.gid {
          guard chown(staged.file.path, uid_t(bitPattern: -1), existing.gid) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
          }
        }
        if existing.mode != stagedMeta.mode {
          try FileManager.default.setAttributes(
            [.posixPermissions: existing.mode], ofItemAtPath: staged.file.path)
        }
        try copyACL(destination, staged.file)
      } catch {
        if SubtitleDestinationStamp.read(destination) != approvedStamp {
          return .failedMessage(destinationChangedMessage)
        }
        return .failedError(error)
      }
      // Recheck destination AND live transcript/timing right before replaceFile so changes made
      // during metadata/ACL copy never overwrite with stale or deleted subtitles (#5044).
      guard SubtitleDestinationStamp.read(destination) == approvedStamp else {
        return .failedMessage(destinationChangedMessage)
      }
      switch checkPublish() {
      case .allow:
        break
      case .silentCancel:
        return .cancelled
      case .retryMessage(let message):
        return .failedMessage(message)
      }
      do {
        let finalURL = try HistoryAudioExport.Effects.replaceFile(destination, staged.file)
        return .saved(fileName: finalURL.lastPathComponent)
      } catch {
        if let original = HistoryAudioExport.restoreDisplacedOriginal(after: error, at: destination)
        {
          keepStaging = original.standardizedFileURL.path.hasPrefix(
            staged.directory.standardizedFileURL.path)
          NSWorkspace.shared.activateFileViewerSelecting([original])
          return .failedMessage(
            String(
              localized:
                "Could not replace the existing file. Your original file was kept at \(original.path).",
              comment:
                "Subtitle export error when replacement failed and original file was restored aside. %@ is the file path."
            ))
        }
        return .failedError(error)
      }
    }

    do {
      try FileManager.default.moveItem(at: staged.file, to: destination)
      return .saved(fileName: destination.lastPathComponent)
    } catch {
      return .failedError(error)
    }
  }
}

/// One press of a History Copy button.
@MainActor
enum HistoryCopy {
  /// Copies `text` once (`TranscribeFileExport.copy`: the clipboard, then VoiceOver's "Copied"),
  /// then holds "Copied" for two seconds. A later press restarts the hold; an earlier press's
  /// timer never clears it. Nil copies nothing and shows nothing. Returns whether it copied.
  @discardableResult
  static func press(
    _ text: String?, copiedAt: Binding<Date?>,
    copy: (String) -> Void = { TranscribeFileExport.copy($0) },
    hold: Double = TranscribeFileExport.copiedHoldSeconds
  ) -> Bool {
    guard let text else { return false }
    copy(text)
    let pressed = Date()
    copiedAt.wrappedValue = pressed
    Task {
      try? await Task.sleep(for: .seconds(hold))
      if copiedAt.wrappedValue == pressed { copiedAt.wrappedValue = nil }
    }
    return true
  }
}

/// A pane's Copy (#4611 D1, T3): "Copy", then "Copied" for two seconds at the same width. The
/// visible word stays short; `spoken` (tooltip and VoiceOver) says what it copies. Reads `text`
/// when pressed. `feedback`, when given, is a page-owned Copied shared by several panes (the
/// meeting page: copying another pane clears this one's Copied, and a tab or layout change keeps
/// the hold); otherwise the button keeps its own.
struct HistoryPaneCopyButton: View {
  let spoken: String
  let isEnabled: Bool
  /// False where the row has no room for the word: the icon alone.
  var showsWord = true
  var feedback: Binding<Date?>? = nil
  let text: () -> String?
  @State private var localCopiedAt: Date?

  private var copiedAt: Binding<Date?> {
    feedback ?? $localCopiedAt
  }

  var body: some View {
    let copied = copiedAt.wrappedValue != nil
    Button {
      HistoryCopy.press(text(), copiedAt: copiedAt)
    } label: {
      if showsWord {
        ZStack {
          EnviousButtonLabel(
            LocalizedStringResource("Copy", comment: "History meeting: a pane's Copy button."),
            size: .medium, systemImage: "doc.on.doc"
          )
          .opacity(copied ? 0 : 1)
          EnviousButtonLabel(
            LocalizedStringResource(
              "Copied", comment: "History meeting: a pane's Copy button, just after copying."),
            size: .medium, systemImage: "checkmark"
          )
          .opacity(copied ? 1 : 0)
        }
      } else {
        Image(systemName: copied ? "checkmark" : "doc.on.doc")
          .frame(width: 16, height: 16)
      }
    }
    .settingsButton(.quiet, size: .medium, isEnabled: isEnabled)
    .disabled(!isEnabled)
    .help(Text(verbatim: spoken))
    .accessibilityLabel(Text(verbatim: spoken))
  }
}

/// A card's round Copy icon (#4611): its tooltip and VoiceOver name are `label`, then "Copied"
/// with a checkmark for two seconds. Reads `text` when pressed.
struct HistoryIconCopyButton: View {
  let label: String
  var isEnabled = true
  let text: () -> String?
  @State private var copiedAt: Date?

  var body: some View {
    let copy = TranscribeFileExport.copyButtonPresentation(
      label: label, copiedAt: copiedAt, now: Date(),
      holdSeconds: TranscribeFileExport.copiedHoldSeconds)
    Button {
      HistoryCopy.press(text(), copiedAt: $copiedAt)
    } label: {
      Image(systemName: copy.systemImage)
        .frame(width: 16, height: 16)
    }
    .settingsButton(.quiet, size: .medium, isEnabled: isEnabled)
    .help(Text(verbatim: copy.title))
    .accessibilityLabel(Text(verbatim: copy.title))
  }
}
