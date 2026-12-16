import Foundation
import Testing

@testable import EnviousWisprCore

/// #3972 R3: when these fail, a meeting is lost or rewritten wrongly after a crash or an upgrade.
@Suite("MeetingRecord", .tags(.productOutcome))
struct MeetingRecordTests {

  @Test("round-trips through JSON with tracks as object keys")
  func roundTrip() throws {
    var record = MeetingRecord(
      engine: .parakeet, trackStatus: [.microphone: .captured, .callSound: .denied])
    record.segments[.microphone] = [
      MeetingSegmentInfo(index: 1, fileName: "mic-00001.caf", startMs: 0, frameCount: 960_000)
    ]
    record.gaps[.microphone] = [60_000...61_500]
    let data = try JSONEncoder().encode(record)
    let json = try #require(String(data: data, encoding: .utf8))
    #expect(json.contains("\"microphone\""))
    let decoded = try JSONDecoder().decode(MeetingRecord.self, from: data)
    #expect(decoded == record)
    #expect(decoded.recordedDurationMs == 60_000)
  }

  /// #4105: the transcript language a meeting was started with survives a save and reload; a
  /// record written before the field reads as Auto.
  @Test("the transcript language round-trips, and an older record without it reads as Auto")
  func transcriptLanguage() throws {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    #expect(record.transcriptLanguageMode == .auto)
    record.transcriptLanguageMode = .locked("de")
    let data = try JSONEncoder().encode(record)
    let decoded = try JSONDecoder().decode(MeetingRecord.self, from: data)
    #expect(decoded.transcriptLanguage == "de")
    #expect(decoded.transcriptLanguageMode == .locked("de"))
    #expect(decoded.formatVersion == 5, "no format bump")

    var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    object.removeValue(forKey: "transcriptLanguage")
    let older = try JSONDecoder().decode(
      MeetingRecord.self, from: try JSONSerialization.data(withJSONObject: object))
    #expect(older.transcriptLanguage == nil)
    #expect(older.transcriptLanguageMode == .auto)

    record.transcriptLanguageMode = .auto
    #expect(record.transcriptLanguage == nil)
    record.transcriptLanguageMode = .locked("")
    #expect(record.transcriptLanguage == nil, "an empty lock is Auto")
  }

  /// #3973 C2 (plan G5): a format 2 record (no attempt fields) still decodes; a ready one counts
  /// as having committed the legacy generation, so its History row stays paired with its facts,
  /// and starting an attempt pins that generation before the record leaves ready, raising the
  /// format so an older build never resumes the attempt.
  @Test("a format 2 record decodes; a new attempt pins its legacy transcript and raises the format")
  func attemptsOverAFormatTwoRecord() throws {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.transcriptLanguageMode = .locked("de")
    record.state = .ready
    var object = try #require(
      try JSONSerialization.jsonObject(with: try JSONEncoder().encode(record)) as? [String: Any])
    object["formatVersion"] = 2
    for key in [
      "pendingAttempt", "resolvedAttempt", "committedTranscriptAttemptID",
      "requestedTranscriptEngine", "transcriptEngineUsed", "transcriptEngineFallbackReason",
    ] {
      object.removeValue(forKey: key)
    }
    var legacy = try JSONDecoder().decode(
      MeetingRecord.self, from: try JSONSerialization.data(withJSONObject: object))
    #expect(legacy.formatVersion == 2)
    #expect(legacy.pendingAttempt == nil)
    #expect(legacy.committedTranscriptGeneration == MeetingRecord.legacyTranscriptAttemptID)

    let start = legacy.attemptFromStartValues()
    #expect(start.requestedEngine == .parakeet)
    #expect(start.languageIntent == "de", "the saved Start language, never Settings")
    #expect(start.requestedEffectiveLanguage == "de")

