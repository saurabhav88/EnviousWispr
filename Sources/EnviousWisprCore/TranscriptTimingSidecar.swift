import Foundation

/// Versioned timing sidecar stored next to History transcripts (`transcripts/.timings/<rowID>.json`)
/// so SRT and WebVTT subtitle export keeps word/segment alignment without inflating row JSONs (#5044).
public struct TranscriptTimingSidecar: Sendable, Equatable, Codable {
  public static let currentVersion = 1
  /// Maximum 2-digit hour subtitle timestamp (`99:59:59.999`) supported by SRT/WebVTT (#5044).
  public static let maxSupportedTimestampMs = 359_999_999

  public enum Provenance: String, Sendable, Equatable, Codable {
    /// Timed directly from an ASR word token.
    case word
    /// Timed from a coarser ASR segment (for example Whisper).
    case segment
    /// Derived timing (such as interpolated untimed words or piece fallback in EnviousMeet).
    case estimated
  }

  public struct Span: Sendable, Equatable, Codable {
    public let utf16Start: Int
    public let utf16End: Int
    public let startMs: Int
    public let endMs: Int
    public let provenance: Provenance
    /// Optional track identifier (`0` single/mic, `1` call-sound) so track-specific pause
    /// clamping never crosses meeting tracks.
    public let trackID: UInt8?
    /// True when `endMs` was stretched up to the next token onset (e.g. Parakeet TDT word
    /// timings) rather than measured as independent speech duration (#5044).
    public let endEstimatedFromNextOnset: Bool?
    /// Onset timestamp (ms) of the final subword whose `endMs` was estimated from the next onset
    /// (#5044).
    public let estimatedEndAnchorStartMs: Int?

    public init(
      utf16Start: Int, utf16End: Int, startMs: Int, endMs: Int, provenance: Provenance,
      trackID: UInt8? = nil, endEstimatedFromNextOnset: Bool? = nil,
      estimatedEndAnchorStartMs: Int? = nil
    ) {
      self.utf16Start = utf16Start
      self.utf16End = utf16End
      self.startMs = startMs
      self.endMs = endMs
      self.provenance = provenance
      self.trackID = trackID
      self.endEstimatedFromNextOnset = endEstimatedFromNextOnset
      self.estimatedEndAnchorStartMs = estimatedEndAnchorStartMs
    }
  }

  /// Exact millisecond bounds recorded for an EnviousMeet `[Could not transcribe ...]` gap
  /// marker so subtitle export never guesses boundaries from the clock-rounded display string.
  public struct Gap: Sendable, Equatable, Codable {
    public let utf16Start: Int
    public let utf16End: Int
    public let startMs: Int
    public let endMs: Int?

    public init(utf16Start: Int, utf16End: Int, startMs: Int, endMs: Int?) {
      self.utf16Start = utf16Start
      self.utf16End = utf16End
      self.startMs = startMs
      self.endMs = endMs
    }
  }

  public let version: Int
  /// Attempt identity binding this timing sidecar to a specific transcription attempt
  /// (`Transcript.importAttemptID ?? Transcript.meetingTranscriptAttemptID`).
  public let attemptID: UUID?
  /// Hex SHA-256 of the raw `Transcript.text` UTF-8 bytes at capture time.
  public let textSHA256: String
  /// Optional known total media duration in milliseconds (`0 <= startMs < endMs <= mediaEndMs`).
  public let mediaEndMs: Int?
  public let spans: [Span]
  public let gaps: [Gap]?

  public init(
    version: Int = Self.currentVersion,
    attemptID: UUID?,
    textSHA256: String,
    mediaEndMs: Int? = nil,
    spans: [Span],
    gaps: [Gap]? = nil
  ) {
    self.version = version
    self.attemptID = attemptID
    self.textSHA256 = textSHA256
    self.mediaEndMs = mediaEndMs
    self.spans = spans
    self.gaps = gaps
  }

