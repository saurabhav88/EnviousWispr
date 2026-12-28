import Foundation

/// #2958. What the three record-start VAD boundaries (#1780) observed for ONE take,
/// carried on that take's `dictation.terminal` row instead of three PostHog rows of
/// their own. The Sentry breadcrumb twins are unchanged; only the PostHog side folds.
///
/// Every field is omit-when-nil on the wire: a boundary the take never reached has no
/// value, and `stageReached` says which boundary was the last one seen.
struct TakeStageSummary: Equatable {
  /// The furthest record-start boundary this take reported, in pipeline order.
  enum Stage: String, Comparable {
    case none
    case prepared
    case firstChunkStarted = "first_chunk_started"
    case firstChunkCompleted = "first_chunk_completed"

    private var order: Int {
      switch self {
      case .none: return 0
      case .prepared: return 1
      case .firstChunkStarted: return 2
      case .firstChunkCompleted: return 3
      }
    }

    static func < (lhs: Stage, rhs: Stage) -> Bool { lhs.order < rhs.order }
  }

  var stageReached: Stage = .none
  var backend: String?
  var inputRoute: String?
  var ready: Bool?
  var modelReused: Bool?
  var monitorToFirstChunkMs: Double?
  var firstChunkLatencyMs: Double?
  var firstChunkShouldStop: Bool?
  /// #1413: what the other-audio hold did for this take, written at its restore.
  var otherAudio: OtherAudioTerminalFacts?
  /// #3111: which instruction EG-1's named-language prompt family selected for this take
  /// (`named`, `english`, `unsure`, `conflict`, `untested`, `mixed`, `scanLimit`). Written once the prompt is
  /// PLANNED, before the model is asked, so it says what was chosen, never whether polish
  /// succeeded or what language was delivered. Absent for every other provider and family.
  var polishLanguageHint: String?
  /// #3105: what the learned-word check did for this take, written when the step ends.
  var learnedCheck: LearnedCheckTerminalFacts?
  /// #3438: the confirmed unfinished AI polish setup that skipped this take's polish
  /// (`PolishSetupProblemTag`), written when the polish result is classified. Absent unless
  /// confirmed: never a "none" or "unknown" value.
  var polishSetupProblem: String?
  /// #3988: the outside stop this take was the recovery take for, and what its polish did.
  var outsideStopRecovery: OutsideStopRecoveryTerminalFacts?
  /// #4841: the highest silent-mic notice level the pill accepted for this take
  /// (`calm` or `strong`), or nil when none showed.
  var silentMicNotice: String?
  /// #4841: true once a displayed silent-mic notice was cleared because sound
  /// returned. Never set by a stop, cancel, competing notice or stale clear.
  var silentMicCleared: Bool?
  /// #5606: the exact zeros this take ended in, or nil when it did not end in 1 s of them.
  var finalSilence: FinalSilenceTerminalFacts?
  /// #5416: Fast Bluetooth Mode, or nil while no capable headset is connected.
  var fastBluetooth: FastBluetoothTerminalFacts?
  /// #5622: true when the take recorded while the model the app had freed loaded beside it.
  var reloadedDuringCapture: Bool?
  /// #5646: `normal`, `warning` or `critical`, sampled once as a live take entered the bundled
  /// polish work. Absent when that stage was not reached or the level was unreadable.
  var memoryPressure: String?

