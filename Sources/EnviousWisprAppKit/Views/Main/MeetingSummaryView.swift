import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprModelDelivery
import EnviousWisprServices
import SwiftUI

enum MeetingSummaryProgressCopy {
  static func line(_ progress: SummaryWriteProgress, providerName: String) -> String {
    switch progress.stage {
    case .startingEngine:
      return String(
        localized: "Starting \(providerName)…",
        comment: "Meeting summary progress: booting the local summary engine.")
    case .readingTranscript(let part, let total):
      if let part, let total, total > 1 {
        return String(
          localized: "Reading transcript (part \(part) of \(total))…",
          comment: "Meeting summary progress: reading a chunked transcript part.")
      }
      return String(
        localized: "Reading transcript…",
        comment: "Meeting summary progress: processing the meeting transcript.")
    case .writingSummary(let part, let total):
      if let part, let total, total > 1 {
        return String(
          localized: "Summarizing part \(part) of \(total)…",
          comment: "Meeting summary progress: summarizing a chunked transcript part.")
      }
      return String(
        localized: "Writing summary…",
        comment: "Meeting summary progress: generating summary text.")
    case .checkingDetails:
      return String(
        localized: "Checking numbers and notes…",
        comment: "Meeting summary progress: verifying numbers and personal notes.")
    }
  }
}

/// The editable summary and its status. Manual generation opens the meeting's comparison,
/// and the text here stays the saved summary until the person chooses Keep new.
struct MeetingSummaryView: View {
  let meetingID: UUID
  let writePreview: (HistoryPolishChoice) -> Void
  /// #4611: the More menu's "Write summary again with" items, for the out-of-date notice.
  let refreshItems: () -> [HistoryMenuItem]
  var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  @Environment(MeetingCoordinator.self) private var meetings
  @Environment(SettingsManager.self) private var settings
  @Environment(HistoryRepolishRunner.self) private var historyRepolish
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?

  private var isProcessingTranscript: Bool {
    meetings.processing?.meetingID == meetingID
  }

  var body: some View {
    if let record = meetings.record(id: meetingID) {
      // #3973 C2: a committed transcript keeps its summary shown while Transcribe again runs,
      // waits or fails.
      if record.committedTranscriptGeneration != nil {
        ready
      } else {
        unready(record)
      }
    }
  }

  @ViewBuilder private func unready(_ record: MeetingRecord) -> some View {
    switch record.state {
    case .ready: ready
    case .notesOnly, .failed:
      Text(
        "This meeting has no transcript, so it has no summary.",
        comment: "History, a meeting with no transcript: its Summary tab."
      )
      .font(.stBody)
      .foregroundStyle(.stTextSecondary)
    case .recording, .stopping, .interrupted, .queued, .processing:
      Text(
        "A summary is written after the meeting is transcribed.",
        comment: "History, a meeting: the Summary tab before a summary exists."
      )
      .font(.stBody)
      .foregroundStyle(.stTextSecondary)
    }
  }

