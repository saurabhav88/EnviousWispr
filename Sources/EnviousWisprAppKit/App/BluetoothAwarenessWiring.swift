import EnviousWisprAudio
import EnviousWisprServices

extension BluetoothAwarenessPresenter {
  /// Composition-root factory (#1480): build the Bluetooth card presenter wired
  /// to the live overlay, settings, recording state, and settings navigation, and
  /// install the card's three button handlers. Keeps this wiring out of
  /// `WisprBootstrapper` so the composition root stays lean. The presenter is the
  /// single decision owner; only the device-fact lookups (from the device list's
  /// last accepted snapshot, #4021) and the telemetry sink live here.
  @MainActor
  static func live(
    overlay: OverlayDirector,
    settings: SettingsManager,
    liveRecordingState: LiveRecordingState,
    navigationCoordinator: NavigationCoordinator,
    appWindowCoordinator: AppWindowCoordinator,
    audioDeviceList: AudioDeviceList
  ) -> BluetoothAwarenessPresenter {
    // **`PresenterBox` is gone** (#2292 C3b). It existed because the card's
    // action closure was one of the presenter's own constructor arguments, so it
    // could not capture the presenter. The buttons now ride on the card's own
    // `PillRequest`, which the presenter builds in a method at show time — `self`
    // is simply in scope, and there is no ordering problem left to solve.
    let presenter = BluetoothAwarenessPresenter(
      overlay: overlay,
      effectiveInputIsBluetooth: { [weak settings, weak audioDeviceList] in
        // Predict the CONFIGURED input the way HAL binds it: explicit override,
        // else the CoreAudio default input (selectedInputDeviceUID is never
        // opened by HAL, so it is not consulted here). The precedence is the
        // pure, unit-tested `computeEffectiveInputIsBluetooth`; only the device-fact
        // lookups live here (plan §3 — the capture router stays authoritative
        // for the physical device).
        // #4934: return nil (unknown) when no current snapshot is available so a transient
        // refresh never dismisses an already-visible Bluetooth tip as `.routeChanged`.
        guard let settings, let snapshot = audioDeviceList?.snapshot else { return nil }
        return BluetoothAwarenessPresenter.computeEffectiveInputIsBluetooth(
          preferredOverride: settings.preferredInputDeviceIDOverride,
          autoInputIsBluetooth: { snapshot.autoInputIsBluetooth },
          uidIsBluetooth: { snapshot.uidIsBluetooth($0) })
      },
      // Fail closed (not idle → no card) if the state is somehow unavailable.
      dictationIsIdle: { [weak liveRecordingState] in
        !(liveRecordingState?.isDictationActive ?? true)
      },
      onboardingCompleted: { [weak settings] in settings?.onboardingState == .completed },
      tipsEnabled: { [weak settings] in settings?.showBluetoothTips ?? false },
      openMicrophoneSettings: { [weak navigationCoordinator, weak appWindowCoordinator] in
        navigationCoordinator?.request(.dictation(.microphone))
        appWindowCoordinator?.showWindow()
      },
      fastBluetoothStatus: { [weak settings, weak audioDeviceList] in
        guard let settings, let audioDeviceList else { return .checking }
        return FastBluetoothMode(settings: settings, devices: audioDeviceList).status
      },
      setFastBluetooth: { [weak settings, weak audioDeviceList] enabled, device in
        guard let settings, let audioDeviceList else { return }
        FastBluetoothMode(settings: settings, devices: audioDeviceList).set(enabled, for: device)
      },
      enrolled: { [weak settings] device in
        settings?.fastBluetoothByDeviceUID[device.id] != nil
      },
      emit: { action, reason in
        TelemetryService.shared.bluetoothAwareness(
          action: action.rawValue, reason: reason?.rawValue)
      }
    )
    return presenter
  }
}