  /// The terminal-row projection. Keys are prefixed `vad_` beside the #2184 conditioning
  /// fields that already live on the same row; `vad_stage_reached` is always present when
  /// a summary exists, the rest omit when the boundary was never reached.
  var terminalProperties: [String: Any] {
    var out: [String: Any] = ["vad_stage_reached": stageReached.rawValue]
    if let backend { out["vad_backend"] = backend }
    if let inputRoute { out["vad_input_route"] = inputRoute }
    if let ready { out["vad_ready"] = ready }
    if let modelReused { out["vad_model_reused"] = modelReused }
    if let monitorToFirstChunkMs { out["vad_monitor_to_first_chunk_ms"] = monitorToFirstChunkMs }
    if let firstChunkLatencyMs { out["vad_first_chunk_latency_ms"] = firstChunkLatencyMs }
    if let firstChunkShouldStop { out["vad_first_chunk_should_stop"] = firstChunkShouldStop }
    if let otherAudio { out.merge(otherAudio.terminalProperties) { current, _ in current } }
    if let polishLanguageHint { out["polish_language_hint"] = polishLanguageHint }
    if let learnedCheck { out.merge(learnedCheck.terminalProperties) { current, _ in current } }
    if let polishSetupProblem { out["polish_setup_problem"] = polishSetupProblem }
    if let outsideStopRecovery {
      out.merge(outsideStopRecovery.terminalProperties) { current, _ in current }
    }
    if let fastBluetooth { out.merge(fastBluetooth.terminalProperties) { current, _ in current } }
    if reloadedDuringCapture == true { out["reloaded_during_capture"] = true }
    if let memoryPressure { out["memory_pressure"] = memoryPressure }
    // #4841: present whenever a summary exists, so `none` reads as "the take ran and
    // no notice showed", distinct from a take with no summary at all.
    out["silent_mic_notice"] = silentMicNotice ?? "none"
    out["silent_mic_cleared"] = silentMicCleared ?? false
    if let finalSilence {
      out["silent_mic_start_ms"] = finalSilence.startMs
      out["silent_mic_length_ms"] = finalSilence.lengthMs
    }
    return out
  }
}

/// #5606. The final run of exact zeros in one recording. One value, so a row never carries one
/// number without the other. `startMs` 0 means that the take had no live sound at all.
struct FinalSilenceTerminalFacts: Equatable {
  var startMs: Int
  var lengthMs: Int
}

/// #3988. The local polish engine's outside stop that this take was the FIRST live take to
/// meet, carried on its `dictation.terminal` row. Joined to `eg1.child_process_failed` by
/// install (`distinct_id`), launch (`process_launch_id`), engine and the stopped child's
/// generation; a generation alone repeats across launches. Closed values and counts only.
struct OutsideStopRecoveryTerminalFacts: Equatable {
  var engine: String
  var generation: Int
  /// `normal`, `warning`, `critical` or `unknown`: the one sample taken for that stop.
  var memoryPressure: String
  /// `PolishTakeResult`: `polished` when the restarted engine polished this take.
  var polishResult: String

  var terminalProperties: [String: Any] {
    [
      "outside_stop_engine": engine, "outside_stop_generation": generation,
      "outside_stop_memory_pressure": memoryPressure, "outside_stop_polish_result": polishResult,
    ]
  }
}

/// #5416. Fast Bluetooth Mode for one dictation. Closed words, a count and a product code
/// that each unit of a model shares. Never a device name, UID or address.
public struct FastBluetoothTerminalFacts: Equatable, Sendable {
  /// `connected`, `blocked` or `ready`: what macOS answered for the headset.
  public var support: String
  /// The selected microphone is a headset that the person switched on.
  public var on: Bool
  /// The silent connection was ready at the press.
  public var ready: Bool
  /// Accepted sound mode changes since the previous dictation with these facts.
  public var switches: Int
  /// How the last preparation ended since then. nil when nothing was tried.
  public var start: String?
  /// How the last return to music ended since then: `restored`, `refused` or `lost`.
  public var giveBack: String?
  /// `two_way` or `ordinary`: which connection the headset can hold.
  public var kind: String
  /// Apple product code, `<maker>:<product>` for each other maker, or `other`.
  public var model: String?

  public init(
    support: String, on: Bool, ready: Bool, switches: Int, start: String?, giveBack: String?,
    kind: String, model: String?
  ) {
    self.support = support
    self.on = on
    self.ready = ready
    self.switches = switches
    self.start = start
    self.giveBack = giveBack
    self.kind = kind
    self.model = model
  }

  var terminalProperties: [String: Any] {
    var out: [String: Any] = [
      "fast_bluetooth_support": support, "fast_bluetooth_on": on, "fast_bluetooth_ready": ready,
      "fast_bluetooth_switches": switches, "fast_bluetooth_kind": kind,
    ]
    if let start { out["fast_bluetooth_start"] = start }
    if let giveBack { out["fast_bluetooth_return"] = giveBack }
    if let model { out["fast_bluetooth_model"] = model }
    return out
  }
}

