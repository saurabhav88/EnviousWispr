import AppKit
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

// What stands around the transcript on step 4 of Transcribe a File: its sound, "Take it with
// you" and "Who is talking" beside it, or the slim row under it on a narrow page.

// MARK: - Sound

/// The sound of the finished document (#5613): the original file's player, the turn being heard,
/// and which speaker is being played alone. Kept by `TranscribeFileDoneSoundScope`, so it lives
/// exactly as long as the page.
@MainActor
@Observable
final class TranscribeFileDoneSound {
  let playback: ImportedRowPlayback
  private(set) var rowID: UUID?
  var follow: MeetingAfterPresentation.Follow = .following
  var activeTurnID: String?
  /// Whether anything of this document has played yet.
  private(set) var hasPlayed = false
  private var speakerID: String?
  var locateRequested = false
  /// What Locate original answered, until something plays.
  var locateAnswer: (text: String, isError: Bool)?
  /// The silent picture that follows `player` (#5634); nil without a player.
  private(set) var video: FileVideoFollower?
  /// The picture runs only while both hold: the window can be seen, and the page has its place.
  @ObservationIgnored var windowIsOnScreen = true { didSet { tellVideoWhetherSeen() } }
  var hasVideoPlace = false { didSet { tellVideoWhetherSeen() } }
  /// What the parts above the words of a narrow page do for the picture.
  var videoSpare = TranscribeFileVideoSpare()
  /// Whether the page shows the picture now.
  var showsVideo: Bool { hasVideoPlace && video?.status == .showing }

  /// `playback` is replaceable so a test never opens a speaker.
  init(playback: ImportedRowPlayback = ImportedRowPlayback()) {
    self.playback = playback
  }

  var player: MeetingPlaybackController? { rowID.flatMap { playback.activePlayer(for: $0) } }

  var sourceLine: HistoryTranscriptPresentation.SourceLine {
    HistoryTranscriptPresentation.sourceLine(state: playback.sourceState, playable: player != nil)
  }

  /// The tinted turn: only once playback has started.
  var shownTurnID: String? {
    guard let player, player.state != .idle, player.state != .starting else { return nil }
    return activeTurnID
  }

  var offersReturnToPlayback: Bool { follow == .suspended && player?.state == .playing }

  /// Only a scroll while playing pauses following; reading before Play does not.
  func readerScrolled() {
    if follow == .following, player?.state == .playing { follow = .suspended }
  }

  /// One follower for each player: a new player, or none, lets go of the last one and its file.
  func matchVideo() {
    let player = player
    guard video?.sound !== player else { return }
    video?.drop()
    video = nil
    guard let player, let rowID, let source = playback.playableSource(for: rowID) else { return }
    video = FileVideoFollower(
      sound: player, url: source.url, isOnScreen: windowIsOnScreen && hasVideoPlace)
  }

  private func tellVideoWhetherSeen() { video?.isOnScreen = windowIsOnScreen && hasVideoPlace }

  /// The page left: the player and its picture go. Named for the page, not "close": a close
  /// call in this module counts as closing a window (`OverlayRetainedWindowTests`).
  func pageLeft() {
    playback.dropPlayer()
    matchVideo()
  }

  /// Another History row (another file), or none: nothing of the last one stays.
  func show(_ rowID: UUID?) {
    guard rowID != self.rowID else { return }
    self.rowID = rowID
    if let rowID { playback.discardPlaybackForAnotherRow(rowID) } else { playback.dropPlayer() }
    matchVideo()
    follow = .following
    activeTurnID = nil
    hasPlayed = false
    speakerID = nil
    locateAnswer = nil
  }

  /// Opens the original of the row on show the way History does. `attempt`: the run that wrote
  /// this document; a row that another run has written since is another document.
  func openOriginal(
    attempt: UUID?, sources: any ImportedSourceAccessing, transcripts: TranscriptCoordinator,
    arbiter: PlaybackArbiter?
  ) async {
    guard let rowID else { return }
    defer { matchVideo() }
    guard let row = transcripts.currentRow(id: rowID) else {
      playback.dropPlayerForMissingRow(rowID, transcripts: transcripts)
      return
    }
    guard row.importAttemptID == attempt else {
      playback.dropPlayerForRewrittenRow()
      return
    }
    await playback.refreshSource(
      rowID: rowID, sources: sources, transcripts: transcripts, arbiter: arbiter)
  }

  /// The player moved on; true when this document is heard for the first time.
  func playerMoved(to state: MeetingPlaybackController.State?) -> Bool {
    guard state == .playing else { return false }
    locateAnswer = nil
    defer { hasPlayed = true }
    return !hasPlayed
  }

  /// Whether this speaker, alone, is what is being heard.
  func isHearing(_ speaker: String) -> Bool {
    guard speakerID == speaker, let player, player.ranges != nil else { return false }
    return player.state == .playing || player.state == .starting
  }

  /// Plays only this speaker's turns, or pauses when that is what plays.
  func hear(_ speaker: String, turns: [Turn]) {
    guard let player else { return }
    guard !isHearing(speaker) else {
      player.pause()
      return
    }
    speakerID = speaker
    follow = .following
    player.play(only: SpeakerPlaylist.ranges(turns: turns, speakerID: speaker))
  }
}

/// Owns Done's sound: opens the original of this run's History row the way History does, and
/// lets go of it when the page leaves, another file takes its place or the person starts over.
struct TranscribeFileDoneSoundScope<Content: View>: View {
  /// This run's History row; nil when the words are only on this screen, which have no player.
  let rowID: UUID?
  /// The run that wrote the row. A row another run has written since is not this document.
  let attempt: UUID?
  let onFirstPlay: () -> Void
  @ViewBuilder let content: (TranscribeFileDoneSound) -> Content

  @State private var sound = TranscribeFileDoneSound()
  @Environment(TranscriptCoordinator.self) private var transcripts: TranscriptCoordinator?
  @Environment(MeetingCoordinator.self) private var meetings: MeetingCoordinator?
  @Environment(ImportedSources.self) private var sources: ImportedSources?
  @Environment(MainWindowOnScreen.self) private var window: MainWindowOnScreen?

