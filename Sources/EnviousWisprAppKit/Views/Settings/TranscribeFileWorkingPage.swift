import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPipeline
import Foundation
import SwiftUI

// #2918 (founder, 2026-09-13 23:16): "We have so much dead space now once the actual file
// processing starts. Let's use all that dead space." The Working step is a full page: a moving
// scene and the file's timeline, then the step rows beside the live counts. No transcript words
// while it runs (#2817's "hide the work" stands): the page shows what the run knows about itself.

/// The live counts on the Working page, as a pure value: each one a value the coordinator already
/// holds, or the progress plumbing adds. Every number is either known or absent, never
/// invented: a count the run has not reached yet is `nil` and its cell shows a dash.
struct WorkingPageModel: Equatable {
  struct Count: Equatable, Identifiable {
    enum Kind: Equatable { case transcribed, speakers, sections, words }
    let kind: Kind
    let label: String
    /// "12 of 100 min", "2", "8 of 14", "1,204", or nil before the run knows.
    let value: String?
    var id: Kind { kind }
  }

  let counts: [Count]
  /// The minutes reached on their own, "12 min", for the large number; the transcribed count's
  /// value says them over the total, for the transcribing row.
  let minutesReached: String?

  /// The counts, in the order the page's grid reads them.
  ///
  /// - `transcribedSeconds` / `fileSeconds`: minutes reached over the file's length, from the
  ///   transcribing fraction while the engine runs; the whole length once the transcript is in.
  /// - `speakersFound`: the coordinator's post-assembly count (`speakersFoundForDisplay`:
  ///   labeled gives the count, a single voice is 1, a failed or downgraded step is unknown).
  /// - `sectionsDone` / `sectionsTotal`: the cleaning counter.
  /// - `words`: the raw transcript's word count once it is in hand.
  static func make(
    fileSeconds: Double, transcribingFraction: Double?, transcriptLanded: Bool,
    speakersFound: Int?, sectionsDone: Int?, sectionsTotal: Int?, words: Int?
  ) -> WorkingPageModel {
    // The same whole minutes the file's length shows (`durationText`), so "1 of 1 min" sits
    // under "1 min" for a 90-second file. Under a minute the count is the length itself
    // once the transcript is in, and nothing before.
    let totalMinutes = FileImportCoordinator.wholeMinutes(fileSeconds)
    let transcribed: String?
    var minutesReached: String?
    if transcriptLanded {
      minutesReached =
        totalMinutes > 0
        ? minutesAlone(totalMinutes) : FileImportCoordinator.durationText(fileSeconds)
      transcribed =
        totalMinutes > 0
        ? minutesOf(totalMinutes, totalMinutes) : FileImportCoordinator.durationText(fileSeconds)
    } else if let fraction = transcribingFraction, totalMinutes > 0 {
      let reached = min(totalMinutes, Int(min(max(fraction, 0), 1) * fileSeconds / 60))
      transcribed = minutesOf(reached, totalMinutes)
      minutesReached = minutesAlone(reached)
    } else {
      transcribed = nil
    }
    let speakerValue = speakersFound.map { "\($0)" }
    let sections: String?
    if let sectionsTotal, sectionsTotal > 0 {
      sections = String(
        localized:
          "\(String(min(max(sectionsDone ?? 0, 0), sectionsTotal))) of \(String(sectionsTotal))",
        comment:
          "Transcribe a File, Working page: sections cleaned. The first %@ is done, the second the total."
      )
    } else {
      sections = nil
    }
    let wordsValue = words.map { $0.formatted(.number.grouping(.automatic)) }
    return WorkingPageModel(
      counts: [
        Count(
          kind: .transcribed,
          label: String(
            localized: "Transcribed",
            comment: "Transcribe a File, Working page: a live count's label."), value: transcribed),
        Count(
          kind: .words,
          label: String(
            localized: "Words",
            comment: "Transcribe a File, Working page: a live count's label."), value: wordsValue),
        Count(
          kind: .speakers,
          label: String(
            localized: "Speakers found",
            comment: "Transcribe a File, Working page: a live count's label."), value: speakerValue),
        Count(
          kind: .sections,
          label: String(
            localized: "Sections cleaned",
            comment: "Transcribe a File, Working page: a live count's label."), value: sections),
      ],
      minutesReached: minutesReached)
  }

