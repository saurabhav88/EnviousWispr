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
