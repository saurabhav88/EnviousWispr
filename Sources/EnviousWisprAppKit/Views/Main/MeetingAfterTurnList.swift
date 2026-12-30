import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

// MARK: - Parts

/// The visible turns grouped into contiguous speaker runs (#5740) with one continuous vertical
/// speaker rail and a pinned speaker header per run, while keeping every turn's own `TurnRowKey`
/// for View source, Follow playback, and Play from here. Reuses the shared `TurnSpeakerLabel`,
/// `TurnTimeControl`, and `TurnPassageContent` parts from `TurnDocumentView`, so rename writes,
/// failures, and telemetry stay on `TranscriptCoordinator`. Compared on its data, player
/// identity and highlights, so a parent update with unchanged inputs skips turn preparation.
struct MeetingAfterTurnList: View, Equatable {
  let rowID: UUID
  let turns: [Turn]
  let rawText: String
  let speakerNames: [String: String]
  let player: MeetingPlaybackController?
  let renameSuggestions: SpeakerRenameSuggestions
  let highlightedTurnID: String?
  let activeTurnID: String?
  var language: String? = nil
  var mode: FileImportCoordinator.DocumentView = .cleaned
  /// The page's Timestamps switch; off hides each turn's start time.
  var timesOn = true
  @Environment(TranscriptCoordinator.self) private var transcripts
  @State private var diffCache: (FileImportCoordinator.TurnDiffInput, [String: WordDiff.Result])?

  nonisolated static func == (a: MeetingAfterTurnList, b: MeetingAfterTurnList) -> Bool {
    a.rowID == b.rowID && a.player === b.player && a.renameSuggestions == b.renameSuggestions
      && a.mode == b.mode && a.language == b.language && a.timesOn == b.timesOn
      && a.highlightedTurnID == b.highlightedTurnID && a.activeTurnID == b.activeTurnID
      && MeetingDocumentHash.sameBytes(a.rawText, b.rawText)
      && MeetingDocumentHash.sameBytes(a.speakerNames, b.speakerNames)
      && TranscriptTurnsDocument.Inputs.sameTurns(a.turns, b.turns)
  }

  private var playFromAction: ((Int) -> Void)? {
    player.map { player in
      { startMs in
        player.seek(toMs: startMs)
        player.play()
      }
    }
  }