  /// "63 min": the large number stays in minutes past an hour, as the row beside it counts.
  private static func minutesAlone(_ minutes: Int) -> String {
    String(
      localized: "\(minutes) min",
      comment:
        "Transcribe a File: a length under an hour. %lld is minutes; min abbreviates minutes.")
  }

  /// "12 of 100 min": minutes transcribed over the file's whole minutes.
  static func minutesOf(_ reached: Int, _ total: Int) -> String {
    String(
      localized: "\(String(reached)) of \(String(total)) min",
      comment:
        "Transcribe a File, Working page: minutes transcribed. The first %@ is done, the second the total; min abbreviates minutes."
    )
  }
}

/// The page's pinned header: the run's title, the file, and Stop, which no window size hides.
struct TranscribeFileWorkingHeader: View {
  let totalSeconds: Double
  /// The cleanup's time left, when it has a pace.
  let secondsLeft: Double?
  let generation: Int
  let subtitle: String
  /// The run's title, which remembers the lowest time left it has shown.
  @Binding var title: WorkingTitle
  let onStop: () -> Void

  var body: some View {
    HStack(spacing: DesignSpacing.xxl) {
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        TranscribeFilePageTitle(
          title: title.text(
            totalSeconds: totalSeconds, secondsLeft: secondsLeft, generation: generation),
          subtitle: nil, trailing: EmptyView())
        Text(verbatim: subtitle)
          .font(.stPageSubtitle)
          .foregroundStyle(Color.stTextSecondary)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      Button(action: onStop) {
        EnviousButtonLabel("Stop", size: .large, systemImage: "stop")
      }
      .settingsButton(.outlined, shape: .roundedRect, size: .large, isEnabled: true)
      .fixedSize()
    }
    .onChange(of: secondsLeft, initial: true) { _, left in
      title.observe(secondsLeft: left, generation: generation)
    }
  }
}

/// The live counts, two by two. A count the run does not know yet is a dash, never zero.
struct TranscribeFileWorkingNumbers: View {
  let model: WorkingPageModel

  @Environment(\.transcribeFilePageSize) private var size

  var body: some View {
    BrandedSection {
      VStack(spacing: 0) {
        pair(model.counts.prefix(2))
        Divider()
        pair(model.counts.dropFirst(2))
      }
      .frame(maxHeight: .infinity)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(
      String(
        localized: "So far",
        comment: "VoiceOver, Transcribe a File, Working page: the group of live counts."))
  }

  private func pair(_ counts: ArraySlice<WorkingPageModel.Count>) -> some View {
    HStack(spacing: 0) {
      ForEach(counts) { count in
        if count.kind != counts.first?.kind { Divider() }
        cell(count)
      }
    }
    .frame(maxHeight: .infinity)
  }

  private func cell(_ count: WorkingPageModel.Count) -> some View {
    let shown = count.kind == .transcribed ? model.minutesReached : count.value
    return VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      Text(verbatim: shown ?? "–")
        .font(size.isShort ? .stPageTitleShort : .stPageTitle)
        .monospacedDigit()
        .foregroundStyle(shown == nil ? Color.stTextTertiary : Color.stTextPrimary)
      Text(verbatim: count.label)
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, DesignSpacing.lg)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(
      count.value.map {
        String(
          localized: "\(count.label), \($0)",
          comment:
            "VoiceOver, Transcribe a File: a live count. The first %@ is its label, the second its value."
        )
      }
        ?? String(
          localized: "\(count.label), not yet known",
          comment:
            "VoiceOver, Transcribe a File: a live count with no value yet. %@ is its label."
        ))
  }
}