  /// Returns a copy bound to `attemptID`.
  public func withAttemptID(_ attemptID: UUID?) -> TranscriptTimingSidecar {
    TranscriptTimingSidecar(
      version: version, attemptID: attemptID, textSHA256: textSHA256,
      mediaEndMs: mediaEndMs, spans: spans, gaps: gaps)
  }

  /// Returns a copy with spans and gaps clamped to `mediaEndMs` when positive (#5044).
  /// Leaves the sidecar unchanged if clamping would leave no spans or gaps.
  public func clamped(toMediaEndMs limitMs: Int?) -> TranscriptTimingSidecar {
    guard let limitMs, limitMs > 0 else { return self }
    var clampedSpans: [Span] = []
    clampedSpans.reserveCapacity(spans.count)
    for span in spans where span.startMs >= 0 && span.startMs < limitMs {
      let endMs = min(span.endMs, limitMs)
      guard endMs > span.startMs else { continue }
      let clampedAnchor =
        span.endEstimatedFromNextOnset == true
        ? span.estimatedEndAnchorStartMs.map { max(span.startMs, min(endMs, $0)) }
        : nil
      clampedSpans.append(
        Span(
          utf16Start: span.utf16Start, utf16End: span.utf16End,
          startMs: span.startMs, endMs: endMs, provenance: span.provenance, trackID: span.trackID,
          endEstimatedFromNextOnset: span.endEstimatedFromNextOnset,
          estimatedEndAnchorStartMs: clampedAnchor))
    }
    let clampedGaps: [Gap]? = gaps.map { existingGaps in
      existingGaps.compactMap { gap in
        guard gap.startMs >= 0 else { return nil }
        if let endMs = gap.endMs {
          guard gap.startMs < limitMs else { return nil }
          let cappedEnd = min(endMs, limitMs)
          guard cappedEnd > gap.startMs else { return nil }
          return Gap(
            utf16Start: gap.utf16Start, utf16End: gap.utf16End, startMs: gap.startMs,
            endMs: cappedEnd)
        }
        guard gap.startMs <= limitMs else { return nil }
        return gap
      }
    }
    let hasRemainingGaps = !(clampedGaps?.isEmpty ?? true)
    guard !clampedSpans.isEmpty || hasRemainingGaps else { return self }
    return TranscriptTimingSidecar(
      version: version, attemptID: attemptID, textSHA256: textSHA256,
      mediaEndMs: limitMs, spans: clampedSpans, gaps: hasRemainingGaps ? clampedGaps : nil)
  }

