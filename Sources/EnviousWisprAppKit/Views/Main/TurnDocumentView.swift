import EnviousWisprCore
import SwiftUI

/// Renders a `TranscriptDocumentPresenter.RenderedTurn` list, or falls through to a caller's
/// own plain-text view when there is nothing turn-shaped to show (#2811, phase 4 of #2807).
///
/// Shared by the file-import wizard's Done step and History's detail view — the two places
/// that replace their own independent renderers with this one (epic §3b). Each caller keeps
/// its OWN plain-text fallback (`fallback`), since the wizard's and History's existing
/// unlabeled behavior are NOT identical (#2811 addendum §3 Design) — this view only owns the
/// turn-labeled case.
struct TurnDocumentView<Fallback: View>: View {
  let turns: [TranscriptDocumentPresenter.RenderedTurn]?
  /// Called with a speaker id and its new name when the user commits a rename. Returns `nil`
  /// on success, or a `RenameFailure` to show inline without dismissing the popover (plan §7:
  /// "Rename write fails ... Popover shows an inline error, does not silently claim success").
  /// The caller re-fetches current analysis/turns and writes through
  /// `mergeSpeakerFields(explicitRename:)` — this view never persists anything itself.
  let onRename: (String, String) async -> RenameFailure?
  /// Called when a rename popover closes WITHOUT a commit: Escape, or a blank name reverting
  /// (plan §3d). An outside click commits and never reaches this. Shape-only telemetry is the
  /// only consumer (#2811 §3e `cancelled`); the view keeps nothing.
  var onRenameCancelled: () -> Void = {}
  /// Called each time the turn branch below APPEARS, i.e. `turns` became non-nil for this
  /// view identity. The caller decides whether that is new for the document (#2811 §3e
  /// `file_import_turns_displayed`, deduplicated per document in each coordinator).
  var onTurnsDisplayed: () -> Void = {}
  /// #3972: when set, a turn with a start time offers "play from here", which calls this with
  /// that time. Only EnviousMeet's detail sets it.
  var onPlayFrom: ((Int) -> Void)? = nil
  /// #4013 r3 F3: the names the rename popover offers for each speaker. `.none` offers nothing,
  /// as before.
  var renameSuggestions: SpeakerRenameSuggestions = .none
  /// #3147 PR4A: the font of each turn's time. The 14 pt helper token by default, so the
  /// transcript page, the meeting page and Transcribe a File draw the same time (#4611).
  var timeFont: Font = .stHelper
  /// The speaker look for every turn shown here, worked out by a caller that draws one turn per
  /// view over a longer list (the meeting page). Nil works it out from `turns` alone.
  var speakerLook: TurnSpeakerStyle.Look? = nil
  /// #4611 T5/T8: the turn playback is in, tinted while Follow playback is on (the transcript
  /// page). Nil tints nothing.
  var activeTurnID: String? = nil
  @ViewBuilder let fallback: () -> Fallback

  /// No `ScrollView` of its own (found by chunk review): both callers already embed this
  /// view inside a container that scrolls the WHOLE page — the wizard's Done step and
  /// History's detail view alike. A nested `ScrollView` with no height of its own has nothing
  /// to size against and collapses instead of growing with the text, exactly the "renders
  /// exactly today's plain text" contract this view exists to preserve.
  ///
  /// `LazyVStack`, not `VStack` (found by cloud review, round 5): a multi-hour recording has
  /// thousands of turns, each row carrying its own rename state and popover, and the eager
  /// stack built and laid out every one of them at once inside the callers' scroll views.
  /// Rows now materialise as they scroll into view; a rename popover only ever belongs to a
  /// visible row, so the per-row state a lazy stack discards off-screen is never in use.
  var body: some View {
    if let turns {
      LazyVStack(alignment: .leading, spacing: 16) {
        // #4001 H11: surviving unique-ID turns keep their keys when other turns
        // are hidden or shown. Reused IDs can retain state across replacements.
        ForEach(TurnSpeakerStyle.rows(turns), id: \.key) { row in
          let look = speakerLook ?? row.look
          TurnRowView(
            turn: row.turn, accent: look.accent, continuesSpeaker: look.continuesSpeaker,
            onRename: onRename, onRenameCancelled: onRenameCancelled,
            onPlayFrom: onPlayFrom, renameSuggestions: renameSuggestions, timeFont: timeFont)
          .background {
            if let activeTurnID, row.turn.turnID == activeTurnID {
              Color.stAccent.opacity(0.08)
                .padding(.horizontal, -DesignSpacing.sm)
                .padding(.vertical, -DesignSpacing.xs)
                .accessibilityHidden(true)
            }
          }
        }
      }
      .onAppear(perform: onTurnsDisplayed)
    } else {
      fallback()
    }
  }
}