  private struct SourceKey: Equatable {
    let rowID: UUID?
    let revision: Int?
    let reference: ImportedSourceReference?
    let rowAttempt: UUID?
    let attempt: UUID?
  }

  private var sourceKey: SourceKey {
    let row = rowID.flatMap { transcripts?.currentRow(id: $0) }
    return SourceKey(
      rowID: rowID, revision: rowID.flatMap { sources?.revision(for: $0) },
      reference: row.flatMap { ImportedSourceReference($0) }, rowAttempt: row?.importAttemptID,
      attempt: attempt)
  }

  var body: some View {
    content(sound)
      .background {
        if let rowID, let sources, transcripts != nil {
          Color.clear
            .historyTranscriptLocate(
              rowID: rowID, sources: sources,
              isPresented: Binding(
                get: { sound.locateRequested }, set: { sound.locateRequested = $0 }),
              onResult: { sound.locateAnswer = ($0, $1) })
        }
      }
      .onChange(of: rowID, initial: true) { sound.show(rowID) }
      .task(id: sourceKey) {
        guard let sources, let transcripts else { return }
        await sound.openOriginal(
          attempt: attempt, sources: sources, transcripts: transcripts,
          arbiter: meetings?.playbackArbiter)
      }
      // As in History: browsing other rows never unloads the row this page shows.
      .task(id: rowID) { if let rowID { await transcripts?.holdCatalogDetail(rowID) } }
      .onChange(of: sound.player?.state) { _, state in
        if sound.playerMoved(to: state) { onFirstPlay() }
      }
      // A player can also end by itself, when its file is deleted or can no longer be read.
      .onChange(of: sound.player.map { ObjectIdentifier($0) }) { sound.matchVideo() }
      .onChange(of: window?.isOnScreen ?? true, initial: true) { _, isOnScreen in
        sound.windowIsOnScreen = isOnScreen
      }
      .onDisappear { sound.pageLeft() }
  }
}

// MARK: - Who is talking

/// One named speaker of the document, in order of first appearance.
struct TranscribeFileSpeaker: Identifiable, Equatable {
  let id: String
  let name: String
  let colorIndex: Int
  /// Whether `SpeakerPlaylist` finds anything to play: a turn with a usable start and end.
  let isTimed: Bool

  static func all(turns: [Turn]?, names: [String: String]) -> [TranscribeFileSpeaker] {
    guard let turns else { return [] }
    let timed = Set(
      turns.filter { turn in
        guard let start = turn.startMs, let end = turn.endMs else { return false }
        return end > start
      }.map(\.speakerId))
    return MeetingAfterPresentation.speakerColorIndices(turns: turns)
      .sorted { $0.value < $1.value }
      .map { id, index in
        TranscribeFileSpeaker(
          id: id, name: names[id] ?? "", colorIndex: index, isTimed: timed.contains(id))
      }
  }
}

/// The speakers, each with a button that plays only them and a field that names them.
private struct TranscribeFileSpeakersCard: View {
  let speakers: [TranscribeFileSpeaker]
  /// Nil while nothing can be played: the buttons are absent then, never dead.
  let isHearing: ((String) -> Bool)?
  let onHear: (String) -> Void
  let onRename: (String, String) async -> RenameFailure?
  let onRenameCancelled: () -> Void

  /// How many are shown before "Show more": a call with eleven people keeps the page's height.
  private static let firstShown = 3
  @State private var showsAll = false

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      ViewThatFits(in: .horizontal) {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.lg) {
          heading.fixedSize()
          Spacer(minLength: 0)
          note.fixedSize()
        }
        VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
          heading
          note
        }
      }
      .padding(.bottom, DesignSpacing.xxs)
      ForEach(showsAll ? speakers : Array(speakers.prefix(Self.firstShown))) { speaker in
        HStack(alignment: .top, spacing: DesignSpacing.lg) {
          if let isHearing { hearButton(speaker, isHearing: isHearing(speaker.id)) }
          Circle()
            .fill(Color.speakerColor(forIndex: speaker.colorIndex))
            .frame(width: 11, height: 11)
            .frame(height: 32)
            .accessibilityHidden(true)
          TranscribeFileSpeakerNameField(
            name: speaker.name, onCommit: { await onRename(speaker.id, $0) },
            onCancel: onRenameCancelled)
        }
      }
      if speakers.count > Self.firstShown {
        Button {
          showsAll.toggle()
        } label: {
          Text(verbatim: showsAll ? Self.showLess : Self.showMore(speakers.count - Self.firstShown))
            .font(.stRowLabel)
            .foregroundStyle(Color.stAccent)
            .frame(minHeight: 28)
            .settingsHoverQuiet(inset: 0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
      }
    }
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, SettingsLayout.rowPaddingH)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .modifier(TranscribeFileDoneCard())
  }

  static var title: String {
    String(
      localized: "Who is talking",
      comment: "Transcribe a File, Done step: heading of the list of speakers. Drawn in capitals.")
  }

  static func hearLabel(_ speaker: TranscribeFileSpeaker, _ isHearing: Bool) -> String {
    isHearing
      ? HistoryTranscriptPresentation.playLabel(.pause)
      : String(
        localized: "Play only \(speaker.name)",
        comment:
          "Transcribe a File, Done step: button that plays only what this person says. %@ is their name."
      )
  }

  private var heading: some View { TranscribeFileDoneHeading(title: Self.title) }

  private var note: some View {
    Text(
      "Type a name",
      comment:
        "Transcribe a File, Done step: beside the list of speakers, whose names can be changed."
    )
    .font(.stHelper)
    .foregroundStyle(Color.stTextSecondary)
  }

  private func hearButton(_ speaker: TranscribeFileSpeaker, isHearing: Bool) -> some View {
    let label = Self.hearLabel(speaker, isHearing)
    return Button {
      onHear(speaker.id)
    } label: {
      Image(systemName: isHearing ? "pause.fill" : "play.fill")
        .font(.stHelper)
        .foregroundStyle(Color.stAccent)
        .frame(width: 32, height: 32)
        .background(Color.stAccentLight, in: Circle())
        .overlay(Circle().strokeBorder(Color.stAccent, lineWidth: 1).allowsHitTesting(false))
        .settingsHoverQuiet(inset: 0)
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .disabled(!speaker.isTimed)
    .help(label)
    .accessibilityLabel(label)
  }

  private static var showLess: String {
    String(
      localized: "Show less",
      comment: "History dictation card: shows only the first lines of the text again.")
  }

  private static func showMore(_ count: Int) -> String {
    count == 1
      ? String(
        localized: "Show 1 more",
        comment: "Transcribe a File, Done step: shows the one speaker that is not listed yet.")
      : String(
        localized: "Show \(count) more",
        comment:
          "Transcribe a File, Done step: shows the speakers not listed yet. %lld is how many, two or more."
      )
  }
}

