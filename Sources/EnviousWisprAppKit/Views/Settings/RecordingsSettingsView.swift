import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// App Settings > Recordings (#3147 PR1 §3.1): save new dictation recordings, how long dictation
/// and meeting audio stay, how much disk recordings use, the storage warning threshold, and
/// deleting audio while keeping text. Audio never leaves this Mac.
///
/// A shorter keep period is never written by the picker: it is staged through
/// `RecordingRetention.stage`, shown with its count, and applied only by Apply (Cancel or leaving
/// the page drops it). Usage and warnings come from `RecordingUsage.latest` and
/// `RecordingRetention.warning`, refreshed when the page opens and after each action; the page
/// reads no files itself.
struct RecordingsSettingsView: View {
  @Environment(SettingsManager.self) private var settings
  @Environment(RecordingRetention.self) private var retention: RecordingRetention?
  @Environment(RecordingUsage.self) private var usage: RecordingUsage?
  @Environment(TranscriptCoordinator.self) private var transcripts: TranscriptCoordinator?
  @Environment(MeetingCoordinator.self) private var meetings: MeetingCoordinator?

  @State private var confirmingDictationDeletion = false
  @State private var confirmingMeetingDeletion = false
  @State private var deletionResult: String?
  @State private var deleting = false
  @State private var preview = RetentionPreviewRequest()
  @State private var reviewingAudio = false

  private typealias Copy = RecordingsSettingsCopy

  var body: some View {
    SettingsContentView {
      storage
      retentionControls
      cleanup
    }
    .onAppear { retention?.refresh() }
    .onDisappear { preview.cancel(on: retention) }
    .sheet(isPresented: $reviewingAudio) { reviewSheet }
  }

  private var storage: some View {
    @Bindable var settings = settings
    let warningsEnabled = settings.recordingStorageWarningThreshold != .none
    return VStack(alignment: .leading, spacing: DesignSpacing.md) {
      SettingsSectionHeading(map: .id(.sectionRecordingStorage))
      BrandedSection {
        BrandedRow {
          RecordingStorageMeter(
            snapshot: usage?.latest, threshold: settings.recordingStorageWarningThreshold
          )
          .settingsMapRegistration(.recordingStorageUsage)
          if let warning = retention?.warning {
            InsetNotice(
              verbatim: RecordingStorageWarningCopy.text(warning),
              systemImage: "exclamationmark.triangle", tint: .stWarning
            )
            .padding(.top, DesignSpacing.md)
          }
        }
        BrandedRow(showDivider: warningsEnabled) {
          SettingsRow(
            map: .id(.recordingStorageWarningThreshold), icon: "internaldrive",
            help: RecordingsSettingsCopy.thresholdHelp, shortLine: .none
          ) {
            SettingsMenuPicker(
              title: String(localized: RecordingsSettingsCopy.thresholdTitle),
              selection: $settings.recordingStorageWarningThreshold,
              valueLabel: RecordingsSettingsCopy.label(settings.recordingStorageWarningThreshold)
            ) {
              ForEach(RecordingStorageWarningThreshold.allCases, id: \.self) { value in
                Text(RecordingsSettingsCopy.label(value)).tag(value)
              }
            }
            .settingsArrivalFocusControl()
            .accessibilityLabel(Text(RecordingsSettingsCopy.thresholdTitle))
          }
        }
        if warningsEnabled {
          BrandedRow(showDivider: false) {
            SettingsRow(
              map: .id(.recordingThresholdBehavior), icon: "alarm",
              runtimeShort: Copy.behaviorSummary(settings.recordingThresholdBehavior),
              resolvedHelp: Copy.behaviorHelp
            ) {
              SettingsMenuPicker(
                title: String(localized: Copy.behaviorTitle),
                selection: $settings.recordingThresholdBehavior,
                valueLabel: Copy.label(settings.recordingThresholdBehavior)
              ) {
                ForEach(RecordingThresholdBehavior.allCases, id: \.self) { value in
                  Text(Copy.label(value)).tag(value)
                }
              }
              .settingsArrivalFocusControl()
              .accessibilityLabel(Text(Copy.behaviorTitle))
            }
          }
        }
      }
    }
  }

