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
  private let check: @Sendable (AudioInputDevice?) -> FastBluetoothCapability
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
  private let recheck: Duration
  /// A headset that just connected can need a few seconds before macOS gives clear answers,
  /// and its first dictation comes at once. Ask again quickly for this short time.
  private let settle: Duration
  private var settlingUntil = ContinuousClock.now
  private var settling: AudioInputDevice?
  /// The last clear answer of macOS. nil after a timeout, so that any later answer counts.
  private var answered: FastBluetoothCapability?
  /// The selected headset cannot use the mode now, so it works as if the switch were off.
  private var unusableUID: String?
  /// Selected headsets that answered as ordinary since the app started. Never saved.
  private var ordinary: Set<String> = []

  convenience init(
    mode: FastBluetoothMode, audio: AudioCaptureManager, permissions: PermissionsService,
    format: BluetoothFormatSession, presenter: BluetoothAwarenessPresenter
  ) {
    let probe = LiveSystemIdleProbe()
    self.init(
      mode: mode, audio: audio, check: BluetoothFormatSession.fastBluetoothCapability,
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
    format.onTakeStarted = { [weak self] take, tally in
      guard let self, let facts = facts(tally) else { return false }
      return TelemetryService.shared.recordFastBluetooth(takeID: take, facts: facts)
        && isSelected(tally)
    }
  }

  init(
    mode: FastBluetoothMode, audio: AudioCaptureManager,
    check: @escaping @Sendable (AudioInputDevice?) -> FastBluetoothCapability,
    recheck: Duration = .seconds(10), settle: Duration = .milliseconds(500),
    authorized: @escaping @MainActor () async -> Bool,
    idleSeconds: @escaping @MainActor () -> TimeInterval?,
    update: @escaping @MainActor (AudioInputDevice?, Bool) -> Void,
    refreshCard: @escaping @MainActor () -> Void
  ) {
    self.mode = mode
    self.audio = audio
    self.check = check
    self.recheck = recheck
    self.settle = settle
    self.authorized = authorized
    self.idleSeconds = idleSeconds
    self.update = update
    self.refreshCard = refreshCard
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

  /// Facts for the usage row of one dictation, only while a capable headset is connected.
  /// Counts of a headset that is not the selected one wait for its own next dictation.
  func facts(_ tally: FastBluetoothTally) -> FastBluetoothTerminalFacts? {
    guard let answered, answered.support != .none else { return nil }
    let tally = isSelected(tally) ? tally : .empty
    let on = mode.selectedInput.map { mode.settings.fastBluetoothByDeviceUID[$0.uid] != nil }
    return FastBluetoothTerminalFacts(
      support: answered.support.rawValue, on: on == true, ready: tally.ready,
      switches: tally.switches, start: tally.start?.rawValue, giveBack: tally.giveBack?.rawValue,
      kind: answered.kind.rawValue, model: answered.model)
  }

  private func isSelected(_ tally: FastBluetoothTally) -> Bool {
    tally.headset == nil || tally.headset == mode.selectedInput?.uid
  }

  /// A headset that macOS blocks, or that has no supported pair, follows Microphone
  /// readiness until the mode can work again. Its saved choice stays.
  private func publishEnrolled() {
    var uids = Set(mode.settings.fastBluetoothByDeviceUID.keys)
    // An ordinary headset is held only as the microphone of the whole Mac. The app can also
    // record from it while macOS uses another input.
    let selectedUID = mode.selectedInput?.uid
    uids = uids.filter { !ordinary.contains($0) || $0 == selectedUID }
    if let unusableUID { uids.remove(unusableUID) }
    audio.ordinaryBluetoothInputUIDs = ordinary
    audio.fastBluetoothInputUIDs = uids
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
    if settling != selected {
      settling = selected
      settlingUntil = .now + .seconds(10)
    }
    publishEnrolled()
    if let requested,
      requested != selected || saved[requested.uid] == nil
        || !blockers.isEmpty || mode.settings.onboardingState != .completed
    {
      release()
    }
    guard blockers.isEmpty, mode.settings.onboardingState == .completed else {
      devices.fastBluetoothDevice = nil
      devices.fastBluetoothChecking = false
      return
    }
    // Without a selected headset there is nothing to wait for on the screen.
    devices.fastBluetoothChecking = selected != nil
    if selected == nil { devices.fastBluetoothDevice = nil }
    pending = Task { [weak self, lane, check] in
      let answer = await lane.bounded("bluetooth_capability") { check(selected) }
      guard !Task.isCancelled, let self else { return }
      if case .value(let found) = answer {
        answered = found
        let unusable = found.support == .blocked || found.support == .none || found.otherHeadset
        unusableUID = unusable ? selected?.uid : nil
        if let uid = selected?.uid, found.support == .ready || found.support == .blocked {
          if found.kind == .ordinary { ordinary.insert(uid) } else { ordinary.remove(uid) }
        }
        publishEnrolled()
        devices.fastBluetoothSupport = found.support
        devices.fastBluetoothKind = found.kind
        devices.fastBluetoothDevice =
          found.support == .ready && mode.selectedInput == selected ? selected : nil
      } else {
        answered = nil
        devices.fastBluetoothDevice = nil
      }
      devices.fastBluetoothChecking = false
      if selected != nil { refreshCard() }
      guard !Task.isCancelled else { return }
      guard mode.status == .enabled, let selected else {
        release()
        // Nothing announces the end of a block, or a headset that becomes ready later.
        let saved = selected.map { mode.settings.fastBluetoothByDeviceUID[$0.uid] != nil } == true
        let support = answered?.support
        if support == nil || support == .blocked || (saved && support != .ready) { schedule() }
        return
      }
      await evaluate(selected)
    }
  }

  /// The call mode of an ordinary headset can use more battery and gives nothing to a person
  /// who left. A two-way headset keeps its connection longer.
  private var idleLimit: TimeInterval { answered?.kind == .ordinary ? 120 : 600 }

  /// With the short limit, a long dictation without a touch would count as an idle Mac.
  private func idleAge() -> TimeInterval? {
    guard let idle = idleSeconds(), idle.isFinite, idle >= 0 else { return nil }
    return answered?.kind == .ordinary && audio.isCapturing ? 0 : idle
  }

  private func evaluate(_ device: AudioInputDevice) async {
    guard mode.status == .enabled, mode.devices.fastBluetoothDevice == device,
      blockers.isEmpty, started
    else {
      release()
      return
    }
    let limit = idleLimit
    guard let idle = idleAge(), idle < limit, idle < 30 || requested != nil
    else {
      release()
      // Someone who comes back presses soon after the first touch. Notice them early.
      schedule(after: min(recheck, .seconds(2)))
      return
    }
    let allowed = await authorized()
    guard !Task.isCancelled else { return }
    guard allowed, mode.status == .enabled, mode.devices.fastBluetoothDevice == device,
      let age = idleAge(), age < limit
    else {
      release()
      schedule()
      return
    }
    // An independent deadline covers a hung query, a stale inventory and
    // repeated refreshes. Only fresh evidence can extend the idle window.
    expiry?.cancel()
    expiry = Task { [weak self] in
      try? await Task.sleep(for: .seconds(limit - age))
      guard !Task.isCancelled else { return }
      self?.release()
    }
    requested = device
    update(device, age < 30)
    schedule()
  }

  private func schedule(after delay: Duration? = nil) {
    let usual = delay ?? recheck
    let wait = settling != nil && .now < settlingUntil ? min(usual, settle) : usual
    pending = Task { [weak self] in
      try? await Task.sleep(for: wait)
      guard !Task.isCancelled else { return }
      await self?.tick()
    }
  }

  /// A Bluetooth keyboard, mouse or controller sends no device notice here. So ask again
  /// while the connection is held or not possible. Only a changed answer reaches the screen,
  /// and only after a second read, so one bad moment cannot close a good connection.
  private func tick() async {
    if requested != nil || mode.devices.fastBluetoothDevice == nil {
      let selected = mode.selectedInput
      let answer = await lane.bounded("bluetooth_capability") { [check] in check(selected) }
      guard !Task.isCancelled else { return }
      if case .value(let found) = answer, found != answered {
        devicesChanged()
        return
      }
    }
    guard let device = mode.devices.fastBluetoothDevice else {
      schedule()
      return
    }
    await evaluate(device)
  }
}
