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
      case .play, .replay: player.play()
      }
      return
    }
    release()
    guard !coordinator.isRunning, let audio = coordinator.audioInHand else { return }
    // No source ID: the file has no History row, so Delete All in History cannot retire it.
    let player = MeetingPlaybackController(
      media: .transcript(audio), durationMs: audio.durationMs, output: makeOutput(),
      sourceID: nil, arbiter: arbiter)
    self.player = player
    generation = coordinator.generation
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

/// The file card: picture, name and length, Change file and Remove, then Play with the sound
/// drawn as bars.
struct TranscribeFileFileCard<Remove: View>: View {
  let size: TranscribeFilePageSize
  let file: FileImportCoordinator.ChosenFile
  /// Nil where another file may not be chosen.
  let chooseFile: (() -> Void)?
  let remove: Remove

  @Environment(FileImportCoordinator.self) private var coordinator
  @Environment(MeetingCoordinator.self) private var meetings: MeetingCoordinator?
  @State private var playback: TranscribeFileCardPlayback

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
    .onChange(of: coordinator.generation) { playback.follow(coordinator) }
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
    let player = playback.player
    let durationMs = Int((file.seconds * 1_000).rounded())
    let positionMs = player?.positionMs ?? 0
    let canPlay = coordinator.audioInHand != nil
    return HStack(spacing: DesignSpacing.xl) {
      if canPlay {
        playButton(HistoryTranscriptPresentation.playAction(for: player?.state ?? .idle))
        time(positionMs)
      }
      if !size.isCompact && !size.isShort {
        bars(positionMs: positionMs, durationMs: durationMs)
      }
      time(durationMs)
      if size.isCompact || size.isShort { Spacer(minLength: 0) }
    }
  }

  private func time(_ ms: Int) -> some View {
    Text(verbatim: MeetingsPresentation.clock(ms: ms))
      .font(.stHelper)
      .monospacedDigit()
      .foregroundStyle(Color.stTextSecondary)
      .fixedSize()
  }

  private func bars(positionMs: Int, durationMs: Int) -> some View {
    let levels = coordinator.preview?.levels ?? []
    let played = durationMs > 0 ? levels.count * positionMs / durationMs : 0
    return TranscribeFileBars(levels: levels) { index in
      index < played ? Color.stAccent : Color.stAccent.opacity(0.45)
    }
    .frame(maxWidth: .infinity)
    .frame(height: 34)
  }

  private func playButton(_ action: HistoryTranscriptPresentation.PlayAction) -> some View {
    Button {
      playback.press(coordinator, arbiter: meetings?.playbackArbiter)
    } label: {
      Image(systemName: HistoryTranscriptPresentation.playSymbol(action))
        .font(.stRowTitle)
        .foregroundStyle(Color.stAccent)
        .frame(width: 40, height: 40)
        .background(Color.stAccentLight, in: Circle())
        .overlay(Circle().strokeBorder(Color.stAccent))
        .contentShape(Circle())
    }
    .buttonStyle(.plain)
    .help(Text(verbatim: HistoryTranscriptPresentation.playLabel(action)))
    .accessibilityLabel(Text(verbatim: HistoryTranscriptPresentation.playLabel(action)))
  }
}
