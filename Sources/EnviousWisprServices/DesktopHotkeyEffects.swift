import Foundation

/// The framework-pure boundary between hotkey POLICY and the OS calls that
/// enact it (#2455 C2, issue #2459).
///
/// **Why a boundary at all.** `EnviousWisprTests` links this module. Before C2
/// the Carbon and `NSEvent` calls lived here too, so a unit test could reach the
/// real desktop just by driving `HotkeyService` — which is how a running suite
/// took the developer's Escape key system-wide. The live implementation now lives
/// in `EnviousWisprDesktopEffects`, which neither test target declares.
///
/// **What enforces that is a script, not the compiler.** Xcode makes a built
/// module importable from any target in the project regardless of declared edges
/// (measured 2026-08-26), so `scripts/check-dependency-direction.sh` is the wall:
/// it rejects that import from the test targets, and separately rejects a test
/// that writes `RegisterEventHotKey` or `NSEvent.add*MonitorForEvents` itself —
/// which import discipline alone would miss, since those come from Apple
/// frameworks any test may import.
///
/// **Framework-pure on purpose.** No `EventHotKeyRef`, `EventHandlerRef`,
/// `OSStatus` or `NSEvent` appears below. Those are opaque handles whose only safe
/// consumer is the framework that issued them; letting one cross would put a value
/// in this module that a test can hold and cannot legally use. Callers get a
/// `DesktopEffectToken` — an opaque identity the adapter maps back to whatever it
/// actually owns.
///
/// **The adapter reports, this module decides.** Implementations return raw
/// results and emit no telemetry. `HotkeyService` alone interprets them, so
/// exactly one `registrationFailed` follows a `.refused` and none follows an
/// `.acceptedWithoutToken`. Splitting that would give two owners for one wire
/// signal, which is the #2381 defect class.

/// An opaque handle to something the adapter installed.
///
/// Identity only. The adapter keeps the real framework object in a private table
/// and looks it up on `remove(_:)`, so nothing outside can hold — or misuse — a
/// framework handle.
package struct DesktopEffectToken: Hashable, Sendable {
  package let id: UUID
  package init(id: UUID = UUID()) { self.id = id }
}

/// A Carbon hotkey press or release, already decoded.
package struct DesktopHotkeyEvent: Sendable {
  package let id: UInt32
  package let isRelease: Bool
  /// When the event happened, seconds since startup (Carbon `GetEventTime`), or
  /// nil when unknown (#3534).
  package let timestamp: TimeInterval?
  package init(id: UInt32, isRelease: Bool, timestamp: TimeInterval? = nil) {
    self.id = id
    self.isRelease = isRelease
    self.timestamp = timestamp
  }
}

/// What the keyboard listener's policy decided about one event (#3517, #5060). `pass` is the rule:
/// the event continues to the system unchanged. `consume` deletes a Space press that locked a held
/// push-to-talk take (plus its repeats and key-up) or a dedicated Sticky Keys record modifier's
/// `flagsChanged` while Sticky Keys Toggle tap is active. `passStrippingFlags` clears latched or
/// locked Sticky Keys record modifier bits in place on ordinary keys and discrete mouse clicks.
package enum KeyboardEventDisposition: Sendable, Equatable {
  case pass
  case consume
  case passStrippingFlags(UInt64)
}

