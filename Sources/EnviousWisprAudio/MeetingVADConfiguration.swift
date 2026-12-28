import EnviousWisprCore
import EnviousWisprTranscribeCpp
import Foundation

/// The one owner of the Silero VAD settings dictation ships (#4254): the speech thresholds and
/// the one way a detector is built. `SilenceDetector` (dictation) and `MeetingSpeechDetector`
/// (meeting Whisper) both read them here, so the two detectors cannot drift apart. The input
/// conditioning both apply is `VADInputHighPass`; the 1,600-sample expansion of a kept range is
/// a later, separate step (`AudioConstants.speechPaddingSamples`).
enum SpeechVADSettings {
  /// `0.5` is our shipped positive entry threshold. The #1784 audit found NO recorded
  /// measurement for it. It first appears in `fb6c254a` (2026-02-18), the commit that
  /// introduced `SilenceDetector`. Treat it as shipped-and-unvalidated, not established
  /// soft-phoneme tuning. Do not cite a rationale for it that this file (moved from
  /// `SilenceDetector`, #4254) does not contain.
  ///
  /// The exit threshold is DERIVED from it (`exitThreshold`), so this value moves both edges.
  /// The user-facing "sensitivity" control never reaches it: that feeds only the smoothed-EMA
  /// auto-stop path in `SilenceDetector`, via `fromSensitivity`.
  static let speechThreshold: Float = 0.5

  /// Speech ends only below this probability (Silero's hysteresis).
  static let exitThreshold: Float = max(speechThreshold - 0.15, 0.01)

  /// The detector over the model bundled in `bundle`. Both detectors build it here.
  static func streamingVad(in bundle: Bundle) throws -> any StreamingVad {
    try NativeStreamingVad(modelPath: BundledVADModelLoader.modelPath(in: bundle))
  }
}

/// The production `StreamingVad`: the native model, whose 32 ms frames are joined into one
/// probability for each 256 ms chunk.
final class NativeStreamingVad: StreamingVad {
  /// A chunk that does not give exactly one 4,096-sample step's frames.
  struct UnexpectedFrameCount: Error {
    let count: Int
  }

  private static let framesPerChunk = 8
  private let model: TranscribeCppSpeechModel

  init(modelPath: String) throws {
    model = try TranscribeCppSpeechModel(modelPath: modelPath)
  }

  func probability(_ chunk: [Float]) throws -> Float {
    let frames = try model.probabilities(chunk)
    guard frames.count == Self.framesPerChunk else {
      throw UnexpectedFrameCount(count: frames.count)
    }
    // The chance that at least one frame holds speech.
    return 1 - frames.reduce(Float(1)) { $0 * (1 - $1) }
  }

  func reset() {
    model.reset()
  }
}

/// Turns one speech probability per chunk into speech start and end boundaries: a port of
/// FluidAudio's `streamingStateMachine` (`VadManager+Streaming.swift`, revision 8e64f574), with
/// the settings dictation ships (#1780). Enter at `speechThreshold`, leave below
/// `exitThreshold`, end after `minSilence`.
///
/// No padding: a boundary sits exactly at the chunk where the probability crossed the
/// threshold. The 100 ms of context is NOT dropped, it is applied one layer down, at the trim
/// stage, by `SampleFilter.filter(padding:)` (default 1600 samples). Padding here too would add
/// a SECOND 100 ms expansion at each retained boundary. Not strictly a doubling: the filter
/// no-ops on empty segments (`guard !segments.isEmpty else { return allSamples }`), clamps at
/// buffer edges, and merges overlapping ranges, any of which absorbs part of it.
///
/// Why 0 and not 100 ms, and what that evidence does NOT cover. A review on 2026-05-04
/// raised the hypothetical that 0 clips soft leading phonemes; the same-day corpus run did not
/// show it. Of four English cases, three were wrong before the change and all four were correct
/// after (two of the three had lost a LEADING word, the edge this setting governs; the third
/// lost a trailing clause). Eight French cases kept their leading words; PT and PL spot-checks
/// were clean (#604 / PR #613; see that PR's per-phrase table, the primary source).
///
/// That corpus predates a REAL leading-loss case it never tested. #843 later found soft
/// vowel-initial words ("Actually", "Overall") sitting just before the first VAD segment and
/// being trimmed anyway, despite SampleFilter's 100 ms, mitigated downstream by the raw-capture
/// fallback documented in `CapturedAudioConditioner` (see its Step 2a). Whether segmentation
/// padding here would ALSO help that case was never measured.
///
/// So: do not flip this to 100 ms on the old hypothetical, which was tested and not shown. Do
/// not treat the question as closed either: a change here needs its own measurement against the
/// #843 case, and must account for the second 100 ms expansion it would add at each retained
/// boundary. Re-audited 2026-07-30 (#1784) with no change.
struct SpeechBoundaryTracker: Sendable {
  struct Event: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
      case speechStart
      case speechEnd
    }

    let kind: Kind
    let sampleIndex: Int
  }

  private var triggered = false
  /// The clock at the end of the first quiet chunk of a pause that may end the speech.
  private var tentativeEnd: Int?
  private var processedSamples = 0

  /// Takes the probability of the next `sampleCount` samples and returns the boundary it
  /// completes, if any. `minSilence` is the pause, in seconds, that ends speech.
  mutating func advance(probability: Float, sampleCount: Int, minSilence: TimeInterval) -> Event? {
    processedSamples += sampleCount
    if probability >= SpeechVADSettings.speechThreshold {
      tentativeEnd = nil
      guard !triggered else { return nil }
      triggered = true
      return Event(kind: .speechStart, sampleIndex: max(0, processedSamples - sampleCount))
    }
    guard probability < SpeechVADSettings.exitThreshold, triggered else { return nil }
    let silenceStart = tentativeEnd ?? processedSamples
    tentativeEnd = silenceStart
    guard processedSamples - silenceStart >= Int(minSilence * AudioConstants.sampleRate) else {
      return nil
    }
    triggered = false
    tentativeEnd = nil
    return Event(kind: .speechEnd, sampleIndex: max(0, silenceStart - sampleCount))
  }

  /// Moves the clock past samples that got no probability (a failed chunk), so later
  /// boundaries stay lined up with the recording.
  mutating func skip(sampleCount: Int) {
    processedSamples += sampleCount
  }
}