  @ViewBuilder private var ready: some View {
    let documents = meetings.documents
    let summaries = meetings.summaries
    let activity = summaries?.activity[meetingID]
    let writing = summaries?.isWriting(meetingID) ?? false
    let requesting = summaries?.requesting.contains(meetingID) ?? false
    // From the current setting, whatever any attempt did (R39): no provider, or one that
    // cannot summarize, is explained with the way to fix it.
    let configurationProblem = summaries?.configurationProblem()
    let previewChoice = summaries?.defaultPreviewChoice(in: historyRepolish.choices(.summary))
    // #4148: a ready meeting with no summary and no visible transcript text has nothing a
    // model could summarize; say so instead of any attempt's progress or problem. Only once its
    // documents are read: before that (or after a failed read) the summary is unknown, and
    // Write summary stays the way to read them again.
    let nothingToSummarize =
      documents.loadState(meetingID) == .loaded && documents.summary(meetingID) == nil
      && summaries?.hasNothingToSummarize(meetingID) == true
    // #4724: while a new summary is written for this tab, its own notice (with Cancel) is the
    // one progress line; the attempt's activity line would repeat it.
    let previewing: Bool = {
      if summaries?.savingFirst.contains(meetingID) == true { return true }
      switch summaries?.previews[meetingID] {
      case .generating?, .comparing?: return true
      case .failed?, .modelLimit?, nil: return false
      }
    }()
    let egmDownloadingStatus: (line: String, fraction: Double?)? = {
      guard documents.summary(meetingID) == nil, !nothingToSummarize, !previewing,
        activity == nil, settings.effectiveMeetingSummaryLLMProvider == .egM,
        let modelDelivery, modelDelivery.egmHandle != nil
      else { return nil }
      let autoPlanned = documents.manifest(meetingID)?.summaryPending == true
      switch modelDelivery.egmState {
      case .downloading(let fraction, _, _):
        let line =
          autoPlanned
          ? String(
            localized: "Downloading EG-M… Summary will be written automatically once ready",
            comment:
              "History, a meeting: EG-M is downloading and will automatically write the summary once ready."
          )
          : String(
            localized: "Downloading EG-M…",
            comment: "History, a meeting: EG-M is downloading.")
        return (line, fraction)
      case .verifying:
        let line =
          autoPlanned
          ? String(
            localized: "Verifying EG-M… Summary will be written automatically once ready",
            comment:
              "History, a meeting: EG-M is verifying and will automatically write the summary once ready."
          )
          : String(
            localized: "Verifying EG-M…",
            comment: "History, a meeting: EG-M is verifying.")
        return (line, nil)
      case .preparing:
        let line =
          autoPlanned
          ? String(
            localized: "Preparing EG-M… Summary will be written automatically once ready",
            comment:
              "History, a meeting: EG-M is preparing and will automatically write the summary once ready."
          )
          : String(
            localized: "Preparing EG-M…",
            comment: "History, a meeting: EG-M is preparing.")
        return (line, nil)
      case .notReady, .admitted, .cancelled, .failed:
        return nil
      }
    }()
    VStack(alignment: .leading, spacing: 10) {
      if let egmDownloadingStatus {
        busy(egmDownloadingStatus.line, fraction: egmDownloadingStatus.fraction)
      }
      if !nothingToSummarize, !previewing {
        switch activity {
        // #4724: the dictation wait is said only when the summary really waits its turn for a
        // model on this Mac; a hosted model preparing reads as writing.
        case .waiting where summaries?.waitsForLocalTurn(meetingID) == true:
          busy(MeetingAfterPresentation.summaryWaitsForTurnLine)
        case .waiting, .writing:
          let progress = summaries?.writeProgress[meetingID]
          let providerName =
            summaries?.writingProvider(for: meetingID)?.displayName
            ?? settings.effectiveMeetingSummaryLLMProvider.displayName
          busy(
            progress.map { MeetingSummaryProgressCopy.line($0, providerName: providerName) }
              ?? String(
                localized: "Writing the summary.",
                comment: "History, a meeting: the summary is being written."),
            progress: progress)
        case .failed, nil:
          if let shown = Self.shownProblem(
            activity: activity, configuration: configurationProblem)
          {
            Self.problemView(shown)
          }
        }
      }

      let showsEGMUpgrade = MeetingEGMUpgradeCard.shouldShow(
        settings: settings, modelDelivery: modelDelivery,
        physicalMemoryBytes: physicalMemoryBytes)

      if let text = documents.summary(meetingID) {
        MeetingSummaryStaleNotice(meetingID: meetingID, refreshItems: refreshItems)
        let writtenInParts = MeetingSummaryLongMeetingHint.shows(
          writtenInParts: documents.manifest(meetingID)?.summary?.writtenInParts,
          summaryProviderID: documents.manifest(meetingID)?.summary?.inputs?.providerID,
          settings: settings)
        if showsEGMUpgrade {
          if writtenInParts {
            Text(
              "Long meeting: this summary was written in parts.",
              comment:
                "History, a meeting summarized in parts by Apple Intelligence when the EG-M upgrade card replaces the recommendation."
            )
            .font(.stHelper)
            .foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("history.meeting.summaryLongMeeting")
          }
          MeetingEGMUpgradeCard(physicalMemoryBytes: physicalMemoryBytes)
        } else if writtenInParts {
          MeetingSummaryLongMeetingHint()
        }
        TextEditor(
          text: Binding(
            get: { documents.summary(meetingID) ?? text },
            set: { documents.setSummary(meetingID, $0) })
        )
        .font(.stBody)
        .scrollContentBackground(.hidden)
        .padding(8)
        .frame(minHeight: 240)
        .background(.sunlitCard(.stSectionBg), in: RoundedRectangle(cornerRadius: 10))
        .disabled(!documents.canEdit(meetingID))
        .accessibilityLabel(Text("Summary", comment: "History, a meeting: the summary box."))
        .accessibilityIdentifier("history.meeting.summary")
        if documents.summarySaveFailed(meetingID) {
          HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(
              "Your summary changes could not be saved.",
              comment:
                "History, a meeting: saving the user's edits to the summary failed; the edits stay in the app until a save works."
            )
            .font(.stHelper)
            .foregroundStyle(.stError)
            .fixedSize(horizontal: false, vertical: true)
            Button {
              Task { await documents.flushSummary(meetingID) }
            } label: {
              EnviousButtonLabel(
                LocalizedStringResource(
                  "Try again", comment: "History, a meeting: saves the summary changes again."),
                size: .medium)
            }
            .settingsButton(.quiet, size: .medium, isEnabled: true)
          }
          .accessibilityIdentifier("history.meeting.summarySaveFailed")
        }
      } else if nothingToSummarize {
        Text(
          "Nothing to summarize. No transcript text remains once probable echo is hidden.",
          comment:
            "History, a ready meeting's Summary tab: summaries always leave out probable echo (lines the microphone picked up from the call sound), and no other transcript text is left; this does not mean recording failed."
        )
        .font(.stBody)
        .foregroundStyle(.stTextSecondary)
        .accessibilityIdentifier("history.meeting.nothingToSummarize")
      } else if activity == nil, configurationProblem == nil, egmDownloadingStatus == nil {
        Text(
          settings.meetingWriteSummary
            ? String(
              localized: "No summary yet.",
              comment: "History, a meeting: it has no summary and none is being written.")
            : String(
              localized: "Summaries are off. You can still write one for this meeting.",
              comment: "History, a meeting: automatic summaries are turned off in settings."),
        )
        .font(.stBody)
        .foregroundStyle(.stTextSecondary)
      }

      // #4611 (founder 2026-11-16): with a summary, writing it again lives in the More menu
      // ("Write summary again with") and in the out-of-date notice, and copying in the page
      // header; edit mode has no buttons under the text.
      if documents.summary(meetingID) == nil {
        if showsEGMUpgrade {
          MeetingEGMUpgradeCard(physicalMemoryBytes: physicalMemoryBytes)
        }
        // The model that will write it is on the button, so it is known before the first summary
        // (founder 2026-11-19). A long model name is shortened in the middle; hover shows it whole.
        Button {
          if !isProcessingTranscript, let previewChoice { writePreview(previewChoice) }
        } label: {
          if let previewChoice {
            EnviousButtonLabel(
              verbatim: String(
                localized: "Write summary with \(previewChoice.title)",
                comment:
                  "History, a meeting with no summary: writes it with the named AI model, e.g. \"Write summary with Claude Sonnet 5.5\"."
              ),
              size: .large)
          } else {
            EnviousButtonLabel(
              LocalizedStringResource(
                "Write summary", comment: "History, a meeting: writes its summary."),
              size: .large)
          }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .help(previewChoice?.title ?? "")
        .settingsButton(
          .filled, size: .large,
          isEnabled:
            !(isProcessingTranscript || writing || requesting || configurationProblem != nil
            || nothingToSummarize
            || previewChoice == nil)
        )
        .accessibilityIdentifier("history.meeting.writeSummary")
      }
    }
    .task(id: meetingID) { await documents.load(meetingID) }
    .onDisappear {
      let documents = documents
      let meetingID = meetingID
      Task { await documents.flushSummary(meetingID) }
    }
  }