/// Who-is-speaking styling for a turn list (founder, #4611): each named speaker takes the next
/// speaker color in order of first appearance (a seventh reuses the first), and a turn right
/// after one by the same speaker leaves its name out. Unknown and "both" turns get no color, nor
/// do the paragraphs of a one-voice transcript (#4611 T4: name and color only with several).
enum TurnSpeakerStyle {
  struct Look: Equatable {
    /// The speaker's color index, or nil for an unknown or "both" turn.
    let colorIndex: Int?
    let continuesSpeaker: Bool
    var accent: Color? { colorIndex.map(Color.speakerColor(forIndex:)) }
  }

  struct Row {
    let key: TurnRowKey
    let turn: TranscriptDocumentPresenter.RenderedTurn
    let look: Look
  }

  static func isNamedSpeaker(_ id: String) -> Bool {
    id != TurnAssembler.unknownSpeakerID && id != TurnAssembler.bothSpeakersID
      && id != SingleSpeakerParagraphs.speakerID
  }

  static func rows(_ turns: [TranscriptDocumentPresenter.RenderedTurn]) -> [Row] {
    var order: [String: Int] = [:]
    var previous: String?
    return TurnRowKey.keyed(turns).map { key, turn in
      let id = turn.speakerId
      let named = isNamedSpeaker(id)
      var index: Int?
      if named {
        if order[id] == nil { order[id] = order.count }
        index = order[id]
      }
      defer { previous = id }
      return Row(
        key: key, turn: turn,
        look: Look(colorIndex: index, continuesSpeaker: named && previous == id))
    }
  }

  /// A contiguous run of turns sharing one pinned speaker header and continuous color rail
  /// (EnviousMeet finished transcripts, #5740). Adjacent named turns with the exact same
  /// `speakerId` merge into one run; speaker changes, `unknown`, `both`,
  /// `SingleSpeakerParagraphs.speakerID`, and rows matching `breaksRun` (e.g. gap markers)
  /// break the run so a rail never bridges across them.
  struct Run {
    var id: TurnRowKey { rows[0].key }
    let colorIndex: Int?
    let isNamedSpeaker: Bool
    let rows: [Row]

    var accent: Color? { colorIndex.map(Color.speakerColor(forIndex:)) }
    var firstRow: Row { rows[0] }
    var continuationRows: ArraySlice<Row> { rows.dropFirst() }
  }

  static func runs(
    _ rows: [Row], breaksRun: (Row) -> Bool = { _ in false }
  ) -> [Run] {
    var result: [Run] = []
    var current: [Row] = []
    var currentSpeakerID: String?
    var currentColorIndex: Int?
    var currentIsNamed = false

    func flush() {
      guard !current.isEmpty else { return }
      result.append(
        Run(colorIndex: currentColorIndex, isNamedSpeaker: currentIsNamed, rows: current))
      current = []
      currentSpeakerID = nil
      currentColorIndex = nil
      currentIsNamed = false
    }

    for row in rows {
      let id = row.turn.speakerId
      let named = isNamedSpeaker(id)
      if breaksRun(row) {
        flush()
        result.append(Run(colorIndex: row.look.colorIndex, isNamedSpeaker: named, rows: [row]))
        continue
      }
      if named, currentIsNamed, currentSpeakerID == id {
        current.append(row)
      } else {
        flush()
        current = [row]
        currentSpeakerID = id
        currentColorIndex = row.look.colorIndex
        currentIsNamed = named
      }
    }
    flush()
    return result
  }
}

extension Color {
  /// The speaker palette from `DESIGN.md`, in order; a seventh speaker reuses the first.
  static func speakerColor(forIndex index: Int) -> Color {
    let palette: [Color] = [
      .stSpeaker1, .stSpeaker2, .stSpeaker3, .stSpeaker4, .stSpeaker5, .stSpeaker6,
    ]
    return palette[index % palette.count]
  }
}

/// A turn row's identity in `TurnDocumentView` (#4001 H11): the turn's id and its occurrence
/// among turns with the same id in one document.
struct TurnRowKey: Hashable {
  let turnID: String
  let occurrence: Int

