import EnviousWisprCore
import Foundation
import Observation

/// The player of one imported row's ORIGINAL file (#3147 PR3), owned by the page that shows the
/// row: History's transcript page, and Transcribe a File's Done step (#5613). The rules it
/// applies (when a new player is needed, what it takes over) are `HistoryTranscriptPresentation`'s.
///
/// The original is looked up off the body when the page appears and whenever the source owner
/// bumps the row's revision. A lookup that a deletion overtook is dropped (the arbiter's deletion
/// count and transcript epoch), so no player is built for a removed row. One player per opened
/// original, known to the shared now-playing owner; stopped when the page goes.
@MainActor
@Observable
final class ImportedRowPlayback {
  private typealias P = HistoryTranscriptPresentation

  private(set) var sourceState: ImportedSourceState?
  private(set) var player: MeetingPlaybackController?
  private var playerSource: ResolvedImportedSource?
  /// The speed the user chose, kept while no player exists (the original went away and came
  /// back, or was located again).
  private var retainedRate: Float = 1
  /// #4808: the place reached in this row's original, kept while no player exists (the same
  /// original went missing and may come back, or is being reopened), so the next player for that
  /// same file starts there. #4831: also kept while the row reads as missing during its own
  /// relink (a confirmed removal releases the player but may leave the place until close or
  /// another row; only the same row and verified file can take it). Forgotten on another row, a
  /// new player or close.
  private var retainedPlace: HistoryTranscriptPresentation.PlaybackPlace?

  /// Where a new player's sound goes. Replaceable so a test never opens a speaker.
  @ObservationIgnored private let makeOutput: @MainActor () -> any MeetingPlaybackOutput

  init(
    makeOutput: @escaping @MainActor () -> any MeetingPlaybackOutput = {
      MeetingPlaybackEngineOutput()
    }
  ) {
    self.makeOutput = makeOutput
  }

  /// The player this row can actually use: built for this row's original and still able to
  /// play. A player whose read failed, or one left from another row, offers no controls.
  func activePlayer(for rowID: UUID) -> MeetingPlaybackController? {
    guard let player, playerSource?.rowID == rowID, player.state != .unavailable else {
      return nil
    }
    return player
  }

  /// The checked original behind `activePlayer(for:)`, for a page that shows its picture too
  /// (#5634). Nil exactly when that player is nil.
  func playableSource(for rowID: UUID) -> ResolvedImportedSource? {
    activePlayer(for: rowID) == nil ? nil : playerSource
  }

  /// Reads the original's state, then opens it for playback. Both answers are dropped when a
  /// deletion or Delete All overtook them, so a removed row never gets a player.
  func refreshSource(
    rowID: UUID, sources: any ImportedSourceAccessing, transcripts: TranscriptCoordinator,
    arbiter: PlaybackArbiter?
  ) async {
    // An already-cancelled task for an earlier row must not clear this row's place (#4808).
    guard !Task.isCancelled else { return }
    // Another row's player or place never serves this one, even while the new lookup runs.
    discardPlaybackForAnotherRow(rowID)
    let id = PlaybackSourceID.transcript(rowID)
    let fence = { (arbiter?.deletionCount(for: id), arbiter?.transcriptEpoch) }
    let before = fence()
    let state = await sources.state(for: rowID)
    guard !Task.isCancelled, before == fence() else { return }
    switch state {
    case .available, .unverifiable:
      // Told below, together with its player: until then the page is still checking. Told here,
      // it read for a moment as an original that cannot be played (#5655).
      break
    case .missing, .changed, .unreadable:
      sourceState = state
      // #4808: the same original may come back (moved and located again; `.changed` means
      // another file sits at the old path, and Locate accepts only the original), so the place
      // is kept for the row's stored fingerprint.
      dropPlayer(
        rowID: rowID,
        retainingPlaceFor: transcripts.currentRow(id: rowID)?.sourceFingerprint)
      return
    case .unsupportedIdentity:
      sourceState = state
      dropPlayer()
      return
    case .removed:
      // #4831: applied by `dropPlayerForMissingRow()` once the row is confirmed missing.
      dropPlayerForMissingRow(rowID, transcripts: transcripts)
      return
    }
    let opened: ImportedPlaybackSource?
    do {
      opened = try await sources.playbackSource(for: rowID)
    } catch {
      opened = nil
    }
    guard !Task.isCancelled, before == fence(), let row = transcripts.currentRow(id: rowID)
    else { return }
    sourceState = state
    guard let opened else {
      dropPlayer(rowID: rowID, retainingPlaceFor: row.sourceFingerprint)
      return
    }
    guard
      P.needsNewPlayer(current: player, currentSource: playerSource, resolved: opened.source)
    else { return }
    // #4808: the reader is tied to the file's old path, so a moved original needs a new player;
    // it starts where the person was, and plays on only if the replaced player was playing.
    let carry = P.carryOver(
      live: P.place(of: player, source: playerSource),
      retained: player == nil ? retainedPlace : nil, to: opened.source)
    let rate = player?.playbackRate ?? retainedRate
    dropPlayer()  // forgets the retained place: the new player holds it from here
    let next = MeetingPlaybackController(
      media: .transcript(opened.audio), durationMs: opened.durationMs,
      output: makeOutput(), sourceID: id, arbiter: arbiter)
    next.setPlaybackRate(rate)
    P.apply(carry, to: next)
    player = next
    playerSource = opened.source
  }

