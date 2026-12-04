#if DEBUG
  @preconcurrency import AVFoundation
  import AudioToolbox
  import Darwin
  import EnviousWisprAudio
  import EnviousWisprCore
  import Foundation
  import os

  /// File inputs for the Debug-only meeting import. Reading and audio conversion run
  /// outside the main actor. The caller owns the private staging directory.
  struct DevControlMeetingFixture: Sendable, Equatable {
    enum InputError: Error {
      case arguments
      case audio
      case transcript
      case storage
      case busy
      case engine
    }

    let audioURL: URL
    let transcriptURL: URL?
    let title: String?

    init(_ arguments: [String: Any]) throws {
      guard Set(arguments.keys).isSubset(of: ["audio", "transcript", "title"]),
        let audio = Self.absoluteFile(arguments["audio"])
      else { throw InputError.arguments }
      audioURL = audio
      if let path = arguments["transcript"] {
        guard let transcript = Self.absoluteFile(path) else { throw InputError.arguments }
        transcriptURL = transcript
      } else {
        transcriptURL = nil
      }
      if let value = arguments["title"] {
        guard let title = value as? String else { throw InputError.arguments }
        self.title = title
      } else {
        title = nil
      }
    }

    private static func absoluteFile(_ value: Any?) -> URL? {
      guard let path = value as? String, path.hasPrefix("/") else { return nil }
      return URL(fileURLWithPath: path).standardizedFileURL
    }

    private struct FixtureTurn: Decodable {
      let speaker: String
      let startMs: Int
      let endMs: Int
      let text: String
    }

    /// A supplied transcript has exactly the turns in the input, including overlaps
    /// across speakers. Ranges are UTF-16 offsets into the History row's raw text.
    func composition(durationMs: Int) throws -> MeetingComposition? {
      guard let transcriptURL else { return nil }
      let input: [FixtureTurn]
      do {
        guard try transcriptURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { throw InputError.transcript }
        input = try JSONDecoder().decode([FixtureTurn].self, from: Data(contentsOf: transcriptURL))
      } catch {
        throw InputError.transcript
      }
      guard !input.isEmpty else { throw InputError.transcript }
      var text = ""
      var turns: [Turn] = []
      var speakers: [String: String] = [:]
      var names: [String: String] = [:]
      var offset = 0
      var previousStart = 0
      for entry in input {
        guard entry.startMs >= previousStart, entry.endMs > entry.startMs,
          entry.endMs <= durationMs,
          !entry.speaker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw InputError.transcript }
        previousStart = entry.startMs
        let speakerID = speakers[entry.speaker] ?? "mic:fixture-\(speakers.count)"
        speakers[entry.speaker] = speakerID
        names[speakerID] = entry.speaker
        if !text.isEmpty {
          text += "\n"
          offset += 1
        }
        let length = entry.text.utf16.count
        let range = offset..<(offset + length)
        turns.append(
          Turn(
            id: "fixture-\(range.lowerBound)-\(range.upperBound)", speakerId: speakerID,
            startMs: entry.startMs, endMs: entry.endMs, originalTextRange: range,
            granularity: .segment))
        text += entry.text
        offset += length
      }
      return MeetingComposition(
        text: text, turns: turns, speakerNames: names, echoTurnIDs: [], speakerCount: names.count)
    }

    /// Stream the supplied WAV through Core Audio's converter and the recorder's own
    /// segment writer. Waiting for each batch keeps the handoff below its drop limit.
    func writeAudio(meetingID: UUID, folder: URL) async throws -> [MeetingSegmentInfo] {
      guard audioURL.pathExtension.lowercased() == "wav",
        (try? audioURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
      else { throw InputError.audio }
      var audio: ExtAudioFileRef?
      guard ExtAudioFileOpenURL(audioURL as CFURL, &audio) == noErr, let audio else {
        throw InputError.audio
      }
      defer { ExtAudioFileDispose(audio) }
      let sampleRate = MeetingAudioFormat.sampleRate
      var format = AudioStreamBasicDescription(
        mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
        mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
      guard ExtAudioFileSetProperty(
        audio, kExtAudioFileProperty_ClientDataFormat,
        UInt32(MemoryLayout.size(ofValue: format)), &format) == noErr
      else { throw InputError.audio }

      let anchor = mach_absolute_time()
      let writtenSegments = OSAllocatedUnfairLock(initialState: [MeetingSegmentInfo]())
      let writer = MeetingTrackWriter(
        configuration: .init(
          meetingID: meetingID, track: .microphone, folder: folder, anchorHostTime: anchor),
        onSegmentFinalized: { segment in writtenSegments.withLock { $0.append(segment) } },
        onFailure: { _ in })
      var buffer = [Float](repeating: 0, count: 8_192)
      var framesWritten = 0
      do {
        while true {
          try Task.checkCancellation()
          let frames = try buffer.withUnsafeMutableBufferPointer { data -> Int in
            var frameCount = UInt32(data.count)
            var list = AudioBufferList(
              mNumberBuffers: 1,
              mBuffers: AudioBuffer(
                mNumberChannels: 1, mDataByteSize: frameCount * 4,
                mData: UnsafeMutableRawPointer(data.baseAddress)))
            guard ExtAudioFileRead(audio, &frameCount, &list) == noErr else {
              throw InputError.audio
            }
            if frameCount > 0 {
              let time = AVAudioTime.hostTime(forSeconds: Double(framesWritten) / sampleRate)
              let samples = UnsafeBufferPointer(start: data.baseAddress, count: Int(frameCount))
              writer.append(samples, cleaned: nil, hostTime: anchor + time)
            }
            return Int(frameCount)
          }
          if frames == 0 { break }
          framesWritten += frames
          await writer.waitUntilWritten()
        }
      } catch {
        await writer.finish()
        throw error
      }
      let finished = await writer.finish()
      try Task.checkCancellation()
      guard framesWritten > 0 else { throw InputError.audio }
      let segments = writtenSegments.withLock { $0 }
      guard finished == .finalized,
        segments.reduce(0, { $0 + $1.frameCount }) == framesWritten
      else { throw InputError.storage }
      return segments
    }
  }
#endif
