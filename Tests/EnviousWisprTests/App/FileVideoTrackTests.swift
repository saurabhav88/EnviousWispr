import AVFoundation
import EnviousWisprAppKitTestSupport
import Testing

@testable import EnviousWisprAppKit

/// Small files with a picture (ten frames a second), a second of sound, or both.
enum FileVideoFixture {
  /// Wider than high as it is stored; a turned one is shown higher than wide.
  static func write(
    _ name: String, _ type: AVFileType = .mp4, frames: Int = 10, isTurned: Bool = false,
    pictureIsOn: Bool = true
  ) async throws -> URL {
    let folder = TestTemporaryDirectory.url.appendingPathComponent("ew-5634-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    let writer = try AVAssetWriter(outputURL: url, fileType: type)
    let sound = AVAssetWriterInput(
      mediaType: .audio,
      outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
      ])
    writer.add(sound)
    // What is marked unsafe is only touched on the queue below, once that runs.
    nonisolated(unsafe) let picture = AVAssetWriterInput(
      mediaType: .video,
      outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 128, AVVideoHeightKey: 64,
      ])
    picture.marksOutputTrackAsEnabled = pictureIsOn
    if isTurned { picture.transform = CGAffineTransform(rotationAngle: .pi / 2) }
    nonisolated(unsafe) let adaptor = AVAssetWriterInputPixelBufferAdaptor(
      assetWriterInput: picture, sourcePixelBufferAttributes: nil)
    if frames > 0 { writer.add(picture) }
    try #require(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    try #require(sound.append(try oneSecond()))
    sound.markAsFinished()
    if frames > 0 {
      var buffer: CVPixelBuffer?
      CVPixelBufferCreate(nil, 128, 64, kCVPixelFormatType_32ARGB, nil, &buffer)
      nonisolated(unsafe) let image = try #require(buffer)
      await withCheckedContinuation { written in
        nonisolated(unsafe) var frame = 0
        picture.requestMediaDataWhenReady(on: DispatchQueue(label: "ew-5634-frames")) {
          while picture.isReadyForMoreMediaData {
            let time = CMTime(value: CMTimeValue(frame), timescale: 10)
            guard frame < frames, adaptor.append(image, withPresentationTime: time) else {
              picture.markAsFinished()
              return written.resume()
            }
            frame += 1
          }
        }
      }
    }
    writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
    await writer.finishWriting()
    try #require(writer.status == .completed)
    return url
  }

  private static func oneSecond() throws -> CMSampleBuffer {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100))
    pcm.frameLength = 44_100
    var timing = CMSampleTimingInfo(
      duration: CMTime(value: 1, timescale: 44_100), presentationTimeStamp: .zero,
      decodeTimeStamp: .invalid)
    var made: CMSampleBuffer?
    CMSampleBufferCreate(
      allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
      formatDescription: format.formatDescription, sampleCount: 44_100, sampleTimingEntryCount: 1,
      sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
      sampleBufferOut: &made)
    let sample = try #require(made)
    CMSampleBufferSetDataBufferFromAudioBufferList(
      sample, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
      bufferList: pcm.audioBufferList)
    return sample
  }
}

/// #5634: when these fail, a voice memo shows a black box, or a video shows no picture.
@Suite("Which files have a picture (#5634)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct FileVideoTrackTests {
  private func hasPicture(_ url: URL) async -> Bool {
    await FileVideoTrack.usable(in: AVURLAsset(url: url)) != nil
  }

  @Test("a video has a picture, also one that is turned")
  func videos() async throws {
    #expect(await hasPicture(try await FileVideoFixture.write("call.mp4")))
    #expect(await hasPicture(try await FileVideoFixture.write("phone.mp4", isTurned: true)))
  }

  @Test("sound alone, one still frame, a picture that is switched off and no file have none")
  func noPicture() async throws {
    #expect(
      await hasPicture(try await FileVideoFixture.write("memo.m4a", .m4a, frames: 0)) == false)
    #expect(await hasPicture(try await FileVideoFixture.write("cover.mp4", frames: 1)) == false)
    #expect(
      await hasPicture(try await FileVideoFixture.write("off.mp4", pictureIsOn: false)) == false)
    #expect(
      await hasPicture(TestTemporaryDirectory.url.appendingPathComponent("gone.mp4")) == false)
  }
}