/// One keyboard event as the listener's event tap saw it, already decoded (#3544 P2).
///
/// Primitive values only, for the same reason as the rest of this file: no `CGEvent` or
/// `CGEventTapProxy` crosses into Services, so nothing a test can hold is a framework handle.
/// Delivered on the listener's own thread, never main.
package struct KeyEventValue: Sendable, Equatable {
  package enum Kind: Sendable, Equatable {
    case flagsChanged
    case keyDown
    case keyUp
    /// Discrete mouse button press or release (`left/right/otherMouseDown/Up`), tapped only while
    /// Sticky Keys Toggle tap is active (`includeMouseClicks == true`, #5060) so latched/locked
    /// record modifier flags can be stripped from clicks and clear clicks can reset stale phase
    /// state. `keyCode` is 0 and `isAutorepeat` is false.
    case mouseClick
    /// The listener re-enabled its tap after the OS disabled it (callback timeout or user input).
    /// A recovery notice, not a key transition: `keyCode` and `rawFlags` are 0, `isAutorepeat`
    /// and `isOurs` are false, and `timestamp` is when the listener noticed, or nil. Keys may
    /// have changed while the tap was off, so policy reconciles held state on this.
    case tapReenabled
    /// Secure Event Input turned on or off, or changed owner while on; also the first state an
    /// installation sees. Reported on its own because entering Secure Input does not disable the
    /// tap (#3544 P0: `flagsChanged` keeps arriving, key events stop). Same non-key payload as
    /// `tapReenabled`, with the state in `secureInput`.
    case secureInputChanged
    /// The OS disabled the tap too often (the listener's storm rule) and this installation has
    /// stopped for good (#3544 P3). Sent once, from the listener's thread, before its cleanup;
    /// the owner removes it and installs a replacement after a cooldown. Same non-key payload.
    case stormStopped
    /// #4532: the OS disabled the tap while this process still read Accessibility as granted, and
    /// a fresh test tap could not be created: the Accessibility entry is gone under a working tap.
    /// The installation stopped for good WITHOUT re-enabling (a re-enabled tap keeps all key input
    /// frozen). Sent once, before cleanup; the owner removes it and retries at the normal cadence.
    /// Same non-key payload.
    case accessRevoked
  }

  package let kind: Kind
  package let keyCode: UInt16
  /// `CGEventFlags` raw value, device-dependent side bits included.
  package let rawFlags: UInt64
  /// When the event happened, seconds since startup (`CGEvent.timestamp` / 1e9, which agrees
  /// with `systemUptime` within about 1 ms, #3544 P0), or nil when unknown. Lifecycle notices
  /// may carry the listener's observation time instead.
  package let timestamp: TimeInterval?
  package let isAutorepeat: Bool
  /// Posted by this app and marked as ours, so policy can pass it through untouched.
  package let isOurs: Bool
  /// `CGEventField.keyboardEventKeyboardType` (`HIDSubinterfaceID`), when carried by a keyboard
  /// event (#5060).
  package let keyboardType: Int64?
  /// True when the keyboard event originated from HID hardware (`eventSourceUnixProcessID == 0`)
  /// rather than a user-space synthesizer such as macOS Voice Control (#5060).
  package let isHardwareHID: Bool
  /// The observed Secure Input state, on `.secureInputChanged` only; nil on every other kind.
  package let secureInput: SecureInputObservation?

  package init(
    kind: Kind, keyCode: UInt16, rawFlags: UInt64, timestamp: TimeInterval?,
    isAutorepeat: Bool = false, isOurs: Bool = false, keyboardType: Int64? = nil,
    isHardwareHID: Bool = true, secureInput: SecureInputObservation? = nil
  ) {
    self.kind = kind
    self.keyCode = keyCode
    self.rawFlags = rawFlags
    self.timestamp = timestamp
    self.isAutorepeat = isAutorepeat
    self.isOurs = isOurs
    self.keyboardType = keyboardType
    self.isHardwareHID = isHardwareHID
    self.secureInput = kind == .secureInputChanged ? secureInput : nil
  }
}

