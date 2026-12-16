import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation
import Observation

/// PR7 of epic #763. Owns the "what is happening with dictation right now"
/// facts that were previously computed by the former root state getters. Three computed
/// properties — `pipelineState`, `audioLevel`, `currentTranscript` — route
/// through the active backend exactly as the old root-state getters did, with
/// no behavior change.
///
/// **Lifetime.** Constructed once at app launch as `@State` on
/// `EnviousWisprApp`; lives for the entire process lifetime. Read by views
/// and by `AppDelegate` (weak ref via `attach(...)` setter injection) to
/// drive menu-bar icon updates.
///
/// **Existential storage rationale.** `audioCapture` and `asrManager` are
/// stored as the same existential protocol types the former root state uses
/// (the former root-state file) so PR7 can be a pure facts-move with no shape
/// change. The concrete conformers (`AudioCaptureManager`,
/// `ASRManager`) are `@Observable`; SwiftUI body
/// tracking propagates through the existential. `LiveRecordingStateTests`
/// includes a focused `withObservationTracking` check to verify this; if
/// it fails, switch to concrete types before PR merge.
///
/// **Stored sources of truth.** `drivers` (every engine's driver, keyed by
/// family since #5414; two separate slots before), `audioCapture` and
/// `asrManager` reflect real root-state code; bundling them into a lens
/// value-type would hide the count rather than reduce coupling. Bible §30 entry filed.
/// PR-5 Rung 5 (#827) replaced the legacy WhisperKit pipeline class with a
/// second `KernelDictationDriver`; both backends now share the same
/// `PipelineState` vocabulary natively, so the prior state-bridge file is
/// gone.
@Observable @MainActor
final class LiveRecordingState {
  let drivers: DictationDriverRoster
  let audioCapture: any AudioCaptureInterface
  let asrManager: any ASRManagerInterface

  /// True when recording is in hands-free (locked) mode via double-press.
  /// Read by the overlay, written through PR9's `RecordingLockedAccess` get/set
  /// seam. PR-C.3 of #763 rehomed this off the former root state.
  var isRecordingLocked: Bool = false

  init(
    drivers: DictationDriverRoster,
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface
  ) {
    self.drivers = drivers
    self.audioCapture = audioCapture
    self.asrManager = asrManager
  }

  /// Current pipeline phase. Routes through whichever backend is active per
  /// `asrManager.activeBackendType`. Both drivers expose `PipelineState`
  /// natively post-Rung 5, so no bridge is needed.
  var pipelineState: PipelineState {
    drivers.driver(for: asrManager.activeBackendType).state
  }

  /// The same selected driver as pipelineState, with its take-bound terminal evidence.
  var practiceTake: SetupPracticeTake {
    let driver = drivers.driver(for: asrManager.activeBackendType)
    return SetupPracticeTake(
      id: driver.practiceTakeID, phase: driver.state, locked: isRecordingLocked,
      terminal: driver.practiceTakeEvidence)
  }

  /// Audio capture level for waveform/level UI. Replaces the pre-PR7
  /// the former root state getter.
  var audioLevel: Float {
    audioCapture.audioLevel
  }

  /// #1393: monotonic elapsed recording time, mirroring `pipelineState`'s
  /// exact backend-branching shape.
  var recordingElapsedSeconds: TimeInterval? {
    drivers.driver(for: asrManager.activeBackendType).recordingElapsedSeconds
  }

  /// In-flight transcript from the active pipeline. Live fallback in
  /// `HistoryContentView`: selected-history else live. #1167: suppressed when
  /// the last completion's durable save failed (never persisted; returns via
  /// next-launch crash-recovery), so the detail pane shows no phantom row.
  /// Telemetry reads the driver's `currentTranscript` directly, unaffected.
  var currentTranscript: Transcript? {
    let driver = drivers.driver(for: asrManager.activeBackendType)
    guard driver.lastHistorySaved else { return nil }
    return driver.currentTranscript
  }
}

// MARK: - Dictation activity signal

/// `LiveRecordingState` owns both pipelines, so it exposes whether dictation is
/// in flight. Read by the menu bar and the auto-open guard. (The
/// `DictationActivityProviding` protocol conformance was dropped in #1106 with
/// its only consumer, the re-polish service; this is now a plain computed read.)
extension LiveRecordingState {
  /// True when any pipeline is loading, recording, transcribing, or polishing.
  var isDictationActive: Bool {
    drivers.isAnySessionActive
  }
}
