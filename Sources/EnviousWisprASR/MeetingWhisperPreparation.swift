import Darwin
import EnviousWisprAudio
import EnviousWisprCore
import Foundation
import os

/// Groups the detected speech of one meeting run for decoding (#4254 plan §17, r5.1).
///
/// Speech is never joined: Whisper drops a spoken repetition when joined speech brings the same
/// words close together (plan §17, Q-b round 2). Each group is one CONTIGUOUS slice of the
/// original run, from its first speech span's start to its last span's end, with the silences
/// inside it kept as recorded, so detection never brings speech closer together than the
/// speaker did. A silence of `gap` or more between spans starts a new group; only those
/// silences are left out. Each group is decoded on its own.
///
/// The run's edges follow the same rule (plan §19, c4.1): a first group starting less than
/// `gap` after the run start begins at sample 0, and a last group ending less than `gap` before
/// the run end ends at the run end. A run whose outer silences are both under the gap is
/// decoded from its own boundaries, as without detection, so trimming a short edge never
/// changes what Whisper hears; only silences of `gap` or more are left out.
///
/// #5414: Cohere's meeting decode uses the same groups (`decodeGroups`).
enum MeetingWhisperPreparation {
  static let sampleRate = 16_000

  /// The provisional grouping gap (plan §17: 8 s, pending validation).
  static let groupGapSamples = 8 * sampleRate

  /// The groups of `spans` within a run of `count` samples, in order and apart. Spans are
  /// clamped to the run; empty ones are dropped. Empty when no speech remains (confirmed
  /// silence). An outer edge closer than `gap` to the nearest group joins that group.
  static func groups(spans: [Range<Int>], count: Int, gap: Int = groupGapSamples) -> [Range<Int>] {
    let bounds = 0..<count
    let kept = spans.map { $0.clamped(to: bounds) }.filter { !$0.isEmpty }
      .sorted { $0.lowerBound < $1.lowerBound }
    var groups: [Range<Int>] = []
    for span in kept {
      if let last = groups.last, span.lowerBound - last.upperBound < gap {
        groups[groups.count - 1] = last.lowerBound..<max(last.upperBound, span.upperBound)
      } else {
        groups.append(span)
      }
    }
    // Plan §19 (c4.1): compared with the padded spans, strictly under the gap only.
    if let first = groups.first, first.lowerBound < gap {
      groups[0] = 0..<first.upperBound
    }
    if let last = groups.last, count - last.upperBound < gap {
      groups[groups.count - 1] = last.lowerBound..<count
    }
    return groups
  }
}

/// The detector a meeting decode uses: speech ranges (padded, merged) of the whole input.
/// Throws `CancellationError` when cancelled and any other error when detection cannot run.
package typealias MeetingSpeechSpans = @Sendable ([Float]) async throws -> [Range<Int>]

/// `CLOCK_UPTIME_RAW` in nanoseconds: the one clock the meeting detection lines and the
/// runtime checkpoint's witnesses use (the harness reads the same clock id).
package func meetingDetectionUptimeNanos() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

#if DEBUG
  /// #4254 runtime checkpoint (DEBUG only): the meeting speech detections running now, by
  /// token. A set, so concurrent detections are all visible. Each change and each read takes
  /// its `CLOCK_UPTIME_RAW` reading under the same lock; nothing logs or waits under it.
  package enum MeetingSpeechDetectionActivity {
    private static let active = OSAllocatedUnfairLock(initialState: Set<UInt32>())

    /// Adds `token`; the clock reading at the change.
    @discardableResult
    package static func begin(_ token: UInt32) -> UInt64 {
      active.withLock { tokens in
        tokens.insert(token)
        return meetingDetectionUptimeNanos()
      }
    }

    /// Removes `token`; the clock reading at the change.
    @discardableResult
    package static func end(_ token: UInt32) -> UInt64 {
      active.withLock { tokens in
        tokens.remove(token)
        return meetingDetectionUptimeNanos()
      }
    }

    /// The active tokens, sorted, and the clock reading taken with them.
    package static func snapshot() -> (tokens: [UInt32], uptimeNs: UInt64) {
      active.withLock { tokens in (tokens.sorted(), meetingDetectionUptimeNanos()) }
    }
  }
#endif

extension MeetingWhisperPreparation {
  /// The app's pinned bundled model, a fresh detector per call (plan §16.8).
  static let bundled: MeetingSpeechSpans = { try await MeetingSpeechDetector.spans(in: $0) }

  /// The pinned model's name, logged with each decode's outcome.
  static let detectorVersion = MeetingSpeechDetector.modelVersion
}