/// What the keyboard listener can say about itself, content-free (#3544 P2).
package struct KeyboardListenerHealth: Sendable, Equatable {
  package enum Terminal: Sendable, Equatable {
    case removed
    case startFailed
    /// Disabled by the OS too often (the listener's storm rule); stopped for good.
    case disableStorm
    /// #4532: stopped after a disable because the Accessibility entry was gone (`accessRevoked`).
    case accessRevoked
  }
  package var terminal: Terminal?
  /// OS disables noticed, one per episode however often it was noticed.
  package var disableEpisodes: Int
  /// Re-enables confirmed by the tap reading enabled again.
  package var reenables: Int
  /// DEBUG builds only; nil in release.
  package var cost: KeyboardListenerCost?

  package init(
    terminal: Terminal?, disableEpisodes: Int, reenables: Int, cost: KeyboardListenerCost?
  ) {
    self.terminal = terminal
    self.disableEpisodes = disableEpisodes
    self.reenables = reenables
    self.cost = cost
  }
}

/// How long the listener's callback took, over a whole installation (DEBUG).
///
/// The subject is the whole tap callback, from entry to return, for every event type: decoding
/// and the sink's synchronous work, and the disable recovery and reconciliation path. It excludes
/// the one histogram increment that records it, whose uncontended mean cost is measured once at
/// start (`recordingNanoseconds`). Durations land in a fixed
/// histogram of quarter-octave buckets, so every sample counts (no sampling window) and the p99 is
/// reported as the bounds of its bucket; the maximum is exact.
package struct KeyboardListenerCost: Sendable, Equatable {
  package var samples: Int
  package var maxNanoseconds: UInt64
  package var p99LowerNanoseconds: UInt64
  package var p99UpperNanoseconds: UInt64
  package var recordingNanoseconds: UInt64

  package init(
    samples: Int, maxNanoseconds: UInt64, p99LowerNanoseconds: UInt64,
    p99UpperNanoseconds: UInt64, recordingNanoseconds: UInt64
  ) {
    self.samples = samples
    self.maxNanoseconds = maxNanoseconds
    self.p99LowerNanoseconds = p99LowerNanoseconds
    self.p99UpperNanoseconds = p99UpperNanoseconds
    self.recordingNanoseconds = recordingNanoseconds
  }
}

/// What asking the OS to register a hotkey produced.
///
/// Three cases, not two, because the third is REACHABLE and was the trap the
/// original code documented in prose: Carbon can return `noErr` and still leave
/// the ref nil, which is a registration that succeeded and delivers nothing. A
/// two-case result would have to call that either success or failure, and both
/// are wrong — one emits a false failure, the other reports a working shortcut
/// that is inert.
package enum HotkeyRegistration: Sendable {
  case registered(DesktopEffectToken)
  /// `Int32`, not `OSStatus`: identical layout, no Carbon import for consumers.
  case refused(status: Int32)
  /// `noErr` with no ref. Emits no telemetry — nothing failed — and yields no
  /// token, so the caller's occupancy guards see an unregistered slot.
  case acceptedWithoutToken
}

/// Why a keyboard listener did not finish starting. An unclassified failure has no wire value.
package enum KeyboardListenerStartFailure: String, Error, Sendable {
  case tapCreationFailed = "tap_creation_failed"
  case enableConfirmationFailed = "tap_enable_failed"
  case startupTimedOut = "startup_timed_out"
  case unclassified

  var sentryValue: String? {
    switch self {
    case .tapCreationFailed, .enableConfirmationFailed, .startupTimedOut: rawValue
    case .unclassified: nil
    }
  }
}

