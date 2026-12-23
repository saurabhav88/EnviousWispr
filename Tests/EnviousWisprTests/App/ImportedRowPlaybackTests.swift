import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage

/// The one player owner behind History's transcript page and Transcribe a File's Done step.
///
/// When these fail, a person hears another recording under the transcript they opened, hears
/// audio of an entry they just deleted, or loses their place when the file moved.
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
    before.seek(toMs: 11_500)
    before.setPlaybackRate(1.5)

    originals.states[row.id] = .missing
    await refresh(row)
    #expect(playback.activePlayer(for: row.id) == nil)
    #expect(playback.sourceState == .missing)

    place(row, at: "/tmp/archive/talk.m4a")
    await refresh(row)
    let moved = try #require(playback.activePlayer(for: row.id))
    #expect(moved.positionMs == 11_500)
    #expect(moved.playbackRate == 1.5)
    #expect(moved.state == .idle, "a gap never starts playing by itself")

    playback.dropPlayer()
    await refresh(row)
    #expect(try #require(playback.activePlayer(for: row.id)).positionMs == 0)
  }
}
