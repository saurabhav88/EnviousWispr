import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #2817 — the Working step's rows and title, and the Marked up colours both renderers share.
///
/// **When this fails, the user sees the wrong step name while their file runs (a bar "stuck"
/// on Preparing through the whole cleanup), a time-left figure invented from a count the
/// screen never timed, a removed word that is not red, or a pulse that keeps moving with
/// Reduce Motion on.** Product coverage.
@Suite(.tags(.productOutcome))
struct TranscribeFileWorkingCardTests {

  // MARK: - The step mapping (#2918: three rows, one per step)

  private func make(
    _ state: FileImportCoordinator.State, phase: String = "",
    speakers: FileImportCoordinator.SpeakerStepState = .notStarted,
    fraction: Double? = nil, fileSeconds: Double = 0
  ) -> WorkingStepModel? {
    WorkingStepModel.make(
      state: state, phase: phase, speakerStepState: speakers,
      transcribingFraction: fraction, fileSeconds: fileSeconds)
  }

  private func states(_ model: WorkingStepModel?) -> [WorkingStepModel.RowState] {
    model?.rows.map(\.state) ?? []
  }

  @Test("three rows in run order; the engine phase sits on the transcribing row, indeterminate")
  func transcribingRows() {
    let warming = make(.transcribing(fileName: "a.m4a"), phase: "Getting the engine ready")
    #expect(warming?.rows.map(\.kind) == [.transcribing, .findingSpeakers, .cleaning])
    #expect(states(warming) == [.active, .pending, .pending])
    #expect(warming?.active?.title == "Getting the engine ready")
    #expect(warming?.active?.fraction == nil)
    let bare = make(.transcribing(fileName: "a.m4a"), phase: "Writing down what was said")
    #expect(bare?.active?.title == "Transcribing")
    #expect(bare?.active?.fraction == nil, "no tick yet: indeterminate, elapsed seconds only")
  }

  /// #5414: Cohere reports no percentage. Its row is shown by time passed and the usual time
  /// for the file, because of the model, not because no tick came yet.
  @Test("a model with no progress is shown by time, whatever the fraction says")
  func noProgressModel() {
    let timed = WorkingStepModel.make(
      state: .transcribing(fileName: "a.m4a"), phase: "Writing down what was said",
      speakerStepState: .notStarted, transcribingFraction: 0.5, fileSeconds: 6000,
      reportsProgress: false)
    #expect(timed?.active?.title == "Transcribing")
    #expect(timed?.active?.fraction == nil, "never a bar for a model that says no progress")
    #expect(timed?.active?.countsTime == true)
    let warming = WorkingStepModel.make(
      state: .transcribing(fileName: "a.m4a"), phase: "Getting the engine ready",
      speakerStepState: .notStarted, reportsProgress: false)
    #expect(warming?.active?.title == "Getting the engine ready")
    #expect(warming?.active?.countsTime == false)
    let waiting = make(.transcribing(fileName: "a.m4a"), phase: "Writing down what was said")
    #expect(waiting?.active?.countsTime == false, "a reporting model with no tick keeps today's row")
  }

  @Test("the time so far reads as a duration after Transcribing")
  func transcribingClock() {
    let start = Date(timeIntervalSinceReferenceDate: 0)
    let text = TranscribeFileWorkingCard.transcribingClock(
      since: start, now: start.addingTimeInterval(63))
    #expect(text.hasPrefix("Transcribing · 1 min"), "\(text)")
    #expect(text.contains("3"), "\(text)")
  }

