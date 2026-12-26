import AVFoundation
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage

/// The one player owner behind History's transcript page and Transcribe a File's Done step.
///
/// When these fail, a person hears another recording under the transcript they opened, hears
/// audio of an entry they just deleted, or loses their place when the file moved. On Done, a
/// speaker's button does not stop them, or the page moves away from what is being read.
@MainActor
@Suite("Imported row playback (#5613)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct ImportedRowPlaybackTests {
  /// Answers for each row's original, and can hold an open until the test lets it go.
  @MainActor @Observable
  final class Originals: ImportedSourceAccessing {
    var states: [UUID: ImportedSourceState] = [:]
    @ObservationIgnored var holdsOpen = false
    private(set) var held = false
    @ObservationIgnored private var waiter: CheckedContinuation<Void, Never>?

    func release() {
      waiter?.resume()
      waiter = nil
    }

    func revision(for rowID: UUID) -> Int { 0 }
    func state(for rowID: UUID) async -> ImportedSourceState { states[rowID] ?? .missing }
    func freshState(for rowID: UUID) async -> ImportedSourceState { await state(for: rowID) }
    func playbackSource(for rowID: UUID) async throws -> ImportedPlaybackSource? {
      guard case .available(let source) = states[rowID] else { return nil }
      if holdsOpen {
        held = true
        await withCheckedContinuation { waiter = $0 }
      }
      return ImportedPlaybackSource(
        source: source, durationMs: 60_000, audio: TranscriptPlaybackContractTests.Tone())
    }
    func relocate(rowID: UUID, to url: URL, userConfirmed: Bool) async throws
      -> ImportedRelocationOutcome
    { .stale }
  }

  private let transcripts = TranscriptCoordinator(
    store: TranscriptStore(
      directory: TestTemporaryDirectory.url
        .appendingPathComponent("ew-5613-row-playback-\(UUID().uuidString)", isDirectory: true)))
  private let originals = Originals()
  private let arbiter = PlaybackArbiter()
  private let playback = ImportedRowPlayback(makeOutput: {
    MeetingPlaybackControllerTests.FakeOutput()
  })

  private static let identity = ImportedSourceIdentity(
    byteCount: 10, durationMs: 60_000, digest: "aa")

  private func savedRow() async throws -> Transcript {
    let row = Transcript(
      text: "words", importedFileName: "talk.m4a", sourceBookmark: Data([1]),
      sourceFingerprint: Self.identity.fingerprint, importAttemptID: UUID())
    try await transcripts.saveAndShow(row)
    place(row, at: "/tmp/talk.m4a")
    return row
  }

  private func place(_ row: Transcript, at path: String) {
    originals.states[row.id] = .available(
      ResolvedImportedSource(
        rowID: row.id, reference: ImportedSourceReference(row), url: URL(fileURLWithPath: path),
        identity: Self.identity))
  }

  private func refresh(_ row: Transcript) async {
    await playback.refreshSource(
      rowID: row.id, sources: originals, transcripts: transcripts, arbiter: arbiter)
  }

  @Test("another row never gets this row's player, even before its own file is found")
  func anotherRow() async throws {
    let first = try await savedRow()
    let second = try await savedRow()
    await refresh(first)
    let player = try #require(playback.activePlayer(for: first.id))
    player.play()

    #expect(playback.activePlayer(for: second.id) == nil)
    #expect(playback.playableSource(for: second.id) == nil)
    playback.discardPlaybackForAnotherRow(second.id)
    #expect(player.state == .idle, "the first recording stops")
    await refresh(second)
    #expect(try #require(playback.activePlayer(for: second.id)).positionMs == 0)
  }

  @Test("a transcript deleted while its file opens never gets a player")
  func deletedWhileOpening() async throws {
    let row = try await savedRow()
    originals.holdsOpen = true
    let refreshing = Task { await refresh(row) }
    await MeetingCoordinatorTests.eventually("the open is held") { originals.held }
    arbiter.stopForDeletion(.transcript(row.id))
    originals.release()
    await refreshing.value
    #expect(playback.player == nil)
  }

  @Test("a moved original keeps its place and speed; a closed page forgets the place")
  func movedThenClosed() async throws {
    let row = try await savedRow()
    await refresh(row)
    let before = try #require(playback.activePlayer(for: row.id))
    #expect(playback.playableSource(for: row.id)?.url.path == "/tmp/talk.m4a")
    before.seek(toMs: 11_500)
    before.setPlaybackRate(1.5)

    originals.states[row.id] = .missing
    await refresh(row)
    #expect(playback.activePlayer(for: row.id) == nil)
    #expect(playback.playableSource(for: row.id) == nil)
    #expect(playback.sourceState == .missing)

    place(row, at: "/tmp/archive/talk.m4a")
    await refresh(row)
    let moved = try #require(playback.activePlayer(for: row.id))
    #expect(moved.positionMs == 11_500)
    #expect(moved.playbackRate == 1.5)
    #expect(moved.state == .idle, "a gap never starts playing by itself")
    #expect(playback.playableSource(for: row.id)?.url.path == "/tmp/archive/talk.m4a")
    moved.stopForDeletion()
    #expect(playback.playableSource(for: row.id) == nil, "a player that ended has no picture")

    playback.dropPlayer()
    await refresh(row)
    #expect(try #require(playback.activePlayer(for: row.id)).positionMs == 0)
  }

  // MARK: - Done's sound

  private static let turns = [("s1", 1_000), ("s2", 2_000), ("s1", 3_000)].map { speaker, start in
    Turn(
      id: "\(start)", speakerId: speaker, startMs: start, endMs: start + 500,
      originalTextRange: 0..<1)
  }

  /// Done showing `row`, its original found.
  private func done(_ row: Transcript) async throws -> (
    sound: ImportedRowSound, player: MeetingPlaybackController
  ) {
    let sound = ImportedRowSound(playback: playback)
    sound.show(row.id)
    await refresh(row)
    return (sound, try #require(sound.player))
  }

  @Test("a speaker's button plays only them, a second press pauses, another's button takes over")
  func speakerButton() async throws {
    let row = try await savedRow()
    let (sound, player) = try await done(row)
    sound.hear("s1", turns: Self.turns)
    #expect(sound.isHearing("s1"))
    #expect(sound.isHearing("s2") == false)
    #expect(player.ranges == [1_000..<1_500, 3_000..<3_500])

    sound.hear("s1", turns: Self.turns)
    #expect(player.state == .paused)
    #expect(sound.isHearing("s1") == false)
    // The player's own Play is the whole recording, so no name shows as playing.
    player.play()
    #expect(sound.isHearing("s1") == false)

    sound.hear("s2", turns: Self.turns)
    #expect(sound.isHearing("s2"))
    #expect(player.ranges == [2_000..<2_500])

    // Found again at another place mid-play: the new player waits, because it would play on into
    // the next person.
    place(row, at: "/tmp/archive/talk.m4a")
    await refresh(row)
    let moved = try #require(sound.player)
    #expect(moved !== player && moved.state == .idle)
  }

  @Test("another file, or none, starts silent and unheard", arguments: [true, false])
  func anotherDocument(isFile: Bool) async throws {
    let (sound, player) = try await done(savedRow())
    let next = isFile ? try await savedRow().id : nil
    sound.hear("s1", turns: Self.turns)
    _ = sound.playerMoved(to: player.state)
    sound.readerScrolled()
    sound.activeTurnID = "1000"
    sound.locateAnswer = ("Found", false)

    sound.show(sound.rowID)
    #expect(sound.player === player, "the same document keeps playing")
    #expect(sound.hasPlayed)

    sound.show(next)
    #expect(player.state == .idle, "the last recording stops")
    #expect(sound.player == nil)
    #expect(sound.hasPlayed == false)
    #expect(sound.isHearing("s1") == false)
    #expect(sound.follow == .following)
    #expect(sound.activeTurnID == nil)
    #expect(sound.locateAnswer == nil)
  }

  // MARK: - Done's picture

  private func open(_ row: Transcript, on sound: ImportedRowSound, attempt: UUID?) async {
    await sound.openOriginal(
      rowID: row.id, attempt: attempt, sources: originals, transcripts: transcripts,
      arbiter: arbiter)
  }

  /// Done showing the picture of `row`, whose original is a real small video.
  private func doneWithPicture(_ row: Transcript) async throws -> (
    sound: ImportedRowSound, video: FileVideoFollower, file: URL
  ) {
    let file = try await FileVideoFixture.write("call.mp4")
    place(row, at: file.path)
    let sound = ImportedRowSound(playback: playback)
    await open(row, on: sound, attempt: row.importAttemptID)
    let video = try #require(sound.video)
    await MeetingCoordinatorTests.eventually("the first frame") { video.status == .showing }
    return (sound, video, file)
  }

  @Test("opening nil or a mismatched attempt on a fresh Done sound sets the row without opening")
  func openOriginalNilAndMismatchedAttemptOnFreshSound() async throws {
    let row = try await savedRow()
    let fresh = ImportedRowSound(playback: playback)
    await fresh.openOriginal(
      rowID: nil, attempt: row.importAttemptID, sources: originals, transcripts: transcripts,
      arbiter: arbiter)
    #expect(fresh.rowID == nil && fresh.player == nil && fresh.video == nil)

    await open(row, on: fresh, attempt: UUID())
    #expect(fresh.rowID == row.id)
    #expect(fresh.player == nil && fresh.video == nil)
    #expect(fresh.sourceLine == .removed)

    let (shown, video, _) = try await doneWithPicture(row)
    let player = try #require(shown.player)
    player.play()
    await shown.openOriginal(
      rowID: nil, attempt: nil, sources: originals, transcripts: transcripts, arbiter: arbiter)
    #expect(shown.rowID == nil && shown.player == nil && shown.video == nil)
    #expect(player.state == .idle && video.status == .none)
  }

  @Test("a transcript that another run has rewritten in History loses its player on Done")
  func rewrittenRow() async throws {
    let row = try await savedRow()
    let (sound, video, _) = try await doneWithPicture(row)
    let player = try #require(sound.player)
    player.play()
    #expect(video.sound === player)
    await open(row, on: sound, attempt: row.importAttemptID)
    #expect(sound.video === video, "one picture for each player")

    await open(row, on: sound, attempt: UUID())
    #expect(player.state == .idle, "sound for other words stops")
    #expect(sound.player == nil)
    #expect(sound.video == nil)
    #expect(video.status == .none && video.picture.currentItem == nil, "its picture goes with it")
    #expect(sound.sourceLine == .removed, "nothing says that the file itself is broken")
  }

  @Test("History keeps one picture for each player, and reads an original that opens as checking")
  func historyRefreshes() async throws {
    let row = try await savedRow()
    let (sound, video, _) = try await doneWithPicture(row)
    let refresh = {
      await sound.refresh(
        rowID: $0, sources: originals, transcripts: transcripts, arbiter: arbiter)
    }
    await refresh(row.id)
    #expect(sound.video === video)

    originals.states[row.id] = .missing
    await refresh(row.id)
    #expect(sound.video == nil && video.picture.currentItem == nil, "the picture goes with it")

    // Nothing else tells the sound about the next row: the lookup can be first on a page.
    let next = try await savedRow()
    originals.holdsOpen = true
    let opening = Task { await refresh(next.id) }
    await MeetingCoordinatorTests.eventually("the open is held") { originals.held }
    #expect(sound.sourceLine == .checking, "not a file that cannot be played")
    originals.release()
    await opening.value
    #expect(sound.sourceLine == .plays && sound.video?.sound === sound.player)

    try await transcripts.removeRow(id: next.id)
    await refresh(next.id)
    #expect(sound.video == nil && sound.sourceLine == .removed)
  }

  enum Leaving: CaseIterable { case page, anotherFile, noFile }

  @Test(
    "the picture lets go of its file with the page and with the document",
    arguments: Leaving.allCases)
  func pictureGoes(_ leaving: Leaving) async throws {
    let (sound, video, _) = try await doneWithPicture(savedRow())
    switch leaving {
    case .page: sound.pageLeft()
    case .anotherFile: sound.show(try await savedRow().id)
    case .noFile: sound.show(nil)
    }
    #expect(sound.video == nil)
    #expect(video.status == .none && video.picture.currentItem == nil)
  }

  @Test("the picture may run only while the window can be seen and the page has a place for it")
  func pictureIsSeen() async throws {
    let row = try await savedRow()
    let (sound, video, _) = try await doneWithPicture(row)
    #expect(!video.isOnScreen, "the page has no place for it yet")
    sound.hasVideoPlace = true
    #expect(video.isOnScreen)
    sound.windowIsOnScreen = false
    #expect(!video.isOnScreen)

    sound.show(nil)
    sound.show(row.id)
    await open(row, on: sound, attempt: row.importAttemptID)
    let next = try #require(sound.video)
    #expect(!next.isOnScreen, "a new one knows it from the start")
    sound.windowIsOnScreen = true
    #expect(next.isOnScreen)
    sound.pageLeft()
  }

  /// The page's two places for the picture, telling the sound about them as the page does.
  private struct Places: View {
    let sound: ImportedRowSound
    let page: TranscribeFilePageSize
    let isWanted: Bool
    let onTold: () -> Void

    var body: some View {
      HStack(spacing: 0) {
        Color.clear.modifier(
          TranscribeFileVideoAboveWords(
            video: sound.video, headerIsFixed: true, isWanted: .constant(isWanted),
            spare: .constant(.init())))
        if TranscribeFileView.doneShowsSide(pageWidth: page.width) {
          TranscribeFileVideoRoom(video: sound.video, isColumn: true) { _, place in
            if place == .beside, let video = sound.video { TranscribeFileVideoBox(video: video) }
          }
        }
      }
      .environment(\.transcribeFilePageSize, page)
      .onPreferenceChange(TranscribeFileVideoPlaceKey.self) {
        sound.hasVideoPlace = $0
        onTold()
      }
    }
  }

  @Test("one picture moves between the page's places, and rests while it is hidden or has no room")
  func pictureMovesOnThePage() async throws {
    let (sound, video, _) = try await doneWithPicture(savedRow())
    let wide = TranscribeFilePageSize(width: 1_198, height: 773)
    let half = TranscribeFilePageSize(width: 514, height: 783)
    let small = TranscribeFilePageSize(width: 508, height: 333)
    var told = 0
    let host = NSHostingView(
      rootView: Places(sound: sound, page: wide, isWanted: true) { told += 1 })
    for (page, isWanted, hasPlace, timesTold) in [
      (wide, true, true, 1), (half, true, true, 1), (wide, true, true, 1),
      (half, false, false, 2), (half, true, true, 3), (small, true, false, 4),
    ] {
      host.rootView = Places(sound: sound, page: page, isWanted: isWanted) { told += 1 }
      host.setFrameSize(CGSize(width: page.width, height: page.height))
      host.layoutSubtreeIfNeeded()
      #expect(sound.hasVideoPlace == hasPlace && video.isOnScreen == hasPlace, "\(page)")
      #expect(told == timesTold, "\(page): from one place to the other the answer stays yes")
      if hasPlace {
        #expect(video.layer.frame.height == (page == half ? 166 : 169), "\(page)")
      }
      #expect(sound.video === video && video.status == .showing, "never a second one")
    }
    sound.pageLeft()
  }

  @Test("the place that the picture has left does not size it")
  func leftPlace() {
    let layer = AVPlayerLayer()
    let left = TranscribeFileVideoLayerView(layer)
    let taken = TranscribeFileVideoLayerView(layer)
    for view in [taken, left] {
      view.setFrameSize(CGSize(width: view === left ? 300 : 466, height: 166))
      view.layoutSubtreeIfNeeded()
    }
    #expect(layer.superlayer === taken.layer && layer.frame == taken.bounds)
  }

  @Test("a file that is found at another place gets a new picture there")
  func movedPicture() async throws {
    let row = try await savedRow()
    let (sound, video, file) = try await doneWithPicture(row)
    let archived = file.deletingLastPathComponent().appendingPathComponent("archived.mp4")
    try FileManager.default.moveItem(at: file, to: archived)
    place(row, at: archived.path)
    await open(row, on: sound, attempt: row.importAttemptID)

    let moved = try #require(sound.video)
    #expect(moved !== video && moved.sound === sound.player)
    #expect(video.status == .none && video.picture.currentItem == nil)
    await MeetingCoordinatorTests.eventually("its first frame") { moved.status == .showing }
    sound.pageLeft()
  }

  @Test("a document counts as heard once, when it first plays")
  func heardOnce() async throws {
    let (sound, _) = try await done(savedRow())
    #expect(sound.playerMoved(to: .starting) == false)
    #expect(sound.playerMoved(to: .playing))
    #expect(sound.playerMoved(to: .paused) == false)
    #expect(sound.playerMoved(to: .playing) == false)
    sound.show(UUID())
    #expect(sound.playerMoved(to: .playing), "the next document is counted for itself")
  }

  @Test("only a scroll while playing stops following the words")
  func following() async throws {
    let (sound, player) = try await done(savedRow())
    sound.readerScrolled()
    #expect(sound.follow == .following)
    player.play()
    player.pause()
    sound.readerScrolled()
    #expect(sound.follow == .following)

    player.play()
    sound.readerScrolled()
    #expect(sound.follow == .suspended)
    #expect(sound.offersReturnToPlayback)
    sound.hear("s2", turns: Self.turns)
    #expect(sound.follow == .following, "a speaker's button goes to their words")

    sound.follow = .off
    sound.hear("s1", turns: Self.turns)
    #expect(sound.isHearing("s1") && sound.follow == .off, "History's switch stays off")
  }
}