  /// Each turn's id and its zero-based occurrence among matching ids.
  /// Valid producer output has unique IDs; duplicate data still receives
  /// distinct keys. Occurrences do not establish semantic identity across edits.
  /// Keeping the count separate makes ["x", "x", "x#1"] collision-free.
  /// Plain value code with no main-actor isolation.
  static func keyed(_ turns: [TranscriptDocumentPresenter.RenderedTurn])
    -> [(key: TurnRowKey, turn: TranscriptDocumentPresenter.RenderedTurn)]
  {
    var seen: [String: Int] = [:]
    return turns.map { turn in
      let occurrence = seen[turn.turnID, default: 0]
      seen[turn.turnID] = occurrence + 1
      return (TurnRowKey(turnID: turn.turnID, occurrence: occurrence), turn)
    }
  }
}

/// A failed rename write. `currentName` is the re-read, currently-saved name (plan §9: "Revert
/// popover's TextField to the LAST KNOWN GOOD name ... re-read, not the value the user typed"),
/// `nil` if the speaker still has no name — the caller performs the actual re-read; this type
/// only carries the result back into the popover.
struct RenameFailure: Equatable, Sendable {
  let message: String
  let currentName: String?
  /// Two consecutive failures with the same message and name must still read as DIFFERENT
  /// values, or `RenamePopoverView`'s `.onChange(of: failure)` never fires for the second
  /// and its `hasCommitted` guard stays stuck, so an outside click no longer commits (found
  /// by second-pass review).
  let attemptID = UUID()

  /// #3142: the two outcomes both rename paths (History and Transcribe a File) report,
  /// authored once.
  static var couldNotSaveName: String {
    String(
      localized: "Couldn't save the name.",
      comment: "Speaker rename popover: saving the new name failed.")
  }
  static var recordingRemoved: String {
    String(
      localized: "This recording was removed from History.",
      comment:
        "Speaker rename popover: the recording no longer exists in History, so the name was not saved."
    )
  }
}

private struct TurnRowView: View {
  let turn: TranscriptDocumentPresenter.RenderedTurn
  /// The speaker's color for the name and the bar beside the words; nil draws neither.
  let accent: Color?
  /// The same speaker spoke the turn before: the name is left out (the time stays).
  let continuesSpeaker: Bool
  let onRename: (String, String) async -> RenameFailure?
  let onRenameCancelled: () -> Void
  let onPlayFrom: ((Int) -> Void)?
  let renameSuggestions: SpeakerRenameSuggestions
  let timeFont: Font

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        // #4611 T4: a one-voice paragraph shows no name; only its time.
        if !continuesSpeaker, turn.speakerId != SingleSpeakerParagraphs.speakerID {
          TurnSpeakerLabel(
            turn: turn, accent: accent, onRename: onRename,
            onRenameCancelled: onRenameCancelled, renameSuggestions: renameSuggestions)
        }
        TurnTimeControl(turn: turn, onPlayFrom: onPlayFrom, timeFont: timeFont)
      }
      TurnPassageContent(turn: turn)
    }
    // The speaker's bar (founder, #4611): a thin line of their color down the turn's left edge.
    .padding(.leading, accent == nil ? 0 : DesignSpacing.lg)
    .overlay(alignment: .leading) {
      if let accent {
        Capsule().fill(accent).frame(width: 3)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
    }
  }
}

/// Speaker name header control shared by `TurnDocumentView` rows and `MeetingAfterTurnList`
/// pinned section headers. A real `Button`, never a bare tap gesture (per
/// `accessibility-semantic-controls`) — it inherits AX role, keyboard activation, and focus
/// order. `"unknown"` and `"both"` never get one: `turn.speakerName == nil` is the same signal
/// for BOTH "unnamed real speaker" and "unknown classification," so the tap target is gated on
/// `speakerId`, not on the name.
struct TurnSpeakerLabel: View {
  let turn: TranscriptDocumentPresenter.RenderedTurn
  let accent: Color?
  let onRename: (String, String) async -> RenameFailure?
  let onRenameCancelled: () -> Void
  let renameSuggestions: SpeakerRenameSuggestions
  @Environment(\.colorScheme) private var colorScheme
  @State private var isRenaming = false
  @State private var draftName = ""
  @State private var renameFailure: RenameFailure?
  /// Captured when the popover opens, never read live off `turn` at commit
  /// time: a retry can reuse a persisted turn ID with changed content or
  /// speaker assignment. Commit targets the speaker the user opened.
  @State private var renamingSpeakerId: String?

