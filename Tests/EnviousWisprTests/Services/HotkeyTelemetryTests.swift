import EnviousWisprCore
import Foundation
import Sentry
import Testing

@testable import EnviousWisprServices

/// #1175 (Telemetry Bible Phase 6) — hotkey/input-silence telemetry.
///
/// Drives `HotkeyService` through its public `handleCarbonHotkey` entry with a
/// SYNCHRONOUS spy `HotkeyTelemetrySink` (no process-global hook, no async) and
/// asserts the emitted `press_action` / `trigger_source` / `key_shape` and the
/// registration-failure path. `press_action` is derived entirely from
/// HotkeyService's own state — no pipeline read — so every value is reachable
/// here. The keyboard listener's modifier-only toggle site shares the same
/// helper and is covered by `HotkeyGlobeKeyTests` and Live UAT (the shipped default).
@MainActor
// `.serialized` (#1987): the wire-payload case installs and restores the
// process-global `testEventHook`, so no sibling case may run beside it.
@Suite(.serialized) struct HotkeyTelemetryTests {

  /// Synchronous spy — records every sink call on the main actor. `@MainActor`
  /// per swift-patterns `mainactor-fntype-implicitly-sendable`.
  @MainActor final class Spy {
    struct Press: Equatable {
      let triggerSource: String
      let inputMode: String
      let keyShape: String
      /// #1987 — content-free class of the key that produced this press. Captured
      /// so the widened sink cannot silently drop it; every existing assertion in
      /// this suite is unchanged.
      let keyIdentity: String
      let pressAction: String
      /// #3534 — `rescued` / `on_time` on a lock intent, `after_stop_timer` on a press that lost
      /// to the lone-tap stop, nil elsewhere.
      var windowTiming: String? = nil
      var recordRole: String? = nil
    }
    struct Registration: Equatable {
      let mechanism: String
      let hotkeyKind: String
      let osStatus: Int32?
      let keyShape: String
    }
    var presses: [Press] = []
    var registrations: [Registration] = []

    var sink: HotkeyTelemetrySink {
      HotkeyTelemetrySink(
        registrationFailed: { [weak self] mechanism, kind, status, shape, _ in
          self?.registrations.append(
            Registration(mechanism: mechanism, hotkeyKind: kind, osStatus: status, keyShape: shape))
        },
        pressed: { [weak self] ts, im, ks, ki, pa, wt, rr in
          self?.presses.append(
            Press(
              triggerSource: ts, inputMode: im, keyShape: ks, keyIdentity: ki, pressAction: pa,
              windowTiming: wt, recordRole: rr))
        })
    }
  }

  // `HotkeyID` raw values are private to `HotkeyService`; mirror them here.
  private let toggleID: UInt32 = 1
  private let cancelID: UInt32 = 3

  private func makeService(
    _ spy: Spy, mode: RecordingMode, modifierOnly: Bool = false
  ) -> HotkeyService {
    let service = HotkeyService(effects: RecordingDesktopHotkeyEffects(), telemetry: spy.sink)
    service.recordingMode = mode
    // keyCode 0 ('A') is a chord key; right Option (61) is modifier-only.
    service.toggleKeyCode = modifierOnly ? ModifierKeyCodes.rightOption : 0
    return service
  }

