import Foundation

/// The durable receipt of one transcript commit (#3973 C2, plan §3 item 5):
/// `transcript-replacement.json` beside `meeting.json`, outside the disposable `work/` folder.
///
/// It is written before the ready barrier and holds the new History row, so a crash, quit or
/// failed History write after the barrier still publishes exactly the committed transcript;
/// before the barrier nothing was committed and the receipt is dropped. It also holds the
/// previous generation's row and History facts, so the transcript shown before a Transcribe
/// again keeps its own probable-echo lines and speaker outcomes until the new one is
/// published. Delete audio keeps it; deleting the meeting removes it with the folder.
public struct MeetingTranscriptReplacement: Sendable, Codable {
  /// Private to this receipt. A build that reads another format leaves the file alone.
  public static let currentFormatVersion = 1

  /// One committed transcript generation's History facts.
  public struct Facts: Sendable, Equatable, Codable {
    public let generation: UUID
    public let echoTurnIDs: [String]
    public let speakerOutcomes: [MeetingTrackKind: MeetingSpeakerOutcome]

    public init(
      generation: UUID, echoTurnIDs: [String],
      speakerOutcomes: [MeetingTrackKind: MeetingSpeakerOutcome]
    ) {
      self.generation = generation
      self.echoTurnIDs = echoTurnIDs
      self.speakerOutcomes = speakerOutcomes
    }
  }

  public let formatVersion: Int
  public let meetingID: UUID
  /// The generation shown before this commit, and its History row; nil for a first transcript.
  public let previous: Facts?
  public let previousRow: Transcript?
  /// The generation this commit makes current, and the History row it publishes.
  public let candidate: Facts
  public let candidateRow: Transcript
  /// Optional subtitle timing sidecar paired with `candidateRow` (#5044); `nil` on legacy
  /// receipts or runs that produced no timing sidecar.
  public let candidateTimingSidecar: TranscriptTimingSidecar?
  /// True when the commit receipt omitted `candidateTimingSidecar` (for example after a low-disk
  /// text-only fallback) so launch replay must preserve any matching timing file already saved
  /// on disk for `candidate.generation` instead of treating `nil` as "no timing exists" (#5044).
  public let candidateTimingOmitted: Bool
  /// Previous committed generation's unsettled subtitle timing sidecar preserved across a retry's
  /// commit receipt overwrite until the replacement commits (#5044).
  public let previousTimingSidecar: TranscriptTimingSidecar?

  private enum CodingKeys: String, CodingKey {
    case formatVersion
    case meetingID
    case previous
    case previousRow
    case candidate
    case candidateRow
    case candidateTimingSidecar
    case candidateTimingOmitted
    case previousTimingSidecar
  }

  public init(
    meetingID: UUID, previous: Facts?, previousRow: Transcript?, candidate: Facts,
    candidateRow: Transcript, candidateTimingSidecar: TranscriptTimingSidecar? = nil,
    candidateTimingOmitted: Bool = false,
    previousTimingSidecar: TranscriptTimingSidecar? = nil
  ) {
    self.formatVersion = Self.currentFormatVersion
    self.meetingID = meetingID
    self.previous = previous
    self.previousRow = previousRow
    self.candidate = candidate
    self.candidateRow = candidateRow
    self.candidateTimingSidecar = candidateTimingSidecar
    self.candidateTimingOmitted = candidateTimingOmitted
    self.previousTimingSidecar = previousTimingSidecar
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.formatVersion = try container.decode(Int.self, forKey: .formatVersion)
    self.meetingID = try container.decode(UUID.self, forKey: .meetingID)
    self.previous = try container.decodeIfPresent(Facts.self, forKey: .previous)
    self.previousRow = try container.decodeIfPresent(Transcript.self, forKey: .previousRow)
    self.candidate = try container.decode(Facts.self, forKey: .candidate)
    self.candidateRow = try container.decode(Transcript.self, forKey: .candidateRow)
    let candidateTiming = TranscriptTimingSidecar.decodeOptionalLossy(
      from: container, forKey: .candidateTimingSidecar)
    let previousTiming = TranscriptTimingSidecar.decodeOptionalLossy(
      from: container, forKey: .previousTimingSidecar)
    self.candidateTimingSidecar = candidateTiming.sidecar
    let decodedOmitted =
      (try? container.decodeIfPresent(Bool.self, forKey: .candidateTimingOmitted)) ?? false
    self.candidateTimingOmitted = decodedOmitted || candidateTiming.decodeFailed
    self.previousTimingSidecar = previousTiming.sidecar
  }
}

/// Optional subtitle timing payload written beside `transcript-replacement.json` so low-disk
/// recovery can reclaim timing bytes without jeopardizing the commit receipt (#5044).
public struct MeetingTranscriptReplacementTiming: Sendable, Codable {
  public static let currentFormatVersion = 1

  public let formatVersion: Int
  public let meetingID: UUID
  public let candidateGeneration: UUID
  public let candidateTimingSidecar: TranscriptTimingSidecar?
  public let previousGeneration: UUID?
  public let previousTimingSidecar: TranscriptTimingSidecar?

  private enum CodingKeys: String, CodingKey {
    case formatVersion
    case meetingID
    case candidateGeneration
    case candidateTimingSidecar
    case previousGeneration
    case previousTimingSidecar
  }

  public init(
    meetingID: UUID,
    candidateGeneration: UUID,
    candidateTimingSidecar: TranscriptTimingSidecar? = nil,
    previousGeneration: UUID? = nil,
    previousTimingSidecar: TranscriptTimingSidecar? = nil
  ) {
    self.formatVersion = Self.currentFormatVersion
    self.meetingID = meetingID
    self.candidateGeneration = candidateGeneration
    self.candidateTimingSidecar = candidateTimingSidecar
    self.previousGeneration = previousGeneration
    self.previousTimingSidecar = previousTimingSidecar
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.formatVersion = try container.decode(Int.self, forKey: .formatVersion)
    self.meetingID = try container.decode(UUID.self, forKey: .meetingID)
    self.candidateGeneration = try container.decode(UUID.self, forKey: .candidateGeneration)
    self.candidateTimingSidecar = TranscriptTimingSidecar.decodeOptionalLossy(
      from: container, forKey: .candidateTimingSidecar
    ).sidecar
    self.previousGeneration = try container.decodeIfPresent(UUID.self, forKey: .previousGeneration)
    self.previousTimingSidecar = TranscriptTimingSidecar.decodeOptionalLossy(
      from: container, forKey: .previousTimingSidecar
    ).sidecar
  }

  /// Returns the sidecar carried for `generation` (candidate or previous) (#5044).
  public func timing(forGeneration generation: UUID) -> TranscriptTimingSidecar? {
    if candidateGeneration == generation { return candidateTimingSidecar }
    if previousGeneration == generation { return previousTimingSidecar }
    return nil
  }
}

private extension TranscriptTimingSidecar {
  static func decodeOptionalLossy<K: CodingKey>(
    from container: KeyedDecodingContainer<K>, forKey key: K
  ) -> (sidecar: TranscriptTimingSidecar?, decodeFailed: Bool) {
    guard container.contains(key) else { return (nil, false) }
    if (try? container.decodeNil(forKey: key)) == true {
      return (nil, false)
    }
    do {
      return (try container.decode(TranscriptTimingSidecar.self, forKey: key), false)
    } catch {
      return (nil, true)
    }
  }
}