  var body: some View {
    let displayName =
      turn.speakerName
      ?? String(
        localized: "Unknown speaker",
        comment: "Transcript turn header when the speaker has no name.")
    if turn.speakerId == TurnAssembler.unknownSpeakerID
      || turn.speakerId == TurnAssembler.bothSpeakersID
    {
      Text(displayName)
        .font(.stRowLabel)
        .foregroundStyle(Color.stTextSecondary)
    } else {
      Button {
        renamingSpeakerId = turn.speakerId
        draftName = turn.speakerName ?? ""
        renameFailure = nil
        isRenaming = true
      } label: {
        Text(displayName)
          .font(.stRowLabel)
          // #5452: no light speaker color reaches 4.5:1 on Sunlit cards, so in light the name
          // is dark text and the bar beside the words keeps the speaker's color.
          .foregroundStyle(
            colorScheme == .dark ? (accent ?? Color.stTextPrimary) : Color.stTextPrimary)
      }
      .buttonStyle(.plain)
      .accessibilityLabel("Rename speaker")
      .accessibilityValue(displayName)
      .popover(isPresented: $isRenaming) {
        RenamePopoverView(
          name: $draftName,
          failure: renameFailure,
          suggestions: renameSuggestions.names(for: renamingSpeakerId ?? turn.speakerId),
          onCommit: { name in commitRename(name) },
          onCancel: {
            renameFailure = nil
            isRenaming = false
            onRenameCancelled()
          })
        .sunlitPopoverBackground()
      }
    }
  }

  /// On failure, reopens (or keeps open) the popover showing the error and the reverted name;
  /// on success it closes. `isRenaming = true` is required even when it is already true: an
  /// outside-click commit has ALREADY dismissed the popover (SwiftUI cleared the binding before
  /// `.onDisappear` fired), so without this the failure and restored name would land on an
  /// already-gone view (found by chunk review r3).
  private func commitRename(_ name: String) {
    guard let id = renamingSpeakerId else {
      isRenaming = false
      return
    }
    Task {
      if let failure = await onRename(id, name) {
        // The field reverts to the re-read current name (plan §9), never the rejected input;
        // seeded HERE on the row's own binding so it holds whether the popover instance
        // survived (Enter) or is about to be recreated (outside click).
        draftName = failure.currentName ?? ""
        renameFailure = failure
        isRenaming = true
      } else {
        renameFailure = nil
        isRenaming = false
      }
    }
  }
}

/// Turn timestamp / "play from here" control shared by `TurnDocumentView` and
/// `MeetingAfterTurnList`. #4611 D15: a purple time means "play from here", as note times do.
/// Where the turn cannot play, its time stays plain; with times hidden, the play button returns.
/// When `quiet` is true (continuation sub-turns inside a speaker run, #5740), playable times
/// rest in `stTextSecondary` and shift to `stAccent` on hover so they do not read as headers.
struct TurnTimeControl: View {
  let turn: TranscriptDocumentPresenter.RenderedTurn
  let onPlayFrom: ((Int) -> Void)?
  let timeFont: Font
  var quiet = false
  @State private var isHovered = false

