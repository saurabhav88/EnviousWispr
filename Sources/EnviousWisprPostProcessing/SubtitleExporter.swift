import CryptoKit
import EnviousWisprCore
import Foundation
import UniformTypeIdentifiers

/// Supported subtitle container formats (#5044).
public enum SubtitleFormat: String, Sendable, Equatable, CaseIterable {
  case srt
  case vtt

  public var fileExtension: String { rawValue }
}

/// Which text layer a subtitle export renders.
public enum SubtitleTextMode: String, Sendable, Equatable {
  case original
  case cleaned
}

/// Explicit typed refusal reasons when a transcript cannot safely produce synchronized subtitles.
public enum SubtitleUnavailableReason: Error, Sendable, Equatable {
  case emptyTranscript
  case ineligibleTranscript
  case missingOrInvalidTiming
  case cleanedTimingUnavailable
  case overlapPaginationExhausted
  case speakerNamesPreventFit

  public var userFacingMessage: String {
    switch self {
    case .emptyTranscript:
      return String(
        localized: "There is no speech text to export.",
        comment: "Subtitle export error when no speech text is present.")
    case .ineligibleTranscript:
      return String(
        localized: "Subtitle export is only available for imported files and EnviousMeet sessions.",
        comment: "Subtitle export error when transcript source is ineligible.")
    case .missingOrInvalidTiming:
      return String(
        localized: "Timing is unavailable for parts of this transcript.",
        comment: "Subtitle export error when timing data is missing or incomplete.")
    case .cleanedTimingUnavailable:
      return String(
        localized: "Timing is unavailable for this cleaned text. Try exporting Original.",
        comment:
          "Subtitle export error when cleaned edits cannot be mapped back to timing spans.")
    case .overlapPaginationExhausted:
      return String(
        localized: "Timing is too dense to split overlapping speakers cleanly.",
        comment:
          "Subtitle export error when simultaneous speech leaves too little duration to paginate.")
    case .speakerNamesPreventFit:
      return String(
        localized:
          "Speaker names don't fit in a brief overlapping moment. Try exporting again with \"Include speaker names\" unchecked.",
        comment:
          "Subtitle export error when speaker prefixes prevent fitting cues in a tight overlap while exporting without speaker names works.")
    }
  }
}

/// A single formatted subtitle cue before container serialization.
public struct SubtitleCue: Sendable, Equatable {
  public let startMs: Int
  public let endMs: Int
  public let lines: [String]

  public init(startMs: Int, endMs: Int, lines: [String]) {
    self.startMs = startMs
    self.endMs = endMs
    self.lines = lines
  }
}

/// Serialized subtitle payload and invariant metrics from one export run.
public struct SubtitleExportResult: Sendable, Equatable {
  public let format: SubtitleFormat
  public let cues: [SubtitleCue]
  public let text: String
  public let data: Data
  public let includesSpeakerNames: Bool
  public let hasMultipleSpeakers: Bool
}

/// Lightweight menu gating summary computed without running `WordDiff.alignment`.
public struct SubtitleCapabilities: Sendable, Equatable {
  public let canExport: Bool
  public let hasMultipleSpeakers: Bool

  public static let unavailable = SubtitleCapabilities(canExport: false, hasMultipleSpeakers: false)
}

/// Pure subtitle timing, wrapping, overlap-resolution, and SRT/WebVTT serialization engine (#5044).
public enum SubtitleExporter {
  public static let maxLineGraphemes = 42
  public static let maxCJKLineGraphemes = 20
  public static let maxLinesPerCue = 2
  public static let preferredMinCueDurationMs = 1_000
  public static let preferredMaxCueDurationMs = 7_000
  public static let pauseBreakGapMs = 600
  public static let wordDiffMaxUTF16Units = 30_000
  public static let wordDiffMaxTokensPerSide = 2_048

  private static let knownStrippedExtensions: Set<String> = [
    "aac", "aif", "aiff", "alac", "avi", "caf", "flac", "m2ts", "m4a", "m4v", "mkv", "mov",
    "mp3", "mp4", "mpeg", "mpg", "mts", "ogg", "opus", "srt", "ts", "txt", "vtt", "wav",
    "webm", "wma",
  ]

  // MARK: - Filenames & Speaker Labels

