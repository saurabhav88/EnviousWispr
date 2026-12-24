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
      case facts
    }

    let audioURL: URL
    let transcriptURL: URL?
    let title: String?
    let factsURL: URL?

    init(_ arguments: [String: Any]) throws {
      guard Set(arguments.keys).isSubset(of: ["audio", "transcript", "title", "facts"]),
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
      if let path = arguments["facts"] {
        guard let facts = Self.absoluteFile(path) else { throw InputError.arguments }
        factsURL = facts
      } else {
        factsURL = nil
      }
    }

    /// Calendar and call facts from the facts file, so evidence can be tested without a real
    /// calendar. A misspelled key is refused, never skipped.
    struct Facts: Sendable {
      struct Calendar: Sendable {
        let title: String
        let rivalEvents: Int?
        let isCanceled: Bool?
      }

      let calendar: Calendar?
      let attendees: [AttendeeFact]
      let callParties: [CallPartyFact]

      /// The event spans the recording.
      func meetingFacts(for record: MeetingRecord, capturedAt: Date) -> [MeetingFact] {
        let eventKit = MeetingFact.eventKitSource
        var facts: [MeetingFact] = []
        if let calendar {
          let event = CalendarEventFact(
            title: calendar.title, start: record.createdAt,
            end: record.endedAt ?? record.createdAt, rivalEvents: calendar.rivalEvents,
            isCanceled: calendar.isCanceled)
          facts.append(event.fact(source: eventKit, capturedAt: capturedAt))
        }
        facts += attendees.map { $0.fact(source: eventKit, capturedAt: capturedAt) }
        facts += callParties.map {
          $0.fact(source: MeetingFact.googleVoicePageSource, capturedAt: capturedAt)
        }
        return facts
      }
    }

    /// `{"calendar": {"title", "rivalEvents"?, "isCanceled"?}, "attendees": [{"name"?, "email"?,
    /// "role"?, "status"?, "isSelf"?, "isOrganizer"?}], "callParties": [{"name"?, "number"?}]}`.
    /// Nil: no facts file was given.
    func facts() throws -> Facts? {
      guard let factsURL else { return nil }
      guard (try? factsURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
        let data = try? Data(contentsOf: factsURL),
        let root = try? JSONSerialization.jsonObject(with: data)
      else { throw InputError.facts }
      let file = try Self.object(root, keys: ["calendar", "attendees", "callParties"])

      var calendar: Facts.Calendar?
      if let value = file["calendar"] {
        let event = try Self.object(value, keys: ["title", "rivalEvents", "isCanceled"])
        guard let title: String = try Self.value(event, "title") else { throw InputError.facts }
        var rivals: Int?
        if let raw = event["rivalEvents"] {
          guard let count = DevControlSettings.Codec.exactInteger(raw, Int.self), count >= 0
          else { throw InputError.facts }
          rivals = count
        }
        calendar = Facts.Calendar(
          title: title, rivalEvents: rivals, isCanceled: try Self.flag(event, "isCanceled"))
      }

      let attendees = try Self.list(file["attendees"]).map { value -> AttendeeFact in
        let person = try Self.object(
          value, keys: ["name", "email", "role", "status", "isSelf", "isOrganizer"])
        let name: String? = try Self.value(person, "name")
        let email: String? = try Self.value(person, "email")
        let roleName: String = try Self.value(person, "role") ?? "required"
        let statusName: String = try Self.value(person, "status") ?? "accepted"
        guard name != nil || email != nil,
          let role = AttendeeFact.Role(rawValue: roleName),
          let status = AttendeeFact.Status(rawValue: statusName)
        else { throw InputError.facts }
        return AttendeeFact(
          name: name, email: email, role: role, status: status,
          isSelf: try Self.flag(person, "isSelf") ?? false,
          isOrganizer: try Self.flag(person, "isOrganizer") ?? false)
      }

      let parties = try Self.list(file["callParties"]).map { value -> CallPartyFact in
        let party = try Self.object(value, keys: ["name", "number"])
        guard
          let fact = CallPartyFact(
            name: try Self.value(party, "name"), number: try Self.value(party, "number"))
        else { throw InputError.facts }
        return fact
      }

      guard calendar != nil || !attendees.isEmpty || !parties.isEmpty else {
        throw InputError.facts
      }
      return Facts(calendar: calendar, attendees: attendees, callParties: parties)
    }

    private static func object(_ value: Any, keys: Set<String>) throws -> [String: Any] {
      guard let object = value as? [String: Any], Set(object.keys).isSubset(of: keys) else {
        throw InputError.facts
      }
      return object
    }

    private static func list(_ value: Any?) throws -> [Any] {
      guard let value else { return [] }
      guard let list = value as? [Any] else { throw InputError.facts }
      return list
    }

    private static func value<T>(_ object: [String: Any], _ key: String) throws -> T? {
      guard let raw = object[key] else { return nil }
      guard let value = raw as? T else { throw InputError.facts }
      return value
    }

    private static func flag(_ object: [String: Any], _ key: String) throws -> Bool? {
      guard let raw = object[key] else { return nil }
      guard let value = DevControlSettings.Codec.bool(raw) else { throw InputError.facts }
      return value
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