  var body: some View {
    if let timeLabel = turn.timeLabel {
      if let onPlayFrom, let startMs = turn.startMs {
        Button {
          onPlayFrom(startMs)
        } label: {
          Text(timeLabel)
            .font(timeFont)
            .monospacedDigit()
            .foregroundStyle(quiet && !isHovered ? Color.stTextSecondary : Color.stAccent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(
          Text(
            "Play from here",
            comment: "EnviousMeet transcript: plays the recording from this turn's start.")
        )
        .accessibilityLabel(
          Text(
            "Play from \(timeLabel)",
            comment:
              "EnviousMeet transcript, VoiceOver: a turn's time that plays the recording from there. %@ is the time."
          ))
      } else {
        Text(timeLabel)
          .font(timeFont)
          .monospacedDigit()
          .foregroundStyle(Color.stTextSecondary)
      }
    } else if let onPlayFrom, let startMs = turn.startMs {
      Button {
        onPlayFrom(startMs)
      } label: {
        Image(systemName: "play.circle")
          .foregroundStyle(quiet && !isHovered ? Color.stTextSecondary : Color.stAccent)
      }
      .buttonStyle(.borderless)
      .onHover { isHovered = $0 }
      .help(
        Text(
          "Play from here",
          comment: "EnviousMeet transcript: plays the recording from this turn's start.")
      )
      .accessibilityLabel(
        Text(
          "Play from here",
          comment: "EnviousMeet transcript: plays the recording from this turn's start."))
    }
  }
}

/// Selectable passage text (plain or marked-up) plus the per-turn uncleaned disclosure
/// (#2851 §3 D), shared by `TurnDocumentView` and `MeetingAfterTurnList`.
struct TurnPassageContent: View {
  let turn: TranscriptDocumentPresenter.RenderedTurn
  @Environment(\.historyHighlightQuery) private var searchQuery

  var body: some View {
    switch turn.content {
    case .plain(let text):
      Group {
        if turn.showsListBullets {
          HistoryListText(text: text, query: searchQuery)
        } else {
          HistoryParagraphText.searchText(text, query: searchQuery)
        }
      }
      .textSelection(.enabled)
    case .markedUp(let diff):
      MarkedUpPassageText(segments: diff.segments)
    }
    if turn.isUncleaned {
      Text("Not fully polished")
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
    }
  }
}

/// One passage of marked-up text — red struck-through removals, green-tinted
/// changes/adds. The colours come from `MarkUpPalette`, the same table the wizard's
/// whole-document `markedUpText` reads (#2817 finding 5: this view painted orange and no red).
///
/// One `Text` per passage rather than one per document, so a 20,000-word transcript is forty-odd
/// small layouts instead of one that re-lays out on every scroll (finding 5, the lag half).
///
/// The one home for how a marked-up passage is selectable and spoken, shared by History's turn
/// rows and Transcribe a File's passages. Text selection stays enabled on the visible text, and the
/// marks (colour and strikethrough say nothing aloud) are spoken as words ("Removed: um.") through
/// `accessibilityRepresentation`.
///
/// #3573: with the dev app launched through LaunchServices, an outside accessibility client reading
/// History's two-speaker Marked up view crashed unchanged main (selection plus a custom
/// `.accessibilityLabel` on the same text) in 3 of 3 launches. Label alone, selection alone and
/// selection plus this representation each had no crash in 2 of 2 launches; putting the label
/// before the selection still crashed 2 of 2. This view had no crash in 5 of 5 launches and exposed
/// "Hello Removed: um. world today.". A direct executable launch did not reproduce the crash on
/// unchanged main. Not live-verified: Transcribe a File, and VoiceOver focus, selection
/// announcements and copy behaviour.
struct MarkedUpPassageText: View {
  let segments: [WordDiff.Segment]
  @Environment(\.historyHighlightQuery) private var searchQuery

  var body: some View {
    let styled = TranscribeFileExport.markedUpText(segments)
    let visible = searchQuery.isEmpty ? styled : HistoryParagraphText.highlighting(
      styled, in: String(styled.characters), query: searchQuery, markedUp: true)
    Text(visible)
      .textSelection(.enabled)
      .accessibilityRepresentation {
        Text(TranscribeFileExport.markedUpAccessibilityText(segments))
      }
  }
}

/// Blank reverts; duplicate names allowed; 60-character cap; Enter commits, Escape cancels,
/// dismissing by clicking outside ALSO commits (#2811 addendum §3d). SwiftUI has no direct
/// "dismissed by outside click" event — only `.onExitCommand` for Escape specifically — so
/// this distinguishes the two via a flag Escape sets before dismissal, and treats ANY OTHER
/// disappearance (`.onDisappear`, which fires for outside-click dismissal too) as a commit
/// attempt. Escape's own flag makes it read as a cancel instead, even though both paths
/// dismiss through the same SwiftUI mechanism.
///
/// The field is a BINDING to the row's draft, never a `@State` seeded in `init` (found by
/// Live UAT, 2026-09-13: the popover opened EMPTY for "Speaker 1"). macOS builds a
/// popover's content before it is first shown, and a `State(initialValue:)` set in `init`
/// counts only for that first construction, so the field kept the empty draft it was built
/// with. The row sets the draft on open and on a failed commit (plan §9's revert), and the
/// two dismissal guards are reset on every appearance for the same reason: this instance
/// can be reused across presentations, and a `hasCommitted` left over from the last one
/// would turn the next outside click into a silent no-op.
///
/// `failure` renders inline when the caller's last commit attempt failed (plan §7).
///
/// #4013 r3 F3: `suggestions` (this meeting's participants and the user's kept names) are
/// buttons above the field. Choosing one commits it through the same `onCommit`, once, spelled
/// exactly as saved (the 60-character cap is for typing, so a long participant name is not cut).
/// Keyboard focus stays in the field, as before (#4013 UAT: focusable suggestion buttons took
/// focus from it when the popover opened): Down and Up highlight a suggestion and scroll it into
/// view, Return chooses the highlighted one, typing clears the highlight
/// (`RenameSuggestionHighlight`). Each suggestion is a real button, so VoiceOver and Full
/// Keyboard Access reach and activate it directly; Escape cancels wherever focus is.
private struct RenamePopoverView: View {
  @Binding var name: String
  let failure: RenameFailure?
  let suggestions: [String]
  let onCommit: (String) -> Void
  let onCancel: () -> Void
  @State private var didCancelExplicitly = false
  @State private var hasCommitted = false
  @State private var highlight = RenameSuggestionHighlight()
  @FocusState private var fieldFocused: Bool
  private static let maxLength = 60

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if !suggestions.isEmpty { suggestionList }
      // The field shows only a placeholder, so it needs its own accessible name (#4545).
      let speakerName: LocalizedStringKey = "Speaker name"
      TextField(speakerName, text: $name)
        .accessibilityLabel(Text(speakerName))
        .focused($fieldFocused)
        .settingsFieldChrome(focused: $fieldFocused)
        .frame(width: 200)
        .onSubmit {
          if let choice = highlight.choice(in: suggestions) {
            choose(choice)
          } else {
            commit()
          }
        }
        .onKeyPress(.downArrow) { highlight.down(in: suggestions) ? .handled : .ignored }
        .onKeyPress(.upArrow) { highlight.up(in: suggestions) ? .handled : .ignored }
        .onChange(of: name) { _, newValue in
          highlight.fieldEdited()
          if newValue.count > Self.maxLength { name = String(newValue.prefix(Self.maxLength)) }
        }
      if let failure {
        Text(failure.message)
          .font(.stHelper)
          .foregroundStyle(Color.stError)
      }
    }
    .padding(8)
    // On the whole popover, so Escape cancels from the field or from a suggestion button that
    // Full Keyboard Access focused; a dismissal without this flag would commit.
    .onExitCommand {
      didCancelExplicitly = true
      onCancel()
    }
    .onAppear {
      hasCommitted = false
      didCancelExplicitly = false
      highlight.clear()
      fieldFocused = true
    }
    .onChange(of: suggestions) { _, newValue in highlight.listChanged(to: newValue) }
    .onChange(of: failure) { _, newValue in
      guard newValue != nil else { return }
      hasCommitted = false
      didCancelExplicitly = false
    }
    .onDisappear {
      guard !didCancelExplicitly, !hasCommitted else { return }
      commit()
    }
  }