/// #3105. What the learned-word check did for one take, carried on that take's
/// `dictation.terminal` row: counts, a latency, the checker arm and a closed
/// fallback reason. Never a word, a spelling, a sentence or a model answer.
/// Present for takes with a learned word and Dictionary enabled, including
/// when the dictionary model failed to load.
public struct LearnedCheckTerminalFacts: Equatable, Sendable {
  public var flagged: Int
  public var approved: Int
  public var applied: Int
  /// #5716: the places among `applied` that only gained letter marks, which no model was asked about.
  public var accentApplied: Int
  public var contested: Int
  public var latencyMs: Int
  public var arm: String
  /// `no_checker`, `no_candidates`, `checker_error`, `malformed_answer` or `deadline`; nil when the step
  /// reached a decision.
  public var fallbackReason: String?
  /// Revision of the model that was asked (`dj-1`); nil when there was none.
  public var checkerIdentity: String?
  /// `ran`, `no_checker`, or `not_needed` (#5716: only accent places, so no model was asked).
  public var checkerStatus: String

  public init(
    flagged: Int, approved: Int, applied: Int, contested: Int, latencyMs: Int, arm: String,
    fallbackReason: String?, checkerIdentity: String? = nil,
    checkerStatus: String = "ran", accentApplied: Int = 0
  ) {
    self.flagged = flagged
    self.approved = approved
    self.applied = applied
    self.accentApplied = accentApplied
    self.contested = contested
    self.latencyMs = latencyMs
    self.arm = arm
    self.fallbackReason = fallbackReason
    self.checkerIdentity = checkerIdentity
    self.checkerStatus = checkerStatus
  }

  var terminalProperties: [String: Any] {
    var out: [String: Any] = [
      "learned_check_flagged": flagged, "learned_check_approved": approved,
      "learned_check_applied": applied, "learned_check_contested": contested,
      "learned_check_accent_applied": accentApplied,
      "learned_check_latency_ms": latencyMs, "learned_check_arm": arm,
    ]
    if let fallbackReason { out["learned_check_fallback_reason"] = fallbackReason }
    if let checkerIdentity { out["learned_check_checker_identity"] = checkerIdentity }
    out["learned_check_checker_status"] = checkerStatus
    return out
  }
}

/// #1413. The other-audio facts that ride on `dictation.terminal`: zero new rows,
/// a handful of closed-vocabulary properties on a row already paid for, and only
/// for takes whose mode was not `nothing`. A timing whose operation did not run
/// is nil and stays absent on the wire.
public struct OtherAudioTerminalFacts: Equatable, Sendable {
  public var mode: String
  public var volume: String?
  public var mute: String?
  public var media: String
  public var outputTransport: String?
  public var applyMicros: Int?
  public var restoreMicros: Int?
  public var recordMicros: Int?
  public var failure: String?
  /// v1.1: `adapter` / `scripted` / `none`, which media route answered the
  /// pause, and the adapter's bounded failure class (`load`, `timeout`, `exit`,
  /// `parse`, `send`) when it was tried and failed. The fleet-wide "did an OS
  /// update turn the adapter off" question is answered here, never by Sentry.
  public var mediaRoute: String?
  public var adapterFailure: String?

  public init(
    mode: String, volume: String? = nil, mute: String? = nil, media: String,
    outputTransport: String? = nil, applyMicros: Int? = nil, restoreMicros: Int? = nil,
    recordMicros: Int? = nil, failure: String? = nil, mediaRoute: String? = nil,
    adapterFailure: String? = nil
  ) {
    self.mode = mode
    self.volume = volume
    self.mute = mute
    self.media = media
    self.outputTransport = outputTransport
    self.applyMicros = applyMicros
    self.restoreMicros = restoreMicros
    self.recordMicros = recordMicros
    self.failure = failure
    self.mediaRoute = mediaRoute
    self.adapterFailure = adapterFailure
  }