/// The OS calls hotkey policy needs, and nothing else.
@MainActor
package protocol DesktopHotkeyEffects: AnyObject, Sendable {
  /// Install the process-wide Carbon hotkey handler.
  ///
  /// Contractual: the adapter owns the callback box the C trampoline receives.
  /// It must NOT be the policy object — a raw pointer to a live Swift object,
  /// resolved on every OS callback, is a use-after-free waiting for the first
  /// teardown ordering change.
  func installCarbonHandler(
    _ callback: @escaping @MainActor (DesktopHotkeyEvent) -> Void
  ) -> DesktopEffectToken?

  func registerHotkey(id: UInt32, keyCode: UInt16, rawModifiers: UInt64) -> HotkeyRegistration

  /// Install the keyboard listener: one active session event tap on its own thread (#3544 P2).
  ///
  /// Installation and removal stay main-isolated like every other resource here. The `sink` is
  /// NOT: it runs synchronously on the listener's thread while the OS holds the event, so it must
  /// never wait on main. The event continues unchanged unless the sink returns `.consume`, which
  /// the policy does only for a Space that locked a held take (#3517); Carbon owns registered
  /// chords (#3544 P5 D5). A failed start carries its reason. The caller owns reporting policy.
  func installKeyboardListener(
    includeMouseClicks: Bool,
    _ sink: @escaping @Sendable (KeyEventValue) -> KeyboardEventDisposition
  ) -> Result<DesktopEffectToken, KeyboardListenerStartFailure>

  /// Whether this process holds the Accessibility grant an active event tap needs (#3848). Read
  /// live on every access, never cached here: the caller reads it right after a failed listener
  /// install to tell a missing grant (an OS permission condition) from a tap failure that may be ours.
  var isAccessibilityTrusted: Bool { get }

  /// The listener's state: the installed one's, or the last removed one's final state (read after
  /// its removal, so its last callback is counted). Nil otherwise.
  func keyboardListenerHealth(_ token: DesktopEffectToken) -> KeyboardListenerHealth?

  /// Reads whether keys are down right now, for reconciling after the tap was off. Callable from
  /// any thread (the listener's, typically); a key it cannot read is `.unknown`.
  var keyStateReader: @Sendable (Set<UInt16>) -> [UInt16: KeyStateTracker.Reading] { get }

  /// Currently connected HID keyboards (`GD_Keyboard` registry entry ID + `HIDSubinterfaceID`),
  /// read from any thread without opening any HID device or triggering Input Monitoring (#5060).
  nonisolated func connectedKeyboards() -> Set<ConnectedKeyboard>

  /// Watch `IOHIDEventDriver` terminations on `@MainActor` while Sticky Keys Toggle tap is active
  /// so disconnecting an unused keyboard never suppresses a later third tap on a remaining keyboard
  /// (#5060).
  func startKeyboardDisconnectMonitor(
    _ onDisconnected: @escaping @MainActor (ConnectedKeyboard, TimeInterval?) -> Void
  )
  func stopKeyboardDisconnectMonitor()

  /// Release whatever this token identifies.
  ///
  /// Returns `false` when the framework REFUSED to release it, in which case the
  /// adapter still owns the resource and the caller must keep its token so a later
  /// teardown can retry. Dropping the token on a failed release would strand the
  /// resource permanently — nothing left would name it.
  ///
  /// Unknown or already-released tokens return `true`: there is nothing to do and
  /// nothing owned, so double teardown stays safe.
  @discardableResult
  func remove(_ token: DesktopEffectToken) -> Bool
}

extension DesktopHotkeyEffects {
  package func installKeyboardListener(
    _ sink: @escaping @Sendable (KeyEventValue) -> KeyboardEventDisposition
  ) -> Result<DesktopEffectToken, KeyboardListenerStartFailure> {
    installKeyboardListener(includeMouseClicks: false, sink)
  }

  nonisolated package func connectedKeyboards() -> Set<ConnectedKeyboard> { [] }
  package func startKeyboardDisconnectMonitor(
    _: @escaping @MainActor (ConnectedKeyboard, TimeInterval?) -> Void
  ) {}
  package func stopKeyboardDisconnectMonitor() {}
}

/// Active HID keyboard identity read from `IORegistry` without Input Monitoring TCC (#5060).
package struct ConnectedKeyboard: Sendable, Hashable {
  package let entryID: UInt64
  package let keyboardType: Int64?

  package init(entryID: UInt64, keyboardType: Int64? = nil) {
    self.entryID = entryID
    self.keyboardType = keyboardType
  }
}
