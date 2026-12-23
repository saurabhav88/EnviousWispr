import SwiftUI

// The chosen file on Set up (#5613): its picture, name, sound and a Play button.

/// Plays the chosen file's sound from memory. It holds the only player, and lets it go with the
/// samples: when the card leaves, when another file is chosen, and when a run starts (every run
/// moves the coordinator's `generation`).
@MainActor
@Observable
final class TranscribeFileCardPlayback {
  private(set) var player: MeetingPlaybackController?
  /// The coordinator's `generation` the player was made for.
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private let makeOutput: @MainActor () -> any MeetingPlaybackOutput

  init(
    makeOutput: @escaping @MainActor () -> any MeetingPlaybackOutput = {
      MeetingPlaybackEngineOutput()
    }
  ) {
    self.makeOutput = makeOutput
  }

  /// Play, pause or play again, as History's players do. The first press makes the player,
  /// and so does a press after the sound output failed.
  func press(_ coordinator: FileImportCoordinator, arbiter: PlaybackArbiter?) {
    follow(coordinator)
    if let player, player.state != .unavailable {
      switch HistoryTranscriptPresentation.playAction(for: player.state) {
      case .pause: player.pause()
      case .play, .replay: play(player, coordinator)
      }
      return
    }
    guard let player = makePlayer(coordinator, arbiter: arbiter) else { return }
    play(player, coordinator)
  }

  /// A click or drag on the sound bars: moves to `ms`. A playing file goes on from there and a
  /// paused one stays paused. One never played or finished plays from there, except at the very
  /// end, where nothing is left to hear and playing would start the file over.
  func move(toMs ms: Int, _ coordinator: FileImportCoordinator, arbiter: PlaybackArbiter?) {
    follow(coordinator)
    let usable = player?.state == .unavailable ? nil : player
    guard let player = usable ?? makePlayer(coordinator, arbiter: arbiter) else { return }
    let before = player.state
    player.seek(toMs: ms)
    guard before == .idle || before == .finished, player.positionMs < player.durationMs else {
      return
    }
    play(player, coordinator)
  }

  /// A new player for the samples in hand, in place of any earlier one; nil when there are none.
  private func makePlayer(
    _ coordinator: FileImportCoordinator, arbiter: PlaybackArbiter?
  ) -> MeetingPlaybackController? {
    release()
    guard !coordinator.isRunning, let audio = coordinator.audioInHand else { return nil }
    // No source ID: the file has no History row, so Delete All in History cannot retire it.
    let player = MeetingPlaybackController(
      media: .transcript(audio), durationMs: audio.durationMs, output: makeOutput(),
      sourceID: nil, arbiter: arbiter)
    self.player = player
    generation = coordinator.generation
    return player
  }

  private func play(_ player: MeetingPlaybackController, _ coordinator: FileImportCoordinator) {
    coordinator.notePlayedAudio()
    player.play()
  }

  /// Lets go of a player that no longer belongs on screen.
  func follow(_ coordinator: FileImportCoordinator) {
    guard player != nil else { return }
    if generation != coordinator.generation { release() }
  }

  /// Stops the sound and frees the player, so the samples are not held for it.
  func release() {
    player?.stop()
    player = nil
  }
}

/// The sizes of the card's sound line.
private enum TranscribeFileSoundLine {
  static let barHeight: CGFloat = 34
  /// The Play button's diameter, and so the line's height and the bars' click area.
  static let buttonSize: CGFloat = 40
  /// A small card still waiting for the samples has no Play button: bars no taller than the
  /// times beside them, so the card does not grow.
  static let waitingBarHeight: CGFloat = 16
  /// Narrower than this the bars are left out.
  static let minBarsWidth: CGFloat = 80
}

/// The file card: picture, name and length, Change file and Remove, then Play with the sound
/// drawn as bars, which are also the way to move in it.
struct TranscribeFileFileCard<Remove: View>: View {
  let size: TranscribeFilePageSize
  let file: FileImportCoordinator.ChosenFile
  /// Nil where another file may not be chosen.
  let chooseFile: (() -> Void)?
  let remove: Remove