  @ViewBuilder static func problemView(_ problem: MeetingSummaryOwner.Problem) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(Self.message(problem))
        .font(.stHelper)
        .foregroundStyle(.stError)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("history.meeting.summaryProblem")
      if case .modelLimit = problem {
        MeetingSummarySettingsLink(highlightEngineChoice: true)
      } else if Self.opensSummaryModelMenu(problem) {
        MeetingSummaryModelMenuLink()
      } else if Self.opensSummarySettings(problem) {
        MeetingSummarySettingsLink()
      }
    }
  }

  /// The problem the tab explains: the current setting first (an older failure is obsolete once
  /// the provider or model changed to one that cannot summarize), else the last failure.
  static func shownProblem(
    activity: MeetingSummaryOwner.Activity?, configuration: MeetingSummaryOwner.Problem?
  ) -> MeetingSummaryOwner.Problem? {
    if let configuration { return configuration }
    guard case .failed(let problem) = activity else { return nil }
    // #4353 D9: an attempt that found no cloud model is obsolete once the setting has one (the
    // setting's own empty choice is `configuration` above). A gone model stays: it names the
    // model that attempt used, which is true whatever is chosen now.
    if case .cloudNoModel = problem { return nil }
    return problem
  }

  /// #4353 D9: the cloud model problems, whose action opens the summary engine's model menu.
  static func opensSummaryModelMenu(_ problem: MeetingSummaryOwner.Problem) -> Bool {
    switch problem {
    case .cloudNoModel, .cloudModelUnavailable: return true
    case .noProvider, .notForSummaries, .notReady, .ollamaTooOld, .modelLimit, .providerFailed,
      .notesUnreadable, .storageFailed:
      return false
    }
  }

  /// #4287: the problems the summary engine choice fixes, with a link to EnviousMeet's
  /// Summaries tab, where that engine is chosen.
  static func opensSummarySettings(_ problem: MeetingSummaryOwner.Problem) -> Bool {
    switch problem {
    case .noProvider, .notForSummaries, .notReady, .ollamaTooOld: return true
    case .modelLimit, .providerFailed, .notesUnreadable, .storageFailed: return false
    // The model menu action replaces the plain link for these (`opensSummaryModelMenu`).
    case .cloudNoModel, .cloudModelUnavailable: return false
    }
  }

  /// What went wrong, in the user's words; enumerated, so a new problem must be explained here.
  static func message(_ problem: MeetingSummaryOwner.Problem) -> String {
    switch problem {
    case .noProvider:
      return String(
        localized: "Choose a summary engine to write summaries.",
        comment:
          "History, a meeting: no summary engine is chosen on EnviousMeet's Summaries tab, so no summary."
      )
    case .notForSummaries:
      return String(
        localized: "This engine can't write summaries. Choose another one.",
        comment:
          "History, a meeting: the chosen summary engine or model (an EG-1 or S1-mini Ollama model) cannot summarize."
      )
    case .notReady:
      return String(
        localized:
          "The summary engine isn't ready. Check it in Summaries settings, then try again.",
        comment:
          "History, a meeting: the summary engine (Ollama not running, Apple Intelligence not available, no key) is not ready."
      )
    case .ollamaTooOld:
      return String(
        localized: "Update Ollama to version 0.12.6 or later to write summaries with it.",
        comment: "History, a meeting: the Ollama app is too old for meeting summaries.")
    case .modelLimit(let failure):
      return MeetingSummaryLimitCopy.message(failure.provider)
    case .providerFailed:
      return String(
        localized: "The summary could not be written. Try again.",
        comment: "History, a meeting: the provider failed, timed out or answered with nothing.")
    case .notesUnreadable:
      return String(
        localized: "Your notes could not be read, so no summary was written.",
        comment: "History, a meeting: the notes file could not be read before the summary.")
    case .storageFailed:
      return String(
        localized: "The summary could not be saved. Try again.",
        comment: "History, a meeting: the meeting's files could not be written.")
    case .cloudNoModel(let provider):
      return PolishSetupSurfaceCopy.chooseModelTitle(provider)
    case .cloudModelUnavailable(let provider, let model):
      return PolishSetupSurfaceCopy.modelNoLongerWorksNotice(model, provider: provider)
    }
  }

  private func busy(
    _ text: String, progress: SummaryWriteProgress? = nil, fraction: Double? = nil
  ) -> some View {
    let displayFraction = progress?.fraction ?? fraction
    return VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      HStack(spacing: DesignSpacing.md) {
        ProgressView().controlSize(.small)
        Text(text)
          .font(.stBody)
          .foregroundStyle(.stTextPrimary)
      }
      if let displayFraction {
        ProgressView(value: displayFraction)
          .progressViewStyle(.linear)
          .tint(.stAccent)
          .frame(maxWidth: 260)
      }
    }
    .accessibilityElement(children: .combine)
  }
}