    let again = MeetingAttemptConfiguration(requestedEngine: .parakeet, language: .auto)
    legacy.beginAttempt(again)
    legacy.state = .queued
    #expect(legacy.formatVersion == MeetingRecord.attemptFormatVersion)
    #expect(legacy.pendingAttempt == again)
    #expect(
      legacy.committedTranscriptGeneration == MeetingRecord.legacyTranscriptAttemptID,
      "the shown transcript stays the legacy one while the attempt runs")

    let resolved = MeetingResolvedAttempt(
      attemptID: again.attemptID, requestedEngine: .parakeet, resolvedEngine: .parakeet,
      effectiveLanguage: nil, modelIdentity: "ultra:r1", fallbackReason: nil)
    legacy.state = .ready
    legacy.commitAttempt(resolved)
    #expect(legacy.committedTranscriptGeneration == again.attemptID)
    #expect(legacy.transcriptEngineUsed == .parakeet)
    #expect(legacy.pendingAttempt == nil)
    let reloaded = try JSONDecoder().decode(
      MeetingRecord.self, from: try JSONEncoder().encode(legacy))
    #expect(reloaded == legacy)

    // A record that never committed has no generation, whatever state it is in.
    var fresh = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    fresh.state = .failed
    #expect(fresh.committedTranscriptGeneration == nil)
  }

  @Test("segment names carry track, index and start, and parse back; malformed names are rejected")
  func namingRoundTrip() {
    let name = MeetingSegmentNaming.fileName(
      track: .callSound, index: 12, startMs: 720_500, partial: true)
    #expect(name == "system-00012-s000720500.caf.partial")
    #expect(
      MeetingSegmentNaming.parse(name)
        == .init(track: .callSound, variant: .raw, index: 12, startMs: 720_500, partial: true))
    let big = MeetingSegmentNaming.fileName(
      track: .microphone, index: 123_456, startMs: 0, partial: false)
    #expect(MeetingSegmentNaming.parse(big)?.index == 123_456)
    // Past 2^31 ms (about 25 days) a 32-bit format would wrap negative; names must not.
    let long = MeetingSegmentNaming.fileName(
      track: .microphone, index: 1, startMs: 2_147_483_648, partial: false)
    #expect(long == "mic-00001-s2147483648.caf")
    #expect(MeetingSegmentNaming.parse(long)?.startMs == 2_147_483_648)
    for bad in [
      "mic-00001.caf", "mic-00000-s000000000.caf", "mic-00001-s-00000001.caf",
      "voice-00001-s000000000.caf", "mic-00001-s000000000.wav",
    ] {
      #expect(MeetingSegmentNaming.parse(bad) == nil, "\(bad)")
    }
  }

  @Test("a record from a newer format still yields its header")
  func headerOfNewerFormat() throws {
    let json = """
      {"formatVersion": 9, "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
       "createdAt": "2027-01-01T10:00:00Z", "unknown": {"a": 1}}
      """
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let header = try decoder.decode(MeetingRecord.Header.self, from: Data(json.utf8))
    #expect(header.formatVersion == 9)
    #expect((try? decoder.decode(MeetingRecord.self, from: Data(json.utf8))) == nil)
  }

  @Test("#3973 C3: a Whisper attempt raises the record to format 4; a fallback commit keeps what ran and why")
  func whisperAttemptIsFormatFour() throws {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    var old = try #require(
      try JSONSerialization.jsonObject(with: try JSONEncoder().encode(record)) as? [String: Any])
    old["formatVersion"] = 3
    record = try JSONDecoder().decode(
      MeetingRecord.self, from: try JSONSerialization.data(withJSONObject: old))
    record.beginAttempt(MeetingAttemptConfiguration(requestedEngine: .parakeet, language: .auto))
    #expect(record.formatVersion == 3, "a Parakeet attempt needs no Whisper value")
    let whisper = MeetingAttemptConfiguration(requestedEngine: .whisper, language: .auto)
    record.beginAttempt(whisper)
    #expect(record.formatVersion == MeetingRecord.whisperFormatVersion)

    record.state = .ready
    record.commitAttempt(
      MeetingResolvedAttempt(
        attemptID: whisper.attemptID, requestedEngine: .whisper, resolvedEngine: .parakeet,
        effectiveLanguage: nil, modelIdentity: "ultra:r1", fallbackReason: .notDownloaded))
    let reloaded = try JSONDecoder().decode(
      MeetingRecord.self, from: try JSONEncoder().encode(record))
    #expect(reloaded.requestedTranscriptEngine == .whisper)
    #expect(reloaded.transcriptEngineUsed == .parakeet)
    #expect(reloaded.transcriptEngineFallbackReason == .notDownloaded)
  }

  // MARK: - #5414: format 6

  /// A record finished by `resolved` for a request of `requested`, reloaded from its JSON.
  private static func finished(
    requested: MeetingEngineChoice, resolved: MeetingEngineChoice,
    reason: MeetingTranscriptFallbackReason?, language: String? = nil
  ) throws -> MeetingRecord {
    var record = MeetingRecord(engine: requested, trackStatus: [.microphone: .captured])
    let attempt = MeetingAttemptConfiguration(
      requestedEngine: requested, languageIntent: language, requestedEffectiveLanguage: nil)
    record.beginAttempt(attempt)
    record.state = .ready
    record.commitAttempt(
      MeetingResolvedAttempt(
        attemptID: attempt.attemptID, requestedEngine: requested, resolvedEngine: resolved,
        effectiveLanguage: language, modelIdentity: "m", fallbackReason: reason))
    return try JSONDecoder().decode(MeetingRecord.self, from: try JSONEncoder().encode(record))
  }

  @Test(
    "#5414: a new meeting is format 6 only when it holds a Cohere value",
    arguments: [
      (MeetingEngineChoice.parakeet, 5), (.whisper, 5), (.cohereLarge, 6), (.cohereSmall, 6),
    ])
  func newRecordFormat(engine: MeetingEngineChoice, version: Int) {
    var record = MeetingRecord(engine: engine, trackStatus: [.microphone: .captured])
    #expect(record.formatVersion == version)
    record.beginAttempt(record.attemptFromStartValues())
    #expect(record.formatVersion == version, "its own Start attempt needs nothing newer")
    #expect(record.isWritableByThisBuild)
  }

  @Test(
    "#5414: a finished transcript is format 6 when the model asked for, the model used or the reason needs it",
    arguments: [
      (MeetingEngineChoice.parakeet, MeetingEngineChoice.cohereSmall,
        MeetingTranscriptFallbackReason.notDownloaded, 6),
      (.cohereLarge, .parakeet, .notDownloaded, 6),
      (.whisper, .parakeet, .languageNotSupported, 6),
      (.parakeet, .whisper, .notDownloaded, 5),
    ])
  func finishedFormat(
    requested: MeetingEngineChoice, resolved: MeetingEngineChoice,
    reason: MeetingTranscriptFallbackReason, version: Int
  ) throws {
    let record = try Self.finished(
      requested: requested, resolved: resolved, reason: reason, language: "ja")
    #expect(record.formatVersion == version)
    #expect(record.isWritableByThisBuild)
    #expect(record.transcriptEngineUsed == resolved)
  }

  @Test("#5414: the resolution raises the format before the transcript commits, and changes nothing else")
  func resolutionRaisesTheFormat() {
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    record.beginAttempt(record.attemptFromStartValues())
    let before = record
    record.noteResolution(requested: .parakeet, resolved: .parakeet, reason: nil)
    record.noteResolution(requested: .parakeet, resolved: .whisper, reason: .notDownloaded)
    #expect(record == before, "values an older app knows change nothing")
    record.noteResolution(requested: .parakeet, resolved: .cohereLarge, reason: .notDownloaded)
    #expect(record.formatVersion == 6)
    #expect(record.pendingAttempt == before.pendingAttempt)
    #expect(record.transcriptEngineUsed == nil)
  }

  /// The version 5 app's own value sets, written out: a case added later without a format rule
  /// would let that app read a meeting it cannot decode.
  @Test("#5414: every engine and reason the format 5 app does not know needs format 6")
  func everyNewValueNeedsANewFormat() {
    let knownEngines: Set<String> = ["parakeet", "whisper"]
    for engine in MeetingEngineChoice.allCases {
      #expect(
        (MeetingRecord.formatVersion(for: engine) <= 5) == knownEngines.contains(engine.rawValue),
        "\(engine)")
    }
    let knownReasons: Set<String> = ["notDownloaded", "deliveryDisabled", "modelUnavailable"]
    for reason in MeetingTranscriptFallbackReason.allCases {
      #expect(
        (MeetingRecord.formatVersion(for: reason) <= 5) == knownReasons.contains(reason.rawValue),
        "\(reason)")
    }
  }

  @Test("#5414: the language the chosen model does not know is kept only for that reason")
  func fallbackLanguage() throws {
    var record = try Self.finished(
      requested: .parakeet, resolved: .whisper, reason: .languageNotSupported, language: "ja")
    #expect(record.transcriptEngineFallbackLanguage == "ja")
    let again = MeetingAttemptConfiguration(requestedEngine: .whisper, language: .locked("ja"))
    record.beginAttempt(again)
    #expect(record.transcriptEngineFallbackLanguage == "ja", "the shown transcript's note stays")
    record.commitAttempt(
      MeetingResolvedAttempt(
        attemptID: again.attemptID, requestedEngine: .whisper, resolvedEngine: .whisper,
        effectiveLanguage: "ja", modelIdentity: "m", fallbackReason: nil))
    #expect(record.transcriptEngineFallbackLanguage == nil)
    #expect(
      try Self.finished(
        requested: .whisper, resolved: .parakeet, reason: .notDownloaded, language: "de"
      ).transcriptEngineFallbackLanguage == nil)
  }
}