  var body: some View {
    let input =
      mode == .markedUp
      ? TranscriptTurnsDocument.diffInput(turns: turns, text: rawText, language: language) : nil
    let diffs = input.flatMap { input in
      diffCache.flatMap { cached in
        TranscriptTurnsDocument.DiffKey.sameInput(input, cached.0) ? cached.1 : nil
      }
    }
    let unlocalized =
      TranscriptDocumentPresenter.render(
        turns: turns, rawText: rawText, speakerNames: speakerNames,
        mode: mode, timesOn: timesOn, documentFinished: true, diffLookup: { diffs?[$0.id] })
      ?? []
    // Detect gap markers before localization so non-English markers still break speaker runs.
    let gapKeys = Set(
      TurnSpeakerStyle.rows(unlocalized).compactMap { row -> TurnRowKey? in
        guard case .plain(let text) = row.turn.content, MeetingGapMarker.containsGap(text) else {
          return nil
        }
        return row.key
      })
    let rendered = MeetingGapPresentation.localized(unlocalized) ?? []
    // Speaker colors and contiguous speaker runs are worked out over the whole meeting (#4611, #5740).
    let runs = TurnSpeakerStyle.runs(
      TurnSpeakerStyle.rows(rendered), breaksRun: { gapKeys.contains($0.key) })
    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
      let lastRunID = runs.last?.id
      ForEach(runs, id: \.id) { run in
        let hasHeader = run.firstRow.turn.speakerId != SingleSpeakerParagraphs.speakerID
        let accent = run.accent
        let firstKey = run.firstRow.key
        let lastKey = run.rows.last?.key
        let isFinalRun = run.id == lastRunID
        Section {
          ForEach(run.rows, id: \.key) { row in
            subTurnRow(
              row,
              isFirst: row.key == firstKey,
              isLast: row.key == lastKey,
              isFinalRun: isFinalRun,
              accent: accent,
              hasHeader: hasHeader)
          }
        } header: {
          if hasHeader {
            pinnedHeader(for: run, accent: accent)
          }
        }
      }
    }
    .task(id: TranscriptTurnsDocument.DiffKey(input: input, markedUp: mode == .markedUp)) {
      guard let input, diffs == nil else { return }
      let computed = await TranscriptTurnsDocument.computeDiffs(input)
      guard !Task.isCancelled else { return }
      diffCache = (input, computed)
    }
  }

  private func pinnedHeader(for run: TurnSpeakerStyle.Run, accent: Color?) -> some View {
    let firstTurn = run.firstRow.turn
    let highlight = background(for: firstTurn.turnID)
    return HStack(spacing: DesignSpacing.sm) {
      TurnSpeakerLabel(
        turn: firstTurn, accent: accent,
        onRename: { speakerId, name in
          await transcripts.renameSpeaker(
            id: rowID, speakerId: speakerId, name: name, isMeeting: true)
        },
        onRenameCancelled: {},
        renameSuggestions: renameSuggestions)
      TurnTimeControl(turn: firstTurn, onPlayFrom: playFromAction, timeFont: .stHelper)
    }
    .padding(.leading, accent == nil ? DesignSpacing.sm : DesignSpacing.sm + DesignSpacing.lg)
    .padding(.trailing, DesignSpacing.sm)
    .padding(.top, DesignSpacing.sm)
    .padding(.bottom, DesignSpacing.xs)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      SunlitOpaqueCardFill(base: .stSectionBg)
      if highlight != .clear {
        UnevenRoundedRectangle(
          topLeadingRadius: DesignRadius.md, bottomLeadingRadius: 0,
          bottomTrailingRadius: 0, topTrailingRadius: DesignRadius.md
        )
        .fill(highlight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
    .overlay(alignment: .leading) {
      if let accent {
        // Rounded top cap at the speaker name; flat bottom meets the first row's rail segment.
        UnevenRoundedRectangle(
          topLeadingRadius: 1.5, bottomLeadingRadius: 0,
          bottomTrailingRadius: 0, topTrailingRadius: 1.5,
          style: .circular
        )
        .fill(accent)
        .frame(width: 3)
        .padding(.leading, DesignSpacing.sm)
        .padding(.top, DesignSpacing.sm)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
  }

  private func subTurnRow(
    _ row: TurnSpeakerStyle.Row, isFirst: Bool, isLast: Bool, isFinalRun: Bool,
    accent: Color?, hasHeader: Bool
  ) -> some View {
    let turn = row.turn
    let highlight = background(for: turn.turnID)
    return VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      if !isFirst || !hasHeader {
        TurnTimeControl(
          turn: turn, onPlayFrom: playFromAction, timeFont: .stHelper, quiet: hasHeader)
      }
      TurnPassageContent(turn: turn)
    }
    .padding(.leading, accent == nil ? DesignSpacing.sm : DesignSpacing.sm + DesignSpacing.lg)
    .padding(.trailing, DesignSpacing.sm)
    .padding(.top, isFirst && hasHeader ? 0 : DesignSpacing.xs)
    .padding(.bottom, isLast ? DesignSpacing.sm : DesignSpacing.xs)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      if isFirst, hasHeader {
        UnevenRoundedRectangle(
          topLeadingRadius: 0, bottomLeadingRadius: DesignRadius.md,
          bottomTrailingRadius: DesignRadius.md, topTrailingRadius: 0
        )
        .fill(highlight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      } else {
        RoundedRectangle(cornerRadius: DesignRadius.md).fill(highlight)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
    .overlay(alignment: .leading) {
      if let accent {
        // Per-row 3 pt rail segment preserves lazy materialization inside long speaker runs.
        UnevenRoundedRectangle(
          topLeadingRadius: (isFirst && !hasHeader) ? 1.5 : 0,
          bottomLeadingRadius: isLast ? 1.5 : 0,
          bottomTrailingRadius: isLast ? 1.5 : 0,
          topTrailingRadius: (isFirst && !hasHeader) ? 1.5 : 0,
          style: .circular
        )
        .fill(accent)
        .frame(width: 3)
        .padding(.leading, DesignSpacing.sm)
        .padding(.bottom, isLast ? DesignSpacing.sm : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
    // Outer gap between distinct speaker runs sits strictly outside both highlight and rail.
    .padding(.bottom, isLast && !isFinalRun ? DesignSpacing.md : 0)
    .id(row.key)
  }

  private func background(for turnID: String) -> Color {
    if turnID == highlightedTurnID { return Color.stAccent.opacity(0.18) }
    if turnID == activeTurnID { return Color.stAccent.opacity(0.08) }
    return .clear
  }
}

/// Reads the player's position (so a tick re-renders only this invisible view), reports the
/// turn playback is in, and scrolls to it while Follow playback is on. The transcript page uses
/// it too (#4611 T8).
struct MeetingFollowDriver: View {
  let player: MeetingPlaybackController
  let turns: [Turn]
  @Binding var activeTurnID: String?
  let following: Bool
  let scroll: (String) -> Void
  /// #4611 T8 (transcript page): also brings the playing turn into view when playback starts or
  /// resumes inside the same turn. The meeting page keeps its behavior (off).
  var scrollsWhenPlaybackStarts = false
  /// #4545: with Reduce Motion on, follow-playback still brings the turn into view, without the glide.
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let active = MeetingAfterPresentation.activeTurnID(turns: turns, positionMs: player.positionMs)
    Color.clear
      .allowsHitTesting(false)
      .accessibilityHidden(true)
      .onChange(of: active, initial: true) { _, now in
        activeTurnID = now
        if following, player.state == .playing, let now {
          withAnimation(reduceMotion ? nil : .default) { scroll(now) }
        }
      }
      .onChange(of: following) { _, now in
        if now, let active { withAnimation(reduceMotion ? nil : .default) { scroll(active) } }
      }
      .onChange(of: player.state) { _, state in
        guard scrollsWhenPlaybackStarts, following, state == .playing, let active else { return }
        withAnimation(reduceMotion ? nil : .default) { scroll(active) }
      }
  }
}