  /// Drops another row's player, or forgets another row's retained place (#4808).
  func discardPlaybackForAnotherRow(_ rowID: UUID) {
    if let source = playerSource, source.rowID != rowID {
      dropPlayer()
      sourceState = nil
    } else if let place = retainedPlace, place.rowID != rowID {
      retainedPlace = nil
      sourceState = nil
    }
  }

  /// The current player's place (also a player stopped for the row's relink, which keeps its
  /// position), or the retained place when there is no player.
  private var heldPlace: HistoryTranscriptPresentation.PlaybackPlace? {
    player == nil ? retainedPlace : P.place(of: player, source: playerSource)
  }

  /// #4831: while the row's own relink is saved, the row can read as missing for a moment and
  /// come back within the same refresh (its players are stopped, their places kept). Keep this
  /// page's place for the same verified original, only while the row is still missing and the
  /// playback is this row's. A kept place is taken only by a new player for the same row and the
  /// same verified file; closing the page or another row forgets it.
  func dropPlayerForMissingRow(_ rowID: UUID, transcripts: TranscriptCoordinator) {
    guard transcripts.currentRow(id: rowID) == nil else { return }
    let playbackRowID = playerSource?.rowID ?? retainedPlace?.rowID
    guard playbackRowID == nil || playbackRowID == rowID else { return }
    sourceState = .removed
    dropPlayer(rowID: rowID, retainingPlaceFor: heldPlace?.identity.fingerprint)
  }

  /// The row now holds another run's words, so it is not this page's document any more (#5613).
  func dropPlayerForRewrittenRow() {
    dropPlayer()
    sourceState = .removed
  }

  /// The page shows another row, or none: neither the player nor what was found out about the
  /// last original stays, so the next one reads as still being checked.
  func startOver() {
    dropPlayer()
    sourceState = nil
  }

  /// The page closed: the player and its place are forgotten.
  func dropPlayer() { dropPlayer(rowID: nil, retainingPlaceFor: nil) }

  /// Releases the player. A matching fingerprint keeps this row's place for a later verified
  /// player (a gap, #4808, or a row that reads as missing during its own relink, #4831); with
  /// none (page closed, another row, another file, a new player) the place is forgotten.
  private func dropPlayer(rowID: UUID?, retainingPlaceFor fingerprint: String?) {
    if let fingerprint,
      let place = heldPlace,
      place.rowID == rowID, place.identity.fingerprint == fingerprint
    {
      retainedPlace = P.PlaybackPlace(
        rowID: place.rowID, identity: place.identity, positionMs: place.positionMs,
        playing: false)
    } else {
      retainedPlace = nil
    }
    if let player { retainedRate = player.playbackRate }
    player?.stop()
    player = nil
    playerSource = nil
  }
}