  private var retentionControls: some View {
    @Bindable var settings = settings
    let showDictations =
      RecordingStorageMeter.showsDictationRetention(
        saving: settings.saveDictationRecordings, snapshot: usage?.latest
      ) || retention?.staged.map { RetentionKind.dictations.matches($0.change) } == true
    return VStack(alignment: .leading, spacing: DesignSpacing.md) {
      SettingsSectionHeading(map: .id(.sectionRecordings))
      BrandedSection {
        BrandedRow {
          SettingsRow(
            map: .id(.saveDictationRecordings), icon: "mic",
            help: RecordingsSettingsCopy.saveHelp, shortLine: .none
          ) {
            Toggle("", isOn: $settings.saveDictationRecordings)
              .labelsHidden()
              .toggleStyle(BrandedToggleStyle())
              .fixedSize()
              .accessibilityLabel(Text(RecordingsSettingsCopy.saveTitle))
          }
        }
        if showDictations {
          BrandedRow {
            SettingsRow(
              map: .id(.dictationRecordingRetention), icon: "clock",
              help: RecordingsSettingsCopy.keepHelp, shortLine: .none
            ) {
              SettingsMenuPicker(
                title: String(localized: RecordingsSettingsCopy.keepDictationsTitle),
                selection: Binding(
                  get: { settings.dictationRecordingRetention },
                  set: { choose(.dictations($0)) }),
                valueLabel: RecordingsSettingsCopy.label(settings.dictationRecordingRetention)
              ) {
                ForEach(DictationRecordingRetention.allCases, id: \.self) { value in
                  Text(RecordingsSettingsCopy.label(value)).tag(value)
                }
              }
              .settingsArrivalFocusControl()
              .accessibilityLabel(Text(RecordingsSettingsCopy.keepDictationsTitle))
            }
            .rowStatus { stagedStatus(for: .dictations) }
          }
        }
        BrandedRow(showDivider: false) {
          SettingsRow(
            map: .id(.meetingRecordingRetention), icon: "person.2",
            help: RecordingsSettingsCopy.keepMeetingsHelp, shortLine: .none
          ) {
            SettingsMenuPicker(
              title: String(localized: RecordingsSettingsCopy.keepMeetingsTitle),
              selection: Binding(
                get: { settings.meetingRecordingRetention },
                set: { choose(.meetings($0)) }),
              valueLabel: RecordingsSettingsCopy.label(settings.meetingRecordingRetention)
            ) {
              ForEach(MeetingRecordingRetention.allCases, id: \.self) { value in
                Text(RecordingsSettingsCopy.label(value)).tag(value)
              }
            }
            .settingsArrivalFocusControl()
            .accessibilityLabel(Text(RecordingsSettingsCopy.keepMeetingsTitle))
          }
          .rowStatus { stagedStatus(for: .meetings) }
        }
      }
    }
  }

  private var cleanup: some View {
    BrandedSection {
      BrandedRow(showDivider: false) {
        SettingsRow(
          map: .id(.deleteRecordings), icon: "internaldrive",
          resolvedHelp: Copy.deleteHelp
        ) {
          Button {
            deletionResult = nil
            reviewingAudio = true
          } label: {
            EnviousButtonLabel(Copy.review, size: .medium)
          }
          .settingsButton(shape: .roundedRect, size: .medium, isEnabled: !deleting)
        }
        .rowStatus { deletionStatus }
      }
    }
  }

