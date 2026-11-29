@preconcurrency import AVFoundation
import CoreAudio
import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import os

/// Production telemetry observer for OS-level audio events (issue #574) and
/// `kAudioHardwarePropertyServiceRestarted` recovery fan-out (#4934).
///
/// Goal: get cross-user data on which audio events real production users
/// actually trigger (BT pair, system input flip, USB plug, Continuity Camera
/// mic arrival), so we can decide whether V2 Lane A synthetic scenarios are
/// testing physically possible states. Without this data the decision is
/// theoretical.
///
/// Approach: extend existing production telemetry rather than build a parallel
/// DEBUG-only listener. Sentry breadcrumb on every fire (always),
/// `audio.system_event_during_recording` PostHog event on fire-during-active-
/// recording.
///
/// Owner: `AppLifecycleCoordinator` (owned for process lifetime, stopped in
/// `runWillTerminate`). NOT on a shared state bag — Bible epic #319 (Phase E #502,
/// Phase F #503). Reporter holds plain collaborator references (no back-reference
/// to a shared state bag) so it cannot accidentally mutate global state.
///
/// Concurrency: `@MainActor` for collaborator reads and emission; all CoreAudio
/// `AudioObjectAddPropertyListenerBlock` / `AudioObjectRemovePropertyListenerBlock`
/// calls are serialized off-main on `listenerQueue` behind an `OSAllocatedUnfairLock`
/// with exact retained tuples, checked `OSStatus`, post-Add stop reconciliation,
/// and post-stop callback suppression (#4934).
@MainActor
final class AudioSystemEventReporter {
  /// Objective-C block-convention listener handle so `AudioObjectAddPropertyListenerBlock`
  /// and `AudioObjectRemovePropertyListenerBlock` always receive the exact same block identity.
  package typealias ListenerBlock =
    @convention(block) (UInt32, UnsafePointer<AudioObjectPropertyAddress>) -> Void

