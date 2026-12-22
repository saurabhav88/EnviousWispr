import AVFoundation
import AppKit
import EnviousWisprAudio
import EnviousWisprServices

/// #5416. Only a current choice on an active Mac can ask the audio owner
/// to prepare. The UI can display a saved choice without that authority.
@MainActor
final class FastBluetoothCoordinator {
  enum Blocker { case sleep, display, session, lock }
  private let mode: FastBluetoothMode
  private let audio: AudioCaptureManager
  private let check: @Sendable (AudioInputDevice) -> Bool
  private let authorized: @MainActor () async -> Bool
  private let idleSeconds: @MainActor () -> TimeInterval?
  private let update: @MainActor (AudioInputDevice?, Bool) -> Void
  private let refreshCard: @MainActor () -> Void
  private let lane = CoreAudioQueryLane(label: "com.enviouswispr.bluetooth-capability")
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  private var blockers = Set<Blocker>()
  private var started = false
  private var pending: Task<Void, Never>?
  private var expiry: Task<Void, Never>?
  private var requested: AudioInputDevice?

  convenience init(
    mode: FastBluetoothMode, audio: AudioCaptureManager, permissions: PermissionsService,
    format: BluetoothFormatSession, presenter: BluetoothAwarenessPresenter
  ) {
    let probe = LiveSystemIdleProbe()
    self.init(
      mode: mode, audio: audio, check: BluetoothFormatSession.supportsFastBluetooth,
      authorized: {
        if case .value(.authorized) = await permissions.liveMicrophoneStatus(
          deadline: .now + .milliseconds(500))
        {
          return true
        }
        return false
      },
      idleSeconds: {
        guard UpdateCoordinator.readAllDisplaysAsleep() == false,
          let session = CGSessionCopyCurrentDictionary() as? [String: Any],
          session[kCGSessionLoginDoneKey as String] as? Bool == true,
          session[kCGSessionOnConsoleKey as String] as? Bool == true,
          session[kCGSessionUserIDKey as String] as? UInt32 == getuid(),
          (session["CGSSessionScreenIsLocked"] as? Bool ?? false) == false
        else { return nil }
        return probe.secondsSinceLastUserInput()
      },
      update: { format.updateStandby(for: $0, mayStart: $1) },
      refreshCard: { [weak presenter] in presenter?.reconcile(trigger: .deviceChanged) })
    format.onStandbyChanged = { [weak self] ready in
      guard let self else { return }
      self.mode.devices.fastBluetoothPrepared = ready && self.requested != nil
    }
  }

  init(
    mode: FastBluetoothMode, audio: AudioCaptureManager,
    check: @escaping @Sendable (AudioInputDevice) -> Bool,
    authorized: @escaping @MainActor () async -> Bool,
    idleSeconds: @escaping @MainActor () -> TimeInterval?,
    update: @escaping @MainActor (AudioInputDevice?, Bool) -> Void,
    refreshCard: @escaping @MainActor () -> Void
  ) {
    self.mode = mode
    self.audio = audio
    self.check = check
    self.authorized = authorized
    self.idleSeconds = idleSeconds
    self.update = update
    self.refreshCard = refreshCard
    mode.devices.fastBluetoothSupported = true
    mode.devices.fastBluetoothClosesInput = { [weak self] uid in
      self?.audio.fastBluetoothInputUIDs.contains(uid) == true
    }
  }