  @ViewBuilder
  private var deletionStatus: some View {
    if deleting {
      ProgressView().controlSize(.small)
    } else if let deletionResult {
      Text(verbatim: deletionResult)
        .font(.stRowHelper)
        .foregroundStyle(.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  // Review is read-only. Each category has a separate destructive confirmation.
  private var reviewSheet: some View {
    let snapshot = usage?.latest
    return VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      Text(Copy.review).settingsRowTitle()
      Text(Copy.reviewNote).settingsReadingCopy()
      BrandedSection {
        BrandedRow {
          reviewButton(
            title: Copy.dictationAudio, part: snapshot?.dictations,
            available: transcripts?.recordings != nil,
            action: { confirmingDictationDeletion = true })
        }
        BrandedRow(showDivider: false) {
          reviewButton(
            title: Copy.meetingAudio, part: snapshot?.meetings,
            partial: (snapshot?.unmeasuredMeetingFolders ?? 0) > 0,
            available: meetings != nil,
            action: { confirmingMeetingDeletion = true })
        }
      }
      deletionStatus
      HStack {
        Spacer()
        Button {
          reviewingAudio = false
        } label: {
          EnviousButtonLabel(Copy.done, size: .medium)
        }
        .settingsButton(
          shape: .roundedRect, size: .medium, isEnabled: !deleting, shortcut: .cancelAction)
      }
    }
    .padding(DesignSpacing.xxl)
    .frame(width: 480)
    .fixedSize(horizontal: false, vertical: true)
    .interactiveDismissDisabled(deleting)
    .confirmationDialog(
      Text(RecordingsSettingsCopy.confirmDictationsTitle),
      isPresented: $confirmingDictationDeletion, titleVisibility: .visible
    ) {
      Button(role: .destructive) {
        deleteAllDictationRecordings()
      } label: {
        Text(RecordingsSettingsCopy.deleteDictationsAction)
      }
    } message: {
      Text(RecordingsSettingsCopy.confirmDictationsMessage)
    }
    .confirmationDialog(
      Text(RecordingsSettingsCopy.confirmMeetingsTitle),
      isPresented: $confirmingMeetingDeletion, titleVisibility: .visible
    ) {
      Button(role: .destructive) {
        deleteAllMeetingAudio()
      } label: {
        Text(RecordingsSettingsCopy.deleteMeetingsAction)
      }
    } message: {
      Text(RecordingsSettingsCopy.confirmMeetingsMessage)
    }
  }

  private func reviewButton(
    title: LocalizedStringResource, part: RecordingUsageSnapshot.Part?,
    partial: Bool = false, available: Bool, action: @escaping () -> Void
  ) -> some View {
    let empty = !partial && part?.bytes == 0
    return Button(action: action) {
      HStack(spacing: DesignSpacing.md) {
        VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
          Text(title).settingsRowLabel()
          Text(verbatim: Copy.reviewSize(part, partial: partial))
            .font(.stRowHelper)
            .foregroundStyle(.stTextSecondary)
        }
        Spacer(minLength: DesignSpacing.md)
        if !empty {
          Text(Copy.reviewDeletion).font(.stRowLabel)
          Image(systemName: "chevron.right").accessibilityHidden(true)
        }
      }
      .foregroundStyle(.stAccent)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(deleting || !available || empty)
  }

  /// The staged shorter keep period for one picker: its count, then Apply or Cancel.
  @ViewBuilder
  private func stagedStatus(for kind: RetentionKind) -> some View {
    if let staged = retention?.staged, kind.matches(staged.change) {
      VStack(alignment: .leading, spacing: DesignSpacing.md) {
        Text(verbatim: RecordingsSettingsCopy.preview(staged))
          .font(.stRowHelper)
          .foregroundStyle(.stTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: DesignSpacing.md) {
          Button(role: .destructive) {
            retention?.commitStaged()
          } label: {
            EnviousButtonLabel(RecordingsSettingsCopy.apply, size: .medium)
          }
          .settingsButton(.quiet, size: .medium, isEnabled: true)
          Button {
            preview.cancel(on: retention)
          } label: {
            EnviousButtonLabel(RecordingsSettingsCopy.cancel, size: .medium)
          }
          .settingsButton(.quiet, size: .medium, isEnabled: true)
        }
      }
    }
  }

  enum RetentionKind {
    case dictations
    case meetings

    func matches(_ change: RecordingRetention.RetentionChange) -> Bool {
      switch (self, change) {
      case (.dictations, .dictations), (.meetings, .meetings): true
      default: false
      }
    }
  }

  /// A longer period or "until I delete" applies at once; a shorter one is staged for Apply.
  private func choose(_ change: RecordingRetention.RetentionChange) {
    guard let retention else { return }
    preview.choose(change, on: retention)
  }

  private func deleteAllDictationRecordings() {
    guard !deleting, let recordings = transcripts?.recordings else { return }
    preview.cancel(on: retention)
    deleting = true
    deletionResult = nil
    Task {
      let result = await recordings.deleteAllRecordingsKeepingText()
      deletionResult = RecordingsSettingsCopy.dictationDeletionResult(result)
      deleting = false
      retention?.refresh()
    }
  }

  private func deleteAllMeetingAudio() {
    guard !deleting, let meetings else { return }
    preview.cancel(on: retention)
    deleting = true
    deletionResult = nil
    Task {
      let result = await meetings.deleteAllAudio()
      deletionResult = RecordingsSettingsCopy.meetingDeletionResult(result)
      deleting = false
      retention?.refresh()
    }
  }
}

/// Only complete measurements get a percentage. Above the threshold the bar
/// fills and keeps the real category ratio. Its caption can exceed 100%.
struct RecordingStorageMeter: View {
  let snapshot: RecordingUsageSnapshot?
  let threshold: RecordingStorageWarningThreshold
  private typealias Copy = RecordingsSettingsCopy

  struct Scale {
    let dictations: Double
    let meetings: Double
    let fraction: Double

    init?(_ snapshot: RecordingUsageSnapshot?, threshold: RecordingStorageWarningThreshold) {
      guard let snapshot, snapshot.isComplete, let total = snapshot.totalBytes,
        let dictationBytes = snapshot.dictations.bytes, let meetingBytes = snapshot.meetings.bytes
      else { return nil }
      let capacity = max(total, threshold.bytes ?? 0, 1)
      dictations = Double(dictationBytes) / Double(capacity)
      meetings = Double(meetingBytes) / Double(capacity)
      fraction = Double(total) / Double(threshold.bytes ?? capacity)
    }
  }

  /// Turning off saving only affects future recordings. Existing audio still expires.
  static func showsDictationRetention(saving: Bool, snapshot: RecordingUsageSnapshot?) -> Bool {
    saving || snapshot?.dictations.bytes != 0
  }

  var body: some View {
    let scale = Scale(snapshot, threshold: threshold)
    let caption = Copy.meterCaption(scale?.fraction, threshold: threshold)
    return VStack(alignment: .leading, spacing: DesignSpacing.xl) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.md) {
          headline.fixedSize()
          Spacer(minLength: 0)
          if let caption { Text(verbatim: caption).fixedSize() }
        }
        VStack(alignment: .leading, spacing: DesignSpacing.xs) {
          headline
          if let caption { Text(verbatim: caption) }
        }
      }
      if let scale, let snapshot,
        let dictations = snapshot.dictations.bytes, let meetings = snapshot.meetings.bytes
      {
        GeometryReader { proxy in
          HStack(spacing: 0) {
            Color.stAccent.frame(width: proxy.size.width * scale.dictations)
            Color.stTextSecondary.frame(width: proxy.size.width * scale.meetings)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(Color.stDivider)
          .clipShape(Capsule())
        }
        .frame(height: 10)
        .accessibilityHidden(true)
        ViewThatFits(in: .horizontal) {
          HStack(spacing: DesignSpacing.xxl) {
            legend(dictations: dictations, meetings: meetings)
          }.fixedSize()
          VStack(alignment: .leading, spacing: DesignSpacing.md) {
            legend(dictations: dictations, meetings: meetings)
          }
        }
        if let temporary = Copy.temporaryLine(snapshot) { Text(verbatim: temporary) }
      } else if let snapshot {
        ForEach(Copy.usageLines(snapshot), id: \.self) { line in
          Text(verbatim: line).fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .font(.stRowHelper)
    .foregroundStyle(.stTextSecondary)
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private var headline: some View {
    HStack(spacing: DesignSpacing.md) {
      Text(verbatim: Copy.usageSummary(snapshot))
        .settingsRowTitle()
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
      SettingsInfoButton(rowTitle: String(localized: Copy.storageSection), tooltip: Copy.usageHelp)
      {
        SettingsHelpText(text: Copy.usageHelp)
      }
    }
  }

  @ViewBuilder
  private func legend(dictations: Int64, meetings: Int64) -> some View {
    entry(Copy.keepDictationsTitle, color: .stAccent, bytes: dictations)
    entry(Copy.keepMeetingsTitle, color: .stTextSecondary, bytes: meetings)
  }

  private func entry(_ title: LocalizedStringResource, color: Color, bytes: Int64) -> some View {
    HStack(spacing: 6) {
      Circle().fill(color).frame(width: 9, height: 9).accessibilityHidden(true)
      Text(title)
      Text(verbatim: Copy.size(bytes)).settingsRowLabel()
    }
    .accessibilityElement(children: .combine)
  }
}

/// The page's one pending keep-period preview. Every new choice, Cancel and leaving the page
/// cancel the previous request and drop any staged change at once, so a count that had not
/// started yet, or is still running, can never bring an abandoned preview back.
@MainActor
final class RetentionPreviewRequest {
  private var task: Task<Void, Never>?

  /// Returns the earlier request this choice cancelled, so a caller (a test) can await it.
  @discardableResult
  func choose(
    _ change: RecordingRetention.RetentionChange, on retention: RecordingRetention
  ) -> Task<Void, Never>? {
    let cancelled = cancel(on: retention)
    guard retention.isShortening(change) else {
      retention.applyWithoutPreview(change)
      return cancelled
    }
    task = Task { [weak retention] in
      guard !Task.isCancelled, let retention else { return }
      await retention.stage(change)
    }
    return cancelled
  }

  /// Cancels the pending request and drops any staged change. Returns the cancelled request.
  @discardableResult
  func cancel(on retention: RecordingRetention?) -> Task<Void, Never>? {
    let cancelled = task
    cancelled?.cancel()
    task = nil
    retention?.undoStaged()
    return cancelled
  }
}

/// The Recordings page's words, one owner for the view, the Settings Map and tests.
enum RecordingsSettingsCopy {
  static let recordingsSection = LocalizedStringResource(
    "Keep audio",
    comment: "App Settings, Recordings: section heading for saving and keeping recordings.")
  static let storageSection = LocalizedStringResource(
    "Audio storage", comment: "App Settings, Recordings: section heading for disk use and deletion."
  )

  static let saveTitle = LocalizedStringResource(
    "Save new dictation audio", comment: "App Settings, Recordings: switch title.")
  static let saveHelp = LocalizedStringResource(
    "Turn this off to stop saving audio for new dictations. Existing recordings stay on this Mac and still follow your retention settings.",
    comment: "App Settings, Recordings: help for Save dictation recordings.")

  static let keepDictationsTitle = LocalizedStringResource(
    "Dictations", comment: "App Settings, Recordings: picker title.")
  static let keepHelp = LocalizedStringResource(
    "A shorter period shows how many recordings would be removed before you apply it. Your text stays. Recordings marked to keep in History are protected from automatic cleanup.",
    comment: "App Settings, Recordings: help for Keep dictation recordings.")

  static let keepMeetingsTitle = LocalizedStringResource(
    "Meetings", comment: "App Settings, Recordings: picker title.")
  static let keepMeetingsHelp = LocalizedStringResource(
    "Meeting text, notes and summaries stay. Active recordings and transcriptions keep their audio. Removing audio prevents you from transcribing the meeting again.",
    comment: "App Settings, Recordings: help for Keep meeting audio.")

  static let usageTitle = LocalizedStringResource(
    "Storage used", comment: "App Settings, Recordings: row title for how much disk recordings use."
  )
  static var usageHelp: String {
    String(
      localized:
        "The bar compares saved audio with your warning threshold. With warnings off it shows each category’s share of the audio. Text, notes, summaries and crash recovery audio are excluded.",
      comment: "App Settings, Recordings: help for Storage used.")
  }

  static let thresholdTitle = LocalizedStringResource(
    "Warn me at",
    comment: "App Settings, Recordings: picker title. A warning, never a limit.")
  static let thresholdHelp = LocalizedStringResource(
    "EnviousWispr keeps recording after you reach the warning threshold.",
    comment: "App Settings, Recordings: help for Storage warning threshold.")

  static let behaviorTitle = LocalizedStringResource(
    "When exceeded",
    comment:
      "App Settings, Recordings: picker title for what happens over the storage warning threshold.")
  static func behaviorSummary(_ behavior: RecordingThresholdBehavior) -> String {
    switch behavior {
    case .ask:
      String(localized: "Ask before removing audio.", comment: "Storage warning in manual mode.")
    case .removeOldestDictations:
      String(
        localized: "Automatic cleanup excludes kept recordings and meeting audio.",
        comment: "Storage warning in automatic mode.")
    }
  }

  static var behaviorHelp: String {
    String(
      localized:
        "Removing automatically only removes dictation recordings you did not keep, oldest first. Kept recordings and meeting audio are never removed, so they can keep storage above the threshold.",
      comment: "App Settings, Recordings: help for Past the threshold.")
  }

  static let deleteTitle = LocalizedStringResource(
    "Free up space", comment: "App Settings, Recordings: row title for the delete-all buttons.")
  static let deleteShort = LocalizedStringResource(
    "Text, meeting notes and summaries stay.",
    comment: "App Settings, Recordings: short line under Delete recordings.")
  static var deleteHelp: String {
    String(
      localized:
        "Deleting removes audio only, including recordings you marked to keep. It can't be undone.",
      comment: "App Settings, Recordings: help for Delete recordings.")
  }
  static let review = LocalizedStringResource(
    "Review audio", comment: "Open the audio cleanup sheet.")
  static let reviewNote = LocalizedStringResource(
    "Text, notes and summaries stay. Removing audio cannot be undone.",
    comment: "Audio cleanup, before choosing a category.")
  static let dictationAudio = LocalizedStringResource(
    "Dictation recordings", comment: "Audio cleanup, dictation category.")
  static let meetingAudio = LocalizedStringResource(
    "Meeting audio", comment: "Audio cleanup, meetings category.")
  static let reviewDeletion = LocalizedStringResource(
    "Review deletion", comment: "Audio cleanup, open the final confirmation.")
  static let done = LocalizedStringResource("Done", comment: "Close audio cleanup.")

  static func reviewSize(_ part: RecordingUsageSnapshot.Part?, partial: Bool) -> String {
    guard let part else { return usageSummary(nil) }
    guard let bytes = part.bytes else {
      return String(localized: "Size unavailable", comment: "Audio cleanup, size unknown.")
    }
    if partial {
      return String(localized: "At least \(size(bytes))", comment: "Audio cleanup, lower bound.")
    }
    if bytes == 0 {
      return String(localized: "No audio", comment: "Audio cleanup, empty category.")
    }
    return size(bytes)
  }

  static let deleteDictationsAction = LocalizedStringResource(
    "Delete all dictation recordings", comment: "App Settings, Recordings: button.")
  static let deleteMeetingsAction = LocalizedStringResource(
    "Delete all meeting audio", comment: "App Settings, Recordings: button.")
  static let confirmDictationsTitle = LocalizedStringResource(
    "Delete all dictation recordings?", comment: "App Settings, Recordings: confirmation title.")
  static let confirmDictationsMessage = LocalizedStringResource(
    "Every dictation's audio is deleted, including kept recordings. The text stays. This can't be undone.",
    comment: "App Settings, Recordings: confirmation message.")
  static let confirmMeetingsTitle = LocalizedStringResource(
    "Delete all meeting audio?", comment: "App Settings, Recordings: confirmation title.")
  static let confirmMeetingsMessage = LocalizedStringResource(
    "Every meeting's audio is deleted. Meetings, their text, notes and summaries stay. A meeting that is recording or being transcribed keeps its audio. This can't be undone.",
    comment: "App Settings, Recordings: confirmation message.")

  static let apply = LocalizedStringResource(
    "Apply", comment: "App Settings, Recordings: applies a shorter keep period after its preview.")
  static let cancel = LocalizedStringResource(
    "Cancel", comment: "App Settings, Recordings: keeps the current keep period.")

  // MARK: - Choices

  static func label(_ value: DictationRecordingRetention) -> String {
    switch value {
    case .day1: String(localized: "1 day", comment: "App Settings, Recordings: keep period choice.")
    case .day7:
      String(localized: "7 days", comment: "App Settings, Recordings: keep period choice.")
    case .day30:
      String(localized: "30 days", comment: "App Settings, Recordings: keep period choice.")
    case .forever: untilDeleted
    }
  }

  static func label(_ value: MeetingRecordingRetention) -> String {
    switch value {
    case .day30:
      String(localized: "30 days", comment: "App Settings, Recordings: keep period choice.")
    case .day90:
      String(localized: "90 days", comment: "App Settings, Recordings: keep period choice.")
    case .forever: untilDeleted
    }
  }

  static var untilDeleted: String {
    String(
      localized: "Until I delete them",
      comment: "App Settings, Recordings: keep period choice with no automatic removal.")
  }

  static func label(_ value: RecordingStorageWarningThreshold) -> String {
    switch value {
    case .gb1:
      String(
        localized: "1 GB", comment: "App Settings, Recordings: storage warning threshold choice.")
    case .gb2:
      String(
        localized: "2 GB", comment: "App Settings, Recordings: storage warning threshold choice.")
    case .gb5:
      String(
        localized: "5 GB", comment: "App Settings, Recordings: storage warning threshold choice.")
    case .none:
      String(
        localized: "No warning",
        comment: "App Settings, Recordings: storage warning threshold choice: never warn.")
    }
  }

  static func label(_ value: RecordingThresholdBehavior) -> String {
    switch value {
    case .ask:
      String(
        localized: "Ask me to free space",
        comment: "App Settings, Recordings: threshold behavior choice.")
    case .removeOldestDictations:
      String(
        localized: "Remove oldest dictation recordings",
        comment: "App Settings, Recordings: threshold behavior choice.")
    }
  }

  // MARK: - Preview, usage and results

  static func preview(_ staged: RecordingRetention.RetentionPreview) -> String {
    let period: String
    switch staged.change {
    case .dictations(let value): period = label(value)
    case .meetings(let value): period = label(value)
    }
    guard let count = staged.recordingsToRemove else {
      return String(
        localized: "Keep for \(period)? The recordings this removes can't be counted right now.",
        comment: "App Settings, Recordings: preview of a shorter keep period. %@ is the period.")
    }
    switch count {
    case 0:
      return String(
        localized: "Keep for \(period)? No recording is old enough to be removed now.",
        comment: "App Settings, Recordings: preview of a shorter keep period. %@ is the period.")
    case 1:
      return String(
        localized: "Keep for \(period)? 1 recording is older and will be removed. Its text stays.",
        comment: "App Settings, Recordings: preview of a shorter keep period. %@ is the period.")
    default:
      return String(
        localized:
          "Keep for \(period)? \(count) recordings are older and will be removed. Their text stays.",
        comment:
          "App Settings, Recordings: preview of a shorter keep period. %1$@ is the period, %2$lld how many recordings, more than one."
      )
    }
  }

  static func size(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
  }

  static func meterCaption(_ fraction: Double?, threshold: RecordingStorageWarningThreshold)
    -> String?
  {
    guard let fraction else { return nil }
    guard threshold != .none else {
      return String(localized: "Warnings off", comment: "Audio storage, no warning threshold.")
    }
    let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
    return String(
      localized: "\(percent) of the \(label(threshold)) warning threshold",
      comment: "Audio storage, percent of warning threshold. %1$@ is a percentage, %2$@ a size.")
  }

  /// The usage row's short line: the total, a lower bound, or why there is none.
  static func usageSummary(_ snapshot: RecordingUsageSnapshot?) -> String {
    guard let snapshot else {
      return String(
        localized: "Measuring…", comment: "App Settings, Recordings: storage use is being measured."
      )
    }
    guard let total = snapshot.totalBytes else {
      return String(
        localized: "Couldn't be fully measured",
        comment:
          "App Settings, Recordings: short line when part of the storage use could not be measured."
      )
    }
    if snapshot.isComplete {
      return String(
        localized: "\(size(total)) used",
        comment:
          "App Settings, Recordings: short line with the total disk used by recordings. %@ is a size."
      )
    }
    return String(
      localized: "At least \(size(total)) in total",
      comment:
        "App Settings, Recordings: short line with a lower bound for the disk used by recordings. %@ is a size."
    )
  }

  /// What the usage row says. Loading, failed and partial measurements stay distinct; unknown
  /// bytes are never shown as zero, nor a partial total as complete.
  static func usageLines(_ snapshot: RecordingUsageSnapshot?) -> [String] {
    guard let snapshot else {
      return [
        String(
          localized: "Measuring…",
          comment: "App Settings, Recordings: storage use is being measured.")
      ]
    }
    var lines: [String] = []
    switch snapshot.dictations {
    case .measured:
      lines.append(
        String(
          localized: "Dictation recordings: about \(size(snapshot.dictations.bytes ?? 0))",
          comment: "App Settings, Recordings: disk used by dictation recordings. %@ is a size."))
    case .failed:
      lines.append(
        String(
          localized: "Dictation recordings: couldn't be measured",
          comment: "App Settings, Recordings: dictation storage could not be measured."))
    }
    switch snapshot.meetings {
    case .measured where snapshot.unmeasuredMeetingFolders > 0:
      lines.append(
        String(
          localized:
            "Meeting audio: at least \(size(snapshot.meetings.bytes ?? 0)); some meetings couldn't be measured",
          comment: "App Settings, Recordings: a lower bound for meeting audio. %@ is a size."))
    case .measured:
      lines.append(
        String(
          localized: "Meeting audio: about \(size(snapshot.meetings.bytes ?? 0))",
          comment: "App Settings, Recordings: disk used by meeting audio. %@ is a size."))
    case .failed:
      lines.append(
        String(
          localized: "Meeting audio: couldn't be measured",
          comment: "App Settings, Recordings: meeting storage could not be measured."))
    }
    if let temporary = temporaryLine(snapshot) { lines.append(temporary) }
    return lines
  }

  static func temporaryLine(_ snapshot: RecordingUsageSnapshot) -> String? {
    var temporary: Int64 = 0
    for part in [snapshot.dictations, snapshot.meetings] {
      if case .measured(_, let bytes) = part { temporary += bytes }
    }
    guard temporary > 0 else { return nil }
    return String(
      localized: "Includes about \(size(temporary)) still being saved",
      comment: "App Settings, Recordings, part of the storage use is still being written.")
  }

  static func dictationDeletionResult(_ result: DictationRecordings.BulkDeletion) -> String {
    guard result.failed else {
      return result.removed == 1
        ? String(
          localized: "Deleted 1 dictation recording. The text stays.",
          comment:
            "App Settings, Recordings: result of Delete all dictation recordings, one recording.")
        : String(
          localized: "Deleted \(result.removed ?? 0) dictation recordings. The text stays.",
          comment:
            "App Settings, Recordings: result of Delete all dictation recordings. %lld is how many, not one."
        )
    }
    if let remaining = result.remaining, remaining > 0 {
      return String(
        localized: "\(remaining) dictation recordings couldn't be deleted. Try again.",
        comment:
          "App Settings, Recordings: some recordings remain after Delete all. %lld is how many.")
    }
    return String(
      localized: "Some dictation recordings couldn't be deleted completely. Try again.",
      comment:
        "App Settings, Recordings: Delete all failed part-way, or what is left could not be counted."
    )
  }

  static func meetingDeletionResult(_ result: MeetingCoordinator.BulkAudioDeletion) -> String {
    var parts = [
      result.removed == 1
        ? String(
          localized: "Deleted the audio of 1 meeting.",
          comment: "App Settings, Recordings: result of Delete all meeting audio, one meeting.")
        : String(
          localized: "Deleted the audio of \(result.removed) meetings.",
          comment:
            "App Settings, Recordings: result of Delete all meeting audio. %lld is how many, not one."
        )
    ]
    if result.skipped > 0 {
      parts.append(
        String(
          localized: "Meetings in use kept their audio: \(result.skipped).",
          comment:
            "App Settings, Recordings: meetings in use (recording, transcribing, saving) that Delete all meeting audio left alone. %lld is how many."
        ))
    }
    if result.failed > 0 {
      parts.append(
        String(
          localized: "Meeting audio that couldn't be deleted: \(result.failed). Try again.",
          comment:
            "App Settings, Recordings: meetings whose audio could not be deleted. %lld is how many."
        ))
    }
    return parts.joined(separator: " ")
  }
}

/// The storage warning's words, shared by Settings and the History banner.
enum RecordingStorageWarningCopy {
  static func text(_ warning: RecordingRetention.StorageWarning) -> String {
    switch warning {
    case .overThreshold(let total, let threshold):
      String(
        localized:
          "Recordings use about \(RecordingsSettingsCopy.size(total)), more than your \(RecordingsSettingsCopy.size(threshold)) storage warning threshold.",
        comment: "Recordings storage warning (Ask mode). %1$@ is the size used, %2$@ the threshold."
      )
    case .cannotReachThreshold(let total, let threshold):
      String(
        localized:
          "Recordings still use about \(RecordingsSettingsCopy.size(total)), more than your \(RecordingsSettingsCopy.size(threshold)) storage warning threshold. Kept recordings and meeting audio are never removed to free space.",
        comment:
          "Recordings storage warning (automatic mode could not get below). %1$@ used, %2$@ threshold."
      )
    case .usageUnknown:
      String(
        localized:
          "Recording storage couldn't be fully measured. Automatic removal to free space is paused.",
        comment: "Recordings storage warning: usage could not be measured.")
    }
  }

  static let openSettings = LocalizedStringResource(
    "Open Recordings settings",
    comment: "History: button on the storage warning that opens App Settings > Recordings.")
}

/// History's compact storage warning, above the diary. Its button opens App Settings > Recordings.
struct RecordingStorageBanner: View {
  @Environment(RecordingRetention.self) private var retention: RecordingRetention?
  @Environment(NavigationCoordinator.self) private var navigation
  @State private var firstShownWarning: RecordingRetention.StorageWarning?

  var body: some View {
    let candidate = retention?.historyWarning
    let display = candidate.map { current in
      guard let firstShownWarning,
        RecordingRetention.canKeepHistoryWarningText(firstShownWarning, for: current)
      else { return current }
      return firstShownWarning
    }
    Group {
      if let warning = display {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.lg) {
          Image(systemName: "externaldrive.badge.exclamationmark")
            .foregroundStyle(.stWarning)
            .accessibilityHidden(true)
          Text(verbatim: RecordingStorageWarningCopy.text(warning))
            .font(.stBody)
            .foregroundStyle(.stTextPrimary)
            .fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 0)
          Button {
            navigation.request(.appSettings(.recordings))
          } label: {
            EnviousButtonLabel(RecordingStorageWarningCopy.openSettings, size: .medium)
          }
          .settingsButton(.quiet, size: .medium, isEnabled: true)
          .accessibilityIdentifier("history.recordingStorage.openSettings")
        }
        .padding(DesignSpacing.xl)
        .background(
          Color.stWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: DesignRadius.lg)
        )
        .accessibilityElement(children: .contain)
        .padding(.horizontal, DesignSpacing.xl)
        .padding(.top, DesignSpacing.md)
      }
    }
    // Keep the same text from rewrapping when the live size changes during this visit.
    .onChange(of: candidate, initial: true) { firstShownWarning = display }
    .onDisappear { firstShownWarning = nil }
  }
}
