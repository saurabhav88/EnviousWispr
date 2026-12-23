import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPipeline
import Foundation
import SwiftUI

// #2918 (founder, 2026-09-13 23:16): "We have so much dead space now once the actual file
// processing starts. Let's use all that dead space." The Working step is a full page: the step
// list with its bars at the top, a summary of the file under it, then the live counts as the
// run learns them. No transcript words while it runs (#2817's "hide the work" stands): the
// page shows what the run knows about itself.

/// Everything on the Working page below the step list, as a pure value: the file summary
/// (fixed for the run) and the live counts (each one a value the coordinator already
/// holds, or the progress plumbing adds). Every number is either known or absent, never
/// invented: a count the run has not reached yet is `nil` and the row shows a dash.
struct WorkingPageModel: Equatable {
  struct Summary: Equatable {
    let fileName: String
    /// "48 min" / "1 hr 12 min", the coordinator's own duration text.
    let length: String
    /// #5414: the speech model's name, as the file's model list shows it ("Cohere Large").
    let engine: String
    /// The polisher's display name, or "None".
    let polisher: String
    /// The pre-run line, "about 3 minutes".
    let estimate: String
  }

  struct Count: Equatable, Identifiable {
    enum Kind: Equatable { case transcribed, speakers, sections, words }
    let kind: Kind
    let label: String
    /// "12 of 100 min", "2", "8 of 14", "1,204", or nil before the run knows.
    let value: String?
    var id: Kind { kind }
  }

  let summary: Summary
  let counts: [Count]