  /// Removes trailing known media/transcript extensions (e.g. `normal-speech.wav` ->
  /// `normal-speech`) so NSSavePanel suggests `normal-speech.srt` instead of `normal-speech.wav.srt`.
  public static func defaultFileStem(for name: String?, fallback: String) -> String {
    let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
    let safeFallback = trimmedFallback.isEmpty ? "Transcript" : trimmedFallback
    guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return safeFallback
    }
    var current = raw
    while true {
      let ext = (current as NSString).pathExtension.lowercased()
      guard !ext.isEmpty else { break }
      let isMediaOrTranscript =
        knownStrippedExtensions.contains(ext)
        || (UTType(filenameExtension: ext)?.conforms(to: .audiovisualContent) == true)
      guard isMediaOrTranscript else { break }
      let stripped = (current as NSString).deletingPathExtension
        .trimmingCharacters(in: .whitespacesAndNewlines)
      guard !stripped.isEmpty else { break }
      current = stripped
    }
    return current.isEmpty ? safeFallback : current
  }

  /// Resolves the visible subtitle speaker label, omitting `"single"` and `"unknown"`.
  public static func resolvedSpeakerName(
    for speakerId: String, in speakerNames: [String: String]?
  ) -> String? {
    guard speakerId != SingleSpeakerParagraphs.speakerID,
      speakerId != TurnAssembler.unknownSpeakerID
    else { return nil }
    if speakerId == TurnAssembler.bothSpeakersID {
      return String(
        localized: "Both",
        comment:
          "Transcript speaker label when two people spoke in a turn the app could not separate.")
    }
    guard let name = speakerNames?[speakerId]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.isEmpty
    else { return nil }
    return name
  }

  // MARK: - Lightweight Capabilities

  private static func fallbackMediaEndMs(
    sidecar: TranscriptTimingSidecar?, transcript: Transcript, explicitMediaEndMs: Int? = nil
  ) -> Int? {
    if let explicitMediaEndMs, explicitMediaEndMs > 0 { return explicitMediaEndMs }
    if let sidecarEnd = sidecar?.mediaEndMs, sidecarEnd > 0 { return sidecarEnd }
    if !transcript.isMeeting, transcript.duration.isFinite, transcript.duration > 0 {
      let rawMs = (transcript.duration * 1_000.0).rounded()
      if rawMs >= 1.0, rawMs <= Double(TranscriptTimingSidecar.maxSupportedTimestampMs) {
        return Int(rawMs)
      }
    }
    return nil
  }

  /// Stage-1 subtitle preparation (passage resolution, alignment, and unit timing) shared across
  /// pre-panel readiness validation and final cue serialization so work never runs twice (#5044).
  public struct PreparedExport: Sendable {
    public let capabilities: SubtitleCapabilities
    fileprivate let units: [TimedUnit]
    fileprivate let forbiddenGaps: [(startMs: Int, endMs: Int)]
    fileprivate let recoveredPauses: [(startMs: Int, endMs: Int)]
    fileprivate let boundMs: Int?
  }

  public static func importCapabilities(
    _ transcript: Transcript, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode
  ) -> SubtitleCapabilities {
    (try? importCapabilitiesResult(transcript, sidecar: sidecar, mode: mode).get()) ?? .unavailable
  }

  public static func importCapabilitiesResult(
    _ transcript: Transcript, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode
  ) -> Result<SubtitleCapabilities, SubtitleUnavailableReason> {
    guard transcript.isImported, !transcript.isMeeting, transcript.escapeRecoveredAt == nil else {
      return .failure(.ineligibleTranscript)
    }
    let validatedSidecar = sidecar?.validated(for: transcript)
    let cleaned = mode == .original ? nil : transcript.displayText
    return documentCapabilitiesResult(
      rawText: transcript.text, cleanedText: cleaned, turns: transcript.turns,
      speakerNames: transcript.speakerNames, language: transcript.language,
      sidecar: validatedSidecar, mode: mode, visibleTurnIDs: nil, isMeeting: false,
      mediaEndMs: fallbackMediaEndMs(sidecar: validatedSidecar, transcript: transcript))
  }

  public static func meetingCapabilities(
    _ transcript: Transcript, visibleTurnIDs: Set<String>, sidecar: TranscriptTimingSidecar?,
    mediaEndMs: Int? = nil
  ) -> SubtitleCapabilities {
    (try? meetingCapabilitiesResult(
      transcript, visibleTurnIDs: visibleTurnIDs, sidecar: sidecar, mediaEndMs: mediaEndMs
    ).get()) ?? .unavailable
  }

  public static func meetingCapabilitiesResult(
    _ transcript: Transcript, visibleTurnIDs: Set<String>, sidecar: TranscriptTimingSidecar?,
    mediaEndMs: Int? = nil
  ) -> Result<SubtitleCapabilities, SubtitleUnavailableReason> {
    guard transcript.isMeeting, transcript.escapeRecoveredAt == nil else {
      return .failure(.ineligibleTranscript)
    }
    let validatedSidecar = sidecar?.validated(for: transcript)
    return documentCapabilitiesResult(
      rawText: transcript.text, cleanedText: transcript.displayText, turns: transcript.turns,
      speakerNames: transcript.speakerNames, language: transcript.language,
      sidecar: validatedSidecar, mode: .cleaned, visibleTurnIDs: visibleTurnIDs, isMeeting: true,
      mediaEndMs: fallbackMediaEndMs(
        sidecar: validatedSidecar, transcript: transcript, explicitMediaEndMs: mediaEndMs))
  }

  public static func documentCapabilities(
    rawText: String, cleanedText: String?, turns: [Turn]?, speakerNames: [String: String]?,
    language: String? = nil, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    visibleTurnIDs: Set<String>? = nil, isMeeting: Bool = false, mediaEndMs: Int? = nil
  ) -> SubtitleCapabilities {
    (try? documentCapabilitiesResult(
      rawText: rawText, cleanedText: cleanedText, turns: turns, speakerNames: speakerNames,
      language: language, sidecar: sidecar, mode: mode, visibleTurnIDs: visibleTurnIDs,
      isMeeting: isMeeting, mediaEndMs: mediaEndMs).get()) ?? .unavailable
  }

  public static func documentCapabilitiesResult(
    rawText: String, cleanedText: String?, turns: [Turn]?, speakerNames: [String: String]?,
    language: String? = nil, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    visibleTurnIDs: Set<String>? = nil, isMeeting: Bool = false, mediaEndMs: Int? = nil
  ) -> Result<SubtitleCapabilities, SubtitleUnavailableReason> {
    if Task.isCancelled { return .failure(.emptyTranscript) }
    let resolvedSidecar = validSidecarIfMatchingText(sidecar, rawText: rawText)
    let boundMs = mediaEndMs ?? resolvedSidecar?.mediaEndMs
    guard
      let built = buildPassages(
        rawText: rawText, cleanedText: cleanedText, turns: turns, speakerNames: speakerNames,
        language: language, sidecar: resolvedSidecar, mode: mode, visibleTurnIDs: visibleTurnIDs,
        isMeeting: isMeeting, mediaEndMs: boundMs),
      !built.passages.isEmpty
    else { return .failure(.emptyTranscript) }
    let passages = built.passages

    let hasMultipleSpeakers = hasMultipleSpeakers(in: passages)
    let totalSelectedUTF16 = passages.reduce(0) { $0 + $1.selectedText.utf16.count }
    let fullCheckAllPassages = passages.count <= 40 && totalSelectedUTF16 <= 20_000

    if fullCheckAllPassages {
      var placedUnits: [TimedUnit] = []
      for (pIndex, passage) in passages.enumerated() {
        if Task.isCancelled { return .failure(.emptyTranscript) }
        switch placeUnits(
          for: passage, passageIndex: pIndex, language: language, mediaEndMs: boundMs)
        {
        case .success(let units):
          placedUnits.append(contentsOf: units)
        case .failure(let reason):
          return .failure(reason)
        }
      }
      if Task.isCancelled { return .failure(.emptyTranscript) }
      guard !placedUnits.isEmpty else { return .failure(.emptyTranscript) }
      let unitRecoveredPauses = applyParakeetPauseClamping(&placedUnits)
      if let boundMs, boundMs > 0 {
        placedUnits = clampUnitsToMediaBounds(placedUnits, mediaEndMs: boundMs)
      }
      switch buildCues(
        from: placedUnits, forbiddenGaps: built.allForbiddenGaps,
        recoveredPauses: built.recoveredPauses + unitRecoveredPauses,
        includeSpeakerNames: false, mediaEndMs: boundMs)
      {
      case .success(let built):
        guard !built.isEmpty else { return .failure(.emptyTranscript) }
      case .failure(let reason):
        return .failure(reason)
      }
      return .success(
        SubtitleCapabilities(canExport: true, hasMultipleSpeakers: hasMultipleSpeakers))
    }

    // Large transcript (>40 passages or >20k UTF-16, e.g. 2-hour meetings): place non-bounded
    // passages and verify any overlapping or tight/constrained passage clusters with `buildCues`
    // in O(N) so infeasible overlaps (even 1 ms) fail before export while healthy 2-hour
    // transcripts finish well inside the 200 ms budget (#5044).
    struct PassageEnvelope {
      let passageIndex: Int
      let passage: Passage
      let startMs: Int
      let endMs: Int
      let prePlacedUnits: [TimedUnit]?
    }
    var envelopes: [PassageEnvelope] = []
    envelopes.reserveCapacity(passages.count)
    var hasTimedUnits = false
    var allPassagesPlaced = true
    var placedUnits: [TimedUnit] = []
    for (pIndex, passage) in passages.enumerated() {
      if Task.isCancelled { return .failure(.emptyTranscript) }
      if passage.hasUsableTurnBounds {
        hasTimedUnits = true
        allPassagesPlaced = false
        var startMs = passage.turnStartMs ?? 0
        var endMs = passage.turnEndMs ?? (startMs + 1)
        for span in passage.rawSpans where span.endMs > span.startMs && span.startMs >= 0 {
          startMs = min(startMs, span.startMs)
          endMs = max(endMs, span.endMs)
        }
        if let boundMs, boundMs > 0 {
          startMs = max(0, min(startMs, boundMs - 1))
          endMs = max(startMs + 1, min(endMs, boundMs))
        }
        envelopes.append(
          PassageEnvelope(
            passageIndex: pIndex, passage: passage, startMs: startMs, endMs: endMs,
            prePlacedUnits: nil))
        continue
      }
      switch placeUnits(
        for: passage, passageIndex: pIndex, language: language, mediaEndMs: boundMs)
      {
      case .success(let units):
        guard !units.isEmpty else { continue }
        hasTimedUnits = true
        placedUnits.append(contentsOf: units)
        let rawStart = units.map(\.startMs).min() ?? 0
        let rawEnd = units.map(\.endMs).max() ?? (rawStart + 1)
        var startMs = rawStart
        var endMs = max(rawStart + 1, rawEnd)
        if let boundMs, boundMs > 0 {
          startMs = max(0, min(startMs, boundMs - 1))
          endMs = max(startMs + 1, min(endMs, boundMs))
        }
        envelopes.append(
          PassageEnvelope(
            passageIndex: pIndex, passage: passage, startMs: startMs, endMs: endMs,
            prePlacedUnits: units))
      case .failure(let reason):
        return .failure(reason)
      }
    }
    if Task.isCancelled { return .failure(.emptyTranscript) }
    guard hasTimedUnits else { return .failure(.emptyTranscript) }

    let sortedEnvelopes = envelopes.sorted {
      if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
      if $0.endMs != $1.endMs { return $0.endMs < $1.endMs }
      return $0.passageIndex < $1.passageIndex
    }
    var clusters: [[PassageEnvelope]] = []
    var currentCluster: [PassageEnvelope] = []
    var clusterEndMs = Int.min
    for env in sortedEnvelopes {
      if currentCluster.isEmpty {
        currentCluster = [env]
        clusterEndMs = env.endMs
      } else if env.startMs < clusterEndMs {
        currentCluster.append(env)
        clusterEndMs = max(clusterEndMs, env.endMs)
      } else {
        clusters.append(currentCluster)
        currentCluster = [env]
        clusterEndMs = env.endMs
      }
    }
    if !currentCluster.isEmpty {
      clusters.append(currentCluster)
    }

    for cluster in clusters {
      if Task.isCancelled { return .failure(.emptyTranscript) }
      let needsCueCheck: Bool
      if cluster.count >= 2 {
        needsCueCheck = true
      } else if let sole = cluster.first {
        needsCueCheck = passageHasTightOrConstrainedTiming(
          sole.passage, effectiveStartMs: sole.startMs, effectiveEndMs: sole.endMs)
      } else {
        needsCueCheck = false
      }
      guard needsCueCheck else { continue }

      var clusterUnits: [TimedUnit] = []
      var clusterForbiddenGaps = built.standaloneGaps
      for env in cluster {
        if Task.isCancelled { return .failure(.emptyTranscript) }
        clusterForbiddenGaps.append(contentsOf: env.passage.forbiddenGaps)
        if let prePlaced = env.prePlacedUnits {
          clusterUnits.append(contentsOf: prePlaced)
        } else {
          switch placeUnits(
            for: env.passage, passageIndex: env.passageIndex, language: language,
            mediaEndMs: boundMs)
          {
          case .success(let units):
            clusterUnits.append(contentsOf: units)
          case .failure(let reason):
            return .failure(reason)
          }
        }
      }
      guard !clusterUnits.isEmpty else { return .failure(.emptyTranscript) }
      let clusterRecoveredPauses = applyParakeetPauseClamping(&clusterUnits)
      if let boundMs, boundMs > 0 {
        clusterUnits = clampUnitsToMediaBounds(clusterUnits, mediaEndMs: boundMs)
      }
      switch buildCues(
        from: clusterUnits, forbiddenGaps: clusterForbiddenGaps,
        recoveredPauses: built.recoveredPauses + clusterRecoveredPauses,
        includeSpeakerNames: false, mediaEndMs: boundMs)
      {
      case .success(let built):
        guard !built.isEmpty else { return .failure(.emptyTranscript) }
      case .failure(let reason):
        return .failure(reason)
      }
    }

    if allPassagesPlaced && placedUnits.count > 200 {
      let hasTightUnit = placedUnits.contains { unit in
        (unit.endMs - unit.startMs) < 50 && unit.text.utf16.count > 35
      }
      if hasTightUnit {
        let tightRecoveredPauses = applyParakeetPauseClamping(&placedUnits)
        if let boundMs, boundMs > 0 {
          placedUnits = clampUnitsToMediaBounds(placedUnits, mediaEndMs: boundMs)
        }
        switch buildCues(
          from: placedUnits, forbiddenGaps: built.allForbiddenGaps,
          recoveredPauses: built.recoveredPauses + tightRecoveredPauses,
          includeSpeakerNames: false, mediaEndMs: boundMs)
        {
        case .success(let built):
          guard !built.isEmpty else { return .failure(.emptyTranscript) }
        case .failure(let reason):
          return .failure(reason)
        }
      }
    }
    return .success(
      SubtitleCapabilities(canExport: true, hasMultipleSpeakers: hasMultipleSpeakers))
  }

  private static func passageHasTightOrConstrainedTiming(
    _ passage: Passage, effectiveStartMs: Int, effectiveEndMs: Int
  ) -> Bool {
    let durationMs = max(0, effectiveEndMs - effectiveStartMs)
    let approxLines = max(1, (passage.selectedText.utf16.count + 19) / 20)
    let estimatedMinCues = (approxLines + 1) / 2 + 1 + passage.forbiddenGaps.count
    if durationMs <= 0
      || durationMs < max(500, estimatedMinCues * 150)
      || !passage.forbiddenGaps.isEmpty
    {
      return true
    }
    guard !passage.rawSpans.isEmpty else { return false }
    if passage.selectedText.utf16.count > max(passage.rawText.utf16.count * 2, 120) {
      return true
    }
    var prevEndMs: Int?
    var burstStartMs: Int?
    var burstEndMs = 0
    var burstUTF16 = 0
    let rawUTF16Count = passage.rawText.utf16.count
    for span in passage.rawSpans {
      guard span.endMs > span.startMs,
        span.utf16Start >= 0, span.utf16End > span.utf16Start, span.utf16End <= rawUTF16Count
      else {
        return true
      }
      if let prev = prevEndMs, span.startMs < prev {
        return true
      }
      let spanDur = span.endMs - span.startMs
      let spanUTF16 = span.utf16End - span.utf16Start
      let spanLines = max(1, (spanUTF16 + 19) / 20)
      let spanCues = (spanLines + 1) / 2
      if spanUTF16 > 20 && spanDur < max(50, spanCues * 150) {
        return true
      }
      if let bStart = burstStartMs {
        if span.startMs - burstEndMs >= pauseBreakGapMs {
          if burstUTF16 > 20 {
            let bLines = max(1, (burstUTF16 + 19) / 20)
            let bCues = (bLines + 1) / 2
            if (burstEndMs - bStart) < max(500, bCues * 150) {
              return true
            }
          }
          burstStartMs = span.startMs
          burstEndMs = span.endMs
          burstUTF16 = spanUTF16
        } else {
          burstEndMs = max(burstEndMs, span.endMs)
          burstUTF16 += spanUTF16
        }
      } else {
        burstStartMs = span.startMs
        burstEndMs = span.endMs
        burstUTF16 = spanUTF16
      }
      prevEndMs = span.endMs
    }
    if let bStart = burstStartMs, burstUTF16 > 20 {
      let bLines = max(1, (burstUTF16 + 19) / 20)
      let bCues = (bLines + 1) / 2
      if (burstEndMs - bStart) < max(500, bCues * 150) {
        return true
      }
    }
    return false
  }

  public static func prepareImport(
    _ transcript: Transcript, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    mediaEndMs: Int? = nil
  ) -> Result<PreparedExport, SubtitleUnavailableReason> {
    guard transcript.isImported, !transcript.isMeeting, transcript.escapeRecoveredAt == nil else {
      return .failure(.ineligibleTranscript)
    }
    let validatedSidecar = sidecar?.validated(for: transcript)
    return prepareDocument(
      rawText: transcript.text,
      cleanedText: mode == .original ? nil : transcript.displayText,
      turns: transcript.turns,
      speakerNames: transcript.speakerNames,
      language: transcript.language,
      sidecar: validatedSidecar,
      mode: mode,
      visibleTurnIDs: nil,
      isMeeting: false,
      mediaEndMs: fallbackMediaEndMs(
        sidecar: validatedSidecar, transcript: transcript, explicitMediaEndMs: mediaEndMs))
  }

  public static func prepareMeeting(
    _ transcript: Transcript, visibleTurnIDs: Set<String>, sidecar: TranscriptTimingSidecar?,
    mediaEndMs: Int? = nil
  ) -> Result<PreparedExport, SubtitleUnavailableReason> {
    guard transcript.isMeeting, transcript.escapeRecoveredAt == nil else {
      return .failure(.ineligibleTranscript)
    }
    let validatedSidecar = sidecar?.validated(for: transcript)
    return prepareDocument(
      rawText: transcript.text,
      cleanedText: transcript.displayText,
      turns: transcript.turns,
      speakerNames: transcript.speakerNames,
      language: transcript.language,
      sidecar: validatedSidecar,
      mode: .cleaned,
      visibleTurnIDs: visibleTurnIDs,
      isMeeting: true,
      mediaEndMs: fallbackMediaEndMs(
        sidecar: validatedSidecar, transcript: transcript, explicitMediaEndMs: mediaEndMs))
  }

  public static func prepareDocument(
    rawText: String, cleanedText: String?, turns: [Turn]?, speakerNames: [String: String]?,
    language: String?, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    visibleTurnIDs: Set<String>? = nil, isMeeting: Bool = false, mediaEndMs: Int? = nil
  ) -> Result<PreparedExport, SubtitleUnavailableReason> {
    if Task.isCancelled { return .failure(.emptyTranscript) }
    let resolvedSidecar = validSidecarIfMatchingText(sidecar, rawText: rawText)
    let boundMs = mediaEndMs ?? resolvedSidecar?.mediaEndMs
    guard
      let built = buildPassages(
        rawText: rawText, cleanedText: cleanedText, turns: turns, speakerNames: speakerNames,
        language: language, sidecar: resolvedSidecar, mode: mode, visibleTurnIDs: visibleTurnIDs,
        isMeeting: isMeeting, mediaEndMs: boundMs),
      !built.passages.isEmpty
    else { return .failure(.emptyTranscript) }
    let passages = built.passages

    let hasMultipleSpeakers = hasMultipleSpeakers(in: passages)
    var allUnits: [TimedUnit] = []
    for (pIndex, passage) in passages.enumerated() {
      if Task.isCancelled { return .failure(.emptyTranscript) }
      switch placeUnits(
        for: passage, passageIndex: pIndex, language: language, mediaEndMs: boundMs)
      {
      case .success(let units):
        allUnits.append(contentsOf: units)
      case .failure(let reason):
        return .failure(reason)
      }
    }
    if Task.isCancelled { return .failure(.emptyTranscript) }
    guard !allUnits.isEmpty else { return .failure(.emptyTranscript) }

    let unitRecoveredPauses = applyParakeetPauseClamping(&allUnits)
    if let boundMs, boundMs > 0 {
      allUnits = clampUnitsToMediaBounds(allUnits, mediaEndMs: boundMs)
    }

    return .success(
      PreparedExport(
        capabilities: SubtitleCapabilities(
          canExport: true, hasMultipleSpeakers: hasMultipleSpeakers),
        units: allUnits,
        forbiddenGaps: built.allForbiddenGaps,
        recoveredPauses: built.recoveredPauses + unitRecoveredPauses,
        boundMs: boundMs))
  }

  public static func render(
    _ prepared: PreparedExport, format: SubtitleFormat, includeSpeakerNames: Bool
  ) -> Result<SubtitleExportResult, SubtitleUnavailableReason> {
    let emitSpeakers = includeSpeakerNames && prepared.capabilities.hasMultipleSpeakers
    let cues: [SubtitleCue]
    switch buildCues(
      from: prepared.units, forbiddenGaps: prepared.forbiddenGaps,
      recoveredPauses: prepared.recoveredPauses,
      includeSpeakerNames: emitSpeakers, mediaEndMs: prepared.boundMs)
    {
    case .success(let built):
      cues = built
    case .failure(let reason):
      if emitSpeakers,
        case .success(let unnamedCues) = buildCues(
          from: prepared.units, forbiddenGaps: prepared.forbiddenGaps,
          recoveredPauses: prepared.recoveredPauses,
          includeSpeakerNames: false, mediaEndMs: prepared.boundMs),
        !unnamedCues.isEmpty
      {
        return .failure(.speakerNamesPreventFit)
      }
      return .failure(reason)
    }
    guard !cues.isEmpty else { return .failure(.emptyTranscript) }

    let rendered = serialize(cues: cues, format: format)
    let data = Data(rendered.utf8)
    return .success(
      SubtitleExportResult(
        format: format, cues: cues, text: rendered, data: data,
        includesSpeakerNames: emitSpeakers,
        hasMultipleSpeakers: prepared.capabilities.hasMultipleSpeakers))
  }

  public static func exportImport(
    _ transcript: Transcript, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    format: SubtitleFormat, includeSpeakerNames: Bool, mediaEndMs: Int? = nil
  ) -> Result<SubtitleExportResult, SubtitleUnavailableReason> {
    prepareImport(transcript, sidecar: sidecar, mode: mode, mediaEndMs: mediaEndMs)
      .flatMap { render($0, format: format, includeSpeakerNames: includeSpeakerNames) }
  }

  public static func exportMeeting(
    _ transcript: Transcript, visibleTurnIDs: Set<String>, sidecar: TranscriptTimingSidecar?,
    format: SubtitleFormat, includeSpeakerNames: Bool, mediaEndMs: Int? = nil
  ) -> Result<SubtitleExportResult, SubtitleUnavailableReason> {
    prepareMeeting(
      transcript, visibleTurnIDs: visibleTurnIDs, sidecar: sidecar, mediaEndMs: mediaEndMs
    ).flatMap { render($0, format: format, includeSpeakerNames: includeSpeakerNames) }
  }

  public static func exportDocument(
    rawText: String, cleanedText: String?, turns: [Turn]?, speakerNames: [String: String]?,
    language: String?, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    format: SubtitleFormat, includeSpeakerNames: Bool, visibleTurnIDs: Set<String>? = nil,
    isMeeting: Bool = false, mediaEndMs: Int? = nil
  ) -> Result<SubtitleExportResult, SubtitleUnavailableReason> {
    prepareDocument(
      rawText: rawText, cleanedText: cleanedText, turns: turns, speakerNames: speakerNames,
      language: language, sidecar: sidecar, mode: mode, visibleTurnIDs: visibleTurnIDs,
      isMeeting: isMeeting, mediaEndMs: mediaEndMs
    ).flatMap { render($0, format: format, includeSpeakerNames: includeSpeakerNames) }
  }

  // MARK: - Passage Construction

  private struct Passage {
    let rawText: String
    let selectedText: String
    let rawSpans: [TranscriptTimingSidecar.Span]
    let speakerName: String?
    let speakerKey: String
    let isIdentifiableSpeaker: Bool
    let turnStartMs: Int?
    let turnEndMs: Int?
    let defaultTrackID: UInt8
    let forbiddenGaps: [(startMs: Int, endMs: Int)]

    init(
      rawText: String, selectedText: String, rawSpans: [TranscriptTimingSidecar.Span],
      speakerName: String?, speakerKey: String, isIdentifiableSpeaker: Bool, turnStartMs: Int?,
      turnEndMs: Int?, defaultTrackID: UInt8, forbiddenGaps: [(startMs: Int, endMs: Int)] = []
    ) {
      self.rawText = rawText
      self.selectedText = selectedText
      self.rawSpans = rawSpans
      self.speakerName = speakerName
      self.speakerKey = speakerKey
      self.isIdentifiableSpeaker = isIdentifiableSpeaker
      self.turnStartMs = turnStartMs
      self.turnEndMs = turnEndMs
      self.defaultTrackID = defaultTrackID
      self.forbiddenGaps = forbiddenGaps
    }

    var hasUsableTurnBounds: Bool {
      guard let s = turnStartMs, let e = turnEndMs else { return false }
      return s >= 0 && e > s
    }
  }

  private static func isIdentifiableSpeakerID(_ speakerID: String) -> Bool {
    speakerID != SingleSpeakerParagraphs.speakerID
      && speakerID != TurnAssembler.unknownSpeakerID
      && speakerID != TurnAssembler.bothSpeakersID
  }

  private static func hasMultipleSpeakers(in passages: [Passage]) -> Bool {
    let distinctSpeakerIDs = Set(
      passages.compactMap { $0.isIdentifiableSpeaker ? $0.speakerKey : nil })
    return distinctSpeakerIDs.count > 1
  }

  private static func validSidecarIfMatchingText(
    _ sidecar: TranscriptTimingSidecar?, rawText: String
  ) -> TranscriptTimingSidecar? {
    sidecar?.validatedTimeline(forRawText: rawText)
  }

  private struct BuiltPassages {
    let passages: [Passage]
    let standaloneGaps: [(startMs: Int, endMs: Int)]
    let recoveredPauses: [(startMs: Int, endMs: Int)]

    var allForbiddenGaps: [(startMs: Int, endMs: Int)] {
      passages.flatMap(\.forbiddenGaps) + standaloneGaps
    }
  }

  private static func buildPassages(
    rawText: String, cleanedText: String?, turns: [Turn]?, speakerNames: [String: String]?,
    language: String? = nil, sidecar: TranscriptTimingSidecar?, mode: SubtitleTextMode,
    visibleTurnIDs: Set<String>?, isMeeting: Bool, mediaEndMs: Int?
  ) -> BuiltPassages? {
    if let mediaEndMs,
      mediaEndMs <= 0 || mediaEndMs > TranscriptTimingSidecar.maxSupportedTimestampMs
    {
      return nil
    }
    let rawUTF16 = Array(rawText.utf16)
    let clampedRaw = clampRawWordSpansAcrossPauses(sidecar?.spans ?? [])
    let allSpans = clampedRaw.spans
    let allGaps = sidecar?.gaps ?? []

    if isMeeting {
      guard let turns, !turns.isEmpty, let visibleTurnIDs else { return nil }
      var passages: [Passage] = []
      var standaloneGaps: [(startMs: Int, endMs: Int)] = []
      for turn in turns where visibleTurnIDs.contains(turn.id) {
        let lower = max(0, min(turn.originalTextRange.lowerBound, rawUTF16.count))
        let upper = max(lower, min(turn.originalTextRange.upperBound, rawUTF16.count))
        let sliceRaw = String(decoding: rawUTF16[lower..<upper], as: UTF16.self)
        let (strippedRaw, surviving) = MeetingGapMarker.stripMarkersPreservingSpeech(in: sliceRaw)
        let candidateSelected = turn.processedText ?? sliceRaw
        let (strippedSelected, _) = MeetingGapMarker.stripMarkersPreservingSpeech(
          in: candidateSelected)
        let trimmedSelected = strippedSelected.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedTurnBounds = clampedBounds(turn.startMs, turn.endMs, mediaEndMs: mediaEndMs)
        if trimmedSelected.isEmpty {
          let rawGaps = MeetingGapMarker.parseMarkers(in: sliceRaw)
          if !rawGaps.isEmpty {
            standaloneGaps.append(
              contentsOf: standaloneMarkerTurnGaps(
                rawGaps: rawGaps, turnBaseLower: lower, allGaps: allGaps,
                turnStartMs: turn.startMs, turnBounds: clampedTurnBounds, mediaEndMs: mediaEndMs))
          }
          continue
        }

        let mappedSpans = remapMeetingSpans(
          allSpans, turnBaseLower: lower, turnUpper: upper, survivingRanges: surviving,
          mediaEndMs: mediaEndMs)
        let speakerName = resolvedSpeakerName(for: turn.speakerId, in: speakerNames)
        let defaultTrack: UInt8 =
          mappedSpans.first?.trackID
          ?? (turn.speakerId.hasPrefix("sys:") ? 1 : 0)
        if let splitPassages = gapSplitMeetingPassages(
          turn: turn, sliceRaw: sliceRaw, strippedRaw: strippedRaw,
          candidateSelected: candidateSelected, strippedSelected: strippedSelected,
          language: language, allSpans: allSpans, allGaps: allGaps, mappedSpans: mappedSpans,
          turnBaseLower: lower, bounds: clampedTurnBounds, mediaEndMs: mediaEndMs,
          speakerName: speakerName, defaultTrack: defaultTrack)
        {
          passages.append(contentsOf: splitPassages)
        } else {
          passages.append(
            Passage(
              rawText: strippedRaw, selectedText: strippedSelected, rawSpans: mappedSpans,
              speakerName: speakerName, speakerKey: turn.speakerId,
              isIdentifiableSpeaker: isIdentifiableSpeakerID(turn.speakerId),
              turnStartMs: clampedTurnBounds?.startMs, turnEndMs: clampedTurnBounds?.endMs,
              defaultTrackID: defaultTrack))
        }
      }
      return passages.isEmpty ? nil : BuiltPassages(passages: passages, standaloneGaps: standaloneGaps, recoveredPauses: clampedRaw.recoveredPauses)
    }

    if let turns, !turns.isEmpty {
      var passages: [Passage] = []
      for turn in turns {
        let lower = max(0, min(turn.originalTextRange.lowerBound, rawUTF16.count))
        let upper = max(lower, min(turn.originalTextRange.upperBound, rawUTF16.count))
        let sliceRaw = String(decoding: rawUTF16[lower..<upper], as: UTF16.self)
        let selected = mode == .original ? sliceRaw : (turn.processedText ?? sliceRaw)
        guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
        let localSpans = sliceSpans(
          allSpans, lower: lower, upper: upper, mediaEndMs: mediaEndMs)
        let clampedTurnBounds = clampedBounds(turn.startMs, turn.endMs, mediaEndMs: mediaEndMs)
        let speakerName = resolvedSpeakerName(for: turn.speakerId, in: speakerNames)
        passages.append(
          Passage(
            rawText: sliceRaw, selectedText: selected, rawSpans: localSpans,
            speakerName: speakerName, speakerKey: turn.speakerId,
            isIdentifiableSpeaker: isIdentifiableSpeakerID(turn.speakerId),
            turnStartMs: clampedTurnBounds?.startMs, turnEndMs: clampedTurnBounds?.endMs,
            defaultTrackID: localSpans.first?.trackID ?? 0))
      }
      return passages.isEmpty ? nil : BuiltPassages(passages: passages, standaloneGaps: [], recoveredPauses: clampedRaw.recoveredPauses)
    }

    // Flat transcript (`turns == nil || turns.isEmpty`).
    let selected = mode == .original ? rawText : (cleanedText ?? rawText)
    guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    let localSpans = sliceSpans(allSpans, lower: 0, upper: rawUTF16.count, mediaEndMs: mediaEndMs)
    return BuiltPassages(
      passages: [
        Passage(
          rawText: rawText, selectedText: selected, rawSpans: localSpans, speakerName: nil,
          speakerKey: "flat", isIdentifiableSpeaker: false, turnStartMs: nil, turnEndMs: nil,
          defaultTrackID: localSpans.first?.trackID ?? 0)
      ],
      standaloneGaps: [],
      recoveredPauses: clampedRaw.recoveredPauses)
  }

  private static func standaloneMarkerTurnGaps(
    rawGaps: [MeetingGapMarker.ParsedGap],
    turnBaseLower: Int,
    allGaps: [TranscriptTimingSidecar.Gap],
    turnStartMs: Int?,
    turnBounds: (startMs: Int, endMs: Int)?,
    mediaEndMs: Int?
  ) -> [(startMs: Int, endMs: Int)] {
    var out: [(startMs: Int, endMs: Int)] = []
    for gap in rawGaps {
      let globalStart = turnBaseLower + gap.utf16Range.lowerBound
      let globalEnd = turnBaseLower + gap.utf16Range.upperBound
      if let exact = allGaps.first(where: { $0.utf16Start == globalStart && $0.utf16End == globalEnd }) {
        if let endMs = exact.endMs ?? turnBounds?.endMs ?? mediaEndMs, endMs > exact.startMs {
          out.append((exact.startMs, endMs))
        }
        continue
      }
      if rawGaps.count == 1 {
        if let tb = turnBounds {
          out.append((tb.startMs, tb.endMs))
          continue
        }
        if let s = turnStartMs, s >= 0, let endMs = mediaEndMs, endMs > s {
          out.append((s, endMs))
          continue
        }
      }
      switch gap {
      case .bounded(let gs, let ge, _):
        if ge > gs { out.append((gs, ge)) }
      case .from(let gs, _):
        if let endMs = turnBounds?.endMs ?? mediaEndMs, endMs > gs {
          out.append((gs, endMs))
        }
      }
    }
    return out
  }

  private static func clampedBounds(
    _ startMs: Int?, _ endMs: Int?, mediaEndMs: Int?
  ) -> (startMs: Int, endMs: Int)? {
    guard let rawStart = startMs, let rawEnd = endMs else { return nil }
    guard rawStart >= 0, rawEnd <= TranscriptTimingSidecar.maxSupportedTimestampMs else {
      return nil
    }
    let e = mediaEndMs.map { min(rawEnd, $0) } ?? rawEnd
    guard e > rawStart else { return nil }
    return (rawStart, e)
  }

  /// Splits a meeting turn containing `[Could not transcribe ...]` gap markers into sub-passages
  /// confined to non-gap speech intervals with per-section remapped spans, or fails closed when
  /// untimed speech cannot be isolated outside a gap (#5044).
  private static func gapSplitMeetingPassages(
    turn: Turn, sliceRaw: String, strippedRaw: String, candidateSelected: String,
    strippedSelected: String, language: String?, allSpans: [TranscriptTimingSidecar.Span],
    allGaps: [TranscriptTimingSidecar.Gap], mappedSpans: [TranscriptTimingSidecar.Span],
    turnBaseLower: Int, bounds: (startMs: Int, endMs: Int)?, mediaEndMs: Int?,
    speakerName: String?, defaultTrack: UInt8
  ) -> [Passage]? {
    let rawGaps = MeetingGapMarker.parseMarkers(in: sliceRaw)
    guard !rawGaps.isEmpty, let bounds else { return nil }
    let matchedGaps: [(parsed: MeetingGapMarker.ParsedGap, exact: TranscriptTimingSidecar.Gap?)] =
      rawGaps.compactMap { gap in
        let globalStart = turnBaseLower + gap.utf16Range.lowerBound
        let globalEnd = turnBaseLower + gap.utf16Range.upperBound
        let exact = allGaps.first { $0.utf16Start == globalStart && $0.utf16End == globalEnd }
        if let exact {
          let intersects =
            exact.endMs.map { $0 > bounds.startMs && exact.startMs < bounds.endMs }
            ?? (exact.startMs < bounds.endMs)
          return intersects ? (gap, exact) : nil
        }
        // Without exact millisecond gap bounds in the sidecar, account for clock() floor rounding
        // (`[gs, gs + 999]` / `[ge, ge + 999]`) so speech adjacent to a rounded marker keeps its
        // turn-bounded window instead of collapsing to nil.
        let intersects: Bool
        switch gap {
        case .bounded(let gs, let ge, _):
          intersects = ge + 1_000 > bounds.startMs && gs < bounds.endMs
        case .from(let gs, _):
          intersects = gs < bounds.endMs
        }
        return intersects ? (gap, nil) : nil
      }
    guard !matchedGaps.isEmpty else { return nil }
    let relevantRawGaps = matchedGaps.map(\.parsed)

    func splitPieces(
      in text: String, markers: [MeetingGapMarker.ParsedGap]
    ) -> [(text: String, utf16Range: Range<Int>)] {
      let units = Array(text.utf16)
      var pieces: [(text: String, utf16Range: Range<Int>)] = []
      var cursor = 0
      for gap in markers {
        let range = gap.utf16Range
        let pieceEnd = max(cursor, range.lowerBound)
        pieces.append((
          String(decoding: units[cursor..<pieceEnd], as: UTF16.self),
          cursor..<pieceEnd
        ))
        cursor = max(cursor, range.upperBound)
      }
      pieces.append((
        String(decoding: units[cursor..<units.count], as: UTF16.self),
        cursor..<units.count
      ))
      return pieces
    }

    let rawPieces = splitPieces(in: sliceRaw, markers: relevantRawGaps)
    let rawPieceData: [(strippedRaw: String, spans: [TranscriptTimingSidecar.Span])] = rawPieces.map {
      piece in
      let (strippedPieceRaw, survivingPiece) = MeetingGapMarker.stripMarkersPreservingSpeech(
        in: piece.text)
      let spans = remapMeetingSpans(
        allSpans, turnBaseLower: turnBaseLower + piece.utf16Range.lowerBound,
        turnUpper: turnBaseLower + piece.utf16Range.upperBound, survivingRanges: survivingPiece,
        mediaEndMs: mediaEndMs)
      return (strippedPieceRaw, spans)
    }

    func legacyPreGapSlotEnd(curStart s: Int, gs: Int, ge: Int?) -> Int? {
      let strictEnd = min(bounds.endMs, gs)
      if strictEnd > s { return strictEnd }
      guard s < gs + 1_000 else { return nil }
      let upper = min(bounds.endMs, gs + 999)
      if let ge, ge == gs, bounds.endMs <= gs + 999, bounds.endMs - s >= 2 {
        return s + (bounds.endMs - s) / 2
      }
      return upper > s ? upper : nil
    }

    var slots: [(startMs: Int, endMs: Int)?] = []
    var forbiddenGaps: [(startMs: Int, endMs: Int)] = []
    var curStart: Int? = bounds.startMs
    for (idx, entry) in matchedGaps.enumerated() {
      let hasPreSpeech =
        !rawPieceData[idx].strippedRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      if let exact = entry.exact {
        let slotEnd = min(bounds.endMs, exact.startMs)
        if let s = curStart, slotEnd > s {
          slots.append((s, slotEnd))
        } else {
          slots.append(nil)
        }
        let exactEnd = exact.endMs ?? bounds.endMs
        if exactEnd > exact.startMs {
          forbiddenGaps.append((exact.startMs, exactEnd))
        }
        curStart = exact.endMs.map { max(bounds.startMs, $0) }
      } else {
        switch entry.parsed {
        case .bounded(let gs, let ge, _):
          let preEnd = curStart.flatMap { s in
            hasPreSpeech ? legacyPreGapSlotEnd(curStart: s, gs: gs, ge: ge) : nil
          }
          if let s = curStart, let preEnd, preEnd > s {
            slots.append((s, preEnd))
          } else {
            slots.append(nil)
          }
          let gapStart = max(gs, preEnd ?? gs)
          let gapEnd = min(bounds.endMs, ge)
          if gapEnd > gapStart {
            forbiddenGaps.append((gapStart, gapEnd))
          }
          curStart = max(bounds.startMs, ge, preEnd ?? bounds.startMs)
        case .from(let gs, _):
          let preEnd = curStart.flatMap { s in
            hasPreSpeech ? legacyPreGapSlotEnd(curStart: s, gs: gs, ge: nil) : nil
          }
          if let s = curStart, let preEnd, preEnd > s {
            slots.append((s, preEnd))
          } else {
            slots.append(nil)
          }
          let gapStart = max(gs, preEnd ?? gs)
          if bounds.endMs > gapStart {
            forbiddenGaps.append((gapStart, bounds.endMs))
          }
          curStart = nil
        }
      }
    }
    if let s = curStart, bounds.endMs > s {
      slots.append((s, bounds.endMs))
    } else {
      slots.append(nil)
    }

    let selectedGaps = MeetingGapMarker.parseMarkers(in: candidateSelected).filter { gap in
      switch gap {
      case .bounded(let gs, let ge, _):
        return ge + 1_000 > bounds.startMs && gs < bounds.endMs
      case .from(let gs, _): return gs < bounds.endMs
      }
    }
    let identifiable = isIdentifiableSpeakerID(turn.speakerId)

    func clipSpans(
      _ spans: [TranscriptTimingSidecar.Span], to slot: (startMs: Int, endMs: Int)
    ) -> [TranscriptTimingSidecar.Span] {
      spans.compactMap { span in
        let start = max(slot.startMs, span.startMs)
        let end = min(slot.endMs, span.endMs)
        guard end > start else { return nil }
        if start == span.startMs && end == span.endMs { return span }
        return TranscriptTimingSidecar.Span(
          utf16Start: span.utf16Start, utf16End: span.utf16End,
          startMs: start, endMs: end, provenance: span.provenance, trackID: span.trackID,
          endEstimatedFromNextOnset: span.endEstimatedFromNextOnset,
          estimatedEndAnchorStartMs: span.estimatedEndAnchorStartMs)
      }
    }

    func clipSpanEdges(
      _ spans: [TranscriptTimingSidecar.Span], avoiding forbiddenGaps: [(startMs: Int, endMs: Int)]
    ) -> [TranscriptTimingSidecar.Span] {
      guard !forbiddenGaps.isEmpty else { return spans }
      return spans.compactMap { span in
        var start = span.startMs
        var end = span.endMs
        for gap in forbiddenGaps {
          if start < gap.startMs && end > gap.startMs && end <= gap.endMs {
            end = gap.startMs
          } else if start >= gap.startMs && start < gap.endMs && end > gap.endMs {
            start = gap.endMs
          }
        }
        guard end > start else { return nil }
        if start == span.startMs && end == span.endMs { return span }
        return TranscriptTimingSidecar.Span(
          utf16Start: span.utf16Start, utf16End: span.utf16End,
          startMs: start, endMs: end, provenance: span.provenance, trackID: span.trackID,
          endEstimatedFromNextOnset: span.endEstimatedFromNextOnset,
          estimatedEndAnchorStartMs: span.estimatedEndAnchorStartMs)
      }
    }

    func gapsMatchTimestamps(
      _ lhs: MeetingGapMarker.ParsedGap, _ rhs: MeetingGapMarker.ParsedGap
    ) -> Bool {
      switch (lhs, rhs) {
      case (.bounded(let ls, let le, _), .bounded(let rs, let re, _)):
        return ls == rs && le == re
      case (.from(let ls, _), .from(let rs, _)):
        return ls == rs
      default:
        return false
      }
    }

    func selectedPiecesAlignWithRaw(strippedSelectedPieces: [String]) -> Bool {
      guard zip(selectedGaps, relevantRawGaps).allSatisfy(gapsMatchTimestamps),
        rawPieceData.count == strippedSelectedPieces.count
      else {
        return false
      }
      if candidateSelected.utf16.elementsEqual(sliceRaw.utf16) {
        return true
      }
      for idx in rawPieceData.indices {
        if containsSpeechScalar(rawPieceData[idx].strippedRaw)
          != containsSpeechScalar(strippedSelectedPieces[idx])
        {
          return false
        }
      }
      guard rawPieceData.count > 1 else { return true }

      var sentinelPrefix = "ewgapmarker"
      while sliceRaw.contains(sentinelPrefix) || candidateSelected.contains(sentinelPrefix) {
        sentinelPrefix += "x"
      }

      func buildJoined(
        pieces: [String]
      ) -> (text: String, pieceRanges: [Range<Int>], sentinelRanges: [Range<Int>]) {
        var joined = ""
        var offset = 0
        var pieceRanges: [Range<Int>] = []
        var sentinelRanges: [Range<Int>] = []
        pieceRanges.reserveCapacity(pieces.count)
        sentinelRanges.reserveCapacity(max(0, pieces.count - 1))
        for (idx, piece) in pieces.enumerated() {
          if idx > 0 {
            let tag = "\(sentinelPrefix)\(idx - 1)q"
            joined += " "
            offset += 1
            let tagStart = offset
            joined += tag
            offset += tag.utf16.count
            sentinelRanges.append(tagStart..<offset)
            joined += " "
            offset += 1
          }
          let pStart = offset
          joined += piece
          offset += piece.utf16.count
          pieceRanges.append(pStart..<offset)
        }
        return (joined, pieceRanges, sentinelRanges)
      }

      let rawBuilt = buildJoined(pieces: rawPieceData.map(\.strippedRaw))
      let selBuilt = buildJoined(pieces: strippedSelectedPieces)
      guard
        let alignment = boundedWordDiffAlignment(
          original: rawBuilt.text, cleaned: selBuilt.text, language: language)
      else {
        return false
      }

      enum JoinedRegion: Hashable {
        case piece(Int)
        case sentinel(Int)
      }
      func overlaps(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
        max(a.lowerBound, b.lowerBound) < min(a.upperBound, b.upperBound)
      }
      func overlappingRegions(
        _ range: Range<Int>, pieceRanges: [Range<Int>], sentinelRanges: [Range<Int>]
      ) -> Set<JoinedRegion> {
        guard !range.isEmpty else { return [] }
        var out: Set<JoinedRegion> = []
        for (idx, r) in pieceRanges.enumerated() where overlaps(range, r) {
          out.insert(.piece(idx))
        }
        for (idx, r) in sentinelRanges.enumerated() where overlaps(range, r) {
          out.insert(.sentinel(idx))
        }
        return out
      }
      func overlappingPieces(_ range: Range<Int>, in pieceRanges: [Range<Int>]) -> [Int] {
        guard !range.isEmpty else { return [] }
        return pieceRanges.indices.filter { overlaps(range, pieceRanges[$0]) }
      }

      for eq in alignment.equalSpans {
        let origRegions = overlappingRegions(
          eq.originalRange, pieceRanges: rawBuilt.pieceRanges,
          sentinelRanges: rawBuilt.sentinelRanges)
        let cleanRegions = overlappingRegions(
          eq.cleanedRange, pieceRanges: selBuilt.pieceRanges,
          sentinelRanges: selBuilt.sentinelRanges)
        if origRegions != cleanRegions {
          return false
        }
      }

      let locale = language.map { Locale(identifier: $0) }
      func speechKeyCounts(in text: String, range: Range<Int>) -> [String: Int] {
        guard !range.isEmpty else { return [:] }
        let utf16 = Array(text.utf16)
        let lo = max(0, min(range.lowerBound, utf16.count))
        let hi = max(lo, min(range.upperBound, utf16.count))
        guard lo < hi else { return [:] }
        let slice = String(decoding: utf16[lo..<hi], as: UTF16.self)
        var counts: [String: Int] = [:]
        for token in fineAlignmentTokens(in: slice, locale: locale) where token.isSpeech {
          counts[token.key, default: 0] += 1
        }
        return counts
      }

      var deletedKeysByPiece: [Int: Set<String>] = [:]
      var insertedKeysByPiece: [Int: Set<String>] = [:]
      for ch in alignment.changes {
        if rawBuilt.sentinelRanges.contains(where: { overlaps(ch.originalRange, $0) })
          || selBuilt.sentinelRanges.contains(where: { overlaps(ch.cleanedRange, $0) })
        {
          return false
        }
        let origPieces = overlappingPieces(ch.originalRange, in: rawBuilt.pieceRanges)
        let cleanPieces = overlappingPieces(ch.cleanedRange, in: selBuilt.pieceRanges)
        if !origPieces.isEmpty && !cleanPieces.isEmpty {
          guard origPieces.count == 1, origPieces == cleanPieces else { return false }
        }
        let rawCounts = speechKeyCounts(in: rawBuilt.text, range: ch.originalRange)
        let cleanCounts = speechKeyCounts(in: selBuilt.text, range: ch.cleanedRange)
        if let op = origPieces.first {
          for (key, rCount) in rawCounts where rCount > (cleanCounts[key] ?? 0) {
            deletedKeysByPiece[op, default: []].insert(key)
          }
        }
        if let cp = cleanPieces.first {
          for (key, cCount) in cleanCounts where cCount > (rawCounts[key] ?? 0) {
            insertedKeysByPiece[cp, default: []].insert(key)
          }
        }
      }

      for (delPiece, delKeys) in deletedKeysByPiece {
        for (insPiece, insKeys) in insertedKeysByPiece where insPiece != delPiece {
          if !delKeys.isDisjoint(with: insKeys) {
            return false
          }
        }
      }
      return true
    }

    if selectedGaps.count == relevantRawGaps.count {
      let selectedPieces = splitPieces(in: candidateSelected, markers: selectedGaps)
      let strippedSelectedPieces = selectedPieces.map {
        MeetingGapMarker.stripMarkersPreservingSpeech(in: $0.text).0
      }
      if selectedPiecesAlignWithRaw(strippedSelectedPieces: strippedSelectedPieces) {
        var out: [Passage] = []
        for idx in 0..<selectedPieces.count {
          let strippedPieceSelected = strippedSelectedPieces[idx]
          let trimmed = strippedPieceSelected.trimmingCharacters(in: .whitespacesAndNewlines)
          guard !trimmed.isEmpty else { continue }
          let data = rawPieceData[idx]
          let slot = idx < slots.count ? slots[idx] : nil
          let clippedSpans = slot.map { clipSpans(data.spans, to: $0) } ?? []
          out.append(
            Passage(
              rawText: data.strippedRaw, selectedText: strippedPieceSelected,
              rawSpans: clippedSpans,
              speakerName: speakerName, speakerKey: turn.speakerId,
              isIdentifiableSpeaker: identifiable,
              turnStartMs: slot?.startMs, turnEndMs: slot?.endMs,
              defaultTrackID: clippedSpans.first?.trackID ?? data.spans.first?.trackID
                ?? defaultTrack,
              forbiddenGaps: forbiddenGaps))
        }
        return out.isEmpty ? nil : out
      }
    }

    // AI polish removed or rewrote markers: isolate into the single raw side if only one side had
    // speech; otherwise permit export only if every non-empty side is completely covered by spans.
    let nonEmptyRawIndices = rawPieceData.indices.filter {
      !rawPieceData[$0].strippedRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    if nonEmptyRawIndices.count == 1, let singleIdx = nonEmptyRawIndices.first,
      let slot = slots[singleIdx]
    {
      let data = rawPieceData[singleIdx]
      let clippedSpans = clipSpans(data.spans, to: slot)
      return [
        Passage(
          rawText: data.strippedRaw, selectedText: strippedSelected, rawSpans: clippedSpans,
          speakerName: speakerName, speakerKey: turn.speakerId, isIdentifiableSpeaker: identifiable,
          turnStartMs: slot.startMs, turnEndMs: slot.endMs,
          defaultTrackID: clippedSpans.first?.trackID ?? data.spans.first?.trackID ?? defaultTrack,
          forbiddenGaps: forbiddenGaps)
      ]
    }
    let allSectionsSpanned =
      !nonEmptyRawIndices.isEmpty
      && nonEmptyRawIndices.allSatisfy { idx in
        hasCompleteSpeechSpanCoverage(in: rawPieceData[idx].strippedRaw, spans: rawPieceData[idx].spans)
      }
    if allSectionsSpanned {
      let clippedMappedSpans = clipSpanEdges(mappedSpans, avoiding: forbiddenGaps)
      return [
        Passage(
          rawText: strippedRaw, selectedText: strippedSelected, rawSpans: clippedMappedSpans,
          speakerName: speakerName, speakerKey: turn.speakerId, isIdentifiableSpeaker: identifiable,
          turnStartMs: nil, turnEndMs: nil,
          defaultTrackID: clippedMappedSpans.first?.trackID ?? mappedSpans.first?.trackID ?? defaultTrack,
          forbiddenGaps: forbiddenGaps)
      ]
    }
    return [
      Passage(
        rawText: strippedSelected, selectedText: strippedSelected, rawSpans: [],
        speakerName: speakerName, speakerKey: turn.speakerId, isIdentifiableSpeaker: identifiable,
        turnStartMs: nil, turnEndMs: nil, defaultTrackID: defaultTrack)
    ]
  }

  private static func hasCompleteSpeechSpanCoverage(
    in text: String, spans: [TranscriptTimingSidecar.Span]
  ) -> Bool {
    guard !spans.isEmpty else { return false }
    let sortedRanges = spans.compactMap { span -> Range<Int>? in
      guard span.utf16Start < span.utf16End else { return nil }
      return span.utf16Start..<span.utf16End
    }.sorted {
      if $0.lowerBound != $1.lowerBound { return $0.lowerBound < $1.lowerBound }
      return $0.upperBound < $1.upperBound
    }
    var merged: [Range<Int>] = []
    merged.reserveCapacity(sortedRanges.count)
    for range in sortedRanges {
      if let last = merged.last, range.lowerBound <= last.upperBound {
        if range.upperBound > last.upperBound {
          merged[merged.count - 1] = last.lowerBound..<range.upperBound
        }
      } else {
        merged.append(range)
      }
    }
    guard !merged.isEmpty else { return false }
    let tokens = subdivideTokensAtAnchorBoundaries(
      tokenize(text), in: text, anchorRanges: merged)
    var spanIdx = 0
    for token in tokens where token.isSpeech {
      while spanIdx < merged.count && merged[spanIdx].upperBound <= token.utf16Range.lowerBound {
        spanIdx += 1
      }
      guard spanIdx < merged.count && merged[spanIdx].lowerBound < token.utf16Range.upperBound else {
        return false
      }
    }
    return true
  }

  private static func firstSpanIndex(
    in spans: [TranscriptTimingSidecar.Span], intersectingLower lower: Int
  ) -> Int {
    var lo = 0
    var hi = spans.count
    while lo < hi {
      let mid = lo + (hi - lo) / 2
      if spans[mid].utf16End <= lower {
        lo = mid + 1
      } else {
        hi = mid
      }
    }
    return lo
  }

  private static func sliceSpans(
    _ spans: [TranscriptTimingSidecar.Span], lower: Int, upper: Int, mediaEndMs: Int?
  ) -> [TranscriptTimingSidecar.Span] {
    var result: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    var idx = firstSpanIndex(in: spans, intersectingLower: lower)
    while idx < spans.count && spans[idx].utf16Start < upper {
      let span = spans[idx]
      idx += 1
      let localStart = max(max(span.utf16Start, lower) - lower, cursor)
      let localEnd = min(span.utf16End, upper) - lower
      guard localStart < localEnd, let bounds = clampedBounds(span.startMs, span.endMs, mediaEndMs: mediaEndMs)
      else { continue }
      result.append(
        TranscriptTimingSidecar.Span(
          utf16Start: localStart, utf16End: localEnd, startMs: bounds.startMs,
          endMs: bounds.endMs, provenance: span.provenance, trackID: span.trackID,
          endEstimatedFromNextOnset: span.endEstimatedFromNextOnset,
          estimatedEndAnchorStartMs: span.estimatedEndAnchorStartMs))
      cursor = localEnd
    }
    return result
  }

  private static func remapMeetingSpans(
    _ spans: [TranscriptTimingSidecar.Span], turnBaseLower: Int, turnUpper: Int,
    survivingRanges: [(original: Range<Int>, stripped: Range<Int>)], mediaEndMs: Int?
  ) -> [TranscriptTimingSidecar.Span] {
    guard !survivingRanges.isEmpty else { return [] }
    var result: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    var idx = firstSpanIndex(in: spans, intersectingLower: turnBaseLower)
    while idx < spans.count && spans[idx].utf16Start < turnUpper {
      let span = spans[idx]
      idx += 1
      guard let bounds = clampedBounds(span.startMs, span.endMs, mediaEndMs: mediaEndMs) else {
        continue
      }
      let sliceStart = max(span.utf16Start, turnBaseLower) - turnBaseLower
      let sliceEnd = min(span.utf16End, turnUpper) - turnBaseLower
      var intersections: [(strippedRange: Range<Int>, weight: Int)] = []
      var totalWeight = 0
      for pair in survivingRanges {
        let overlapStart = max(sliceStart, pair.original.lowerBound)
        let overlapEnd = min(sliceEnd, pair.original.upperBound)
        guard overlapStart < overlapEnd else { continue }
        let strippedStart = max(
          pair.stripped.lowerBound + (overlapStart - pair.original.lowerBound), cursor)
        let strippedEnd = pair.stripped.lowerBound + (overlapEnd - pair.original.lowerBound)
        guard strippedStart < strippedEnd else { continue }
        let weight = overlapEnd - overlapStart
        intersections.append((strippedStart..<strippedEnd, weight))
        totalWeight += weight
      }
      guard !intersections.isEmpty else { continue }
      let spanDuration = bounds.endMs - bounds.startMs
      if intersections.count == 1 || spanDuration < intersections.count || totalWeight <= 0 {
        let first = intersections[0]
        let last = intersections[intersections.count - 1]
        let mergedRange = first.strippedRange.lowerBound..<last.strippedRange.upperBound
        result.append(
          TranscriptTimingSidecar.Span(
            utf16Start: mergedRange.lowerBound, utf16End: mergedRange.upperBound,
            startMs: bounds.startMs, endMs: bounds.endMs, provenance: span.provenance,
            trackID: span.trackID, endEstimatedFromNextOnset: span.endEstimatedFromNextOnset,
            estimatedEndAnchorStartMs: span.estimatedEndAnchorStartMs))
        cursor = mergedRange.upperBound
      } else {
        var acc = 0
        for (idx, piece) in intersections.enumerated() {
          let rawS = bounds.startMs + (spanDuration * acc) / totalWeight
          acc += piece.weight
          let rawE =
            idx == intersections.count - 1
            ? bounds.endMs : bounds.startMs + (spanDuration * acc) / totalWeight
          let s = min(rawS, max(bounds.startMs, bounds.endMs - 1))
          let e = max(s + 1, min(bounds.endMs, rawE))
          let isLastPiece = idx == intersections.count - 1
          result.append(
            TranscriptTimingSidecar.Span(
              utf16Start: piece.strippedRange.lowerBound, utf16End: piece.strippedRange.upperBound,
              startMs: s, endMs: e, provenance: span.provenance, trackID: span.trackID,
              endEstimatedFromNextOnset: isLastPiece ? span.endEstimatedFromNextOnset : nil,
              estimatedEndAnchorStartMs: isLastPiece ? span.estimatedEndAnchorStartMs : nil))
          cursor = piece.strippedRange.upperBound
        }
      }
    }
    return result
  }

  // MARK: - Tokenization & Timing Placement

  private struct TextToken {
    let text: String
    let utf16Range: Range<Int>
    let nonWhitespaceCount: Int
    let isSpeech: Bool
    let endsSentence: Bool
    let endsClause: Bool
    let attachedToPrevious: Bool
  }

  fileprivate struct TimedUnit: Sendable {
    var text: String
    var startMs: Int
    var endMs: Int
    let provenance: TranscriptTimingSidecar.Provenance
    let trackID: UInt8?
    let passageIndex: Int
    let speakerKey: String
    let speakerName: String?
    let endsSentence: Bool
    let endsClause: Bool
    let attachedToPrevious: Bool
    let isAttachedPunctuation: Bool
    var endEstimatedFromNextOnset: Bool = false
    var estimatedEndAnchorStartMs: Int? = nil
  }

  private static func isCJKSentenceTerminator(_ ch: Character) -> Bool {
    ch == "。" || ch == "！" || ch == "？"
  }

  private static func isClosingWrapper(_ ch: Character) -> Bool {
    switch ch {
    case "\"", "'", "”", "’", ")", "]", "»", "」", "』", "）", "】", "》":
      return true
    default:
      return false
    }
  }

  private static func tokenize(_ text: String) -> [TextToken] {
    var tokens: [TextToken] = []
    let utf16 = text.utf16
    var currentStart: String.Index?
    var attachedToPrevious = false
    var index = text.startIndex
    while index < text.endIndex {
      let ch = text[index]
      if ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
        if let start = currentStart {
          appendToken(
            from: text, range: start..<index, utf16: utf16,
            attachedToPrevious: attachedToPrevious, into: &tokens)
          currentStart = nil
        }
        attachedToPrevious = false
        index = text.index(after: index)
        continue
      }

      if currentStart == nil {
        currentStart = index
      }

      if isCJKSentenceTerminator(ch) {
        var next = text.index(after: index)
        while next < text.endIndex
          && (isCJKSentenceTerminator(text[next]) || isClosingWrapper(text[next]))
        {
          next = text.index(after: next)
        }
        if let start = currentStart {
          appendToken(
            from: text, range: start..<next, utf16: utf16,
            attachedToPrevious: attachedToPrevious, into: &tokens)
          currentStart = nil
          attachedToPrevious =
            next < text.endIndex
            && !text[next].unicodeScalars.allSatisfy {
              CharacterSet.whitespacesAndNewlines.contains($0)
            }
        }
        index = next
        continue
      }

      index = text.index(after: index)
    }
    if let start = currentStart {
      appendToken(
        from: text, range: start..<text.endIndex, utf16: utf16,
        attachedToPrevious: attachedToPrevious, into: &tokens)
    }
    return tokens
  }

  private static func appendToken(
    from text: String, range: Range<String.Index>, utf16: String.UTF16View,
    attachedToPrevious: Bool = false, into tokens: inout [TextToken]
  ) {
    let clean = String(text[range])
    let lower = utf16.distance(from: text.startIndex, to: range.lowerBound)
    let upper = utf16.distance(from: text.startIndex, to: range.upperBound)
    guard !clean.isEmpty, lower < upper else { return }
    let speech = containsSpeechScalar(clean)
    let endsSentence = endsWithCharacter(clean, in: ".?!…。？！")
    let endsClause = endsSentence || endsWithCharacter(clean, in: ",;:、，；")
    tokens.append(
      TextToken(
        text: clean, utf16Range: lower..<upper, nonWhitespaceCount: upper - lower, isSpeech: speech,
        endsSentence: endsSentence, endsClause: endsClause, attachedToPrevious: attachedToPrevious))
  }

  private static func alignedCharacterIndex(utf16Offset: Int, in text: String) -> String.Index {
    let utf16 = text.utf16
    let clamped = max(0, min(utf16Offset, utf16.count))
    let utf16Idx = utf16.index(utf16.startIndex, offsetBy: clamped)
    if let exact = String.Index(utf16Idx, within: text) {
      return exact == text.endIndex
        ? text.endIndex : text.rangeOfComposedCharacterSequence(at: exact).lowerBound
    }
    var step = utf16Idx
    while step > utf16.startIndex {
      step = utf16.index(before: step)
      if let valid = String.Index(step, within: text) {
        return valid == text.endIndex
          ? text.endIndex : text.rangeOfComposedCharacterSequence(at: valid).lowerBound
      }
    }
    return text.startIndex
  }

  /// Splits contiguous space-free tokens (for example CJK runs) along timing anchor boundaries so
  /// each timed span keeps its own token slice instead of collapsing onto a single anchor.
  private static func subdivideTokensAtAnchorBoundaries(
    _ tokens: [TextToken], in text: String, anchorRanges: [Range<Int>]
  ) -> [TextToken] {
    guard !tokens.isEmpty, !anchorRanges.isEmpty else { return tokens }
    var boundaryOffsets: [Int] = []
    boundaryOffsets.reserveCapacity(anchorRanges.count * 2)
    for range in anchorRanges {
      boundaryOffsets.append(range.lowerBound)
      boundaryOffsets.append(range.upperBound)
    }
    let sortedCuts = Array(Set(boundaryOffsets)).sorted()
    let utf16 = text.utf16

    var result: [TextToken] = []
    result.reserveCapacity(tokens.count)
    var cutCursor = 0
    for token in tokens {
      while cutCursor < sortedCuts.count && sortedCuts[cutCursor] <= token.utf16Range.lowerBound {
        cutCursor += 1
      }
      var probe = cutCursor
      var interiorOffsets: [Int] = []
      while probe < sortedCuts.count && sortedCuts[probe] < token.utf16Range.upperBound {
        interiorOffsets.append(sortedCuts[probe])
        probe += 1
      }
      guard !interiorOffsets.isEmpty else {
        result.append(token)
        continue
      }

      let startIdx = alignedCharacterIndex(utf16Offset: token.utf16Range.lowerBound, in: text)
      let endIdx = alignedCharacterIndex(utf16Offset: token.utf16Range.upperBound, in: text)
      guard startIdx < endIdx else {
        result.append(token)
        continue
      }

      var boundaries: [String.Index] = [startIdx]
      for offset in interiorOffsets {
        let cutIdx = alignedCharacterIndex(utf16Offset: offset, in: text)
        if cutIdx > boundaries.last! && cutIdx < endIdx {
          boundaries.append(cutIdx)
        }
      }
      boundaries.append(endIdx)
      if boundaries.count <= 2 {
        result.append(token)
        continue
      }
      for pieceIndex in 0..<(boundaries.count - 1) {
        let segRange = boundaries[pieceIndex]..<boundaries[pieceIndex + 1]
        let attached = pieceIndex == 0 ? token.attachedToPrevious : true
        appendToken(
          from: text, range: segRange, utf16: utf16, attachedToPrevious: attached, into: &result)
      }
    }
    return result
  }

  private static func containsSpeechScalar(_ string: String) -> Bool {
    string.unicodeScalars.contains {
      CharacterSet.alphanumerics.contains($0) || isCJK($0)
    }
  }

  private static func endsWithCharacter(_ string: String, in setString: String) -> Bool {
    let closers = Set("\"'”’)]»」』")
    let targets = Set(setString)
    for ch in string.reversed() {
      if closers.contains(ch) { continue }
      return targets.contains(ch)
    }
    return false
  }

  private static func hasUnboundedUntimedSpeech(
    in text: String, spans: [TranscriptTimingSidecar.Span]
  ) -> Bool {
    guard let firstSpan = spans.first, let lastSpan = spans.last else { return true }
    let tokens = subdivideTokensAtAnchorBoundaries(
      tokenize(text), in: text, anchorRanges: spans.map { $0.utf16Start..<$0.utf16End })
    for token in tokens where token.isSpeech {
      if token.utf16Range.upperBound <= firstSpan.utf16Start
        || token.utf16Range.lowerBound >= lastSpan.utf16End
      {
        return true
      }
    }
    return false
  }

  private static func placeUnits(
    for passage: Passage, passageIndex: Int, language: String?, mediaEndMs: Int?
  ) -> Result<[TimedUnit], SubtitleUnavailableReason> {
    let tokens = tokenize(passage.selectedText)
    guard !tokens.isEmpty else { return .success([]) }

    let fallbackReason: SubtitleUnavailableReason =
      passage.hasUsableTurnBounds ? .missingOrInvalidTiming : .missingOrInvalidTiming

    if passage.rawSpans.isEmpty {
      guard let s = passage.turnStartMs, let e = passage.turnEndMs else {
        return .failure(fallbackReason)
      }
      return .success(
        splitAndDistributeTokens(
          tokens, startMs: s, endMs: e, provenance: .estimated, trackID: passage.defaultTrackID,
          passageIndex: passageIndex, speakerKey: passage.speakerKey,
          speakerName: passage.speakerName))
    }

    if passage.selectedText.utf16.elementsEqual(passage.rawText.utf16) {
      return placeExactRawTokens(
        tokens: tokens, spans: passage.rawSpans, passage: passage, passageIndex: passageIndex,
        mediaEndMs: mediaEndMs)
    }

    return placeCleanedTokens(
      tokens: tokens, passage: passage, passageIndex: passageIndex, language: language,
      mediaEndMs: mediaEndMs)
  }

  private struct AnchorInterval {
    let utf16Range: Range<Int>
    let startMs: Int
    let endMs: Int
    let provenance: TranscriptTimingSidecar.Provenance
    let trackID: UInt8?
    var endEstimatedFromNextOnset: Bool = false
    var estimatedEndAnchorStartMs: Int? = nil
  }

  private static func placeExactRawTokens(
    tokens: [TextToken], spans rawSpans: [TranscriptTimingSidecar.Span], passage: Passage,
    passageIndex: Int, mediaEndMs: Int?
  ) -> Result<[TimedUnit], SubtitleUnavailableReason> {
    let spans = clampRawWordSpansAcrossPauses(rawSpans).spans
    let anchors = spans.map {
      AnchorInterval(
        utf16Range: $0.utf16Start..<$0.utf16End, startMs: $0.startMs, endMs: $0.endMs,
        provenance: $0.provenance, trackID: $0.trackID,
        endEstimatedFromNextOnset: $0.endEstimatedFromNextOnset == true,
        estimatedEndAnchorStartMs: $0.estimatedEndAnchorStartMs)
    }
    switch resolveTokensAgainstAnchors(
      tokens: tokens, anchors: anchors, passage: passage, passageIndex: passageIndex,
      unanchoredReason: .missingOrInvalidTiming, mediaEndMs: mediaEndMs)
    {
    case .success(let units):
      return .success(units)
    case .failure(let reason):
      if let s = passage.turnStartMs, let e = passage.turnEndMs {
        return .success(
          splitAndDistributeTokens(
            tokens, startMs: s, endMs: e, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName))
      }
      return .failure(reason)
    }
  }

  private static func placeCleanedTokens(
    tokens: [TextToken], passage: Passage, passageIndex: Int, language: String?,
    mediaEndMs: Int?
  ) -> Result<[TimedUnit], SubtitleUnavailableReason> {
    let clampedSpans = clampRawWordSpansAcrossPauses(passage.rawSpans).spans
    let genuineSpans = clampedSpans.filter { $0.provenance != .estimated }
    guard !genuineSpans.isEmpty else {
      if let s = passage.turnStartMs, let e = passage.turnEndMs {
        return .success(
          splitAndDistributeTokens(
            tokens, startMs: s, endMs: e, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName))
      }
      return .failure(.cleanedTimingUnavailable)
    }

    guard
      let alignment = boundedWordDiffAlignment(
        original: passage.rawText, cleaned: passage.selectedText, language: language)
    else {
      if let s = passage.turnStartMs, let e = passage.turnEndMs {
        return .success(
          splitAndDistributeTokens(
            tokens, startMs: s, endMs: e, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName))
      }
      return .failure(.cleanedTimingUnavailable)
    }

    let totalNonWS = tokens.reduce(0) { $0 + $1.nonWhitespaceCount }
    guard totalNonWS > 0 else { return .success([]) }

    let mappedGenuineRanges = mapSpansThroughEqualSpans(genuineSpans, equalSpans: alignment.equalSpans)
    let keyMatchedRanges = keyMatchedGenuineChangeRanges(
      changes: alignment.changes, original: passage.rawText, cleaned: passage.selectedText,
      genuineSpans: genuineSpans, language: language)
    let anchoredNonWS = countNonWhitespaceUnits(
      in: passage.selectedText,
      coveredBy: mappedGenuineRanges.map(\.utf16Range) + keyMatchedRanges)
    guard anchoredNonWS * 10 >= totalNonWS * 3 else {
      if let s = passage.turnStartMs, let e = passage.turnEndMs {
        return .success(
          splitAndDistributeTokens(
            tokens, startMs: s, endMs: e, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName))
      }
      return .failure(.cleanedTimingUnavailable)
    }

    // Build all anchors from clamped EqualSpans plus linear-time WordDiff.Changes split across
    // any Parakeet pause gaps so punctuation/case edits never pull later cues into a pause.
    var allAnchors = mapSpansThroughEqualSpans(clampedSpans, equalSpans: alignment.equalSpans)
    let rawSpanRanges = clampedSpans.map { $0.utf16Start..<$0.utf16End }
    let rawTokens = subdivideTokensAtAnchorBoundaries(
      tokenize(passage.rawText), in: passage.rawText, anchorRanges: rawSpanRanges)
    let nonWSPrefix = buildNonWSUTF16Prefix(in: passage.rawText)

    var spanCursor = 0
    var tokCursor = 0
    var cleanTokCursor = 0
    for change in alignment.changes where !change.cleanedRange.isEmpty {
      guard !change.originalRange.isEmpty else { continue }
      let origLower = change.originalRange.lowerBound
      let origUpper = change.originalRange.upperBound

      while spanCursor < clampedSpans.count && clampedSpans[spanCursor].utf16End <= origLower {
        spanCursor += 1
      }
      var overlappingRaw: [TranscriptTimingSidecar.Span] = []
      var probeSpan = spanCursor
      while probeSpan < clampedSpans.count && clampedSpans[probeSpan].utf16Start < origUpper {
        overlappingRaw.append(clampedSpans[probeSpan])
        probeSpan += 1
      }
      guard !overlappingRaw.isEmpty else { continue }

      while tokCursor < rawTokens.count && rawTokens[tokCursor].utf16Range.upperBound <= origLower {
        tokCursor += 1
      }
      var totalChangeUnits = 0
      var coveredChangeUnits = 0
      var probeTok = tokCursor
      while probeTok < rawTokens.count && rawTokens[probeTok].utf16Range.lowerBound < origUpper {
        let tok = rawTokens[probeTok]
        probeTok += 1
        guard tok.isSpeech else { continue }
        let lo = max(tok.utf16Range.lowerBound, origLower)
        let hi = min(tok.utf16Range.upperBound, origUpper)
        guard lo < hi else { continue }
        let sliceUnits = nonWSPrefix[hi] - nonWSPrefix[lo]
        totalChangeUnits += sliceUnits
        if overlappingRaw.contains(where: { $0.utf16Start <= lo && $0.utf16End >= hi }) {
          coveredChangeUnits += sliceUnits
        }
      }
      guard totalChangeUnits > 0, coveredChangeUnits == totalChangeUnits else { continue }

      // Group `overlappingRaw` into pause-contiguous bursts so a single multi-word edit spanning a
      // Parakeet pause splits its anchor timestamps around the pause rather than bridging over it.
      var bursts:
        [(
          startMs: Int, endMs: Int, provenance: TranscriptTimingSidecar.Provenance, trackID: UInt8?,
          weight: Int, endEstimatedFromNextOnset: Bool, estimatedEndAnchorStartMs: Int?
        )] = []
      for span in overlappingRaw {
        let w = max(1, span.utf16End - span.utf16Start)
        if let last = bursts.last,
          span.startMs - last.endMs < pauseBreakGapMs
        {
          let prov: TranscriptTimingSidecar.Provenance =
            (last.provenance == .segment || span.provenance == .segment) ? .segment : last.provenance
          let estimated =
            prov == .word
            && (span.endMs >= last.endMs
              ? (span.endEstimatedFromNextOnset == true) : last.endEstimatedFromNextOnset)
          let estimatedAnchor: Int? =
            estimated
            ? (span.endMs >= last.endMs
              ? (span.estimatedEndAnchorStartMs ?? span.startMs)
              : last.estimatedEndAnchorStartMs)
            : nil
          bursts[bursts.count - 1] = (
            startMs: min(last.startMs, span.startMs),
            endMs: max(last.endMs, span.endMs),
            provenance: prov,
            trackID: last.trackID ?? span.trackID,
            weight: last.weight + w,
            endEstimatedFromNextOnset: estimated,
            estimatedEndAnchorStartMs: estimatedAnchor)
        } else {
          bursts.append((
            startMs: span.startMs, endMs: span.endMs, provenance: span.provenance,
            trackID: span.trackID ?? passage.defaultTrackID, weight: w,
            endEstimatedFromNextOnset: span.endEstimatedFromNextOnset == true,
            estimatedEndAnchorStartMs: span.estimatedEndAnchorStartMs))
        }
      }

      if bursts.count <= 1 {
        guard let b = bursts.first, b.endMs > b.startMs else { continue }
        let anchorProv: TranscriptTimingSidecar.Provenance =
          b.provenance == .word ? .word : (b.provenance == .segment ? .segment : .estimated)
        let isWordEstimated = anchorProv == .word && b.endEstimatedFromNextOnset
        allAnchors.append(
          AnchorInterval(
            utf16Range: change.cleanedRange, startMs: b.startMs, endMs: b.endMs,
            provenance: anchorProv, trackID: b.trackID,
            endEstimatedFromNextOnset: isWordEstimated,
            estimatedEndAnchorStartMs: isWordEstimated ? b.estimatedEndAnchorStartMs : nil))
      } else {
        let cLo = change.cleanedRange.lowerBound
        let cHi = change.cleanedRange.upperBound
        while cleanTokCursor < tokens.count && tokens[cleanTokCursor].utf16Range.upperBound <= cLo {
          cleanTokCursor += 1
        }
        var cleanSlice: [TextToken] = []
        var probeClean = cleanTokCursor
        while probeClean < tokens.count && tokens[probeClean].utf16Range.lowerBound < cHi {
          cleanSlice.append(tokens[probeClean])
          probeClean += 1
        }
        if cleanSlice.count <= 1 {
          guard let first = bursts.first, first.endMs > first.startMs else { continue }
          allAnchors.append(
            AnchorInterval(
              utf16Range: change.cleanedRange, startMs: first.startMs, endMs: first.endMs,
              provenance: .estimated, trackID: first.trackID))
        } else {
          let totalWeight = max(1, bursts.reduce(0) { $0 + $1.weight })
          var assignedStart = 0
          var cumWeight = 0
          for (bIdx, burst) in bursts.enumerated() where assignedStart < cleanSlice.count {
            cumWeight += burst.weight
            let rawEnd =
              bIdx == bursts.count - 1
              ? cleanSlice.count
              : max(assignedStart + 1, min(cleanSlice.count, (cleanSlice.count * cumWeight) / totalWeight))
            let sliceRange = cleanSlice[assignedStart].utf16Range.lowerBound..<cleanSlice[rawEnd - 1].utf16Range.upperBound
            if burst.endMs > burst.startMs {
              let anchorProv: TranscriptTimingSidecar.Provenance =
                burst.provenance == .word ? .word : (burst.provenance == .segment ? .segment : .estimated)
              let isWordEstimated = anchorProv == .word && burst.endEstimatedFromNextOnset
              allAnchors.append(
                AnchorInterval(
                  utf16Range: sliceRange, startMs: burst.startMs, endMs: burst.endMs,
                  provenance: anchorProv, trackID: burst.trackID,
                  endEstimatedFromNextOnset: isWordEstimated,
                  estimatedEndAnchorStartMs: isWordEstimated ? burst.estimatedEndAnchorStartMs : nil))
            }
            assignedStart = rawEnd
          }
        }
      }
    }
    allAnchors.sort {
      if $0.utf16Range.lowerBound != $1.utf16Range.lowerBound {
        return $0.utf16Range.lowerBound < $1.utf16Range.lowerBound
      }
      return $0.utf16Range.upperBound < $1.utf16Range.upperBound
    }

    switch resolveTokensAgainstAnchors(
      tokens: tokens, anchors: allAnchors, passage: passage, passageIndex: passageIndex,
      unanchoredReason: .cleanedTimingUnavailable, mediaEndMs: mediaEndMs)
    {
    case .success(let units):
      return .success(units)
    case .failure(let reason):
      if let s = passage.turnStartMs, let e = passage.turnEndMs {
        return .success(
          splitAndDistributeTokens(
            tokens, startMs: s, endMs: e, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName))
      }
      return .failure(reason)
    }
  }

  /// Runs `WordDiff.alignment` directly when small, or partitions large transcripts across bounded
  /// chunks (whitespace-token shingles first, then fine CJK/sentence-token alignment for unspaced
  /// scripts) without exceeding Myers diff bounds (#5044).
  private static func boundedWordDiffAlignment(
    original: String, cleaned: String, language: String?
  ) -> WordDiff.Alignment? {
    let locale = language.map { Locale(identifier: $0) }
    let origTokens = WordDiff.tokenize(original, locale: locale)
    let cleanTokens = WordDiff.tokenize(cleaned, locale: locale)
    if original.utf16.count <= wordDiffMaxUTF16Units,
      cleaned.utf16.count <= wordDiffMaxUTF16Units,
      origTokens.count <= wordDiffMaxTokensPerSide,
      cleanTokens.count <= wordDiffMaxTokensPerSide
    {
      let rawAlignment = WordDiff.alignment(original: original, cleaned: cleaned, language: language)
      return refineAlignmentChanges(rawAlignment, original: original, cleaned: cleaned, language: language)
    }

    if let chunked = shingleChunkedWordDiffAlignment(
      original: original, cleaned: cleaned, origTokens: origTokens, cleanTokens: cleanTokens,
      language: language)
    {
      return chunked
    }

    return boundedFineTokenAlignment(
      original: original, cleaned: cleaned, locale: locale, language: language)
  }

  private static func shingleChunkedWordDiffAlignment(
    original: String, cleaned: String, origTokens: [WordDiff.Token], cleanTokens: [WordDiff.Token],
    language: String?
  ) -> WordDiff.Alignment? {
    guard origTokens.count >= 3, cleanTokens.count >= 3 else { return nil }

    let origUTF16 = Array(original.utf16)
    let cleanUTF16 = Array(cleaned.utf16)
    var equals: [WordDiff.EqualSpan] = []
    var changes: [WordDiff.Change] = []

    var oIdx = 0
    var cIdx = 0
    var oBase = 0
    var cBase = 0
    let targetStep = 1_000

    while oIdx < origTokens.count && cIdx < cleanTokens.count {
      if Task.isCancelled { return nil }
      let remOCount = origTokens.count - oIdx
      let remCCount = cleanTokens.count - cIdx
      let remOUTF16 = origUTF16.count - oBase
      let remCUTF16 = cleanUTF16.count - cBase
      if remOCount <= wordDiffMaxTokensPerSide && remCCount <= wordDiffMaxTokensPerSide
        && remOUTF16 <= wordDiffMaxUTF16Units && remCUTF16 <= wordDiffMaxUTF16Units
      {
        let subOrig = String(decoding: origUTF16[oBase..<origUTF16.count], as: UTF16.self)
        let subClean = String(decoding: cleanUTF16[cBase..<cleanUTF16.count], as: UTF16.self)
        let sub = WordDiff.alignment(original: subOrig, cleaned: subClean, language: language)
        for eq in sub.equalSpans {
          equals.append(
            WordDiff.EqualSpan(
              originalRange: (oBase + eq.originalRange.lowerBound)..<(oBase + eq.originalRange.upperBound),
              cleanedRange: (cBase + eq.cleanedRange.lowerBound)..<(cBase + eq.cleanedRange.upperBound)))
        }
        for ch in sub.changes {
          changes.append(
            WordDiff.Change(
              originalRange: (oBase + ch.originalRange.lowerBound)..<(oBase + ch.originalRange.upperBound),
              cleanedRange: (cBase + ch.cleanedRange.lowerBound)..<(cBase + ch.cleanedRange.upperBound)))
        }
        break
      }

      var targetO = min(origTokens.count - 3, oIdx + targetStep)
      while targetO > oIdx + 1
        && origTokens[targetO].range.lowerBound - oBase > wordDiffMaxUTF16Units - 2_048
      {
        targetO -= 50
      }
      let pMin = oIdx + 1
      let pLo = max(pMin, targetO - 180)
      let pHi = min(origTokens.count - 3, targetO + 180)
      guard pLo <= pHi else { return nil }

      struct Shingle: Hashable {
        let a: String
        let b: String
        let c: String
      }
      var shinglePos: [Shingle: Int] = [:]
      shinglePos.reserveCapacity(pHi - pLo + 1)
      for p in pLo...pHi {
        guard (origTokens[p].range.lowerBound - oBase) <= wordDiffMaxUTF16Units - 256,
          (p - oIdx) <= wordDiffMaxTokensPerSide - 64
        else { continue }
        let s = Shingle(a: origTokens[p].key, b: origTokens[p + 1].key, c: origTokens[p + 2].key)
        if let existing = shinglePos[s] {
          if abs(p - targetO) < abs(existing - targetO) { shinglePos[s] = p }
        } else {
          shinglePos[s] = p
        }
      }

      let diagC = cIdx + (targetO - oIdx)
      let qLo = max(cIdx + 1, diagC - 350)
      let qHi = min(cleanTokens.count - 3, diagC + 350)
      var bestPair: (p: Int, q: Int, score: Int)?
      if qLo <= qHi {
        for q in qLo...qHi {
          guard (cleanTokens[q].range.lowerBound - cBase) <= wordDiffMaxUTF16Units - 256,
            (q - cIdx) <= wordDiffMaxTokensPerSide - 64
          else { continue }
          let s = Shingle(a: cleanTokens[q].key, b: cleanTokens[q + 1].key, c: cleanTokens[q + 2].key)
          guard let p = shinglePos[s] else { continue }
          let score = abs((p - oIdx) - (q - cIdx)) * 4 + abs(p - targetO)
          if let best = bestPair {
            if score < best.score { bestPair = (p, q, score) }
          } else {
            bestPair = (p, q, score)
          }
        }
      }
      guard let match = bestPair else { return nil }

      let oEnd = origTokens[match.p].range.lowerBound
      let cEnd = cleanTokens[match.q].range.lowerBound
      guard oEnd > oBase, cEnd > cBase else { return nil }
      let subOrig = String(decoding: origUTF16[oBase..<oEnd], as: UTF16.self)
      let subClean = String(decoding: cleanUTF16[cBase..<cEnd], as: UTF16.self)
      let sub = WordDiff.alignment(original: subOrig, cleaned: subClean, language: language)
      for eq in sub.equalSpans {
        equals.append(
          WordDiff.EqualSpan(
            originalRange: (oBase + eq.originalRange.lowerBound)..<(oBase + eq.originalRange.upperBound),
            cleanedRange: (cBase + eq.cleanedRange.lowerBound)..<(cBase + eq.cleanedRange.upperBound)))
      }
      for ch in sub.changes {
        changes.append(
          WordDiff.Change(
            originalRange: (oBase + ch.originalRange.lowerBound)..<(oBase + ch.originalRange.upperBound),
            cleanedRange: (cBase + ch.cleanedRange.lowerBound)..<(cBase + ch.cleanedRange.upperBound)))
      }
      oIdx = match.p
      cIdx = match.q
      oBase = oEnd
      cBase = cEnd
    }
    return refineAlignmentChanges(
      WordDiff.Alignment(equalSpans: equals, changes: changes),
      original: original, cleaned: cleaned, language: language)
  }

  /// Bounded fine-token alignment fallback for large unspaced transcripts (e.g. >30,000 UTF-16 CJK)
  /// that contain too few whitespace-separated words for `shingleChunkedWordDiffAlignment` (#5044).
  private static func boundedFineTokenAlignment(
    original: String, cleaned: String, locale: Locale?, language: String?
  ) -> WordDiff.Alignment? {
    let rawTokens = fineAlignmentTokens(in: original, locale: locale)
    let cleanTokens = fineAlignmentTokens(in: cleaned, locale: locale)
    guard !rawTokens.isEmpty, !cleanTokens.isEmpty else { return nil }

    let origUTF16 = Array(original.utf16)
    let cleanUTF16 = Array(cleaned.utf16)
    var equals: [WordDiff.EqualSpan] = []
    var changes: [WordDiff.Change] = []

    let (prefix, suffixReversed, rawMidSlice, cleanMidSlice) = trimMatchingFineTokenEnds(
      rawTokens[...], cleanTokens[...], oLo: 0, cLo: 0)
    let trimSuffix = suffixReversed.reversed()
    for pair in prefix + trimSuffix {
      if pair.orig.count == pair.clean.count {
        equals.append(WordDiff.EqualSpan(originalRange: pair.orig, cleanedRange: pair.clean))
      } else {
        changes.append(WordDiff.Change(originalRange: pair.orig, cleanedRange: pair.clean))
      }
    }

    let rawMid = Array(rawMidSlice)
    let cleanMid = Array(cleanMidSlice)
    var oBase = prefix.last?.orig.upperBound ?? 0
    var cBase = prefix.last?.clean.upperBound ?? 0
    let oLimit = trimSuffix.first?.orig.lowerBound ?? origUTF16.count
    let cLimit = trimSuffix.first?.clean.lowerBound ?? cleanUTF16.count

    if rawMid.isEmpty && cleanMid.isEmpty {
      if oBase < oLimit || cBase < cLimit {
        changes.append(WordDiff.Change(originalRange: oBase..<oLimit, cleanedRange: cBase..<cLimit))
      }
    } else {
      let maxChunkTokens = 2_000
      let targetStep = 1_000
      var oIdx = 0
      var cIdx = 0

      func alignFineSlice(_ rRange: Range<Int>, _ cRange: Range<Int>) {
        let seed = WordDiff.Alignment(
          equalSpans: [],
          changes: [WordDiff.Change(originalRange: rRange, cleanedRange: cRange)])
        let refined = refineAlignmentChanges(
          seed, original: original, cleaned: cleaned, language: language)
        equals.append(contentsOf: refined.equalSpans)
        changes.append(contentsOf: refined.changes)
      }

      while oIdx < rawMid.count || cIdx < cleanMid.count {
        if Task.isCancelled { return nil }
        let remO = rawMid.count - oIdx
        let remC = cleanMid.count - cIdx
        let remOUTF16 = oLimit - oBase
        let remCUTF16 = cLimit - cBase
        if remO <= maxChunkTokens && remC <= maxChunkTokens
          && remOUTF16 <= wordDiffMaxUTF16Units && remCUTF16 <= wordDiffMaxUTF16Units
        {
          alignFineSlice(oBase..<oLimit, cBase..<cLimit)
          break
        }
        guard remO >= 5, remC >= 5 else { return nil }

        var targetO = min(rawMid.count - 5, oIdx + targetStep)
        while targetO > oIdx + 1
          && rawMid[targetO].range.lowerBound - oBase > wordDiffMaxUTF16Units - 2_048
        {
          targetO -= 50
        }
        let pLo = max(oIdx + 1, targetO - 200)
        let pHi = min(rawMid.count - 5, targetO + 200)
        guard pLo <= pHi else { return nil }

        struct FineShingle: Hashable {
          let a: String
          let b: String
          let c: String
          let d: String
          let e: String
        }
        var shinglePos: [FineShingle: Int] = [:]
        shinglePos.reserveCapacity(pHi - pLo + 1)
        for p in pLo...pHi {
          guard (rawMid[p].range.lowerBound - oBase) <= wordDiffMaxUTF16Units - 256,
            (p - oIdx) <= maxChunkTokens - 64
          else { continue }
          let s = FineShingle(
            a: rawMid[p].key, b: rawMid[p + 1].key, c: rawMid[p + 2].key,
            d: rawMid[p + 3].key, e: rawMid[p + 4].key)
          if let existing = shinglePos[s] {
            if abs(p - targetO) < abs(existing - targetO) { shinglePos[s] = p }
          } else {
            shinglePos[s] = p
          }
        }

        let diagC = cIdx + (targetO - oIdx)
        let qLo = max(cIdx + 1, diagC - 400)
        let qHi = min(cleanMid.count - 5, diagC + 400)
        var bestPair: (p: Int, q: Int, score: Int)?
        if qLo <= qHi {
          for q in qLo...qHi {
            guard (cleanMid[q].range.lowerBound - cBase) <= wordDiffMaxUTF16Units - 256,
              (q - cIdx) <= maxChunkTokens - 64
            else { continue }
            let s = FineShingle(
              a: cleanMid[q].key, b: cleanMid[q + 1].key, c: cleanMid[q + 2].key,
              d: cleanMid[q + 3].key, e: cleanMid[q + 4].key)
            guard let p = shinglePos[s] else { continue }
            let score = abs((p - oIdx) - (q - cIdx)) * 4 + abs(p - targetO)
            if let best = bestPair {
              if score < best.score { bestPair = (p, q, score) }
            } else {
              bestPair = (p, q, score)
            }
          }
        }
        guard let match = bestPair else { return nil }

        let oEnd = rawMid[match.p].range.lowerBound
        let cEnd = cleanMid[match.q].range.lowerBound
        guard oEnd > oBase, cEnd > cBase else { return nil }
        alignFineSlice(oBase..<oEnd, cBase..<cEnd)
        oIdx = match.p
        cIdx = match.q
        oBase = oEnd
        cBase = cEnd
      }
    }

    equals.sort {
      if $0.originalRange.lowerBound != $1.originalRange.lowerBound {
        return $0.originalRange.lowerBound < $1.originalRange.lowerBound
      }
      return $0.cleanedRange.lowerBound < $1.cleanedRange.lowerBound
    }
    changes.sort {
      if $0.originalRange.lowerBound != $1.originalRange.lowerBound {
        return $0.originalRange.lowerBound < $1.originalRange.lowerBound
      }
      return $0.cleanedRange.lowerBound < $1.cleanedRange.lowerBound
    }
    return WordDiff.Alignment(equalSpans: equals, changes: changes)
  }

  private struct FineAlignmentToken {
    let range: Range<Int>
    let key: String
    let isSpeech: Bool
    let isSentenceTerminator: Bool
  }

  /// Refines coarse `WordDiff.Change` blocks (such as unspaced CJK text where a single changed
  /// punctuation mark causes `WordDiff` to treat a whole multi-sentence clause as changed) into
  /// fine equal spans + local changes using O(N) prefix/suffix trimming, sentence-level LCS, and
  /// bounded LCS over CJK graphemes and words (#5044).
  private static func refineAlignmentChanges(
    _ alignment: WordDiff.Alignment, original: String, cleaned: String, language: String?
  ) -> WordDiff.Alignment {
    guard !alignment.changes.isEmpty else { return alignment }
    let locale = language.map { Locale(identifier: $0) }
    let origUTF16 = Array(original.utf16)
    let cleanUTF16 = Array(cleaned.utf16)
    var refinedEquals = alignment.equalSpans
    var refinedChanges: [WordDiff.Change] = []

    for change in alignment.changes {
      let oLo = max(0, min(change.originalRange.lowerBound, origUTF16.count))
      let oHi = max(oLo, min(change.originalRange.upperBound, origUTF16.count))
      let cLo = max(0, min(change.cleanedRange.lowerBound, cleanUTF16.count))
      let cHi = max(cLo, min(change.cleanedRange.upperBound, cleanUTF16.count))
      guard oLo < oHi, cLo < cHi else {
        refinedChanges.append(change)
        continue
      }

      let rawSub = String(decoding: origUTF16[oLo..<oHi], as: UTF16.self)
      let cleanSub = String(decoding: cleanUTF16[cLo..<cHi], as: UTF16.self)
      let rawTokens = fineAlignmentTokens(in: rawSub, locale: locale)
      let cleanTokens = fineAlignmentTokens(in: cleanSub, locale: locale)
      let m = rawTokens.count
      let n = cleanTokens.count
      guard m > 1 || n > 1, m > 0, n > 0 else {
        refinedChanges.append(change)
        continue
      }

      let matchedPairs: [(orig: Range<Int>, clean: Range<Int>)]
      if let directPairs = matchFineTokenSlice(
        rawTokens[...], cleanTokens[...], oLo: oLo, cLo: cLo, maxDPCells: 40_000)
      {
        matchedPairs = directPairs
      } else {
        let (prefixPairs, suffixPairs, rawMid, cleanMid) = trimMatchingFineTokenEnds(
          rawTokens[...], cleanTokens[...], oLo: oLo, cLo: cLo)
        let midPairs =
          matchSentenceAlignedFineTokens(
            rawMid, cleanMid, origUTF16: origUTF16, cleanUTF16: cleanUTF16, oLo: oLo, cLo: cLo)
          ?? []
        matchedPairs = prefixPairs + midPairs + suffixPairs.reversed()
      }

      guard !matchedPairs.isEmpty else {
        refinedChanges.append(change)
        continue
      }

      var oCursor = oLo
      var cCursor = cLo
      var eqOrigStart: Int?
      var eqOrigEnd = 0
      var eqCleanStart = 0
      var eqCleanEnd = 0

      func flushEqual() {
        guard let os = eqOrigStart else { return }
        if os < eqOrigEnd, eqCleanStart < eqCleanEnd {
          refinedEquals.append(
            WordDiff.EqualSpan(originalRange: os..<eqOrigEnd, cleanedRange: eqCleanStart..<eqCleanEnd))
        }
        eqOrigStart = nil
      }

      for pair in matchedPairs {
        if pair.orig.count == pair.clean.count {
          let canExtend =
            eqOrigStart != nil
            && eqOrigEnd <= pair.orig.lowerBound
            && eqCleanEnd <= pair.clean.lowerBound
            && origUTF16[eqOrigEnd..<pair.orig.lowerBound].elementsEqual(
              cleanUTF16[eqCleanEnd..<pair.clean.lowerBound])
            && String(decoding: origUTF16[eqOrigEnd..<pair.orig.lowerBound], as: UTF16.self)
              .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          if canExtend {
            eqOrigEnd = pair.orig.upperBound
            eqCleanEnd = pair.clean.upperBound
          } else {
            flushEqual()
            if oCursor < pair.orig.lowerBound || cCursor < pair.clean.lowerBound {
              refinedChanges.append(
                WordDiff.Change(
                  originalRange: oCursor..<pair.orig.lowerBound,
                  cleanedRange: cCursor..<pair.clean.lowerBound))
            }
            eqOrigStart = pair.orig.lowerBound
            eqOrigEnd = pair.orig.upperBound
            eqCleanStart = pair.clean.lowerBound
            eqCleanEnd = pair.clean.upperBound
          }
        } else {
          // Leave multi-byte case expansions (e.g. "STRASSE" / "straße") as local changes so
          // equal-span byte offsets stay 1-to-1 (#5044).
          flushEqual()
          if oCursor < pair.orig.lowerBound || cCursor < pair.clean.lowerBound {
            refinedChanges.append(
              WordDiff.Change(
                originalRange: oCursor..<pair.orig.lowerBound,
                cleanedRange: cCursor..<pair.clean.lowerBound))
          }
          refinedChanges.append(WordDiff.Change(originalRange: pair.orig, cleanedRange: pair.clean))
          eqOrigStart = nil
        }
        oCursor = pair.orig.upperBound
        cCursor = pair.clean.upperBound
      }
      flushEqual()
      if oCursor < oHi || cCursor < cHi {
        refinedChanges.append(WordDiff.Change(originalRange: oCursor..<oHi, cleanedRange: cCursor..<cHi))
      }
    }

    refinedEquals.sort {
      if $0.originalRange.lowerBound != $1.originalRange.lowerBound {
        return $0.originalRange.lowerBound < $1.originalRange.lowerBound
      }
      return $0.cleanedRange.lowerBound < $1.cleanedRange.lowerBound
    }
    refinedChanges.sort {
      if $0.originalRange.lowerBound != $1.originalRange.lowerBound {
        return $0.originalRange.lowerBound < $1.originalRange.lowerBound
      }
      return $0.cleanedRange.lowerBound < $1.cleanedRange.lowerBound
    }
    return WordDiff.Alignment(equalSpans: refinedEquals, changes: refinedChanges)
  }

  private static func trimMatchingFineTokenEnds(
    _ rawTokens: ArraySlice<FineAlignmentToken>, _ cleanTokens: ArraySlice<FineAlignmentToken>,
    oLo: Int, cLo: Int
  ) -> (
    prefix: [(orig: Range<Int>, clean: Range<Int>)],
    suffixReversed: [(orig: Range<Int>, clean: Range<Int>)],
    rawMid: ArraySlice<FineAlignmentToken>,
    cleanMid: ArraySlice<FineAlignmentToken>
  ) {
    var prefix: [(orig: Range<Int>, clean: Range<Int>)] = []
    var rStart = rawTokens.startIndex
    var cStart = cleanTokens.startIndex
    var rEnd = rawTokens.endIndex
    var cEnd = cleanTokens.endIndex

    while rStart < rEnd, cStart < cEnd, rawTokens[rStart].key == cleanTokens[cStart].key {
      let oRange = (oLo + rawTokens[rStart].range.lowerBound)..<(oLo + rawTokens[rStart].range.upperBound)
      let cRange = (cLo + cleanTokens[cStart].range.lowerBound)..<(cLo + cleanTokens[cStart].range.upperBound)
      prefix.append((oRange, cRange))
      rStart = rawTokens.index(after: rStart)
      cStart = cleanTokens.index(after: cStart)
    }

    var suffixReversed: [(orig: Range<Int>, clean: Range<Int>)] = []
    while rEnd > rStart, cEnd > cStart {
      let rPrev = rawTokens.index(before: rEnd)
      let cPrev = cleanTokens.index(before: cEnd)
      guard rawTokens[rPrev].key == cleanTokens[cPrev].key else { break }
      let oRange = (oLo + rawTokens[rPrev].range.lowerBound)..<(oLo + rawTokens[rPrev].range.upperBound)
      let cRange = (cLo + cleanTokens[cPrev].range.lowerBound)..<(cLo + cleanTokens[cPrev].range.upperBound)
      suffixReversed.append((oRange, cRange))
      rEnd = rPrev
      cEnd = cPrev
    }

    return (prefix, suffixReversed, rawTokens[rStart..<rEnd], cleanTokens[cStart..<cEnd])
  }

  private static func matchFineTokenSlice(
    _ rawTokens: ArraySlice<FineAlignmentToken>, _ cleanTokens: ArraySlice<FineAlignmentToken>,
    oLo: Int, cLo: Int, maxDPCells: Int
  ) -> [(orig: Range<Int>, clean: Range<Int>)]? {
    let (prefix, suffixReversed, rawMidSlice, cleanMidSlice) = trimMatchingFineTokenEnds(
      rawTokens, cleanTokens, oLo: oLo, cLo: cLo)
    let rawMid = Array(rawMidSlice)
    let cleanMid = Array(cleanMidSlice)
    let m = rawMid.count
    let n = cleanMid.count
    if m == 0 || n == 0 {
      return prefix + suffixReversed.reversed()
    }
    guard m * n <= maxDPCells else { return nil }

    let width = n + 1
    var dp = [Int](repeating: 0, count: (m + 1) * width)
    for i in stride(from: m - 1, through: 0, by: -1) {
      let rowBase = i * width
      let nextRowBase = (i + 1) * width
      let rKey = rawMid[i].key
      for j in stride(from: n - 1, through: 0, by: -1) {
        if rKey == cleanMid[j].key {
          dp[rowBase + j] = 1 + dp[nextRowBase + j + 1]
        } else {
          dp[rowBase + j] = max(dp[nextRowBase + j], dp[rowBase + j + 1])
        }
      }
    }

    var midPairs: [(orig: Range<Int>, clean: Range<Int>)] = []
    if dp[0] > 0 {
      var i = 0
      var j = 0
      while i < m && j < n {
        if rawMid[i].key == cleanMid[j].key {
          let oRange = (oLo + rawMid[i].range.lowerBound)..<(oLo + rawMid[i].range.upperBound)
          let cRange = (cLo + cleanMid[j].range.lowerBound)..<(cLo + cleanMid[j].range.upperBound)
          midPairs.append((oRange, cRange))
          i += 1
          j += 1
        } else if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
          i += 1
        } else {
          j += 1
        }
      }
    }
    return prefix + midPairs + suffixReversed.reversed()
  }

  private struct FineAlignmentSentence {
    let tokens: ArraySlice<FineAlignmentToken>
    let speechKey: String
  }

  private static func splitFineSentences(
    _ tokens: ArraySlice<FineAlignmentToken>, utf16: [UTF16.CodeUnit], baseOffset: Int
  ) -> [FineAlignmentSentence] {
    guard !tokens.isEmpty else { return [] }
    var sentences: [FineAlignmentSentence] = []
    var start = tokens.startIndex
    var prevUpper: Int?

    func emitSentence(upTo end: Int) {
      guard start < end else { return }
      let slice = tokens[start..<end]
      let key = slice.lazy.filter(\.isSpeech).map(\.key).joined(separator: "\u{0}")
      sentences.append(FineAlignmentSentence(tokens: slice, speechKey: key))
      start = end
    }

    var idx = tokens.startIndex
    while idx < tokens.endIndex {
      let token = tokens[idx]
      if let prev = prevUpper, idx > start {
        let gapStart = baseOffset + prev
        let gapEnd = baseOffset + token.range.lowerBound
        if gapStart < gapEnd,
          utf16[gapStart..<gapEnd].contains(where: { $0 == 0x0A || $0 == 0x0D })
        {
          emitSentence(upTo: idx)
        }
      }
      prevUpper = token.range.upperBound
      let nextIdx = tokens.index(after: idx)
      if token.isSentenceTerminator && (nextIdx == tokens.endIndex || !tokens[nextIdx].isSentenceTerminator) {
        emitSentence(upTo: nextIdx)
      }
      idx = nextIdx
    }
    emitSentence(upTo: tokens.endIndex)
    return sentences
  }

  private static func matchSentenceAlignedFineTokens(
    _ rawMid: ArraySlice<FineAlignmentToken>, _ cleanMid: ArraySlice<FineAlignmentToken>,
    origUTF16: [UTF16.CodeUnit], cleanUTF16: [UTF16.CodeUnit], oLo: Int, cLo: Int
  ) -> [(orig: Range<Int>, clean: Range<Int>)]? {
    let rawSentences = splitFineSentences(rawMid, utf16: origUTF16, baseOffset: oLo)
    let cleanSentences = splitFineSentences(cleanMid, utf16: cleanUTF16, baseOffset: cLo)
    guard !rawSentences.isEmpty, !cleanSentences.isEmpty else { return nil }

    var rStart = 0
    var cStart = 0
    var rEnd = rawSentences.count
    var cEnd = cleanSentences.count
    var matchedSentencePairs: [(ArraySlice<FineAlignmentToken>, ArraySlice<FineAlignmentToken>)] = []
    var suffixSentenceReversed: [(ArraySlice<FineAlignmentToken>, ArraySlice<FineAlignmentToken>)] = []

    while rStart < rEnd, cStart < cEnd,
      !rawSentences[rStart].speechKey.isEmpty,
      rawSentences[rStart].speechKey == cleanSentences[cStart].speechKey
    {
      matchedSentencePairs.append((rawSentences[rStart].tokens, cleanSentences[cStart].tokens))
      rStart += 1
      cStart += 1
    }
    while rEnd > rStart, cEnd > cStart,
      !rawSentences[rEnd - 1].speechKey.isEmpty,
      rawSentences[rEnd - 1].speechKey == cleanSentences[cEnd - 1].speechKey
    {
      suffixSentenceReversed.append((rawSentences[rEnd - 1].tokens, cleanSentences[cEnd - 1].tokens))
      rEnd -= 1
      cEnd -= 1
    }

    let rRem = rEnd - rStart
    let cRem = cEnd - cStart
    if rRem > 0, cRem > 0 {
      guard rRem * cRem <= 250_000 else { return nil }
      let width = cRem + 1
      var dp = [Int](repeating: 0, count: (rRem + 1) * width)
      for i in stride(from: rRem - 1, through: 0, by: -1) {
        let rowBase = i * width
        let nextRowBase = (i + 1) * width
        let rKey = rawSentences[rStart + i].speechKey
        for j in stride(from: cRem - 1, through: 0, by: -1) {
          if !rKey.isEmpty && rKey == cleanSentences[cStart + j].speechKey {
            dp[rowBase + j] = 1 + dp[nextRowBase + j + 1]
          } else {
            dp[rowBase + j] = max(dp[nextRowBase + j], dp[rowBase + j + 1])
          }
        }
      }
      var i = 0
      var j = 0
      while i < rRem && j < cRem {
        let rKey = rawSentences[rStart + i].speechKey
        if !rKey.isEmpty && rKey == cleanSentences[cStart + j].speechKey {
          matchedSentencePairs.append(
            (rawSentences[rStart + i].tokens, cleanSentences[cStart + j].tokens))
          i += 1
          j += 1
        } else if dp[(i + 1) * width + j] >= dp[i * width + j + 1] {
          i += 1
        } else {
          j += 1
        }
      }
    }
    matchedSentencePairs.append(contentsOf: suffixSentenceReversed.reversed())
    guard !matchedSentencePairs.isEmpty else { return nil }

    var out: [(orig: Range<Int>, clean: Range<Int>)] = []
    for (rSlice, cSlice) in matchedSentencePairs {
      if let finePairs = matchFineTokenSlice(rSlice, cSlice, oLo: oLo, cLo: cLo, maxDPCells: 40_000) {
        out.append(contentsOf: finePairs)
      } else {
        let (prefix, suffixReversed, _, _) = trimMatchingFineTokenEnds(rSlice, cSlice, oLo: oLo, cLo: cLo)
        out.append(contentsOf: prefix)
        out.append(contentsOf: suffixReversed.reversed())
      }
    }
    return out.isEmpty ? nil : out
  }

  private static func fineAlignmentTokens(in text: String, locale: Locale?) -> [FineAlignmentToken] {
    var tokens: [FineAlignmentToken] = []
    let utf16 = text.utf16
    var wordStart: String.Index?

    func flushWord(end: String.Index) {
      guard let start = wordStart else { return }
      let raw = String(text[start..<end])
      let lower = utf16.distance(from: text.startIndex, to: start)
      let upper = utf16.distance(from: text.startIndex, to: end)
      let folded = WordDiff.key(for: raw, locale: locale)
      tokens.append(
        FineAlignmentToken(
          range: lower..<upper, key: folded.isEmpty ? raw : folded, isSpeech: true,
          isSentenceTerminator: false))
      wordStart = nil
    }

    var idx = text.startIndex
    while idx < text.endIndex {
      let nextIdx = text.index(after: idx)
      let ch = text[idx]
      let scalars = Array(ch.unicodeScalars)
      let isWS = scalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
      let hasCJK = scalars.contains(where: isCJK)
      let isPunctuationOrSymbol = scalars.allSatisfy {
        CharacterSet.punctuationCharacters.contains($0) || CharacterSet.symbols.contains($0)
      }
      let isAlnum = !isWS && !hasCJK && scalars.allSatisfy {
        CharacterSet.alphanumerics.contains($0) || CharacterSet.nonBaseCharacters.contains($0)
      }
      if isWS {
        flushWord(end: idx)
      } else if isAlnum {
        if wordStart == nil { wordStart = idx }
      } else {
        flushWord(end: idx)
        let lower = utf16.distance(from: text.startIndex, to: idx)
        let upper = utf16.distance(from: text.startIndex, to: nextIdx)
        let raw = String(ch)
        let key = hasCJK ? raw : "p:\(raw)"
        let isTerm = isCJKSentenceTerminator(ch) || ch == "." || ch == "!" || ch == "?"
        tokens.append(
          FineAlignmentToken(
            range: lower..<upper, key: key, isSpeech: !isPunctuationOrSymbol,
            isSentenceTerminator: isTerm))
      }
      idx = nextIdx
    }
    flushWord(end: text.endIndex)
    return tokens
  }

  private static func keyMatchedGenuineChangeRanges(
    changes: [WordDiff.Change], original: String, cleaned: String,
    genuineSpans: [TranscriptTimingSidecar.Span], language: String?
  ) -> [Range<Int>] {
    guard !changes.isEmpty, !genuineSpans.isEmpty else { return [] }
    let locale = language.map { Locale(identifier: $0) }
    let origUTF16 = Array(original.utf16)
    let cleanUTF16 = Array(cleaned.utf16)
    var out: [Range<Int>] = []
    var gCursor = 0
    for change in changes {
      guard !change.originalRange.isEmpty, !change.cleanedRange.isEmpty else { continue }
      let oLo = max(0, min(change.originalRange.lowerBound, origUTF16.count))
      let oHi = max(oLo, min(change.originalRange.upperBound, origUTF16.count))
      let cLo = max(0, min(change.cleanedRange.lowerBound, cleanUTF16.count))
      let cHi = max(cLo, min(change.cleanedRange.upperBound, cleanUTF16.count))
      guard oLo < oHi, cLo < cHi else { continue }
      while gCursor < genuineSpans.count && genuineSpans[gCursor].utf16End <= oLo {
        gCursor += 1
      }
      var hasGenuineOverlap = false
      var probe = gCursor
      while probe < genuineSpans.count && genuineSpans[probe].utf16Start < oHi {
        hasGenuineOverlap = true
        break
      }
      guard hasGenuineOverlap else { continue }
      let rawSub = String(decoding: origUTF16[oLo..<oHi], as: UTF16.self)
      let cleanSub = String(decoding: cleanUTF16[cLo..<cHi], as: UTF16.self)
      let rawToks = WordDiff.tokenize(rawSub, locale: locale)
      let cleanToks = WordDiff.tokenize(cleanSub, locale: locale)
      guard !rawToks.isEmpty, rawToks.count == cleanToks.count else { continue }
      var spanIdx = gCursor
      for i in 0..<rawToks.count {
        guard !rawToks[i].key.isEmpty, rawToks[i].key == cleanToks[i].key else { continue }
        let rawTokStart = oLo + rawToks[i].range.lowerBound
        let rawTokEnd = oLo + rawToks[i].range.upperBound
        while spanIdx < genuineSpans.count && genuineSpans[spanIdx].utf16End <= rawTokStart {
          spanIdx += 1
        }
        var p = spanIdx
        var covered = false
        while p < genuineSpans.count && genuineSpans[p].utf16Start < rawTokEnd {
          if genuineSpans[p].utf16Start <= rawTokStart && genuineSpans[p].utf16End >= rawTokEnd {
            covered = true
            break
          }
          p += 1
        }
        if covered {
          out.append((cLo + cleanToks[i].range.lowerBound)..<(cLo + cleanToks[i].range.upperBound))
        }
      }
    }
    return out
  }

  private static func buildNonWSUTF16Prefix(in text: String) -> [Int] {
    var prefix = [Int](repeating: 0, count: text.utf16.count + 1)
    var offset = 0
    var acc = 0
    for ch in text {
      let isWS = ch.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
      let len = ch.utf16.count
      for k in 0..<len { prefix[offset + k] = acc }
      if !isWS { acc += len }
      for k in 0..<len { prefix[offset + k + 1] = acc }
      offset += len
    }
    return prefix
  }

  private static func clampRawWordSpansAcrossPauses(
    _ spans: [TranscriptTimingSidecar.Span]
  ) -> (spans: [TranscriptTimingSidecar.Span], recoveredPauses: [(startMs: Int, endMs: Int)]) {
    guard spans.contains(where: { $0.endEstimatedFromNextOnset == true }) else {
      return (spans, [])
    }
    var result = spans
    var recoveredPauses: [(startMs: Int, endMs: Int)] = []
    var indicesByTrack: [UInt8: [Int]] = [:]
    for (idx, span) in result.enumerated() where span.provenance == .word {
      guard let trackID = span.trackID else { continue }
      indicesByTrack[trackID, default: []].append(idx)
    }
    for (_, trackIndices) in indicesByTrack {
      let sorted = trackIndices.sorted {
        if result[$0].startMs != result[$1].startMs {
          return result[$0].startMs < result[$1].startMs
        }
        return $0 < $1
      }
      for k in sorted.indices {
        let curIdx = sorted[k]
        let cur = result[curIdx]
        guard cur.endEstimatedFromNextOnset == true else { continue }
        let anchorStartMs = max(
          cur.startMs, min(cur.endMs, cur.estimatedEndAnchorStartMs ?? cur.startMs))
        guard cur.endMs - anchorStartMs > SingleSpeakerParagraphs.spokenWordMs + pauseBreakGapMs
        else { continue }
        let shouldClamp: Bool
        if k + 1 < sorted.count {
          let next = result[sorted[k + 1]]
          let startGap = next.startMs - anchorStartMs
          let endGap = next.startMs - cur.endMs
          shouldClamp =
            startGap >= pauseBreakGapMs + SingleSpeakerParagraphs.spokenWordMs && endGap <= 200
        } else {
          // Final word on track with proven decoder onset estimation whose following token was dropped.
          shouldClamp = cur.estimatedEndAnchorStartMs != nil
        }
        guard shouldClamp else { continue }
        let clampedEnd = min(cur.endMs, anchorStartMs + SingleSpeakerParagraphs.spokenWordMs)
        if clampedEnd > cur.startMs {
          result[curIdx] = TranscriptTimingSidecar.Span(
            utf16Start: cur.utf16Start, utf16End: cur.utf16End,
            startMs: cur.startMs, endMs: clampedEnd,
            provenance: cur.provenance, trackID: cur.trackID,
            endEstimatedFromNextOnset: nil, estimatedEndAnchorStartMs: nil)
          let pauseEndMs = k + 1 < sorted.count ? result[sorted[k + 1]].startMs : cur.endMs
          if pauseEndMs > clampedEnd {
            recoveredPauses.append((startMs: clampedEnd, endMs: pauseEndMs))
          }
        }
      }
    }
    return (result, recoveredPauses)
  }

  private static func mapSpansThroughEqualSpans(
    _ spans: [TranscriptTimingSidecar.Span], equalSpans: [WordDiff.EqualSpan]
  ) -> [AnchorInterval] {
    guard !spans.isEmpty, !equalSpans.isEmpty else { return [] }
    var mapped: [AnchorInterval] = []
    var sStart = 0
    for equal in equalSpans {
      while sStart < spans.count && spans[sStart].utf16End <= equal.originalRange.lowerBound {
        sStart += 1
      }
      var sIdx = sStart
      while sIdx < spans.count && spans[sIdx].utf16Start < equal.originalRange.upperBound {
        let span = spans[sIdx]
        let origStart = max(span.utf16Start, equal.originalRange.lowerBound)
        let origEnd = min(span.utf16End, equal.originalRange.upperBound)
        if origStart < origEnd {
          let delta = equal.cleanedRange.lowerBound - equal.originalRange.lowerBound
          let isEstimated =
            span.provenance == .word && span.endEstimatedFromNextOnset == true
            && origEnd == span.utf16End
          mapped.append(
            AnchorInterval(
              utf16Range: (origStart + delta)..<(origEnd + delta),
              startMs: span.startMs, endMs: span.endMs,
              provenance: span.provenance, trackID: span.trackID,
              endEstimatedFromNextOnset: isEstimated,
              estimatedEndAnchorStartMs: isEstimated ? span.estimatedEndAnchorStartMs : nil))
        }
        sIdx += 1
      }
    }
    return mapped.sorted { $0.utf16Range.lowerBound < $1.utf16Range.lowerBound }
  }

  private static func countNonWhitespaceUnits(
    in text: String, coveredBy ranges: [Range<Int>]
  ) -> Int {
    guard !ranges.isEmpty else { return 0 }
    let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
    var merged: [Range<Int>] = []
    for range in sorted {
      guard !range.isEmpty else { continue }
      if let last = merged.last, range.lowerBound <= last.upperBound {
        merged[merged.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
      } else {
        merged.append(range)
      }
    }
    guard !merged.isEmpty else { return 0 }
    var count = 0
    var utf16Offset = 0
    var rangeIdx = 0
    for ch in text {
      let len = ch.utf16.count
      defer { utf16Offset += len }
      if ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
        continue
      }
      while rangeIdx < merged.count && merged[rangeIdx].upperBound <= utf16Offset {
        rangeIdx += 1
      }
      if rangeIdx < merged.count && (utf16Offset + len) > merged[rangeIdx].lowerBound {
        count += len
      }
    }
    return count
  }

  private static func resolveTokensAgainstAnchors(
    tokens rawTokens: [TextToken], anchors: [AnchorInterval], passage: Passage, passageIndex: Int,
    unanchoredReason: SubtitleUnavailableReason, mediaEndMs: Int?
  ) -> Result<[TimedUnit], SubtitleUnavailableReason> {
    guard !anchors.isEmpty else { return .failure(unanchoredReason) }
    let tokens = subdivideTokensAtAnchorBoundaries(
      rawTokens, in: passage.selectedText, anchorRanges: anchors.map(\.utf16Range))
    guard !tokens.isEmpty else { return .success([]) }

    // Two-pointer sweep assigns each token to its best overlapping anchor in O(T + A).
    var tokenAnchorIndex = [Int?](repeating: nil, count: tokens.count)
    var aStart = 0
    for (tIdx, token) in tokens.enumerated() {
      while aStart < anchors.count && anchors[aStart].utf16Range.upperBound <= token.utf16Range.lowerBound {
        aStart += 1
      }
      var aIdx = aStart
      var bestAnchor: Int?
      var bestOverlap = 0
      while aIdx < anchors.count && anchors[aIdx].utf16Range.lowerBound < token.utf16Range.upperBound {
        let anchor = anchors[aIdx]
        let overlap =
          min(token.utf16Range.upperBound, anchor.utf16Range.upperBound)
          - max(token.utf16Range.lowerBound, anchor.utf16Range.lowerBound)
        if overlap > bestOverlap {
          bestOverlap = overlap
          bestAnchor = aIdx
        }
        aIdx += 1
      }
      tokenAnchorIndex[tIdx] = bestAnchor
    }

    // Group contiguous reading-order runs that share an anchor interval so a Whisper segment
    // split across EqualSpan + Change fragments spreads its time range ONCE in reading order.
    var placed = [TimedUnit?](repeating: nil, count: tokens.count)
    var runIdx = 0
    while runIdx < tokens.count {
      guard let anchorIdx = tokenAnchorIndex[runIdx] else {
        runIdx += 1
        continue
      }
      let anchor = anchors[anchorIdx]
      var runEnd = runIdx + 1
      while runEnd < tokens.count {
        if let nextAnchorIdx = tokenAnchorIndex[runEnd],
          anchors[nextAnchorIdx].startMs == anchor.startMs,
          anchors[nextAnchorIdx].endMs == anchor.endMs
        {
          runEnd += 1
          continue
        }
        // Bridge pure punctuation inside a shared segment interval so it distributes together.
        if !tokens[runEnd].isSpeech,
          runEnd + 1 < tokens.count,
          let afterAnchorIdx = tokenAnchorIndex[runEnd + 1],
          anchors[afterAnchorIdx].startMs == anchor.startMs,
          anchors[afterAnchorIdx].endMs == anchor.endMs
        {
          runEnd += 1
          continue
        }
        break
      }
      let sliceTokens = Array(tokens[runIdx..<runEnd])
      let distributed = splitAndDistributeTokens(
        sliceTokens, startMs: anchor.startMs, endMs: anchor.endMs,
        provenance: anchor.provenance, trackID: anchor.trackID, passageIndex: passageIndex,
        speakerKey: passage.speakerKey, speakerName: passage.speakerName,
        subdivideLongTokens: false, endEstimatedFromNextOnset: anchor.endEstimatedFromNextOnset,
        estimatedEndAnchorStartMs: anchor.estimatedEndAnchorStartMs)
      for (localIdx, unit) in distributed.enumerated() {
        placed[runIdx + localIdx] = unit
      }
      runIdx = runEnd
    }

    func rebalanceLocalWindow(range: ClosedRange<Int>, startMs: Int, endMs: Int) -> Bool {
      let spanSlice = Array(tokens[range])
      guard endMs - startMs >= spanSlice.count else { return false }
      let rebalanced = splitAndDistributeTokens(
        spanSlice, startMs: startMs, endMs: endMs, provenance: .estimated,
        trackID: passage.defaultTrackID, passageIndex: passageIndex,
        speakerKey: passage.speakerKey, speakerName: passage.speakerName,
        subdivideLongTokens: false)
      guard rebalanced.count == spanSlice.count else { return false }
      for (offset, unit) in rebalanced.enumerated() {
        placed[range.lowerBound + offset] = unit
      }
      return true
    }

    // Walk contiguous runs of unanchored tokens and bridge or fail cleanly.
    var idx = 0
    while idx < tokens.count {
      if placed[idx] != nil {
        idx += 1
        continue
      }
      var runEnd = idx
      while runEnd < tokens.count && placed[runEnd] == nil { runEnd += 1 }
      let runSlice = Array(tokens[idx..<runEnd])
      let hasSpeech = runSlice.contains(where: \.isSpeech)

      let prevUnit = idx > 0 ? placed[idx - 1] : nil
      let nextUnit = runEnd < tokens.count ? placed[runEnd] : nil

      if !hasSpeech {
        // Attach pure punctuation cleanly to adjacent placed token (never create bogus gaps).
        let anchorTime = prevUnit ?? nextUnit
        guard let anchorTime else { return .failure(unanchoredReason) }
        for k in idx..<runEnd {
          placed[k] = TimedUnit(
            text: tokens[k].text, startMs: anchorTime.startMs, endMs: anchorTime.endMs,
            provenance: anchorTime.provenance, trackID: anchorTime.trackID,
            passageIndex: passageIndex, speakerKey: passage.speakerKey,
            speakerName: passage.speakerName, endsSentence: tokens[k].endsSentence,
            endsClause: tokens[k].endsClause, attachedToPrevious: tokens[k].attachedToPrevious,
            isAttachedPunctuation: prevUnit != nil && tokens[k].attachedToPrevious)
        }
        idx = runEnd
        continue
      }

      let speechTokenCount = max(1, runSlice.filter(\.isSpeech).count)
      let estimatedSpeechMs = max(speechTokenCount * 400, 300)

      if let prev = prevUnit, let next = nextUnit {
        // Internal gap bounded on both sides.
        let gapStart = prev.endMs
        let gapEnd = next.startMs
        if gapEnd > gapStart {
          let gapDuration = gapEnd - gapStart
          let placedStart: Int
          let placedEnd: Int
          if gapDuration >= pauseBreakGapMs + estimatedSpeechMs {
            // Preserve the pause (>= 600ms) as a caption break and attach added words right next
            // to the adjacent speech interval they belong with.
            let attachToNext = prev.endsSentence && !(runSlice.last?.endsSentence ?? false)
            if attachToNext {
              placedStart = gapEnd - estimatedSpeechMs
              placedEnd = gapEnd
            } else {
              placedStart = gapStart
              placedEnd = gapStart + estimatedSpeechMs
            }
          } else {
            placedStart = gapStart
            placedEnd = gapEnd
          }
          let distributed = splitAndDistributeTokens(
            runSlice, startMs: placedStart, endMs: placedEnd, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName,
            subdivideLongTokens: false)
          for (k, unit) in distributed.enumerated() { placed[idx + k] = unit }
        } else {
          // Pure insertion between abutting or overlapping anchored neighbors: rebalance
          // the minimal [idx - 1 ... runEnd] span monotonically across its combined bounds.
          let windowStart = min(prev.startMs, next.startMs)
          let windowEnd = max(prev.endMs, next.endMs)
          guard rebalanceLocalWindow(range: (idx - 1)...runEnd, startMs: windowStart, endMs: windowEnd)
          else {
            return .failure(unanchoredReason)
          }
        }
      } else if prevUnit == nil, let next = nextUnit {
        // Leading unanchored speech before first anchor: flat `turns == nil` docs refuse, while
        // turn-bounded paragraphs lacking pre-anchor slack rebalance only the first anchor window.
        guard let turnStart = passage.turnStartMs else {
          return .failure(unanchoredReason)
        }
        let ceiling = min(next.startMs, mediaEndMs ?? next.startMs)
        if ceiling > turnStart {
          let spanStart =
            ceiling - turnStart >= pauseBreakGapMs + estimatedSpeechMs
            ? (ceiling - estimatedSpeechMs) : turnStart
          let distributed = splitAndDistributeTokens(
            runSlice, startMs: spanStart, endMs: ceiling, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName,
            subdivideLongTokens: false)
          for (k, unit) in distributed.enumerated() { placed[idx + k] = unit }
        } else {
          guard rebalanceLocalWindow(range: idx...runEnd, startMs: next.startMs, endMs: next.endMs)
          else {
            return .failure(unanchoredReason)
          }
        }
      } else if let prev = prevUnit, nextUnit == nil {
        // Trailing unanchored speech after last anchor: flat `turns == nil` docs refuse, while
        // turn-bounded paragraphs lacking post-anchor slack rebalance only the final anchor window.
        guard let turnEnd = passage.turnEndMs else {
          return .failure(unanchoredReason)
        }
        let floor = max(prev.endMs, passage.turnStartMs ?? prev.endMs)
        if turnEnd > floor {
          let spanEnd =
            turnEnd - floor >= pauseBreakGapMs + estimatedSpeechMs
            ? (floor + estimatedSpeechMs) : turnEnd
          let distributed = splitAndDistributeTokens(
            runSlice, startMs: floor, endMs: spanEnd, provenance: .estimated,
            trackID: passage.defaultTrackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName,
            subdivideLongTokens: false)
          for (k, unit) in distributed.enumerated() { placed[idx + k] = unit }
        } else {
          guard
            rebalanceLocalWindow(
              range: (idx - 1)...(runEnd - 1), startMs: prev.startMs, endMs: prev.endMs)
          else {
            return .failure(unanchoredReason)
          }
        }
      } else {
        return .failure(unanchoredReason)
      }

      idx = runEnd
    }

    // Enforce reading-order monotonicity across placed units within the passage without
    // shifting measured `.word` bounds across an overlap plateau (#5044).
    var monotonic = placed.compactMap { $0 }
    var mIdx = 1
    while mIdx < monotonic.count {
      let prev = monotonic[mIdx - 1]
      let cur = monotonic[mIdx]
      if cur.provenance == .word {
        if cur.startMs < prev.startMs {
          monotonic[mIdx].startMs = prev.startMs
          monotonic[mIdx].endMs = max(prev.startMs + 1, cur.endMs)
        }
        mIdx += 1
      } else if prev.provenance == .word {
        if cur.startMs < prev.startMs {
          monotonic[mIdx].startMs = prev.startMs
          monotonic[mIdx].endMs = max(prev.startMs + 1, cur.endMs)
        }
        mIdx += 1
      } else if cur.startMs < prev.endMs {
        let plateauStart = mIdx - 1
        var plateauEnd = mIdx
        var windowEnd = max(prev.endMs, cur.endMs)
        while plateauEnd + 1 < monotonic.count,
          monotonic[plateauEnd + 1].provenance != .word,
          monotonic[plateauEnd + 1].startMs < windowEnd
        {
          plateauEnd += 1
          windowEnd = max(windowEnd, monotonic[plateauEnd].endMs)
        }
        let windowStart = monotonic[plateauStart].startMs
        if plateauEnd < tokens.count, windowEnd - windowStart >= (plateauEnd - plateauStart + 1) {
          let subTokens = Array(tokens[plateauStart...plateauEnd])
          let smoothed = splitAndDistributeTokens(
            subTokens, startMs: windowStart, endMs: windowEnd,
            provenance: monotonic[plateauStart].provenance,
            trackID: monotonic[plateauStart].trackID, passageIndex: passageIndex,
            speakerKey: passage.speakerKey, speakerName: passage.speakerName,
            subdivideLongTokens: false)
          if smoothed.count == (plateauEnd - plateauStart + 1) {
            for offset in 0..<smoothed.count {
              monotonic[plateauStart + offset] = smoothed[offset]
            }
          }
        }
        mIdx = plateauEnd + 1
      } else {
        mIdx += 1
      }
    }

    // Expand long space-free tokens (e.g., CJK continuous stretches) into wrappable units.
    var output: [TimedUnit] = []
    for unit in monotonic {
      output.append(contentsOf: splitSpaceFreeIfNeeded(unit))
    }
    if !passage.forbiddenGaps.isEmpty {
      for unit in output where containsSpeechScalar(unit.text) {
        if passage.forbiddenGaps.contains(where: { unit.startMs < $0.endMs && unit.endMs > $0.startMs }) {
          return .failure(unanchoredReason)
        }
      }
    }
    return .success(output)
  }

  private static func splitAndDistributeTokens(
    _ tokens: [TextToken], startMs: Int, endMs: Int,
    provenance: TranscriptTimingSidecar.Provenance, trackID: UInt8?, passageIndex: Int,
    speakerKey: String, speakerName: String?, subdivideLongTokens: Bool = true,
    endEstimatedFromNextOnset: Bool = false,
    estimatedEndAnchorStartMs: Int? = nil
  ) -> [TimedUnit] {
    guard !tokens.isEmpty, endMs > startMs else { return [] }
    let totalWeight = max(1, tokens.reduce(0) { $0 + max(1, $1.nonWhitespaceCount) })
    let lastSpeechIdx = tokens.lastIndex(where: \.isSpeech) ?? (tokens.count - 1)
    let duration = endMs - startMs
    var accumulated = 0
    var units: [TimedUnit] = []
    for (index, token) in tokens.enumerated() {
      let weight = max(1, token.nonWhitespaceCount)
      let s = startMs + (duration * accumulated) / totalWeight
      accumulated += weight
      let rawE =
        index == tokens.count - 1
        ? endMs : startMs + (duration * accumulated) / totalWeight
      let clampedS = min(s, max(startMs, endMs - 1))
      let clampedE = max(clampedS + 1, min(endMs, rawE))
      let isLastSpeech = endEstimatedFromNextOnset && index == lastSpeechIdx
      let unit = TimedUnit(
        text: token.text, startMs: clampedS, endMs: clampedE, provenance: provenance,
        trackID: trackID, passageIndex: passageIndex, speakerKey: speakerKey,
        speakerName: speakerName, endsSentence: token.endsSentence, endsClause: token.endsClause,
        attachedToPrevious: token.attachedToPrevious, isAttachedPunctuation: false,
        endEstimatedFromNextOnset: isLastSpeech,
        estimatedEndAnchorStartMs: isLastSpeech ? estimatedEndAnchorStartMs : nil)
      if subdivideLongTokens {
        units.append(contentsOf: splitSpaceFreeIfNeeded(unit))
      } else {
        units.append(unit)
      }
    }
    return units
  }

  private static func splitSpaceFreeIfNeeded(_ unit: TimedUnit) -> [TimedUnit] {
    let limit = maxLineLimit(forSpeech: unit.text)
    let graphemes = Array(unit.text)
    guard graphemes.count > limit else { return [unit] }
    // Chunk into roughly half-line slices so multi-line wraps break smoothly without truncation.
    let chunkSize = max(1, min(limit - 2, maxCJKLineGraphemes / 2 + 4))
    var chunks: [String] = []
    var cursor = 0
    while cursor < graphemes.count {
      let end = min(graphemes.count, cursor + chunkSize)
      chunks.append(String(graphemes[cursor..<end]))
      cursor = end
    }
    let duration = max(1, unit.endMs - unit.startMs)
    var out: [TimedUnit] = []
    for (i, chunk) in chunks.enumerated() {
      let rawS = unit.startMs + (duration * i) / chunks.count
      let clampedS = min(rawS, max(unit.startMs, unit.endMs - 1))
      let rawE = unit.startMs + (duration * (i + 1)) / chunks.count
      let e = max(clampedS + 1, min(unit.endMs, rawE))
      let isLastChunk = i == chunks.count - 1
      out.append(
        TimedUnit(
          text: chunk, startMs: clampedS,
          endMs: e, provenance: unit.provenance, trackID: unit.trackID,
          passageIndex: unit.passageIndex, speakerKey: unit.speakerKey,
          speakerName: unit.speakerName,
          endsSentence: isLastChunk ? unit.endsSentence : false,
          endsClause: isLastChunk ? unit.endsClause : false,
          attachedToPrevious: i == 0 ? unit.attachedToPrevious : true,
          isAttachedPunctuation: false,
          endEstimatedFromNextOnset: isLastChunk ? unit.endEstimatedFromNextOnset : false,
          estimatedEndAnchorStartMs: isLastChunk ? unit.estimatedEndAnchorStartMs : nil))
    }
    return out
  }

  // MARK: - Same-Track Clamping & Media Clamp

  private static func applyParakeetPauseClamping(
    _ units: inout [TimedUnit]
  ) -> [(startMs: Int, endMs: Int)] {
    var recoveredPauses: [(startMs: Int, endMs: Int)] = []
    var indicesByTrack: [UInt8: [Int]] = [:]
    for (idx, unit) in units.enumerated() where unit.provenance == .word {
      guard let trackID = unit.trackID else { continue }
      indicesByTrack[trackID, default: []].append(idx)
    }
    for (_, trackIndices) in indicesByTrack {
      let sorted = trackIndices.sorted {
        if units[$0].startMs != units[$1].startMs { return units[$0].startMs < units[$1].startMs }
        return $0 < $1
      }
      for k in 0..<max(0, sorted.count - 1) {
        let curIdx = sorted[k]
        let nextIdx = sorted[k + 1]
        let cur = units[curIdx]
        let next = units[nextIdx]
        let anchorStartMs = max(
          cur.startMs, min(cur.endMs, cur.estimatedEndAnchorStartMs ?? cur.startMs))
        let startGap = next.startMs - anchorStartMs
        let endGap = next.startMs - cur.endMs
        if cur.endEstimatedFromNextOnset,
          startGap >= pauseBreakGapMs + SingleSpeakerParagraphs.spokenWordMs,
          endGap <= 200,
          cur.endMs - anchorStartMs > SingleSpeakerParagraphs.spokenWordMs + pauseBreakGapMs
        {
          let clampedEnd = min(cur.endMs, anchorStartMs + SingleSpeakerParagraphs.spokenWordMs)
          units[curIdx].endMs = clampedEnd
          units[curIdx].endEstimatedFromNextOnset = false
          units[curIdx].estimatedEndAnchorStartMs = nil
          if next.startMs > clampedEnd {
            recoveredPauses.append((startMs: clampedEnd, endMs: next.startMs))
          }
        }
      }
    }
    attachTrailingPunctuationAcrossPauses(&units)
    return recoveredPauses
  }

  private static func isPureTrailingPunctuation(_ text: String) -> Bool {
    guard !text.isEmpty, !containsSpeechScalar(text) else { return false }
    let allowedClosing = CharacterSet(
      charactersIn: ".?!…。？！,;:、，；\"'”’)]}»›」』）】》")
    var sawScalar = false
    for scalar in text.unicodeScalars {
      if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
      sawScalar = true
      guard allowedClosing.contains(scalar) else { return false }
    }
    return sawScalar
  }

  private static func isAttachedClosingPunctuation(_ unit: TimedUnit) -> Bool {
    (unit.attachedToPrevious || unit.isAttachedPunctuation)
      && isPureTrailingPunctuation(unit.text)
  }

  private static func endsSentenceThroughClosingPunctuation(
    in units: [TimedUnit], endingAt index: Int
  ) -> Bool {
    var idx = index
    while idx >= 0 {
      if units[idx].endsSentence { return true }
      guard isAttachedClosingPunctuation(units[idx]) else { return false }
      idx -= 1
    }
    return false
  }

  private static func endsClauseThroughClosingPunctuation(
    in units: [TimedUnit], endingAt index: Int
  ) -> Bool {
    var idx = index
    while idx >= 0 {
      if units[idx].endsClause { return true }
      guard isAttachedClosingPunctuation(units[idx]) else { return false }
      idx -= 1
    }
    return false
  }

  private static func attachTrailingPunctuationAcrossPauses(_ units: inout [TimedUnit]) {
    guard units.count >= 2 else { return }
    for idx in 1..<units.count {
      let prev = units[idx - 1]
      let cur = units[idx]
      guard cur.passageIndex == prev.passageIndex,
        cur.speakerKey == prev.speakerKey,
        containsSpeechScalar(prev.text),
        isPureTrailingPunctuation(cur.text),
        cur.startMs - prev.endMs >= pauseBreakGapMs
      else { continue }
      // Pull closing punctuation back to its own cue after clamping a stretched word pause so
      // sentence marks never strand at the beginning of the next cue.
      units[idx] = TimedUnit(
        text: cur.text, startMs: prev.startMs, endMs: prev.endMs, provenance: prev.provenance,
        trackID: prev.trackID, passageIndex: prev.passageIndex, speakerKey: prev.speakerKey,
        speakerName: prev.speakerName, endsSentence: cur.endsSentence, endsClause: cur.endsClause,
        attachedToPrevious: true, isAttachedPunctuation: true)
    }
  }

  private static func clampUnitsToMediaBounds(
    _ units: [TimedUnit], mediaEndMs: Int
  ) -> [TimedUnit] {
    guard mediaEndMs > 0 else { return units }
    return units.compactMap { unit in
      let s = max(0, min(unit.startMs, mediaEndMs - 1))
      let e = max(s + 1, min(unit.endMs, mediaEndMs))
      guard e > s, s < mediaEndMs else { return nil }
      var copy = unit
      copy.startMs = s
      copy.endMs = e
      return copy
    }
  }

  // MARK: - Cue Segmentation & Overlap Resolution

  private static func spansForbiddenGap(
    from prevEndMs: Int, to nextStartMs: Int, in forbiddenGaps: [(startMs: Int, endMs: Int)]
  ) -> Bool {
    forbiddenGaps.contains { prevEndMs <= $0.startMs && nextStartMs >= $0.endMs }
  }

  private static func buildCues(
    from units: [TimedUnit], forbiddenGaps: [(startMs: Int, endMs: Int)] = [],
    recoveredPauses: [(startMs: Int, endMs: Int)] = [],
    includeSpeakerNames: Bool, mediaEndMs: Int?
  ) -> Result<[SubtitleCue], SubtitleUnavailableReason> {
    guard !units.isEmpty else { return .success([]) }

    // Build continuous active-speech burst spans per passage (splitting whenever consecutive units
    // within the same passage pause >= pauseBreakGapMs or cross a known gap), so silence or gaps
    // inside overlapping turns never drag later spoken words backward into an earlier speaker's cue.
    var unitsByPassage: [Int: [TimedUnit]] = [:]
    for unit in units { unitsByPassage[unit.passageIndex, default: []].append(unit) }
    var activeSpans: [(startMs: Int, endMs: Int)] = []
    for (_, list) in unitsByPassage {
      if Task.isCancelled { return .failure(.emptyTranscript) }
      let ordered = list.sorted {
        if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
        return $0.endMs < $1.endMs
      }
      var burstStart: Int?
      var burstEnd = 0
      for unit in ordered {
        guard unit.endMs > unit.startMs else { continue }
        if let currentStart = burstStart {
          if unit.startMs - burstEnd >= pauseBreakGapMs
            || spansForbiddenGap(from: burstEnd, to: unit.startMs, in: forbiddenGaps)
          {
            if burstEnd > currentStart { activeSpans.append((currentStart, burstEnd)) }
            burstStart = unit.startMs
            burstEnd = unit.endMs
          } else {
            burstEnd = max(burstEnd, unit.endMs)
          }
        } else {
          burstStart = unit.startMs
          burstEnd = unit.endMs
        }
      }
      if let currentStart = burstStart, burstEnd > currentStart {
        activeSpans.append((currentStart, burstEnd))
      }
    }

    var boundariesSet = Set<Int>()
    for span in activeSpans {
      boundariesSet.insert(span.startMs)
      boundariesSet.insert(span.endMs)
    }
    insertCrossingWordEndBoundaries(units, into: &boundariesSet, activeSpans: activeSpans)
    let boundaries = boundariesSet.sorted()
    guard boundaries.count >= 2 else { return .success([]) }

    struct IntervalBucket {
      let startMs: Int
      var endMs: Int
      var units: [OrderedTimedUnit]
      var hasSustainedUnits: Bool = false
    }

    // Assign every unit once to the unique active-speech boundary interval containing its spoken
    // start (shifting only a brief boundary graze to the next interval when most of its duration
    // falls there and its speaker already has words in the earlier interval), then carry
    // still-active spoken words across subsequent interval boundaries up to their own `endMs`.
    let unitAssignments = assignUnitsToIntervals(units, boundaries: boundaries)
    var primaryByInterval: [[OrderedTimedUnit]] = Array(repeating: [], count: boundaries.count - 1)
    for (idx, intervalIdx) in unitAssignments.enumerated() {
      primaryByInterval[intervalIdx].append(OrderedTimedUnit(order: idx, unit: units[idx]))
    }

    let sustainedFlags = sustainActiveWords(in: &primaryByInterval, boundaries: boundaries)
    let speakerPrefixes = SpeakerPrefixTable.build(from: includeSpeakerNames ? units : [])

    var denseBuckets: [IntervalBucket] = []
    for i in 0..<(boundaries.count - 1) {
      denseBuckets.append(
        IntervalBucket(
          startMs: boundaries[i], endMs: boundaries[i + 1], units: primaryByInterval[i],
          hasSustainedUnits: sustainedFlags[i]))
    }

    var rawBuckets: [IntervalBucket] = denseBuckets.filter {
      !$0.units.isEmpty && $0.endMs > $0.startMs
    }

    // Allow a trailing bucket whose single/overlap span ended at `rawBuckets[i].endMs` to reclaim
    // immediately following empty slack up to its max unit end or the next occupied bucket.
    for i in 0..<rawBuckets.count {
      let maxUnitEnd = rawBuckets[i].units.map(\.unit.endMs).max() ?? rawBuckets[i].endMs
      let nextStart = i + 1 < rawBuckets.count ? rawBuckets[i + 1].startMs : Int.max
      let cap = min(nextStart, mediaEndMs ?? Int.max)
      let stretched = min(max(rawBuckets[i].endMs, maxUnitEnd), cap)
      if stretched > rawBuckets[i].endMs { rawBuckets[i].endMs = stretched }
    }

    // Merge consecutive buckets belonging ONLY to the exact same speaker/passage when there is
    // no pause >= 600ms across the merge, so solo speech segments naturally over 1-7s.
    var mergedBuckets: [IntervalBucket] = []
    for bucket in rawBuckets {
      let speakers = Set(bucket.units.map(\.unit.speakerKey))
      let passages = Set(bucket.units.map(\.unit.passageIndex))
      if let last = mergedBuckets.last {
        let sameSustainedOnly =
          last.hasSustainedUnits && bucket.hasSustainedUnits
          && Set(last.units.map(\.order)) == Set(bucket.units.map(\.order))
        let allowSustainMerge = (!last.hasSustainedUnits && !bucket.hasSustainedUnits) || sameSustainedOnly
        if allowSustainMerge,
          speakers.count == 1, passages.count == 1,
          Set(last.units.map(\.unit.speakerKey)) == speakers,
          Set(last.units.map(\.unit.passageIndex)) == passages
        {
          let lastEnd = last.units.map(\.unit.endMs).max() ?? last.endMs
          let nextStart = bucket.units.map(\.unit.startMs).min() ?? bucket.startMs
          if nextStart - lastEnd < pauseBreakGapMs,
            !spansForbiddenGap(from: lastEnd, to: nextStart, in: forbiddenGaps)
          {
            var seenOrders = Set(last.units.map(\.order))
            var combinedUnits = last.units
            for item in bucket.units where seenOrders.insert(item.order).inserted {
              combinedUnits.append(item)
            }
            combinedUnits.sort { $0.order < $1.order }
            let combined = IntervalBucket(
              startMs: last.startMs, endMs: max(last.endMs, bucket.endMs), units: combinedUnits,
              hasSustainedUnits: last.hasSustainedUnits || bucket.hasSustainedUnits)
            mergedBuckets[mergedBuckets.count - 1] = combined
            continue
          }
        }
      }
      mergedBuckets.append(bucket)
    }

    var cues: [SubtitleCue] = []
    var timeFloorMs = 0

    for bucket in mergedBuckets {
      let bucketUnits = bucket.units.map(\.unit)
      let distinctSpeakers = Set(bucketUnits.map(\.speakerKey))
      let distinctPassages = Set(bucketUnits.map(\.passageIndex))
      if distinctSpeakers.count <= 1 && distinctPassages.count <= 1 {
        switch segmentSingleSpeakerUnits(
          bucketUnits, windowStartMs: max(timeFloorMs, bucket.startMs),
          windowEndMs: bucket.endMs, forbiddenGaps: forbiddenGaps,
          includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes,
          mediaEndMs: mediaEndMs)
        {
        case .success(let soloCues):
          cues.append(contentsOf: soloCues)
          if let lastEnd = soloCues.last?.endMs { timeFloorMs = max(timeFloorMs, lastEnd) }
        case .failure(let reason):
          return .failure(reason)
        }
      } else {
        let intervalStart = max(timeFloorMs, bucket.startMs)
        let intervalEnd = bucket.endMs
        switch emitTimeAlignedOverlapBucket(
          bucketUnits, startMs: intervalStart, endMs: intervalEnd,
          includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes)
        {
        case .success(let overlapCues):
          cues.append(contentsOf: overlapCues)
          if let lastEnd = overlapCues.last?.endMs { timeFloorMs = max(timeFloorMs, lastEnd) }
        case .failure(let reason):
          return .failure(reason)
        }
      }
    }
    extendShortCuesIntoSilence(
      &cues, forbiddenGaps: forbiddenGaps, recoveredPauses: recoveredPauses,
      mediaEndMs: mediaEndMs)
    return .success(cues)
  }

  private static func extendShortCuesIntoSilence(
    _ cues: inout [SubtitleCue],
    forbiddenGaps: [(startMs: Int, endMs: Int)],
    recoveredPauses: [(startMs: Int, endMs: Int)] = [],
    mediaEndMs: Int?
  ) {
    guard !cues.isEmpty else { return }
    var continuousStartMs = cues[0].startMs
    for idx in cues.indices {
      if idx > 0 {
        let prev = cues[idx - 1]
        let cur = cues[idx]
        let prevLines = Set(prev.lines)
        if !(cur.startMs == prev.endMs && cur.lines.allSatisfy { prevLines.contains($0) }) {
          continuousStartMs = cur.startMs
        }
      }
      let cue = cues[idx]
      let desiredEnd = continuousStartMs + preferredMinCueDurationMs
      guard cue.endMs < desiredEnd else { continue }
      var maxSafeEnd =
        idx + 1 < cues.count
        ? cues[idx + 1].startMs
        : (mediaEndMs.flatMap { $0 > 0 ? $0 : nil } ?? cue.endMs)
      if let mediaEndMs, mediaEndMs > 0 {
        maxSafeEnd = min(maxSafeEnd, mediaEndMs)
      }
      for gap in forbiddenGaps {
        if gap.startMs >= cue.endMs {
          maxSafeEnd = min(maxSafeEnd, gap.startMs)
        } else if gap.startMs < cue.endMs && gap.endMs > cue.endMs {
          maxSafeEnd = min(maxSafeEnd, gap.endMs)
        }
      }
      for pause in recoveredPauses {
        if cue.startMs < pause.startMs && pause.endMs > cue.endMs && pause.startMs < desiredEnd {
          let pauseSafeEnd = max(cue.endMs, pause.endMs - pauseBreakGapMs)
          maxSafeEnd = min(maxSafeEnd, pauseSafeEnd)
        }
      }
      let extendedEnd = min(desiredEnd, maxSafeEnd)
      if extendedEnd > cue.endMs {
        cues[idx] = SubtitleCue(startMs: cue.startMs, endMs: extendedEnd, lines: cue.lines)
      }
    }
  }

  private struct PlannedCue {
    let preferredStartMs: Int
    let preferredEndMs: Int
    let lines: [String]
  }

  private static func segmentSingleSpeakerUnits(
    _ units: [TimedUnit], windowStartMs: Int, windowEndMs: Int,
    forbiddenGaps: [(startMs: Int, endMs: Int)] = [], includeSpeakerNames: Bool,
    speakerPrefixes: SpeakerPrefixTable, mediaEndMs: Int?
  ) -> Result<[SubtitleCue], SubtitleUnavailableReason> {
    guard !units.isEmpty else { return .success([]) }
    let effectiveWindowEnd =
      mediaEndMs.map { $0 > 0 ? min(windowEndMs, $0) : windowEndMs } ?? windowEndMs
    guard effectiveWindowEnd > windowStartMs else { return .failure(.missingOrInvalidTiming) }
    let speakerName = includeSpeakerNames ? units.first?.speakerName : nil
    let speakerKey = units.first?.speakerKey

    var plannedCues: [PlannedCue] = []
    var cursor = 0
    var groupStartFloor = windowStartMs

    while cursor < units.count {
      var bestEndIdx = cursor + 1
      var candidateUnits = [units[cursor]]
      let firstStart = max(groupStartFloor, units[cursor].startMs)
      var maxCandidateEnd = units[cursor].endMs

      while bestEndIdx < units.count {
        let nextUnit = units[bestEndIdx]
        let isNextAttachedClosing = isAttachedClosingPunctuation(nextUnit)
        if spansForbiddenGap(from: maxCandidateEnd, to: nextUnit.startMs, in: forbiddenGaps)
          || (!isNextAttachedClosing && nextUnit.startMs - maxCandidateEnd >= pauseBreakGapMs)
        {
          break
        }

        let curSpanEnd = max(firstStart + 1, maxCandidateEnd)
        let nextSpanEnd = max(curSpanEnd, nextUnit.endMs)
        let elapsedBeforeNext = curSpanEnd - firstStart

        // Prefer breaking at sentence end once cue is already >= 1s.
        if !isNextAttachedClosing,
          endsSentenceThroughClosingPunctuation(in: units, endingAt: bestEndIdx - 1),
          elapsedBeforeNext >= preferredMinCueDurationMs
        {
          break
        }
        if !isNextAttachedClosing,
          nextSpanEnd - firstStart > preferredMaxCueDurationMs,
          elapsedBeforeNext >= 1
        {
          break
        }

        let proposed = candidateUnits + [nextUnit]
        let proposedText = joinedSpeechText(proposed)
        let proposedPrefix =
          includeSpeakerNames
          ? speakerPrefixes.prefix(
            forSpeakerKey: speakerKey, fallbackName: speakerName,
            lineLimit: maxLineLimit(forSpeech: proposedText))
          : nil
        if wrapLines(
          proposedText, prefix: proposedPrefix, allowCharacterBreak: false,
          allowSpaceFreeBreak: true) == nil
        {
          break
        }
        candidateUnits = proposed
        maxCandidateEnd = max(maxCandidateEnd, nextUnit.endMs)
        bestEndIdx += 1
      }

      if bestEndIdx < units.count,
        isAttachedClosingPunctuation(units[bestEndIdx]),
        !spansForbiddenGap(from: maxCandidateEnd, to: units[bestEndIdx].startMs, in: forbiddenGaps)
      {
        var backIdx = candidateUnits.count - 1
        while backIdx > 0 && candidateUnits[backIdx].attachedToPrevious {
          backIdx -= 1
        }
        if backIdx > 0 {
          candidateUnits = Array(candidateUnits[..<backIdx])
          bestEndIdx = cursor + candidateUnits.count
        }
      }

      // If `nextUnit` broke because duration > 7s or wrapping exceeded 2 lines, try backing off to
      // a sentence/clause boundary inside `candidateUnits` as long as duration stays >= 1s.
      if bestEndIdx < units.count && candidateUnits.count > 2 {
        let totalDur = (candidateUnits.map(\.endMs).max() ?? candidateUnits.last!.endMs) - firstStart
        if totalDur > preferredMaxCueDurationMs / 2 {
          if let splitIdx = preferredSplitIndex(in: candidateUnits, startFloor: firstStart) {
            candidateUnits = Array(candidateUnits[..<splitIdx])
            bestEndIdx = cursor + candidateUnits.count
          }
        }
      }

      let speechText = joinedSpeechText(candidateUnits)
      let speakerPrefix =
        includeSpeakerNames
        ? speakerPrefixes.prefix(
          forSpeakerKey: speakerKey, fallbackName: speakerName,
          lineLimit: maxLineLimit(forSpeech: speechText))
        : nil
      let attributedPages = wrapIntoAttributedPages(
        speechText, prefix: speakerPrefix, maxLinesPerPage: maxLinesPerCue)
      let minCandidateStart = candidateUnits.map(\.startMs).min() ?? candidateUnits.first!.startMs
      let maxCandidateEndFinal = candidateUnits.map(\.endMs).max() ?? candidateUnits.last!.endMs
      let rawStart = min(effectiveWindowEnd - 1, max(groupStartFloor, minCandidateStart))
      let rawEnd = min(maxCandidateEndFinal, effectiveWindowEnd)
      let nextStartCap =
        bestEndIdx < units.count
        ? max(rawStart + 1, units[bestEndIdx].startMs) : max(rawStart + 1, effectiveWindowEnd)
      let chunkEnd = max(rawStart + 1, min(rawEnd, nextStartCap, effectiveWindowEnd))

      if !attributedPages.isEmpty {
        if attributedPages.count == 1 {
          plannedCues.append(
            PlannedCue(preferredStartMs: rawStart, preferredEndMs: chunkEnd, lines: attributedPages[0]))
        } else {
          let pageCount = attributedPages.count
          let duration = max(1, chunkEnd - rawStart)
          for (p, pageLines) in attributedPages.enumerated() {
            let ps = rawStart + (duration * p) / pageCount
            let pe = max(ps + 1, rawStart + (duration * (p + 1)) / pageCount)
            plannedCues.append(
              PlannedCue(preferredStartMs: ps, preferredEndMs: pe, lines: pageLines))
          }
        }
        groupStartFloor = chunkEnd
      }
      cursor = bestEndIdx
    }

    guard !plannedCues.isEmpty else { return .success([]) }
    guard effectiveWindowEnd - windowStartMs >= plannedCues.count else {
      return .failure(.missingOrInvalidTiming)
    }

    var cues: [SubtitleCue] = []
    cues.reserveCapacity(plannedCues.count)
    var currentStartFloor = windowStartMs
    for idx in 0..<plannedCues.count {
      let item = plannedCues[idx]
      let remainingAfter = plannedCues.count - 1 - idx
      let maxAllowedEnd = effectiveWindowEnd - remainingAfter
      let maxAllowedStart = maxAllowedEnd - 1
      guard currentStartFloor <= maxAllowedStart else {
        return .failure(.missingOrInvalidTiming)
      }
      let rawStart = max(currentStartFloor, min(item.preferredStartMs, maxAllowedStart))
      let nextStartCap =
        idx + 1 < plannedCues.count
        ? max(rawStart + 1, min(plannedCues[idx + 1].preferredStartMs, maxAllowedEnd))
        : maxAllowedEnd
      let maxDurationEnd =
        rawStart <= Int.max - preferredMaxCueDurationMs
        ? rawStart + preferredMaxCueDurationMs
        : Int.max
      let desiredEnd = max(
        rawStart + 1,
        min(item.preferredEndMs, nextStartCap, maxAllowedEnd, maxDurationEnd))
      guard rawStart < desiredEnd, desiredEnd <= effectiveWindowEnd else {
        return .failure(.missingOrInvalidTiming)
      }
      cues.append(SubtitleCue(startMs: rawStart, endMs: desiredEnd, lines: item.lines))
      currentStartFloor = desiredEnd
    }
    return .success(cues)
  }

  private static func preferredSplitIndex(in units: [TimedUnit], startFloor: Int) -> Int? {
    for idx in stride(from: units.count - 1, through: 1, by: -1) {
      guard !isAttachedClosingPunctuation(units[idx]) else { continue }
      let candidate = units[idx - 1]
      if endsSentenceThroughClosingPunctuation(in: units, endingAt: idx - 1)
        && (candidate.endMs - startFloor) >= preferredMinCueDurationMs
      {
        return idx
      }
    }
    for idx in stride(from: units.count - 1, through: 1, by: -1) {
      guard !isAttachedClosingPunctuation(units[idx]) else { continue }
      let candidate = units[idx - 1]
      if endsClauseThroughClosingPunctuation(in: units, endingAt: idx - 1)
        && (candidate.endMs - startFloor) >= preferredMinCueDurationMs
      {
        return idx
      }
    }
    return nil
  }

  private struct SpeakerOverlapPhrase {
    let speakerKey: String
    let startMs: Int
    var endMs: Int
    let units: [TimedUnit]
  }

  /// Breaks each speaker's overlapping stream into compact <=1-line timed phrases and sweeps their
  /// entry/exit timestamps so words spoken later in a long overlap appear at their actual time
  /// instead of all showing at `startMs` (#5044).
  private static func emitTimeAlignedOverlapBucket(
    _ units: [TimedUnit], startMs: Int, endMs: Int, includeSpeakerNames: Bool,
    speakerPrefixes: SpeakerPrefixTable
  ) -> Result<[SubtitleCue], SubtitleUnavailableReason> {
    guard endMs > startMs else { return .failure(.overlapPaginationExhausted) }

    var unitsBySpeaker: [String: [TimedUnit]] = [:]
    var speakerOrder: [String] = []
    for unit in units {
      if unitsBySpeaker[unit.speakerKey] == nil {
        speakerOrder.append(unit.speakerKey)
      }
      unitsBySpeaker[unit.speakerKey, default: []].append(unit)
    }

    var allPhrases: [SpeakerOverlapPhrase] = []
    for speakerKey in speakerOrder {
      guard let speakerUnits = unitsBySpeaker[speakerKey], !speakerUnits.isEmpty else { continue }
      let rawSpeakerName = includeSpeakerNames ? speakerUnits.first?.speakerName : nil
      let prefix = speakerPrefixes.prefix(
        forSpeakerKey: speakerKey, fallbackName: rawSpeakerName,
        lineLimit: maxLineLimit(forSpeech: joinedSpeechText(speakerUnits)))
      var speakerPhrases: [SpeakerOverlapPhrase] = []
      var cursor = 0
      while cursor < speakerUnits.count {
        var endIdx = cursor + 1
        var currentUnits = [speakerUnits[cursor]]
        let phraseFirstStart = max(startMs, speakerUnits[cursor].startMs)
        var phraseMaxEnd = speakerUnits[cursor].endMs

        while endIdx < speakerUnits.count {
          let nextUnit = speakerUnits[endIdx]
          let isNextAttachedClosing = isAttachedClosingPunctuation(nextUnit)
          if !isNextAttachedClosing && nextUnit.startMs - phraseMaxEnd >= pauseBreakGapMs { break }
          if !isNextAttachedClosing,
            endsSentenceThroughClosingPunctuation(in: speakerUnits, endingAt: endIdx - 1),
            (max(phraseFirstStart + 1, phraseMaxEnd) - phraseFirstStart) >= preferredMinCueDurationMs
          {
            break
          }
          if !isNextAttachedClosing,
            max(phraseFirstStart + 1, max(phraseMaxEnd, nextUnit.endMs)) - phraseFirstStart
              > preferredMaxCueDurationMs / 2
          {
            break
          }
          let proposed = currentUnits + [nextUnit]
          let proposedText = joinedSpeechText(proposed)
          guard let lines = wrapLines(proposedText, prefix: prefix, allowCharacterBreak: false),
            lines.count <= 1
          else {
            break
          }
          currentUnits = proposed
          phraseMaxEnd = max(phraseMaxEnd, nextUnit.endMs)
          endIdx += 1
        }
        if endIdx < speakerUnits.count,
          isAttachedClosingPunctuation(speakerUnits[endIdx])
        {
          var backIdx = currentUnits.count - 1
          while backIdx > 0 && currentUnits[backIdx].attachedToPrevious {
            backIdx -= 1
          }
          if backIdx > 0 {
            currentUnits = Array(currentUnits[..<backIdx])
            endIdx = cursor + currentUnits.count
          }
        }

        let minPhraseStart = currentUnits.map(\.startMs).min() ?? currentUnits.first!.startMs
        let pStart = max(startMs, min(endMs - 1, minPhraseStart))
        let rawEnd = max(pStart + 1, currentUnits.map(\.endMs).max() ?? phraseMaxEnd)
        let pEnd = min(endMs, rawEnd)
        if pEnd > pStart {
          speakerPhrases.append(
            SpeakerOverlapPhrase(
              speakerKey: speakerKey, startMs: pStart, endMs: pEnd, units: currentUnits))
        }
        cursor = endIdx
      }
      allPhrases.append(contentsOf: speakerPhrases)
    }

    guard !allPhrases.isEmpty else {
      return paginateOverlapBucket(
        units, startMs: startMs, endMs: endMs, includeSpeakerNames: includeSpeakerNames,
        speakerPrefixes: speakerPrefixes)
    }

    let minOverlapBoundarySpacingMs = 450
    var rawInterior: Set<Int> = []
    for phrase in allPhrases {
      if phrase.startMs > startMs && phrase.startMs < endMs { rawInterior.insert(phrase.startMs) }
      if phrase.endMs > startMs && phrase.endMs < endMs { rawInterior.insert(phrase.endMs) }
    }
    var boundaries: [Int] = [startMs]
    for candidate in rawInterior.sorted() {
      guard let prev = boundaries.last else { continue }
      if candidate - prev >= minOverlapBoundarySpacingMs,
        endMs - candidate >= minOverlapBoundarySpacingMs
      {
        boundaries.append(candidate)
      }
    }
    boundaries.append(endMs)
    guard boundaries.count >= 2 else { return .success([]) }

    let assignments = assignUnitsToIntervals(
      units, boundaries: boundaries, preferMajorityShift: true)
    var intervalItems: [[OrderedTimedUnit]] = Array(repeating: [], count: boundaries.count - 1)
    for (idx, intervalIdx) in assignments.enumerated() {
      intervalItems[intervalIdx].append(OrderedTimedUnit(order: idx, unit: units[idx]))
    }
    _ = sustainActiveWords(
      in: &intervalItems, boundaries: boundaries, mode: .overlapPhraseBoundary)

    var cues: [SubtitleCue] = []
    var floorMs = startMs
    for i in 0..<(boundaries.count - 1) {
      let subStart = max(floorMs, boundaries[i])
      let subEnd = boundaries[i + 1]
      if subEnd <= subStart {
        if !intervalItems[i].isEmpty { return .failure(.overlapPaginationExhausted) }
        continue
      }
      let activeUnits = intervalItems[i].map(\.unit)
      guard !activeUnits.isEmpty else { continue }
      let minUnitStart = activeUnits.map(\.startMs).min() ?? subStart
      let maxUnitEnd = activeUnits.map(\.endMs).max() ?? subEnd
      let cueStart = max(subStart, min(subEnd - 1, minUnitStart))
      let cueEnd = min(subEnd, max(cueStart + 1, maxUnitEnd))
      switch paginateOverlapBucket(
        activeUnits, startMs: cueStart, endMs: cueEnd, includeSpeakerNames: includeSpeakerNames,
        speakerPrefixes: speakerPrefixes)
      {
      case .success(let subCues):
        cues.append(contentsOf: subCues)
        if let lastEnd = subCues.last?.endMs { floorMs = max(floorMs, lastEnd) }
      case .failure(let reason):
        return .failure(reason)
      }
    }
    return .success(cues)
  }

  private struct OrderedTimedUnit {
    let order: Int
    let unit: TimedUnit
  }

  /// Splits an overlap-exit boundary at a crossing word's `endMs` only when the boundary enters
  /// solo speech, avoiding cascading word-by-word micro-splits across continuous overlaps (#5044).
  private static func insertCrossingWordEndBoundaries(
    _ units: [TimedUnit], into boundariesSet: inout Set<Int>,
    activeSpans: [(startMs: Int, endMs: Int)],
    minSpacingMs: Int = 100,
    minExclusive: Int? = nil, maxExclusive: Int? = nil
  ) {
    var candidates: [(startMs: Int, endMs: Int)] = []
    candidates.reserveCapacity(units.count)
    for unit in units where !unit.isAttachedPunctuation && unit.endMs > unit.startMs {
      if let minExclusive, unit.endMs <= minExclusive { continue }
      if let maxExclusive, unit.endMs >= maxExclusive { continue }
      candidates.append((unit.startMs, unit.endMs))
    }
    guard !candidates.isEmpty, !boundariesSet.isEmpty else { return }
    candidates.sort {
      if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
      return $0.endMs < $1.endMs
    }

    let seedBoundaries = boundariesSet.sorted()
    let spanStarts = activeSpans.map(\.startMs).sorted()
    let spanEnds = activeSpans.map(\.endMs).sorted()
    var spanStartIdx = 0
    var spanEndIdx = 0
    var activeAfterBoundaryCount = 0

    func isFarEnoughFromSeeds(_ target: Int) -> Bool {
      var lo = 0
      var hi = seedBoundaries.count
      while lo < hi {
        let mid = (lo + hi) / 2
        if seedBoundaries[mid] < target {
          lo = mid + 1
        } else {
          hi = mid
        }
      }
      if lo < seedBoundaries.count && seedBoundaries[lo] - target < minSpacingMs { return false }
      if lo > 0 && target - seedBoundaries[lo - 1] < minSpacingMs { return false }
      return true
    }

    var candidateIdx = 0
    var activeCrossing: [(startMs: Int, endMs: Int)] = []
    var pendingInserted: [Int] = []
    for boundary in seedBoundaries {
      while candidateIdx < candidates.count && candidates[candidateIdx].startMs < boundary {
        let candidate = candidates[candidateIdx]
        candidateIdx += 1
        if candidate.endMs > boundary {
          activeCrossing.append(candidate)
        }
      }
      while spanStartIdx < spanStarts.count && spanStarts[spanStartIdx] <= boundary {
        activeAfterBoundaryCount += 1
        spanStartIdx += 1
      }
      while spanEndIdx < spanEnds.count && spanEnds[spanEndIdx] <= boundary {
        activeAfterBoundaryCount -= 1
        spanEndIdx += 1
      }
      if !activeCrossing.isEmpty {
        activeCrossing.removeAll { $0.endMs <= boundary }
      }
      guard !activeCrossing.isEmpty, activeAfterBoundaryCount <= 1 else { continue }
      if !pendingInserted.isEmpty {
        pendingInserted.removeAll { $0 <= boundary }
      }
      for candidate in activeCrossing where candidate.endMs - boundary >= minSpacingMs {
        guard isFarEnoughFromSeeds(candidate.endMs),
          pendingInserted.allSatisfy({ abs($0 - candidate.endMs) >= minSpacingMs })
        else { continue }
        if boundariesSet.insert(candidate.endMs).inserted {
          pendingInserted.append(candidate.endMs)
        }
      }
    }
  }

  /// Carries still-active spoken words across subsequent boundary intervals whenever that speaker
  /// does not start a new primary word at `intervalStart` itself, suppressing short ordinary-word
  /// repetition inside multi-speaker intervals (#5044).
  private enum ActiveWordSustainMode {
    case outerInterval
    case overlapPhraseBoundary
    case crowdedOverlapSplit
  }

  private static func sustainActiveWords(
    in intervals: inout [[OrderedTimedUnit]], boundaries: [Int],
    mode: ActiveWordSustainMode = .outerInterval
  ) -> [Bool] {
    var sustainedFlags = Array(repeating: false, count: intervals.count)
    guard intervals.count >= 2 else { return sustainedFlags }
    for i in 1..<intervals.count {
      let intervalStart = boundaries[i]
      var earliestPrimaryStart: [String: Int] = [:]
      var targetSpeakers: Set<String> = []
      for item in intervals[i] where !item.unit.isAttachedPunctuation {
        let key = item.unit.speakerKey
        targetSpeakers.insert(key)
        earliestPrimaryStart[key] = min(
          earliestPrimaryStart[key] ?? .max, item.unit.startMs)
      }
      var speakerCountsInPrev: [String: Int] = [:]
      for item in intervals[i - 1] where !item.unit.isAttachedPunctuation {
        speakerCountsInPrev[item.unit.speakerKey, default: 0] += 1
      }
      var existingOrders = Set(intervals[i].map(\.order))
      var lastWasSustainedBySpeaker: [String: Bool] = [:]
      var sustainedAny = false
      for item in intervals[i - 1] {
        let key = item.unit.speakerKey
        if !item.unit.isAttachedPunctuation {
          let nextPrimaryStart = earliestPrimaryStart[key] ?? .max
          let remainingMs = item.unit.endMs - intervalStart
          let durationMs = item.unit.endMs - item.unit.startMs
          let entersMultiSpeaker = targetSpeakers.contains { $0 != key }
          let meetsSustainThreshold: Bool
          switch mode {
          case .crowdedOverlapSplit:
            meetsSustainThreshold = remainingMs > 0
          case .overlapPhraseBoundary:
            if !entersMultiSpeaker {
              meetsSustainThreshold = remainingMs >= 100
            } else {
              let soleWordForSpeaker = speakerCountsInPrev[key, default: 0] == 1
              meetsSustainThreshold =
                (durationMs >= 700 && remainingMs >= 250)
                || (soleWordForSpeaker && remainingMs > 0 && remainingMs * 2 > durationMs)
            }
          case .outerInterval:
            if !entersMultiSpeaker {
              meetsSustainThreshold = remainingMs >= 100
            } else {
              meetsSustainThreshold =
                (durationMs >= 700 && remainingMs >= 250)
                || (remainingMs > 0 && remainingMs * 2 >= durationMs)
            }
          }
          if nextPrimaryStart > intervalStart,
            meetsSustainThreshold,
            existingOrders.insert(item.order).inserted
          {
            intervals[i].append(item)
            lastWasSustainedBySpeaker[key] = true
            sustainedAny = true
          } else {
            lastWasSustainedBySpeaker[key] = false
          }
        } else if lastWasSustainedBySpeaker[key] == true,
          existingOrders.insert(item.order).inserted
        {
          intervals[i].append(item)
        }
      }
      if sustainedAny {
        intervals[i].sort { $0.order < $1.order }
        sustainedFlags[i] = true
      }
    }
    return sustainedFlags
  }

  /// Maps each unit once to the boundary interval containing its spoken start, shifting a word
  /// across an exit boundary when its majority (or >3/4 for non-overlap boundaries) falls in the
  /// next interval and that speaker already has an earlier word in the earlier interval (#5044).
  private static func assignUnitsToIntervals(
    _ units: [TimedUnit], boundaries: [Int],
    preferMajorityShift: Bool = false
  ) -> [Int] {
    let intervalCount = boundaries.count - 1
    guard intervalCount > 0, !units.isEmpty else { return [] }
    let firstBoundary = boundaries[0]
    let lastBoundary = boundaries[intervalCount]

    var runningMinStartBySpeaker: [String: Int] = [:]
    var minFollowingStartMs: [Int?] = Array(repeating: nil, count: units.count)
    for idx in stride(from: units.count - 1, through: 0, by: -1) {
      let unit = units[idx]
      minFollowingStartMs[idx] = runningMinStartBySpeaker[unit.speakerKey]
      if !unit.isAttachedPunctuation {
        runningMinStartBySpeaker[unit.speakerKey] = min(
          runningMinStartBySpeaker[unit.speakerKey] ?? .max, unit.startMs)
      }
    }

    var assigned = Array(repeating: 0, count: units.count)
    var speakerCountsInInterval: [[String: Int]] = Array(repeating: [:], count: intervalCount)
    var maxAssignedBySpeaker: [String: Int] = [:]

    for idx in 0..<units.count {
      let unit = units[idx]
      if idx > 0 && unit.isAttachedPunctuation && unit.speakerKey == units[idx - 1].speakerKey {
        assigned[idx] = assigned[idx - 1]
        maxAssignedBySpeaker[unit.speakerKey] = max(
          maxAssignedBySpeaker[unit.speakerKey] ?? 0, assigned[idx])
        continue
      }
      let clampedStart = max(firstBoundary, min(lastBoundary - 1, unit.startMs))
      var low = 0
      var high = intervalCount - 1
      while low < high {
        let mid = (low + high + 1) / 2
        if boundaries[mid] <= clampedStart {
          low = mid
        } else {
          high = mid - 1
        }
      }
      let minAllowed = maxAssignedBySpeaker[unit.speakerKey] ?? 0
      var chosen = max(low, minAllowed)
      if chosen == low && chosen + 1 < intervalCount {
        let split = boundaries[chosen + 1]
        let beforeSplit = split - unit.startMs
        let duration = max(1, unit.endMs - unit.startMs)
        let crossesSplit = unit.endMs > split
        let shouldShift: Bool
        if preferMajorityShift && duration < 700 {
          let afterSplit = unit.endMs - split
          shouldShift = crossesSplit && afterSplit > beforeSplit
        } else {
          shouldShift = crossesSplit && beforeSplit <= 100 && beforeSplit * 4 <= duration
        }
        if shouldShift,
          speakerCountsInInterval[chosen][unit.speakerKey, default: 0] > 0,
          (minFollowingStartMs[idx] ?? .max) >= split
        {
          chosen += 1
        }
      }
      assigned[idx] = chosen
      maxAssignedBySpeaker[unit.speakerKey] = chosen
      speakerCountsInInterval[chosen][unit.speakerKey, default: 0] += 1
    }
    return assigned
  }

  private static func buildOverlapPages(
    _ units: [TimedUnit], includeSpeakerNames: Bool, speakerPrefixes: SpeakerPrefixTable
  ) -> [(lines: [String], speech: String, minStartMs: Int, maxEndMs: Int)] {
    // Group units by speaker in reading order; preserve trackID 1 (callSound) before trackID 0 on ties.
    var bySpeaker:
      [String: (
        key: String, trackID: UInt8, minStart: Int, maxEnd: Int, passageIdx: Int, name: String?,
        units: [TimedUnit]
      )] = [:]
    for unit in units {
      if var existing = bySpeaker[unit.speakerKey] {
        existing.units.append(unit)
        existing.minStart = min(existing.minStart, unit.startMs)
        existing.maxEnd = max(existing.maxEnd, unit.endMs)
        bySpeaker[unit.speakerKey] = existing
      } else {
        bySpeaker[unit.speakerKey] = (
          key: unit.speakerKey, trackID: unit.trackID ?? 0, minStart: unit.startMs,
          maxEnd: unit.endMs, passageIdx: unit.passageIndex, name: unit.speakerName, units: [unit])
      }
    }

    let orderedSpeakers = bySpeaker.values.sorted { lhs, rhs in
      if lhs.minStart != rhs.minStart { return lhs.minStart < rhs.minStart }
      if lhs.trackID != rhs.trackID { return lhs.trackID > rhs.trackID }
      return lhs.passageIdx < rhs.passageIdx
    }

    var pages: [(lines: [String], speech: String, minStartMs: Int, maxEndMs: Int)] = []
    for speaker in orderedSpeakers {
      let speech = joinedSpeechText(speaker.units)
      let baseLimit = maxLineLimit(forSpeech: speech)
      var activeLimit = baseLimit
      var prefix =
        includeSpeakerNames
        ? speakerPrefixes.prefix(
          forSpeakerKey: speaker.key, fallbackName: speaker.name, lineLimit: activeLimit)
        : nil
      var speakerChunks = wrapIntoAttributedPages(
        speech, prefix: prefix, maxLinesPerPage: maxLinesPerCue, lineLimitOverride: activeLimit)
      if activeLimit > maxCJKLineGraphemes,
        speakerChunks.contains(where: { chunk in
          let cueLimit = maxLineLimit(forSpeech: chunk.joined(separator: "\n"))
          return chunk.contains { $0.count > cueLimit }
        })
      {
        activeLimit = maxCJKLineGraphemes
        prefix =
          includeSpeakerNames
          ? speakerPrefixes.prefix(
            forSpeakerKey: speaker.key, fallbackName: speaker.name, lineLimit: activeLimit)
          : nil
        speakerChunks = wrapIntoAttributedPages(
          speech, prefix: prefix, maxLinesPerPage: maxLinesPerCue, lineLimitOverride: activeLimit)
      }

      let chunkSpeechText = speakerChunks.count == 1 ? speech : nil
      for chunk in speakerChunks {
        let ownSpeech = chunkSpeechText ?? chunk.joined(separator: "\n")
        if let last = pages.last, last.lines.count + chunk.count <= maxLinesPerCue {
          let combinedLines = last.lines + chunk
          let combinedSpeech = last.speech + "\n" + ownSpeech
          let effectiveLimit = min(
            maxLineLimit(forSpeech: combinedSpeech),
            maxLineLimit(forSpeech: combinedLines.joined(separator: "\n")))
          if combinedLines.allSatisfy({ $0.count <= effectiveLimit }) {
            pages[pages.count - 1] = (
              lines: combinedLines, speech: combinedSpeech,
              minStartMs: min(last.minStartMs, speaker.minStart),
              maxEndMs: max(last.maxEndMs, speaker.maxEnd))
            continue
          }
        }
        pages.append(
          (
            lines: chunk, speech: ownSpeech, minStartMs: speaker.minStart,
            maxEndMs: speaker.maxEnd))
      }
    }
    return pages
  }

  private static func paginateOverlapBucket(
    _ units: [TimedUnit], startMs: Int, endMs: Int, includeSpeakerNames: Bool,
    speakerPrefixes: SpeakerPrefixTable, depth: Int = 0
  ) -> Result<[SubtitleCue], SubtitleUnavailableReason> {
    guard endMs > startMs else { return .failure(.overlapPaginationExhausted) }
    let pages = buildOverlapPages(
      units, includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes)
    guard !pages.isEmpty else { return .success([]) }

    if pages.count >= 2 && depth < 6 {
      var candidateSet = Set<Int>()
      for unit in units where !unit.isAttachedPunctuation {
        if unit.startMs > startMs && unit.startMs < endMs { candidateSet.insert(unit.startMs) }
        if unit.endMs > startMs && unit.endMs < endMs { candidateSet.insert(unit.endMs) }
      }
      let sortedCandidates = candidateSet.sorted()
      let midpoint = (startMs + endMs) / 2
      let sampledCandidates: [Int]
      if sortedCandidates.count <= 12 {
        sampledCandidates = sortedCandidates
      } else {
        var pickedIndices = Set<Int>()
        for step in 0..<12 {
          pickedIndices.insert((step * (sortedCandidates.count - 1)) / 11)
        }
        if let midClosestIdx = sortedCandidates.indices.min(by: {
          abs(sortedCandidates[$0] - midpoint) < abs(sortedCandidates[$1] - midpoint)
        }) {
          pickedIndices.insert(midClosestIdx)
        }
        sampledCandidates = pickedIndices.sorted().map { sortedCandidates[$0] }
      }

      var bestCandidate:
        (
          rank: Int, totalPages: Int, carriedCount: Int, distance: Int, splitMs: Int,
          leftUnits: [TimedUnit], rightUnits: [TimedUnit]
        )?
      for splitMs in sampledCandidates {
        let boundaries = [startMs, splitMs, endMs]
        let assignments = assignUnitsToIntervals(
          units, boundaries: boundaries, preferMajorityShift: true)
        var splitBuckets: [[OrderedTimedUnit]] = [[], []]
        for (idx, intervalIdx) in assignments.enumerated() {
          splitBuckets[intervalIdx].append(OrderedTimedUnit(order: idx, unit: units[idx]))
        }
        _ = sustainActiveWords(
          in: &splitBuckets, boundaries: boundaries, mode: .crowdedOverlapSplit)
        let leftUnits = splitBuckets[0].map(\.unit)
        let rightUnits = splitBuckets[1].map(\.unit)
        guard !leftUnits.isEmpty, !rightUnits.isEmpty,
          leftUnits.count < units.count || rightUnits.count < units.count
        else { continue }
        let leftPagesCount = buildOverlapPages(
          leftUnits, includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes
        ).count
        let rightPagesCount = buildOverlapPages(
          rightUnits, includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes
        ).count
        let rank: Int
        if leftPagesCount <= 1 && rightPagesCount <= 1 {
          rank = 0
        } else if max(leftPagesCount, rightPagesCount) < pages.count {
          rank = 1
        } else if min(leftPagesCount, rightPagesCount) < pages.count {
          rank = 2
        } else {
          rank = 3
        }
        let totalPages = leftPagesCount + rightPagesCount
        let carriedCount = (leftUnits.count + rightUnits.count) - units.count
        let distance = abs(splitMs - midpoint)
        let isBetter: Bool
        if let currentBest = bestCandidate {
          if rank != currentBest.rank {
            isBetter = rank < currentBest.rank
          } else if totalPages != currentBest.totalPages {
            isBetter = totalPages < currentBest.totalPages
          } else if carriedCount != currentBest.carriedCount {
            isBetter = carriedCount < currentBest.carriedCount
          } else {
            isBetter = distance < currentBest.distance
          }
        } else {
          isBetter = true
        }
        if isBetter {
          bestCandidate = (
            rank, totalPages, carriedCount, distance, splitMs, leftUnits, rightUnits)
        }
      }

      if let best = bestCandidate {
        let leftStart = max(
          startMs, min(best.splitMs - 1, best.leftUnits.map(\.startMs).min() ?? startMs))
        let leftEnd = min(
          best.splitMs, max(leftStart + 1, best.leftUnits.map(\.endMs).max() ?? best.splitMs))
        let rightStart = max(
          leftEnd,
          max(best.splitMs, min(endMs - 1, best.rightUnits.map(\.startMs).min() ?? best.splitMs)))
        let rightEnd = min(
          endMs, max(rightStart + 1, best.rightUnits.map(\.endMs).max() ?? endMs))
        if leftEnd > leftStart && rightEnd > rightStart,
          case .success(let leftCues) = paginateOverlapBucket(
            best.leftUnits, startMs: leftStart, endMs: leftEnd,
            includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes,
            depth: depth + 1),
          case .success(let rightCues) = paginateOverlapBucket(
            best.rightUnits, startMs: rightStart, endMs: rightEnd,
            includeSpeakerNames: includeSpeakerNames, speakerPrefixes: speakerPrefixes,
            depth: depth + 1)
        {
          return .success(leftCues + rightCues)
        }
      }
    }
    let pageCount = pages.count
    let totalDuration = endMs - startMs
    guard totalDuration >= pageCount else {
      return .failure(.overlapPaginationExhausted)
    }

    let orderedPages =
      pages.enumerated().sorted { lhs, rhs in
        let lStart = max(startMs, min(endMs, lhs.element.minStartMs))
        let rStart = max(startMs, min(endMs, rhs.element.minStartMs))
        if lStart != rStart { return lStart < rStart }
        let lEnd = max(lStart, min(endMs, lhs.element.maxEndMs))
        let rEnd = max(rStart, min(endMs, rhs.element.maxEndMs))
        if lEnd != rEnd { return lEnd < rEnd }
        return lhs.offset < rhs.offset
      }.map(\.element)

    var cues: [SubtitleCue] = []
    cues.reserveCapacity(pageCount)
    var cursor = startMs
    for p in 0..<pageCount {
      let page = orderedPages[p]
      let pStart = cursor
      let rawEnd: Int
      if p == pageCount - 1 {
        rawEnd = endMs
      } else {
        let remaining = pageCount - 1 - p
        let evenTarget = startMs + (totalDuration * (p + 1)) / pageCount
        let clampedPageEnd = max(startMs, min(endMs, page.maxEndMs))
        let nextPageStart = max(startMs, min(endMs, orderedPages[p + 1].minStartMs))
        var target = evenTarget
        if clampedPageEnd < endMs {
          target = min(target, clampedPageEnd)
        }
        if nextPageStart > target {
          target = max(target, min(clampedPageEnd, nextPageStart))
        }
        rawEnd = max(cursor + 1, min(endMs - remaining, target))
      }
      let maxDurationEnd =
        pStart <= Int.max - preferredMaxCueDurationMs
        ? pStart + preferredMaxCueDurationMs
        : Int.max
      let pEnd = min(rawEnd, maxDurationEnd)
      guard pEnd > pStart else { return .failure(.overlapPaginationExhausted) }
      cues.append(SubtitleCue(startMs: pStart, endMs: pEnd, lines: page.lines))
      cursor = pEnd
    }
    return .success(cues)
  }

  // MARK: - Line Wrapping & Grapheme Width

  private static func joinedSpeechText(_ units: [TimedUnit]) -> String {
    var out = ""
    for unit in units {
      if out.isEmpty || unit.attachedToPrevious {
        out += unit.text
      } else {
        out += " " + unit.text
      }
    }
    return out
  }

  private static func maxLineLimit(forSpeech speech: String) -> Int {
    var cjkCount = 0
    var nonWSCount = 0
    for ch in speech {
      if ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }) {
        continue
      }
      nonWSCount += 1
      if ch.unicodeScalars.contains(where: isCJK) { cjkCount += 1 }
    }
    guard nonWSCount > 0 else { return maxLineGraphemes }
    return cjkCount * 2 >= nonWSCount ? maxCJKLineGraphemes : maxLineGraphemes
  }

  /// Resolves one consistent speaker prefix per speaker ID (`speakerKey`) using each speaker's
  /// narrowest required caption line limit across their cues, so mixed-language speakers keep a
  /// uniform label while truncation or identical display names still disambiguate cleanly (#5044).
  private struct SpeakerPrefixTable {
    private var prefixesBySpeakerKey: [String: String]

    func prefix(forSpeakerKey speakerKey: String?, fallbackName: String?, lineLimit: Int) -> String? {
      guard let raw = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
      else {
        return nil
      }
      if let speakerKey, let mapped = prefixesBySpeakerKey[speakerKey] {
        return mapped
      }
      return compactSpeakerPrefix(raw, lineLimit: lineLimit)
    }

    static func build(from units: [TimedUnit]) -> SpeakerPrefixTable {
      var cjkSpeakers: Set<String> = []
      for unit in units {
        if unit.text.unicodeScalars.contains(where: isCJK)
          || (unit.speakerName?.unicodeScalars.contains(where: isCJK) == true)
        {
          cjkSpeakers.insert(unit.speakerKey)
        }
      }

      var seenKeys: Set<String> = []
      var orderedEntries: [(key: String, name: String, maxNameChars: Int)] = []
      for unit in units {
        guard let raw = unit.speakerName?.trimmingCharacters(in: .whitespacesAndNewlines),
          !raw.isEmpty, seenKeys.insert(unit.speakerKey).inserted
        else { continue }
        let limit = cjkSpeakers.contains(unit.speakerKey) ? maxCJKLineGraphemes : maxLineGraphemes
        let maxPrefixChars = max(6, min(limit - 10, (limit * 3) / 5))
        let maxNameChars = max(3, maxPrefixChars - 2)
        orderedEntries.append((key: unit.speakerKey, name: raw, maxNameChars: maxNameChars))
      }
      guard !orderedEntries.isEmpty else {
        return SpeakerPrefixTable(prefixesBySpeakerKey: [:])
      }

      var resolved = orderedEntries.map {
        compactSpeakerName($0.name, maxNameChars: $0.maxNameChars)
      }

      var byShort: [String: [Int]] = [:]
      var shortKeysInOrder: [String] = []
      for (idx, short) in resolved.enumerated() {
        if byShort[short] == nil {
          shortKeysInOrder.append(short)
        }
        byShort[short, default: []].append(idx)
      }
      var usedResolved = Set(byShort.filter { $0.value.count == 1 }.keys)

      for short in shortKeysInOrder {
        guard let indices = byShort[short], indices.count > 1 else { continue }
        let groupMaxNameChars = indices.map { orderedEntries[$0].maxNameChars }.min() ?? 3
        var assigned: [String]?

        // 1. Try last-word initial when every colliding name is distinct and has a final word initial.
        if groupMaxNameChars >= 5 {
          let distinctNames = Set(indices.map { orderedEntries[$0].name }).count == indices.count
          let initials =
            distinctNames
            ? indices.map { idx -> String? in
              let parts = orderedEntries[idx].name.split(whereSeparator: \.isWhitespace)
              guard parts.count >= 2, let initial = parts.last?.first else { return nil }
              return String(initial)
            }
            : []
          if distinctNames && initials.allSatisfy({ $0 != nil }) {
            let candidates = zip(indices, initials).map { idx, initial in
              "\(trimmedHead(orderedEntries[idx].name, maxLen: groupMaxNameChars - 3))… \(initial!)"
            }
            if Set(candidates).count == candidates.count,
              candidates.allSatisfy({ !usedResolved.contains($0) })
            {
              assigned = candidates
            }
          }
        }

        // 2. Try shortest distinct trailing suffix across colliding entries with distinct full names.
        if assigned == nil, groupMaxNameChars >= 5,
          Set(indices.map { orderedEntries[$0].name }).count == indices.count
        {
          for k in 1...max(1, groupMaxNameChars - 4) {
            let candidates = indices.map { idx -> String in
              let graphemes = Array(orderedEntries[idx].name)
              let tail = String(graphemes.suffix(k))
              let head = trimmedHead(
                orderedEntries[idx].name, maxLen: groupMaxNameChars - 1 - tail.count)
              return "\(head)…\(tail)"
            }
            if Set(candidates).count == candidates.count,
              candidates.allSatisfy({ $0.count <= groupMaxNameChars && !usedResolved.contains($0) })
            {
              assigned = candidates
              break
            }
          }
        }

        // 3. Fallback to stable 1-based ordinal suffix in first-appearance order.
        if assigned == nil {
          var ordinals: [String] = []
          ordinals.reserveCapacity(indices.count)
          for (pos, idx) in indices.enumerated() {
            let raw = orderedEntries[idx].name
            let entryMax = orderedEntries[idx].maxNameChars
            var num = pos + 1
            while true {
              let digits = String(num)
              let withSpace = entryMax >= digits.count + 4
              let suffix = withSpace ? " \(digits)" : digits
              let candidate: String
              if raw.count + suffix.count <= entryMax {
                candidate = "\(raw)\(suffix)"
              } else {
                let head = trimmedHead(raw, maxLen: max(1, entryMax - 1 - suffix.count))
                candidate = "\(head)…\(suffix)"
              }
              if candidate.count <= entryMax,
                !usedResolved.contains(candidate) && !ordinals.contains(candidate)
              {
                ordinals.append(candidate)
                break
              }
              num += 1
            }
          }
          assigned = ordinals
        }

        if let assigned {
          for (idx, value) in zip(indices, assigned) {
            resolved[idx] = value
            usedResolved.insert(value)
          }
        }
      }

      var mapped: [String: String] = [:]
      for (idx, entry) in orderedEntries.enumerated() {
        mapped[entry.key] = "\(resolved[idx]): "
      }
      return SpeakerPrefixTable(prefixesBySpeakerKey: mapped)
    }
  }

  private static func trimmedHead(_ raw: String, maxLen: Int) -> String {
    let graphemes = Array(raw)
    let len = max(1, maxLen)
    let trimmed = String(graphemes.prefix(len)).trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? String(graphemes.prefix(len)) : trimmed
  }

  private static func compactSpeakerName(_ raw: String, maxNameChars: Int) -> String {
    let graphemes = Array(raw)
    guard graphemes.count > maxNameChars else { return raw }

    // Preserve trailing speaker number (e.g. "Speaker 1" / "Speaker 2" -> "Speak… 1" / "Speak… 2").
    var digitCount = 0
    for ch in graphemes.reversed() {
      if ch.isASCII && ch.isWholeNumber {
        digitCount += 1
      } else {
        break
      }
    }
    if digitCount >= 1 && digitCount <= max(1, maxNameChars - 3) {
      let digits = String(graphemes.suffix(digitCount))
      let beforeDigits = graphemes[..<(graphemes.count - digitCount)]
      let hasWhitespaceBeforeDigits =
        beforeDigits.last?.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) })
        == true
      let useSpace = hasWhitespaceBeforeDigits && maxNameChars >= digitCount + 4
      let head = trimmedHead(raw, maxLen: maxNameChars - (useSpace ? 2 : 1) - digitCount)
      return useSpace ? "\(head)… \(digits)" : "\(head)…\(digits)"
    }

    // Preserve short trailing identifier token (e.g. "Guest A" / "Guest B" -> "Gues… A" / "Gues… B").
    if let lastSpace = graphemes.lastIndex(where: { ch in
      ch.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) })
    }) {
      let token = graphemes[graphemes.index(after: lastSpace)...]
      if !token.isEmpty && token.count <= 2 && maxNameChars >= token.count + 4 {
        let head = trimmedHead(raw, maxLen: maxNameChars - 2 - token.count)
        return "\(head)… \(String(token))"
      }
    }

    return "\(trimmedHead(raw, maxLen: maxNameChars - 1))…"
  }

  /// Truncates overly long speaker names with `"…"` so `"\(name): "` always leaves room for
  /// speech on line 1 instead of filling two lines with only the speaker label (#5044).
  private static func compactSpeakerPrefix(_ name: String?, lineLimit: Int) -> String? {
    guard let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
      return nil
    }
    let maxPrefixChars = max(6, min(lineLimit - 10, (lineLimit * 3) / 5))
    let maxNameChars = max(3, maxPrefixChars - 2)
    return "\(compactSpeakerName(raw, maxNameChars: maxNameChars)): "
  }

  private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    let v = scalar.value
    return (0x4E00...0x9FFF).contains(v)
      || (0x3400...0x4DBF).contains(v)
      || (0x3040...0x309F).contains(v)
      || (0x30A0...0x30FF).contains(v)
      || (0xAC00...0xD7AF).contains(v)
      || (0xF900...0xFAFF).contains(v)
      || (0x20000...0x2FA1F).contains(v)
  }

  private static let noLineStartPunctuation: Set<Character> = [
    "。", "？", "！", "、", "，", "；", "：", ".", ",", "?", "!", ";", ":",
    "”", "’", "）", "】", "》", "」", "』", ")", "]", "}",
  ]

  private static func isSpaceFreeScriptCharacter(_ ch: Character) -> Bool {
    ch.unicodeScalars.contains { scalar in
      if isCJK(scalar) { return true }
      let v = scalar.value
      return (0x0E00...0x0EFF).contains(v)
        || (0x1000...0x109F).contains(v)
        || (0x1780...0x17FF).contains(v)
    }
  }

  /// Attempts to fit `prefix + speech` into at most 2 lines within the CJK-aware grapheme limit.
  private static func wrapLines(
    _ speech: String, prefix: String?, allowCharacterBreak: Bool = true,
    allowSpaceFreeBreak: Bool = true, lineLimitOverride: Int? = nil
  ) -> [String]? {
    let limit = lineLimitOverride ?? maxLineLimit(forSpeech: speech)
    let full = (prefix ?? "") + speech
    let graphemes = Array(full)
    if graphemes.count <= limit { return [full] }

    let prefixLen = prefix?.count ?? 0
    // Only split inside a non-whitespace Latin token when the single token itself cannot fit on a line.
    let singleUnbrokenWord = !speech.contains(" ")
    let canCharBreak = allowCharacterBreak && singleUnbrokenWord
    let minIndex = prefixLen < limit ? max(1, prefixLen + 1) : 1
    guard
      let split = bestTwoLineSplit(
        graphemes: graphemes, limit: limit, minIndex: minIndex, allowCharacterBreak: canCharBreak,
        allowSpaceFreeBreak: allowSpaceFreeBreak)
    else { return nil }
    let l1 = String(graphemes[..<split.leftEnd]).trimmingCharacters(in: .whitespaces)
    let l2 = String(graphemes[split.rightStart...]).trimmingCharacters(in: .whitespaces)
    guard !l1.isEmpty, !l2.isEmpty, l1.count <= limit, l2.count <= limit else { return nil }
    return [l1, l2]
  }

  /// Wraps `speech` into cue pages of at most `maxLinesPerPage` lines, keeping `prefix` paired
  /// with at least one speech token/character on line 0 of every attributed page (#5044).
  private static func wrapIntoAttributedPages(
    _ speech: String, prefix: String?, maxLinesPerPage: Int,
    lineLimitOverride: Int? = nil
  ) -> [[String]] {
    let trimmed = speech.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty, maxLinesPerPage > 0 else { return [] }
    let limit = lineLimitOverride ?? maxLineLimit(forSpeech: trimmed)
    let activePrefix = prefix.flatMap { $0.isEmpty ? nil : $0 }

    if maxLinesPerPage == maxLinesPerCue,
      let singlePage = wrapLines(trimmed, prefix: activePrefix, lineLimitOverride: limit)
    {
      return [singlePage]
    }

    guard let activePrefix else {
      let allLines = wrapUnattributedGraphemes(Array(trimmed), limit: limit)
      guard !allLines.isEmpty else { return [] }
      var pages: [[String]] = []
      var idx = 0
      while idx < allLines.count {
        let end = min(allLines.count, idx + maxLinesPerPage)
        pages.append(Array(allLines[idx..<end]))
        idx = end
      }
      return pages
    }

    let prefixLen = activePrefix.count
    let line0SpeechBudget = max(1, limit - prefixLen)
    var remaining = Array(trimmed)
    var pages: [[String]] = []

    while !remaining.isEmpty {
      let (line0Speech, afterLine0) = sliceGraphemesForLine(
        remaining, budget: line0SpeechBudget)
      var pageLines = [activePrefix + line0Speech]
      remaining = afterLine0
      while pageLines.count < maxLinesPerPage && !remaining.isEmpty {
        let (nextLine, afterNext) = sliceGraphemesForLine(remaining, budget: limit)
        if !nextLine.isEmpty {
          pageLines.append(nextLine)
        }
        remaining = afterNext
      }
      pages.append(pageLines)
    }
    return pages
  }

  private static func wrapUnattributedGraphemes(
    _ graphemes: [Character], limit: Int
  ) -> [String] {
    var remaining = graphemes
    var lines: [String] = []
    while !remaining.isEmpty {
      let (line, rest) = sliceGraphemesForLine(remaining, budget: limit)
      if !line.isEmpty {
        lines.append(line)
      }
      remaining = rest
    }
    return lines
  }

  private static func sliceGraphemesForLine(
    _ graphemes: [Character], budget: Int
  ) -> (line: String, remaining: [Character]) {
    let safeBudget = max(1, budget)
    if graphemes.count <= safeBudget {
      return (String(graphemes).trimmingCharacters(in: .whitespaces), [])
    }
    var cut = safeBudget
    for idx in stride(from: safeBudget, to: 0, by: -1) {
      if graphemes[idx] == " " || graphemes[idx - 1] == " " {
        cut = idx
        break
      }
    }
    var trimmedCut = cut
    while trimmedCut > 0 && graphemes[trimmedCut - 1] == " " {
      trimmedCut -= 1
    }
    if trimmedCut == 0 {
      trimmedCut = min(safeBudget, graphemes.count)
    }
    let line = String(graphemes[..<trimmedCut]).trimmingCharacters(in: .whitespaces)
    let rest = Array(graphemes[trimmedCut...].drop(while: { $0 == " " }))
    return (line, rest)
  }

  private static func bestTwoLineSplit(
    graphemes: [Character], limit: Int, minIndex: Int, allowCharacterBreak: Bool,
    allowSpaceFreeBreak: Bool = true
  ) -> (leftEnd: Int, rightStart: Int)? {
    let total = graphemes.count
    let lo = max(minIndex, total - limit)
    let hi = min(limit, total - 1)
    guard lo <= hi else { return nil }

    let midpoint = total / 2
    var bestScore = Int.max
    var best: (Int, Int)?

    // Space splits first; fall back to space-free script or character split only when allowed.
    for idx in lo...hi where graphemes[idx] == " " || graphemes[idx - 1] == " " {
      let leftEnd = graphemes[idx - 1] == " " ? idx - 1 : idx
      let rightStart = graphemes[idx] == " " ? idx + 1 : idx
      guard leftEnd <= limit, (total - rightStart) <= limit else { continue }
      let prevCh = leftEnd > 0 ? graphemes[leftEnd - 1] : " "
      var penalty = abs(leftEnd - midpoint)
      if ".?!…。？！".contains(prevCh) {
        penalty -= 100
      } else if ",;:、，；".contains(prevCh) {
        penalty -= 40
      }
      if penalty < bestScore {
        bestScore = penalty
        best = (leftEnd, rightStart)
      }
    }
    if let best { return best }

    if allowSpaceFreeBreak {
      var bestScriptScore = Int.max
      var bestScriptIdx: Int?
      for idx in lo...hi {
        let prevCh = graphemes[idx - 1]
        let nextCh = graphemes[idx]
        guard prevCh != " ", nextCh != " ",
          isSpaceFreeScriptCharacter(prevCh) || isSpaceFreeScriptCharacter(nextCh)
        else { continue }
        var penalty = abs(idx - midpoint)
        if noLineStartPunctuation.contains(nextCh) {
          penalty += 500
        }
        if ".?!…。？！".contains(prevCh) {
          penalty -= 100
        } else if ",;:、，；".contains(prevCh) {
          penalty -= 40
        }
        if penalty < bestScriptScore {
          bestScriptScore = penalty
          bestScriptIdx = idx
        }
      }
      if let bestScriptIdx {
        return (bestScriptIdx, bestScriptIdx)
      }
    }

    guard allowCharacterBreak else { return nil }
    let balanced = min(hi, max(lo, midpoint))
    return (balanced, balanced)
  }

  // MARK: - Container Serialization

  private static func serialize(cues: [SubtitleCue], format: SubtitleFormat) -> String {
    var blocks: [String] = []
    blocks.reserveCapacity(cues.count)
    for (idx, cue) in cues.enumerated() {
      let number = "\(idx + 1)"
      let startStr = formatTimestamp(cue.startMs, format: format)
      let endStr = formatTimestamp(cue.endMs, format: format)
      let timing = "\(startStr) --> \(endStr)"
      let escapedLines = cue.lines.map { line -> String in
        let safe = sanitizePayloadLine(line)
        return format == .vtt ? escapeWebVTT(safe) : escapeSRT(safe)
      }
      let payload = escapedLines.joined(separator: "\n")
      blocks.append("\(number)\n\(timing)\n\(payload)")
    }
    let body = blocks.joined(separator: "\n\n") + "\n"
    switch format {
    case .srt: return body
    case .vtt: return "WEBVTT\n\n" + body
    }
  }

  private static func formatTimestamp(_ ms: Int, format: SubtitleFormat) -> String {
    let clamped = max(0, ms)
    let millis = clamped % 1000
    let totalSeconds = clamped / 1000
    let secs = totalSeconds % 60
    let mins = (totalSeconds / 60) % 60
    let hours = totalSeconds / 3600
    let sep = format == .srt ? "," : "."
    return String(format: "%02d:%02d:%02d%@%03d", hours, mins, secs, sep, millis)
  }

  private static func sanitizePayloadLine(_ line: String) -> String {
    line
      .replacingOccurrences(of: "\r\n", with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
  }

  private static func escapeWebVTT(_ text: String) -> String {
    text
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
  }

  private static func escapeSRT(_ text: String) -> String {
    // Break cue timing separators and HTML/ASS tag prefixes (`<i`, `{ \i1`) with an invisible
    // separator/zero-width space so readers never treat spoken text as container directives.
    text
      .replacingOccurrences(of: "-->", with: "- ->")
      .replacingOccurrences(of: "<", with: "<\u{200B}")
      .replacingOccurrences(of: "{", with: "{\u{200B}")
  }
}