  @Test("a fraction names the minutes reached over the file's length and fills the bar")
  func transcribingFraction() {
    let model = make(
      .transcribing(fileName: "a.m4a"), phase: "Writing down what was said",
      fraction: 0.12, fileSeconds: 6000)
    #expect(model?.active?.title == "Transcribing 12 of 100 minutes")
    #expect(model?.active?.fraction == 0.12)
    let floored = make(
      .transcribing(fileName: "a.m4a"), phase: "Writing down what was said",
      fraction: 0.999, fileSeconds: 6000)
    #expect(floored?.active?.title == "Transcribing 99 of 100 minutes", "never ahead of the total")
    let clamped = make(
      .transcribing(fileName: "a.m4a"), phase: "Writing down what was said",
      fraction: 1.4, fileSeconds: 240)
    #expect(clamped?.active?.fraction == 1)
    #expect(clamped?.active?.title == "Transcribing 4 of 4 minutes")
    #expect(
      WorkingStepModel.transcribingTitle(fraction: 0.5, fileSeconds: 0) == "Transcribing",
      "no length, no count")
    // Cloud review, #2918: the total is the file length's whole minutes (truncated), never a
    // rounded-up one; under a minute the title carries no count.
    #expect(WorkingStepModel.transcribingTitle(fraction: 0.5, fileSeconds: 90) == "Transcribing 0 of 1 minutes")
    #expect(WorkingStepModel.transcribingTitle(fraction: 1, fileSeconds: 90) == "Transcribing 1 of 1 minutes")
    #expect(WorkingStepModel.transcribingTitle(fraction: 0.5, fileSeconds: 45) == "Transcribing", "under a minute")
  }

  @Test("the speaker step marks transcribing done, by state or by phase, with no fraction")
  func findingSpeakers() {
    let byState = make(
      .transcribing(fileName: "a.m4a"), phase: "Writing down what was said", speakers: .inProgress)
    #expect(states(byState) == [.done, .active, .pending])
    #expect(byState?.active?.title == "Finding who said what")
    #expect(byState?.active?.fraction == nil)
    #expect(byState?.rows[0].fraction == 1, "a done row keeps its full bar")
    let byPhase = make(.transcribing(fileName: "a.m4a"), phase: "Finding who said what")
    #expect(states(byPhase) == [.done, .active, .pending])
  }

  @Test("the cleanup-preparing phases sit on the cleaning row with both earlier rows done")
  func preparingCleanup() {
    for phase in ["Preparing cleanup", "Dividing it up to clean"] {
      let model = make(.transcribing(fileName: "a.m4a"), phase: phase, speakers: .finished)
      #expect(states(model) == [.done, .done, .active], Comment(rawValue: phase))
      #expect(model?.active?.title == phase)
      #expect(model?.active?.fraction == nil)
    }
    #expect(states(make(.polishing(done: 0, total: 0))) == [.done, .done, .active], "no count yet")
    #expect(make(.polishing(done: 0, total: 0))?.active?.title == "Preparing cleanup")
  }

  /// The coordinator's phase tokens stay English and decide the active row; the card shows a
  /// separate display string for each (#3142). English is pinned with literals here.
  @Test("each displayed phase token has its own display sentence; an unknown token reads as itself")
  func phaseTokensDisplayThroughTheProjection() {
    #expect(WorkingStepModel.displayPhase("Getting the engine ready") == "Getting the engine ready")
    #expect(WorkingStepModel.displayPhase("Finding who said what") == "Finding who said what")
    #expect(WorkingStepModel.displayPhase("Preparing cleanup") == "Preparing cleanup")
    #expect(WorkingStepModel.displayPhase("Dividing it up to clean") == "Dividing it up to clean")
    #expect(WorkingStepModel.displayPhase("Some new phase") == "Some new phase")
    #expect(WorkingStepModel.enginePhase == "Getting the engine ready")
    #expect(WorkingStepModel.speakerPhase == "Finding who said what")
    #expect(
      WorkingStepModel.cleanupPreparingPhases == ["Preparing cleanup", "Dividing it up to clean"])
  }

  @Test("cleaning names the CURRENT section and measures the completed ones")
  func cleaning() {
    let first = make(.polishing(done: 0, total: 14), speakers: .inProgress)
    #expect(states(first) == [.done, .done, .active], "polishing wins over the speaker task")
    #expect(first?.active?.title == "Cleaning section 1 of 14")
    #expect(first?.active?.fraction == 0)
    let mid = make(.polishing(done: 8, total: 14))
    #expect(mid?.active?.title == "Cleaning section 9 of 14")
    #expect(mid?.active?.fraction == 8.0 / 14.0)
    let last = make(.polishing(done: 14, total: 14))
    #expect(last?.active?.title == "Cleaning section 14 of 14", "never a 15th")
    #expect(last?.active?.fraction == 1)
    #expect(make(.polishing(done: 20, total: 14))?.active?.fraction == 1, "clamped")
  }

  @Test("the six non-running states show no card")
  func nonRunningStates() {
    let states: [FileImportCoordinator.State] = [
      .idle, .reading(fileName: "a"), .ready(fileName: "a", seconds: 1), .finished,
      .rejected(.cannotRead), .stopped,
    ]
    for state in states {
      #expect(make(state, phase: "Cleaning it up", speakers: .inProgress) == nil, "\(state)")
    }
  }

  @Test("each row reads as one sentence: title, then percent or elapsed, then the time left")
  func rowAccessibility() {
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    let now = start.addingTimeInterval(36)
    let sweep = TranscribeFileWorkingCard.StepRow(
      row: .init(kind: .findingSpeakers, title: "Finding who said what", state: .active, fraction: nil),
      detail: nil, stepStartedAt: start, showsSweep: true)
    #expect(
      sweep.accessibilityText(now: now)
        == "Finding who said what, in progress, "
        + Duration.seconds(36).formatted(.units(allowed: [.seconds], width: .abbreviated)))
    let filling = TranscribeFileWorkingCard.StepRow(
      row: .init(kind: .transcribing, title: "Transcribing 12 of 100 minutes", state: .active, fraction: 0.12),
      detail: "about 3 minutes left", stepStartedAt: start, showsSweep: true)
    #expect(filling.accessibilityText(now: now) == "Transcribing 12 of 100 minutes, 12 percent, about 3 minutes left")
    let done = TranscribeFileWorkingCard.StepRow(
      row: .init(kind: .transcribing, title: "Transcribing", state: .done, fraction: 1),
      detail: nil, stepStartedAt: start, showsSweep: true)
    #expect(done.accessibilityText(now: now) == "Transcribing, done")
    let pending = TranscribeFileWorkingCard.StepRow(
      row: .init(kind: .cleaning, title: "Cleaning", state: .pending, fraction: nil),
      detail: nil, stepStartedAt: start, showsSweep: true)
    #expect(pending.accessibilityText(now: now) == "Cleaning, not started")
    #expect(
      TranscribeFileWorkingCard.durationSoFar(since: now, now: start)
        == TranscribeFileWorkingCard.durationSoFar(since: now, now: now), "never negative")
  }

  @Test("the sweep glides once per 1.4 s and wraps; Reduce Motion is the pulse's own switch")
  func sweep() {
    #expect(TranscribeFileWorkingCard.StepBar.sweepOffset(at: 0) == 0)
    #expect(abs(TranscribeFileWorkingCard.StepBar.sweepOffset(at: 0.7) - 0.5) < 1e-9)
    #expect(abs(TranscribeFileWorkingCard.StepBar.sweepOffset(at: 1.4) - 0) < 1e-9)
    #expect(TranscribeFileWorkingCard.StepBar.sweepOffset(at: -0.35) > 0.7, "wraps for a negative time")
    #expect(WorkingPulseMark.showsPulse(reduceMotion: true) == false)
    #expect(WorkingPulseMark.showsPulse(reduceMotion: false) == true)
  }

  // MARK: - Time left

  private func pace(_ counts: [(Int, TimeInterval)]) -> SectionPace {
    var pace = SectionPace()
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    for (count, seconds) in counts {
      pace.observe(sectionsDone: count, at: start.addingTimeInterval(seconds))
    }
    return pace
  }

  @Test("the transcribing pace lands audio seconds and needs three landings, not three units (#2918)")
  func paceInAudioSeconds() {
    var p = SectionPace(minimumLandings: 3)
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    p.observe(sectionsDone: 0, at: start)
    p.observe(sectionsDone: 30, at: start.addingTimeInterval(5))
    #expect(p.secondsPerSection() == nil, "one landing clears the unit count but not the landing count")
    p.observe(sectionsDone: 60, at: start.addingTimeInterval(10))
    #expect(p.secondsPerSection() == nil, "two landings")
    p.observe(sectionsDone: 90, at: start.addingTimeInterval(15))
    #expect(p.secondsPerSection() == 1.0 / 6.0, "10 wall seconds over 60 audio seconds")
    #expect(p.remainingText(sectionsDone: 90, sectionsTotal: 6000) == "about 16 minutes left")
    #expect(SectionPace(minimumLandings: 3) != SectionPace(), "the unit is part of the identity")
  }

  @Test("no figure until three TIMED sections have landed; the first sight is only a baseline")
  func paceNeedsThreeTimedSections() {
    // Opened at section 9: the nine already done are not credited to one instant.
    #expect(pace([(9, 0)]).secondsPerSection() == nil)
    #expect(
      pace([(9, 0), (10, 12)]).secondsPerSection() == nil, "one landing only starts the clock")
    #expect(pace([(9, 0), (10, 12), (11, 24), (12, 36)]).secondsPerSection() == nil, "two timed")
    let enough = pace([(9, 0), (10, 12), (11, 24), (12, 36), (13, 48)])
    #expect(enough.secondsPerSection() == 12, "three timed sections at 12 s each")
    #expect(enough.remainingText(sectionsDone: 13, sectionsTotal: 28) == "about 3 minutes left")
  }

  @Test("the per-section time is the MEAN: a slow section's time is real waiting and counts")
  func paceIsTheMean() {
    // The baseline at 0 has no time of its own, so the rates are 12, 12 and 60.
    let withOutlier = pace([(0, 0), (1, 12), (2, 24), (3, 36), (4, 96)])
    #expect(withOutlier.secondsPerSection() == 28, "(12 + 12 + 60) / 3, not the median 12")
  }

  @Test("a landing that carries two sections counts both")
  func paceSplitsMultiSectionLandings() {
    let pace = pace([(0, 0), (1, 12), (3, 36), (4, 48)])
    #expect(pace.secondsPerSection() == 12)
  }

  @Test("batched sections keep their weight in the mean")
  func paceWeightsBatchedSections() {
    // Three 12 s sections landed as one batch, then one 60 s section: 96 s over four
    // sections is 24, not the mean of two batch votes (36).
    let p = pace([(0, 0), (1, 12), (4, 48), (5, 108)])
    #expect(p.secondsPerSection() == 24)
    #expect(p.remainingText(sectionsDone: 5, sectionsTotal: 20) == "about 6 minutes left")
  }

  @Test("on a skewed document the mean, not the median, is what is left (#2817)")
  func paceMeanNotMedianOnSkew() {
    // Three fast sections then one long one: the long ones carry the time. The mean
    // (1.87 s) projects about six minutes for the 196 left; the median (0.3 s) said one.
    let p = pace([(0, 0), (1, 0.3), (2, 0.6), (3, 0.9), (4, 5.9)])
    #expect(p.remainingText(sectionsDone: 4, sectionsTotal: 200) == "about 6 minutes left")
  }

  /// The 200 `LLM Polish completed` stamps of the founder's 48-minute two-voice run on
  /// 2026-09-13 (20:24:46 to 20:27:08, `app.log`, 1 s resolution), as seconds from the
  /// first. The run's per-call durations (median 0.27 s, mean 0.72 s) come from the same
  /// log lines; they cannot be recovered from these whole-second offsets.
  private static let arianaLandings: [Int] = [
    0, 0, 1, 1, 2, 2, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 8, 9, 10, 10, 10, 10, 11, 11, 12, 12, 13,
    13, 16, 16, 16, 17, 18, 19, 22, 23, 24, 24, 31, 31, 35, 35, 35, 36, 36, 37, 39, 39, 43, 44,
    44, 44, 45, 45, 45, 46, 46, 46, 48, 48, 48, 49, 49, 49, 50, 51, 53, 53, 54, 54, 55, 55, 56,
    57, 57, 61, 61, 61, 61, 62, 62, 65, 66, 66, 66, 68, 68, 69, 70, 70, 70, 74, 75, 75, 76, 76,
    76, 77, 77, 77, 77, 78, 78, 79, 79, 79, 80, 80, 83, 83, 85, 85, 87, 87, 87, 87, 88, 88, 89,
    89, 90, 90, 91, 92, 93, 94, 94, 95, 96, 96, 102, 102, 102, 102, 103, 103, 103, 104, 104,
    104, 108, 108, 109, 109, 109, 110, 110, 111, 112, 112, 112, 113, 113, 114, 114, 116, 116,
    116, 117, 117, 119, 119, 120, 121, 124, 124, 124, 125, 125, 125, 127, 128, 128, 129, 129,
    130, 132, 132, 133, 133, 134, 134, 134, 135, 135, 135, 136, 138, 138, 138, 139, 139, 139,
    140, 140, 140, 140, 141, 141, 142
  ]

  @Test("replayed over a real 200-turn run, the figure tracks what was left (#2817)")
  func paceArianaReplay() {
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    let total = Self.arianaLandings.count
    func replay(until elapsed: Int) -> (done: Int, text: String?) {
      var p = SectionPace()
      var done = 0
      for (i, offset) in Self.arianaLandings.enumerated() where offset <= elapsed {
        done = i + 1
        p.observe(sectionsDone: done, at: start.addingTimeInterval(Double(offset)))
      }
      return (done, p.remainingText(sectionsDone: done, sectionsTotal: total))
    }
    // 82 s were actually left at 60 s. On this whole-second fixture the old median also
    // printed two minutes here (its zero-length intervals were dropped, which pushed it
    // up); the rows that separate mean from median are the synthetic ones above and 120 s.
    let at60 = replay(until: 60)
    #expect(at60.done == 75)
    #expect(at60.text == "about 2 minutes left")
    // 52 s left at 90 s.
    let at90 = replay(until: 90)
    #expect(at90.done == 122)
    #expect(at90.text == "about a minute left")
    // 22 s left at 120 s; the median printed "about a minute left" here.
    #expect(replay(until: 120).text == "under a minute left")
  }

  @Test("the wording: under a minute, about a minute, about N minutes")
  func paceWording() {
    let p = pace([(0, 0), (1, 12), (2, 24), (3, 36), (4, 48)])
    #expect(p.remainingText(sectionsDone: 4, sectionsTotal: 6) == "under a minute left")
    #expect(p.remainingText(sectionsDone: 4, sectionsTotal: 9) == "about a minute left")
    #expect(p.remainingText(sectionsDone: 4, sectionsTotal: 14) == "about 2 minutes left")
    #expect(p.remainingText(sectionsDone: 4, sectionsTotal: 4) == nil, "nothing left")
  }

  @Test("a count going backwards (a re-polish restarted the numbering) discards the history")
  func paceResetsWhenCountDrops() {
    var p = pace([(0, 0), (1, 12), (2, 24), (3, 36), (4, 48)])
    #expect(p.secondsPerSection() != nil)
    p.observe(sectionsDone: 0, at: Date(timeIntervalSinceReferenceDate: 2_000))
    #expect(p.secondsPerSection() == nil)
    #expect(
      p
        == {
          var fresh = SectionPace()
          fresh.observe(sectionsDone: 0, at: Date(timeIntervalSinceReferenceDate: 2_000))
          return fresh
        }())
  }

  // MARK: - The title (#5613)

  @Test("the title says the whole run until cleaning has a pace, then the time left, never more")
  func workingTitle() {
    var title = WorkingTitle()
    #expect(
      title.text(totalSeconds: 420, secondsLeft: nil, generation: 1)
        == ImportEstimateWording.inTotal(seconds: 420))
    #expect(
      title.text(totalSeconds: 60, secondsLeft: nil, generation: 1)
        == ImportEstimateWording.inTotal(seconds: 60))
    title.observe(secondsLeft: 120, generation: 1)
    #expect(
      title.text(totalSeconds: 420, secondsLeft: 200, generation: 1)
        == ImportEstimateWording.leftTitle(seconds: 120))
    #expect(title.timeLeft(totalSeconds: 420, secondsLeft: 200, generation: 1) == 120)
    #expect(
      title.text(totalSeconds: 420, secondsLeft: 60, generation: 1)
        == ImportEstimateWording.leftTitle(seconds: 60))
    title.observe(secondsLeft: 20, generation: 1)
    title.observe(secondsLeft: 300, generation: 1)
    #expect(
      title.text(totalSeconds: 420, secondsLeft: nil, generation: 1)
        == ImportEstimateWording.leftTitle(seconds: 20))
    #expect(
      title.text(totalSeconds: 420, secondsLeft: 300, generation: 2)
        == ImportEstimateWording.leftTitle(seconds: 300),
      "a new run starts over")
    #expect(
      title.text(totalSeconds: 120, secondsLeft: 300, generation: 3)
        == ImportEstimateWording.leftTitle(seconds: 120),
      "more time left than the whole run was said to take")
  }

  /// No AI polish never reaches a cleaning row, and Cohere has no row pace before one, so both
  /// keep the whole-run title.
  @Test("only the cleaning row's pace is the run's time left")
  func timeLeftComesFromCleaning() {
    let paced = pace([(0, 0), (1, 12), (2, 24), (3, 36), (4, 48)])
    let cleaning = FileImportCoordinator.State.polishing(done: 4, total: 14)
    #expect(WorkingTitle.secondsLeft(active: .cleaning, state: cleaning, pace: paced) == 120)
    #expect(
      WorkingTitle.secondsLeft(
        active: .transcribing, state: .transcribing(fileName: "a"), pace: paced) == nil)
    #expect(
      WorkingTitle.secondsLeft(active: .cleaning, state: cleaning, pace: SectionPace()) == nil)
  }

  // MARK: - The pulse

  @Test("Reduce Motion parks the lips; otherwise they move")
  func pulseHonoursReduceMotion() {
    #expect(WorkingPulseMark.showsPulse(reduceMotion: true) == false)
    #expect(WorkingPulseMark.showsPulse(reduceMotion: false) == true)
  }

  // MARK: - The mark-up colours, one table for both renderers

  @Test("removed is red and struck; new is green, on a green ground, and bold; same is plain")
  func markedUpTextUsesThePalette() {
    let segments: [WordDiff.Segment] = [
      .init(kind: .same, text: "keep", trailing: " "),
      .init(kind: .removed, text: "um", trailing: " "),
      .init(kind: .added, text: "better", trailing: ""),
    ]
    let text = TranscribeFileExport.markedUpText(segments)
    struct Marks {
      let fg: Color?
      let bg: Color?
      let struck: Bool
      let bold: Bool
      let ownFont: Bool
    }
    func marks(_ kind: WordDiff.Kind) -> Marks? {
      guard let segment = segments.first(where: { $0.kind == kind }) else { return nil }
      for run in text.runs where String(text[run.range].characters) == segment.text {
        return Marks(
          fg: run.foregroundColor, bg: run.backgroundColor,
          struck: run.strikethroughStyle != nil,
          bold: run.inlinePresentationIntent == .stronglyEmphasized,
          ownFont: run.font != nil)
      }
      return nil
    }
    #expect(marks(.removed)?.fg == MarkUpPalette.removed)
    #expect(marks(.removed)?.fg == Color.stError, "the founder's red")
    // Two-way control on the oracle: distinct dynamic tokens must compare unequal, or the
    // equalities above would pass against any colour.
    #expect(Color.stError != Color.stTextSecondary)
    #expect(marks(.removed)?.fg != Color.stTextSecondary, "the old grey")
    #expect(marks(.removed)?.struck == true)
    #expect(marks(.removed)?.bg == nil)
    #expect(marks(.added)?.fg == Color.stSuccess, "the text is green, not only its ground")
    #expect(marks(.added)?.bg == MarkUpPalette.addedBackground)
    #expect(marks(.added)?.struck == false)
    #expect(marks(.added)?.bold == true)
    // No run carries its own font: a run-level `Font` replaced the container's size, so the
    // edited words alone rendered at 13 pt inside 14 pt text (cloud review, PR #2897).
    for kind in [WordDiff.Kind.same, .removed, .added] {
      #expect(marks(kind)?.ownFont == false, "\(kind)")
    }
    #expect(marks(.same)?.bg == nil)
    #expect(marks(.same)?.struck == false)
  }

  /// The light grounds are the frosted transcript card and the same card under the turn being
  /// played; "View source" in a meeting tints one turn stronger, where not even plain green text
  /// has room for a ground, and is not measured here.
  @Test("both marks read at 4.5:1 on the transcript card, in light and in dark")
  func marksAreReadable() throws {
    typealias Sunlit = SunlitContrastTests
    func color(_ color: Color, dark: Bool) throws -> [Double] {
      try DesignTokensSyncTests.resolved(color, dark: dark)
    }
    let playing = Color.stAccent.opacity(0.08)
    var cards: [(name: String, dark: Bool, ground: [Double])] = [
      ("dark card", true, try color(.stSectionBg, dark: true)),
      ("light solid card", false, try color(.stSectionBg, dark: false)),
    ]
    for (name, page) in [("shade", Color.stSunlitPageShade), ("sunlight", .stSunlitPageSun)] {
      cards.append((
        "light card on \(name)", false,
        Sunlit.over(try color(.stFrostedCardBg, dark: false), try color(page, dark: false))
      ))
    }
    cards += try cards.map {
      ("\($0.name), playing", $0.dark, Sunlit.over(try color(playing, dark: $0.dark), $0.ground))
    }
    #expect(cards.count == 8)
    for card in cards {
      let ground = Sunlit.over(
        try color(MarkUpPalette.addedBackground, dark: card.dark), card.ground)
      let added = Sunlit.contrast(try color(MarkUpPalette.addedText, dark: card.dark), ground)
      let removed = Sunlit.contrast(try color(MarkUpPalette.removed, dark: card.dark), card.ground)
      #expect(added >= Sunlit.floor, "a new word is \(added):1 on the \(card.name)")
      #expect(removed >= Sunlit.floor, "a removed word is \(removed):1 on the \(card.name)")
    }
  }

  @Test("neighbours with one mark are one run on a line; a line break ends the highlight")
  func neighboursShareARun() {
    let text = TranscribeFileExport.markedUpText([
      .init(kind: .same, text: "we", trailing: " "),
      .init(kind: .same, text: "are", trailing: " "),
      .init(kind: .removed, text: "you", trailing: " "),
      .init(kind: .removed, text: "know", trailing: " "),
      .init(kind: .added, text: "really", trailing: " "),
      .init(kind: .added, text: "done.", trailing: "\n"),
      .init(kind: .added, text: "Next", trailing: ""),
    ])
    #expect(String(text.characters) == "we are you know really done.\nNext")
    #expect(
      text.runs.map { String(text[$0.range].characters) }
        == ["we are", " ", "you know", " ", "really done.", "\n", "Next"])
  }

  /// A search hit underlines the word and keeps its mark: on a new word, which stands in the text
  /// since #5613, and on a removed one.
  @Test("a search hit in Marked up is underlined on both marks and keeps them", arguments: ["EG-1", "EG1"])
  func searchHitKeepsTheMark(query: String) throws {
    let segments = WordDiff.compare(original: "I trained EG1. now", cleaned: "I trained EG-1. now")
      .segments
    let styled = TranscribeFileExport.markedUpText(segments)
    let text = HistoryParagraphText.highlighting(
      styled, in: String(styled.characters), query: query, markedUp: true)
    let hits = text.runs.filter { $0.underlineStyle != nil }
    #expect(hits.map { String(text[$0.range].characters) } == [query])
    let hit = try #require(hits.first)
    #expect(hit.foregroundColor == (query == "EG1" ? MarkUpPalette.removed : MarkUpPalette.addedText))
    #expect((hit.backgroundColor != nil) == (query == "EG-1"))
    #expect((hit.strikethroughStyle != nil) == (query == "EG1"))
  }
}