  /// The counts, top to bottom, in the order the run produces them.
  ///
  /// - `transcribedSeconds` / `fileSeconds`: minutes reached over the file's length, from the
  ///   transcribing fraction while the engine runs; the whole length once the transcript is in.
  /// - `speakersFound`: the coordinator's post-assembly count (`speakersFoundForDisplay`:
  ///   labeled gives the count, a single voice is 1, a failed or downgraded step is unknown).
  /// - `sectionsDone` / `sectionsTotal`: the cleaning counter.
  /// - `words`: the raw transcript's word count once it is in hand.
  /// - `polisherEGOneSize`: the EG-1 size the run froze, nil for every other provider and for a frozen
  ///   size this build did not know (#5442; the Polish row then reads plain "EG-1").
  static func make(
    fileName: String, fileSeconds: Double, model: SpeechModelID, polisher: LLMProvider,
    polisherEGOneSize: EGOneSize?, estimate: String, transcribingFraction: Double?, transcriptLanded: Bool,
    speakersFound: Int?, sectionsDone: Int?, sectionsTotal: Int?, words: Int?
  ) -> WorkingPageModel {
    // The same whole minutes the Length row shows (`durationText`), so "1 of 1 min" sits
    // under "1 min" for a 90-second file. Under a minute the count is the length itself
    // once the transcript is in, and nothing before.
    let totalMinutes = FileImportCoordinator.wholeMinutes(fileSeconds)
    let transcribed: String?
    if transcriptLanded {
      transcribed =
        totalMinutes > 0
        ? minutesOf(totalMinutes, totalMinutes) : FileImportCoordinator.durationText(fileSeconds)
    } else if let fraction = transcribingFraction, totalMinutes > 0 {
      let reached = min(totalMinutes, Int(min(max(fraction, 0), 1) * fileSeconds / 60))
      transcribed = minutesOf(reached, totalMinutes)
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
      summary: Summary(
        fileName: fileName, length: FileImportCoordinator.durationText(fileSeconds),
        engine: SpeechModelTable.row(for: model).name,
        polisher: PolishSetupSurfaceCopy.engineName(polisher, egOneSize: polisherEGOneSize),
        estimate: estimate),
      counts: [
        Count(
          kind: .transcribed,
          label: String(
            localized: "Transcribed",
            comment: "Transcribe a File, Working page: a live count's label."), value: transcribed),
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
        Count(
          kind: .words,
          label: String(
            localized: "Words so far",
            comment: "Transcribe a File, Working page: a live count's label."), value: wordsValue),
      ])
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

/// The page body under the step card: the file summary and the live counts, two quiet
/// sections in the wizard's own `BrandedSection` treatment. Nothing here animates; the
/// numbers change when the run learns them.
struct TranscribeFileWorkingPage: View {
  let model: WorkingPageModel

  var body: some View {
    VStack(alignment: .leading, spacing: SettingsLayout.sectionSpacing) {
      BrandedSection {
        VStack(alignment: .leading, spacing: 8) {
          sectionTitle(
            String(
              localized: "This file",
              comment:
                "Transcribe a File, Working page: heading of the file summary, shown in capitals."))
          row(
            String(
              localized: "File",
              comment: "Transcribe a File, Working page: a row label in the file summary."),
            model.summary.fileName)
          row(
            String(
              localized: "Length",
              comment: "Transcribe a File, Working page: a row label in the file summary."),
            model.summary.length)
          row(
            String(
              localized: "Transcription",
              comment:
                "Transcribe a File, Working page: a row label in the file summary. The transcription engine."
            ), model.summary.engine)
          row(
            String(
              localized: "transcribeFile.summary.polish", defaultValue: "Polish",
              comment:
                "Transcribe a File, Working page: a row label in the file summary: the AI cleanup engine. Polish means cleanup, never the Polish language."
            ), model.summary.polisher)
          row(
            String(
              localized: "Estimate",
              comment:
                "Transcribe a File, Working page: a row label in the file summary. How long the run should take."
            ), model.summary.estimate)
        }
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
      BrandedSection {
        VStack(alignment: .leading, spacing: 8) {
          sectionTitle(
            String(
              localized: "So far",
              comment:
                "Transcribe a File, Working page: heading of the live counts, shown in capitals."))
          ForEach(model.counts) { count in
            row(count.label, count.value ?? "–")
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
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
    }
  }

  private func sectionTitle(_ text: String) -> some View {
    Text(text.uppercased())
      .font(.system(size: 11, weight: .semibold))
      .foregroundStyle(Color.stTextSecondary)
      .tracking(0.6)
  }

  private func row(_ label: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline) {
      Text(label)
        .font(.system(size: 13))
        .foregroundStyle(Color.stTextSecondary)
        .frame(width: 130, alignment: .leading)
      Text(value)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(Color.stTextBody)
        .lineLimit(1)
        .truncationMode(.middle)
      Spacer(minLength: 0)
    }
  }
}

extension TranscribeFileView {
  func workingPage(_ size: TranscribeFilePageSize) -> some View {
    pageFrame(size) {
      workingPageContent
    } buttons: {
      Text("Dictation is paused until this is done")
        .foregroundStyle(Color.stTextSecondary)
    }
  }

  @ViewBuilder
  private var workingPageContent: some View {
    pageTitle(
      String(
        localized: "Working on your transcript",
        comment: "Transcribe a File, Working step: heading."))
    // #2817: ONE card and nothing else (founder, 2026-09-13: hide the work). The finished
    // parts, the raw queue and the live document that used to grow under this card are gone:
    // on a two-hour file the page grew by 500 words each time a part landed and the user read
    // their meeting twice. The transcript appears once, at Done. The step name, the bar and
    // the time left are the only things that change; the lips move so the page is visibly
    // alive between sections (finding 3). No separate speaker line either (founder,
    // 2026-09-13: the bar plus a "Finding speakers" spinner read as two jobs): the speaker
    // step is one of the card's own steps, and Stop cancels it with the rest.
    if let model = WorkingStepModel.make(
      state: coordinator.state, phase: coordinator.phase,
      speakerStepState: coordinator.speakerStepState,
      transcribingFraction: coordinator.transcribingFraction,
      fileSeconds: coordinator.file?.seconds ?? 0,
      reportsProgress: pathSpeech.model.reportsTranscriptionProgress)
    {
      BrandedSection {
        TranscribeFileWorkingCard(
          model: model,
          remainingText: remainingText(for: model),
          stepStartedAt: coordinator.stepStartedAt,
          onStop: { coordinator.stop() }
        )
        .padding(.horizontal, SettingsLayout.rowPaddingH)
        .padding(.vertical, SettingsLayout.rowPaddingV)
      }
      // Each step has its own pace (#2918): the transcribing row lands audio seconds, the
      // cleaning row lands sections. The pace starts over when the active step changes and
      // when the document does (a re-polish restarts the numbering).
      .onChange(of: coordinator.generation, initial: true) { _, _ in pace = SectionPace() }
      .onChange(of: model.active?.kind, initial: true) { _, kind in
        pace = SectionPace(minimumLandings: kind == .transcribing ? 3 : 1)
      }
      .onChange(of: paceUnits(for: model), initial: true) { _, units in
        if let units { pace.observe(sectionsDone: units, at: Date()) }
      }
      // #2918 (founder, 23:16): the rest of the page is the run's own numbers, never its
      // words: the file summary, then the live counts as the run learns them.
      TranscribeFileWorkingPage(model: workingPageModel)
    }
  }

  /// #5442: the EG-1 size the Working page names: the run's FROZEN size once a run exists (nil when
  /// it froze none, which reads as plain "EG-1", never the live preference), the live one before.
  private var workingEGOneSize: EGOneSize? {
    if let frozen = coordinator.runConfiguration { return frozen.localPolishModel?.size }
    return settings.polishModelID(for: settings.effectiveFileImportLLMProvider).size
  }

  /// The page below the step card, from values the coordinator already holds.
  private var workingPageModel: WorkingPageModel {
    var sectionsDone: Int?
    var sectionsTotal: Int?
    if case .polishing(let done, let total) = coordinator.state, total > 0 {
      sectionsDone = done
      sectionsTotal = total
    }
    // #5414: the file's own model: the run's once it froze, else the one Set up showed.
    let model = pathSpeech.model
    return WorkingPageModel.make(
      fileName: coordinator.file?.name ?? "",
      fileSeconds: coordinator.file?.seconds ?? 0,
      model: model,
      polisher: coordinator.runConfiguration?.polishProvider
        ?? settings.effectiveFileImportLLMProvider,
      polisherEGOneSize: workingEGOneSize,
      // The estimate is per engine since #2927; the Working page's is for the engine it names.
      estimate: coordinator.estimateText(model: model, polishing: estimatePolishes),
      transcribingFraction: coordinator.transcribingFraction,
      transcriptLanded: coordinator.hasDocument,
      speakersFound: coordinator.speakersFoundForDisplay,
      sectionsDone: sectionsDone, sectionsTotal: sectionsTotal,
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
      guard case .polishing(_, let total) = coordinator.state else { return nil }
      return pace.remainingText(sectionsDone: units, sectionsTotal: total)
    case .transcribing:
      guard let seconds = coordinator.file?.seconds else { return nil }
      return pace.remainingText(sectionsDone: units, sectionsTotal: Int(seconds))
    case .findingSpeakers:
      return nil
    }
  }
}