  /// Injectable CoreAudio listener Add/Remove seam for unit tests without hardware.
  package struct NativeListeners: Sendable {
    package var add:
      @Sendable (
        AudioObjectPropertySelector, DispatchQueue, @escaping ListenerBlock
      ) -> OSStatus
    package var remove:
      @Sendable (
        AudioObjectPropertySelector, DispatchQueue, @escaping ListenerBlock
      ) -> OSStatus

    package static let live = NativeListeners(
      add: { selector, queue, block in
        var address = AudioObjectPropertyAddress(
          mSelector: selector,
          mScope: kAudioObjectPropertyScopeGlobal,
          mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectAddPropertyListenerBlock(
          AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
      },
      remove: { selector, queue, block in
        var address = AudioObjectPropertyAddress(
          mSelector: selector,
          mScope: kAudioObjectPropertyScopeGlobal,
          mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectRemovePropertyListenerBlock(
          AudioObjectID(kAudioObjectSystemObject), &address, queue, block)
      }
    )
  }

  /// Immutable retained registration tuple; accessed only while holding `listenerState`.
  private struct Registration: @unchecked Sendable {
    let selector: AudioObjectPropertySelector
    let queue: DispatchQueue
    let block: ListenerBlock
  }

  /// Guarded exclusively by `listenerState` (`OSAllocatedUnfairLock`); `@unchecked Sendable` is
  /// justified because every field is read and mutated only under that lock.
  private struct ListenerState: @unchecked Sendable {
    var stopped = false
    var registrationEpoch: UInt64 = 0
    var completedTelemetryEpoch: UInt64 = 0
    var completedRestartEpoch: UInt64 = 0
    var telemetryRegistrations: [Registration] = []
    var restartRegistrations: [Registration] = []
    var notificationTokens: [any NSObjectProtocol] = []
  }

  private enum ListenerGroup: Sendable {
    case telemetry
    case restart
  }

  package typealias RetryScheduler = @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

  /// Bounded off-main retry delays when a CoreAudio listener `Add` fails transiently at launch or
  /// right after `coreaudiod` restarts (#4934).
  package static let defaultRetryDelays: [Duration] = [
    .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
  ]

  nonisolated private static let logger = Logger(
    subsystem: "com.enviouswispr.appkit", category: "AudioSystemEventReporter")
  nonisolated private static let telemetrySelectors: [AudioObjectPropertySelector] = [
    kAudioHardwarePropertyDefaultInputDevice,
    kAudioHardwarePropertyDefaultOutputDevice,
  ]
  nonisolated private static let restartSelectors: [AudioObjectPropertySelector] = [
    kAudioHardwarePropertyServiceRestarted,
  ]

  private let audioCapture: any AudioCaptureInterface
  private let asrManager: any ASRManagerInterface
  private let pipelineStateProvider: @MainActor () -> PipelineState
  private let onAudioDeviceEvent: @MainActor @Sendable () -> Void
  private let onAudioOutputDeviceEvent: @MainActor @Sendable () -> Void
  private let onAudioServiceRestarted: @MainActor @Sendable () -> Void

  private let listenerQueue: DispatchQueue
  /// Dedicated serial queue for `kAudioHardwarePropertyServiceRestarted` so a stalled device-
  /// telemetry listener `add`/`remove` never blocks CoreAudio restart recovery (#4934).
  private let restartListenerQueue: DispatchQueue
  /// Dedicated non-blocking callback delivery queue passed to `AudioObjectAddPropertyListenerBlock`
  /// so a stalled listener `add` on `listenerQueue` never delays already-installed callbacks (#4934).
  private let callbackQueue: DispatchQueue
  private let nativeListeners: NativeListeners
  private let retryDelays: [Duration]
  private let scheduleRetry: RetryScheduler
  private let listenerState = OSAllocatedUnfairLock(initialState: ListenerState())
  #if DEBUG
    /// #4934: fired on `@MainActor` on every `handleServiceRestarted(epoch:)` entry (delivered
    /// or dropped as stale/stopped) so tests synchronize without sleep/yield.
    var onServiceRestartedHandledForTesting: (@MainActor (_ delivered: Bool) -> Void)?
  #endif

  init(
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface,
    pipelineStateProvider: @escaping @MainActor () -> PipelineState,
    onAudioDeviceEvent: @escaping @MainActor @Sendable () -> Void = {},
    onAudioOutputDeviceEvent: @escaping @MainActor @Sendable () -> Void = {},
    onAudioServiceRestarted: @escaping @MainActor @Sendable () -> Void = {},
    listenerQueue: DispatchQueue = DispatchQueue(
      label: "com.enviouswispr.appkit.audio-system-event-reporter", qos: .utility),
    restartListenerQueue: DispatchQueue = DispatchQueue(
      label: "com.enviouswispr.appkit.audio-service-restart", qos: .utility),
    callbackQueue: DispatchQueue = DispatchQueue(
      label: "com.enviouswispr.appkit.audio-system-event-reporter.callbacks", qos: .utility),
    nativeListeners: NativeListeners = .live,
    retryDelays: [Duration] = AudioSystemEventReporter.defaultRetryDelays,
    scheduleRetry: RetryScheduler? = nil,
    observeCaptureDevices: Bool = true
  ) {
    self.audioCapture = audioCapture
    self.asrManager = asrManager
    self.pipelineStateProvider = pipelineStateProvider
    self.onAudioDeviceEvent = onAudioDeviceEvent
    self.onAudioOutputDeviceEvent = onAudioOutputDeviceEvent
    self.onAudioServiceRestarted = onAudioServiceRestarted
    self.listenerQueue = listenerQueue
    self.restartListenerQueue = restartListenerQueue
    self.callbackQueue = callbackQueue
    self.nativeListeners = nativeListeners
    self.retryDelays = retryDelays
    self.scheduleRetry =
      scheduleRetry
      ?? { delay, work in
        let (sec, atto) = delay.components
        let clampedSec = max(0, min(sec, Int64.max / 1_000_000_000 - 1))
        let nanos = clampedSec * 1_000_000_000 + max(0, atto / 1_000_000_000)
        let interval: DispatchTimeInterval =
          nanos > Int64(Int.max) ? .seconds(Int.max) : .nanoseconds(Int(nanos))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + interval, execute: work)
      }
    reRegisterCoreAudioListeners()
    if observeCaptureDevices {
      registerCaptureDeviceObservers()
    }
  }

  deinit {
    stop()
  }

  /// Marks this reporter stopped, suppresses further callbacks immediately, removes NotificationCenter
  /// observers, and dispatches exact-tuple CoreAudio listener removals independently on each queue.
  nonisolated func stop() {
    let (telemetryToRemove, restartToRemove, tokens) = listenerState.withLock {
      state -> ([Registration], [Registration], [any NSObjectProtocol]) in
      state.stopped = true
      let telemetry = state.telemetryRegistrations
      state.telemetryRegistrations = []
      let restart = state.restartRegistrations
      state.restartRegistrations = []
      let observers = state.notificationTokens
      state.notificationTokens = []
      return (telemetry, restart, observers)
    }
    for token in tokens {
      NotificationCenter.default.removeObserver(token)
    }
    let native = self.nativeListeners
    if !telemetryToRemove.isEmpty {
      listenerQueue.async {
        for registration in telemetryToRemove {
          let status = native.remove(registration.selector, registration.queue, registration.block)
          if status != noErr {
            Self.logger.warning(
              "AudioSystemEventReporter remove listener selector=\(registration.selector) status=\(status)"
            )
          }
        }
      }
    }
    if !restartToRemove.isEmpty {
      restartListenerQueue.async {
        for registration in restartToRemove {
          let status = native.remove(registration.selector, registration.queue, registration.block)
          if status != noErr {
            Self.logger.warning(
              "AudioSystemEventReporter remove restart listener selector=\(registration.selector) status=\(status)"
            )
          }
        }
      }
    }
  }

  // MARK: - Observer registration

  /// #4934: Retries ONLY missing CoreAudio listeners on system wake within the SAME
  /// `registrationEpoch`, keeping already-working listeners (especially
  /// `kAudioHardwarePropertyServiceRestarted`) and any queued `@MainActor` restart delivery intact.
  func reconcileAfterSystemWake() {
    let pending = listenerState.withLock {
      state -> (epoch: UInt64, retryTelemetry: Bool, retryRestart: Bool) in
      guard !state.stopped, state.registrationEpoch > 0 else { return (0, false, false) }
      let retryTelemetry = state.completedTelemetryEpoch < state.registrationEpoch
      let retryRestart = state.completedRestartEpoch < state.registrationEpoch
      return (state.registrationEpoch, retryTelemetry, retryRestart)
    }
    guard pending.epoch > 0 else { return }
    if pending.retryRestart {
      enqueueRegistration(
        group: .restart, epoch: pending.epoch, replaceExisting: false, queue: restartListenerQueue)
    }
    if pending.retryTelemetry {
      enqueueRegistration(
        group: .telemetry, epoch: pending.epoch, replaceExisting: false, queue: listenerQueue)
    }
  }

  private func reRegisterCoreAudioListeners() {
    let epoch = listenerState.withLock { state -> UInt64 in
      guard !state.stopped else { return 0 }
      state.registrationEpoch &+= 1
      return state.registrationEpoch
    }
    guard epoch > 0 else { return }
    enqueueRegistration(
      group: .restart, epoch: epoch, replaceExisting: true, queue: restartListenerQueue)
    enqueueRegistration(
      group: .telemetry, epoch: epoch, replaceExisting: true, queue: listenerQueue)
  }

  private func enqueueRegistration(
    group: ListenerGroup, epoch: UInt64, replaceExisting: Bool, queue: DispatchQueue
  ) {
    let state = self.listenerState
    let native = self.nativeListeners
    let callbackQueue = self.callbackQueue
    let retryDelays = self.retryDelays
    let scheduleRetry = self.scheduleRetry
    let onSelector: @Sendable (AudioObjectPropertySelector) -> Void = { [weak self] selector in
      switch selector {
      case kAudioHardwarePropertyDefaultInputDevice:
        Task { @MainActor [weak self] in
          self?.emit(
            event: "coreAudio.defaultInputDevice.changed", context: [:], requiredEpoch: epoch,
            outputOnly: false)
        }
      case kAudioHardwarePropertyDefaultOutputDevice:
        Task { @MainActor [weak self] in
          self?.emit(
            event: "coreAudio.defaultOutputDevice.changed", context: [:], requiredEpoch: epoch,
            outputOnly: true)
        }
      case kAudioHardwarePropertyServiceRestarted:
        Task { @MainActor [weak self] in
          self?.handleServiceRestarted(epoch: epoch)
        }
      default:
        break
      }
    }
    queue.async {
      Self.reRegisterOnQueue(
        group: group, epoch: epoch, attempt: 0, replaceExisting: replaceExisting, state: state,
        native: native, registrationQueue: queue, callbackQueue: callbackQueue,
        retryDelays: retryDelays, scheduleRetry: scheduleRetry, onSelector: onSelector)
    }
  }

  private nonisolated static func reRegisterOnQueue(
    group: ListenerGroup,
    epoch: UInt64,
    attempt: Int,
    replaceExisting: Bool,
    state: OSAllocatedUnfairLock<ListenerState>,
    native: NativeListeners,
    registrationQueue: DispatchQueue,
    callbackQueue: DispatchQueue,
    retryDelays: [Duration],
    scheduleRetry: @escaping RetryScheduler,
    onSelector: @escaping @Sendable (AudioObjectPropertySelector) -> Void
  ) {
    let groupSelectors = group == .restart ? restartSelectors : telemetrySelectors
    let plan = state.withLock {
      state -> (toRemove: [Registration], selectorsToAdd: [AudioObjectPropertySelector])? in
      guard !state.stopped, state.registrationEpoch == epoch else { return nil }
      if replaceExisting && attempt == 0 {
        let existing: [Registration]
        switch group {
        case .telemetry:
          existing = state.telemetryRegistrations
          state.telemetryRegistrations = []
        case .restart:
          existing = state.restartRegistrations
          state.restartRegistrations = []
        }
        return (existing, groupSelectors)
      }
      let current = group == .restart ? state.restartRegistrations : state.telemetryRegistrations
      let installed = Set(current.map(\.selector))
      return ([], groupSelectors.filter { !installed.contains($0) })
    }
    guard let plan else { return }

    for registration in plan.toRemove {
      let status = native.remove(registration.selector, registration.queue, registration.block)
      if status != noErr {
        logger.warning(
          "AudioSystemEventReporter re-register remove selector=\(registration.selector) status=\(status)"
        )
      }
    }

    var allRegistered = true
    for selector in plan.selectorsToAdd {
      let stillCurrent = state.withLock { !$0.stopped && $0.registrationEpoch == epoch }
      guard stillCurrent else { return }
      let block: ListenerBlock = { _, _ in
        let active = state.withLock { !$0.stopped && $0.registrationEpoch == epoch }
        guard active else { return }
        onSelector(selector)
      }
      let status = native.add(selector, callbackQueue, block)
      if status != noErr {
        allRegistered = false
        logger.warning(
          "AudioSystemEventReporter add listener selector=\(selector) status=\(status)")
        continue
      }
      let registration = Registration(selector: selector, queue: callbackQueue, block: block)
      let racedWithStopOrSupersession = state.withLock { state -> Bool in
        if state.stopped || state.registrationEpoch != epoch {
          return true
        }
        switch group {
        case .telemetry: state.telemetryRegistrations.append(registration)
        case .restart: state.restartRegistrations.append(registration)
        }
        return false
      }
      if racedWithStopOrSupersession {
        let removeStatus = native.remove(selector, callbackQueue, block)
        if removeStatus != noErr {
          logger.warning(
            "AudioSystemEventReporter post-add stop remove selector=\(selector) status=\(removeStatus)"
          )
        }
        return
      }
    }

    guard allRegistered else {
      let shouldRetry =
        attempt < retryDelays.count
        && state.withLock { !$0.stopped && $0.registrationEpoch == epoch }
      if shouldRetry {
        let delay = retryDelays[attempt]
        scheduleRetry(delay) {
          registrationQueue.async {
            Self.reRegisterOnQueue(
              group: group, epoch: epoch, attempt: attempt + 1, replaceExisting: false,
              state: state, native: native, registrationQueue: registrationQueue,
              callbackQueue: callbackQueue, retryDelays: retryDelays, scheduleRetry: scheduleRetry,
              onSelector: onSelector)
          }
        }
      }
      return
    }
    state.withLock { state in
      guard !state.stopped, state.registrationEpoch == epoch else { return }
      switch group {
      case .telemetry:
        if epoch > state.completedTelemetryEpoch { state.completedTelemetryEpoch = epoch }
      case .restart:
        if epoch > state.completedRestartEpoch { state.completedRestartEpoch = epoch }
      }
    }
  }

  private func registerCaptureDeviceObservers() {
    let connectedToken = NotificationCenter.default.addObserver(
      forName: .AVCaptureDeviceWasConnected, object: nil, queue: nil
    ) { [weak self] notification in
      // NotificationCenter dispatch queue. Capture payload synchronously,
      // then hop to MainActor.
      let deviceTypeRaw =
        (notification.object as? AVCaptureDevice)?.deviceType.rawValue ?? "unknown"
      Task { @MainActor [weak self] in
        self?.emit(
          event: "captureDevice.connected",
          context: ["device_type": deviceTypeRaw])
      }
    }
    let disconnectedToken = NotificationCenter.default.addObserver(
      forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: nil
    ) { [weak self] notification in
      let deviceTypeRaw =
        (notification.object as? AVCaptureDevice)?.deviceType.rawValue ?? "unknown"
      Task { @MainActor [weak self] in
        self?.emit(
          event: "captureDevice.disconnected",
          context: ["device_type": deviceTypeRaw])
      }
    }
    let racedWithStop = listenerState.withLock { state -> Bool in
      if state.stopped { return true }
      state.notificationTokens.append(connectedToken)
      state.notificationTokens.append(disconnectedToken)
      return false
    }
    if racedWithStop {
      NotificationCenter.default.removeObserver(connectedToken)
      NotificationCenter.default.removeObserver(disconnectedToken)
    }
  }

  // MARK: - Emission & restart handling

  private func handleServiceRestarted(epoch: UInt64) {
    guard listenerState.withLock({ !$0.stopped && $0.registrationEpoch == epoch }) else {
      #if DEBUG
        onServiceRestartedHandledForTesting?(false)
      #endif
      return
    }

    let route = audioCapture.currentAudioRoute
    let backend = asrManager.activeBackendType.rawValue
    let recordingActive = pipelineStateProvider() == .recording

    SentryBreadcrumb.add(
      stage: "audio.device",
      message: "coreAudio.serviceRestarted",
      data: [
        "transport": route,
        "backend": backend,
      ])

    if recordingActive {
      TelemetryService.shared.audioSystemEventDuringRecording(
        event: "coreAudio.serviceRestarted", backend: backend, transport: route)
    }

    reRegisterCoreAudioListeners()
    onAudioServiceRestarted()
    #if DEBUG
      onServiceRestartedHandledForTesting?(true)
    #endif
  }

  private func emit(
    event: String, context: [String: String], requiredEpoch: UInt64? = nil, outputOnly: Bool = false
  ) {
    let active = listenerState.withLock { state in
      !state.stopped && (requiredEpoch.map { state.registrationEpoch == $0 } ?? true)
    }
    guard active else { return }
    if outputOnly {
      onAudioOutputDeviceEvent()
    } else {
      onAudioDeviceEvent()
    }

    // Snapshot collaborators on MainActor.
    let route = audioCapture.currentAudioRoute  // built_in_mic / hal_device_input / audio_engine / failed / unknown
    let backend = asrManager.activeBackendType.rawValue  // parakeet / whisper
    let recordingActive = pipelineStateProvider() == .recording

    var data: [String: Any] = [
      "transport": route,
      "backend": backend,
    ]
    for (key, value) in context {
      data[key] = value
    }

    SentryBreadcrumb.add(stage: "audio.device", message: event, data: data)

    if recordingActive {
      TelemetryService.shared.audioSystemEventDuringRecording(
        event: event, backend: backend, transport: route)
    }
  }
}