  private var suggestionList: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text("Suggestions", comment: "Speaker rename popover: heading above names to choose from.")
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .accessibilityAddTraits(.isHeader)
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            // Names are unique in the list (`SpeakerRenameSuggestions.names(for:)`).
            ForEach(suggestions, id: \.self) { suggestion in
              Button {
                choose(suggestion)
              } label: {
                // A participant's name is content, never a translation key.
                Text(verbatim: suggestion)
                  .font(.stBody)
                  .foregroundStyle(Color.stTextPrimary)
                  .lineLimit(2)
                  .multilineTextAlignment(.leading)
                  .padding(.horizontal, 4)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .contentShape(Rectangle())
              }
              .buttonStyle(.borderless)
              .padding(.vertical, 3)
              .background(
                RoundedRectangle(cornerRadius: 4)
                  .fill(highlight.name == suggestion ? Color.stAccentLight : .clear))
              .accessibilityAddTraits(highlight.name == suggestion ? .isSelected : [])
              .id(suggestion)
            }
          }
        }
        .frame(width: 200)
        .frame(maxHeight: 160)
        .fixedSize(horizontal: false, vertical: suggestions.count <= 5)
        // A highlight below the fold scrolls into view.
        .onChange(of: highlight.name) { _, name in
          if let name { proxy.scrollTo(name) }
        }
      }
    }
  }

  /// A chosen suggestion is the name. `hasCommitted` is the one gate for every commit (choosing,
  /// Return in the field, the outside click): while one write is pending no other is sent, and
  /// a failure (`onChange(of: failure)`) opens it again for a retry.
  private func choose(_ suggestion: String) {
    guard !hasCommitted else { return }
    hasCommitted = true
    onCommit(suggestion)
  }

  private func commit() {
    guard !hasCommitted else { return }
    hasCommitted = true
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      onCancel()
      return
    }
    onCommit(trimmed)
  }
}