  @Environment(FileImportCoordinator.self) private var coordinator
  @Environment(MeetingCoordinator.self) private var meetings: MeetingCoordinator?
  @State private var playback: TranscribeFileCardPlayback
  /// Where the pointer is while the bars are dragged; the sound moves when it is let go.
  @State private var scrubMs: Int?

  /// `playback`: handed in by a test, to hear what the card does with its player.
  init(
    size: TranscribeFilePageSize, file: FileImportCoordinator.ChosenFile,
    chooseFile: (() -> Void)?,
    playback: TranscribeFileCardPlayback = TranscribeFileCardPlayback(),
    @ViewBuilder remove: () -> Remove
  ) {
    self.size = size
    self.file = file
    self.chooseFile = chooseFile
    self._playback = State(initialValue: playback)
    self.remove = remove()
  }

  var body: some View {
    BrandedSection {
      HStack(spacing: size.isCompact ? DesignSpacing.xl : SettingsLayout.sectionSpacing) {
        art
        VStack(alignment: .leading, spacing: DesignSpacing.lg) {
          titleRow
          Spacer(minLength: 0)
          soundRow
        }
        .frame(minHeight: artSize.height)
      }
      .fixedSize(horizontal: false, vertical: true)
      .padding(DesignSpacing.xxl)
    }
    .onDisappear { playback.release() }
    .onChange(of: coordinator.generation) {
      scrubMs = nil
      playback.follow(coordinator)
    }
  }

  // MARK: - The picture

  private var artSize: CGSize {
    if size.isCompact { return CGSize(width: 84, height: 84) }
    return coordinator.preview?.still == nil
      ? CGSize(width: 119, height: 119) : CGSize(width: 212, height: 119)
  }

