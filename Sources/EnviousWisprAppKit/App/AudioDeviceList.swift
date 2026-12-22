import CoreAudio
import EnviousWisprAudio
import Observation

/// Manages the list of available audio input devices, refreshing automatically on hardware changes.
///
/// #4021: the list is read on `CoreAudioQueryLane`, never on the main actor. A third-party audio
/// driver that stops answering used to freeze the whole app here (main thread stuck in
/// `allInputDevices()` -> `AudioObjectGetPropertyData` -> `mach_msg`). Now a read that cannot
/// answer leaves the last accepted snapshot in place, and the list refreshes again once the lane
/// is free. The last accepted facts may stay stale for as long as a read is stuck.
@MainActor @Observable
final class AudioDeviceList {
  var availableInputDevices: [AudioInputDevice] = []

  /// #5416: supplied by the off-main compatibility check. Never grant consent
  /// against this result alone: the selected input can change while it runs.
  var fastBluetoothDevice: AudioInputDevice?
  var fastBluetoothChecking = false
  var fastBluetoothPrepared = false
  /// Set by the Fast Bluetooth coordinator, which exists only on a supported Mac.
  var fastBluetoothSupport = FastBluetoothSupport.none
  var fastBluetoothKind = FastBluetoothKind.twoWay
  /// The capture policy is installed only on systems with a Fast Bluetooth coordinator.
  var fastBluetoothClosesInput: @MainActor (String) -> Bool = { _ in false }

  /// The last accepted snapshot, retained internally for UI display continuity (`microphoneFacts`,
  /// `hasSnapshot`) and explicit freshness inspection (`snapshotState`).
  private var latestSnapshot: AudioDeviceSnapshot?
  /// Authoritative current snapshot: `nil` while `.missing` or display-only `.stale`, so direct
  /// readers (Bluetooth tip checks, Auto device lookup) never act on stale device facts (#4934).
  var snapshot: AudioDeviceSnapshot? {
    snapshotFreshness == .current ? latestSnapshot : nil
  }
  /// Explicit freshness of `latestSnapshot`: routing and diagnostic UID consumers require `.current`;
  /// `.stale` retains `latestSnapshot` + `availableInputDevices` for UI display continuity only (#4934).
  private(set) var snapshotFreshness: SnapshotFreshness = .missing
  var hasSnapshot: Bool { latestSnapshot != nil }
  var snapshotState: DeviceSnapshotState {
    DeviceSnapshotState(snapshot: latestSnapshot, freshness: snapshotFreshness)
  }

  /// The list plus the snapshot's Auto device and transport tokens, for the picker and menu.
  /// The device list itself comes from `availableInputDevices` (fixtures assign it directly);
  /// facts the snapshot does not hold stay unavailable rather than triggering a live read.
  var microphoneFacts: MicrophoneFacts {
    var tokens: [AudioDeviceID: String] = [:]
    for device in latestSnapshot?.devices ?? [] {
      if let label = device.transportLabel { tokens[device.id] = label }
    }
    return MicrophoneFacts(
      devices: availableInputDevices, resolvedAutoDeviceID: latestSnapshot?.resolvedAutoDeviceID,
      transportTokens: tokens)
  }

  /// Called with the list ONLY when the accepted inventory proves absence
  /// (`AudioDeviceSnapshot.provesAbsence`), so a partial or failed read can never make a
  /// pinned microphone look disconnected.
  var onDevicesChanged: (([AudioInputDevice]) -> Void)?
  /// Called after every current (non-display-only) snapshot is applied, complete or partial.
  var onSnapshotApplied: (() -> Void)?
  /// Called when each read finishes, with its outcome, after any snapshot was applied.
  var onReadFinished: ((ReadResult) -> Void)?

  /// How one read ended, for `onReadFinished`.
  enum ReadResult: Equatable {
    case applied
    case superseded
    case listReadFailed
    case timedOut
    case busy
  }

  /// The shared Core Audio lane. Other idle-time reads (microphone-choice validation) use the
  /// same one so only one read can ever be stuck.
  let lane: CoreAudioQueryLane
  /// The shared microphone-choice owner, built and kept by `WisprBootstrapper` on this same lane
  /// and only exposed here so the pickers reach it without another environment object.
  let choices: MicrophoneChoiceOwner

  /// Bounded delays for retrying transient `.listReadFailed` snapshots when CoreAudio recovers
  /// without emitting another device-change notification (#4934).
  static let defaultListReadRetryDelays: [Duration] = [
    .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
  ]
  /// Minimum interval between refresh-triggered retries of incomplete CoreAudio listener
  /// registrations after the monitor's initial bounded retry schedule is exhausted (#4934).
  static let missingListenerRetryInterval: Duration = .seconds(5)