  func start(
    workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
    distributed: NotificationCenter = DistributedNotificationCenter.default()
  ) {
    guard !started else { return }
    started = true
    observe(workspace, .sleep, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification)
    observe(
      workspace, .display, NSWorkspace.screensDidSleepNotification,
      NSWorkspace.screensDidWakeNotification)
    observe(
      workspace, .session, NSWorkspace.sessionDidResignActiveNotification,
      NSWorkspace.sessionDidBecomeActiveNotification)
    observe(
      distributed, .lock, .init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked"))
    devicesChanged()
  }

  private func observe(
    _ center: NotificationCenter, _ blocker: Blocker, _ begin: Notification.Name,
    _ end: Notification.Name
  ) {
    for (name, active) in [(begin, true), (end, false)] {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.setBlocked(blocker, active) }
      }
      observers.append((center, token))
    }
  }

  func setBlocked(_ reason: Blocker, _ active: Bool) {
    if active { blockers.insert(reason) } else { blockers.remove(reason) }
    devicesChanged()
  }

  func stop() {
    started = false
    for (center, token) in observers { center.removeObserver(token) }
    observers.removeAll()
    pending?.cancel()
    pending = nil
    release()
  }

  private func release() {
    expiry?.cancel()
    expiry = nil
    mode.devices.fastBluetoothPrepared = false
    guard requested != nil else { return }
    requested = nil
    update(nil, false)
  }

  func settingsChanged(_ key: SettingsManager.SettingKey) {
    switch key {
    case .fastBluetoothByDeviceUID, .preferredInputDeviceIDOverride, .selectedInputDeviceUID,
      .onboardingState:
      devicesChanged()
    default:
      break
    }
  }

  /// A cancelled probe cannot publish a result for a later route, even
  /// if the system has already recycled its numeric device identifier.
  func devicesChanged() {
    guard started else { return }
    pending?.cancel()
    pending = nil
    let devices = mode.devices
    let selected = mode.selectedInput
    let saved = mode.settings.fastBluetoothByDeviceUID
    audio.fastBluetoothInputUIDs = Set(saved.keys)
    if let requested,
      requested != selected || saved[requested.uid] == nil
        || !blockers.isEmpty || mode.settings.onboardingState != .completed
    {
      release()
    }
    guard let selected, blockers.isEmpty, mode.settings.onboardingState == .completed else {
      devices.fastBluetoothDevice = nil
      devices.fastBluetoothChecking = false
      return
    }
    devices.fastBluetoothChecking = true
    pending = Task { [weak self, lane, check] in
      let answer = await lane.bounded("bluetooth_capability") { check(selected) }
      guard !Task.isCancelled, let self else { return }
      let retry: Bool
      switch answer {
      case .value(let supported):
        devices.fastBluetoothDevice = supported && mode.selectedInput == selected ? selected : nil
        retry = false
      case .timedOut, .busy:
        devices.fastBluetoothDevice = nil
        retry = true
      }
      devices.fastBluetoothChecking = false
      refreshCard()
      guard !Task.isCancelled else { return }
      guard mode.status == .enabled else {
        release()
        if retry { schedule(recheckDevice: true) }
        return
      }
      await evaluate(selected)
    }
  }

  private func evaluate(_ device: AudioInputDevice) async {
    guard mode.status == .enabled, mode.devices.fastBluetoothDevice == device,
      blockers.isEmpty, started
    else {
      release()
      return
    }
    guard let idle = idleSeconds(), idle.isFinite, idle >= 0, idle < 600,
      idle < 30 || requested != nil
    else {
      release()
      // Someone who comes back presses soon after the first touch. Notice them early.
      schedule(after: .seconds(2))
      return
    }
    let allowed = await authorized()
    guard !Task.isCancelled else { return }
    guard allowed, mode.status == .enabled, mode.devices.fastBluetoothDevice == device,
      let age = idleSeconds(), age.isFinite, age >= 0, age < 600
    else {
      release()
      schedule()
      return
    }
    // An independent deadline covers a hung query, a stale inventory and
    // repeated refreshes. Only fresh evidence can extend the idle window.
    expiry?.cancel()
    expiry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(600 - age))
      guard !Task.isCancelled else { return }
      self?.release()
    }
    requested = device
    update(device, age < 30)
    schedule()
  }

  private func schedule(after delay: Duration = .seconds(10), recheckDevice: Bool = false) {
    pending = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled, let self else { return }
      guard !recheckDevice, let device = mode.devices.fastBluetoothDevice else {
        devicesChanged()
        return
      }
      await evaluate(device)
    }
  }
}