/// What is typed into one speaker's name field, under the rules of the document's rename popover:
/// 60 characters, Return or leaving the field saves, Escape or a blank name keeps the old one,
/// and a name that could not be saved goes back to the saved one and says so.
@MainActor
@Observable
final class TranscribeFileSpeakerNameDraft {
  private static let maxLength = 60
  var typed = ""
  private(set) var failure: RenameFailure?
  /// The name on its way to History, so Return and then leaving the field send it once.
  private var sent: String?

  func show(_ name: String) { typed = name }

  func forgetFailure() { failure = nil }

  func limitLength() {
    if typed.count > Self.maxLength { typed = String(typed.prefix(Self.maxLength)) }
  }

  /// Saves what is typed in place of `name`. The task ends with the answer; nil when there is
  /// nothing to save.
  @discardableResult
  func commit(
    over name: String, save: @escaping (String) async -> RenameFailure?, cancel: () -> Void
  ) -> Task<Void, Never>? {
    let wanted = typed.trimmingCharacters(in: .whitespacesAndNewlines)
    guard wanted != sent ?? name else {
      typed = wanted
      return nil
    }
    guard !wanted.isEmpty else {
      typed = name
      cancel()
      return nil
    }
    typed = wanted
    sent = wanted
    return Task {
      let failed = await save(wanted)
      // A later name is on its way already; its own answer decides.
      guard sent == wanted else { return }
      sent = nil
      failure = failed
      if let failed { typed = failed.currentName ?? name }
    }
  }
}

/// A speaker's name, changed in place. `TranscribeFileSpeakerNameDraft` has the rules.
private struct TranscribeFileSpeakerNameField: View {
  let name: String
  let onCommit: (String) async -> RenameFailure?
  let onCancel: () -> Void

  @State private var draft = TranscribeFileSpeakerNameDraft()
  @FocusState private var focused: Bool
  @State private var field = HistoryMenuAnchorHolder()
  @State private var clicks: Any?
  @Environment(\.historyClickMonitor) private var clickMonitor

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xs) {
      TextField("Speaker name", text: $draft.typed)
        .font(.stRowLabel)
        .focused($focused)
        .settingsFieldChrome(focused: $focused)
        .background(HistoryMenuAnchor(holder: field))
        .onSubmit(commit)
        .onExitCommand {
          draft.show(name)
          draft.forgetFailure()
          onCancel()
          focused = false
        }
        .accessibilityLabel("Rename speaker")
      if let failure = draft.failure {
        Text(failure.message)
          .font(.stHelper)
          .foregroundStyle(Color.stError)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .onChange(of: name, initial: true) { if !focused { draft.show(name) } }
    .onChange(of: draft.typed) { draft.limitLength() }
    .onChange(of: focused) { _, isFocused in
      if isFocused {
        draft.forgetFailure()
        watchClicks()
      } else {
        stopWatchingClicks()
        commit()
      }
    }
    .onDisappear {
      stopWatchingClicks()
      if focused { commit() }
    }
  }

  private func commit() { draft.commit(over: name, save: onCommit, cancel: onCancel) }

  /// A press on a button does not take the keyboard from a field, so the name typed just before
  /// Copy everything would be left out of the copy. The press outside ends the editing instead,
  /// before the button acts on its release.
  private func watchClicks() {
    guard clicks == nil else { return }
    clicks = clickMonitor?.install { [weak field] event in
      guard event.type == .leftMouseDown else { return }
      if let view = field?.view, event.window === view.window,
        view.bounds.contains(view.convert(event.locationInWindow, from: nil))
      {
        return
      }
      focused = false
    }
  }

  private func stopWatchingClicks() {
    if let clicks { clickMonitor?.remove(clicks) }
    clicks = nil
  }
}

// MARK: - The small player

/// The player near the smallest window: where it is, the line to move along and the speed, one
/// line tall. Its Play button is in the slim row under it. It drives the same player as
/// `MeetingAfterPlayerBar`, and like it reads the position here, so a playback tick redraws this
/// line only.
private struct TranscribeFilePlayLine: View {
  let player: MeetingPlaybackController
  /// The place while the person drags; nil follows the player.
  @State private var scrubMs: Double?

