import EnviousWisprCore
import Foundation
import Observation

/// The sound of one imported row's page: the original file's player, the picture that follows it,
/// the turn being heard, and which speaker is being played alone. History's transcript page
/// (#5655) and Transcribe a File's Done step (#5613, through `TranscribeFileDoneSoundScope`) each
/// keep their own, so it lives exactly as long as the page.
@MainActor
@Observable
final class ImportedRowSound {
  private let playback: ImportedRowPlayback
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
    playback.startOver()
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
    rowID: UUID?, attempt: UUID?, sources: any ImportedSourceAccessing,
    transcripts: TranscriptCoordinator, arbiter: PlaybackArbiter?
  ) async {
    show(rowID)
    guard let rowID else { return }
    if let row = transcripts.currentRow(id: rowID), row.importAttemptID != attempt {
      playback.dropPlayerForRewrittenRow()
      matchVideo()
      return
    }
    await refresh(rowID: rowID, sources: sources, transcripts: transcripts, arbiter: arbiter)
  }

  /// Shows the row, looks its original up again, and matches the picture to what came of it. The
  /// row comes with the call: on a page the lookup can start before anything else told which row
  /// it shows, and nothing would ask again.
  func refresh(
    rowID: UUID, sources: any ImportedSourceAccessing, transcripts: TranscriptCoordinator,
    arbiter: PlaybackArbiter?
  ) async {
    guard !Task.isCancelled else { return }
    show(rowID)
    guard transcripts.currentRow(id: rowID) != nil else {
      rowIsGone(transcripts: transcripts)
      return
    }
    defer { matchVideo() }
    await playback.refreshSource(
      rowID: rowID, sources: sources, transcripts: transcripts, arbiter: arbiter)
  }

  /// The row on show is no longer in History: its player goes, and the picture with it.
  func rowIsGone(transcripts: TranscriptCoordinator) {
    guard let rowID else { return }
    playback.dropPlayerForMissingRow(rowID, transcripts: transcripts)
    matchVideo()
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

  /// Plays only this speaker's turns, or pauses when that is what plays. The page goes to their
  /// words, unless the person switched following off (History's transcript settings).
  func hear(_ speaker: String, turns: [Turn]) {
    guard let player else { return }
    guard !isHearing(speaker) else {
      player.pause()
      return
    }
    speakerID = speaker
    if follow != .off { follow = .following }
    player.play(only: SpeakerPlaylist.ranges(turns: turns, speakerID: speaker))
  }
}
