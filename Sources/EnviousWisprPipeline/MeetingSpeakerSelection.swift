import EnviousWisprAudio
import EnviousWisprCore
import Foundation

/// #4424: an empirical acoustic route, never an identity/name score or forced headcount.
package enum MeetingSpeakerSelection {
  package struct ProbeRequest: Sendable {
    package let audio: MeetingTrackAudio
    package let preset: MeetingNeuralSpeakerPreset
    package let remainingBudgetSeconds: Double
    package let canContinue: MeetingNeuralSpeakerAnalyzer.Admission
  }

  package typealias Probe = @Sendable (ProbeRequest) async -> MeetingSpeakerAnalysis?

  package enum Reason: String, Sendable {
    case legacyOnly, modelsUnavailable, legacyFailed, capacity, budgetExhausted
    case priorityChanged, probeFailed, disagreement, saturated, selected
  }

  package struct Decision: Sendable {
    package let analysis: MeetingSpeakerAnalysis
    package let reason: Reason
  }

  package struct Observation: Sendable {
    package let reason: Reason
    package let legacyCount: Int
    package let offlineCount: Int?
    package let lowCount: Int?
    package let elapsedSeconds: Double
    /// Voices the comparison counted (`countedVoices`); nil when that analysis gave no result.
    package let offlineCounted: Int?
    package let lowCounted: Int?
  }

  package static func eligible(
    track: MeetingTrackKind, evidence: MeetingCallSpeakerEvidence
  ) -> Bool {
    guard track == .callSound, let log = evidence.log else { return false }
    return log.segments.contains { MeetingSpeakerNamer.segmentRefusal($0, rules: log.rules) == nil }
  }

  package static func count(_ analysis: MeetingSpeakerAnalysis) -> Int {
    Set(analysis.segments.map(\.speakerId)).count
  }

  /// #4945: speech a neural voice needs in the whole meeting before it counts in the comparison.
  /// Real case: 0.21 s in 650 s made `choose` drop the right grouping. Segments are kept; only
  /// the count ignores them.
  package static let minimumVoiceMs = 2_000

  /// Neural voices with at least `minimumVoiceMs` of speech.
  package static func countedVoices(_ analysis: MeetingSpeakerAnalysis) -> Int {
    var ms: [String: Int] = [:]
    for segment in analysis.segments { ms[segment.speakerId, default: 0] += segment.endMs - segment.startMs }
    return ms.values.count { $0 >= minimumVoiceMs }
  }

  package static func succeeded(_ analysis: MeetingSpeakerAnalysis) -> Bool {
    switch analysis.outcome {
    case .single, .labeled: true
    case .noSpeech, .failed, .timedOut: false
    }
  }

  package static func choose(
    legacy: MeetingSpeakerAnalysis, offline: MeetingSpeakerAnalysis?, low: MeetingSpeakerAnalysis?
  ) -> Decision {
    func keep(_ reason: Reason) -> Decision { Decision(analysis: legacy, reason: reason) }
    guard succeeded(legacy) else { return keep(.legacyFailed) }
    guard count(legacy) <= 8 else { return keep(.capacity) }
    guard let offline, let low, succeeded(offline), succeeded(low) else { return keep(.probeFailed) }
    let offlineRaw = count(offline)
    let lowRaw = count(low)
    guard offlineRaw > 0, lowRaw > 0 else { return keep(.probeFailed) }
    let preferred = countedVoices(offline)
    let verification = countedVoices(low)
    guard preferred < 8, verification < 8 else { return keep(.saturated) }
    // Offline found fewer voices than its check: it may have merged two (German control, #4424).
    // The raw-count clause keeps what #4424 selected; without it two measured recordings got worse.
    guard (offlineRaw < 8 && offlineRaw == lowRaw) || preferred >= verification else {
      return keep(.disagreement)
    }
    return Decision(analysis: offline, reason: .selected)
  }

  /// #5739: reassigns a single sub-`minimumVoiceMs` neural speaker ID to the sole dominant
  /// neural speaker when the blip is strictly bounded by that speaker on both sides, `legacy`
  /// and `low` agree on a single dominant voice across every flicker span, and usable pair
  /// evidence covers the span without conflicting talker votes or unreadable gaps.
  /// Preserves segment count, order, and timestamps verbatim; callers record raw probe counts
  /// before calling this so telemetry continues to reflect the emitted flicker.
  package static func suppressCorroboratedFlicker(
    decision: Decision,
    legacy: MeetingSpeakerAnalysis,
    low: MeetingSpeakerAnalysis,
    track: MeetingTrackKind,
    evidence: MeetingCallSpeakerEvidence
  ) -> MeetingSpeakerAnalysis {
    let selected = decision.analysis
    guard decision.reason == .selected,
      eligible(track: track, evidence: evidence),
      case .usable(let log) = evidence,
      succeeded(selected), succeeded(legacy), succeeded(low),
      !selected.segments.isEmpty,
      selected.segments.allSatisfy({ $0.endMs > $0.startMs })
    else { return selected }

    guard let (dominantID, flickerID) = uniqueFlickerPair(selected.segments),
      let legacyDominant = uniqueDominantSpeaker(legacy.segments),
      let lowDominant = uniqueDominantSpeaker(low.segments)
    else { return selected }

    let dominantSpans = selected.segments.filter { $0.speakerId == dominantID }
    let flickerSpans = selected.segments.filter { $0.speakerId == flickerID }
    let sharedNames = sharedRosterNames(in: log)

    for blip in flickerSpans {
      let hasBefore = dominantSpans.contains { $0.endMs <= blip.startMs }
      let hasAfter = dominantSpans.contains { $0.startMs >= blip.endMs }
      let overlapsDominant = dominantSpans.contains { overlaps($0, blip) }
      guard hasBefore, hasAfter, !overlapsDominant else { return selected }
      guard corroborates(legacy.segments, dominantID: legacyDominant, over: blip),
        corroborates(low.segments, dominantID: lowDominant, over: blip),
        pairEvidenceCorroborates(blip, in: log, sharedNames: sharedNames)
      else { return selected }
    }

    let rewritten = selected.segments.map { segment -> SpeakerSegment in
      guard segment.speakerId == flickerID else { return segment }
      return SpeakerSegment(
        speakerId: dominantID, startMs: segment.startMs, endMs: segment.endMs,
        quality: segment.quality)
    }
    return MeetingSpeakerAnalysis(outcome: .single, segments: rewritten)
  }

  private static func speechDurations(_ segments: [SpeakerSegment]) -> [String: Int] {
    var totals: [String: Int] = [:]
    for segment in segments where segment.endMs > segment.startMs {
      totals[segment.speakerId, default: 0] += segment.endMs - segment.startMs
    }
    return totals
  }

  private static func uniqueFlickerPair(
    _ segments: [SpeakerSegment]
  ) -> (dominant: String, flicker: String)? {
    let totals = speechDurations(segments)
    let dominant = totals.filter { $0.value >= minimumVoiceMs }.keys
    guard dominant.count == 1, let dominantID = dominant.first else { return nil }
    let others = totals.filter { $0.key != dominantID }
    guard others.count == 1, let (flickerID, flickerMs) = others.first,
      flickerMs > 0, flickerMs < minimumVoiceMs
    else { return nil }
    return (dominantID, flickerID)
  }

  private static func uniqueDominantSpeaker(_ segments: [SpeakerSegment]) -> String? {
    let dominant = speechDurations(segments).filter { $0.value >= minimumVoiceMs }.keys
    return dominant.count == 1 ? dominant.first : nil
  }

  private static func overlaps(_ a: SpeakerSegment, _ b: SpeakerSegment) -> Bool {
    a.startMs < b.endMs && b.startMs < a.endMs
  }

  private static func corroborates(
    _ segments: [SpeakerSegment], dominantID: String, over blip: SpeakerSegment
  ) -> Bool {
    guard segments.allSatisfy({
      $0.speakerId == dominantID || $0.endMs <= $0.startMs || !overlaps($0, blip)
    }) else { return false }
    let dominant = segments
      .filter { $0.speakerId == dominantID && $0.endMs > $0.startMs }
      .sorted { ($0.startMs, $0.endMs) < ($1.startMs, $1.endMs) }
    var mergedStart: Int?
    var mergedEnd: Int?
    for seg in dominant {
      if let start = mergedStart, let end = mergedEnd, seg.startMs <= end {
        let nextEnd = max(end, seg.endMs)
        mergedEnd = nextEnd
        if start <= blip.startMs, nextEnd >= blip.endMs { return true }
      } else {
        mergedStart = seg.startMs
        mergedEnd = seg.endMs
        if seg.startMs <= blip.startMs, seg.endMs >= blip.endMs { return true }
      }
    }
    return false
  }

  private static func sharedRosterNames(in log: CallSpeakerLog) -> Set<String> {
    Set(log.segments.flatMap { segment -> [String] in
      var counts: [String: Int] = [:]
      for name in segment.roster.names { counts[name, default: 0] += 1 }
      return counts.filter { $0.value > 1 }.map(\.key)
    })
  }

  private static func pairEvidenceCorroborates(
    _ blip: SpeakerSegment, in log: CallSpeakerLog, sharedNames: Set<String>
  ) -> Bool {
    var covering: CallSpeakerSegment?
    for callSeg in log.segments {
      let segEnd = callSeg.endMs ?? Int.max
      guard callSeg.startMs < blip.endMs, segEnd > blip.startMs else { continue }
      guard MeetingSpeakerNamer.segmentRefusal(callSeg, rules: log.rules) == nil,
        callSeg.callers?.multiParty != true
      else { return false }
      if callSeg.startMs <= blip.startMs, blip.endMs <= segEnd {
        covering = callSeg
      }
    }
    guard let callSeg = covering, let pairs = callSeg.pairs else { return false }
    guard let pair = pairs.first(where: {
      $0.firstMs <= blip.startMs && blip.endMs <= $0.lastMs
        && $0.lastMs - $0.firstMs >= MeetingSpeakerNamer.minimumPairStretchMs
    }),
      let remote = MeetingSpeakerNamer.remote(in: pair, segmentSelf: callSeg.roster.selfNames),
      !sharedNames.contains(remote)
    else { return false }
    let selfNames = Set(log.segments.flatMap(\.roster.selfNames))
      .union(Set(pair.names).subtracting([remote]))
    let lagMs = callSeg.lag?.milliseconds ?? 0
    let callSegEnd = callSeg.endMs ?? Int.max
    for observation in callSeg.observations {
      let (aligned, overflow) = observation.observationMs.subtractingReportingOverflow(lagMs)
      guard !overflow, aligned >= callSeg.startMs, aligned < callSegEnd,
        aligned >= pair.firstMs, aligned < pair.lastMs
      else { continue }
      let others = observation.speaking.filter { !selfNames.contains($0) }
      if others.count > 1 || others.contains(where: { $0 != remote }) {
        return false
      }
    }
    return true
  }
}
