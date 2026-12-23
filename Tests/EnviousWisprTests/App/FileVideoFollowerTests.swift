import AVFoundation
import Combine
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #5634: when these fail, a video is heard twice, its picture runs without the sound, or it
/// keeps hold of a file that the person deleted. Real small files, a fake sound output.
@MainActor
@Suite("The silent picture of a file (#5634)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct FileVideoFollowerTests {
  private let output = MeetingPlaybackControllerTests.FakeOutput()

  private func player() -> MeetingPlaybackController {
    MeetingPlaybackController(
      media: .transcript(TranscriptPlaybackContractTests.Tone()), durationMs: 1_000, output: output)
  }

  private func showing(_ url: URL, _ sound: MeetingPlaybackController) async -> FileVideoFollower {
    let follower = FileVideoFollower(sound: sound, url: url)
    await MeetingCoordinatorTests.eventually("the first frame") { follower.status == .showing }
    return follower
  }

  /// Where the picture is and how fast it runs: told as it runs, when it starts or stops, and
  /// whenever its place jumps. The observer has to be removed before the picture goes.
  private func places(of picture: AVPlayer) -> (
    AsyncStream<(seconds: Double, rate: Float)>, observer: Any
  ) {
    let (places, place) = AsyncStream<(seconds: Double, rate: Float)>.makeStream(
      bufferingPolicy: .bufferingNewest(64))
    let observer = picture.addPeriodicTimeObserver(
      forInterval: CMTime(value: 1, timescale: 10), queue: .main
    ) { [weak picture] in place.yield(($0.seconds, picture?.rate ?? 0)) }
    return (places, observer)
  }

  @Test("it has no sound, opens at the kept place the right way up, and lets go of the file")
  func opensAndDrops() async throws {
    let sound = player()
    sound.seek(toMs: 400)
    let follower = await showing(
      try await FileVideoFixture.write("phone.mp4", isTurned: true), sound)
    let item = try #require(follower.picture.currentItem)
    let soundTracks = item.tracks.filter { $0.assetTrack?.mediaType == .audio }
    #expect(soundTracks.count == 1 && soundTracks.allSatisfy { $0.isEnabled == false })
    #expect(follower.picture.isMuted)
    #expect(follower.picture.currentTime().seconds == 0.4)
    follower.layer.frame = CGRect(x: 0, y: 0, width: 300, height: 169)
    #expect(follower.layer.videoRect.height > follower.layer.videoRect.width)

    follower.drop()
    #expect(follower.picture.currentItem == nil)
    #expect(follower.status == .none)
  }

  @Test("a jump takes the picture along, while the sound is paused and while it plays")
  func jumps() async throws {
    let sound = player()
    let follower = await showing(try await FileVideoFixture.write("call.mp4"), sound)
    let (places, observer) = places(of: follower.picture)
    defer { follower.picture.removeTimeObserver(observer) }

    sound.seek(toMs: 600)
    for await now in places where now.seconds == 0.6 { break }
    #expect(follower.picture.currentTime().seconds == 0.6)

    sound.play()
    for await now in places where now.seconds > 0.6 { break }
    sound.seek(toMs: 0)
    // Silence would put it back there too, but standing still.
    for await now in places where now.seconds < 0.6 && now.rate == 1 { break }
    follower.drop()
  }

  @Test("a picture that ran ahead is put back at the next window, and takes a new speed")
  func correctsAndTakesTheSpeed() async throws {
    let sound = player()
    let follower = await showing(try await FileVideoFixture.write("call.mp4"), sound)
    let (places, observer) = places(of: follower.picture)
    defer { follower.picture.removeTimeObserver(observer) }

    sound.play()
    await MeetingCoordinatorTests.eventually("a window") { output.windows.isEmpty == false }
    for await now in places where now.seconds > 0.5 { break }
    // The first 250 ms are heard only now, so the picture is that far ahead or more.
    output.playNext()
    // A picture that is held for silence goes back too, but it does not run there.
    for await now in places where now.seconds < 0.5 && now.rate == 1 { break }

    sound.setPlaybackRate(2)
    for await now in places where now.rate == 2 { break }
    follower.drop()
  }

  /// Takes the one real second that the follower itself waits.
  @Test("when no sound is heard for a second, the picture stops and goes back to the last place")
  func silence() async throws {
    let sound = player()
    let follower = await showing(try await FileVideoFixture.write("call.mp4"), sound)
    let (places, observer) = places(of: follower.picture)
    defer { follower.picture.removeTimeObserver(observer) }

    sound.play()
    for await now in places where now.seconds > 0 { break }
    // Left alone, the video would stop too, but at its end.
    for await now in places where now.seconds == 0 { break }
    #expect(follower.picture.rate == 0)
    #expect(sound.state == .playing, "the sound player says nothing of it")
    follower.drop()
  }

  @Test("a file with sound alone is never opened as a video")
  func soundAlone() async throws {
    let url = try await FileVideoFixture.write("memo.m4a", .m4a, frames: 0)
    let follower = FileVideoFollower(sound: player(), url: url)
    await follower.check?.value
    #expect(follower.status == .none)
    #expect(follower.picture.currentItem == nil)
    #expect(follower.layer.player == nil)
  }

  @Test("it runs only while the sound plays and the window can be seen")
  func runsWithTheSound() async throws {
    let sound = player()
    let follower = await showing(try await FileVideoFixture.write("call.mp4"), sound)
    func becomes(_ status: AVPlayer.TimeControlStatus) async {
      // Without the buffer, a change that comes between two reads is lost.
      let changes = follower.picture.publisher(for: \.timeControlStatus)
        .buffer(size: 8, prefetch: .byRequest, whenFull: .dropOldest)
      for await now in changes.values where now == status { break }
    }
    #expect(follower.picture.timeControlStatus == .paused)
    sound.play()
    await becomes(.playing)
    #expect(follower.picture.preventsDisplaySleepDuringVideoPlayback)
    follower.isOnScreen = false
    await becomes(.paused)
    #expect(follower.picture.preventsDisplaySleepDuringVideoPlayback == false)
    // Something is heard, so the sound does not count as silent on a slow Mac.
    await MeetingCoordinatorTests.eventually("a window") { output.windows.isEmpty == false }
    output.playNext()
    follower.isOnScreen = true
    await becomes(.playing)
    sound.pause()
    await becomes(.paused)
    follower.drop()
  }

  @Test("a file that is found to be a video after it was let go changes nothing")
  func lateCheck() async throws {
    let url = try await FileVideoFixture.write("call.mp4")
    let gate = AsyncStream<Void>.makeStream()
    let follower = FileVideoFollower(sound: player(), url: url) { _ in
      for await _ in gate.stream {}
      return FileVideo(trackID: 1)
    }
    let check = try #require(follower.check)
    follower.drop()
    gate.continuation.finish()
    await check.value
    #expect(follower.picture.currentItem == nil)
    #expect(follower.status == .none)
  }

  /// The follower takes the time of a change inside `onChange`. If that ran on a later turn,
  /// every start and jump of the picture would be late.
  @Test("a change of the sound player is told inside the change itself")
  func changeIsToldAtOnce() {
    let sound = player()
    let isTold = OSAllocatedUnfairLock(initialState: false)
    withObservationTracking {
      _ = sound.jump
    } onChange: {
      isTold.withLock { $0 = true }
    }
    sound.seek(toMs: 100)
    #expect(isTold.withLock { $0 })
  }
}