  var body: some View {
    let shown = scrubMs ?? Double(player.positionMs)
    let speed = HistoryTranscriptPresentation.rateLabel(player.playbackRate)
    HStack(spacing: DesignSpacing.md) {
      clock(Int(shown))
        .foregroundStyle(player.state == .playing ? Color.stAccent : Color.stTextSecondary)
      Slider(
        value: Binding(get: { shown }, set: { scrubMs = $0 }),
        in: 0...Double(max(1, player.durationMs)),
        onEditingChanged: { editing in
          guard !editing, let target = scrubMs else { return }
          player.seek(toMs: Int(target))
          scrubMs = nil
        }
      )
      .controlSize(.small)
      .tint(.stAccent)
      .accessibilityLabel(
        Text("Position", comment: "History transcript dock: the playback scrubber.")
      )
      .accessibilityValue(Text(verbatim: MeetingsPresentation.clock(ms: Int(shown))))
      clock(player.durationMs)
      Menu {
        ForEach(MeetingPlaybackController.playbackRates, id: \.self) { rate in
          Toggle(
            isOn: Binding(
              get: { player.playbackRate == rate }, set: { if $0 { player.setPlaybackRate(rate) } })
          ) {
            Text(verbatim: HistoryTranscriptPresentation.rateLabel(rate))
          }
        }
      } label: {
        Text(verbatim: speed).fontWeight(.semibold).foregroundStyle(Color.stTextPrimary)
          .contentShape(Rectangle())
      }
      .menuStyle(.button)
      .menuIndicator(.hidden)
      .buttonStyle(.plain)
      .fixedSize()
      .help(
        Text(
          "Playback speed \(speed)",
          comment: "History transcript dock: the speed menu. %@ is a speed like 1.25×.")
      )
      .accessibilityLabel(
        Text(
          "Playback speed \(speed)",
          comment: "History transcript dock: the speed menu. %@ is a speed like 1.25×."))
    }
    .font(.stHelper.monospacedDigit())
    .foregroundStyle(Color.stTextSecondary)
  }

  private func clock(_ ms: Int) -> some View {
    Text(verbatim: MeetingsPresentation.clock(ms: ms)).fixedSize().accessibilityHidden(true)
  }
}

// MARK: - Shared parts

private struct TranscribeFileDoneHeading: View {
  let title: String

  var body: some View {
    Text(verbatim: title.uppercased())
      .font(.stSectionHeader)
      .tracking(0.6)
      .foregroundStyle(Color.stAccent)
      .accessibilityLabel(title)
      .accessibilityAddTraits(.isHeader)
  }
}

/// One way to take the words along: the face of a row in "Take it with you".
private struct TranscribeFileTakeRow: View {
  let systemImage: String
  let title: String
  /// What it is for; nil on a low page, where the names are enough.
  let line: String?

  var body: some View {
    HStack(spacing: DesignSpacing.xl) {
      Image(systemName: systemImage)
        .font(.stRowTitle)
        .foregroundStyle(Color.stAccent)
        .frame(width: 22)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(verbatim: title).font(.stRowLabel).foregroundStyle(Color.stTextPrimary)
        if let line {
          Text(verbatim: line).font(.stHelper).foregroundStyle(Color.stTextSecondary)
        }
      }
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, DesignSpacing.xxl)
    .padding(.vertical, DesignSpacing.xs)
    .frame(minHeight: line == nil ? 38 : 48)
    .overlay(alignment: .top) {
      Rectangle().fill(Color.stDivider).frame(height: 1).allowsHitTesting(false)
    }
    .settingsHoverRow()
    .contentShape(Rectangle())
  }
}

// MARK: - The column

/// How much "Take it with you" says for itself.
private enum TranscribeFileTakeForm {
  /// Every file kind, and what each is for.
  case full
  /// Every file kind by its name, on a low page.
  case names
  /// Copy, Save as and Share, under a picture.
  case short
  /// The same three as the slim row has them, with no heading, in a low column.
  case tight
}

/// What stands beside the document: the picture of a video that has one, "Take it with you" and
/// "Who is talking". The picture and the card under it stay in place, and only the speakers scroll
/// in the room that is left. With no picture both cards scroll as one.
private struct TranscribeFileDoneColumn<Take: View, Speakers: View>: View {
  let video: FileVideoFollower?
  let hasSpeakers: Bool
  @ViewBuilder let take: (TranscribeFileTakeForm) -> Take
  @ViewBuilder let speakers: Speakers

  var body: some View {
    TranscribeFileVideoRoom(video: video, isColumn: true, hasSpeakers: hasSpeakers) {
      height, place in
      let showsVideo = place == .beside && video?.status == .showing
      // Its own height, not the page's: a notice or one more line in the header takes from it.
      let isLow = showsVideo || height < (hasSpeakers ? 520 : 310)
      let gap = isLow ? DesignSpacing.xl : SettingsLayout.sectionSpacing
      VStack(spacing: 0) {
        if place == .beside, let video {
          TranscribeFileVideoBox(video: video)
            .id(ObjectIdentifier(video))
            .padding(.bottom, showsVideo ? gap : 0)
        }
        if showsVideo {
          pinnedTake(
            in: TranscribeFileVideoPlace.roomForTake(inColumn: height, hasSpeakers: hasSpeakers)
          )
          .padding(.bottom, hasSpeakers ? gap : 0)
        }
        // One scroll view in every case, so a name being typed in it is never lost.
        ScrollView {
          VStack(spacing: gap) {
            if !showsVideo { take(isLow ? .names : .full) }
            if hasSpeakers { speakers }
          }
          .frame(minHeight: showsVideo ? nil : height, alignment: .top)
        }
        .scrollIndicators(isLow ? .automatic : .hidden)
        .scrollBounceBehavior(.basedOnSize)
      }
    }
  }

  /// The card under the picture, never higher than `room`. Its last lines are the message about a
  /// saved file: where even the smallest card has no room for them, they are reached by scrolling
  /// inside the card's own place.
  private func pinnedTake(in room: CGFloat) -> some View {
    TranscribeFileHeightLimit(limit: room) {
      ViewThatFits(in: .vertical) {
        take(.short)
        take(.tight)
        ScrollView { take(.tight) }
          .scrollBounceBehavior(.basedOnSize)
      }
    }
  }
}

/// Offers its one child `limit` points of height, and is as high as the child makes itself.
private struct TranscribeFileHeightLimit: Layout {
  let limit: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    subviews.first?.sizeThatFits(offer(proposal.width)) ?? .zero
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    subviews.first?.place(at: bounds.origin, proposal: offer(bounds.width))
  }

  private func offer(_ width: CGFloat?) -> ProposedViewSize {
    ProposedViewSize(width: width, height: max(0, limit))
  }
}

/// How Save as and Share stand in the short card: as wide as each other, always with their words.
enum TranscribeFileShortButtons {
  /// Beside each other.
  case oneLine
  /// Beside each other, longer words in two lines and with no symbol before them.
  case twoLines
  /// Under each other: words of Marked up that half a row cannot hold even so.
  case stacked