  @ObservationIgnored private let read: @Sendable () -> AudioDeviceSnapshot
  /// Dedicated lane for output-only telemetry (`defaultOutputDeviceID` + transport) so a stalled
  /// output query never blocks input-device inventory or `MicrophoneChoiceValidation` (#4934).
  @ObservationIgnored private let outputTelemetryLane: CoreAudioQueryLane
  @ObservationIgnored
  private let readOutputTelemetry: @Sendable () -> AudioDeviceSnapshotReader.OutputTelemetry
  @ObservationIgnored private let listReadRetryDelays: [Duration]
  @ObservationIgnored
  private let scheduleListReadRetry: @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
  @ObservationIgnored private let now: @MainActor () -> ContinuousClock.Instant
  @ObservationIgnored private var lastMissingListenerRetryAt: ContinuousClock.Instant?
  @ObservationIgnored private var deviceMonitor: AudioDeviceMonitor?
  /// One read in flight at a time; requests during it coalesce into one pending refresh.
  @ObservationIgnored private var inFlight = false
  @ObservationIgnored private var pendingRefresh = false
  @ObservationIgnored private var listReadRetryAttempt = 0
  @ObservationIgnored private var listReadRetryGeneration: UInt64 = 0
  /// Independent coalescing state for output-only telemetry on `outputTelemetryLane` (#4934).
  @ObservationIgnored private var outputInFlight = false
  @ObservationIgnored private var outputPendingRefresh = false
  @ObservationIgnored private var outputAwaitingLane = false
  @ObservationIgnored
  private var latestOutputTelemetry: AudioDeviceSnapshotReader.OutputTelemetry = .unknown
  @ObservationIgnored private var latestOutputTelemetryEpoch: UInt64 = 0
  @ObservationIgnored private var outputTelemetryEpoch: UInt64 = 0
  @ObservationIgnored private var outputReadRetryAttempt = 0
  @ObservationIgnored private var outputReadRetryGeneration: UInt64 = 0
  /// Monotonic generation bumped on explicit invalidations (service restart / system wake /
  /// input listener registration completion) and each newly launched input read — NEVER bumped
  /// while coalescing into an in-flight read (#4934).
  @ObservationIgnored private var refreshGeneration: UInt64 = 0
  /// Registration epochs track off-main CoreAudio listener installation independently for input
  /// selectors (`completedRegistrationEpoch`) and output telemetry (`completedOutputRegistrationEpoch`),
  /// so an output-listener failure never blocks `.current` input publication or mic reconciliation (#4934).
  @ObservationIgnored private var requiredRegistrationEpoch: UInt64 = 0
  @ObservationIgnored private var completedRegistrationEpoch: UInt64 = 0
  @ObservationIgnored private var completedOutputRegistrationEpoch: UInt64 = 0
  /// At most one outstanding availability wake-up, so events during a stuck read never pile up
  /// callbacks. The wake-up is a chance to retry, not a reservation of the lane.
  @ObservationIgnored private var awaitingLane = false

  private var outputListenerReady: Bool {
    completedOutputRegistrationEpoch >= requiredRegistrationEpoch
  }

