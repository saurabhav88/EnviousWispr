import AVFoundation
import EnviousWisprAppKitTestSupport
import Testing

@testable import EnviousWisprAppKit

/// #5613: what Set up shows and plays before anything runs.
///
/// **When this fails, the page draws the wrong sound for a file, shows no picture for a video,
/// or Play plays another part of the recording than the slider says.**
@Suite("The chosen file's preview", .tags(.productOutcome), .timeLimit(.minutes(1)))
@MainActor
struct FilePreviewTests {
  @Test("the bars follow the loudness along the file")
  func bars() async {
    let quiet = [Float](repeating: 0.01, count: 60_000)
    let loud = [Float](repeating: 0.5, count: 60_000)
    let levels = await FilePreview.levels(of: quiet + loud)
    #expect(levels.count == FilePreview.barCount)
    #expect(levels.allSatisfy { (0...1).contains($0) })
    #expect((levels.prefix(60).max() ?? 1) < (levels.suffix(60).min() ?? 0))
    #expect(await FilePreview.levels(of: []).isEmpty)
    #expect(await FilePreview.levels(of: [0.1, 0.2]).count == 2, "a tiny file has no empty bars")
  }

  @Test("a video gives a picture; a file that is not a video gives none")
  func stills() async throws {
    let folder = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let video = folder.appendingPathComponent("talk.mov")
    try await Self.writeVideo(to: video)
    let still = try #require(await FilePreview.still(of: video))
    #expect(still.width == 64 && still.height == 64)

    let other = folder.appendingPathComponent("note.mov")
    try Data("not a video".utf8).write(to: other)
    #expect(await FilePreview.still(of: other) == nil)
  }

  /// The player reads files everywhere else; here it reads the samples in memory.
  @Test("Play reads the sound in hand from where the slider is, and stops at its end")
  func playsFromMemory() async throws {
    let samples = (0..<16_000).map { Float($0) / 16_000 }  // one second, rising
    let audio = DecodedSamplesPlaybackAudio(samples: samples)
    #expect(audio.durationMs == 1_000)
    let output = MeetingPlaybackControllerTests.FakeOutput()
    let player = MeetingPlaybackController(
      media: .transcript(audio), durationMs: audio.durationMs, output: output)
    player.seek(toMs: 500)
    player.play()
    await MeetingCoordinatorTests.eventually("two windows") { output.windows.count == 2 }
    #expect(output.windows[0] == Array(samples[8_000..<12_000]))
    #expect(output.windows[1] == Array(samples[12_000..<16_000]))
    output.playNext()
    output.playNext()
    await MeetingCoordinatorTests.eventually("the end") { player.state == .finished }
    #expect(try audio.window(startMs: 900, count: 200).suffix(1_600).allSatisfy { $0 == 0 })
  }

  private static func writeVideo(to url: URL) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
    let input = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
      ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: input, sourcePixelBufferAttributes: nil)
    writer.add(input)
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32ARGB, nil, &buffer)
    try #require(adaptor.append(try #require(buffer), withPresentationTime: .zero))
    input.markAsFinished()
    writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
    await writer.finishWriting()
    try #require(writer.status == .completed)
  }
}