  /// `title` with its line break where the longer of the two lines is shortest.
  static func inTwoLines(_ title: String) -> String {
    let words = title.split(separator: " ")
    let breaks = (1..<max(1, words.count)).map {
      (words[..<$0].joined(separator: " "), words[$0...].joined(separator: " "))
    }
    return breaks.min { max($0.0.count, $0.1.count) < max($1.0.count, $1.1.count) }
      .map { "\($0.0)\n\($0.1)" } ?? title
  }
}

/// Puts its views beside each other, each as wide and as high as the largest one needs.
private struct TranscribeFileEqualRow: Layout {
  let spacing: CGFloat

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
    let needed =
      (sizes.map(\.width).max() ?? 0) * CGFloat(sizes.count) + spacing * CGFloat(sizes.count - 1)
    return CGSize(
      width: max(proposal.width ?? needed, needed), height: sizes.map(\.height).max() ?? 0)
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    let step = (bounds.width + spacing) / CGFloat(max(1, subviews.count))
    for (index, view) in subviews.enumerated() {
      view.place(
        at: CGPoint(x: bounds.minX + step * CGFloat(index), y: bounds.minY),
        proposal: ProposedViewSize(width: step - spacing, height: bounds.height))
    }
  }
}

extension TranscribeFileView {
  // MARK: - Beside the document

  /// "Take it with you" and "Who is talking", 300 points wide, under the picture of a video. It
  /// scrolls by itself, apart from the document, on a page too low for its cards.
  func doneSide(_ sound: TranscribeFileDoneSound) -> some View {
    let turns = coordinator.turns
    let speakers = TranscribeFileSpeaker.all(turns: turns, names: coordinator.speakerNames)
    return TranscribeFileDoneColumn(
      video: sound.video, hasSpeakers: !speakers.isEmpty,
      take: { doneTakeCard($0) },
      speakers: {
        TranscribeFileSpeakersCard(
          speakers: speakers,
          isHearing: sound.player == nil ? nil : { sound.isHearing($0) },
          onHear: { sound.hear($0, turns: turns ?? []) },
          onRename: { id, name in await coordinator.renameSpeaker(id: id, name: name) },
          onRenameCancelled: { coordinator.noteRenameCancelled() })
      }
    )
    .frame(width: 300)
  }

  @ViewBuilder
  private func doneTakeCard(_ form: TranscribeFileTakeForm) -> some View {
    switch form {
    case .full: doneTakeCard(showsLines: true)
    case .names: doneTakeCard(showsLines: false)
    case .short: doneShortTakeCard(isTight: false)
    case .tight: doneShortTakeCard(isTight: true)
    }
  }