/// How one engine's meeting decode names its detection lines in the log. The runtime checks read
/// Whisper's (`Tests/RuntimeUAT/meeting_vad_checkpoint_uat.py`).
struct MeetingDetectionLog: Sendable {
  let prefix: String
  let category: String

  static let whisper = MeetingDetectionLog(
    prefix: "whisper_meeting_vad", category: "TranscribeCppWhisper")
  static let cohere = MeetingDetectionLog(
    prefix: "cohere_meeting_vad", category: "TranscribeCppCohere")
}

extension MeetingWhisperPreparation {
  /// What one group's decode wrote: its text, and the segment times bound to that text, already
  /// on the run's timeline.
  typealias GroupText = (text: String, segments: [ASRSegmentTiming])

  /// A whole run's text with its segments, and how the run was prepared.
  struct GroupedText {
    var text = ""
    var segments: [ASRSegmentTiming] = []
    let preparation: MeetingSpeechPreparation
  }

  /// Detects the speech of one meeting run, groups it, decodes each group on its own and in
  /// order, and joins the texts with a space (#4254 plan §17; shared by every grouped engine
  /// since #5414).
  ///
  /// No speech: an empty result and no `decode` call. A detector that cannot run gives one group
  /// over the whole run, marked unavailable; its cancellation is cancellation. Before each
  /// `decode`, admission is checked (`MeetingEngineYield` when lost) and then cancellation.
  /// Whatever `decode` throws ends the run: nothing partial is returned.
  static func decodeGroups(
    samples: [Float], route: String, log: MeetingDetectionLog, detectSpeech: MeetingSpeechSpans,
    isAdmitted: @Sendable () async -> Bool,
    decode: (_ group: Range<Int>) async throws -> GroupText
  ) async throws -> GroupedText {
    try Task.checkCancellation()
    // Pairs this decode's detection start with its outcome line (counts only). Clock readings
    // are taken at the events themselves, never when the logger writes.
    let token = UInt32.random(in: 1...UInt32.max)
    #if DEBUG
      let startedNs = MeetingSpeechDetectionActivity.begin(token)
    #else
      let startedNs = meetingDetectionUptimeNanos()
    #endif
    await AppLogger.shared.log(
      "\(log.prefix)_start token=\(token) route=\(route) run_samples=\(samples.count) uptime_raw_ns=\(startedNs)",
      level: .info, category: log.category)
    let detected: Result<[Range<Int>], any Error>
    do {
      detected = .success(try await detectSpeech(samples))
    } catch {
      detected = .failure(error)
    }
    // Detection is over on every path before anything else runs.
    #if DEBUG
      let endedNs = MeetingSpeechDetectionActivity.end(token)
    #else
      let endedNs = meetingDetectionUptimeNanos()
    #endif
    let groups: [Range<Int>]
    let outcome: String
    var result: GroupedText
    switch detected {
    case .success(let spans):
      groups = self.groups(spans: spans, count: samples.count)
      outcome = groups.isEmpty ? "vad_skipped_all" : "vad_ok"
      result = GroupedText(preparation: groups.isEmpty ? .confirmedSilence : .protectedSpeech)
    case .failure(let error):
      if error is CancellationError || Task.isCancelled { throw CancellationError() }
      groups = [0..<samples.count]
      outcome = "vad_unavailable"
      result = GroupedText(preparation: .detectionUnavailable)
    }
    // Detection took time: the pass may have been cancelled meanwhile, even with no speech.
    try Task.checkCancellation()
    // One counts-only line per meeting decode: no audio and no text.
    let speech = groups.reduce(0) { $0 + $1.count }
    await AppLogger.shared.log(
      "\(log.prefix) outcome=\(outcome) token=\(token) route=\(route) detector=\(detectorVersion) run_samples=\(samples.count) group_samples=\(speech) groups=\(groups.count) uptime_raw_ns=\(endedNs)",
      level: .info, category: log.category)

    for group in groups {
      // The pass or this route's admission may have ended since the last native call.
      guard await isAdmitted() else { throw MeetingEngineYield() }
      try Task.checkCancellation()
      let part = try await decode(group)
      guard !part.text.isEmpty else { continue }
      if !result.text.isEmpty { result.text += " " }
      let shift = result.text.utf16.count
      result.text += part.text
      result.segments += part.segments.map {
        ASRSegmentTiming(
          range: ($0.range.lowerBound + shift)..<($0.range.upperBound + shift),
          startMs: $0.startMs, endMs: $0.endMs)
      }
    }
    return result
  }
}