  /// Builds a sidecar from an ASR pass when at least one valid timed span exists.
  public static func build(
    from result: ASRResult, attemptID: UUID?, mediaEndMs: Int? = nil
  ) -> TranscriptTimingSidecar? {
    let textCount = result.text.utf16.count
    guard textCount > 0 else { return nil }
    let effectiveMediaEndMs = mediaEndMs.flatMap { $0 > 0 ? $0 : nil }

    var spans: [Span] = []
    if let words = result.wordTimings, !words.isEmpty {
      var cursor = 0
      spans.reserveCapacity(words.count)
      for word in words {
        guard let rawStart = word.startMs, let rawEnd = word.endMs else { continue }
        let start = max(0, rawStart)
        let clampedEnd = effectiveMediaEndMs.map { min(rawEnd, $0) } ?? rawEnd
        guard clampedEnd > start,
          word.range.lowerBound >= cursor,
          word.range.lowerBound < word.range.upperBound,
          word.range.upperBound <= textCount
        else { continue }
        let sanitizedAnchor =
          word.endEstimatedFromNextOnset == true
          ? word.estimatedEndAnchorStartMs.map { max(start, min(clampedEnd, $0)) }
          : nil
        spans.append(
          Span(
            utf16Start: word.range.lowerBound, utf16End: word.range.upperBound,
            startMs: start, endMs: clampedEnd, provenance: .word, trackID: 0,
            endEstimatedFromNextOnset: word.endEstimatedFromNextOnset == true ? true : nil,
            estimatedEndAnchorStartMs: sanitizedAnchor))
        cursor = word.range.upperBound
      }
    }

    if spans.isEmpty, let segments = result.segmentTimings, !segments.isEmpty {
      var cursor = 0
      spans.reserveCapacity(segments.count)
      for segment in segments {
        guard segment.hasUsableBounds, let rawStart = segment.startMs, let rawEnd = segment.endMs
        else { continue }
        let start = max(0, rawStart)
        let clampedEnd = effectiveMediaEndMs.map { min(rawEnd, $0) } ?? rawEnd
        guard clampedEnd > start,
          segment.range.lowerBound >= cursor,
          segment.range.lowerBound < segment.range.upperBound,
          segment.range.upperBound <= textCount
        else { continue }
        spans.append(
          Span(
            utf16Start: segment.range.lowerBound, utf16End: segment.range.upperBound,
            startMs: start, endMs: clampedEnd, provenance: .segment, trackID: 0))
        cursor = segment.range.upperBound
      }
    }

    guard !spans.isEmpty else { return nil }
    return TranscriptTimingSidecar(
      attemptID: attemptID,
      textSHA256: MeetingDocumentHash.sha256(result.text),
      mediaEndMs: effectiveMediaEndMs,
      spans: spans)
  }

  /// Validates version, transcript eligibility, attempt identity, raw-text SHA-256 digest,
  /// ordered UTF-16 ranges, and positive in-media time bounds.
  public func validated(for transcript: Transcript) -> TranscriptTimingSidecar? {
    guard (transcript.isImported || transcript.isMeeting), transcript.escapeRecoveredAt == nil
    else { return nil }
    let rowAttemptID =
      transcript.isMeeting ? transcript.meetingTranscriptAttemptID : transcript.importAttemptID
    if attemptID != nil || rowAttemptID != nil {
      guard attemptID == rowAttemptID else { return nil }
    }
    return validatedTimeline(forRawText: transcript.text)
  }

  /// Validates version, SHA-256 digest, UTF-16 bounds, and millisecond range against raw text (#5044).
  public func validatedTimeline(forRawText rawText: String) -> TranscriptTimingSidecar? {
    guard version == Self.currentVersion else { return nil }
    guard textSHA256 == MeetingDocumentHash.sha256(rawText) else { return nil }
    if let mediaEndMs, mediaEndMs <= 0 || mediaEndMs > Self.maxSupportedTimestampMs { return nil }
    let hasGaps = !(gaps?.isEmpty ?? true)
    guard !spans.isEmpty || hasGaps else { return nil }

    let textCount = rawText.utf16.count
    var cursor = 0
    for span in spans {
      guard span.utf16Start >= cursor,
        span.utf16Start < span.utf16End,
        span.utf16End <= textCount,
        span.startMs >= 0,
        span.endMs > span.startMs,
        span.endMs <= Self.maxSupportedTimestampMs
      else { return nil }
      if let mediaEndMs, span.endMs > mediaEndMs { return nil }
      cursor = span.utf16End
    }
    if let gaps {
      var gapCursor = 0
      for gap in gaps {
        guard gap.utf16Start >= gapCursor,
          gap.utf16Start < gap.utf16End,
          gap.utf16End <= textCount,
          gap.startMs >= 0,
          gap.startMs <= Self.maxSupportedTimestampMs
        else { return nil }
        if let endMs = gap.endMs {
          guard endMs > gap.startMs, endMs <= Self.maxSupportedTimestampMs else { return nil }
          if let mediaEndMs, endMs > mediaEndMs { return nil }
        } else if let mediaEndMs, gap.startMs > mediaEndMs {
          return nil
        }
        gapCursor = gap.utf16End
      }
    }
    return self
  }
}