  /// Under a picture the file kinds go into the slim row's Save as menu, so that the picture,
  /// this card and the speakers all have room.
  private func doneShortTakeCard(isTight: Bool) -> some View {
    let gap = isTight ? DesignSpacing.sm : DesignSpacing.md
    return VStack(alignment: .leading, spacing: isTight ? DesignSpacing.sm : DesignSpacing.xl) {
      doneTakeHead(isTight: isTight)
      ViewThatFits(in: .horizontal) {
        TranscribeFileEqualRow(spacing: gap) { doneShortButtons(.oneLine) }
        TranscribeFileEqualRow(spacing: gap) { doneShortButtons(.twoLines) }
        VStack(spacing: gap) { doneShortButtons(.stacked) }
      }
      if subtitleOffer.showsOriginalHint { doneSubtitleHint }
      if let message = coordinator.saveMessage { doneSaveMessage(message) }
    }
    .padding(isTight ? DesignSpacing.md : DesignSpacing.xxl)
    .modifier(TranscribeFileDoneCard())
    .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder
  private func doneShortButtons(_ buttons: TranscribeFileShortButtons) -> some View {
    saveMenu(iconOnly: false, buttons)
    shareLink {
      doneWordsLabel(
        coordinator.exportButtonLabels.share, systemImage: "square.and.arrow.up", buttons)
    }
  }

  /// The card's name and Copy everything; in a low column Copy alone, as low as the slim row's.
  private func doneTakeHead(isTight: Bool = false) -> some View {
    let copy = copyPresentation
    let size: EnviousButtonFace.Size = isTight ? .medium : .large
    return VStack(alignment: .leading, spacing: SettingsLayout.rowPaddingH) {
      if !isTight {
        TranscribeFileDoneHeading(
          title: String(
            localized: "Take it with you",
            comment:
              "Transcribe a File, Done step: heading above Copy, Save and Share. Drawn in capitals."
          ))
      }
      Button(action: copyEverything) {
        EnviousButtonLabel(verbatim: copy.title, size: size, systemImage: copy.systemImage)
          .frame(maxWidth: .infinity, minHeight: isTight ? nil : 28)
      }
      .settingsButton(
        .filled, shape: .roundedRect, size: size, isEnabled: coordinator.hasDocument)
    }
  }

  private var doneSubtitleHint: some View {
    Text(verbatim: SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage)
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// Every way to hand the words over, with the rules the slim row has. While Marked up shows,
  /// the names say that the CLEANED text goes out (#2811 §2.1), here in the line under a file
  /// kind, so that line is kept on a low page then.
  private func doneTakeCard(showsLines: Bool) -> some View {
    let labels = coordinator.exportButtonLabels
    let marksUp = coordinator.documentView == .markedUp
    let subtitles = subtitleOffer
    let line = { (words: String) -> String? in
      marksUp ? labels.save : (showsLines ? words : nil)
    }
    return VStack(alignment: .leading, spacing: 0) {
      doneTakeHead().padding(DesignSpacing.xxl)
      Group {
        Button {
          saveSubtitles(.srt, subtitles.capabilities)
        } label: {
          TranscribeFileTakeRow(
            systemImage: "captions.bubble",
            title: String(
              localized: "Subtitles (.srt)",
              comment: "Transcribe a File, Done step: saves timed subtitles in SRT format."),
            line: line(
              String(
                localized: "For video editors and YouTube",
                comment: "Transcribe a File, Done step: what an SRT subtitle file is for.")))
        }
        Button {
          saveSubtitles(.vtt, subtitles.capabilities)
        } label: {
          TranscribeFileTakeRow(
            systemImage: "captions.bubble",
            title: String(
              localized: "Web subtitles (.vtt)",
              comment: "Transcribe a File, Done step: saves timed subtitles in WebVTT format."),
            line: line(
              String(
                localized: "For video on a website",
                comment: "Transcribe a File, Done step: what a WebVTT subtitle file is for.")))
        }
      }
      .buttonStyle(.plain)
      .disabled(!coordinator.hasDocument || !subtitles.capabilities.canExport)
      if subtitles.showsOriginalHint {
        doneSubtitleHint
          .padding(.horizontal, DesignSpacing.xxl)
          .padding(.bottom, DesignSpacing.md)
      }
      Button(action: savePlainText) {
        TranscribeFileTakeRow(
          systemImage: "doc.text",
          title: String(
            localized: "Plain text (.txt)",
            comment: "Transcribe a File, Done step: saves the transcript as a plain text file."),
          line: line(
            String(
              localized: "For notes and documents",
              comment: "Transcribe a File, Done step: what a plain text file is for.")))
      }
      .buttonStyle(.plain)
      .disabled(!coordinator.hasDocument)
      shareLink {
        TranscribeFileTakeRow(
          systemImage: "square.and.arrow.up", title: labels.share,
          line: showsLines
            ? String(
              localized: "Mail, Messages, AirDrop",
              comment:
                "Transcribe a File, Done step: under Share, where the transcript can go. Apple's own names."
            )
            : nil)
      }
      // Under the buttons that produce it, and it stays there, because New transcription is one
      // click away and it clears the document.
      if let message = coordinator.saveMessage {
        doneSaveMessage(message)
          .padding(.horizontal, DesignSpacing.xxl)
          .padding(.bottom, DesignSpacing.xl)
      }
    }
    .modifier(TranscribeFileDoneCard())
  }

  // MARK: - The player

  /// History's player for the same row, or its words when the original cannot be played, with
  /// Locate original beside them. Nothing while the file is still being looked up. The small
  /// player has its Play and Locate original in the slim row (`doneSoundButton`).
  @ViewBuilder
  func donePlayer(_ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound) -> some View {
    let isSmall = Self.donePlayerIsSmall(size)
    if let player = sound.player {
      if isSmall {
        TranscribeFilePlayLine(player: player).id(ObjectIdentifier(player))
      } else {
        MeetingAfterPlayerBar(content: .player(player)).id(ObjectIdentifier(player))
      }
    } else if case .unavailable(let reason) = sound.sourceLine {
      let words = HistoryTranscriptPresentation.unavailableLine(reason)
      if isSmall {
        HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.sm) {
          Image(systemName: "waveform.slash").accessibilityHidden(true)
          Text(Self.audioUnavailable(words)).fixedSize(horizontal: false, vertical: true)
        }
        .font(.stHelper)
        .foregroundStyle(Color.stTextSecondary)
        .accessibilityElement(children: .combine)
      } else {
        let bar = MeetingAfterPlayerBar(content: .audioUnavailable(reason: words))
        ViewThatFits(in: .horizontal) {
          HStack(spacing: DesignSpacing.xl) {
            bar
            doneLocateButton(sound).fixedSize()
          }
          VStack(alignment: .leading, spacing: DesignSpacing.md) {
            bar
            doneLocateButton(sound)
          }
        }
      }
    }
    if let answer = sound.locateAnswer {
      Text(verbatim: answer.text)
        .font(.stHelper)
        .foregroundStyle(answer.isError ? Color.stError : Color.stTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  /// "Audio unavailable" and why, in one run of words that wraps as one.
  private static func audioUnavailable(_ reason: String) -> AttributedString {
    var words = AttributedString(
      String(localized: HistoryTranscriptPresentation.unplayableLabel))
    words.inlinePresentationIntent = .stronglyEmphasized
    words.foregroundColor = .stTextPrimary
    return words + AttributedString("  \(reason)")
  }

  private func doneLocateButton(_ sound: TranscribeFileDoneSound) -> some View {
    wizardSecondary(HistoryTranscriptView.locateLabel) { locateOriginal(sound) }
  }

  private func locateOriginal(_ sound: TranscribeFileDoneSound) {
    sound.locateAnswer = nil
    sound.locateRequested = true
  }

  /// The small player's one button, first in the slim row: Play and Pause, or Locate original
  /// when the original cannot be played. Its words give way last, to a longer Copy in Marked up:
  /// the line above still says what is missing.
  @ViewBuilder
  private func doneSoundButton(_ sound: TranscribeFileDoneSound, iconOnly: Bool) -> some View {
    if let player = sound.player {
      let action = HistoryTranscriptPresentation.playAction(for: player.state)
      Button {
        if action == .pause { player.pause() } else { player.play() }
      } label: {
        doneIconLabel(
          HistoryTranscriptPresentation.playSymbol(action),
          title: HistoryTranscriptPresentation.playLabel(action), enabled: true)
      }
      .buttonStyle(.plain)
    } else if case .unavailable = sound.sourceLine {
      if iconOnly {
        Button(action: { locateOriginal(sound) }) {
          doneIconLabel(
            "magnifyingglass", title: HistoryTranscriptView.locateLabel, enabled: true)
        }
        .buttonStyle(.plain)
      } else {
        doneLocateButton(sound)
      }
    }
  }

  // MARK: - The slim row

  /// A narrow page's pinned row: Copy everything, Save as and Share, with their words, or with
  /// icons for the last two when the words do not fit one row (a longer language, or Locate
  /// original in front of them).
  /// New transcription is in the footer, with its words.
  func doneSlimActions(_ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound)
    -> some View
  {
    VStack(alignment: .leading, spacing: DesignSpacing.sm) {
      // Seen where the press happened: a message after a long transcript would be missed.
      if let message = coordinator.saveMessage { doneSaveMessage(message) }
      ViewThatFits(in: .horizontal) {
        HStack(spacing: DesignSpacing.lg) { doneSlimButtons(size, sound, iconsOnly: false) }
        HStack(spacing: DesignSpacing.lg) { doneSlimButtons(size, sound, iconsOnly: true) }
        HStack(spacing: DesignSpacing.lg) {
          doneSlimButtons(size, sound, iconsOnly: true, locateIconOnly: true)
        }
      }
    }
  }

  private func doneSaveMessage(_ message: String) -> some View {
    Text(message)
      .font(.stHelper)
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  /// **Offered only when there is something to hand over.** Stopping before
  /// the first words arrive lands on this step with an empty document, and
  /// Copy would then CLEAR the user's clipboard while Save wrote an empty
  /// file — both of which destroy something the user had, to give them
  /// nothing. Found enumerating (step, state) rather than by review.
  /// No trailing arrow on any of these: the arrow means "this moves you forward a
  /// step", and copying, saving and starting over do not. Titles relabel while Marked
  /// up is showing, disclosing that Copy/Save/Share hand over the CLEANED text instead
  /// (#2811 §2.1, generalized from the founder's existing export-substitution rule).
  /// The card beside a wide page's document keeps the same rules.
  @ViewBuilder
  private func doneSlimButtons(
    _ size: TranscribeFilePageSize, _ sound: TranscribeFileDoneSound, iconsOnly: Bool,
    locateIconOnly: Bool = false
  ) -> some View {
    if Self.donePlayerIsSmall(size) { doneSoundButton(sound, iconOnly: locateIconOnly) }
    doneSpeakerMenu(sound)
    let labels = coordinator.exportButtonLabels
    let copy = copyPresentation
    wizardPrimary(
      copy.title, isEnabled: coordinator.hasDocument, systemImage: copy.systemImage,
      showsArrow: false, action: copyEverything)
    saveMenu(iconOnly: iconsOnly)
    // #2772 finding 10a: the prototype has FOUR buttons and this one was missing
    // entirely. Anchored to its own frame so the macOS picker points at the button the
    // user pressed rather than at the window corner.
    shareLink {
      if iconsOnly {
        doneIconLabel(
          "square.and.arrow.up", title: labels.share, enabled: coordinator.hasDocument)
      } else {
        doneWordsLabel(labels.share, systemImage: "square.and.arrow.up")
      }
    }
  }

  /// The face of Save as and of Share with their words: as wide as these on the slim row, and as
  /// large as its place in the short card.
  private func doneWordsLabel(
    _ title: String, systemImage: String, opensMenu: Bool = false,
    _ buttons: TranscribeFileShortButtons? = nil
  ) -> some View {
    let fills: CGFloat? = buttons == nil ? nil : .infinity
    return Group {
      if buttons == .twoLines {
        HStack(spacing: DesignSpacing.xs) {
          EnviousButtonLabel(
            verbatim: TranscribeFileShortButtons.inTwoLines(title), size: .medium)
          if opensMenu {
            Image(systemName: "chevron.down").fontWeight(.semibold).imageScale(.small)
              .accessibilityHidden(true)
          }
        }
      } else {
        EnviousButtonLabel(
          verbatim: title, size: .medium, systemImage: buttons == .stacked ? nil : systemImage,
          trailingSystemImage: opensMenu ? "chevron.down" : nil)
      }
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: buttons == .oneLine || buttons == .twoLines, vertical: buttons != nil)
    .frame(maxWidth: fills, maxHeight: fills)
    .modifier(
      EnviousButtonFace(
        emphasis: .quiet, shape: .roundedRect, size: .medium,
        paintsEnabled: coordinator.hasDocument))
  }

  /// Play one speaker on a page with no room for "Who is talking". Absent, never dead, while
  /// nothing can be played or only one person can.
  @ViewBuilder
  private func doneSpeakerMenu(_ sound: TranscribeFileDoneSound) -> some View {
    let turns = coordinator.turns ?? []
    let speakers = TranscribeFileSpeaker.all(turns: turns, names: coordinator.speakerNames)
      .filter(\.isTimed)
    if sound.player != nil, speakers.count > 1 {
      Menu {
        ForEach(speakers) { speaker in
          Button(TranscribeFileSpeakersCard.hearLabel(speaker, sound.isHearing(speaker.id))) {
            sound.hear(speaker.id, turns: turns)
          }
        }
      } label: {
        doneIconLabel(
          "person.2", title: TranscribeFileSpeakersCard.title, chevron: true, enabled: true)
      }
      .menuStyle(.button)
      .menuIndicator(.hidden)
      .buttonStyle(.plain)
      .fixedSize()
      .accessibilityLabel(TranscribeFileSpeakersCard.title)
    }
  }

  /// An icon-only button face for the slim row and the footer. The words stay the accessibility
  /// name and the tooltip, so nothing is lost to VoiceOver or the pointer.
  func doneIconLabel(_ image: String, title: String, chevron: Bool = false, enabled: Bool)
    -> some View
  {
    HStack(spacing: 4) {
      Image(systemName: image)
      if chevron { Image(systemName: "chevron.down") }
    }
    .fontWeight(.semibold)
    .modifier(
      EnviousButtonFace(
        emphasis: .quiet, shape: .roundedRect, size: .medium, paintsEnabled: enabled)
    )
    .accessibilityLabel(title)
    .help(title)
  }

  private func saveMenu(iconOnly: Bool, _ buttons: TranscribeFileShortButtons? = nil) -> some View {
    let subtitles = subtitleOffer
    return Menu {
      Button(
        String(
          localized: "Plain text (.txt)…",
          comment: "Transcribe a File, Save menu: saves the transcript as a plain text file."
        ),
        action: savePlainText)
      Divider()
      Button(
        String(
          localized: "SRT (.srt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in SRT format."
        )
      ) {
        saveSubtitles(.srt, subtitles.capabilities)
      }
      .disabled(!subtitles.capabilities.canExport)
      Button(
        String(
          localized: "WebVTT (.vtt)…",
          comment: "Transcribe a File, Save menu: exports timed subtitles in WebVTT format."
        )
      ) {
        saveSubtitles(.vtt, subtitles.capabilities)
      }
      .disabled(!subtitles.capabilities.canExport)
      if subtitles.showsOriginalHint {
        Divider()
        Button(SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage) {}
          .disabled(true)
      }
    } label: {
      if iconOnly {
        doneIconLabel(
          "square.and.arrow.down", title: coordinator.exportButtonLabels.save, chevron: true,
          enabled: coordinator.hasDocument)
      } else {
        doneWordsLabel(
          coordinator.exportButtonLabels.save, systemImage: "square.and.arrow.down",
          opensMenu: true, buttons)
      }
    }
    .menuStyle(.button)
    .menuIndicator(.hidden)
    .buttonStyle(.plain)
    .fixedSize(horizontal: buttons == nil, vertical: buttons == nil)
    .disabled(!coordinator.hasDocument)
    // The icon-only row has no visible words, so the control itself carries its name.
    .accessibilityLabel(coordinator.exportButtonLabels.save)
  }

  // MARK: - Copy, Save and Share

  private var copyPresentation: (title: String, systemImage: String) {
    let copy = TranscribeFileExport.copyButtonPresentation(
      label: coordinator.exportButtonLabels.copy, copiedAt: copiedAt, now: Date())
    return (copy.title, copy.systemImage)
  }

  private func copyEverything() {
    TranscribeFileExport.copy(coordinator.exportText)
    coordinator.noteCopyPressed()
    copiedAt = Date()
  }

  private func savePlainText() {
    guard activePickerTask == nil else { return }
    let originatingGeneration = coordinator.generation
    let originatingPresentation = coordinator.wizardPresentationGeneration
    activePickerTask = Task { @MainActor in
      defer { activePickerTask = nil }
      let outcome = await TranscribeFileExport.save(
        suggestedName: coordinator.file?.name,
        isEligible: {
          coordinator.generation == originatingGeneration
            && coordinator.wizardPresentationGeneration == originatingPresentation
        },
        text: { coordinator.exportText }
      )
      guard !Task.isCancelled,
        coordinator.generation == originatingGeneration,
        coordinator.wizardPresentationGeneration == originatingPresentation
      else { return }
      switch outcome {
      case .saved(let fileName): coordinator.noteSaveSucceeded(fileName: fileName)
      case .failed(let error): coordinator.noteSaveFailed(error)
      case nil: break
      }
    }
  }

  private func saveSubtitles(_ format: SubtitleFormat, _ capabilities: SubtitleCapabilities) {
    TranscribeFileExport.saveSubtitles(
      coordinator: coordinator, format: format, capabilities: capabilities)
  }

  /// What the last check found for the document as it is now; nothing is offered until it ran.
  private var subtitleOffer: (capabilities: SubtitleCapabilities, showsOriginalHint: Bool) {
    guard let cached = cachedSubtitleCaps, cached.key == coordinator.subtitleCapabilitiesCacheKey
    else { return (.unavailable, false) }
    return (cached.capabilities, cached.originalFallbackAvailable)
  }

  func refreshSubtitleCapabilities() async {
    let key = coordinator.subtitleCapabilitiesCacheKey
    guard cachedSubtitleCaps?.key != key else { return }
    guard let inputs = coordinator.makeSubtitleCapabilityInputs() else {
      cachedSubtitleCaps = SubtitleCapCache(
        key: key, capabilities: .unavailable, originalFallbackAvailable: false)
      return
    }
    let result = await HistoryDelivery.computeOffMain { () -> (SubtitleCapabilities, Bool) in
      guard !Task.isCancelled else { return (.unavailable, false) }
      let caps = SubtitleExporter.documentCapabilities(
        rawText: inputs.rawText, cleanedText: inputs.cleanedText, turns: inputs.turns,
        speakerNames: inputs.speakerNames, language: inputs.language, sidecar: inputs.sidecar,
        mode: inputs.mode)
      guard !Task.isCancelled else { return (.unavailable, false) }
      let originalFallback =
        !caps.canExport && inputs.mode == .cleaned
        && SubtitleExporter.documentCapabilities(
          rawText: inputs.rawText, cleanedText: nil, turns: inputs.turns,
          speakerNames: inputs.speakerNames, language: inputs.language,
          sidecar: inputs.sidecar, mode: .original
        ).canExport
      return (caps, originalFallback)
    }
    guard !Task.isCancelled else { return }
    cachedSubtitleCaps = SubtitleCapCache(
      key: key, capabilities: result.0, originalFallbackAvailable: result.1)
  }

  /// Hands the document to whatever the user has: Messages, Mail, AirDrop, Notes.
  ///
  /// **`ShareLink` with a custom label**, which is the platform control and takes this row's
  /// own button as its label. I first wrapped `NSSharingServicePicker` in a 1x1 anchor view
  /// on the stated reason that `ShareLink` renders its own treatment and could not match the
  /// other three buttons. That was false: Apple provides a label initialiser, and chunk 4
  /// already made the button's look usable without an action (since #4506: a label with
  /// `EnviousButtonFace` and no `Button`). Found by Codex; the anchor
  /// machinery is deleted rather than kept beside a correction.
  ///
  /// Shares the TEXT, and the text it shares is whatever is on screen: with "Show original
  /// words" on, the original travels, which is the rule Copy and Save follow. Sharing the
  /// FILE would hand over the recording rather than the transcript, and the recording is the
  /// thing this feature exists to keep on the Mac.
  private func shareLink(@ViewBuilder label: () -> some View) -> some View {
    ShareLink(item: coordinator.exportText, label: label)
      .buttonStyle(.plain)
      // Same rule as Copy and Save: nothing to hand over means no offer, rather than a sheet
      // that shares an empty string.
      .disabled(!coordinator.hasDocument || coordinator.exportText.isEmpty)
      .accessibilityLabel(coordinator.exportButtonLabels.share)
  }
}