  private var art: some View {
    let shape = RoundedRectangle(cornerRadius: DesignRadius.lg)
    return Group {
      if let still = coordinator.preview?.still {
        Image(decorative: still, scale: 1)
          .resizable()
          .scaledToFill()
      } else {
        ZStack {
          Color.stInputBg
          Image(systemName: "waveform")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.stAccent)
            .padding(size.isCompact ? DesignSpacing.xxxl : DesignSpacing.xxxl * 1.5)
        }
      }
    }
    .frame(width: artSize.width, height: artSize.height)
    .clipShape(shape)
    .accessibilityHidden(true)
  }

  // MARK: - The name

  private var titleRow: some View {
    HStack(alignment: .top, spacing: DesignSpacing.xl) {
      VStack(alignment: .leading, spacing: DesignSpacing.xs) {
        Text(verbatim: file.name)
          .font(.stCardTitle)
          .foregroundStyle(Color.stTextPrimary)
          .lineLimit(2)
          .truncationMode(.middle)
          .help(Text(verbatim: file.name))
        Text(verbatim: size.isCompact ? file.shortDetailLine : file.detailLine)
          .font(.stHelper)
          .foregroundStyle(Color.stTextSecondary)
      }
      .fixedSize(horizontal: false, vertical: true)
      .frame(maxWidth: .infinity, alignment: .leading)
      if !size.isCompact, let chooseFile {
        Button(action: chooseFile) {
          EnviousButtonLabel(
            verbatim: String(
              localized: "Change file",
              comment: "Transcribe a File, Set up: button that chooses a different file."),
            size: .medium)
        }
        .settingsButton(.outlined, shape: .roundedRect, size: .medium, isEnabled: true)
        .fixedSize()
      }
      remove
    }
  }

  // MARK: - The sound

  private var soundRow: some View {
    ViewThatFits(in: .horizontal) {
      soundLine(withBars: true)
      soundLine(withBars: false)
    }
  }

  private func soundLine(withBars: Bool) -> some View {
    let player = playback.player
    let audio = coordinator.audioInHand
    let durationMs = audio?.durationMs ?? Int((file.seconds * 1_000).rounded())
    let shownMs = scrubMs ?? player?.positionMs ?? 0
    let canPlay = audio != nil
    return HStack(spacing: DesignSpacing.xl) {
      if canPlay {
        playButton(HistoryTranscriptPresentation.playAction(for: player?.state ?? .idle))
        // As wide as the length from the start: a wider "14:45" would push the bars along
        // under the pointer, and a click would land beside its place.
        time(durationMs).hidden().overlay(alignment: .leading) { time(shownMs) }
      }
      if withBars {
        scrubber(shownMs: shownMs, durationMs: durationMs, canPlay: canPlay)
      }
      time(durationMs)
      if !withBars { Spacer(minLength: 0) }
    }
  }

  private func time(_ ms: Int) -> some View {
    Text(verbatim: MeetingsPresentation.clock(ms: ms))
      .font(.stHelper)
      .monospacedDigit()
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize()
  }

  /// The bars are the scrubber, as in History (#4611): click or drag to move, the played part
  /// is darker and a thin line marks the place. VoiceOver reads and moves it as a slider.
  private func scrubber(shownMs: Int, durationMs: Int, canPlay: Bool) -> some View {
    let levels = coordinator.preview?.levels ?? []
    let played = durationMs > 0 ? levels.count * shownMs / durationMs : 0
    let isSmall = size.isCompact || size.isShort
    let barHeight =
      canPlay || !isSmall
      ? TranscribeFileSoundLine.barHeight : TranscribeFileSoundLine.waitingBarHeight
    let showsLine = playback.player != nil || scrubMs != nil
    return GeometryReader { geometry in
      let width = max(1, geometry.size.width)
      let target = { (x: CGFloat) in
        Int(Double(durationMs) * Double(max(0, min(1, x / width))))
      }
      if !levels.isEmpty {
        ZStack(alignment: .leading) {
          TranscribeFileBars(levels: levels) { index in
            index < played ? Color.stAccent : Color.stAccent.opacity(0.45)
          }
          if showsLine && durationMs > 0 {
            let x = CGFloat(shownMs) / CGFloat(durationMs) * width
            Rectangle()
              .fill(Color.stAccent)
              .frame(width: 2)
              .offset(x: max(0, min(width - 2, x - 1)))
          }
        }
        .frame(height: barHeight)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
          DragGesture(minimumDistance: 0)
            .onChanged { drag in
              if canPlay { scrubMs = target(drag.location.x) }
            }
            .onEnded { drag in
              scrubMs = nil
              if canPlay { move(toMs: target(drag.location.x)) }
            }
        )
        .accessibilityRepresentation {
          Slider(
            value: Binding(get: { Double(shownMs) }, set: { move(toMs: Int($0)) }),
            in: 0...Double(max(1, durationMs))
          )
          .disabled(!canPlay)
          .accessibilityLabel(Text("Position", comment: "EnviousMeet: the playback scrubber."))
          .accessibilityValue(Text(verbatim: MeetingsPresentation.clock(ms: shownMs)))
        }
      }
    }
    .frame(
      minWidth: TranscribeFileSoundLine.minBarsWidth,
      idealWidth: TranscribeFileSoundLine.minBarsWidth, maxWidth: .infinity
    )
    .frame(height: canPlay ? TranscribeFileSoundLine.buttonSize : barHeight)
  }

  private func move(toMs ms: Int) {
    playback.move(toMs: ms, coordinator, arbiter: meetings?.playbackArbiter)
  }

  private func playButton(_ action: HistoryTranscriptPresentation.PlayAction) -> some View {
    Button {
      playback.press(coordinator, arbiter: meetings?.playbackArbiter)
    } label: {
      Image(systemName: HistoryTranscriptPresentation.playSymbol(action))
        .font(.stRowTitle)
        .foregroundStyle(Color.stAccent)
        .frame(
          width: TranscribeFileSoundLine.buttonSize, height: TranscribeFileSoundLine.buttonSize
        )
        .background(Color.stAccentLight, in: Circle())
        .overlay(Circle().strokeBorder(Color.stAccent))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help(Text(verbatim: HistoryTranscriptPresentation.playLabel(action)))
    .accessibilityLabel(Text(verbatim: HistoryTranscriptPresentation.playLabel(action)))
  }
}