extension TranscribeFileView {
  func workingPage(_ size: TranscribeFilePageSize) -> some View {
    // #2817: no transcript words here (founder, 2026-09-13: hide the work). The finished
    // parts, the raw queue and the live document that used to grow under the step card are gone:
    // on a two-hour file the page grew by 500 words each time a part landed and the user read
    // their meeting twice. The transcript appears once, at Done. The lips move so the page is
    // visibly alive between sections (finding 3). No separate speaker line either (founder,
    // 2026-09-13: the bar plus a "Finding speakers" spinner read as two jobs): the speaker
    // step is one of the card's own steps, and Stop cancels it with the rest.
    let model = WorkingStepModel.make(
      state: coordinator.state, phase: coordinator.phase,
      speakerStepState: coordinator.speakerStepState,
      transcribingFraction: coordinator.transcribingFraction,
      fileSeconds: coordinator.file?.seconds ?? 0,
      reportsProgress: pathSpeech.model.reportsTranscriptionProgress)
    return VStack(spacing: 0) {
      // In the middle of a window with room for all of it. In a smaller one the title and Stop
      // stay in sight and the rest scrolls under them.
      ViewThatFits(in: .vertical) {
        VStack(spacing: 0) {
          workingHeader(size, model: model)
          pageColumn { if let model { workingContent(size, model: model) } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        VStack(spacing: 0) {
          workingHeader(size, model: model)
          pageScroll { if let model { workingContent(size, model: model) } }
        }
      }
      pageFooter(size) {
        HStack(spacing: DesignSpacing.md) {
          Image(systemName: "mic.slash").accessibilityHidden(true)
          if size.isNarrow {
            Text(
              "Dictation is paused",
              comment: "Transcribe a File, Working step: the footer in a narrow window.")
          } else {
            Text("Dictation is paused until this is done")
          }
        }
        .font(.stBody)
        .foregroundStyle(Color.stWarning)
        .accessibilityElement(children: .combine)
      }
    }
    // Each step has its own pace (#2918): the transcribing row lands audio seconds, the
    // cleaning row lands sections. The pace starts over when the active step changes and
    // when the document does (a re-polish restarts the numbering). Out here, so that a window
    // changing size does not start it over.
    .onChange(of: coordinator.generation, initial: true) { _, _ in pace = SectionPace() }
    .onChange(of: model?.active?.kind, initial: true) { _, kind in
      pace = SectionPace(minimumLandings: kind == .transcribing ? 3 : 1)
    }
    .onChange(of: model.flatMap { paceUnits(for: $0) }, initial: true) { _, units in
      if let units { pace.observe(sectionsDone: units, at: Date()) }
    }
  }

  /// #5414, #2927: the estimate is per engine, for the file's own model (`pathSpeech`).
  private var workingTotalSeconds: Double {
    let seconds = coordinator.file?.seconds ?? 0
    return coordinator.isCleaningAgain
      ? FileImportCoordinator.cleaningSeconds(audioSeconds: seconds, polishing: estimatePolishes)
      : FileImportCoordinator.estimateSeconds(
        audioSeconds: seconds, model: pathSpeech.model, polishing: estimatePolishes)
  }

  private func workingHeader(_ size: TranscribeFilePageSize, model: WorkingStepModel?) -> some View
  {
    let seconds = coordinator.file?.seconds ?? 0
    return TranscribeFileWorkingHeader(
      totalSeconds: workingTotalSeconds,
      secondsLeft: WorkingTitle.secondsLeft(
        active: model?.active?.kind, state: coordinator.state, pace: pace),
      generation: coordinator.generation,
      subtitle:
        "\(coordinator.file?.name ?? "") · \(FileImportCoordinator.durationText(seconds))",
      title: Binding(
        get: { coordinator.workingTitle }, set: { coordinator.workingTitle = $0 }),
      onStop: { coordinator.stop() }
    )
    .frame(maxWidth: Self.pageColumnWidth)
    .padding(.horizontal, SettingsLayout.contentH)
    .padding(.top, size.isShort ? DesignSpacing.md : DesignSpacing.xxxl)
    .frame(maxWidth: .infinity)
  }

  @ViewBuilder
  private func workingContent(_ size: TranscribeFilePageSize, model: WorkingStepModel) -> some View
  {
    let counts = workingPageModel
    let cleaning = sectionCount
    let fileSeconds = coordinator.file?.seconds ?? 0
    let timeline = TranscribeFileTimelineModel.make(
      transcribingFraction: coordinator.transcribingFraction,
      transcriptLanded: coordinator.hasDocument, spans: coordinator.speakerSpansForDisplay,
      cleaningFraction: cleaning.map { Double($0.done) / Double($0.total) },
      fileSeconds: fileSeconds, reportsProgress: pathSpeech.model.reportsTranscriptionProgress)
    let rows = TranscribeFileWorkingCard(
      model: model, remainingText: remainingText(for: model),
      stepStartedAt: coordinator.stepStartedAt,
      transcribed: counts.counts.first { $0.kind == .transcribed }?.value,
      speakersFound: coordinator.speakersFoundForDisplay, sections: cleaning)

    BrandedSection {
      VStack(spacing: DesignSpacing.xl) {
        TranscribeFileWorkingScene(
          parts: timeline.parts, isCleaning: cleaning != nil,
          hasOneVoice: TranscribeFileWorkingScene.hasOneVoice(
            step: coordinator.speakerStepState,
            speakersFound: coordinator.speakersFoundForDisplay))
        TranscribeFileTimeline(model: timeline, fileSeconds: fileSeconds)
      }
      .padding(.horizontal, DesignSpacing.xxl)
      .padding(.vertical, DesignSpacing.xl)
    }

    // The column's own width (`pageScroll`): the rows get the wider share beside the numbers.
    let column = min(Self.pageColumnWidth, size.width - 2 * SettingsLayout.contentH)
    if column >= 720 {
      HStack(alignment: .top, spacing: DesignSpacing.xxl) {
        rows
        TranscribeFileWorkingNumbers(model: counts)
          .frame(width: (column - DesignSpacing.xxl) / 2.45)
      }
      .fixedSize(horizontal: false, vertical: true)
    } else {
      rows
      TranscribeFileWorkingNumbers(model: counts)
    }
  }

  /// The cleanup's counter, only while it has one.
  private var sectionCount: (done: Int, total: Int)? {
    guard case .polishing(let done, let total) = coordinator.state, total > 0 else { return nil }
    return (done, total)
  }

  /// The live counts, from values the coordinator already holds.
  private var workingPageModel: WorkingPageModel {
    let sections = sectionCount
    return WorkingPageModel.make(
      fileSeconds: coordinator.file?.seconds ?? 0,
      transcribingFraction: coordinator.transcribingFraction,
      transcriptLanded: coordinator.hasDocument,
      speakersFound: coordinator.speakersFoundForDisplay,
      sectionsDone: sections?.done, sectionsTotal: sections?.total,
      words: coordinator.hasDocument ? coordinator.wordCount : nil)
  }

  /// What the active row has landed, in its own unit: sections cleaned, or audio seconds
  /// transcribed. Nil when the row has no honest number.
  private func paceUnits(for model: WorkingStepModel) -> Int? {
    guard let row = model.active, let fraction = row.fraction else { return nil }
    switch row.kind {
    case .cleaning:
      if case .polishing(let done, _) = coordinator.state { return done }
      return nil
    case .transcribing:
      guard let seconds = coordinator.file?.seconds, seconds > 0 else { return nil }
      return Int(fraction * seconds)
    case .findingSpeakers:
      return nil
    }
  }

  /// "about 3 minutes left" for the active row once its pace has enough landings; nil before.
  private func remainingText(for model: WorkingStepModel) -> String? {
    // #5414: a model with no progress says how long it usually takes for this file instead.
    if let row = model.active, row.countsTime {
      return coordinator.usualTranscriptionText(model: pathSpeech.model)
    }
    guard let row = model.active, let units = paceUnits(for: model) else { return nil }
    switch row.kind {
    case .cleaning:
      guard case .polishing(_, let total) = coordinator.state,
        let left = pace.secondsLeft(sectionsDone: units, sectionsTotal: total)
      else { return nil }
      return coordinator.workingTitle.timeLeft(
        totalSeconds: workingTotalSeconds, secondsLeft: left, generation: coordinator.generation
      ).map(ImportEstimateWording.left)
    case .transcribing:
      guard let seconds = coordinator.file?.seconds else { return nil }
      return pace.remainingText(sectionsDone: units, sectionsTotal: Int(seconds))
    case .findingSpeakers:
      return nil
    }
  }
}