  mutating func merge(_ incoming: OtherAudioTerminalFacts) {
    mode = incoming.mode
    if let incomingVolume = incoming.volume { volume = incomingVolume }
    if let incomingMute = incoming.mute { mute = incomingMute }
    if incoming.media != "pending" || media == "pending" {
      media = incoming.media
    }
    if let incomingTransport = incoming.outputTransport { outputTransport = incomingTransport }
    if let incomingApply = incoming.applyMicros { applyMicros = incomingApply }
    if let incomingRestore = incoming.restoreMicros { restoreMicros = incomingRestore }
    if let incomingRecord = incoming.recordMicros { recordMicros = incomingRecord }
    if let incomingFailure = incoming.failure { failure = incomingFailure }
    if let incomingRoute = incoming.mediaRoute { mediaRoute = incomingRoute }
    if let incomingAdapterFailure = incoming.adapterFailure {
      adapterFailure = incomingAdapterFailure
    }
  }

  var terminalProperties: [String: Any] {
    var out: [String: Any] = [
      "other_audio_mode": mode, "other_audio_media": media,
    ]
    if let volume { out["other_audio_volume"] = volume }
    if let mute { out["other_audio_mute"] = mute }
    if let outputTransport { out["other_audio_output_transport"] = outputTransport }
    if let applyMicros { out["other_audio_apply_us"] = applyMicros }
    if let restoreMicros { out["other_audio_restore_us"] = restoreMicros }
    if let recordMicros { out["other_audio_record_us"] = recordMicros }
    if let failure { out["other_audio_failure"] = failure }
    if let mediaRoute { out["other_audio_media_route"] = mediaRoute }
    if let adapterFailure { out["other_audio_adapter_failure"] = adapterFailure }
    return out
  }
}

/// In-memory, per-take, bounded. Opened at `dictation.started` (the acceptance seam),
/// written by the three VAD marker calls and by optional per-take facts (the other-audio
/// hold, #1413; EG-1's prompt selection, #3111), consumed once by `dictation.terminal`.
///
/// Rules, each of which a test names:
/// - A marker for a take that was never opened, or already closed, writes nothing. A late
///   callback from a torn-down session (which `CaptureVADSignalSource` already fences by
///   generation) therefore cannot resurrect a row.
/// - Takes are independent: take B's markers never touch take A's entry, and A's terminal
///   can render after B was accepted (`KernelLifecycleTelemetrySink.emitTerminal`).
/// - Capacity is bounded; the OLDEST open entry is evicted first. An evicted take renders a
///   terminal with no summary, never a fabricated `none`.
/// - No timers, no persistence, no waits: this is a dictionary behind a lock.
///
/// A lock rather than an actor because the marker calls arrive on `MainActor` while the
/// terminal is rendered from the kernel's telemetry path; neither may suspend on the other
/// (`observability-operations.md` RULE: observability-is-a-limb).
final class TakeStageLedger: @unchecked Sendable {
  static let defaultCapacity = 8

  private let lock = NSLock()
  private var entries: [String: TakeStageSummary] = [:]
  private var order: [String] = []
  private let capacity: Int

  init(capacity: Int = TakeStageLedger.defaultCapacity) {
    self.capacity = max(1, capacity)
  }

  /// Opens (or resets) the entry for an accepted take, evicting the oldest open take when
  /// the bound is exceeded.
  func open(takeID: String) {
    lock.withLock {
      if entries[takeID] == nil {
        order.append(takeID)
      } else {
        order.removeAll { $0 == takeID }
        order.append(takeID)
      }
      entries[takeID] = TakeStageSummary()
      while order.count > capacity, let oldest = order.first {
        order.removeFirst()
        entries[oldest] = nil
      }
    }
  }

  /// Mutates an OPEN entry; returns false when there is none, in which case nothing is
  /// written.
  @discardableResult
  func update(takeID: String, _ mutate: (inout TakeStageSummary) -> Void) -> Bool {
    lock.withLock {
      guard var entry = entries[takeID] else { return false }
      mutate(&entry)
      entries[takeID] = entry
      return true
    }
  }

  /// Removes and returns the entry, or nil when the take was never opened, already
  /// closed, or evicted.
  func close(takeID: String) -> TakeStageSummary? {
    lock.withLock {
      guard let entry = entries.removeValue(forKey: takeID) else { return nil }
      order.removeAll { $0 == takeID }
      return entry
    }
  }

  var openCount: Int { lock.withLock { entries.count } }
}
