import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation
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

  private func coordinator() -> FileImportCoordinator {
    FileImportCoordinator(
      decode: { url in
        AudioFileDecoder.Decoded(
          samples: Self.samples(url.lastPathComponent == "first.m4a" ? 0.25 : 0.5),
          seconds: 1, byteCount: 1_000, codec: "AAC", sampleRate: 16_000, channelCount: 1)
      },
      readStill: { _ in nil },
      transcribe: { _, _, _, _ in
        ASRResult(
          text: "One.", language: "en", duration: 1, processingTime: 1, backendType: .parakeet)
      },
      speakerLabeler: { _, _ in .labeled(count: 1, segments: []) },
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
