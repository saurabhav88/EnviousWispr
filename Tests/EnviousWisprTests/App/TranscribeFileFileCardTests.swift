import AppKit
import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5613: Play on Set up. When these fail, a customer presses Play and hears nothing, hears
/// some other part or file, or the sound goes on after the file or the page is gone. A fake
/// output: nothing reaches a speaker.
@MainActor
@Suite("Transcribe a File: play the chosen file", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct TranscribeFileFileCardTests {
  /// One second of each file, told apart by its level.
  private nonisolated static func samples(_ level: Float) -> [Float] {
    [Float](repeating: level, count: 16_000)
  }

  private func coordinator(
    transcribing: AsyncStream<Void>? = nil,
    journey: @escaping @MainActor (TelemetryService.FileImportJourneySummary) -> Void = { _ in }
  ) -> FileImportCoordinator {
    FileImportCoordinator(
      decode: { url in
        AudioFileDecoder.Decoded(
          samples: Self.samples(url.lastPathComponent == "first.m4a" ? 0.25 : 0.5),
          seconds: 1, byteCount: 1_000, codec: "AAC", sampleRate: 16_000, channelCount: 1)
      },
      readStill: { _ in nil },
      transcribe: { _, _, _, _ in
        // Held open until the run is stopped, where a test needs a run that is still going.
        if let transcribing { for await _ in transcribing {} }
        return ASRResult(
          text: "One.", language: "en", duration: 1, processingTime: 1, backendType: .parakeet)
      },
      speakerLabeler: { _, _ in .labeled(count: 1, segments: []) },
      emitJourneyTelemetry: journey,
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne, ollamaModel: nil,
          polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { _ in },
      updateHistoryRow: { _ in true },
      mergeSpeakerFields: { _, _, _, _ in true },
      historyRowExists: { _ in true },
      processParts: { _, _, _ in })
  }

  private func choose(_ name: String, in coordinator: FileImportCoordinator) async throws {
    coordinator.choose(url: URL(fileURLWithPath: "/fixture/\(name)"))
    let ready = await settleUntilObserved {
      coordinator.file?.name == name && coordinator.step == .setUp
    }
    try #require(ready)
  }

  @Test("Play plays the chosen file from the start, then pauses")
  func playsTheChosenFile() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let output = MeetingPlaybackControllerTests.FakeOutput()
    let playback = TranscribeFileCardPlayback(makeOutput: { output })

    playback.press(coordinator, arbiter: nil)
    let queued = await settleUntilObserved { !output.windows.isEmpty }
    try #require(queued)
    #expect(playback.player?.state == .playing)
    #expect(playback.player?.positionMs == 0)
    #expect(output.windows.first?.first == 0.25, "the first sound heard is the chosen file's")

    playback.press(coordinator, arbiter: nil)
    #expect(playback.player?.state == .paused)
    playback.release()
  }

  /// A player on a fake output that keeps every output it made.
  private func playbackWithOutputs() -> (
    TranscribeFileCardPlayback, () -> [MeetingPlaybackControllerTests.FakeOutput]
  ) {
    var outputs: [MeetingPlaybackControllerTests.FakeOutput] = []
    let playback = TranscribeFileCardPlayback(makeOutput: {
      let output = MeetingPlaybackControllerTests.FakeOutput()
      outputs.append(output)
      return output
    })
    return (playback, { outputs })
  }

  /// Waits for a window of `count` samples to be the newest one queued.
  private func queued(
    _ count: Int, in output: MeetingPlaybackControllerTests.FakeOutput
  ) async -> Bool {
    await settleUntilObserved { output.windows.last?.count == count }
  }

  @Test("moving on the bars while playing goes on from the new place")
  func moveWhilePlaying() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }
    playback.press(coordinator, arbiter: nil)
    let started = await settleUntilObserved { outputs().first?.windows.count == 4 }
    try #require(started)

    playback.move(toMs: 900, coordinator, arbiter: nil)
    #expect(playback.player?.state == .playing)
    #expect(playback.player?.positionMs == 900)
    // Only the last 100 ms are left to hear.
    let resumed = await queued(1_600, in: outputs()[0])
    #expect(resumed)
    #expect(outputs().count == 1, "the same player goes on")
  }

  @Test("moving on the bars while paused stays paused there")
  func moveWhilePaused() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }
    playback.press(coordinator, arbiter: nil)
    let started = await settleUntilObserved { outputs().first?.windows.count == 4 }
    try #require(started)
    playback.press(coordinator, arbiter: nil)

    playback.move(toMs: 900, coordinator, arbiter: nil)
    #expect(playback.player?.state == .paused)
    #expect(playback.player?.positionMs == 900)

    playback.press(coordinator, arbiter: nil)
    let resumed = await queued(1_600, in: outputs()[0])
    #expect(resumed, "Play goes on from the place chosen while paused")
  }

  @Test("a first click on the bars plays from that place and counts as played audio")
  func firstClickPlays() async throws {
    var summaries: [TelemetryService.FileImportJourneySummary] = []
    let coordinator = coordinator(journey: { summaries.append($0) })
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }

    playback.move(toMs: 900, coordinator, arbiter: nil)
    #expect(playback.player?.state == .playing)
    #expect(playback.player?.positionMs == 900)
    try #require(outputs().count == 1)
    let heard = await queued(1_600, in: outputs()[0])
    #expect(heard)
    #expect(outputs()[0].windows.count == 1, "nothing from before the place is heard")

    try await choose("second.m4a", in: coordinator)
    #expect(summaries.map(\.playedAudio) == [true])
  }

  @Test("after the file finished, a click in the middle plays from there")
  func clickAfterTheEndPlays() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }
    playback.move(toMs: 900, coordinator, arbiter: nil)
    let heard = await queued(1_600, in: outputs()[0])
    try #require(heard)
    outputs()[0].playNext()
    try #require(playback.player?.state == .finished)

    playback.move(toMs: 800, coordinator, arbiter: nil)
    #expect(playback.player?.state == .playing)
    #expect(playback.player?.positionMs == 800)
    let again = await queued(3_200, in: outputs()[0])
    #expect(again)
  }

  @Test("a click at the very end plays nothing, and does not start over")
  func clickAtTheEnd() async throws {
    var summaries: [TelemetryService.FileImportJourneySummary] = []
    let coordinator = coordinator(journey: { summaries.append($0) })
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }

    playback.move(toMs: 1_000, coordinator, arbiter: nil)
    playback.move(toMs: 1_000, coordinator, arbiter: nil)
    #expect(playback.player?.state == .finished)
    #expect(playback.player?.positionMs == 1_000)
    #expect(outputs().first?.starts == 0)

    // Play afterwards is heard from the start, and is counted then.
    playback.press(coordinator, arbiter: nil)
    #expect(playback.player?.state == .playing)
    #expect(playback.player?.positionMs == 0)
    try await choose("second.m4a", in: coordinator)
    #expect(summaries.map(\.playedAudio) == [true])
  }

  @Test("a click after another file was chosen plays the new file")
  func clickPlaysTheNewFile() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let (playback, outputs) = playbackWithOutputs()
    defer { playback.release() }
    playback.press(coordinator, arbiter: nil)
    try await choose("second.m4a", in: coordinator)

    playback.move(toMs: 500, coordinator, arbiter: nil)
    try #require(outputs().count == 2)
    let heard = await settleUntilObserved { !outputs()[1].windows.isEmpty }
    try #require(heard)
    #expect(outputs()[1].windows.first?.first == 0.5)
    #expect(outputs()[0].stops > 0, "the first file is silent")
  }

  @Test("starting the run stops the sound and frees the player")
  func startingTheRunStopsAndFrees() async throws {
    let (held, release) = AsyncStream<Void>.makeStream()
    let coordinator = coordinator(transcribing: held)
    defer {
      release.finish()
      coordinator.stop()
    }
    try await choose("first.m4a", in: coordinator)
    let output = MeetingPlaybackControllerTests.FakeOutput()
    let playback = TranscribeFileCardPlayback(makeOutput: { output })
    playback.press(coordinator, arbiter: nil)

    coordinator.start()
    let running = await settleUntilObserved { coordinator.isRunning }
    try #require(running)
    playback.follow(coordinator)
    #expect(output.stops > 0)
    #expect(playback.player == nil)

    playback.press(coordinator, arbiter: nil)
    #expect(playback.player == nil, "Play during a run takes no samples")
  }

  @Test("the card itself stops the sound on another file and when it leaves the page")
  func theCardStopsAndFrees() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    var outputs: [MeetingPlaybackControllerTests.FakeOutput] = []
    let playback = TranscribeFileCardPlayback(makeOutput: {
      let output = MeetingPlaybackControllerTests.FakeOutput()
      outputs.append(output)
      return output
    })
    let card = TranscribeFileFileCard(
      size: TranscribeFilePageSize(width: 1_000, height: 800),
      file: try #require(coordinator.file), chooseFile: nil, playback: playback
    ) { EmptyView() }
    let host = NSHostingView(rootView: AnyView(card.environment(coordinator)))
    host.frame = CGRect(x: 0, y: 0, width: 1_000, height: 300)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()

    playback.press(coordinator, arbiter: nil)
    try await choose("second.m4a", in: coordinator)
    let stoppedForTheNewFile = await settleUntilObserved { playback.player == nil }
    #expect(stoppedForTheNewFile)
    #expect(outputs.first?.stops ?? 0 > 0)

    playback.press(coordinator, arbiter: nil)
    try #require(playback.player != nil)
    host.rootView = AnyView(EmptyView())
    host.layoutSubtreeIfNeeded()
    let stoppedOnLeaving = await settleUntilObserved { playback.player == nil }
    #expect(stoppedOnLeaving)
    #expect(outputs.last?.stops ?? 0 > 0)
  }

  @Test("Play is counted as played audio for that file")
  func playIsCounted() async throws {
    var summaries: [TelemetryService.FileImportJourneySummary] = []
    let coordinator = coordinator(journey: { summaries.append($0) })
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    let playback = TranscribeFileCardPlayback(makeOutput: {
      MeetingPlaybackControllerTests.FakeOutput()
    })
    playback.press(coordinator, arbiter: nil)
    playback.release()

    // Choosing another file sends what happened with the first one.
    try await choose("second.m4a", in: coordinator)
    #expect(summaries.map(\.playedAudio) == [true])
  }

  @Test("another file or leaving the page stops the sound and frees the player")
  func stopsAndFrees() async throws {
    let coordinator = coordinator()
    defer { coordinator.stop() }
    try await choose("first.m4a", in: coordinator)
    var outputs: [MeetingPlaybackControllerTests.FakeOutput] = []
    let playback = TranscribeFileCardPlayback(makeOutput: {
      let output = MeetingPlaybackControllerTests.FakeOutput()
      outputs.append(output)
      return output
    })

    playback.press(coordinator, arbiter: nil)
    weak var first = playback.player
    try await choose("second.m4a", in: coordinator)
    playback.follow(coordinator)
    #expect(outputs[0].stops > 0, "the first file is silent")
    #expect(playback.player == nil)
    let freed = await settleUntilObserved { first == nil }
    #expect(freed)

    playback.press(coordinator, arbiter: nil)
    let queued = await settleUntilObserved { !(outputs.last?.windows.isEmpty ?? true) }
    try #require(queued)
    #expect(outputs.count == 2)
    #expect(outputs[1].windows.first?.first == 0.5, "Play now plays the new file")

    // Leaving the page.
    playback.release()
    #expect(outputs[1].stops > 0)
    #expect(playback.player == nil)
  }
}