  @Test("PTT start press emits hotkey.pressed press_action=start")
  func pttStartEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    #expect(
      spy.presses == [
        .init(
          triggerSource: "ptt_hotkey", inputMode: "pushToTalk", keyShape: "chord",
          keyIdentity: "chord", pressAction: "start", recordRole: "record")
      ])
  }

  @Test("toggle tap emits press_action=toggle, trigger=toggle_hotkey")
  func toggleEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .toggle)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    #expect(
      spy.presses == [
        .init(
          triggerSource: "toggle_hotkey", inputMode: "toggle", keyShape: "chord",
          keyIdentity: "chord", pressAction: "toggle", recordRole: "record")
      ])
  }

  @Test("cancel press emits press_action=cancel, trigger=cancel_hotkey")
  func cancelEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.handleCarbonHotkey(id: cancelID, isRelease: false)
    #expect(
      spy.presses == [
        .init(
          triggerSource: "cancel_hotkey", inputMode: "pushToTalk", keyShape: "chord",
          keyIdentity: "chord", pressAction: "cancel")
      ])
  }

  @Test("press blocked by processing emits press_action=ignored_processing")
  func processingBlockedEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.onIsProcessing = { true }
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    #expect(spy.presses.count == 1)
    #expect(spy.presses.first?.pressAction == "ignored_processing")
  }

  @Test("key_shape reflects a modifier-only toggle key")
  func keyShapeModifierOnly() {
    let spy = Spy()
    let service = makeService(spy, mode: .toggle, modifierOnly: true)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    #expect(spy.presses.first?.keyShape == "modifier_only")
  }

  @Test("cancel key_shape comes from the cancel key, not the toggle key (Codex #1)")
  func cancelKeyShapeFromCancelKey() {
    // Toggle is modifier-only (right Option); cancel is the default Escape (a
    // chord). A cancel press must report key_shape from the CANCEL key.
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk, modifierOnly: true)
    // cancelKeyCode keeps its default (53 = Escape, a chord key).
    service.handleCarbonHotkey(id: cancelID, isRelease: false)
    #expect(spy.presses.first?.pressAction == "cancel")
    #expect(spy.presses.first?.keyShape == "chord")
  }

  @Test("hands-free double-press emits start then lock (Codex #2)")
  func doublePressLockEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // down 1 → start
    service.handleCarbonHotkey(id: toggleID, isRelease: true)  // up 1
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // down 2 (<500ms) → lock
    #expect(spy.presses.map(\.pressAction) == ["start", "lock"])
    #expect(spy.presses.allSatisfy { $0.triggerSource == "ptt_hotkey" })
  }

  @Test("hands-free triple-press emits start, lock, cancel (Codex #2)")
  func triplePressCancelEmits() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // down 1 → start
    service.handleCarbonHotkey(id: toggleID, isRelease: true)  // up 1
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // down 2 → lock
    service.handleCarbonHotkey(id: toggleID, isRelease: true)  // up 2 (suppressed)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // down 3 → triple cancel
    #expect(spy.presses.map(\.pressAction) == ["start", "lock", "cancel"])
    // The triple-press cancel is a PTT keydown, told apart from Escape by trigger.
    #expect(spy.presses.last?.triggerSource == "ptt_hotkey")
  }

  @Test("duplicate held press (no intervening release) emits only once")
  func dedupHeldEmitsOnce() {
    let spy = Spy()
    let service = makeService(spy, mode: .pushToTalk)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    service.handleCarbonHotkey(id: toggleID, isRelease: false)  // held re-fire, ignored
    #expect(spy.presses.count == 1)
    #expect(spy.presses.first?.pressAction == "start")
  }

  @Test("A lock-cooldown press reports while the key still reads as held, then releases it (#3544)")
  func cooldownPressReportsWhileHeld() {
    // #3544 P1: the base emitted `ignored_cooldown` before clearing the held flag; the gesture
    // extraction must keep that order, because the sink runs synchronously on the press turn.
    final class Box {
      weak var service: HotkeyService?
      var heldAtEmit: [Bool] = []
    }
    let box = Box()
    let clock = HotkeyTestClock(100)
    let sink = HotkeyTelemetrySink(
      registrationFailed: { _, _, _, _, _ in },
      pressed: { _, _, _, _, action, _, _ in
        if action == "ignored_cooldown" {
          box.heldAtEmit.append(box.service?.isModifierHeld ?? false)
        }
      })
    let service = HotkeyService(
      effects: RecordingDesktopHotkeyEffects(), telemetry: sink, uptime: clock.uptime)
    box.service = service
    service.recordingMode = .pushToTalk
    service.toggleKeyCode = 0
    service.handleCarbonHotkey(id: toggleID, isRelease: false, timestamp: 100)
    clock.now = 100.125
    service.handleCarbonHotkey(id: toggleID, isRelease: true, timestamp: 100.125)
    clock.now = 100.25
    service.handleCarbonHotkey(id: toggleID, isRelease: false, timestamp: 100.25)  // lock
    clock.now = 100.375
    service.handleCarbonHotkey(id: toggleID, isRelease: true, timestamp: 100.375)
    clock.now = 100.625
    service.handleCarbonHotkey(id: toggleID, isRelease: false, timestamp: 100.625)  // cooldown
    #expect(box.heldAtEmit == [true])
    #expect(service.isModifierHeld == false)
  }

  @Test("default .noop sink stays inert — press still processed, nothing emitted")
  func defaultNoopIsInert() {
    // Codex r3: the default `HotkeyService()` (no telemetry param) must stay inert
    // so the existing `HotkeyService()` construction sites are behaviorally
    // unchanged. The press still flows through the state machine (isModifierHeld
    // flips) but the no-op closures swallow every emit.
    let service = HotkeyService(effects: RecordingDesktopHotkeyEffects())  // `.noop` default
    service.recordingMode = .pushToTalk
    service.toggleKeyCode = 0
    service.handleCarbonHotkey(id: toggleID, isRelease: false)
    #expect(service.isModifierHeld)  // press was processed normally
  }

  // MARK: - #1987 key identity

  @Test("The two keys we report on by name classify as themselves")
  func namedKeys() {
    #expect(HotkeyKeyIdentity.classify(keyCode: ModifierKeyCodes.globe) == .globe)
    #expect(HotkeyKeyIdentity.classify(keyCode: ModifierKeyCodes.rightOption) == .rightOption)
  }

  @Test(
    "Every other standalone modifier classifies as other_modifier",
    arguments: [UInt16(55), 54, 58, 56, 60, 59, 62])
  func otherModifiers(code: UInt16) {
    #expect(HotkeyKeyIdentity.classify(keyCode: code) == .otherModifier)
  }

  @Test(
    "Non-modifier keys classify as chord",
    arguments: [UInt16(0), 49, 53, 123, 122])
  func chordKeys(code: UInt16) {
    #expect(HotkeyKeyIdentity.classify(keyCode: code) == .chord)
  }

  /// These strings land in PostHog and get written into saved queries, so a rename
  /// silently returns zero rows forever rather than failing. Frozen deliberately.
  @Test("Raw values are frozen, because dashboards are built on them")
  func rawValuesAreStable() {
    #expect(HotkeyKeyIdentity.globe.rawValue == "globe")
    #expect(HotkeyKeyIdentity.rightOption.rawValue == "right_option")
    #expect(HotkeyKeyIdentity.otherModifier.rawValue == "other_modifier")
    #expect(HotkeyKeyIdentity.chord.rawValue == "chord")
  }

  /// The privacy boundary in test form: no case may ever carry a key code.
  @Test("No classification value contains a digit, so no key code can leak")
  func neverEmitsAKeyCode() {
    for identity in [
      HotkeyKeyIdentity.globe, .rightOption, .otherModifier, .chord,
    ] {
      #expect(
        identity.rawValue.rangeOfCharacter(from: .decimalDigits) == nil,
        "\(identity.rawValue) contains a digit; key codes must never reach telemetry")
    }
  }

  #if DEBUG
    /// Proves the REAL `hotkey.pressed` payload carries `key_identity`, not just a
    /// test-only projection of it. Before this chunk the DEBUG projection was built
    /// independently of `props`, so a projection test could have passed while the
    /// shipped event carried nothing; the projection is now derived from the same
    /// dictionary PostHog receives.
    final class EventBox: @unchecked Sendable {
      private let lock = NSLock()
      private var stored: CapturedTelemetryEvent?

      func set(_ event: CapturedTelemetryEvent) {
        lock.withLock { stored = event }
      }

      var value: CapturedTelemetryEvent? {
        lock.withLock { stored }
      }
    }

    @Test("hotkey.pressed wire payload carries key_identity without a raw key code")
    func wirePayloadCarriesIdentity() {
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.pressed" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }

      TelemetryService.shared.hotkeyPressed(
        triggerSource: "ptt_hotkey", inputMode: "pushToTalk", keyShape: "modifier_only",
        keyIdentity: "globe", pressAction: "start")

      #expect(
        box.value?.stringProps == [
          "trigger_source": "ptt_hotkey", "input_mode": "pushToTalk",
          "key_shape": "modifier_only", "key_identity": "globe", "press_action": "start",
        ])

      // The privacy assertion has to span EVERY typed bucket, not just strings.
      // A raw key code would arrive as an Int, so checking `stringProps["key_code"]`
      // asks the one bucket that cannot hold the thing being looked for: the check
      // would pass while PostHog received the code. Reading the union means a leak
      // in any bucket fails this test whatever its type.
      let event = box.value
      let allKeys =
        Set(event?.stringProps.keys ?? [:].keys)
        .union(event?.intProps.keys ?? [:].keys)
        .union(event?.doubleProps.keys ?? [:].keys)
        .union(event?.boolProps.keys ?? [:].keys)

      #expect(
        allKeys == [
          "trigger_source", "input_mode", "key_shape", "key_identity", "press_action",
        ],
        "hotkey.pressed carries an unexpected property: \(allKeys.sorted())")
      #expect(event?.intProps.isEmpty == true)
      #expect(event?.doubleProps.isEmpty == true)
      #expect(event?.boolProps.isEmpty == true)
    }

    @Test("hotkey.listener_health wire payload is closed strings and counts, never a key")
    func listenerHealthWirePayload() {
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.listener_health" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }

      TelemetryService.shared.hotkeyListenerHealth(
        HotkeyListenerHealthReport(
          terminal: "disable_storm", reason: "storm", disableEpisodes: 5, reenables: 4,
          installAttempts: 2, installFailures: 0, installs: 2))

      let event = box.value
      #expect(event?.stringProps == ["terminal": "disable_storm", "reason": "storm"])
      #expect(
        event?.intProps == [
          "disable_episodes": 5, "reenables": 4, "install_attempts": 2, "install_failures": 0,
          "installs": 2,
        ])
      #expect(event?.doubleProps.isEmpty == true)
      #expect(event?.boolProps.isEmpty == true)
    }

    /// #3544 P6: `stale_kind` rides only a `stale_key_cleared` row.
    @Test("hotkey.listener_health carries stale_kind only on a stale_key_cleared row")
    func listenerHealthStaleKind() {
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.listener_health" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }

      TelemetryService.shared.hotkeyListenerHealth(
        HotkeyListenerHealthReport(
          terminal: "none", reason: "stale_key_cleared", disableEpisodes: 0, reenables: 0,
          installAttempts: 1, installFailures: 0, installs: 1, staleKind: "ordinary"))
      #expect(
        box.value?.stringProps == [
          "terminal": "none", "reason": "stale_key_cleared", "stale_kind": "ordinary",
        ])

      TelemetryService.shared.hotkeyListenerHealth(
        HotkeyListenerHealthReport(
          terminal: "none", reason: "secure_input_notice", disableEpisodes: 0, reenables: 0,
          installAttempts: 1, installFailures: 0, installs: 1))
      #expect(box.value?.stringProps == ["terminal": "none", "reason": "secure_input_notice"])
    }

    /// #3534: a lock intent carries `window_timing`; the case above, with none, carries no
    /// such key at all.
    @Test("hotkey.pressed wire payload carries window_timing only when given")
    func wirePayloadCarriesWindowTiming() {
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.pressed" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }

      TelemetryService.shared.hotkeyPressed(
        triggerSource: "ptt_hotkey", inputMode: "pushToTalk", keyShape: "modifier_only",
        keyIdentity: "right_option", pressAction: "lock", windowTiming: "rescued")

      #expect(
        box.value?.stringProps == [
          "trigger_source": "ptt_hotkey", "input_mode": "pushToTalk",
          "key_shape": "modifier_only", "key_identity": "right_option", "press_action": "lock",
          "window_timing": "rescued",
        ])
      #expect(box.value?.intProps.isEmpty == true)
    }

    /// #3534: the race signal rides an ordinary `start` row with the same closed shape.
    @Test("hotkey.pressed wire payload carries after_stop_timer on a start row")
    func wirePayloadCarriesAfterStopTimer() {
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.pressed" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }

      TelemetryService.shared.hotkeyPressed(
        triggerSource: "ptt_hotkey", inputMode: "pushToTalk", keyShape: "modifier_only",
        keyIdentity: "right_option", pressAction: "start", windowTiming: "after_stop_timer")

      #expect(
        box.value?.stringProps == [
          "trigger_source": "ptt_hotkey", "input_mode": "pushToTalk",
          "key_shape": "modifier_only", "key_identity": "right_option", "press_action": "start",
          "window_timing": "after_stop_timer",
        ])
      #expect(box.value?.intProps.isEmpty == true)
    }

    /// Everything one sink call sent to the two vendors' test hooks.
    final class VendorCapture: @unchecked Sendable {
      struct Crumb {
        let stage: String
        let message: String
        let level: SentryLevel
        let data: [String: Any]?
      }
      private let lock = NSLock()
      private var storedEvents: [CapturedTelemetryEvent] = []
      private var storedErrors: [SentryBreadcrumb.ErrorCategory] = []
      private var storedCrumbs: [Crumb] = []
      private var storedTags: [[String: String]] = []

      func add(_ event: CapturedTelemetryEvent) { lock.withLock { storedEvents.append(event) } }
      func add(_ category: SentryBreadcrumb.ErrorCategory) {
        lock.withLock { storedErrors.append(category) }
      }
      func add(_ crumb: Crumb) { lock.withLock { storedCrumbs.append(crumb) } }
      func add(_ tags: [String: String]) { lock.withLock { storedTags.append(tags) } }
      var events: [CapturedTelemetryEvent] { lock.withLock { storedEvents } }
      var errors: [SentryBreadcrumb.ErrorCategory] { lock.withLock { storedErrors } }
      var crumbs: [Crumb] { lock.withLock { storedCrumbs } }
      var tags: [[String: String]] { lock.withLock { storedTags } }
    }

    /// Run `body` with the vendor test hooks pointed at one capture and restore them afterwards.
    /// Synchronous: nothing crosses an `await`.
    func capturingVendors(_ body: () -> Void) -> VendorCapture {
      let capture = VendorCapture()
      let previousHook = TelemetryService.shared.testEventHook
      let previousError = SentryBreadcrumb.captureErrorDelegate
      let previousTags = SentryBreadcrumb.captureErrorTagsDelegate
      let previousCrumb = SentryBreadcrumb.breadcrumbDelegate
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.registration" { capture.add(event) }
      }
      SentryBreadcrumb.captureErrorDelegate = { _, category, _, _ in capture.add(category) }
      SentryBreadcrumb.captureErrorTagsDelegate = { tags in capture.add(tags) }
      SentryBreadcrumb.breadcrumbDelegate = { stage, message, level, data in
        capture.add(VendorCapture.Crumb(stage: stage, message: message, level: level, data: data))
      }
      defer {
        TelemetryService.shared.testEventHook = previousHook
        SentryBreadcrumb.captureErrorDelegate = previousError
        SentryBreadcrumb.captureErrorTagsDelegate = previousTags
        SentryBreadcrumb.breadcrumbDelegate = previousCrumb
      }
      body()
      return capture
    }

    /// #3848: a listener that cannot install without the Accessibility grant keeps the PostHog
    /// row it always sent and gives Sentry a breadcrumb, never an alerting error. The existing
    /// `registrationFailed("event_tap", ...)` route is the positive control: the same hooks see
    /// its error, so an empty error list on the new route is not a deaf hook.
    @Test("a listener waiting for Accessibility keeps the PostHog row and files no Sentry error (#3848)")
    func awaitingAccessibilityRoutesToBreadcrumb() throws {
      let control = capturingVendors {
        HotkeyTelemetrySink.live.registrationFailed(
          "event_tap", "toggle", nil, "modifier_only", "tap_creation_failed")
      }
      let awaiting = capturingVendors {
        HotkeyTelemetrySink.live.listenerAwaitingAccessibility("toggle", "modifier_only")
      }

      #expect(control.errors == [.hotkeyRegistrationFailed])
      #expect(awaiting.errors.isEmpty)
      #expect(control.tags.map { $0["hotkey.listener_start_failure"] } == ["tap_creation_failed"])
      #expect(awaiting.tags.isEmpty)

      let expected = CapturedTelemetryEvent(
        name: "hotkey.registration",
        stringProps: [
          "mechanism": "event_tap", "hotkey_kind": "toggle", "key_shape": "modifier_only",
        ])
      #expect(control.events == [expected])
      #expect(awaiting.events == [expected])
      let event = try #require(awaiting.events.first)
      #expect(event.intProps["os_status"] == nil)
      #expect(event.intProps.isEmpty && event.doubleProps.isEmpty && event.boolProps.isEmpty)

      let expectedData = [
        "mechanism": "event_tap", "hotkey_kind": "toggle", "key_shape": "modifier_only",
        "hotkey.failure_mode": "accessibility_not_granted",
      ]
      #expect(awaiting.crumbs.count == 1)
      let crumb = try #require(awaiting.crumbs.first)
      #expect(crumb.stage == "input")
      #expect(crumb.message == "Keyboard listener waiting for Accessibility")
      #expect(crumb.level == .info)
      #expect(crumb.data as? [String: String] == expectedData)

      // What Sentry would hold after the send-side filter.
      let sent = SentryBreadcrumb.makeBreadcrumb(
        stage: crumb.stage, message: crumb.message, level: crumb.level, data: crumb.data)
      #expect(sent.category == "pipeline.input")
      #expect(sent.message == "Keyboard listener waiting for Accessibility")
      #expect(sent.level == .info)
      #expect(sent.data as? [String: String] == expectedData)
    }

    @Test(
      "recordUnpolished emits record_role=record_unpolished with acting key identity; non-record shortcuts omit it"
    )
    func recordRoleOnUnpolishedAndWirePayload() throws {
      let spy = Spy()
      let effects = RecordingDesktopHotkeyEffects()
      let service = HotkeyService(effects: effects, telemetry: spy.sink)
      service.recordingMode = .pushToTalk
      service.toggleKeyCode = ModifierKeyCodes.rightOption
      service.recordUnpolishedBinding = .keyboard(keyCode: 97, modifiers: [.control, .shift])
      service.start()
      let unpolishedID = try #require(effects.registrations.last(where: { $0.id >= 7 })?.id)
      service.handleCarbonHotkey(id: unpolishedID, isRelease: false)
      #expect(spy.presses.last?.triggerSource == "ptt_hotkey")
      #expect(spy.presses.last?.recordRole == "record_unpolished")
      #expect(spy.presses.last?.keyShape == "chord")
      #expect(spy.presses.last?.keyIdentity == "chord")

      // Non-record shortcuts omit record_role.
      for id: UInt32 in [3, 4, 5, 6] {
        service.handleCarbonHotkey(id: id, isRelease: false)
        #expect(spy.presses.last?.recordRole == nil, "Carbon id \(id) must omit record_role")
      }

      // Wire payload carries record_role when provided.
      let box = EventBox()
      let previousHook = TelemetryService.shared.testEventHook
      TelemetryService.shared.testEventHook = { event in
        if event.name == "hotkey.pressed" { box.set(event) }
      }
      defer { TelemetryService.shared.testEventHook = previousHook }
      TelemetryService.shared.hotkeyPressed(
        triggerSource: "ptt_hotkey", inputMode: "pushToTalk", keyShape: "modifier_only",
        keyIdentity: "right_command", pressAction: "start", recordRole: "record_unpolished")
      #expect(box.value?.stringProps["record_role"] == "record_unpolished")
    }

    @Test(
      "Record and translate emits record_role=record_translated and starts a translate intent; its wire value carries no language (#5005)"
    )
    func recordRoleOnTranslated() async throws {
      let spy = Spy()
      let effects = RecordingDesktopHotkeyEffects()
      let service = HotkeyService(effects: effects, telemetry: spy.sink)
      service.recordingMode = .pushToTalk
      service.toggleKeyCode = ModifierKeyCodes.rightOption
      service.recordTranslatedBinding = .keyboard(keyCode: 98, modifiers: [.control, .shift])
      service.recordTranslatedEligible = true
      var intents: [DictationPolishIntent] = []
      service.onStartRecording = { intent in
        intents.append(intent)
        return .noRecording
      }
      service.start()
      let translatedID = try #require(
        effects.registrations.last(where: { $0.keyCode == 98 })?.id)
      service.handleCarbonHotkey(id: translatedID, isRelease: false)
      #expect(spy.presses.last?.recordRole == "record_translated")
      await service.awaitInFlightStartForTesting()
      #expect(intents == [.translate])
      // The dictation events' `polish_intent` is this raw value; the language is never a field.
      #expect(DictationPolishIntent.translate.rawValue == "translate")
    }
  #endif

}