  /// - Parameter startReading: false builds a fixture that never reads Core Audio or listens
  ///   for device changes (tests assign `availableInputDevices` directly).
  /// - Parameter monitorFactory: optional injectable factory used by tests to gate off-main
  ///   listener registration without touching real CoreAudio hardware.
  init(
    lane: CoreAudioQueryLane = CoreAudioQueryLane(),
    choices: MicrophoneChoiceOwner,
    read: @escaping @Sendable () -> AudioDeviceSnapshot = { AudioDeviceSnapshotReader.read() },
    outputTelemetryLane: CoreAudioQueryLane = CoreAudioQueryLane(
      label: "com.enviouswispr.coreaudio-output-telemetry"),
    readOutputTelemetry: @escaping @Sendable () -> AudioDeviceSnapshotReader.OutputTelemetry = {
      AudioDeviceSnapshotReader.readOutputTelemetry()
    },
    listReadRetryDelays: [Duration] = AudioDeviceList.defaultListReadRetryDelays,
    scheduleListReadRetry: (@MainActor (Duration, @escaping @MainActor () -> Void) -> Void)? = nil,
    now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
    startReading: Bool = true,
    monitorFactory: (
      (
        _ onDevicesChanged: @escaping @Sendable () -> Void,
        _ onOutputDevicesChanged: @escaping @Sendable () -> Void,
        _ onListenersRegistered: @escaping @Sendable (UInt64) -> Void,
        _ onOutputListenersRegistered: @escaping @Sendable (UInt64) -> Void
      ) -> AudioDeviceMonitor
    )? = nil
  ) {
    self.lane = lane
    self.choices = choices
    self.read = read
    self.outputTelemetryLane = outputTelemetryLane
    self.readOutputTelemetry = readOutputTelemetry
    self.listReadRetryDelays = listReadRetryDelays
    self.now = now
    self.scheduleListReadRetry =
      scheduleListReadRetry
      ?? { delay, work in
        Task { @MainActor in
          try? await Task.sleep(for: delay)
          work()
        }
      }
    guard startReading else { return }
    let onDevicesChanged: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.requestRefresh() }
    }
    let onOutputDevicesChanged: @Sendable () -> Void = { [weak self] in
      Task { @MainActor in self?.requestOutputTelemetryRefresh() }
    }
    let onListenersRegistered: @Sendable (UInt64) -> Void = { [weak self] epoch in
      Task { @MainActor in self?.listenerRegistrationCompleted(epoch: epoch) }
    }
    let onOutputListenersRegistered: @Sendable (UInt64) -> Void = { [weak self] epoch in
      Task { @MainActor in self?.outputListenerRegistrationCompleted(epoch: epoch) }
    }
    let monitor =
      monitorFactory?(
        onDevicesChanged, onOutputDevicesChanged, onListenersRegistered, onOutputListenersRegistered)
      ?? AudioDeviceMonitor(
        onDevicesChanged: onDevicesChanged,
        onOutputDevicesChanged: onOutputDevicesChanged,
        onListenersRegistered: onListenersRegistered,
        onOutputListenersRegistered: onOutputListenersRegistered)
    deviceMonitor = monitor
    requiredRegistrationEpoch = monitor.currentRegistrationEpoch
    requestRefresh()
  }

  /// Ask for a fresh snapshot. Immediately marks cached routing facts `.stale` (even when starting
  /// from idle) while retaining display data until replacement; coalesces with a read in flight.
  func requestRefresh() {
    startRefresh(resetRetryBudget: true)
  }

  private func startRefresh(resetRetryBudget: Bool) {
    listReadRetryGeneration &+= 1
    if resetRetryBudget { listReadRetryAttempt = 0 }
    snapshotFreshness = latestSnapshot == nil ? .missing : .stale
    if inFlight {
      pendingRefresh = true
      return
    }
    inFlight = true
    pendingRefresh = false
    refreshGeneration &+= 1
    let generation = refreshGeneration
    let lane = lane
    let read = read
    Task { [weak self] in
      let outcome = await lane.bounded("device_snapshot", read)
      self?.finish(outcome, generation: generation)
    }
    if resetRetryBudget {
      outputTelemetryEpoch &+= 1
      outputReadRetryAttempt = 0
      outputReadRetryGeneration &+= 1
      latestOutputTelemetry = .unknown
      latestOutputTelemetryEpoch = 0
      if outputListenerReady {
        requestOutputTelemetryRefresh(outputEpoch: outputTelemetryEpoch)
      }
    }
  }

  private func performListReadRetry(retryGeneration: UInt64) {
    guard retryGeneration == listReadRetryGeneration, !inFlight else { return }
    startRefresh(resetRetryBudget: false)
  }

  /// Invalidates all cached device facts after `coreaudiod` restarts, re-registers CoreAudio
  /// listeners off-main, and schedules a fresh snapshot read (#4934).
  func handleAudioServiceRestarted() {
    refreshGeneration &+= 1
    outputTelemetryEpoch &+= 1
    latestSnapshot = nil
    latestOutputTelemetry = .unknown
    latestOutputTelemetryEpoch = 0
    availableInputDevices = []
    snapshotFreshness = .missing
    if let monitor = deviceMonitor {
      lastMissingListenerRetryAt = nil
      let epoch = monitor.reRegisterListeners()
      if epoch > requiredRegistrationEpoch {
        requiredRegistrationEpoch = epoch
      }
    }
    requestRefresh()
  }

  /// Marks cached routing facts `.stale` after system wake (retaining UI display continuity),
  /// retries only missing off-main listeners within the current epoch if incomplete, and
  /// schedules a fresh snapshot read (#4934).
  func reconcileAfterSystemWake() {
    refreshGeneration &+= 1
    outputTelemetryEpoch &+= 1
    latestOutputTelemetry = .unknown
    latestOutputTelemetryEpoch = 0
    snapshotFreshness = latestSnapshot == nil ? .missing : .stale
    if (completedRegistrationEpoch < requiredRegistrationEpoch
      || completedOutputRegistrationEpoch < requiredRegistrationEpoch),
      let monitor = deviceMonitor
    {
      lastMissingListenerRetryAt = now()
      monitor.retryMissingListeners()
    }
    requestRefresh()
  }

  /// #4934: Rate-limited same-epoch retry of ONLY missing CoreAudio listeners when CoreAudio
  /// recovers after initial bounded retries were exhausted (keeping working listeners installed).
  private func retryMissingListenersIfDue() {
    guard
      completedRegistrationEpoch < requiredRegistrationEpoch
        || completedOutputRegistrationEpoch < requiredRegistrationEpoch,
      let monitor = deviceMonitor
    else { return }
    let current = now()
    if let last = lastMissingListenerRetryAt,
      current - last < Self.missingListenerRetryInterval
    {
      return
    }
    lastMissingListenerRetryAt = current
    monitor.retryMissingListeners()
  }

  private func listenerRegistrationCompleted(epoch: UInt64) {
    guard epoch > completedRegistrationEpoch else { return }
    completedRegistrationEpoch = epoch
    guard completedRegistrationEpoch >= requiredRegistrationEpoch else { return }
    if outputListenerReady { lastMissingListenerRetryAt = nil }
    // Any input read that began before off-main input listener registration completed may have
    // missed a device change during the gap: supersede it and take a post-registration read.
    refreshGeneration &+= 1
    requestRefresh()
  }

  /// Refreshes ONLY output-device telemetry on `outputTelemetryLane` without marking valid input
  /// facts stale or occupying the input `CoreAudioQueryLane` (#4934).
  func requestOutputTelemetryRefresh() {
    guard outputListenerReady else { return }
    outputTelemetryEpoch &+= 1
    outputReadRetryAttempt = 0
    outputReadRetryGeneration &+= 1
    latestOutputTelemetry = .unknown
    latestOutputTelemetryEpoch = 0
    if let existing = latestSnapshot,
      existing.defaultOutputDeviceID != nil || existing.defaultOutputDeviceTransport != nil
    {
      latestSnapshot = existing.withOutputTelemetry(.unknown)
    }
    requestOutputTelemetryRefresh(outputEpoch: outputTelemetryEpoch)
  }

  private func performOutputTelemetryRetry(outputEpoch: UInt64, retryGeneration: UInt64) {
    guard outputEpoch == outputTelemetryEpoch,
      retryGeneration == outputReadRetryGeneration,
      outputListenerReady,
      !outputInFlight
    else { return }
    requestOutputTelemetryRefresh(outputEpoch: outputEpoch)
  }

  private func outputListenerRegistrationCompleted(epoch: UInt64) {
    guard epoch > completedOutputRegistrationEpoch else { return }
    completedOutputRegistrationEpoch = epoch
    guard outputListenerReady else { return }
    // Output listener is now live: schedule a post-registration output-telemetry read without
    // marking input inventory stale or touching the input lane.
    requestOutputTelemetryRefresh()
  }

  private func requestOutputTelemetryRefresh(outputEpoch: UInt64) {
    if outputInFlight {
      outputPendingRefresh = true
      return
    }
    outputInFlight = true
    outputPendingRefresh = false
    let outputLane = outputTelemetryLane
    let readOutput = readOutputTelemetry
    Task { [weak self] in
      let outcome = await outputLane.bounded("output_telemetry", readOutput)
      self?.finishOutputTelemetry(outcome, outputEpoch: outputEpoch)
    }
  }

  private func finishOutputTelemetry(
    _ outcome: CoreAudioQueryLane.Outcome<AudioDeviceSnapshotReader.OutputTelemetry>,
    outputEpoch: UInt64
  ) {
    outputInFlight = false
    if outputEpoch == outputTelemetryEpoch, outputListenerReady {
      switch outcome {
      case .value(let telemetry):
        latestOutputTelemetry = telemetry
        latestOutputTelemetryEpoch = outputEpoch
        if let existing = latestSnapshot,
          existing.defaultOutputDeviceID != telemetry.defaultOutputDeviceID
            || existing.defaultOutputDeviceTransport != telemetry.defaultOutputDeviceTransport
        {
          latestSnapshot = existing.withOutputTelemetry(telemetry)
          if snapshotFreshness == .current {
            onSnapshotApplied?()
          }
        }
        // #4934: retry transient incomplete output reads (missing device ID or transport) with
        // the same bounded backoff on `outputTelemetryLane` without marking input facts stale.
        if telemetry.defaultOutputDeviceID != nil && telemetry.defaultOutputDeviceTransport != nil {
          outputReadRetryAttempt = 0
          outputReadRetryGeneration &+= 1
        } else if !outputPendingRefresh, outputReadRetryAttempt < listReadRetryDelays.count {
          let delay = listReadRetryDelays[outputReadRetryAttempt]
          outputReadRetryAttempt += 1
          outputReadRetryGeneration &+= 1
          let retryGen = outputReadRetryGeneration
          scheduleListReadRetry(delay) { [weak self] in
            self?.performOutputTelemetryRetry(outputEpoch: outputEpoch, retryGeneration: retryGen)
          }
        }
      case .timedOut, .busy:
        // Output telemetry is best-effort: never mark input inventory stale or touch input `lane`.
        outputPendingRefresh = true
      }
    }
    guard outputPendingRefresh, !outputAwaitingLane else { return }
    outputAwaitingLane = true
    outputTelemetryLane.whenAvailable { [weak self] in
      Task { @MainActor in self?.outputLaneBecameAvailable() }
    }
  }

  private func outputLaneBecameAvailable() {
    outputAwaitingLane = false
    guard outputPendingRefresh, !outputInFlight, outputListenerReady else { return }
    requestOutputTelemetryRefresh(outputEpoch: outputTelemetryEpoch)
  }

  private func finish(
    _ outcome: CoreAudioQueryLane.Outcome<AudioDeviceSnapshot>, generation: UInt64
  ) {
    inFlight = false
    let result: ReadResult
    if generation != refreshGeneration {
      // Superseded by an explicit invalidation (service restart, wake, or listener registration
      // completion): suppress stale publication, but always clear `inFlight` and drain
      // `pendingRefresh`.
      result = .superseded
    } else {
      switch outcome {
      case .value(let snapshot):
        // A list-read failure proves nothing: keep the previous display facts, mark stale, and
        // schedule a bounded retry in case CoreAudio recovers without another device event (#4934).
        if snapshot.listReadSucceeded {
          listReadRetryAttempt = 0
          listReadRetryGeneration &+= 1
          let listenersReady = completedRegistrationEpoch >= requiredRegistrationEpoch
          if !listenersReady { retryMissingListenersIfDue() }
          let merged =
            outputListenerReady && latestOutputTelemetryEpoch == outputTelemetryEpoch
            ? snapshot.withOutputTelemetry(latestOutputTelemetry)
            : snapshot
          apply(merged, displayOnly: pendingRefresh || !listenersReady)
          result = .applied
        } else {
          snapshotFreshness = latestSnapshot == nil ? .missing : .stale
          result = .listReadFailed
          if !pendingRefresh, listReadRetryAttempt < listReadRetryDelays.count {
            let delay = listReadRetryDelays[listReadRetryAttempt]
            listReadRetryAttempt += 1
            listReadRetryGeneration &+= 1
            let retryGen = listReadRetryGeneration
            scheduleListReadRetry(delay) { [weak self] in
              self?.performListReadRetry(retryGeneration: retryGen)
            }
          }
        }
      case .timedOut:
        // No answer. The abandoned read still holds the lane; its value is never published (the
        // lane resumed this caller with `.timedOut` exactly once). Retry once the lane is free,
        // with no further device event needed.
        snapshotFreshness = latestSnapshot == nil ? .missing : .stale
        pendingRefresh = true
        result = .timedOut
      case .busy:
        // Another lane user (a stuck read or a choice validation) holds the lane. Same retry.
        snapshotFreshness = latestSnapshot == nil ? .missing : .stale
        pendingRefresh = true
        result = .busy
      }
    }
    onReadFinished?(result)
    guard pendingRefresh, !awaitingLane else { return }
    awaitingLane = true
    lane.whenAvailable { [weak self] in
      Task { @MainActor in self?.laneBecameAvailable() }
    }
  }

  private func laneBecameAvailable() {
    awaitingLane = false
    // Re-check main-actor state: a request may already have started a read meanwhile.
    guard pendingRefresh, !inFlight else { return }
    requestRefresh()
  }

  private func apply(_ snapshot: AudioDeviceSnapshot, displayOnly: Bool) {
    latestSnapshot = snapshot
    availableInputDevices = snapshot.displayDevices
    if displayOnly {
      // Either a newer device change arrived while this read was in flight, or off-main listener
      // registration has not finished yet: keep facts display-only (`.stale`) and defer Bluetooth
      // tip (`onSnapshotApplied`) and absence (`onDevicesChanged`) reconciliation until a current
      // post-registration snapshot is published.
      snapshotFreshness = .stale
      return
    }
    snapshotFreshness = .current
    onSnapshotApplied?()
    if snapshot.provesAbsence {
      onDevicesChanged?(availableInputDevices)
    }
  }
}
